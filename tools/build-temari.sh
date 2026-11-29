#!/usr/bin/env bash
set -euo pipefail

repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
native="$repo/ios-native/Native/Temari"
output="$repo/ios-native/.build/temari"
mode="${1:-host}"
toolchain=1.85.1
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
command -v rustup >/dev/null || { printf '%s\n' 'Install Rust with rustup before building Temari.' >&2; exit 1; }

case "$mode" in
    host) target="$(rustc +"$toolchain" -vV | sed -n 's/^host: //p')" ;;
    ios) target=aarch64-apple-ios; export IPHONEOS_DEPLOYMENT_TARGET=15.0 ;;
    *) printf '%s\n' 'Usage: tools/build-temari.sh [host|ios]' >&2; exit 2 ;;
esac

# staticlib compilation needs the Rust target standard library, not an Apple linker.
cargo +"$toolchain" rustc --manifest-path "$native/Cargo.toml" --locked --offline \
    --release --lib --crate-type staticlib --target "$target" --target-dir "$output/cargo"
mkdir -p "$output/$mode"
cp "$output/cargo/$target/release/libtemari.a" "$output/$mode/libtemari.a"
printf 'Temari %s: %s\n' "$target" "$output/$mode/libtemari.a"
