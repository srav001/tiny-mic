#!/bin/bash
# Builds TinyMic, assembles build/TinyMic.app, signs it with the stable local identity and launches it.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product TinyMic
bin=$(swift build -c release --show-bin-path)
app=build/TinyMic.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Resources/Info.plist "$app/Contents/"
cp "$bin/TinyMic" "$app/Contents/MacOS/"
cp -R "$bin/cohere-metal_CohereMetal.bundle" "$app/Contents/Resources/"
cp Resources/AppIcon.icns Resources/Start.wav Resources/Stop.wav "$app/Contents/Resources/"
scripts/make-cert.sh
codesign --force --sign "TinyMic Dev" --keychain "$HOME/Library/Keychains/tinymic-dev.keychain-db" "$app"
[ "${1:-}" = "--no-launch" ] && exit 0
pkill -x TinyMic 2>/dev/null && sleep 0.3 || true
open "$app"
