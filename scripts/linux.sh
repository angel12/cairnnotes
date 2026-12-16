#!/bin/bash
# Build and test the Linux desktop shell. Does not open a window.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$(dirname "$(rustup which cargo)"):$PATH"
cargo test --locked -p cairn-linux
cargo build --locked -p cairn-linux
echo "Run: target/debug/cairn-linux /path/to/vault"
