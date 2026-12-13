#!/bin/bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
out="${OURIN_DLL_PRODUCTS_DIR:-$root/build/engines/portable-dll}"
mkdir -p "$out"
[[ $# -gt 0 ]] || exit 2
# A single-arch test build and a Universal build can share the checkout.
# Keep intermediate slices private and only publish the verified executable.
work="$(mktemp -d "$out/dialog.XXXXXXXX")"
trap 'rm -f "$work/dialog-arm64" "$work/dialog-x86_64" "$work/ourin-dll-dialog"; rmdir "$work"' EXIT
sdk="$(xcrun --sdk macosx --show-sdk-path)"
inputs=()
for arch in "$@"; do
    case "$arch" in
        arm64|x86_64) ;;
        *) echo "Unsupported dialog architecture: $arch" >&2; exit 2 ;;
    esac
    product="$work/dialog-$arch"
    xcrun --sdk macosx swiftc -swift-version 5 -O -parse-as-library -module-name OurinDLLDialog \
        -target "$arch-apple-macosx11.0" -sdk "$sdk" -DOURIN_DIALOG_HELPER \
        "$root/Ourin/Compat/WindowsDLLDialog.swift" "$here/Presenter.swift" "$here/Program.swift" \
        -o "$product"
    [[ -s "$product" ]] || { echo "Missing compiled dialog for $arch" >&2; exit 1; }
    inputs+=("$product")
done
lipo -create -output "$work/ourin-dll-dialog" "${inputs[@]}"
for arch in "$@"; do
    lipo "$work/ourin-dll-dialog" -verify_arch "$arch"
done
mv -f "$work/ourin-dll-dialog" "$out/ourin-dll-dialog"
