#!/bin/bash
# Build SDK-free PE fixtures only. Never load the binaries into the build process.
set -euo pipefail
src="$(cd "$(dirname "$0")" && pwd)"
out="${1:?Usage: build-portable.sh output-directory}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
obj="$(mktemp -d "$out/.portable-objects.XXXXXXXX")"
trap 'rm -rf "$obj"' EXIT
PATH="$PATH:/opt/homebrew/opt/llvm/bin:/usr/local/opt/llvm/bin"
for tool in clang lld-link llvm-dlltool llvm-readobj; do
    command -v "$tool" >/dev/null || { echo "Missing: $tool" >&2; exit 1; }
done

# Generate the import libraries from the exact API surface. Win32 stdcall has
# decorated object symbols but undecorated PE import-table names.
make_imports() {
    local module="$1" symbol
    shift
    {
        printf 'LIBRARY %s.dll\nEXPORTS\n' "$module"
        for symbol in "$@"; do
            if [[ "$bits" == 64 ]]; then symbol="${symbol%@*}"; fi
            printf '%s\n' "$symbol"
        done
    } > "$obj/$module.def"
    llvm-dlltool -m "$arch" -k -d "$obj/$module.def" -l "$obj/$module.lib"
}

for bits in 32 64; do
    if [[ "$bits" == 32 ]]; then
        target=i686; arch=i386; machine=x86
    else
        target=x86_64; arch=i386:x86-64; machine=x64
    fi
    make_imports kernel32 GlobalAlloc@8 GlobalFree@4 GlobalSize@4 ExitProcess@4 \
        CreateFileW@28 ReadFile@20 WriteFile@20 CloseHandle@4
    make_imports user32 MessageBoxA@16 MessageBoxW@16 MessageBoxExA@20 MessageBoxIndirectW@4
    for kind in test multi stateless unsupported firstload resource dialog; do
        case "$kind" in
            test) define=OURIN_CLASSIC ;;
            multi) define=OURIN_MULTI_ONLY ;;
            stateless) define=OURIN_REQUEST_ONLY ;;
            unsupported) define=OURIN_UNSUPPORTED ;;
            firstload) define=OURIN_FIRSTLOAD ;;
            resource) define=OURIN_RESOURCE ;;
            dialog) define=OURIN_DIALOG ;;
        esac
        name="$kind$bits"
        clang -target "$target-pc-windows-msvc" -std=c11 -ffreestanding -nostdinc \
            -fno-stack-protector -fno-builtin -Oz -Wall -Wextra -Werror -D"$define" \
            -c "$src/portable_fixture.c" -o "$obj/$name.obj"
        lld-link /dll /noentry /nodefaultlib /noimplib /timestamp:0 /machine:"$machine" \
            /out:"$out/$name.dll" "$obj/$name.obj" "$obj/kernel32.lib" "$obj/user32.lib"
        llvm-readobj --coff-imports --coff-exports "$out/$name.dll"
    done
done
