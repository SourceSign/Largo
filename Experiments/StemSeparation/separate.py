"""Step 1 of the feasibility test: separate a song with Demucs in PyTorch.

Measures how long separation takes on this Mac and writes the stems as WAV files,
so the quality can be judged by ear before any Core ML work.

    .venv/bin/python separate.py <song> [model] [device]

model: htdemucs (4 stems, default) or htdemucs_6s (adds guitar and piano)
device: mps (GPU, default) or cpu
"""
import sys
import time
from pathlib import Path

import soundfile as sf
import torch
import torchaudio
from demucs.apply import apply_model
from demucs.pretrained import get_model

song = Path(sys.argv[1])
model_name = sys.argv[2] if len(sys.argv) > 2 else "htdemucs"
device = sys.argv[3] if len(sys.argv) > 3 else "mps"

model = get_model(model_name)
model.eval()

audio, rate = torchaudio.load(str(song))
if rate != model.samplerate:
    audio = torchaudio.functional.resample(audio, rate, model.samplerate)
if audio.shape[0] == 1:
    audio = audio.repeat(2, 1)  # the model expects stereo
duration = audio.shape[1] / model.samplerate

# Demucs normalizes the input itself in its command-line tool; do the same.
ref = audio.mean(0)
mix = (audio - ref.mean()) / ref.std()

start = time.perf_counter()
with torch.no_grad():
    stems = apply_model(model, mix[None], device=device, split=True, overlap=0.25, progress=False)[0]
elapsed = time.perf_counter() - start
stems = stems * ref.std() + ref.mean()

out = Path("output") / model_name / song.stem
out.mkdir(parents=True, exist_ok=True)
for name, stem in zip(model.sources, stems):
    sf.write(out / f"{name}.wav", stem.T.numpy(), model.samplerate)

print(f"{song.name}: {duration:.0f} s of audio separated in {elapsed:.1f} s "
      f"({duration / elapsed:.1f}x real time) with {model_name} on {device}")
print(f"Stems: {', '.join(model.sources)} -> {out}")
