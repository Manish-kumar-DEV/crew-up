#!/usr/bin/env bash
# Assemble a real macOS .app bundle around the SwiftPM executable so it has a
# bundle identity (required for TCC microphone / speech-recognition prompts) and
# behaves as a proper foreground app. Ad-hoc code-signs for a stable-ish TCC
# identity during development.
#
# Usage: scripts/build-app.sh [debug|release]   (default: release)
set -euo pipefail

CONFIG="${1:-release}"
APP_NAME="CrewUp"
BUNDLE_ID="com.crewup.app"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist"
APP="$DIST/$APP_NAME.app"

echo "Building $APP_NAME ($CONFIG)…"
swift build -c "$CONFIG" --product "$APP_NAME"
BIN_DIR="$(swift build -c "$CONFIG" --product "$APP_NAME" --show-bin-path)"

# Build MLX Metal shader library (required by Qwen3-ASR at runtime).
# MLX looks for mlx.metallib colocated with the binary; without it the app crashes on launch.
METALLIB_SCRIPT="$ROOT/.build/checkouts/speech-swift/scripts/build_mlx_metallib.sh"
METALLIB_OUT="$ROOT/.build/$CONFIG/mlx.metallib"
if [[ -f "$METALLIB_SCRIPT" ]]; then
    echo "Building MLX metallib…"
    BUILD_DIR="$ROOT/.build" bash "$METALLIB_SCRIPT" "$CONFIG" \
        || echo "warning: metallib build failed — Qwen3-ASR will crash at load time"
else
    echo "warning: speech-swift metallib script not found (run swift build first?)"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/$APP_NAME" "$APP/Contents/MacOS/$APP_NAME"

# Copy SwiftPM's generated resource bundle (MobileFaceNet.mlpackage,
# EcapaTDNN.mlpackage, …) into Resources. Without this, Bundle.module.url(...)
# in CrewUpApp.swift finds nothing at runtime and FaceEmbedder/SpeakerEmbedder
# silently report isAvailable == false — the bundled .app is the only place
# these models can actually load (swift run has no bundle identity either),
# so skipping this step means the identity/voice-match features never run.
RESOURCE_BUNDLE="$BIN_DIR/${APP_NAME}_${APP_NAME}.bundle"
if [[ -d "$RESOURCE_BUNDLE" ]]; then
    cp -R "$RESOURCE_BUNDLE" "$APP/Contents/Resources/"
    echo "Bundled $(basename "$RESOURCE_BUNDLE")"
else
    echo "warning: $RESOURCE_BUNDLE not found — FaceEmbedder/SpeakerEmbedder models will not load"
fi

# Copy app icon into the bundle's Resources folder.
ICON_SRC="$ROOT/Sources/CrewUp/AppIcon.icns"
if [[ -f "$ICON_SRC" ]]; then
    cp "$ICON_SRC" "$APP/Contents/Resources/AppIcon.icns"
    echo "Bundled AppIcon.icns"
else
    echo "warning: AppIcon.icns not found at $ICON_SRC — app will use default icon"
fi

# Bundle the metallib next to the binary (MLX's first search path).
if [[ -f "$METALLIB_OUT" ]]; then
    cp "$METALLIB_OUT" "$APP/Contents/MacOS/mlx.metallib"
    echo "Bundled mlx.metallib"
else
    echo "warning: mlx.metallib not found — Qwen3-ASR model will not work"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleName</key><string>Crew Up</string>
    <key>CFBundleDisplayName</key><string>Crew Up</string>
    <key>CFBundleExecutable</key><string>$APP_NAME</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSMicrophoneUsageDescription</key><string>Crew Up records your spoken answers during the screening interview.</string>
    <key>NSSpeechRecognitionUsageDescription</key><string>Crew Up transcribes your spoken answers on-device to evaluate them.</string>
    <key>NSCameraUsageDescription</key><string>Crew Up uses your camera to verify you are present and to detect signs of external assistance during the interview.</string>
    <key>NSBluetoothAlwaysUsageDescription</key><string>Crew Up checks for connected Bluetooth audio devices (e.g. earbuds) as part of its anti-cheat environment scan.</string>
</dict>
</plist>
PLIST

# Ad-hoc sign so macOS grants a stable TCC identity during development.
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || echo "warning: codesign failed (continuing unsigned)"

echo "Built $APP"

# Install to /Applications so it appears in Finder, Spotlight, and Launchpad.
INSTALL="/Applications/${APP_NAME}.app"
echo "Installing to ${INSTALL}..."
rm -rf "${INSTALL}"
cp -R "${APP}" "${INSTALL}"
echo "Installed. Launch with: open \"${INSTALL}\""
echo "(Put ANTHROPIC_API_KEY in ~/.crewup/.env for adaptive Claude questions.)"
