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
#   1. ./BuildSupport/check-toolchain.zsh
#   2. zsh -n syntax check for every BuildSupport/*.zsh script
#   3. zsh Tests/BuildSupportTests.zsh
#   4. ./BuildSupport/check-version-consistency.zsh
#   5. ./BuildSupport/check-package-surface.zsh
#   6. swift test list
#   7. swift test
#   8. Optimized runtime-metrics and native SQLite performance gates
#   9. ./BuildSupport/build-app.zsh
#  10. PlistBuddy read-back of release identity in all three bundles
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

check_built_bundle_identity() {
  source "$ROOT/BuildSupport/release-metadata.zsh"
  bridge_load_release_metadata "$ROOT"
  bridge_load_git_metadata "$ROOT"
  local bundle plist key expected actual
  local bundles=(
    "$ROOT/.build/app/MessagesCodexBridge.app"
    "$ROOT/.build/app/MessagesCodexBridge.app/Contents/Library/LoginItems/MessagesCodexBridgeHelper.app"
    "$ROOT/.build/app/MessagesCodexBridge.app/Contents/Library/LoginItems/MessagesCodexPermissionBroker.app"
  )
  for bundle in "${bundles[@]}"; do
    plist="$bundle/Contents/Info.plist"
    if [[ ! -f "$plist" ]]; then
      echo "built bundle Info.plist not found at $plist" >&2
      return 1
    fi
    for key expected in \
      CFBundleShortVersionString "$BRIDGE_RELEASE_VERSION" \
      CFBundleVersion "$BRIDGE_RELEASE_BUILD_NUMBER" \
      BridgeGitRevision "$BRIDGE_GIT_REVISION" \
      BridgeGitDirty "$BRIDGE_GIT_DIRTY"; do
      actual="$(/usr/libexec/PlistBuddy -c "Print :$key" "$plist")"
      if [[ "$actual" != "$expected" ]]; then
        echo "$plist $key is '$actual' but expected '$expected'" >&2
        return 1
      fi
    done
    echo "release identity OK: $bundle"
  done
}

run_optimized_performance_gates() {
  local output exit_status

  output="$(mktemp)"
  swift test -c release --filter 'BridgeCoreTests.RuntimeMetricsBenchmarkTests/enabledRecordingMedianOverheadStaysBelowOnePercent()' 2>&1 | tee "$output"
  exit_status=$pipestatus[1]
  if [[ "$exit_status" -ne 0 ]] || ! grep -q '^METRICS_BENCHMARK ' "$output"; then
    rm -f "$output"
    echo "optimized metrics benchmark did not run to completion" >&2
    return 1
  fi
  rm -f "$output"

  output="$(mktemp)"
  swift test -c release --filter 'BridgeCoreTests.Task6NativeSQLiteTests/nativeFetchPerformanceGate()' 2>&1 | tee "$output"
  exit_status=$pipestatus[1]
  if [[ "$exit_status" -ne 0 ]] || ! grep -q '^NATIVE_MESSAGES_FETCH_P95_MS=' "$output"; then
    rm -f "$output"
    echo "native Messages fetch performance gate did not run to completion" >&2
    return 1
  fi
  rm -f "$output"
}

step "Toolchain preflight" "$ROOT/BuildSupport/check-toolchain.zsh"
step "Script syntax (zsh -n BuildSupport/*.zsh)" check_script_syntax
step "BuildSupport behavior tests" zsh "$ROOT/Tests/BuildSupportTests.zsh"
step "Version consistency" "$ROOT/BuildSupport/check-version-consistency.zsh"
step "Package surface" "$ROOT/BuildSupport/check-package-surface.zsh"
step "Swift test discovery" swift test list
step "swift test" swift test
step "Optimized performance gates" run_optimized_performance_gates
step "Build app bundle" "$ROOT/BuildSupport/build-app.zsh"
step "Built bundle release identity" check_built_bundle_identity

echo ""
echo "All release checks passed ($STEPS_PASSED steps)."
