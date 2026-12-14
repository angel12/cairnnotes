#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# == 0 ]]; then
  xcodebuild -project Cairn.xcodeproj -scheme CairnMac -destination 'platform=macOS,arch=arm64' "CAIRN_RELAY_URL=${CAIRN_RELAY_URL:-}" -derivedDataPath build/mac test
else
  xcodebuild -project Cairn.xcodeproj -scheme CairnMobile -destination "platform=iOS Simulator,id=$1" "CAIRN_RELAY_URL=${CAIRN_RELAY_URL:-}" -derivedDataPath build/mobile ARCHS=arm64 test
fi
