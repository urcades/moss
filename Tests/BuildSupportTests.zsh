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

APP_BUILD_NUMBER=7 bridge_load_release_metadata "$TEST_ROOT"
[[ "$BRIDGE_RELEASE_BUILD_NUMBER" == "7" ]]

if mismatch_build_output="$(APP_BUILD_NUMBER=42 bridge_load_release_metadata "$TEST_ROOT" 2>&1)"; then
  print -u2 -- "expected a mismatched APP_BUILD_NUMBER to fail"
  exit 1
fi
[[ "$mismatch_build_output" == *"does not match BUILD_NUMBER '7'"* ]]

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

make_package_surface_fixture() {
  local fixture_root="$1"
  local app_product_kind="$2"
  local bridge_target_kind="$3"
  local app_product
  local bridge_target
  if [[ "$app_product_kind" == "library" ]]; then
    app_product='.library(name: "MessagesCodexBridgeApp", targets: ["MessagesCodexBridgeApp"])'
  else
    app_product='.executable(name: "MessagesCodexBridgeApp", targets: ["MessagesCodexBridgeApp"])'
  fi
  if [[ "$bridge_target_kind" == "executable" ]]; then
    bridge_target='.executableTarget(name: "BridgeCore")'
  else
    bridge_target='.target(name: "BridgeCore")'
  fi

  mkdir -p "$fixture_root/BuildSupport" "$fixture_root/Sources/BridgeCore"
  cp "$ROOT/BuildSupport/check-package-surface.zsh" "$fixture_root/BuildSupport/check-package-surface.zsh"
  chmod +x "$fixture_root/BuildSupport/check-package-surface.zsh"
  cat > "$fixture_root/Package.swift" <<EOF
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PackageSurfaceFixture",
    products: [
        $app_product,
        .executable(name: "MessagesCodexBridgeHelper", targets: ["MessagesCodexBridgeHelper"]),
        .executable(name: "MessagesCodexPermissionBroker", targets: ["MessagesCodexPermissionBroker"]),
        .executable(name: "codexmsgctl-swift", targets: ["codexmsgctl-swift"]),
    ],
    targets: [
        $bridge_target,
        .target(name: "MessagesCodexBridgeApp"),
        .executableTarget(name: "MessagesCodexBridgeHelper"),
        .executableTarget(name: "MessagesCodexPermissionBroker"),
        .executableTarget(name: "codexmsgctl-swift"),
    ]
)
EOF
}

expect_package_surface_failure() {
  local fixture_root="$1"
  local expected="$2"
  local output
  if output="$("$fixture_root/BuildSupport/check-package-surface.zsh" 2>&1)"; then
    print -u2 -- "expected package-surface fixture to fail: $fixture_root"
    exit 1
  fi
  if [[ "$output" != *"$expected"* ]]; then
    print -u2 -- "package-surface fixture failed for the wrong reason: $output"
    exit 1
  fi
}

ANNOTATED_PUBLIC_FIXTURE="$TEST_ROOT/annotated-public"
make_package_surface_fixture "$ANNOTATED_PUBLIC_FIXTURE" executable regular
print -r -- '@inline(__always) public func escapedPublicDeclaration() {}' > "$ANNOTATED_PUBLIC_FIXTURE/Sources/BridgeCore/Annotated.swift"
expect_package_surface_failure "$ANNOTATED_PUBLIC_FIXTURE" "BridgeCore still contains public declarations"

LIBRARY_PRODUCT_FIXTURE="$TEST_ROOT/library-product"
make_package_surface_fixture "$LIBRARY_PRODUCT_FIXTURE" library regular
print -r -- 'struct InternalBridgeCoreFixture {}' > "$LIBRARY_PRODUCT_FIXTURE/Sources/BridgeCore/Internal.swift"
expect_package_surface_failure "$LIBRARY_PRODUCT_FIXTURE" "must be executable"

NONREGULAR_TARGET_FIXTURE="$TEST_ROOT/nonregular-target"
make_package_surface_fixture "$NONREGULAR_TARGET_FIXTURE" executable executable
print -r -- 'struct InternalBridgeCoreFixture {}' > "$NONREGULAR_TARGET_FIXTURE/Sources/BridgeCore/Internal.swift"
expect_package_surface_failure "$NONREGULAR_TARGET_FIXTURE" "must be a regular target"

print -r -- "BuildSupport tests passed."
