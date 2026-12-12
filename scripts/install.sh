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
open "$dest"
