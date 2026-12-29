"""Shared helpers: manifest I/O, audio loading, speaker-level bootstrap."""

import json
import pathlib

import numpy as np

SAMPLE_RATE = 16_000


def read_jsonl(path):
    with open(path, encoding="utf-8") as f:
        return [json.loads(line) for line in f if line.strip()]


def write_jsonl(path, rows):
    pathlib.Path(path).parent.mkdir(parents=True, exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        for row in rows:
            f.write(json.dumps(row, ensure_ascii=False) + "\n")


def load_audio(path):
    """Read a 16 kHz mono WAV/FLAC as float32. Refuses anything else, because a
    silent resample here would make results differ from the app's own pipeline."""
    import soundfile as sf

    audio, rate = sf.read(path, dtype="float32", always_2d=True)
    if rate != SAMPLE_RATE:
        raise SystemExit(
            f"{path} is {rate} Hz, expected {SAMPLE_RATE}. Convert it first:\n"
            f"  afconvert -f WAVE -d LEI16@16000 -c 1 in.wav out.wav"
        )
    return audio.mean(axis=1)


def bootstrap_ci(per_speaker, statistic, n=1000, seed=0):
    """95% interval from resampling whole speakers.

    Clips from one person are not independent, so resampling clips would give
    intervals that are far too narrow. `per_speaker` is a list with one entry
    per speaker; `statistic` maps such a list to a number.
    """
    if len(per_speaker) < 2:
        return (float("nan"), float("nan"))
    rng = np.random.default_rng(seed)
    k = len(per_speaker)
    draws = [
        statistic([per_speaker[i] for i in rng.integers(0, k, k)]) for _ in range(n)
    ]
    lo, hi = np.nanpercentile(draws, [2.5, 97.5])
    return float(lo), float(hi)
