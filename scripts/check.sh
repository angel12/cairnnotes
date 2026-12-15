#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$(dirname "$(rustup which cargo)"):$PATH"
cargo fmt --all --check
cargo clippy --workspace --all-targets --all-features -- -D warnings
cargo test --workspace --all-features
cargo doc --workspace --no-deps
scripts/private-sync.sh
cargo build --features relay --bin relay
swiftc -D DEBUG -Xcc "-fmodule-map-file=$PWD/Generated/cairnFFI.modulemap" Generated/cairn.swift apps/apple/NoteFile.swift tests/Exchange.swift target/debug/libcairn.a -o target/exchange
python3 tests/reconnect.py
(cd tests/fixtures/Vault && shasum -a 256 -c ../hashes.txt)
mkdir -p build
swiftc -Xcc "-fmodule-map-file=$PWD/Generated/cairnFFI.modulemap" Generated/cairn.swift apps/apple/{NoteFile,VaultDisk,VaultIndex}.swift tests/LocalVault.swift target/debug/libcairn.a -o target/local-probe
python3 tests/recovery.py
