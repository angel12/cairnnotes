#!/bin/bash
# Generates the Swift bindings, the Rust static libraries and the Xcode project.
# Debug libraries are always built. Pass --release to also build the optimized
# libraries that the Release configuration links (target/<triple>/release).
set -euo pipefail
cd "$(dirname "$0")/.."
# CI builds the iOS libraries separately after generating bindings on the host.
host_only=0
release=0
for arg in "$@"; do
  case $arg in
    --release) release=1 ;;
    --host-only) host_only=1 ;;
    *) echo "usage: $0 [--release | --host-only]" >&2; exit 64 ;;
  esac
done
if [[ $host_only == 1 && $release == 1 ]]; then
  echo "--host-only requires a debug build" >&2
  exit 64
fi
cargo_path=$(rustup which cargo)
PATH="$(dirname "$cargo_path"):$PATH"
export PATH
cargo build --features bindings --bin bindings
cargo build --lib
target/debug/bindings generate --library target/debug/libcairn.dylib --language swift --out-dir Generated --no-format
if [[ $host_only == 0 ]]; then
  cargo build --target aarch64-apple-ios-sim --lib
  cargo build --target aarch64-apple-ios --lib
fi
if [[ $release == 1 ]]; then
  # --lib only: the debug-only relay binary refuses to compile in release.
  cargo build --release --lib
  cargo build --release --target aarch64-apple-ios-sim --lib
  cargo build --release --target aarch64-apple-ios --lib
fi
xcodegen generate
