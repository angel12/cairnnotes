#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swiftc -O -Xcc "-fmodule-map-file=$PWD/Generated/cairnFFI.modulemap" Generated/cairn.swift tests/Scan.swift target/debug/libcairn.a -o target/scan-experiment
/usr/bin/time -l target/scan-experiment
