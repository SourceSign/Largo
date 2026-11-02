# Stem separation – feasibility test

Can Largo split a song into instruments (stems) on the device, so single instruments can be
muted? Model: [Demucs](https://github.com/facebookresearch/demucs) v4 "HTDemucs" (MIT license).
This folder isn't part of the app.

## Setup

```bash
uv venv -p python3.12 .venv
uv pip install -p .venv "torch==2.5.1" "torchaudio==2.5.1" demucs "coremltools==8.3" soundfile numpy
```

## Scripts

| Script | What it does |
|---|---|
| `separate.py <song> [htdemucs\|htdemucs_6s] [cpu]` | Reference: separation with PyTorch |
| `convert.py [htdemucs\|htdemucs_6s] [fp16\|fp32]` | Converts the model to Core ML (`htdemucs.mlpackage`) |
| `run_coreml.py <song> [model] [all\|gpu\|cpu] [-fp32]` | Separates a song with the Core ML model, compares with PyTorch |
| `mute_mix.py <stem folder> <stem> …` | Mixes the stems without the given ones ("without guitar.wav") |

Results go to `output/` (not in git).

## How the model is split

Core ML can't compute the model's complex-valued STFT, so only the network is converted:

```
song ─► 7.8 s segments (25 % overlap) ─► STFT ─► Core ML network ─► inverse STFT ─┐
                    └──────────────────────────────► (time branch) ───────────────+─► stems
```

In the app, STFT and inverse STFT would be done in Swift with Accelerate (vDSP), like the
existing analysis. Network + external STFT gives exactly the original model's result.

## Results (MacBook M2, 4:16 live recording, 2026-11-02)

| | Time | Notes |
|---|---|---|
| PyTorch, CPU, 4 stems | 121 s | reference |
| PyTorch, CPU, 6 stems | 145 s | |
| PyTorch, Mac GPU (MPS) | – | not supported (conv1d with > 65536 channels) |
| **Core ML, GPU, 4 stems, fp16** | **20 s** | 12× real time; same result as fp32 |
| Core ML, Neural Engine | 22 s | **wrong output** (fp16 overflow on the ANE) – use `.cpuAndGPU` |

- Model size: 103 MB (fp16). Loading: ~1 s on the GPU (12 s with the Neural Engine, which compiles first).
- Core ML vs. PyTorch: 19–25 dB signal-to-difference – same for fp32 and fp16, so it comes from
  segmenting/random shift in the PyTorch reference, not from precision. Judge by ear.

### In the app (Swift, branch `stem-separation-test`)

`Largo/StemSeparator.swift` (DEBUG only) does the whole thing in the app: STFT and inverse STFT
with vDSP, the network with Core ML on CPU + GPU. Start it with the layers button (iPhone), the
"…" menu → *Separate Stems (Test)* (Mac/iPad) or the launch arguments `-open <song> -separateStems`.
Stems go to Documents/Stems (on iOS visible in the Files app under "On My iPhone → Largo").

| Device | Time for the 4:16 song |
|---|---|
| MacBook M2, Debug build | 17 s (network 14 s, model loading 0.2 s) |
| MacBook M2, Debug build, **6 stems** | 18 s (network 15 s, model loading 0.9 s) |
| Black iPhone (iOS 27), Debug build, 4:06 song | 40 s (network 23 s, model loading 1.2 s) |

The Swift stems match the Python ones (20–27 dB) once aligned: AVAudioFile skips the MP3
encoder delay (528 samples), torchaudio doesn't.

**Careful:** the model is copied to `Largo/Demucs.mlpackage` (ignored by git). As long as it's
there, *every* build includes it – also on `main`. Delete it before archiving for the App Store.

## Open questions

1. **Quality by ear** – especially guitar and piano from the 6-stem model. Guitar and keys
   separately are a must (owner is a guitarist), so the app now uses `htdemucs_6s` (74 MB).
   If those stems aren't good enough, newer (bigger, slower) models would need their own test.
2. **iPhone speed** – 40 s for a 4-minute song (6× real time): fine for a one-time step per song. The 16 s outside the network (reading, STFT, writing WAVs) should shrink in an optimized build.
3. **Neural Engine** – would save battery; needs the overflow found and fixed (e.g. keep the
   normalization/attention layers in fp32).
4. **Delivery** – 100 MB in the app, or downloaded on first use (Background Assets).
