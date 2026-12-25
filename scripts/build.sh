#!/bin/bash
# Builds CairnMac and CairnMobile (simulator). Pass Release to build the Release
# configuration; it links the libraries from `./scripts/prepare.sh --release`.
set -eu
cd "$(dirname "$0")/.."
simulator_only=0
if [[ ${1:-} == --simulator-only ]]; then
  simulator_only=1
  shift
fi
configuration=${1:-Debug}
case $configuration in
  Debug) profile=debug prepare=./scripts/prepare.sh ;;
  Release) profile=release prepare="./scripts/prepare.sh --release" ;;
  *) echo "usage: $0 [--simulator-only] [Debug|Release]" >&2; exit 64 ;;
esac
for library in target/$profile/libcairn.a target/aarch64-apple-ios-sim/$profile/libcairn.a; do
  [[ -f $library ]] || { echo "$library is missing; run $prepare first." >&2; exit 1; }
done
if [[ $simulator_only == 0 ]]; then
  xcodebuild -quiet -project Cairn.xcodeproj -scheme CairnMac -configuration "$configuration" -destination 'platform=macOS,arch=arm64' -derivedDataPath build/mac ARCHS=arm64 build
fi
xcodebuild -quiet -project Cairn.xcodeproj -scheme CairnMobile -configuration "$configuration" -destination 'generic/platform=iOS Simulator' -derivedDataPath build/mobile ARCHS=arm64 build
