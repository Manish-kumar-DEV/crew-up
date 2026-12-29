#!/usr/bin/env python3
"""Turn asr-bench output into a word-error-rate, speed and memory table.

    python score_asr.py data/svarah-asr.jsonl results/asr/*.jsonl --out results/asr
"""

import argparse
import json
import pathlib
from collections import defaultdict

from whisper_normalizer.english import EnglishTextNormalizer

from common import bootstrap_ci, read_jsonl

BASELINE = "parakeet-eou-120m"  # the app's default model
normalize = EnglishTextNormalizer()


def word_errors(reference, hypothesis):
    """Substitutions + insertions + deletions between two word lists."""
    previous = list(range(len(hypothesis) + 1))
    for i, ref in enumerate(reference, 1):
        current = [i]
        for j, hyp in enumerate(hypothesis, 1):
            current.append(min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (ref != hyp)))
        previous = current
    return previous[-1]


def wer(pairs):
    """`pairs` is a list of (errors, reference words)."""
    words = sum(n for _, n in pairs)
    return sum(e for e, _ in pairs) / words if words else float("nan")


def summarize(manifest, run):
    clips = {r["id"]: r for r in manifest if normalize(r["text"]).split()}
    meta = next(r for r in run if r["type"] == "model")
    results = {r["id"]: r for r in run if r["type"] == "clip"}
    missing = sorted(set(clips) - set(results))
    if missing:
        raise SystemExit(f"{meta['model']}: {len(missing)} clips have no result, e.g. {missing[0]}. Rerun it.")

    by_speaker, by_group = defaultdict(lambda: [0, 0]), defaultdict(lambda: [0, 0])
    failed, audio, compute = 0, 0.0, 0.0
    for cid, clip in clips.items():
        r = results[cid]
        failed += r["error"] is not None
        reference = normalize(clip["text"]).split()
        errors = word_errors(reference, normalize(r["text"]).split())
        for bucket in (by_speaker[clip["speaker"]], by_group[clip["group"]]):
            bucket[0] += errors
            bucket[1] += len(reference)
        audio += r["audio_seconds"]
        compute += r["compute_seconds"]
    return {
        "model": meta["model"], "clips": len(clips), "failed": failed,
        "wer": wer(by_speaker.values()), "by_speaker": dict(by_speaker),
        "by_group": {g: wer([v]) for g, v in sorted(by_group.items())},
        "speed": audio / compute if compute else float("nan"),
        "load_seconds": meta["load_seconds"], "peak_memory_mb": meta["peak_memory_mb"],
    }


def difference_ci(model, baseline):
    """Interval for WER(model) - WER(baseline), resampling the same speakers in both."""
    names = sorted(model["by_speaker"])
    paired = [(model["by_speaker"][n], baseline["by_speaker"][n]) for n in names]
    return bootstrap_ci(paired, lambda s: wer([a for a, _ in s]) - wer([b for _, b in s]))


def markdown(models):
    baseline = next((m for m in models if m["model"] == BASELINE), None)
    lines = ["# Speech-to-text benchmark", "",
             f"{models[0]['clips']} clips, {len(models[0]['by_speaker'])} speakers. "
             "Brackets are 95% intervals from resampling speakers.", "",
             "| Model | Word error rate | Versus default, points | Speed, x real time | Load, s | Peak memory, MB | Failed clips |",
             "|---|---|---|---|---|---|---|"]
    for m in sorted(models, key=lambda m: m["wer"]):
        lo, hi = bootstrap_ci(list(m["by_speaker"].values()), wer)
        versus = "not run"
        if baseline is m:
            versus = "default"
        elif baseline:
            dlo, dhi = difference_ci(m, baseline)
            versus = f"{100 * (m['wer'] - baseline['wer']):+.1f} ({100 * dlo:+.1f} to {100 * dhi:+.1f})"
        lines.append(f"| {m['model']} | {m['wer']:.1%} ({lo:.1%} to {hi:.1%}) | {versus} | {m['speed']:.1f} | "
                     f"{m['load_seconds']:.1f} | {m['peak_memory_mb']:.0f} | {m['failed']} |")
    groups = sorted(models[0]["by_group"])
    if len(groups) > 1:
        lines += ["", "## Word error rate by group", "",
                  "| Model | " + " | ".join(groups) + " |", "|---" * (len(groups) + 1) + "|"]
        lines += [f"| {m['model']} | " + " | ".join(f"{m['by_group'][g]:.1%}" for g in groups) + " |" for m in models]
    return "\n".join(lines) + "\n"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("manifest")
    ap.add_argument("runs", nargs="+")
    ap.add_argument("--out", required=True, help="output path without extension")
    args = ap.parse_args()

    manifest = read_jsonl(args.manifest)
    models = [summarize(manifest, read_jsonl(path)) for path in args.runs]
    out = pathlib.Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.with_suffix(".json").write_text(json.dumps(
        [{k: v for k, v in m.items() if k != "by_speaker"} for m in models], indent=2))
    out.with_suffix(".md").write_text(markdown(models))
    print(markdown(models))


if __name__ == "__main__":
    main()
