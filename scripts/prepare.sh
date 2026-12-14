#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$(dirname "$(rustup which cargo)"):$PATH"
cargo build --features bindings --bin bindings
cargo build --lib
target/debug/bindings generate --library target/debug/libcairn.dylib --language swift --out-dir Generated --no-format
cargo build --target aarch64-apple-ios-sim --lib
cargo build --target aarch64-apple-ios --lib
xcodegen generate
