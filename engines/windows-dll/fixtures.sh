#!/bin/bash
# Print only the disposable test root. Its launch manifest is at "$root.json".
set -euo pipefail
src="$(cd "$(dirname "$0")" && pwd)"
if [[ $# == 1 && "$1" == --emulator ]]; then
    backend=emulator
elif [[ $# == 2 && "$1" != --* && "$2" != --* ]]; then
    backend=wine
else
    echo "Usage: $0 --emulator | /path/to/wine /initialized/test/prefix" >&2
    exit 2
fi
root="$(mktemp -d /private/tmp/ourin-dll-test.XXXXXXXX)"
host="$root/helpers"
master="$root/ghost/sample/ghost/master"
plugin="$root/plugin/echo"
first="$root/retry/plugin/firstload"
mkdir -p "$host" "$master/栞" "$master/preferred" "$plugin/bin" "$root/saori" "$first"
if [[ "$backend" == emulator ]]; then
    bash "$src/tests/build-portable.sh" "$host" > "$host/imports.txt"
    cp "$host/multi32.dll" "$master/multi.dll"
    cp "$host/stateless64.dll" "$master/stateless.dll"
    cp "$host/firstload32.dll" "$first/shared_value.dll"
    cp "$host/unsupported32.dll" "$host/unsupported64.dll" "$master/"
    options=(--emulator --shiori "$master/unsupported32.dll" --shiori "$master/unsupported64.dll")
    mkdir -p "$master/辞書"
    printf 'read' > "$master/辞書/input.dic"
    printf 'unlisted' > "$master/辞書/neighbor.txt"
    for bits in 32 64; do
        module="$master/resource$bits.dll"
        cp "$host/resource$bits.dll" "$module"
        options+=(--shiori "$module" --resource "$module" "$master/辞書/input.dic")
    done
else
    OURIN_DLL_FIXTURES=1 bash "$src/build.sh" "$host"
    cp "$host/multi.dll" "$host/stateless.dll" "$master/"
    cp "$host/test32.dll" "$first/shared_value.dll"
    options=(--wine "$1" --prefix "$2" --helpers "$host")
fi
cp "$host/test32.dll" "$master/栞/Custom.dll"
cp "$host/test64.dll" "$master/Modern.dll"
cp "$host/test32.dll" "$master/yaya.dll"
cp "$host/test32.dll" "$master/preferred/yaya.dll"
cp "$host/test32.dll" "$plugin/bin/Echo.dll"
cp "$host/test64.dll" "$root/saori/Addon.dll"
printf 'charset,UTF-8\nname,Windows DLL test\nsakura.name,Test\nshiori,栞\\Custom.dll\n' > "$master/descript.txt"
printf 'charset,UTF-8\nname,Win Echo\nid,ourin-win-echo\nfilename,bin\\Echo.dll\nsecondchangeinterval,0\n' > "$plugin/descript.txt"
printf 'charset,UTF-8\nname,First load\nid,ABED14AF-F34B-4ff2-95B7-30ED37D5802D\nfilename,shared_value.dll\nsecondchangeinterval,0\n' > "$first/descript.txt"
python3 "$src/manifest.py" "${options[@]}" \
    --shiori "$master/栞/Custom.dll" --shiori "$master/Modern.dll" \
    --shiori "$master/yaya.dll" --prefer-shiori "$master/preferred/yaya.dll" \
    --shiori "$master/multi.dll" --shiori "$master/stateless.dll" --plugin "$first/shared_value.dll" \
    --plugin "$plugin/bin/Echo.dll" --saori "$root/saori/Addon.dll" > "$root.json"
printf '%s\n' "$root"
