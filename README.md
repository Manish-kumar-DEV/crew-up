# Crew Up

Native macOS, anti-cheat **first-round screening interview** — Phase 1 of a fair
hiring platform. The bet: an AI overlay (Cluely, Interview Coder, …) can hand a
candidate a strong *first* answer, but it can't carry a live follow-up on what
they just said, and it can't hide from OS-layer integrity checks. This slice
proves both.

![Pre-flight readiness check, showing live anti-cheat detections](docs/screenshots/02-preflight.png)
*The pre-flight wizard mid-scan on a real machine — it's flagging a virtual
camera/mic (Camo), a second display, and a Bluetooth peripheral, all in real
time before the candidate can start.*

## What's here (Phase 1 vertical slice)

- **OS-layer integrity monitoring** — polls for known overlay tools, active
  screen recording/sharing, secondary displays, virtual-machine sessions,
  virtual camera/microphone devices, and connected Bluetooth peripherals
  (an audio-coaching channel headphones would open), and republishes a live
  integrity score. `CaptureHiddenWindowDetector` catches windows explicitly
  hidden from screen capture — the same trick this app's own window uses
  defensively (see `WindowSharingPreventer`).
- **Pre-flight readiness wizard** — turns the setup checks into a staged
  pass / warn / blocked checklist gating the *full* environment detector set
  before a candidate can begin, not just informational badges shown during
  the interview.
- **Kiosk lockdown during the interview** — hidden traffic-lights, a
  non-resizable screen-filling window, and macOS presentation options that
  suppress Dock/menu-bar/app-switching/force-quit while a session is live.
  Confine, as a complement to detect-and-score — macOS user space can't trap
  Cmd-Q or a hard power-off without a system extension, so this raises the
  cost of leaving while focus-loss/gaze detection stays the backstop.
- **Adaptive screening interview** — Claude (`claude-sonnet-4-6`) generates one
  opener per competency and a *live follow-up grounded in the candidate's own
  answer*. Degrades to deterministic questions offline.
- **Speaker-embedding voice diarization** — a CoreML ECAPA-TDNN model
  (192-dim speaker embedding, mel-frontend traced into the graph) enrolls a
  3-second voice baseline at setup and compares it against the candidate's
  answers throughout the interview, flagging a second voice answering on
  their behalf, independent of face-based checks. Until it is calibrated, a
  mismatch leads to human review, never an automatic reject.
- **On-device transcription — a 12-model ASR picker, not a single fixed
  engine.** `MicrophoneTranscriber` streams live audio through a
  user-selectable on-device model: Parakeet EOU 120M (CoreML INT8, the
  default, live word-by-word with automatic end-of-utterance detection),
  Nemotron 3.5 (76 languages, streaming), Parakeet TDT v3, **Qwen3-ASR 0.6B
  (MLX, 4-bit)**, Omnilingual 300M (1,672 languages), and 7 WhisperKit models
  from Tiny to Large v3 — mixing CoreML and MLX backends depending on the
  model. All run fully offline after their one-time download.
- **Screening report** — knowledge score, integrity score, recommendation
  (advance / review / reject), written summary, and transcript, cryptographically
  signed on-device (Ed25519 via CryptoKit) so a report can't be forged after
  the fact.

## Architecture

```
CrewUpCore (library, unit-tested)
├── Models/        Role, Question, Answer, Exchange, ScreeningReport
├── AntiCheat/     IntegrityDetector protocol + detectors, IntegrityMonitor,
│                  PreflightEvaluator, VisionProctor, SpeakerEmbedder, scoring
└── Interview/     ClaudeClient (raw /v1/messages), MicrophoneTranscriber,
                   InterviewEngine, InterviewViewModel, ReportSigner/Uploader
CrewUp (executable) — SwiftUI app shell, WindowLockdown, WindowSharingPreventer
```

The desktop app is the moat (OS-layer anti-cheat + on-device AI); the
multi-tenant platform, portfolios, and job board are deliberately **Phase 2**.

## Platform (Phase 2, slice 1)

[`crewup-server`](https://github.com/Manish-kumar-DEV/crewup-server) is a small
FastAPI backend that issues session codes in the exact wire format this app
decodes, accepts the signed reports this app uploads, and serves an overlay
blocklist. It exists to answer one question about the split: can a native
Swift client and a Python backend actually agree on a signature format and a
JSON wire format without a shared library? Verified empirically, not assumed
— a real Ed25519 signature generated with Swift's `CryptoKit` was checked
against Python's `cryptography` library, and a full round-trip test (real
`SessionToken.decode`, real `ReportSigner`, real `ReportUploader`, against a
live server) caught a genuine interop bug before it could ship: Swift's
`UUID.uuidString` always encodes uppercase, but session IDs are stored
lowercase, so every real upload's `sessionID` failed a naive lookup. Fixed
server-side, with a regression test pinning it down.

## Build & run

Requires **macOS 26** (for on-device `SpeechAnalyzer`-class APIs and the
bundled ASR models) and Xcode 26 toolchain.

```sh
swift build
swift test

# Dev (typed answers; voice/camera need the bundle for TCC permission):
swift run CrewUp

# Bundled app (enables spoken answers + mic/camera/speech permission prompts):
scripts/build-app.sh          # produces dist/CrewUp.app (ad-hoc signed)
open dist/CrewUp.app
```

### API key

`ANTHROPIC_API_KEY` is resolved in this order (see `DotEnv.swift`):
1. process environment — `ANTHROPIC_API_KEY=sk-ant-... swift run CrewUp`
2. `.env` in the project root (for `swift run`) — copy `.env.example`
3. `~/.crewup/.env` (for the bundled `.app`, which can't see your shell env)

Without a key the app still runs end-to-end using offline fallback questions and
the local heuristic scorer.

> **Voice/camera answers require the bundle.** `swift run` has no bundle
> identity, so macOS won't grant microphone/camera/speech-recognition
> permission. Run `dist/CrewUp.app` to record spoken answers and use the
> vision proctor. The user-space anti-cheat detectors (apps, displays, window
> list, VM, virtual devices, Bluetooth) work either way; screen-recording-grade
> detection and tamper resistance want an Endpoint Security system extension
> later.

## Model choice

- **Transcription** — the 12-model on-device ASR catalog above
  (`MicrophoneTranscriber.swift`, `ASRModelCatalog.swift`), selected per
  session and downloaded on demand; nothing leaves the device.
- **Scoring & questions** — Claude (`claude-sonnet-4-6`) with adaptive
  thinking via raw HTTP (`POST /v1/messages`) — Swift has no official
  Anthropic SDK. See `ClaudeClient.swift`. Falls back to a deterministic
  local heuristic (`LocalAI.swift`) when no API key is configured.
- **Face/voice identity** — CoreML models converted from PyTorch
  (MobileFaceNet, ECAPA-TDNN) and cross-validated against golden vectors
  from the original Python runs, so the conversion itself is tested, not
  just the surrounding Swift plumbing.

## Evaluation

[`eval/`](eval/) measures the voice-match check and the speech models on real,
Indian-accented speech, with confidence intervals. Results are not published
yet; the voice-match cutoff stays a placeholder until they are.

## Known gaps

Documented here rather than glossed over — see `DECISIONS.md` for the full,
dated history behind each of these:

- **Voice-mismatch `similarityThreshold` (0.40) is an uncalibrated
  placeholder.** The fixture voices used to derive it are synthetic; it
  needs calibration against real sessions. Until then, neither it nor the
  AI-generated-answer check can cause an automatic reject; those cases go to
  human review.
- **Endpoint Security system extension** — screen-recording-grade detection
  and real tamper resistance are a distinct, larger piece of work; the
  current detectors are user-space and can, in principle, be evaded by
  someone willing to attack the detector itself rather than just the
  interview.
- **Live human proctor + a phone-as-second-camera** (CodeTantra-style) is
  scoped but deliberately deferred — 100% greenfield (signaling/TURN,
  WebRTC with no official Swift package, a proctor console), needs its own
  go/no-go before any code.
