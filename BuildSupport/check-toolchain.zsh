#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SELECTED_DEVELOPER_DIRECTORY="${BRIDGE_DEVELOPER_DIR:-${DEVELOPER_DIR:-$(xcode-select -p)}}"
TESTING_INTEROP_DIRECTORY="$SELECTED_DEVELOPER_DIRECTORY/Library/Developer/usr/lib"
TESTING_INTEROP_LIBRARY="$TESTING_INTEROP_DIRECTORY/lib_TestingInterop.dylib"

if [[ ! -d "$SELECTED_DEVELOPER_DIRECTORY" ]]; then
  print -u2 -- "Selected developer directory does not exist: $SELECTED_DEVELOPER_DIRECTORY"
  exit 1
fi

print -r -- "Swift version:"
swift --version
print -r -- "Selected developer directory: $SELECTED_DEVELOPER_DIRECTORY"
print -r -- "SDK path: $(xcrun --sdk macosx --show-sdk-path)"

cd "$ROOT"
PACKAGE_DUMP="$(swift package dump-package)"
if [[ -f "$TESTING_INTEROP_LIBRARY" ]]; then
  if [[ "$PACKAGE_DUMP" != *"$TESTING_INTEROP_DIRECTORY"* ]]; then
    print -u2 -- "Swift Testing compatibility library is not linked from the selected developer directory."
    exit 1
  fi
  print -r -- "Swift Testing compatibility library: $TESTING_INTEROP_LIBRARY"
fi
print -r -- "Swift package manifest preflight passed."

swift test list >/dev/null
print -r -- "Swift Testing discovery preflight passed."
