// swift-tools-version: 5.10
import PackageDescription

// A separate package so benchmarking never affects the app's own build.
// Package.resolved is a copy of the app's, so both run the same library versions;
// test_eval.py checks that.
let package = Package(
    name: "asr-bench",
    platforms: [.macOS("15.0")],
    dependencies: [
        .package(url: "https://github.com/soniqo/speech-swift",
                 revision: "ba12d0fff000284e2c7ca33f1e1ca616210a0b12"),
        .package(url: "https://github.com/argmaxinc/WhisperKit", exact: "1.0.0"),
    ],
    targets: [
        // Not "asr-bench": speech-swift builds a tool with that name into the same
        // folder, and it would overwrite this one.
        .executableTarget(
            name: "crewup-asr-bench",
            dependencies: [
                .product(name: "ParakeetStreamingASR", package: "speech-swift"),
                .product(name: "NemotronStreamingASR", package: "speech-swift"),
                .product(name: "ParakeetASR", package: "speech-swift"),
                .product(name: "Qwen3ASR", package: "speech-swift"),
                .product(name: "OmnilingualASR", package: "speech-swift"),
                .product(name: "WhisperKit", package: "WhisperKit"),
            ],
            path: "Sources/ASRBench"
        ),
    ]
)
