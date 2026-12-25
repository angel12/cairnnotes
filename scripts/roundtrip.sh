#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
: "${1:?Pass a simulator UDID}"
export PATH="$(dirname "$(rustup which cargo)"):$PATH"
cargo build -p cairn-server -p cairn --features relay --bins
mkdir -p build
work=$(mktemp -d "$PWD/build/roundtrip.XXXXXXXX")
echo "Results in $work"
target/debug/relay --ephemeral > "$work/url" &
relay=$!
trap 'kill "$relay" 2>/dev/null || true' EXIT
# Fresh, disposable test credentials only. Xcode records build settings in its logs.
token_hash() { printf '%s' "$1" | shasum -a 256 | cut -d' ' -f1; }
share=$(openssl rand -hex 16)
token=$(openssl rand -hex 32)
key=$(openssl rand -hex 32)
ink_share=$(openssl rand -hex 16)
ink_token=$(openssl rand -hex 32)
# A second drawing share for the Mac-only stale save test.
stale_share=$(openssl rand -hex 16)
stale_token=$(openssl rand -hex 32)
mac_share=$(openssl rand -hex 16)
mobile_share=$(openssl rand -hex 16)
mac_token=$(openssl rand -hex 32)
mobile_token=$(openssl rand -hex 32)
mac_group=$(openssl rand -hex 16)
mobile_group=$(openssl rand -hex 16)
mac_owner=$(openssl rand -hex 32)
mobile_owner=$(openssl rand -hex 32)
printf '[{"share":"%s","token_hash":"%s","write":true},{"share":"%s","token_hash":"%s","write":true},{"share":"%s","token_hash":"%s","write":true},{"share":"%s","token_hash":"%s","write":true},{"share":"%s","token_hash":"%s","write":true},{"share":"%s","token_hash":"%s","write":true,"folder_only":true,"owner":true},{"share":"%s","token_hash":"%s","write":true,"folder_only":true,"owner":true}]' \
  "$ink_share" "$(token_hash "$ink_token")" "$stale_share" "$(token_hash "$stale_token")" "$share" "$(token_hash "$token")" "$mac_share" "$(token_hash "$mac_token")" "$mobile_share" "$(token_hash "$mobile_token")" "$mac_group" "$(token_hash "$mac_owner")" "$mobile_group" "$(token_hash "$mobile_owner")" > "$work/grants.json"
chmod 600 "$work/grants.json"
CAIRN_PORT=0 target/debug/cairn-server "$work/test.sqlite" "$work/grants.json" > "$work/private-url" &
private=$!
trap 'kill "$relay" "$private" 2>/dev/null || true' EXIT
for attempt in {1..100}; do
  [[ -s "$work/url" && -s "$work/private-url" ]] && break
  sleep 0.05
done
export CAIRN_RELAY_URL=$(cat "$work/url")
[[ "$CAIRN_RELAY_URL" == http://127.0.0.1:* ]]
private_url=$(cat "$work/private-url")
[[ "$private_url" == http://127.0.0.1:* ]]
export CAIRN_INK_CONFIG="$ink_share:$ink_token:$stale_share:$stale_token"
export CAIRN_PAIR_CONFIG="${private_url##*:}:$share:$token:$key"
CAIRN_PAIR_CONFIG="$CAIRN_PAIR_CONFIG:$mac_share:$mac_token:$mac_group:$mac_owner" scripts/native.sh > "$work/mac.log" 2>&1 &
mac=$!
CAIRN_PAIR_CONFIG="$CAIRN_PAIR_CONFIG:$mobile_share:$mobile_token:$mobile_group:$mobile_owner:$mac_group:$mac_owner" scripts/native.sh "$1" > "$work/mobile.log" 2>&1 &
mobile=$!
failed=0
wait "$mac" || failed=1
wait "$mobile" || failed=1
[[ "$failed" == 0 ]]
for log in "$work/mac.log" "$work/mobile.log"; do
  grep -qF '** TEST SUCCEEDED **' "$log"
  grep "testLiveFolder.*passed" "$log"
  grep "testDrawTogether.*passed" "$log"
  grep "testCrossPlatformInkPreview.*passed" "$log"
  grep "testCollaborativeNote.*passed" "$log"
  grep "testPrivateVaultCoediting.*passed" "$log"
  grep "testLinkedNote.*passed" "$log"
  grep "testPrivateExchange.*passed" "$log"
  grep "testVaultSync.*passed" "$log"
done
grep "testSaveFromStaleBaseRebases.*passed" "$work/mac.log"
# Restore to a new server with fresh read-only device tokens. Each client starts
# with an empty local cache and recovers the opposite platform's snapshot.
kill "$private"
wait "$private" || true
trap 'kill "$relay" 2>/dev/null || true' EXIT
cp "$work/test.sqlite" "$work/backup.sqlite"
mac_reader=$(openssl rand -hex 32)
mobile_reader=$(openssl rand -hex 32)
printf '[{"share":"%s","token_hash":"%s","write":false},{"share":"%s","token_hash":"%s","write":false}]' \
  "$mobile_share" "$(token_hash "$mac_reader")" "$mac_share" "$(token_hash "$mobile_reader")" > "$work/readers.json"
chmod 600 "$work/readers.json"
CAIRN_PORT=0 target/debug/cairn-server "$work/backup.sqlite" "$work/readers.json" > "$work/restore-url" &
private=$!
trap 'kill "$relay" "$private" 2>/dev/null || true' EXIT
for attempt in {1..100}; do
  [[ -s "$work/restore-url" ]] && break
  sleep 0.05
done
url=$(cat "$work/restore-url")
[[ "$url" == http://127.0.0.1:* ]]
export CAIRN_RESTORE_ONLY=1
CAIRN_PAIR_CONFIG="${url##*:}:restore:$token:$key:$mobile_share:$mac_reader" scripts/native.sh > "$work/mac-restore.log" 2>&1 &
mac=$!
CAIRN_PAIR_CONFIG="${url##*:}:restore:$token:$key:$mac_share:$mobile_reader" scripts/native.sh "$1" > "$work/mobile-restore.log" 2>&1 &
mobile=$!
wait "$mac" || failed=1
wait "$mobile" || failed=1
[[ "$failed" == 0 ]]
for log in "$work/mac-restore.log" "$work/mobile-restore.log"; do
  grep "testVaultSync.*passed" "$log"
done
cp -R tests/fixtures/Vault "$work/Vault"
grep '^CAIRN_RESULT ' "$work/mac.log" | cut -d' ' -f2 | base64 -D > "$work/Vault/Welcome.md"
test -s "$work/Vault/Welcome.md"
echo "Vault ready for Obsidian in $work/Vault"
