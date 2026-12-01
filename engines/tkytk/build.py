#!/usr/bin/env python3
"""Build the independent tkytk SHIOLINK host with the official Lua 5.2.3 release."""

import argparse
import hashlib
import io
import json
from pathlib import Path
import platform
import subprocess
import tarfile
import tempfile
import urllib.request


HERE = Path(__file__).resolve().parent
REPOSITORY = HERE.parents[1]
TARGET_OS = "11.0"
MAX_ARCHIVE_BYTES = 1_000_000


def lua_source(pin, archive, directory):
    if archive is None:
        with urllib.request.urlopen(pin["url"], timeout=30) as response:
            data = response.read(MAX_ARCHIVE_BYTES + 1)
    else:
        with archive.open("rb") as source:
            data = source.read(MAX_ARCHIVE_BYTES + 1)
    if len(data) > MAX_ARCHIVE_BYTES or hashlib.sha256(data).hexdigest() != pin["sha256"]:
        raise ValueError("Lua download size or SHA-256 does not match the pin")

    prefix = "lua-" + pin["version"] + "/"
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as source:
        for member in source:
            if not member.name.startswith(prefix):
                continue
            name = member.name.removeprefix(prefix)
            if name != "doc/readme.html" and not name.startswith("src/"):
                continue
            relative = Path(name)
            if relative.is_absolute() or ".." in relative.parts or not (member.isfile() or member.isdir()):
                raise ValueError("Unexpected entry in Lua source archive: " + name)
            if member.isfile():
                target = directory / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                with source.extractfile(member) as file:
                    target.write_bytes(file.read())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=["arm64", "x86_64"], default=platform.machine())
    parser.add_argument("--lua-archive", type=Path)
    parser.add_argument("--output", type=Path, default=REPOSITORY / "build/engines/tkytk")
    args = parser.parse_args()
    if platform.system() != "Darwin" or args.arch not in ("arm64", "x86_64"):
        parser.error("this build targets macOS arm64 or x86_64")

    metadata = (HERE / "UPSTREAM.json").read_bytes()
    pin = json.loads(metadata)["lua"]
    sdk = subprocess.check_output(["/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
    flags = ["-arch", args.arch, "-isysroot", sdk, "-mmacosx-version-min=" + TARGET_OS]
    output = args.output.resolve()
    with tempfile.TemporaryDirectory(prefix="ourin-tkytk-build-") as temporary:
        source = Path(temporary)
        lua_source(pin, args.lua_archive, source)
        src = source / "src"
        subprocess.run([
            "/usr/bin/make", "-C", str(src), "-j4", "CC=/usr/bin/clang",
            "MYCFLAGS=" + " ".join(["-DLUA_USE_MACOSX", *flags]), "liblua.a",
        ], check=True)
        product = source / "tkytk-shiolink"
        subprocess.run([
            "/usr/bin/clang++", *flags, "-std=c++17", "-O2", "-Wall", "-Wextra", "-Werror",
            "-I", str(src), str(HERE / "main.cpp"), str(src / "liblua.a"), "-liconv", "-o", str(product),
        ], check=True)
        output.mkdir(parents=True, exist_ok=True)
        (output / product.name).write_bytes(product.read_bytes())
        (output / product.name).chmod(0o755)
        (output / "LICENSE.lua.html").write_bytes((source / "doc/readme.html").read_bytes())
        (output / "UPSTREAM.json").write_bytes(metadata)
        (output / "BUILD.json").write_text(json.dumps({
            "architecture": args.arch,
            "deployment_target": TARGET_OS,
            "binary_sha256": hashlib.sha256(product.read_bytes()).hexdigest(),
            "lua_sha256": pin["sha256"],
        }, indent=2) + "\n")
    print(output / "tkytk-shiolink")


if __name__ == "__main__":
    main()
