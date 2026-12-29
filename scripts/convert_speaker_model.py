#!/usr/bin/env python3
"""
Convert speechbrain ECAPA-TDNN (spkrec-ecapa-voxceleb) → CoreML .mlpackage.

The exported model takes a RAW WAVEFORM — a fixed 3-second window of 16 kHz
mono float32, shape [1, 48000] — and returns a 192-dim speaker embedding.
The mel-filterbank frontend and sentence-level mean normalisation are traced
into the model, so Swift does no DSP: capture 3 s of voiced audio, run the
model, L2-normalise, cosine-compare (see SpeakerEmbedder.swift).

Setup (one-time):
    /Applications/Xcode.app/Contents/Developer/usr/bin/python3 -m venv .venv-speaker
    .venv-speaker/bin/pip install "torch==2.8.0" "torchaudio==2.8.0" \
        "coremltools>=8.0" "numpy<2" speechbrain

Run:
    .venv-speaker/bin/python scripts/convert_speaker_model.py
    → scripts/EcapaTDNN.mlpackage
    → Tests/CrewUpCoreTests/Fixtures/speaker_golden.json

IMPORTANT: coremltools must be imported BEFORE speechbrain. speechbrain 1.x
installs lazy-import stubs (k2, etc.) that raise from __getattr__ when
coremltools' import machinery walks loaded modules via traceback/linecache.
"""

import json
import pathlib
import sys
import warnings

warnings.filterwarnings("ignore")

import coremltools as ct  # noqa: E402  (must precede speechbrain — see header)
import numpy as np        # noqa: E402
import torch              # noqa: E402
from speechbrain.inference.speaker import EncoderClassifier  # noqa: E402

SCRIPT_DIR = pathlib.Path(__file__).parent
REPO = SCRIPT_DIR.parent
SAMPLE_RATE = 16_000
WINDOW_SECONDS = 3.0
N_SAMPLES = int(SAMPLE_RATE * WINDOW_SECONDS)  # 48_000

# ── Load the pretrained pipeline ────────────────────────────────────────────

print("Step 1/5  Downloading/loading speechbrain/spkrec-ecapa-voxceleb …")
classifier = EncoderClassifier.from_hparams(
    source="speechbrain/spkrec-ecapa-voxceleb",
    savedir=str(SCRIPT_DIR / ".speechbrain-cache"),
    run_opts={"device": "cpu"},
)
classifier.eval()

fbank = classifier.mods.compute_features
norm = classifier.mods.mean_var_norm
emb = classifier.mods.embedding_model
print(f"  Fbank: {type(fbank).__name__}, norm: type={norm.norm_type} std={norm.std_norm}")
assert norm.norm_type == "sentence" and not norm.std_norm, (
    "Wrapper inlines sentence mean-subtraction; hparams changed upstream — update the wrapper."
)

# ── Full pipeline wrapper: waveform → embedding ─────────────────────────────


class FullPipeline(torch.nn.Module):
    """waveform [1, N] → L2-unnormalised embedding [1, 192].

    Inlines InputNormalization(sentence, mean-only) as a mean-subtraction so
    the traced graph has no data-dependent control flow.
    """

    def __init__(self, fbank_mod, emb_mod):
        super().__init__()
        self.fbank = fbank_mod
        self.emb = emb_mod

    def forward(self, wav):
        feats = self.fbank(wav)                            # [1, T, 80]
        feats = feats - feats.mean(dim=1, keepdim=True)    # sentence mean norm
        return self.emb(feats).squeeze(1)                  # [1, 192]


pipeline = FullPipeline(fbank, emb).eval()

print("Step 2/5  Tracing …")
dummy = torch.zeros(1, N_SAMPLES)
with torch.no_grad():
    traced = torch.jit.trace(pipeline, dummy)
print("  TorchScript trace OK.")

# ── Convert ──────────────────────────────────────────────────────────────────

print("Step 3/5  Converting to CoreML (this exercises STFT support) …")
mlmodel = ct.convert(
    traced,
    inputs=[ct.TensorType(name="waveform", shape=(1, N_SAMPLES))],
    outputs=[ct.TensorType(name="embedding")],
    minimum_deployment_target=ct.target.macOS14,
    compute_units=ct.ComputeUnit.ALL,
    convert_to="mlprogram",
)

mlmodel.author = "speechbrain spkrec-ecapa-voxceleb, CoreML conversion by Crew Up"
mlmodel.license = "Apache-2.0"
mlmodel.short_description = (
    "ECAPA-TDNN speaker embedding. Input: 3 s of 16 kHz mono float32 "
    "waveform [1, 48000]. Output: 192-dim embedding (L2-normalise before "
    "cosine comparison). Includes the mel-filterbank frontend."
)

out_path = SCRIPT_DIR / "EcapaTDNN.mlpackage"
mlmodel.save(str(out_path))
size_mb = sum(f.stat().st_size for f in out_path.rglob("*") if f.is_file()) / 1e6
print(f"  Saved {out_path}  ({size_mb:.1f} MB)")

# ── Numeric validation: CoreML vs PyTorch ───────────────────────────────────


def synth_voice(f0: float, harmonics, seed: int) -> np.ndarray:
    """Deterministic voice-like waveform: harmonic stack + AM + seeded noise."""
    rng = np.random.default_rng(seed)
    t = np.arange(N_SAMPLES) / SAMPLE_RATE
    wav = np.zeros(N_SAMPLES)
    for k, amp in enumerate(harmonics, start=1):
        wav += amp * np.sin(2 * np.pi * f0 * k * t)
    wav *= 0.6 + 0.4 * np.sin(2 * np.pi * 3.1 * t)   # syllable-ish AM
    wav += 0.01 * rng.standard_normal(N_SAMPLES)
    return (0.3 * wav / np.abs(wav).max()).astype(np.float32)


def l2(v: np.ndarray) -> np.ndarray:
    return v / np.linalg.norm(v)


voice_a = synth_voice(120.0, [1.0, 0.6, 0.4, 0.25, 0.1], seed=7)
voice_a2 = synth_voice(118.0, [1.0, 0.55, 0.42, 0.22, 0.12], seed=8)  # same-ish voice
voice_b = synth_voice(235.0, [1.0, 0.2, 0.7, 0.05, 0.3], seed=9)      # different voice

print("Step 4/5  Validating CoreML vs PyTorch …")
results = {}
for name, wav in [("a", voice_a), ("a2", voice_a2), ("b", voice_b)]:
    with torch.no_grad():
        pt = pipeline(torch.from_numpy(wav).unsqueeze(0)).numpy()[0]
    cm = mlmodel.predict({"waveform": wav.reshape(1, -1)})["embedding"].reshape(-1)
    agree = float(np.dot(l2(pt), l2(cm)))
    results[name] = {"wav": wav, "pt": pt, "cm": cm}
    print(f"  voice {name}: torch↔coreml cosine = {agree:.6f}")
    assert agree > 0.999, f"CoreML diverges from PyTorch on voice {name}: {agree}"

print(f"  same-voice sim (torch) = {float(np.dot(l2(results['a']['pt']), l2(results['a2']['pt']))):.4f}")
print(f"  diff-voice sim (torch) = {float(np.dot(l2(results['a']['pt']), l2(results['b']['pt']))):.4f}")
# Golden scalars use the CoreML embeddings, matching what's actually stored
# below and what Swift will recompute from — keeps the fixture internally
# consistent (dotting the stored vectors reproduces these numbers exactly).
sim_same = float(np.dot(l2(results["a"]["cm"]), l2(results["a2"]["cm"])))
sim_diff = float(np.dot(l2(results["a"]["cm"]), l2(results["b"]["cm"])))
print(f"  same-voice sim (coreml) = {sim_same:.4f}, different-voice sim (coreml) = {sim_diff:.4f}")

# ── Golden vectors for the Swift tests ──────────────────────────────────────

print("Step 5/5  Writing golden vectors …")
fixtures = REPO / "Tests" / "CrewUpCoreTests" / "Fixtures"
fixtures.mkdir(parents=True, exist_ok=True)
golden = {
    "sampleRate": SAMPLE_RATE,
    "windowSamples": N_SAMPLES,
    "embeddingDim": int(results["a"]["pt"].shape[0]),
    "voices": {
        name: {
            "waveform": [round(float(x), 6) for x in r["wav"]],
            # CoreML output is ground truth for Swift (same runtime).
            "embedding": [float(x) for x in l2(r["cm"])],
        }
        for name, r in results.items()
    },
    "sameVoiceCosine": sim_same,
    "differentVoiceCosine": sim_diff,
}
golden_path = fixtures / "speaker_golden.json"
golden_path.write_text(json.dumps(golden))
print(f"  Wrote {golden_path}  ({golden_path.stat().st_size / 1e6:.1f} MB)")

print(f"""
Done.
  Model:  {out_path}
  Golden: {golden_path}

Next: copy EcapaTDNN.mlpackage into Sources/CrewUp/Models/ (bundled like
MobileFaceNet.mlpackage) and run swift test.
""")
