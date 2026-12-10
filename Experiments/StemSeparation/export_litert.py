"""Converts the Demucs network to LiteRT (TensorFlow Lite), to try it on the GPU of Android phones.

Same split and same inputs/outputs as convert.py (Core ML) and export_onnx.py (ONNX Runtime):
    inputs:  mix  [1, 2, 343980]         the waveform (time branch)
             spec [1, 4, 2048, 336]      STFT of it, real and imaginary parts as channels
    outputs: spec_out [1, S, 4, 2048, 336]  one spectrogram per stem
             wave_out [1, S, 2, 343980]     one waveform per stem

Needs its own environment (newer PyTorch than the Core ML one):
    uv venv -p python3.12 .venv-litert
    uv pip install -p .venv-litert litert-torch demucs coremltools soundfile numpy einops
    .venv-litert/bin/python export_litert.py [model]      htdemucs_6s (default) or htdemucs
"""
import sys
import time

import numpy as np
import torch

torch.backends.mha.set_fastpath_enabled(False)


def gelu(x, approximate="none"):
    """Exact GELU with erf from basic operations (Abramowitz & Stegun 7.1.26, error < 1.5e-7):
    the converter can't lower torch's erf. Installed before Demucs is imported, because its
    transformer binds F.gelu as a default argument."""
    z = x * 0.7071067811865476
    a = z.abs()
    t = 1 / (1 + 0.3275911 * a)
    poly = t * (0.254829592 + t * (-0.284496736 + t * (1.421413741 + t * (-1.453152027 + t * 1.061405429))))
    erf = (1 - poly * torch.exp(-a * a)) * torch.sign(z)
    return 0.5 * x * (1 + erf)


torch.nn.functional.gelu = gelu

model_name = sys.argv[1] if len(sys.argv) > 1 else "htdemucs_6s"
sys.argv = sys.argv[:1] + [model_name]  # convert.py reads the model name from argv
import convert  # noqa: E402  (loads the model and defines Network)
import demucs.transformer  # noqa: E402
import litert_torch  # noqa: E402

demucs_model = convert.demucs
SEGMENT = convert.SEGMENT


def constant(function):
    """The transformer's positional embeddings don't depend on the input, but are computed in every
    call; converted, that's a chain of BROADCAST_TO/STABLEHLO_PAD the GPU can't run. Computed once
    (by the reference run below, before the conversion), they become constants in the model."""
    cache = {}

    def cached(*args, **kwargs):
        key = (args, tuple(sorted(kwargs.items())))
        if key not in cache:
            cache[key] = function(*args, **kwargs).detach()
        return cache[key]
    return cached


demucs.transformer.create_sin_embedding = constant(demucs.transformer.create_sin_embedding)
demucs.transformer.create_2d_sin_embedding = constant(demucs.transformer.create_2d_sin_embedding)


class GpuNetwork(convert.Network):
    """convert.Network, changed for the GPU, which handles at most 4 dimensions and no BROADCAST_TO:
    the frequency embedding is added by plain broadcasting, and the outputs are 4- and 3-dimensional
    with the same memory layout:
        spec_out [1, S * 4, 2048, 336]   wave_out [1, S * 2, 343980]"""

    def forward(self, mix, spec):
        m = self.m
        x = spec
        B, C, Fq, T = x.shape
        mean = x.mean(dim=(1, 2, 3), keepdim=True)
        std = x.std(dim=(1, 2, 3), keepdim=True)
        x = (x - mean) / (1e-5 + std)
        xt = mix
        meant = xt.mean(dim=(1, 2), keepdim=True)
        stdt = xt.std(dim=(1, 2), keepdim=True)
        xt = (xt - meant) / (1e-5 + stdt)

        saved, saved_t, lengths, lengths_t = [], [], [], []
        for idx, encode in enumerate(m.encoder):
            lengths.append(x.shape[-1])
            inject = None
            if idx < len(m.tencoder):
                lengths_t.append(xt.shape[-1])
                tenc = m.tencoder[idx]
                xt = tenc(xt)
                if not tenc.empty:
                    saved_t.append(xt)
                else:
                    inject = xt
            x = encode(x, inject)
            if idx == 0 and m.freq_emb is not None:
                x = x + self.freq_embedding
            saved.append(x)

        if m.bottom_channels:
            f = x.shape[2]
            x = convert.rearrange(x, "b c f t-> b c (f t)")
            x = m.channel_upsampler(x)
            x = convert.rearrange(x, "b c (f t)-> b c f t", f=f)
            xt = m.channel_upsampler_t(xt)
        x, xt = m.crosstransformer(x, xt)
        if m.bottom_channels:
            x = convert.rearrange(x, "b c f t-> b c (f t)")
            x = m.channel_downsampler(x)
            x = convert.rearrange(x, "b c (f t)-> b c f t", f=f)
            xt = m.channel_downsampler_t(xt)

        for idx, decode in enumerate(m.decoder):
            skip = saved.pop(-1)
            x, pre = decode(x, skip, lengths.pop(-1))
            offset = m.depth - len(m.tdecoder)
            if idx >= offset:
                tdec = m.tdecoder[idx - offset]
                length_t = lengths_t.pop(-1)
                if tdec.empty:
                    pre = pre[:, :, 0]
                    xt, _ = tdec(pre, None, length_t)
                else:
                    xt, _ = tdec(xt, saved_t.pop(-1), length_t)

        S = len(m.sources)
        x = x.reshape(B, S * 4, Fq, T) * std + mean
        xt = xt.reshape(B, S * 2, mix.shape[-1]) * stdt + meant
        return x, xt


def fold_layer_scale(linear, scale):
    """scale * linear(x) as one linear layer. The transformer's `x + gamma(...)` (LayerScale before
    the residual add) comes out wrong on LiteRT's GPU (fp32 too: 2-5 dB instead of 40+, found on
    Metal and the Android emulator); folded into the weights, the multiplication is gone."""
    with torch.no_grad():
        linear.weight.mul_(scale[:, None])
        if linear.bias is not None:
            linear.bias.mul_(scale)


for layer in [*demucs_model.crosstransformer.layers, *demucs_model.crosstransformer.layers_t]:
    attention = layer.self_attn if hasattr(layer, "self_attn") else layer.cross_attn
    if isinstance(layer.gamma_1, demucs.transformer.LayerScale):
        fold_layer_scale(attention.out_proj, layer.gamma_1.scale)
        layer.gamma_1 = torch.nn.Identity()
    if isinstance(layer.gamma_2, demucs.transformer.LayerScale):
        fold_layer_scale(layer.linear2, layer.gamma_2.scale)
        layer.gamma_2 = torch.nn.Identity()

network = GpuNetwork(demucs_model).eval()
with torch.no_grad():
    # The frequency embedding, [1, C, F, 1] (the encoder's first output has F = 512).
    m = demucs_model
    frs = torch.arange(512)
    network.freq_embedding = (m.freq_emb_scale * m.freq_emb(frs).t()[None, :, :, None]).detach()
demucs = demucs_model


def per_head_attention(self, query, key, value, key_padding_mask=None, need_weights=True, attn_mask=None,
                       average_attn_weights=True, is_causal=False):
    """nn.MultiheadAttention.forward (batch_first, no masks), one head after the other: same
    result, but only one head's attention matrix (~30 MB) at a time instead of all eight."""
    assert key_padding_mask is None and attn_mask is None and self.batch_first
    e = self.embed_dim
    d = e // self.num_heads
    w, b = self.in_proj_weight, self.in_proj_bias
    q = torch.nn.functional.linear(query, w[:e], b[:e]) * d ** -0.5
    k = torch.nn.functional.linear(key, w[e:2 * e], b[e:2 * e])
    v = torch.nn.functional.linear(value, w[2 * e:], b[2 * e:])
    heads = []
    for h in range(self.num_heads):
        part = slice(h * d, (h + 1) * d)
        attention = torch.softmax(q[..., part] @ k[..., part].transpose(1, 2), dim=-1)
        heads.append(attention @ v[..., part])
    return self.out_proj(torch.cat(heads, dim=-1)), None


for module in demucs.modules():
    if isinstance(module, torch.nn.MultiheadAttention):
        module.forward = per_head_attention.__get__(module)

if __name__ == "__main__":
    torch.manual_seed(0)
    mix = torch.randn(1, 2, SEGMENT) * 0.1
    spec = demucs._magnitude(demucs._spec(mix))

    with torch.no_grad():
        spec_ref, wave_ref = convert.Network(demucs).eval()(mix, spec)
        spec_ref, wave_ref = spec_ref.reshape(1, -1, *spec_ref.shape[-2:]), wave_ref.reshape(1, -1, wave_ref.shape[-1])
        ours = network(mix, spec)
        print("GPU network vs. original, max difference:", max((a - b).abs().max().item() for a, b in zip(ours, (spec_ref, wave_ref))))
        start = time.time()
        edge = litert_torch.convert(network, (mix, spec))
        print(f"converted in {time.time() - start:.0f} s")

    path = f"{model_name}.tflite"
    edge.export(path)
    print("saved", path, f"({len(open(path, 'rb').read()) / 1e6:.0f} MB), stems:", ",".join(demucs.sources))

    # Check against PyTorch, on the Mac's CPU.
    from ai_edge_litert.interpreter import Interpreter

    interpreter = Interpreter(model_path=path)
    runner = interpreter.get_signature_runner()
    print("signature:", runner.get_input_details().keys(), runner.get_output_details().keys())
    start = time.time()
    result = runner(**dict(zip(runner.get_input_details().keys(), (mix.numpy(), spec.numpy()))))
    print(f"LiteRT (Mac CPU): one segment in {time.time() - start:.1f} s")
    outputs = list(result.values())
    for name, out in zip(result.keys(), outputs):
        ref = spec_ref if out.shape == tuple(spec_ref.shape) else wave_ref
        print(name, out.shape, "max difference:", np.abs(out - ref.numpy()).max(), "ref max:", ref.abs().max().item())
