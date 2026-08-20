# Crew Up (Expert Hire, Phase 1)

Native macOS anti-cheat screening-interview app. Slice 1 of a hiring platform:
OS-layer cheat detection + a Claude-driven adaptive interview. The desktop
anti-cheat is the moat; the multi-tenant platform and job board are Phase 2.

**Read `DECISIONS.md` before proposing architecture changes or re-opening a
past choice — settled decisions and the backlog live there (there is no git
history). Append to it when a new decision is settled.**

## Hard facts

- Swift 5.9 SwiftPM package. Requires macOS 26 + Xcode 26 (SpeechAnalyzer).
- **Not a git repository, deliberately. Never suggest `git init` or commits.**
  There is no undo — prefer targeted edits over wholesale file rewrites.
- Claude calls: raw `POST /v1/messages` in `ClaudeClient.swift` (Swift has no
  official SDK), model `claude-sonnet-4-6`. Without a key the app degrades to
  offline fallback questions + the heuristic scorer — that path must keep working.
- API key resolution (DotEnv.swift): process env → project `.env` →
  `~/.crewup/.env`. The bundled .app only sees the last one (its cwd is `/`).

## Layout

- `Sources/CrewUpCore/` — the library, unit-tested. AntiCheat/ (detectors,
  IntegrityMonitor, VisionProctor, scoring), Interview/ (ClaudeClient,
  InterviewEngine, MicrophoneTranscriber), Models/, Support/.
- `Sources/CrewUp/` — SwiftUI shell only. Logic belongs in CrewUpCore, where
  it can be tested.
- `ContentView.swift` (~1900 lines) and `VisionProctor.swift` (~1100) are
  oversized: when a task touches one, extract the section you're editing into
  its own file as part of the change. No drive-by splits of untouched code.
- `scripts/convert_face_model.py` runs in `.venv-coreml` (Python 3.9) — a
  one-off ONNX→CoreML converter, not part of the build.

## Build, run, verify

    swift build && swift test    # always, after any change
    swift run CrewUp             # dev: typed answers only (no bundle → no mic/camera TCC)
    scripts/build-app.sh         # real .app: ad-hoc signs, installs to /Applications
    open dist/CrewUp.app         # spoken answers + camera work here
    pkill -x CrewUp              # kill a running instance

Verification is tiered: `swift build` + `swift test` for every change; for
UI/camera/mic changes, additionally run the bundled app and screenshot it
(`screencapture -x /tmp/<name>.png`). Launching with the real API key and
camera is fine — no need to ask first.

## Gotchas

- `swift run` has no bundle identity → macOS denies mic/speech/camera and
  voice reports `unavailable`. Expected, not a bug. Use the bundled app.
- Qwen3-ASR (MLX) needs `mlx.metallib` next to the binary; `build-app.sh`
  builds and bundles it. Missing metallib = crash at launch.
- On this machine, real sessions legitimately flag Camo (virtual camera +
  mic), TheBoringNotch (capture-hidden window), and the second display.
  True positives from Manish's own tools — not detector bugs.
- Tests encode product policy: soft behavioural findings cap at 0.45 combined
  (review-only); only hard evidence can auto-reject. Never weaken these tests
  to make a change pass.

## Working with Manish on this repo

- He's new to Swift (Python/TS background). When a change hinges on a Swift or
  macOS concept — actor isolation, `@MainActor`, Sendable, TCC permissions —
  explain it in a line or two as you go.
- README vs code conflicts (e.g. README says MLX was dropped; Package.swift
  pulls in Qwen3ASR/MLX): don't silently fix either side. Surface the conflict
  and ask which is right.
- Style: 4-space indent; `///` doc comments that explain *why* (match the
  register of IntegrityMonitor.swift).
