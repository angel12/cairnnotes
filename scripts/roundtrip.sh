#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${1:?Pass a simulator UDID}"
mkdir -p build
work=$(mktemp -d "$PWD/build/roundtrip.XXXXXXXX")
echo "Results in $work"
target/debug/relay --ephemeral > "$work/url" &
relay=$!
trap 'kill "$relay" 2>/dev/null || true' EXIT
for attempt in {1..100}; do
  [[ -s "$work/url" ]] && break
  sleep 0.05
done
export CAIRN_RELAY_URL=$(cat "$work/url")
[[ "$CAIRN_RELAY_URL" == http://127.0.0.1:* ]]
scripts/native.sh > "$work/mac.log" 2>&1 &
mac=$!
scripts/native.sh "$1" > "$work/mobile.log" 2>&1 &
mobile=$!
failed=0
wait "$mac" || failed=1
wait "$mobile" || failed=1
[[ "$failed" == 0 ]]
grep "testLinkedNote.*passed" "$work/"*.log
cp -R tests/fixtures/Vault "$work/Vault"
grep '^CAIRN_RESULT ' "$work/mac.log" | cut -d' ' -f2 | base64 -D > "$work/Vault/Welcome.md"
test -s "$work/Vault/Welcome.md"
echo "Vault ready for Obsidian in $work/Vault"
