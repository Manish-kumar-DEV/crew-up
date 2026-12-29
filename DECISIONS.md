# Decisions & backlog

The project's memory. Append, don't rewrite; date every entry. Re-open a settled decision only when Manish asks.

## Settled

- **2026-06-13 — Phase 1 = the native Mac anti-cheat slice.** The moat is
  OS-layer cheat detection + adaptive follow-ups an overlay can't fake.
  Platform, portfolios, and job board are Phase 2. Keep work on the desktop
  slice unless Manish explicitly pivots.
- **2026-06-13 — Transcription = Apple SpeechAnalyzer/SpeechTranscriber**
  (on-device). This is why the deployment target is macOS 26. An
  `SFSpeechRecognizer` fallback for older macOS is possible later, not now.
- **2026-06-13 — Scoring + question generation = Claude** (`claude-sonnet-4-6`
  via raw /v1/messages), offline heuristic in `LocalAI.swift` as fallback.
  MLX custom-model scoring was considered and dropped for slice 1.
- **2026-07-03 — Penalty calibration.** Soft behavioural categories (gaze,
  focus loss, clipboard, background audio, face absent, liveness) cap at 0.45
  combined → can only route to review. Hard evidence (overlay, VM, virtual
  camera/audio, identity mismatch, second voice) keeps full weight → can
  auto-reject. Encoded in CrewUpCoreTests.
- **2026-07-03 — Second-voice detection = mouth-landmark/audio correlation**,
  a deliberate interim choice over speaker diarization (see backlog).
- **2026-07-07 — No git, deliberately.** Don't suggest init or commits.
- **2026-07-14 — Bluetooth peripheral detection added.** `BluetoothDeviceDetector`
  (IOBluetooth paired+connected enumeration) flags connected headphones/earbuds
  as an audio coaching channel. Category `.bluetoothDevice` is hard evidence
  (not in `softCategories`), severity `.medium` — presence isn't proof, so it
  warns rather than auto-rejects. Prompted by CodeTantra SEA flagging real
  headphones. CoreBluetooth was rejected: it only sees BLE peripherals it scans
  for and misses classic audio devices.
- **2026-07-14 — Pre-flight environment gate expanded.** `PreflightEvaluator`
  (CrewUpCore) turns the setup checks into a staged pass/warn/blocked checklist
  and now gates on the *full* environment detector set — VM, virtual
  camera/audio, and Bluetooth were previously detected during the interview but
  not blocking setup. `CaptureHiddenWindowDetector` is deliberately excluded
  from the gate (trips on privacy apps); it still runs live. Rendered by
  `PreflightWizardView`.
- **2026-07-14 — Lockdown = confine, as a complement to detect-and-score.**
  During `.interviewing` the app enters a kiosk lockdown (`WindowLockdown`):
  hidden traffic-lights, non-resizable screen-filling window, and kiosk
  `NSApplication.presentationOptions` (Dock/menu-bar hidden, app-switching /
  force-quit / log-out / hide suppressed). This is a real shift from the
  original detect-only posture. macOS user space *cannot* trap Cmd-Q or a hard
  power-off without a system extension, so lockdown raises the cost of leaving
  while focus-loss / gaze detection stays the backstop. Native full-screen was
  rejected — it throws when combined with kiosk `presentationOptions`. An in-app
  "End interview" control replaces the hidden window close button.

- **2026-07-14 — Overlay blocklist stays hard-coded until the platform backend
  exists.** `OverlayProcessDetector`'s comment about a server-updated list is
  answered by Track 3 of the roadmap (a blocklist endpoint on crewup-server),
  not by an interim bundled-JSON mechanism. "camo" added to the virtual
  camera/audio name lists in the meantime.

- **2026-07-20 — Speaker-embedding diarization shipped** (closes the
  twice-deferred backlog item). `SpeakerEmbedder` (CoreML ECAPA-TDNN,
  speechbrain `spkrec-ecapa-voxceleb`, 192-dim) mirrors `FaceEmbedder`'s shape
  exactly. Converted with `scripts/convert_speaker_model.py` in a new
  `.venv-speaker` (same base Python as `.venv-coreml`, separate venv because
  speechbrain's dependency set doesn't coexist cleanly with the face-model
  tooling). Conversion note: **import `coremltools` before `speechbrain`** —
  speechbrain 1.x's lazy-import stubs raise from `__getattr__` when
  coremltools' import machinery walks loaded modules via traceback/linecache;
  reversing the order avoids it. The mel-filterbank frontend and sentence
  mean-normalisation are traced *inside* the CoreML graph (raw 3 s @ 16 kHz
  waveform in, 192-dim embedding out) — deliberately avoids a hand-rolled
  Swift DSP frontend, the highest-risk piece a filterbank reimplementation
  would have been. Golden vectors exported from the same Python run
  (`Tests/CrewUpCoreTests/Fixtures/speaker_golden.json` +
  `EcapaTDNN.mlpackage`) validate the real CoreML model end-to-end under
  Swift, not just the surrounding plumbing.
  New hard-evidence category `.voiceMismatch` (`.high`, not in
  `softCategories`). Runtime: `AudioAnomalyMonitor` gained a parallel
  accumulation path — resample to 16 kHz mono via `AudioResampling`
  (`AVAudioConverter`, shared with the new `VoiceEnrollmentRecorder`), buffer
  3 s of voiced audio (same `rmsThreshold` gate as background-audio, but
  independent of the dictation gate — a stand-in dictating a scripted answer
  must still be caught), compare to the enrolled baseline off the main actor
  (`Task.detached`, CoreML inference must never block SwiftUI), two
  consecutive low-similarity windows + 30 s refractory before firing. Baseline
  capture: a new setup-screen card (`VoiceEnrollmentCard` /
  `VoiceEnrollmentRecorder`) records 3 s and calls `SpeakerEmbedder.enroll`;
  best-effort like `FaceEmbedder` — skipping it just means the check never
  runs, nothing blocks "Begin interview". **`similarityThreshold` (0.40) is a
  placeholder** — the fixture voices are synthetic and cluster far from real
  speech; calibrate against real sessions before trusting this for
  auto-reject-grade findings.
- **2026-07-20 — Fixed a pre-existing gap: `build-app.sh` never bundled
  CoreML models, so `FaceEmbedder` has likely been silently unavailable in
  every real bundled build.** SwiftPM emits model resources into a generated
  `CrewUp_CrewUp.bundle` next to the built binary; `build-app.sh` copied the
  raw executable + icon + metallib into `dist/CrewUp.app` but never copied
  that resource bundle, so `Bundle.module.url(...)` found nothing at runtime
  and `VisionProctor` silently fell back to the landmark-geometry identity
  check the whole time (`isAvailable` false, no crash, no visible symptom —
  found while verifying the new `SpeakerEmbedder` needed the same fix). Now
  `build-app.sh` copies `CrewUp_CrewUp.bundle` into `Contents/Resources/`;
  verified in the real bundled binary that both `FaceEmbedder.isAvailable`
  and `SpeakerEmbedder.isAvailable` are now `true`.
- **2026-07-21 — Platform slice 1 shipped: `crewup-server`, reversing the
  no-server decision.** Manish explicitly chose "platform first" (over the
  live-proctor track) with a hosted-RTC direction noted for whenever that
  track starts. New sibling project `~/Code/Self/crewup-server` (its own git
  repo — this repo's no-git rule is unaffected), FastAPI + SQLAlchemy +
  Pydantic managed with `uv`, SQLite by default (schema is Postgres-portable;
  switch `DATABASE_URL` when this needs more than one developer's machine).
  Org + interviewer auth (JWT, `bcrypt` directly — **not** `passlib`, whose
  bcrypt backend is broken against `bcrypt>=4.1`, confirmed by hitting the
  exact known error), session issuance emitting the real `SessionToken` wire
  format, signed report upload/verify, org-scoped report listing, a public
  `/blocklist` endpoint answering `OverlayProcessDetector`'s "should be
  server-updated" comment. No self-serve org signup in slice 1 — seeded via
  `app.seed`.
  Mac-app-side additions (all additive, offline path untouched): `SessionToken`
  gained optional `reportEndpoint`/`orgID` (missing → nil, so pre-platform
  tokens still decode); `ReportSigner.canonicalJSONString(for:)` exposes the
  exact bytes it signs; new `ReportUploader` POSTs those literal bytes
  best-effort in `InterviewViewModel.finish()` (local save via `ReportStore`
  stays the source of truth regardless of upload outcome);
  `OverlayProcessDetector` takes an injectable extra blocklist (not yet wired
  to a live fetch — see crewup-server's README "Known gaps").
  **Verification, not assumption, on both interop risks that make this kind
  of split-language design risky:** (1) generated a real signature with
  Swift's `Curve25519.Signing` and verified it with Python's `cryptography`
  before writing a line of the upload endpoint — confirmed interoperable.
  (2) generated a `SessionToken`-shaped JSON in Python and confirmed the real
  `SessionToken.decode(_:)` accepts it (date format, UUID case, additive
  fields) — pinned as `SessionTokenInteropTests`. (3) Ran the actual, full
  round trip — real `SessionToken`/`ReportSigner`/`ReportUploader` against a
  live `crewup-server` instance (`PlatformIntegrationTests.swift`, self-skips
  without a server so `swift test` stays hermetic) — and it caught a real bug
  neither side's own test suite could have: Swift's `UUID.uuidString` always
  encodes uppercase, session ids are stored lowercase, so every real upload's
  `sessionID` failed the naive lookup. Fixed server-side with `.lower()` and
  a regression test (`test_uppercase_session_id_still_resolves`).

- **2026-08-20 — Fixed a crash: bundled app had no `NSBluetoothAlwaysUsageDescription`.**
  `BluetoothDeviceDetector` (2026-07-14) calls IOBluetooth APIs, which macOS
  treats as privacy-sensitive; without the usage-description key in
  `Info.plist` the OS hard-aborts the process with `SIGABRT`/TCC the moment
  the detector runs (i.e. as soon as setup/interview starts) rather than
  just denying the prompt. Never caught because prior verification didn't
  drive the bundled app past the landing screen. `build-app.sh` now emits
  the key alongside the existing mic/speech/camera descriptions. Found while
  capturing screenshots for the open-source readiness pass.

- **2026-08-29 — Overlay blocklist live-fetch wired in, closing that
  backlog item.** `IntegrityMonitor.detectors` was `private let`, built once
  at `InterviewViewModel` init — long before a session's `reportEndpoint` is
  known — so there was no seam for the network to add names after the fact.
  Now `var`, with `IntegrityMonitor.applyOverlayBlocklist(_:)` swapping the
  `OverlayProcessDetector` element in place (or clearing back to the offline
  defaults when passed `nil`). New `BlocklistFetcher` (mirrors
  `ReportUploader`'s shape) derives the blocklist URL from the session's
  existing `reportEndpoint` (`".../reports"` → `".../blocklist"`) rather than
  adding a second `SessionToken` field — crewup-server already serves both
  from the same host. `InterviewViewModel.prepareSession` fires the fetch
  fire-and-forget as soon as `reportEndpoint` is known (pre-flight takes far
  longer than one HTTP round trip, so this almost always lands before
  "Begin interview"); `prepareSession`/`skipToSetup` also reset the detector
  to `nil` first, so one candidate's fetched blocklist can't leak into the
  next session on the same running app. `PreflightEvaluator.evaluateEnvironment`
  gained the same optional `serverBlocklist` parameter (default `nil`,
  every existing call site/test unchanged) so the pre-flight checklist and
  the live interview scan can't disagree about what counts as a prohibited
  app. No crewup-server changes — `/blocklist`'s existing shape already
  matched. Verified against a live server, not just hermetic mocks: three
  `PlatformIntegrationTests` (URL/JSON decoding, and the full
  `prepareSession` → fetch → `serverBlocklist` pipeline with real objects)
  all pass against a running instance and self-skip cleanly without one.

- **2026-12-29 — Git is in use; the 2026-07-07 "no git" entry no longer applies.**
  Both repos have been public on GitHub since August.
- **2026-12-29 — `eval/` added to measure the models on real speech.** It covers
  the voice-match check and the 12 speech models. The benchmark is a separate
  Swift package so it can't break the app's build. No thresholds or penalties
  changed: `similarityThreshold` stays at 0.40 until there are results.
- **2026-12-29 — Unvalidated signals can't auto-reject.** `.voiceMismatch` plus
  `.aiGeneratedAnswer` scored 0.30, an automatic reject, though neither has a
  measured error rate. `InterviewEngine.recommend(knowledge:findings:)` now
  turns a reject that depends on `IntegrityScoring.unvalidatedCategories` into a
  review. The score is unchanged, so the reviewer still sees both flags. Making
  them soft categories was rejected: with a Bluetooth headset (0.15) the pair
  would still have rejected. A category leaves the set once its error rates are
  published in `eval/` and its cutoff was chosen from them.
- **2026-12-29 — Core ML models live in `Sources/CrewUp/Models/`,** copied as a
  folder. Xcode 27's default build system tries to generate code for a
  `.mlpackage` listed directly as a resource, and fails.

## Open questions

- Package.swift depends on speech-swift ASR models (Parakeet, Nemotron,
  Qwen3/MLX, Omnilingual) + WhisperKit, while the README says transcription is
  Apple SpeechAnalyzer and MLX was dropped. Which is current is unresolved —
  ask Manish before building on either.

## Backlog (deferred, not started)

- **Live human proctor + Third Eye mobile second-camera (CodeTantra parity).**
  A remote person who watches/talks/chats live, plus a QR-paired phone as a
  second camera angle. 100% greenfield: needs a signaling+TURN backend, WebRTC
  (no official Swift SPM package), a proctor console, a phone companion, audio-
  out to the candidate, and proctor auth. Contradicts the no-server /
  single-device / Phase-1 decisions — needs its own go/no-go before any code.
  Considered 2026-07-14 and deliberately deferred to Phase 2.
