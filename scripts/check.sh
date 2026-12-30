#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$(dirname "$(rustup which cargo)"):$PATH"
cargo fmt --all --check
# Shipped Swift must not crash on an unexpected nil or failed cast (#46).
unwrap='[]A-Za-z0-9_)]!([^="]|$)|try!|as! '
# Guard the pattern itself: BSD grep treats `\]` in a bracket as a literal
# backslash and once missed most unwraps.
for sample in 'a.b!' 'f()!' 'x[0]!' 'p!.q' 'try! f()' 'x as! T'; do
  /usr/bin/grep -qE "$unwrap" <<<"$sample" || { echo "unwrap lint misses: $sample" >&2; exit 1; }
done
for sample in 'a != b' '!flag' 'x as? T' 'print("hi!")'; do
  if /usr/bin/grep -qE "$unwrap" <<<"$sample"; then echo "unwrap lint flags: $sample" >&2; exit 1; fi
done
if /usr/bin/grep -rnE --include='*.swift' "$unwrap" apps/apple; then
  echo "Replace force unwraps, try! and as! in apps/apple with guarded errors." >&2
  exit 1
fi
cargo clippy --workspace --all-targets --all-features --locked -- -D warnings
cargo test --workspace --all-features --locked
cargo doc --workspace --no-deps
scripts/agent-review.sh
scripts/private-sync.sh
cargo build --features relay --bin relay
swiftc -D DEBUG -Xcc "-fmodule-map-file=$PWD/Generated/cairnFFI.modulemap" Generated/cairn.swift apps/apple/NoteFile.swift tests/Exchange.swift target/debug/libcairn.a -o target/exchange
python3 tests/reconnect.py
(cd tests/fixtures/Vault && shasum -a 256 -c ../hashes.txt)
mkdir -p build
swiftc -Xcc "-fmodule-map-file=$PWD/Generated/cairnFFI.modulemap" Generated/cairn.swift apps/apple/Ink/InkDocument.swift apps/apple/{NoteFile,NoteSearch,VaultDisk,VaultIndex}.swift tests/LocalVault.swift target/debug/libcairn.a -o target/local-probe
python3 tests/recovery.py
