#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/BuildSupport/release-metadata.zsh"

TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

print -r -- "0.11.0" > "$TEST_ROOT/VERSION"
print -r -- "7" > "$TEST_ROOT/BUILD_NUMBER"

bridge_load_release_metadata "$TEST_ROOT"
[[ "$BRIDGE_RELEASE_VERSION" == "0.11.0" ]]
[[ "$BRIDGE_RELEASE_BUILD_NUMBER" == "7" ]]

APP_BUILD_NUMBER=42 bridge_load_release_metadata "$TEST_ROOT"
[[ "$BRIDGE_RELEASE_BUILD_NUMBER" == "42" ]]

if invalid_build_output="$(APP_BUILD_NUMBER=invalid bridge_load_release_metadata "$TEST_ROOT" 2>&1)"; then
  print -u2 -- "expected a non-decimal APP_BUILD_NUMBER to fail"
  exit 1
fi
[[ "$invalid_build_output" == *"APP_BUILD_NUMBER must be a nonempty decimal value"* ]]

bridge_validate_artifact_version "0.11.0" "0.11.0"
if mismatch_output="$(bridge_validate_artifact_version "0.10.1" "0.11.0" 2>&1)"; then
  print -u2 -- "expected an artifact version mismatch to fail"
  exit 1
fi
[[ "$mismatch_output" == *"does not match built bundle version '0.11.0'"* ]]

GIT_ROOT="$TEST_ROOT/git"
mkdir -p "$GIT_ROOT"
git -C "$GIT_ROOT" init -q
git -C "$GIT_ROOT" config user.name "Bridge Tests"
git -C "$GIT_ROOT" config user.email "bridge-tests@example.invalid"
print -r -- "tracked" > "$GIT_ROOT/tracked.txt"
git -C "$GIT_ROOT" add tracked.txt
git -C "$GIT_ROOT" commit -qm "Add tracked fixture"

bridge_load_git_metadata "$GIT_ROOT"
[[ "$BRIDGE_GIT_REVISION" =~ '^[0-9a-f]{40}$' ]]
[[ ${#BRIDGE_GIT_REVISION} == 40 ]]
[[ "$BRIDGE_GIT_DIRTY" == "false" ]]

print -r -- "changed" > "$GIT_ROOT/tracked.txt"
bridge_load_git_metadata "$GIT_ROOT"
[[ "$BRIDGE_GIT_DIRTY" == "true" ]]

SELECTED_DEVELOPER="$TEST_ROOT/SelectedDeveloper"
mkdir -p "$SELECTED_DEVELOPER/Library/Developer/usr/lib"
touch "$SELECTED_DEVELOPER/Library/Developer/usr/lib/lib_TestingInterop.dylib"
if ! package_dump="$(BRIDGE_DEVELOPER_DIR="$SELECTED_DEVELOPER" swift package dump-package 2>&1)"; then
  print -u2 -- "$package_dump"
  exit 1
fi
expected_interop_path="$SELECTED_DEVELOPER/Library/Developer/usr/lib"
if [[ "$package_dump" != *"$expected_interop_path"* ]]; then
  print -u2 -- "expected package linker settings to use selected developer path $expected_interop_path"
  exit 1
fi
if [[ "$package_dump" == *"/Library/Developer/CommandLineTools/Library/Developer/usr/lib"* ]]; then
  print -u2 -- "package linker settings still contain the hard-coded Command Line Tools path"
  exit 1
fi

toolchain_output="$("$ROOT/BuildSupport/check-toolchain.zsh")"
[[ "$toolchain_output" == *"Selected developer directory: $(xcode-select -p)"* ]]
[[ "$toolchain_output" == *"Swift Testing discovery preflight passed."* ]]

"$ROOT/BuildSupport/check-package-surface.zsh"

print -r -- "BuildSupport tests passed."
