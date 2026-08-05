#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

print -r -- "Swift version:"
swift --version
print -r -- "Selected developer directory: $(xcode-select -p)"
print -r -- "SDK path: $(xcrun --sdk macosx --show-sdk-path)"

cd "$ROOT"
swift package dump-package >/dev/null
print -r -- "Swift package manifest preflight passed."
