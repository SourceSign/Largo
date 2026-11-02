"""Mixes the stems of a song back together without some of them, like muting in the app.

    .venv/bin/python mute_mix.py <stem folder> <stem to mute> [<stem to mute> ...]
"""
import sys
from pathlib import Path

import soundfile as sf

folder = Path(sys.argv[1])
muted = set(sys.argv[2:])
mix, rate = None, None
for file in sorted(folder.glob("*.wav")):
    if file.stem in muted or file.stem.startswith("without"):
        continue
    audio, rate = sf.read(file)
    mix = audio if mix is None else mix + audio
out = folder / f"without {' + '.join(sorted(muted))}.wav"
sf.write(out, mix, rate)
print(out)
