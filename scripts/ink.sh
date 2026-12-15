#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/ink
# PencilKit's replica manager uses the main bundle ID for preferences.
cat > build/ink/probe.plist <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.cairnnotes.InkProbe</string>
</dict></plist>
PLIST
swiftc -O -target arm64-apple-macos14 apps/apple/Ink/Ink{Document,Bridge}.swift tests/apple/Ink/*.swift tests/InkProbe.swift \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker build/ink/probe.plist \
  -o build/ink/probe
build/ink/probe
