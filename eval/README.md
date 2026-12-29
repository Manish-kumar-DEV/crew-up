# Evaluation

Two questions about the app's on-device models, answered on real speech:

1. **Voice match:** how often does it flag an honest candidate, and how often
   does it miss someone else's voice? (`speaker_eval.py`)
2. **Speech to text:** which of the 12 models should be the default, given word
   error rate, speed and memory? (`asr-bench/`, `score_asr.py`)

No results are published yet.

## Setup (macOS, Apple silicon)

```sh
cd eval
uv venv --python 3.12 .venv && source .venv/bin/activate
uv pip install -r requirements.txt
python -m pytest -q
```

Use Python 3.12. On 3.14, coremltools 9.0 installs but cannot load the speaker
model, and the tests still pass because they never load it.

## Data

[Svarah](https://huggingface.co/datasets/ai4bharat/Svarah) has 9.6 hours of
Indian-accented English from 117 speakers (CC BY 4.0). Accept its terms on
Hugging Face, download it, and unpack it outside this repo.

```sh
python make_manifest.py svarah ~/data/Svarah --out data/speaker.jsonl
python make_manifest.py svarah ~/data/Svarah --per-speaker 5 --out data/asr.jsonl
```

For your own recordings, use one folder per speaker (`make_manifest.py folder`)
and get each person's consent. Audio, manifests and embeddings stay out of git.

## Voice match

```sh
python speaker_eval.py data/speaker.jsonl --out results/speaker
python speaker_eval.py data/speaker.jsonl --noise ~/data/cafe.wav --snr 10 --out results/speaker-noisy
```

It runs the same Core ML file the app ships and copies the app's rules: a 3 s
baseline, a loudness gate, 3 s windows, and two low windows in a row to raise a
finding. Half the speakers choose the cutoffs; the other half produce every
reported number.

## Speech to text

```sh
cd asr-bench && swift build -c release --build-system native && cd ..
for m in parakeet-eou-120m parakeet-tdt-v3 whisper-small-en whisper-large-v3-turbo; do
  asr-bench/.build/release/crewup-asr-bench data/asr.jsonl $m results/asr/$m.jsonl
done
python score_asr.py data/asr.jsonl results/asr/*.jsonl --out results/asr
```

`--build-system native` avoids compiling MLX's shaders, which fails in Xcode 27
unless its Metal Toolchain component is installed.

Run the loop twice and keep the second run: the first load includes the download
and Core ML's one-off setup, which can take minutes.

`qwen3-asr-0.6b` also needs MLX's shader file beside the binary. Copy it from a
built app: `cp ../dist/CrewUp.app/Contents/MacOS/mlx.metallib asr-bench/.build/release/`.

## What these numbers don't show

- Svarah speakers are not in a job interview, and most clips from one person
  probably share a microphone. A candidate who changes headset will score worse.
- Each speaker is checked on at most 60 s of speech (`--max-windows 20`). A real
  interview has more, so honest candidates would be flagged more often than shown.
- Impostors here are random other people, not someone imitating the candidate.
- Streaming models are fed audio as fast as they accept it. The speed column is
  throughput, not the delay a candidate sees.
- Streaming models can lose the last word when a clip ends right on it, because
  the library processes only one chunk when the stream closes. The app does the same,
  but a candidate usually pauses before pressing Stop. Batch models are unaffected.
- Nemotron picks its own language, as in the app, and can write Indian-accented
  English in Devanagari. Those words count as errors.
- Peak memory excludes what macOS charges to its Neural Engine service.
