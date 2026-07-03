#!/bin/zsh
# check-version-consistency.zsh
#
# Verifies the release version is single-sourced and consistent across:
#   1. VERSION (top-level file, the source of truth)
#   2. Sources/BridgeCore/BridgeVersion.swift (BridgeVersion.current literal)
#   3. CHANGELOG.md (newest `## vX.Y.Z` heading below `## Unreleased`)
#
# Exits 0 when all three agree, nonzero with a per-source report otherwise.
#
# Also inspects (report-only, never fails the check):
#   4. Sources/MessagesCodexBridgeApp/main.swift hardcoded fallback version
#      used when Info.plist has no CFBundleShortVersionString.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

VERSION_FILE_PATH="$ROOT/VERSION"
BRIDGE_VERSION_PATH="$ROOT/Sources/BridgeCore/BridgeVersion.swift"
CHANGELOG_PATH="$ROOT/CHANGELOG.md"
APP_MAIN_PATH="$ROOT/Sources/MessagesCodexBridgeApp/main.swift"

# 1. VERSION file.
if [[ ! -f "$VERSION_FILE_PATH" ]]; then
  echo "error: version file not found at $VERSION_FILE_PATH" >&2
  exit 1
fi
VERSION_FILE_VALUE="$(tr -d '[:space:]' < "$VERSION_FILE_PATH")"
if [[ -z "$VERSION_FILE_VALUE" ]]; then
  echo "error: version file at $VERSION_FILE_PATH is empty" >&2
  exit 1
fi

# 2. BridgeVersion.current literal.
BRIDGE_VERSION_VALUE="$(grep -Eo 'current = "[^"]+"' "$BRIDGE_VERSION_PATH" | head -n 1 | sed -E 's/^current = "([^"]+)"$/\1/')"
if [[ -z "$BRIDGE_VERSION_VALUE" ]]; then
  echo "error: could not extract 'current = \"...\"' from $BRIDGE_VERSION_PATH" >&2
  exit 1
fi

# 3. Newest released heading in CHANGELOG.md (first `## vX.Y.Z` below `## Unreleased`).
CHANGELOG_VALUE="$(grep -Eo -m 1 '^## v[0-9]+\.[0-9]+\.[0-9]+' "$CHANGELOG_PATH" | sed 's/^## v//')"
if [[ -z "$CHANGELOG_VALUE" ]]; then
  echo "error: could not find a '## vX.Y.Z' heading in $CHANGELOG_PATH" >&2
  exit 1
fi

# 4. Report-only: hardcoded Info.plist fallback version in the app entry point.
APP_FALLBACK_VALUE="$(grep -Eo '\?\? "[0-9]+\.[0-9]+\.[0-9]+"' "$APP_MAIN_PATH" 2>/dev/null | head -n 1 | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+' || true)"

if [[ "$VERSION_FILE_VALUE" != "$BRIDGE_VERSION_VALUE" || "$VERSION_FILE_VALUE" != "$CHANGELOG_VALUE" ]]; then
  echo "error: version sources disagree:" >&2
  echo "  VERSION file:                 $VERSION_FILE_VALUE ($VERSION_FILE_PATH)" >&2
  echo "  BridgeVersion.current:        $BRIDGE_VERSION_VALUE ($BRIDGE_VERSION_PATH)" >&2
  echo "  CHANGELOG newest release:     $CHANGELOG_VALUE ($CHANGELOG_PATH)" >&2
  echo "Update the lagging source(s) so all three match the VERSION file." >&2
  exit 1
fi

if [[ -n "$APP_FALLBACK_VALUE" && "$APP_FALLBACK_VALUE" != "$VERSION_FILE_VALUE" ]]; then
  echo "warning: hardcoded Info.plist fallback version in $APP_MAIN_PATH is $APP_FALLBACK_VALUE (VERSION is $VERSION_FILE_VALUE); consider updating it (report-only, not failing)." >&2
fi

echo "version consistency OK: $VERSION_FILE_VALUE (VERSION, BridgeVersion.current, CHANGELOG.md)"
