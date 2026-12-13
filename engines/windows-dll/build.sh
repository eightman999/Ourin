#!/bin/bash
# Optional developer tool. No compiler, Wine or PE is installed by the Xcode build.
set -euo pipefail
src="$(cd "$(dirname "$0")" && pwd)"
out="${1:-$src/../../build/engines/windows-dll}"
mkdir -p "$out"
for arch in x86 x86_64; do
    if [[ "$arch" == x86 ]]; then bits=32; mingw=i686; else bits=64; mingw=x86_64; fi
    if command -v "$mingw-w64-mingw32-gcc" >/dev/null; then
        cc=("$mingw-w64-mingw32-gcc")
    else
        cc=(zig cc -target "$arch-windows-gnu")
    fi
    flags=(-std=c11 -Wall -Wextra -Werror -Os -s)
    "${cc[@]}" "${flags[@]}" "$src/host.c" -o "$out/ourin-dll$bits.exe" -lbcrypt -luser32
    if [[ "${OURIN_DLL_FIXTURES:-0}" == 1 ]]; then
        "${cc[@]}" "${flags[@]}" -shared "$src/fixture.c" -o "$out/test$bits.dll"
        if [[ "$bits" == 32 ]]; then
            "${cc[@]}" "${flags[@]}" -shared -DOURIN_MULTI_ONLY "$src/fixture.c" -o "$out/multi.dll"
        else
            "${cc[@]}" "${flags[@]}" -shared -DOURIN_REQUEST_ONLY "$src/fixture.c" -o "$out/stateless.dll"
        fi
    fi
done
