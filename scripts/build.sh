#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
xcodebuild -quiet -project Cairn.xcodeproj -scheme CairnMac -destination 'platform=macOS,arch=arm64' -derivedDataPath build/mac build
xcodebuild -quiet -project Cairn.xcodeproj -scheme CairnMobile -destination 'generic/platform=iOS Simulator' -derivedDataPath build/mobile ARCHS=arm64 build
