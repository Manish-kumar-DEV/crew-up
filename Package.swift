// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CrewUp",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "CrewUp", targets: ["CrewUp"]),
        .library(name: "CrewUpCore", targets: ["CrewUpCore"]),
    ],
    dependencies: [
        // On-device streaming ASR (CoreML + ANE): NemotronStreamingASR
        // speech-swift already depends on WhisperKit ≥1.0.0, so WhisperKit
        // is available without a separate package entry.
        .package(url: "https://github.com/soniqo/speech-swift", branch: "main"),
        // Explicit WhisperKit dep so we can import it directly in our targets.
        .package(url: "https://github.com/argmaxinc/WhisperKit", from: "1.0.0"),
    ],
    targets: [
        .target(
            name: "CrewUpCore",
            dependencies: [
                .product(name: "ParakeetStreamingASR", package: "speech-swift"),
                .product(name: "NemotronStreamingASR", package: "speech-swift"),
                .product(name: "ParakeetASR", package: "speech-swift"),
                // Qwen3ASR uses MLX which requires mlx.metallib at launch.
                // Re-enable after: xcodebuild -downloadComponent MetalToolchain
                // then rebuild with: bash scripts/build-app.sh release
                .product(name: "Qwen3ASR", package: "speech-swift"),
                .product(name: "OmnilingualASR", package: "speech-swift"),
                .product(name: "WhisperKit", package: "WhisperKit"),
            ]
        ),
        .executableTarget(
            name: "CrewUp",
            dependencies: ["CrewUpCore"],
            resources: [
                // A folder, not the .mlpackage files themselves: Xcode 27's build
                // system tries to generate code for a listed .mlpackage and fails.
                .copy("Models"),
                .copy("AppIcon.icns"),
                .copy("AppIcon-source.png"),
            ]
        ),
        .testTarget(
            name: "CrewUpCoreTests",
            dependencies: ["CrewUpCore"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
