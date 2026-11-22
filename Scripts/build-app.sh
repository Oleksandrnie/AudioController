#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

for tool in swift codesign; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "Error: missing tool: $tool. Install Xcode or Command Line Tools." >&2
        exit 1
    fi
done

APP_VERSION="$(tr -d '[:space:]' < "$ROOT_DIR/VERSION")"
if [[ ! "$APP_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Error: VERSION must contain a semantic version such as 0.1.0." >&2
    exit 1
fi

mkdir -p "$ROOT_DIR/build"
"$ROOT_DIR/Scripts/build-app-icon.sh" "$ROOT_DIR/build/AppIcon.icns"
LAST_BUILD=0
if [[ -f "$ROOT_DIR/build/.last-build-number" ]]; then
    read -r LAST_BUILD < "$ROOT_DIR/build/.last-build-number"
fi
if [[ ! "$LAST_BUILD" =~ ^[0-9]+$ ]]; then LAST_BUILD=0; fi
for artifact in "$ROOT_DIR"/installers/AudioController-*-build*-macOS.dmg; do
    [[ -e "$artifact" ]] || continue
    artifact_name="${artifact##*/}"
    if [[ "$artifact_name" =~ -build([0-9]+)-macOS\.dmg$ ]]; then
        artifact_build="${BASH_REMATCH[1]}"
        if (( artifact_build > LAST_BUILD )); then LAST_BUILD="$artifact_build"; fi
    fi
done
BUILD_NUMBER=$((LAST_BUILD + 1))

swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"
APP_DIR="$ROOT_DIR/build/AudioController.app"
CONTENTS="$APP_DIR/Contents"
rm -rf "$APP_DIR"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"
cp "$BIN_DIR/AudioController" "$CONTENTS/MacOS/AudioController"
cp "$ROOT_DIR/build/AppIcon.icns" "$CONTENTS/Resources/AppIcon.icns"

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleExecutable</key><string>AudioController</string>
    <key>CFBundleIdentifier</key><string>com.oleksandr.AudioController</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>AudioController</string>
    <key>CFBundleDisplayName</key><string>Audio Controller</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$APP_VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
    <key>LSMinimumSystemVersion</key><string>27.2.1</string>
    <key>LSUIElement</key><true/>
    <key>NSAppleEventsUsageDescription</key><string>Audio Controller uses Automation to pause and resume playback in Music when you choose a playback action.</string>
    <key>NSAudioCaptureUsageDescription</key><string>Audio Controller uses system audio from the app you select to adjust its volume.</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

IDENTITY_HASH="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development:/ { print $2; exit }')}"
if [[ -n "$IDENTITY_HASH" ]]; then
    codesign --force --deep --sign "$IDENTITY_HASH" "$APP_DIR"
    echo "Signed with Apple Development identity: $IDENTITY_HASH"
else
    codesign --force --deep --sign - "$APP_DIR"
    echo "No Apple Development identity found; using ad-hoc signature."
fi
codesign --verify --deep --strict "$APP_DIR"
printf '%s\n' "$BUILD_NUMBER" > "$ROOT_DIR/build/.last-build-number"
echo "Built: $APP_DIR (version $APP_VERSION, build $BUILD_NUMBER)"
