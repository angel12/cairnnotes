#!/bin/bash
# Generates the Swift bindings, the Rust static libraries and the Xcode project.
# Debug libraries are always built. Pass --release to also build the optimized
# libraries that the Release configuration links (target/<triple>/release).
set -euo pipefail
cd "$(dirname "$0")/.."
release=0
for arg in "$@"; do
  case $arg in
    --release) release=1 ;;
    *) echo "usage: $0 [--release]" >&2; exit 64 ;;
  esac
done
export PATH="$(dirname "$(rustup which cargo)"):$PATH"
cargo build --features bindings --bin bindings
cargo build --lib
target/debug/bindings generate --library target/debug/libcairn.dylib --language swift --out-dir Generated --no-format
cargo build --target aarch64-apple-ios-sim --lib
cargo build --target aarch64-apple-ios --lib
if [[ $release == 1 ]]; then
  # --lib only: the debug-only relay binary refuses to compile in release.
  cargo build --release --lib
  cargo build --release --target aarch64-apple-ios-sim --lib
  cargo build --release --target aarch64-apple-ios --lib
fi
xcodegen generate
