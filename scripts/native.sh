#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# == 0 ]]; then
  platform=( -scheme CairnMac -destination 'platform=macOS,arch=arm64' -derivedDataPath build/mac )
  suite=MacTests
else
  platform=( -scheme CairnMobile -destination "platform=iOS Simulator,id=$1" -derivedDataPath build/mobile ARCHS=arm64 )
  suite=MobileTests
fi
if [[ ${CAIRN_RESTORE_ONLY:-} == 1 ]]; then
  platform+=( "-only-testing:$suite/SyncTests/testVaultSync" )
fi
mkdir -p build
log=$(mktemp "build/native-$suite.XXXXXXXX")
trap 'if [[ $? == 0 ]]; then rm -f "$log"; else echo "Native test log saved at $log" >&2; fi' EXIT
xcodebuild -project Cairn.xcodeproj -configuration Debug "${platform[@]}" "CAIRN_RELAY_URL=${CAIRN_RELAY_URL:-}" \
  "CAIRN_PAIR_CONFIG=${CAIRN_PAIR_CONFIG:-}" "CAIRN_INK_CONFIG=${CAIRN_INK_CONFIG:-}" test 2>&1 | tee "$log"
# A green run can hide skipped tests: the sync tests skip unless
# ./scripts/roundtrip.sh supplies a relay and CAIRN_PAIR_CONFIG.
skipped=$(/usr/bin/grep -E "^Test Case '.*' skipped" "$log" | /usr/bin/sed -E "s/^Test Case '-?\[?([^]']*)\]?' skipped.*/\1/" | sort -u || true)
if [[ -n $skipped ]]; then
  count=$(wc -l <<<"$skipped" | tr -d ' ')
  echo
  echo "WARNING: $count test(s) were SKIPPED, not passed:"
  sed 's/^/  - /' <<<"$skipped"
  echo "Sync tests run only under ./scripts/roundtrip.sh, which supplies a relay and CAIRN_PAIR_CONFIG."
  if [[ -n ${GITHUB_ACTIONS:-} ]]; then
    echo "::warning title=Skipped native tests::$count test(s) skipped; see the job log for the list."
  fi
else
  echo "No tests were skipped."
fi
