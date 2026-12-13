#!/bin/bash
# Local macOS executable. No Wine, Windows SDK or cross-compiler.
set -euo pipefail
cd "$(dirname "$0")"
ROOT="$(cd ../../.. && pwd)"
output="$ROOT/build/engines/portable-dll"
products="${OURIN_DLL_PRODUCTS_DIR:-$output}"
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
export CARGO_TARGET_DIR="$output/macos" CARGO_NET_OFFLINE=true UNICORN_NO_PKG_CONFIG=1
# Xcode prepends its own toolchain to PATH. CMake drops all configured
# options when the compiler path changes between Xcode and shell builds.
export CC=/usr/bin/cc CXX=/usr/bin/c++
export MACOSX_DEPLOYMENT_TARGET=11.0
unicorn="$(python3 prepare.py "$output")"
# The path is a TOML string, including any spaces in the checkout path.
config="$(python3 -c 'import json,sys; print("paths=" + json.dumps(sys.argv[1:]))' "$unicorn")"
inputs=()
for arch in "$@"; do
    case "$arch" in
        arm64) target=aarch64-apple-darwin ;;
        x86_64) target=x86_64-apple-darwin ;;
        *) echo "Unsupported target: $arch" >&2; exit 2 ;;
    esac
    export ARCHFLAGS="-arch $arch"
    cargo --config "$config" build --release --locked --offline --target "$target"
    inputs+=("$CARGO_TARGET_DIR/$target/release/ourin-dll-emulator")
done
if [[ $# -eq 0 ]]; then
    echo 'Pass one or more target architectures, e.g. bash build.sh arm64 x86_64' >&2
    exit 2
fi
mkdir -p "$products"
work="$(mktemp -d "$products/emulator.XXXXXXXX")"
trap 'rm -f "$work/ourin-dll-emulator"; rmdir "$work"' EXIT
lipo -create -output "$work/ourin-dll-emulator" "${inputs[@]}"
for arch in "$@"; do
    lipo "$work/ourin-dll-emulator" -verify_arch "$arch"
done
mv -f "$work/ourin-dll-emulator" "$products/ourin-dll-emulator"
licenses="$products/licenses"
mkdir -p "$licenses"
cp "$unicorn"/{COPYING,COPYING.LGPL2,COPYING_GLIB,CREDITS.TXT,AUTHORS.TXT} "$licenses/"
cp Cargo.lock "$licenses/"
cp NOTICE.txt "$licenses/"
