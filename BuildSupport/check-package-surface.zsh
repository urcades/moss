#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXPECTED_PRODUCTS=$'MessagesCodexBridgeApp\nMessagesCodexBridgeHelper\nMessagesCodexPermissionBroker\ncodexmsgctl-swift'
PACKAGE_DUMP="$(mktemp -t messages-codex-package-surface).json"
trap 'rm -f "$PACKAGE_DUMP"' EXIT

(cd "$ROOT" && swift package dump-package > "$PACKAGE_DUMP")

product_count="$(/usr/bin/plutil -extract products raw -o - "$PACKAGE_DUMP")"
if [[ "$product_count" != "4" ]]; then
  print -u2 -- "expected exactly four package products, found $product_count"
  exit 1
fi
actual_products=""
for index in {0..3}; do
  name="$(/usr/bin/plutil -extract "products.$index.name" raw -o - "$PACKAGE_DUMP")"
  kind="$(/usr/bin/plutil -extract "products.$index.type" raw -o - "$PACKAGE_DUMP")"
  if [[ "$kind" != "executable" ]]; then
    print -u2 -- "package product $name must be executable, found $kind"
    exit 1
  fi
  if [[ -n "$actual_products" ]]; then
    actual_products+=$'\n'
  fi
  actual_products+="$name"
done

if [[ "$actual_products" != "$EXPECTED_PRODUCTS" ]]; then
  print -u2 -- "package products differ from the supported executable surface"
  print -u2 -- "expected:"
  print -u2 -- "$EXPECTED_PRODUCTS"
  print -u2 -- "actual:"
  print -u2 -- "$actual_products"
  exit 1
fi

target_count="$(/usr/bin/plutil -extract targets raw -o - "$PACKAGE_DUMP")"
typeset -i bridge_core_targets=0
typeset -i self_test_targets=0
for (( index = 0; index < target_count; index += 1 )); do
  name="$(/usr/bin/plutil -extract "targets.$index.name" raw -o - "$PACKAGE_DUMP")"
  if [[ "$name" == "BridgeCore" ]]; then
    (( bridge_core_targets += 1 ))
    kind="$(/usr/bin/plutil -extract "targets.$index.type" raw -o - "$PACKAGE_DUMP")"
    if [[ "$kind" != "regular" ]]; then
      print -u2 -- "BridgeCore must be a regular target, found $kind"
      exit 1
    fi
  fi
  if [[ "$name" == "BridgeCoreSelfTest" ]]; then
    (( self_test_targets += 1 ))
  fi
done
if (( bridge_core_targets != 1 || self_test_targets != 0 )); then
  print -u2 -- "expected one BridgeCore target and no BridgeCoreSelfTest target"
  exit 1
fi

if grep -R -n -E --include='*.swift' '(^|[[:space:]])public([[:space:]]|\()' "$ROOT/Sources/BridgeCore"; then
  print -u2 -- "BridgeCore still contains public declarations"
  exit 1
fi

print -r -- "Package surface check passed: four executable products, internal BridgeCore target, no public BridgeCore declarations."
