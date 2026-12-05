#!/usr/bin/env bash
# Builds the pinned SpotiFLAC Rust engine for Vitrine on macOS.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENGINE="$ROOT/vendor/spotiflac-engine"
RUST="$ENGINE/rust_backend"
[[ -f "$RUST/Cargo.toml" ]] || { echo "Initialize git submodules first: git submodule update --init --recursive" >&2; exit 1; }
[[ "$(uname -s)" == "Darwin" ]] || { echo "The iOS engine requires macOS and Xcode." >&2; exit 1; }
if command -v brew >/dev/null 2>&1; then export LIBCLANG_PATH="${LIBCLANG_PATH:-$(brew --prefix llvm 2>/dev/null)/lib}"; fi
cd "$RUST"
export CARGO_TARGET_DIR="$RUST/target"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-11.0}"
export IPHONEOS_DEPLOYMENT_TARGET=16.0
rustup target add aarch64-apple-ios
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
export BINDGEN_EXTRA_CLANG_ARGS_aarch64_apple_ios="-isysroot \"$SDK\" --target=arm64-apple-ios16.0"
echo "==> building host library for UniFFI binding generation"
cargo build --locked --release -p spotiflac-mobile
HOST_LIBRARY="$CARGO_TARGET_DIR/release/libspotiflac_mobile.dylib"
[[ -f "$HOST_LIBRARY" ]] || { echo "Missing host UniFFI library: $HOST_LIBRARY" >&2; exit 1; }
echo "==> generating Swift bindings"
cargo run --locked -p spotiflac-bindgen -- generate --library "$HOST_LIBRARY" --language swift --out-dir "$CARGO_TARGET_DIR/bindings/swift" --no-format
echo "==> building iOS arm64 static library"
cargo build --locked --release -p spotiflac-mobile --target aarch64-apple-ios
IOS_DIR="$CARGO_TARGET_DIR/ios"
HEADERS_DIR="$IOS_DIR/headers"
mkdir -p "$HEADERS_DIR"
cp "$CARGO_TARGET_DIR/bindings/swift/SpotiFLACBackendFFI.h" "$HEADERS_DIR/"
cp "$CARGO_TARGET_DIR/bindings/swift/SpotiFLACBackendFFI.modulemap" "$HEADERS_DIR/module.modulemap"
cp "$CARGO_TARGET_DIR/bindings/swift/SpotiFLACBackend.swift" "$IOS_DIR/"
IOS_LIBRARY="$CARGO_TARGET_DIR/aarch64-apple-ios/release/libspotiflac_mobile.a"
[[ -f "$IOS_LIBRARY" ]] || { echo "Missing iOS static library: $IOS_LIBRARY" >&2; exit 1; }
echo "SpotiFLAC engine ready for Theos."
