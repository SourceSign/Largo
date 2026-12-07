"""Exports the Demucs network to ONNX for the Android app (ONNX Runtime).

Same split as convert.py (Core ML): only the network, with the STFT before it and the inverse
STFT after it done in the app. Same inputs and outputs:
    inputs:  mix  [1, 2, 343980]         the waveform (time branch)
             spec [1, 4, 2048, 336]      STFT of it, real and imaginary parts as channels
    outputs: spec_out [1, S, 4, 2048, 336]  one spectrogram per stem
             wave_out [1, S, 2, 343980]     one waveform per stem
The stem names are stored in the model's metadata ("stems").

    .venv/bin/python export_onnx.py [model]      htdemucs_6s (default) or htdemucs
"""
import sys
import time

import numpy as np
import onnx
import onnxruntime as ort
import torch
from demucs.pretrained import get_model

torch.backends.mha.set_fastpath_enabled(False)

model_name = sys.argv[1] if len(sys.argv) > 1 else "htdemucs_6s"
sys.argv = sys.argv[:1] + [model_name]  # convert.py reads the model name from argv
import convert  # noqa: E402  (loads the model and defines Network)

demucs = convert.demucs
network = convert.Network(demucs).eval()
SEGMENT = convert.SEGMENT


def per_head_attention(self, query, key, value, key_padding_mask=None, need_weights=True, attn_mask=None,
                       average_attn_weights=True, is_causal=False):
    """nn.MultiheadAttention.forward (batch_first, no masks), one head after the other.

    Same result, but only one head's attention matrix (~30 MB) exists at a time instead of all eight
    (~230 MB each, several alive at once): the whole model then needs well under Android's 2 GB per app.
    """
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


with torch.no_grad():
    mix_check = torch.randn(1, 2, SEGMENT) * 0.1
    spec_check = demucs._magnitude(demucs._spec(mix_check))
    before = network(mix_check, spec_check)
    for module in demucs.modules():
        if isinstance(module, torch.nn.MultiheadAttention):
            module.forward = per_head_attention.__get__(module)
    after = network(mix_check, spec_check)
    print("per-head attention vs. original, max difference:",
          max((x - y).abs().max().item() for x, y in zip(before, after)))

mix = torch.randn(1, 2, SEGMENT) * 0.1
spec = demucs._magnitude(demucs._spec(mix))
path = f"{model_name}.onnx"

with torch.no_grad():
    torch.onnx.export(
        network, (mix, spec), path,
        input_names=["mix", "spec"], output_names=["spec_out", "wave_out"],
        opset_version=17, dynamo=False,
    )

# Store the weights as float16 (half the file size), each followed by a Cast back to float32:
# ONNX Runtime folds the casts when it loads the model, so it still computes in float32.
model = onnx.load(path)
casts = []
for init in model.graph.initializer:
    if init.data_type == onnx.TensorProto.FLOAT and np.prod(init.dims) >= 1024:
        weights = onnx.numpy_helper.to_array(init).astype(np.float16)
        name = init.name
        init.CopyFrom(onnx.numpy_helper.from_array(weights, name + "_fp16"))
        casts.append(onnx.helper.make_node("Cast", [name + "_fp16"], [name], to=onnx.TensorProto.FLOAT))
for node in reversed(casts):
    model.graph.node.insert(0, node)
entry = model.metadata_props.add()
entry.key = "stems"
entry.value = ",".join(demucs.sources)
onnx.save(model, path)
print("saved", path, f"({len(open(path, 'rb').read()) / 1e6:.0f} MB), stems:", entry.value)

# Check against PyTorch.
with torch.no_grad():
    spec_ref, wave_ref = network(mix, spec)
session = ort.InferenceSession(path, providers=["CPUExecutionProvider"])
start = time.time()
spec_out, wave_out = session.run(None, {"mix": mix.numpy(), "spec": spec.numpy()})
print(f"ONNX Runtime: one segment in {time.time() - start:.1f} s")
print("max difference spec:", np.abs(spec_out - spec_ref.numpy()).max(), " wave:", np.abs(wave_out - wave_ref.numpy()).max())
