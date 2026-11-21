#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
"$ROOT_DIR/Scripts/build-app.sh"

APP_DIR="$ROOT_DIR/build/AudioController.app"
INSTALLER_DIR="$ROOT_DIR/installers"
APP_VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP_DIR/Contents/Info.plist")"
BUILD_NUMBER="$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$APP_DIR/Contents/Info.plist")"
DMG_PATH="$INSTALLER_DIR/AudioController-$APP_VERSION-build$BUILD_NUMBER-macOS.dmg"
STAGING_DIR="$(mktemp -d)"
IMAGE_STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGING_DIR" "$IMAGE_STAGE"' EXIT

mkdir -p "$INSTALLER_DIR"
ditto "$APP_DIR" "$STAGING_DIR/AudioController.app"
ln -s /Applications "$STAGING_DIR/Applications"
cp "$ROOT_DIR/installers/README-Install.txt" "$STAGING_DIR/Установка.txt"
hdiutil create -quiet -volname "AudioController $APP_VERSION" \
    -srcfolder "$STAGING_DIR" -ov -format UDZO "$IMAGE_STAGE/installer.dmg"
hdiutil verify "$IMAGE_STAGE/installer.dmg" >/dev/null
mv "$IMAGE_STAGE/installer.dmg" "$DMG_PATH"
echo "App: $APP_DIR"
echo "DMG: $DMG_PATH"
