#!/usr/bin/env python3
"""Measure Crew Up's voice-match check on real speakers.

Mirrors the app: the first 3 s of one recording becomes the baseline
(VoiceEnrollmentRecorder), later audio passes an RMS gate and is compared in
3 s windows (AudioAnomalyMonitor), and two low windows in a row raise a
finding. Runs the same EcapaTDNN.mlpackage the app ships, so it needs macOS.

    python speaker_eval.py data/svarah.jsonl --out results/speaker

Speakers are split into two halves. Cutoffs are chosen on the calibration half
and every reported number comes from the other half.
"""

import argparse
import json
import pathlib
from collections import defaultdict

import numpy as np

from common import SAMPLE_RATE, bootstrap_ci, load_audio, read_jsonl

REPO = pathlib.Path(__file__).resolve().parent.parent
MODEL = REPO / "Sources/CrewUp/Models/EcapaTDNN.mlpackage"
GOLDEN = REPO / "Tests/CrewUpCoreTests/Fixtures/speaker_golden.json"

# Values copied from the app. test_eval.py fails if they drift apart.
WINDOW = 3 * SAMPLE_RATE        # SpeakerEmbedder.windowSamples
SHIPPED_THRESHOLD = 0.40        # SpeakerEmbedder.similarityThreshold
RMS_GATE = 0.015                # AudioAnomalyMonitor.rmsThreshold
CONSECUTIVE = 2                 # AudioAnomalyMonitor.voiceMismatchConsecutiveWindows
CHUNK = 1365                    # one 4096-frame tap at 48 kHz, resampled to 16 kHz


def coreml_embedder():
    import coremltools as ct

    model = ct.models.MLModel(str(MODEL))

    def embed(window):
        out = model.predict({"waveform": window.reshape(1, -1).astype(np.float32)})
        v = np.asarray(out["embedding"]).reshape(-1)
        return v / np.linalg.norm(v)

    for name, voice in json.loads(GOLDEN.read_text())["voices"].items():
        agreement = float(np.dot(embed(np.array(voice["waveform"])), voice["embedding"]))
        if agreement < 0.999:
            raise SystemExit(f"model disagrees with golden voice {name}: {agreement:.4f}")
    return embed


def add_noise(audio, noise, snr_db, rng):
    """Mix a random stretch of `noise` into `audio` at the given SNR."""
    start = rng.integers(0, len(noise))
    bed = np.take(noise, np.arange(start, start + len(audio)), mode="wrap")
    power = np.mean(audio ** 2) / max(np.mean(bed ** 2), 1e-12)
    return audio + bed * np.sqrt(power / 10 ** (snr_db / 10))


def gated_windows(audio):
    """Drop quiet chunks, then cut 3 s windows, as the app does live."""
    chunks = [audio[i:i + CHUNK] for i in range(0, len(audio), CHUNK)]
    voiced = [c for c in chunks if np.sqrt(np.mean(c ** 2)) > RMS_GATE]
    stream = np.concatenate(voiced) if voiced else np.zeros(0, np.float32)
    return [stream[i:i + WINDOW] for i in range(0, len(stream) - WINDOW + 1, WINDOW)]


def embed_speakers(rows, embed, max_windows, noise=None, snr_db=None):
    """Per speaker: a baseline from one clip and probe windows from the others."""
    clips = defaultdict(list)
    for row in rows:
        clips[row["speaker"]].append(row)

    speakers, skipped = [], []
    rng = np.random.default_rng(0)
    for name in sorted(clips):
        items = sorted(clips[name], key=lambda r: r["id"])
        baseline_clip = next((r for r in items if r["duration"] >= 3.0), None)
        if baseline_clip is None:
            skipped.append(name)
            continue
        baseline = load_audio(baseline_clip["path"])
        probe_audio = []
        for row in items:
            if row is baseline_clip:
                continue
            probe_audio.append(load_audio(row["path"]))
            # Quiet chunks are dropped later, so gather more than is needed.
            if sum(map(len, probe_audio)) > 3 * max_windows * WINDOW:
                break
        if len(baseline) < WINDOW or not probe_audio:
            skipped.append(name)
            continue
        probes = np.concatenate(probe_audio)
        if noise is not None:
            # Setup happens in the same room, so the baseline is noisy too.
            baseline = add_noise(baseline, noise, snr_db, rng)
            probes = add_noise(probes, noise, snr_db, rng)
        windows = gated_windows(probes)[:max_windows]
        if len(windows) < CONSECUTIVE:
            skipped.append(name)
            continue
        speakers.append({
            "speaker": name, "group": baseline_clip["group"],
            "baseline": embed(baseline[:WINDOW]),
            "probes": np.stack([embed(w) for w in windows]),
        })
        print(f"  {len(speakers)} speakers embedded", end="\r", flush=True)
    print()
    return speakers, skipped


def split_speakers(speakers, seed):
    """Half for calibration, half for testing, balanced within each group."""
    rng = np.random.default_rng(seed)
    groups = defaultdict(list)
    for s in speakers:
        groups[s["group"]].append(s)
    calibration, test = [], []
    for g in sorted(groups):
        for i in rng.permutation(len(groups[g])):
            smaller = calibration if len(calibration) <= len(test) else test
            smaller.append(groups[g][i])
    return calibration, test


def score(speakers):
    """For each enrolled speaker: own-voice scores, and one array per impostor."""
    return [{
        "speaker": s["speaker"], "group": s["group"],
        "same": s["probes"] @ s["baseline"],
        "other": [o["probes"] @ s["baseline"] for o in speakers if o is not s],
    } for s in speakers]


def raises_finding(similarities, threshold):
    run = 0
    for low in similarities < threshold:
        run = run + 1 if low else 0
        if run >= CONSECUTIVE:
            return True
    return False


# Each metric returns (errors, trials) for one enrolled speaker.


def window_false_alarm(s, t):
    return int(np.sum(s["same"] < t)), len(s["same"])


def window_miss(s, t):
    return sum(int(np.sum(o >= t)) for o in s["other"]), sum(map(len, s["other"]))


def session_false_alarm(s, t):
    return int(raises_finding(s["same"], t)), 1


def session_miss(s, t):
    return sum(not raises_finding(o, t) for o in s["other"]), len(s["other"])


def rate(counts):
    return sum(e for e, _ in counts) / sum(n for _, n in counts)


def choose_thresholds(scored, target):
    """Equal-error cutoff, and the highest cutoff that wrongly marks at most
    `target` of honest windows."""
    same = np.sort(np.concatenate([s["same"] for s in scored]))
    other = np.sort(np.concatenate([o for s in scored for o in s["other"]]))
    candidates = np.unique(np.concatenate([same, other]))
    false_alarm = np.searchsorted(same, candidates, side="left") / len(same)
    miss = 1 - np.searchsorted(other, candidates, side="left") / len(other)
    i = int(np.argmin(np.abs(false_alarm - miss)))
    within = candidates[false_alarm <= target]
    return {
        "equal_error": float(candidates[i]),
        "equal_error_rate": float((false_alarm[i] + miss[i]) / 2),
        "low_false_alarm": float(within[-1]),
    }


METRICS = {
    "window_false_alarm": window_false_alarm,
    "window_miss": window_miss,
    "session_false_alarm": session_false_alarm,
    "session_miss": session_miss,
}


def evaluate(speakers, target, seed):
    calibration, test = split_speakers(speakers, seed)
    if min(len(calibration), len(test)) < 2:
        raise SystemExit("need at least 4 usable speakers (30+ for meaningful numbers)")
    chosen = choose_thresholds(score(calibration), target)
    scored = score(test)

    thresholds = {
        "shipped": SHIPPED_THRESHOLD,
        "equal error": chosen["equal_error"],
        f"{target:.0%} false alarm": chosen["low_false_alarm"],
    }
    rows = []
    for name, t in thresholds.items():
        row = {"name": name, "threshold": t}
        for metric, fn in METRICS.items():
            counts = [fn(s, t) for s in scored]
            row[metric] = rate(counts)
            row[metric + "_ci"] = bootstrap_ci(counts, rate)
        rows.append(row)

    groups = defaultdict(list)
    for s in scored:
        groups[s["group"]].append(s)
    return {
        "calibration_speakers": len(calibration), "test_speakers": len(test),
        "median_probe_seconds": float(np.median([3 * len(s["same"]) for s in scored])),
        "calibration_equal_error_rate": chosen["equal_error_rate"],
        "thresholds": rows,
        "groups_at_shipped": [{
            "group": g, "speakers": len(m),
            "window_false_alarm": rate([window_false_alarm(s, SHIPPED_THRESHOLD) for s in m]),
            "session_false_alarm": rate([session_false_alarm(s, SHIPPED_THRESHOLD) for s in m]),
        } for g, m in sorted(groups.items())],
    }


def markdown(result):
    def cell(row, metric):
        lo, hi = row[metric + "_ci"]
        return f"{row[metric]:.1%} ({lo:.1%} to {hi:.1%})"

    lines = [
        "# Voice-match evaluation", "",
        f"{result['test_speakers']} test speakers, none used to choose a cutoff "
        f"({result['calibration_speakers']} calibration speakers). "
        f"Median {result['median_probe_seconds']:.0f} s of speech checked per speaker. "
        "Brackets are 95% intervals from resampling enrolled speakers.", "",
        "| Cutoff | Value | Honest window marked | Impostor window missed | Honest candidate flagged | Impostor never flagged |",
        "|---|---|---|---|---|---|",
    ]
    for r in result["thresholds"]:
        lines.append(f"| {r['name']} | {r['threshold']:.3f} | " + " | ".join(cell(r, m) for m in METRICS) + " |")
    lines += ["", "## At the shipped cutoff, by group", "",
              "| Group | Speakers | Honest window marked | Honest candidate flagged |", "|---|---|---|---|"]
    for g in result["groups_at_shipped"]:
        lines.append(f"| {g['group']} | {g['speakers']} | {g['window_false_alarm']:.1%} | {g['session_false_alarm']:.1%} |")
    lines += ["", "Groups with only a few speakers are anecdotes, not findings."]
    return "\n".join(lines) + "\n"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("manifest")
    ap.add_argument("--out", required=True, help="output path without extension")
    ap.add_argument("--max-windows", type=int, default=20, help="3 s windows per speaker")
    ap.add_argument("--target", type=float, default=0.01, help="acceptable rate of honest windows marked")
    ap.add_argument("--noise", help="16 kHz recording of room noise to mix in")
    ap.add_argument("--snr", type=float, default=10.0, help="speech-to-noise ratio in dB, with --noise")
    ap.add_argument("--seed", type=int, default=0)
    args = ap.parse_args()

    speakers, skipped = embed_speakers(
        read_jsonl(args.manifest), coreml_embedder(), args.max_windows,
        load_audio(args.noise) if args.noise else None, args.snr)
    if skipped:
        print(f"skipped {len(skipped)} speakers with too little usable audio")
    result = evaluate(speakers, args.target, args.seed)
    result["settings"] = vars(args)
    result["skipped_speakers"] = len(skipped)

    out = pathlib.Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.with_suffix(".json").write_text(json.dumps(result, indent=2))
    out.with_suffix(".md").write_text(markdown(result))
    print(markdown(result))


if __name__ == "__main__":
    main()
