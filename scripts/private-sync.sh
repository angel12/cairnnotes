#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$(dirname "$(rustup which cargo)"):$PATH"
cargo build -p cairn-server -p cairn-agent
swiftc apps/apple/PrivateSync.swift tests/PrivateSyncProbe.swift -o target/private-probe
python3 tests/pair_tool.py
python3 tests/private_sync.py
python3 tests/live_server.py
python3 tests/admin_retention.py
python3 tests/admin_web.py
python3 tests/identity_server.py
python3 tests/operations_server.py
swiftc -Xcc "-fmodule-map-file=$PWD/Generated/cairnFFI.modulemap" Generated/cairn.swift \
  apps/apple/Ink/Ink{Document,Collaboration}.swift apps/apple/{NoteFile,VaultDisk,PrivateSync,SyncArchive,SyncPlan,SyncVault,Membership,LiveWire,LiveSync}.swift \
  tests/VaultSyncProbe.swift target/debug/libcairn.a -o target/vault-sync-probe
python3 tests/vault_restore.py
