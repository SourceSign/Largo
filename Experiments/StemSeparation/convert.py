"""Step 2 of the feasibility test: convert HTDemucs to Core ML.

Core ML can't do the model's complex-valued STFT, so only the network is converted.
The STFT before it and the inverse STFT after it stay outside (later: Swift + Accelerate).

The converted model works on one segment of 7.8 s (343,980 samples at 44.1 kHz, stereo):
    inputs:  mix  [1, 2, 343980]         the waveform (time branch)
             spec [1, 4, 2048, 336]      STFT of it, real and imaginary parts as channels
    outputs: spec_out [1, S, 4, 2048, 336]  one spectrogram per stem
             wave_out [1, S, 2, 343980]     one waveform per stem
Each stem is inverse-STFT(spec_out) + wave_out.

    .venv/bin/python convert.py [model] [precision]   htdemucs (default) or htdemucs_6s; fp16 (default) or fp32
"""
import sys

import coremltools as ct
import numpy as np
import torch
from demucs.pretrained import get_model
from einops import rearrange

# coremltools can't cast a one-element array (from the traced shape arithmetic) to int.
from coremltools.converters.mil import Builder as mb
from coremltools.converters.mil.frontend.torch import ops as torch_ops
from coremltools.converters.mil.frontend.torch.torch_op_registry import register_torch_op


@register_torch_op(torch_alias=["int"], override=True)
def _int(context, node):
    x = torch_ops._get_inputs(context, node, expected=1)[0]
    if x.val is not None:
        context.add(mb.const(val=np.int32(np.asarray(x.val).reshape(-1)[0]), name=node.name))
    else:
        context.add(mb.cast(x=x, dtype="int32", name=node.name))


# The fused attention kernel PyTorch uses in eval mode has no Core ML equivalent.
torch.backends.mha.set_fastpath_enabled(False)

model_name = sys.argv[1] if len(sys.argv) > 1 else "htdemucs"
precision = sys.argv[2] if len(sys.argv) > 2 else "fp16"  # fp16 (half the size) or fp32
demucs = get_model(model_name).models[0].eval()
SEGMENT = int(demucs.segment * demucs.samplerate)


class Network(torch.nn.Module):
    """HTDemucs.forward without _spec at the start and _mask/_ispec at the end."""

    def __init__(self, m):
        super().__init__()
        self.m = m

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
                frs = torch.arange(x.shape[-2], device=x.device)
                emb = m.freq_emb(frs).t()[None, :, :, None].expand_as(x)
                x = x + m.freq_emb_scale * emb
            saved.append(x)

        if m.bottom_channels:
            f = x.shape[2]
            x = rearrange(x, "b c f t-> b c (f t)")
            x = m.channel_upsampler(x)
            x = rearrange(x, "b c (f t)-> b c f t", f=f)
            xt = m.channel_upsampler_t(xt)
        x, xt = m.crosstransformer(x, xt)
        if m.bottom_channels:
            x = rearrange(x, "b c f t-> b c (f t)")
            x = m.channel_downsampler(x)
            x = rearrange(x, "b c (f t)-> b c f t", f=f)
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
        x = x.view(B, S, -1, Fq, T) * std[:, None] + mean[:, None]
        xt = xt.view(B, S, -1, mix.shape[-1]) * stdt[:, None] + meant[:, None]
        return x, xt


def full_model_via_network(network, mix):
    """The complete HTDemucs computation, with the network in the middle. Used to check the split."""
    z = demucs._spec(mix)
    spec_out, wave_out = network(mix, demucs._magnitude(z))
    return demucs._ispec(demucs._mask(z, spec_out), SEGMENT) + wave_out


if __name__ == "__main__":
    network = Network(demucs).eval()
    mix = torch.randn(1, 2, SEGMENT) * 0.1
    spec = demucs._magnitude(demucs._spec(mix))

    with torch.no_grad():
        reference = demucs(mix)
        split = full_model_via_network(network, mix)
        print("split vs. original model, max difference:", (reference - split).abs().max().item())
        traced = torch.jit.trace(network, (mix, spec))

    mlmodel = ct.convert(
        traced,
        # Float32 in and out (computed in fp16 inside): Swift has no Float16 on Intel Macs.
        inputs=[ct.TensorType(name="mix", shape=mix.shape, dtype=np.float32),
                ct.TensorType(name="spec", shape=spec.shape, dtype=np.float32)],
        outputs=[ct.TensorType(name="spec_out", dtype=np.float32), ct.TensorType(name="wave_out", dtype=np.float32)],
        minimum_deployment_target=ct.target.iOS17,
        compute_precision=ct.precision.FLOAT16 if precision == "fp16" else ct.precision.FLOAT32,
    )
    mlmodel.short_description = f"Demucs {model_name} network (stems: {', '.join(demucs.sources)})"
    mlmodel.user_defined_metadata["stems"] = ",".join(demucs.sources)  # read by the app
    path = f"{model_name}{'' if precision == 'fp16' else '-fp32'}.mlpackage"
    mlmodel.save(path)
    print("saved", path)
