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

print -r -- "BuildSupport tests passed."
