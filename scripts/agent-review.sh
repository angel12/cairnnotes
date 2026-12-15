#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$(dirname "$(rustup which cargo)"):$PATH"
cargo build --locked -p cairn-agent
swiftc -Xcc "-fmodule-map-file=$PWD/Generated/cairnFFI.modulemap" Generated/cairn.swift \
  apps/apple/Ink/InkDocument.swift apps/apple/{NoteFile,VaultDisk,AgentStore}.swift tests/AgentReview.swift target/debug/libcairn.a \
  -o target/agent-review
target/agent-review "$PWD/target/debug/cairn"
