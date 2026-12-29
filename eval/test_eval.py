"""Checks the evaluation logic on synthetic data. No model or macOS needed."""

import csv
import json
import pathlib
import re

import numpy as np
import pytest
import soundfile as sf

import make_manifest
import score_asr
import speaker_eval as se
from common import bootstrap_ci

REPO = pathlib.Path(__file__).resolve().parent.parent
CORE = REPO / "Sources/CrewUpCore"
BENCH = REPO / "eval/asr-bench"


def swift_number(path, name):
    match = re.search(rf"\b{name}\b[^=\n]*=\s*([\d._]+)", (CORE / path).read_text())
    return float(match.group(1).replace("_", ""))


def test_constants_match_the_app():
    embedder, monitor = "AntiCheat/SpeakerEmbedder.swift", "AntiCheat/AudioAnomalyMonitor.swift"
    assert swift_number(embedder, "windowSamples") == se.WINDOW
    assert swift_number(embedder, "similarityThreshold") == se.SHIPPED_THRESHOLD
    assert swift_number(monitor, "rmsThreshold") == se.RMS_GATE
    assert swift_number(monitor, "voiceMismatchConsecutiveWindows") == se.CONSECUTIVE


def test_benchmark_covers_the_app_catalog():
    catalog = (CORE / "Interview/ASRModelCatalog.swift").read_text()
    bench = (BENCH / "Sources/ASRBench/ASRBench.swift").read_text()
    ids = re.findall(r'\bid: "([^"]+)"', catalog)
    assert len(ids) == 12 and all(f'"{i}"' in bench for i in ids)
    assert all(f'"{v}"' in bench for v in re.findall(r'whisperModelName: "([^"]+)"', catalog))
    assert score_asr.BASELINE == ids[0]


def test_benchmark_pins_the_app_versions():
    pins = {p["identity"]: p["state"] for p in json.loads((REPO / "Package.resolved").read_text())["pins"]}
    package = (BENCH / "Package.swift").read_text()
    assert pins["speech-swift"]["revision"] in package
    assert f'exact: "{pins["whisperkit"]["version"]}"' in package
    bench = json.loads((BENCH / "Package.resolved").read_text())["pins"]
    assert {p["identity"]: p["state"]["revision"] for p in bench} == {k: s["revision"] for k, s in pins.items()}


def test_benchmark_name_does_not_clash_with_speech_swift():
    # speech-swift has its own "asr-bench" executable, built into the same folder.
    assert re.search(r'executableTarget\(\s*name: "crewup-asr-bench"', (BENCH / "Package.swift").read_text())


@pytest.mark.parametrize("scores,expected", [
    ([0.1, 0.9, 0.1, 0.9], False), ([0.9, 0.1, 0.1], True), ([0.4, 0.4], False)])
def test_finding_needs_two_low_windows_in_a_row(scores, expected):
    assert se.raises_finding(np.array(scores), 0.4) is expected


def test_quiet_audio_is_gated_out():
    loud = np.full(se.WINDOW, 0.1, np.float32)
    assert len(se.gated_windows(np.concatenate([loud, loud * 0.01, loud]))) == 2


def test_noise_is_mixed_at_the_requested_ratio():
    rng = np.random.default_rng(1)
    speech, noise = rng.normal(0, 0.1, 50_000), rng.normal(0, 0.7, 9_000)
    added = se.add_noise(speech, noise, 10, rng) - speech
    assert 10 * np.log10(np.mean(speech ** 2) / np.mean(added ** 2)) == pytest.approx(10, abs=1e-6)


def fake_speakers(n, spread):
    rng = np.random.default_rng(3)
    unit = lambda v: v / np.linalg.norm(v, axis=-1, keepdims=True)
    centres = unit(rng.normal(size=(n, 32)))
    return [{"speaker": str(i), "group": "ab"[i % 2],
             "baseline": unit(c + spread * rng.normal(size=32)),
             "probes": unit(c + spread * rng.normal(size=(20, 32)))} for i, c in enumerate(centres)]


def test_separable_speakers_score_perfectly_and_overlap_does_not():
    easy = se.evaluate(fake_speakers(20, 0.01), 0.01, 0)
    assert all(easy["thresholds"][1][m] < 0.02 for m in se.METRICS)
    hard = se.evaluate(fake_speakers(20, 0.25), 0.01, 0)
    assert hard["calibration_equal_error_rate"] > easy["calibration_equal_error_rate"]
    assert easy["calibration_speakers"] == easy["test_speakers"] == 10
    assert "Voice-match evaluation" in se.markdown(hard)


def test_chosen_cutoff_respects_the_target():
    scored = se.score(fake_speakers(20, 0.25))
    t = se.choose_thresholds(scored, 0.05)["low_false_alarm"]
    assert se.rate([se.window_false_alarm(s, t) for s in scored]) <= 0.05


def test_speaker_pipeline_reads_audio_and_never_probes_the_baseline_clip(tmp_path):
    rng = np.random.default_rng(0)
    rows = []
    for s, hz in enumerate([120, 180, 240, 300]):
        for c in range(3):
            path = tmp_path / f"{s}-{c}.wav"
            t = np.arange(7 * 16_000) / 16_000
            sf.write(path, 0.2 * np.sin(2 * np.pi * hz * t) + rng.normal(0, 0.01, len(t)), 16_000)
            rows.append({"id": path.stem, "path": str(path), "speaker": str(s), "group": "g", "duration": 7.0})

    def embed(window):
        assert len(window) == se.WINDOW
        spectrum = np.abs(np.fft.rfft(window))[:1500].reshape(-1, 10).sum(1)
        return spectrum / np.linalg.norm(spectrum)

    speakers, skipped = se.embed_speakers(rows, embed, max_windows=20)
    assert not skipped and [len(s["probes"]) for s in speakers] == [4] * 4
    assert se.evaluate(speakers, 0.01, 0)["thresholds"][0]["session_miss"] == 0


def test_svarah_join_drops_ambiguous_clips(tmp_path):
    clips = [("a.wav", 1.5, "hello there"), ("b.wav", 2.0, "same"), ("c.wav", 2.0, "same")]
    (tmp_path / "svarah_manifest.json").write_text("\n".join(
        json.dumps({"audio_filepath": f"audio/{n}", "duration": d, "text": t}) for n, d, t in clips))
    with open(tmp_path / "meta_speaker_stats.csv", "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["speaker_id", "duration", "text", "primary_language"])
        w.writerows([("s1", 1.5, "hello there", "Tamil"), ("s2", 2.0, "same", "Odia"), ("s3", 2.0, "same", "Odia")])
    rows = make_manifest.svarah_rows(tmp_path, "primary_language")
    assert [(r["id"], r["speaker"], r["group"]) for r in rows] == [("a", "s1", "Tamil")]


@pytest.mark.parametrize("ref,hyp,errors", [
    ("a b c", "a b c", 0), ("a b c", "a x c", 1), ("a b c", "a c", 1), ("a", "a b c", 2), ("a b", "", 2)])
def test_word_errors(ref, hyp, errors):
    assert score_asr.word_errors(ref.split(), hyp.split()) == errors


def asr_run(model, texts):
    return [{"type": "clip", "id": str(i), "text": t, "error": None, "audio_seconds": 4.0, "compute_seconds": 1.0}
            for i, t in enumerate(texts)] + [
        {"type": "model", "model": model, "load_seconds": 1.0, "peak_memory_mb": 100.0}]


def test_asr_table():
    manifest = [{"id": str(i), "speaker": str(i), "group": "g", "text": "Twenty two colours, please!"} for i in range(4)]
    good = score_asr.summarize(manifest, asr_run(score_asr.BASELINE, ["22 colors please"] * 4))
    bad = score_asr.summarize(manifest, asr_run("other", ["22 colors"] * 4))
    assert good["wer"] == 0 and bad["wer"] == pytest.approx(1 / 3) and good["speed"] == 4
    table = score_asr.markdown([good, bad])
    assert "| default |" in table and "+33.3" in table


def test_incomplete_asr_run_is_rejected():
    manifest = [{"id": str(i), "speaker": "s", "group": "g", "text": "hi"} for i in range(2)]
    with pytest.raises(SystemExit):
        score_asr.summarize(manifest, asr_run("m", ["hi"]))


def test_bootstrap_brackets_the_mean():
    lo, hi = bootstrap_ci(list(range(100)), np.mean)
    assert lo < 49.5 < hi and np.isnan(bootstrap_ci([1], np.mean)[0])
