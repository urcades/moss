#!/bin/zsh
# release-checks.zsh
#
# Runs the automatable portion of RELEASE_CHECKLIST.md sequentially.
#
# Strategy: fail-fast. Each step streams its own output and finishes with a
# PASS/FAIL line; the script exits nonzero at the first failing step so the
# failure context is the last thing on screen. Manual smoke-test steps in
# RELEASE_CHECKLIST.md are intentionally not covered here.
#
# Steps:
#   1. zsh -n syntax check for every BuildSupport/*.zsh script
#   2. ./BuildSupport/check-version-consistency.zsh
#   3. swift test
#   4. swift run BridgeCoreSelfTest
#   5. swift run BridgeCoreTests
#   6. ./BuildSupport/build-app.zsh
#   7. PlistBuddy read-back: built app CFBundleShortVersionString == VERSION
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

typeset -i STEPS_PASSED=0

step() {
  local name="$1"
  shift
  echo ""
  echo "==> $name"
  if "$@"; then
    echo "PASS: $name"
    (( STEPS_PASSED += 1 ))
  else
    echo "FAIL: $name" >&2
    echo "release checks failed after $STEPS_PASSED passing step(s)." >&2
    exit 1
  fi
}

check_script_syntax() {
  local script
  for script in "$ROOT"/BuildSupport/*.zsh; do
    if ! zsh -n "$script"; then
      echo "syntax check failed: $script" >&2
      return 1
    fi
    echo "syntax OK: ${script#$ROOT/}"
  done
}

check_built_app_version() {
  local expected built plist
  expected="$(tr -d '[:space:]' < "$ROOT/VERSION")"
  plist="$ROOT/.build/app/MessagesCodexBridge.app/Contents/Info.plist"
  if [[ ! -f "$plist" ]]; then
    echo "built app Info.plist not found at $plist" >&2
    return 1
  fi
  built="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$plist")"
  if [[ "$built" != "$expected" ]]; then
    echo "built app CFBundleShortVersionString is '$built' but VERSION is '$expected'" >&2
    return 1
  fi
  echo "built app CFBundleShortVersionString $built matches VERSION"
}

step "Script syntax (zsh -n BuildSupport/*.zsh)" check_script_syntax
step "Version consistency" "$ROOT/BuildSupport/check-version-consistency.zsh"
step "swift test" swift test
step "swift run BridgeCoreSelfTest" swift run BridgeCoreSelfTest
step "swift run BridgeCoreTests" swift run BridgeCoreTests
step "Build app bundle" "$ROOT/BuildSupport/build-app.zsh"
step "Built app version matches VERSION" check_built_app_version

echo ""
echo "All release checks passed ($STEPS_PASSED steps)."
