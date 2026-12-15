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
xcodebuild -project Cairn.xcodeproj -configuration Debug "${platform[@]}" "CAIRN_RELAY_URL=${CAIRN_RELAY_URL:-}" \
  "CAIRN_PAIR_CONFIG=${CAIRN_PAIR_CONFIG:-}" "CAIRN_INK_CONFIG=${CAIRN_INK_CONFIG:-}" test
