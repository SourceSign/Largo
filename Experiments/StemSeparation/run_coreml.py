"""Step 3 of the feasibility test: separate a whole song with the Core ML model.

Cuts the song into 7.8 s segments that overlap by 25 %, runs each through the model
(STFT before, inverse STFT after, as the app would do it) and cross-fades the results.
Compares the stems with the PyTorch ones from separate.py.

    .venv/bin/python run_coreml.py <song> [model] [compute]
compute: all (Neural Engine, default), gpu or cpu
"""
import sys
import time
from pathlib import Path

import coremltools as ct
import numpy as np
import soundfile as sf
import torch
import torchaudio

from demucs.pretrained import get_model

song = Path(sys.argv[1])
model_name = sys.argv[2] if len(sys.argv) > 2 else "htdemucs"
compute = sys.argv[3] if len(sys.argv) > 3 else "all"
suffix = sys.argv[4] if len(sys.argv) > 4 else ""  # "-fp32" for the 32-bit model
demucs = get_model(model_name).models[0].eval()  # for its STFT helpers and stem names
SEGMENT = int(demucs.segment * demucs.samplerate)
units = {"all": ct.ComputeUnit.ALL, "gpu": ct.ComputeUnit.CPU_AND_GPU, "cpu": ct.ComputeUnit.CPU_ONLY}[compute]

start = time.perf_counter()
mlmodel = ct.models.MLModel(f"{model_name}{suffix}.mlpackage", compute_units=units)
print(f"model loaded in {time.perf_counter() - start:.1f} s")

audio, rate = torchaudio.load(str(song))
if rate != demucs.samplerate:
    audio = torchaudio.functional.resample(audio, rate, demucs.samplerate)
if audio.shape[0] == 1:
    audio = audio.repeat(2, 1)
ref = audio.mean(0)
mix = (audio - ref.mean()) / ref.std()
length = mix.shape[1]

# Overlapping segments, cross-faded with a triangular window (like demucs.apply).
stride = int(SEGMENT * 0.75)
weight = torch.cat([torch.arange(1, SEGMENT // 2 + 1), torch.arange(SEGMENT - SEGMENT // 2, 0, -1)]).float()
out = torch.zeros(len(demucs.sources), 2, length)
total = torch.zeros(length)

start = time.perf_counter()
network_time = 0.0
for offset in range(0, length, stride):
    chunk = mix[:, offset:offset + SEGMENT]
    n = chunk.shape[1]
    chunk = torch.nn.functional.pad(chunk, (0, SEGMENT - n))[None]
    z = demucs._spec(chunk)
    t = time.perf_counter()
    result = mlmodel.predict({"mix": chunk.numpy(), "spec": demucs._magnitude(z).numpy()})
    network_time += time.perf_counter() - t
    spec_out = torch.from_numpy(result["spec_out"]).float()
    wave_out = torch.from_numpy(result["wave_out"]).float()
    stems = demucs._ispec(demucs._mask(z, spec_out), SEGMENT) + wave_out
    out[:, :, offset:offset + n] += stems[0, :, :, :n] * weight[:n]
    total[offset:offset + n] += weight[:n]
    if offset + SEGMENT >= length:
        break
elapsed = time.perf_counter() - start
out = out / total * ref.std() + ref.mean()

duration = length / demucs.samplerate
print(f"{song.name}: {duration:.0f} s separated in {elapsed:.1f} s ({duration / elapsed:.1f}x real time), "
      f"network {network_time:.1f} s, compute units: {compute}")

folder = Path("output") / f"{model_name}-coreml" / song.stem
folder.mkdir(parents=True, exist_ok=True)
reference = Path("output") / model_name / song.stem
for name, stem in zip(demucs.sources, out):
    sf.write(folder / f"{name}.wav", stem.T.numpy(), demucs.samplerate)
    if (reference / f"{name}.wav").exists():
        # How close the Core ML stem is to the PyTorch one (signal-to-difference ratio, dB; >30 = inaudible).
        pt, _ = sf.read(reference / f"{name}.wav")
        diff = pt - stem.T.numpy()
        sdr = 10 * np.log10(np.sum(pt ** 2) / max(np.sum(diff ** 2), 1e-12))
        print(f"  {name:7s} vs. PyTorch: {sdr:5.1f} dB")
