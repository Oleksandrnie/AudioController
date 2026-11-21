#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Error: AudioController requires macOS." >&2
    exit 1
fi

for tool in swift codesign hdiutil sips iconutil SetFile; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "Error: missing tool: $tool. Install Xcode or Command Line Tools." >&2
        exit 1
    fi
done

if ! xcode-select -p >/dev/null 2>&1; then
    echo "Error: no active Xcode or Command Line Tools developer directory." >&2
    exit 1
fi

APP_VERSION="$(tr -d '[:space:]' < "$ROOT_DIR/VERSION")"
if [[ ! "$APP_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Error: VERSION must contain a semantic version such as 0.1.0." >&2
    exit 1
fi

echo "AudioController build environment is ready."
echo "macOS: $(sw_vers -productVersion)"
swift --version
echo "Minimum target: macOS 27.2.1"
echo "App version: $APP_VERSION"
