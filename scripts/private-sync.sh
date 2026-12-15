#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$(dirname "$(rustup which cargo)"):$PATH"
cargo build -p cairn-server -p cairn-agent
swiftc apps/apple/PrivateSync.swift tests/PrivateSyncProbe.swift -o target/private-probe
python3 tests/private_sync.py
swiftc -Xcc "-fmodule-map-file=$PWD/Generated/cairnFFI.modulemap" Generated/cairn.swift \
  apps/apple/Ink/InkDocument.swift apps/apple/{NoteFile,VaultDisk,PrivateSync,SyncArchive,SyncPlan,SyncVault,Membership}.swift \
  tests/VaultSyncProbe.swift target/debug/libcairn.a -o target/vault-sync-probe
python3 tests/vault_restore.py
