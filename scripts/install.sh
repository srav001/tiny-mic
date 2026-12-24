#!/bin/bash
# Builds TinyMic and installs it as /Applications/TinyMic.app, then launches it.
# Same bundle id and signing identity ("TinyMic Dev") as build/, so macOS permissions carry over.
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/run.sh --no-launch
dest=/Applications/TinyMic.app
rm -rf "$dest.new"
ditto build/TinyMic.app "$dest.new"
codesign --verify --strict "$dest.new"
while pkill -x TinyMic; do sleep 0.1; done
rm -rf "$dest"
mv "$dest.new" "$dest"
# Preparing before the move still left first use waiting on Metal at the new path.
echo "Preparing Metal before launching TinyMic…"
"$dest/Contents/MacOS/TinyMic" --prepare-metal || echo "Metal preparation failed; TinyMic will retry on first use." >&2
open "$dest"
