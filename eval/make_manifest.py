#!/usr/bin/env python3
"""Build the JSONL manifest that both evaluations read.

One line per clip: {"id", "path", "speaker", "group", "text", "duration"}.

    # Svarah (Indian-accented English), unpacked locally
    python make_manifest.py svarah ~/data/Svarah --out data/svarah.jsonl

    # Your own recordings: one folder per speaker, optional same-name .txt
    python make_manifest.py folder ~/data/my-voices --group mine --out data/mine.jsonl
"""

import argparse
import csv
import json
import pathlib
import random
from collections import defaultdict

import soundfile as sf

from common import write_jsonl


def svarah_rows(root, group_by):
    """Join Svarah's audio manifest to its speaker table on (text, duration).

    The audio manifest has no speaker column. Clips whose key is not unique on
    either side are dropped, since a wrong speaker label would corrupt results.
    """
    def key(text, duration):
        return " ".join(text.split()), round(float(duration), 2)

    speakers = defaultdict(list)
    with open(root / "meta_speaker_stats.csv", encoding="utf-8-sig", newline="") as f:
        for row in csv.DictReader(f):
            speakers[key(row["text"], row["duration"])].append(row)

    clips = defaultdict(list)
    with open(root / "svarah_manifest.json", encoding="utf-8") as f:
        for line in f:
            if line.strip():
                clip = json.loads(line)
                clips[key(clip["text"], clip["duration"])].append(clip)

    rows, dropped = [], 0
    for k, matches in clips.items():
        meta = speakers.get(k, [])
        if len(matches) != 1 or len(meta) != 1:
            dropped += len(matches)
            continue
        clip, info = matches[0], meta[0]
        path = root / "audio" / pathlib.Path(clip["audio_filepath"]).name
        rows.append({
            "id": path.stem, "path": str(path.resolve()),
            "speaker": info["speaker_id"], "group": info[group_by] or "unknown",
            "text": clip["text"], "duration": float(clip["duration"]),
        })
    print(f"matched {len(rows)} clips to speakers, dropped {dropped} ambiguous or unmatched")
    return rows


def folder_rows(root, group):
    rows = []
    for path in sorted(p for p in root.glob("*/*") if p.suffix.lower() in {".wav", ".flac"}):
        transcript = path.with_suffix(".txt")
        rows.append({
            "id": f"{path.parent.name}/{path.stem}", "path": str(path.resolve()),
            "speaker": path.parent.name, "group": group,
            "text": transcript.read_text(encoding="utf-8").strip() if transcript.exists() else "",
            "duration": sf.info(str(path)).duration,
        })
    return rows


def limit_per_speaker(rows, n, seed):
    by_speaker = defaultdict(list)
    for row in rows:
        by_speaker[row["speaker"]].append(row)
    rng = random.Random(seed)
    return [r for s in sorted(by_speaker)
            for r in rng.sample(by_speaker[s], min(n, len(by_speaker[s])))]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("kind", choices=["svarah", "folder"])
    ap.add_argument("root", type=pathlib.Path)
    ap.add_argument("--out", required=True)
    ap.add_argument("--group", default="all", help="folder mode: label for every clip")
    ap.add_argument("--group-by", default="primary_language",
                    help="svarah mode: speaker-table column used for the breakdown")
    ap.add_argument("--per-speaker", type=int, help="random sample of clips per speaker")
    ap.add_argument("--seed", type=int, default=0)
    args = ap.parse_args()

    root = args.root.expanduser()
    rows = svarah_rows(root, args.group_by) if args.kind == "svarah" else folder_rows(root, args.group)
    if args.per_speaker:
        rows = limit_per_speaker(rows, args.per_speaker, args.seed)
    if not rows:
        raise SystemExit(f"no clips found under {root}")
    write_jsonl(args.out, rows)
    minutes = sum(r["duration"] for r in rows) / 60
    print(f"wrote {args.out}: {len(rows)} clips, {len({r['speaker'] for r in rows})} speakers, {minutes:.0f} min")


if __name__ == "__main__":
    main()
