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
MOUNT_DIR="$(mktemp -d)"
MOUNTED=0
cleanup() {
    if [[ "$MOUNTED" -eq 1 ]]; then hdiutil detach "$MOUNT_DIR" -quiet || true; fi
    rm -rf "$STAGING_DIR" "$IMAGE_STAGE" "$MOUNT_DIR"
}
trap cleanup EXIT

mkdir -p "$INSTALLER_DIR"
ditto "$APP_DIR" "$STAGING_DIR/AudioController.app"
ln -s /Applications "$STAGING_DIR/Applications"
cp "$ROOT_DIR/installers/README-Install.txt" "$STAGING_DIR/Установка.txt"
cp "$ROOT_DIR/Resources/AppIcon.png" "$IMAGE_STAGE/AppIcon.png"
"$ROOT_DIR/Scripts/build-app-icon.sh" "$IMAGE_STAGE/AppIcon.icns"
hdiutil create -quiet -volname "AudioController $APP_VERSION" \
    -srcfolder "$STAGING_DIR" -ov -format UDRW "$IMAGE_STAGE/installer-rw.dmg"
hdiutil attach "$IMAGE_STAGE/installer-rw.dmg" -nobrowse -mountpoint "$MOUNT_DIR" >/dev/null
MOUNTED=1
cp "$IMAGE_STAGE/AppIcon.icns" "$MOUNT_DIR/.VolumeIcon.icns"
SetFile -a C "$MOUNT_DIR"
hdiutil detach "$MOUNT_DIR" -quiet
MOUNTED=0
hdiutil convert "$IMAGE_STAGE/installer-rw.dmg" -quiet -format UDZO -o "$IMAGE_STAGE/installer.dmg"
hdiutil verify "$IMAGE_STAGE/installer.dmg" >/dev/null
mv "$IMAGE_STAGE/installer.dmg" "$DMG_PATH"
echo "App: $APP_DIR"
echo "DMG: $DMG_PATH"
