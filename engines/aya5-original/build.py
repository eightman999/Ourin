#!/usr/bin/env python3
"""Build umeici's fixed AYA 5.8 release using its original POSIX interpreter."""

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
import zipfile

sys.dont_write_bytecode = True
from port import apply

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
LIBRARY = "libaya5original.dylib"
HOST = "aya5-original-shiolink"
LIMIT = 16 * 1024 * 1024


def read_checked(pin, cache):
    path = cache / pin["filename"]
    if path.is_file():
        with path.open("rb") as stream:
            raw = stream.read(LIMIT + 1)
    else:
        with urllib.request.urlopen(pin["url"], timeout=30) as remote:
            raw = remote.read(LIMIT + 1)
    if len(raw) > LIMIT or hashlib.sha256(raw).hexdigest() != pin["sha256"]:
        raise ValueError(f"{path.name} SHA-256 mismatch")
    if not path.exists():
        with tempfile.TemporaryDirectory(prefix=".aya5-download-", dir=cache) as directory:
            temporary = Path(directory) / path.name
            temporary.write_bytes(raw)
            temporary.replace(path)
    return path


def extract_source(archive, output):
    output.mkdir()
    with zipfile.ZipFile(archive) as package:
        for member in package.infolist():
            name = PurePosixPath(member.filename)
            if len(name.parts) != 2 or name.parts[0] != "aya5_240":
                continue
            if name.suffix not in {".cpp", ".h"} and name.name not in {"readme.txt", "makefile.posix"}:
                continue
            if member.file_size > LIMIT:
                raise ValueError(f"Unexpected source member {member.filename}")
            with package.open(member) as source, (output / name.name).open("xb") as target:
                shutil.copyfileobj(source, target)


def extract_regex(archive, output):
    with tarfile.open(archive, "r:gz") as package:
        for member in package:
            parts = PurePosixPath(member.name).parts
            if len(parts) < 3 or parts[0] != "regex-boost-1.92.0" or parts[1] != "include":
                continue
            if ".." in parts or member.issym() or member.islnk():
                raise ValueError(f"Unsafe Boost.Regex member {member.name}")
            if member.isdir():
                continue
            if not member.isfile() or member.size > LIMIT:
                raise ValueError(f"Unexpected Boost.Regex member {member.name}")
            target = output.joinpath(*parts[1:])
            target.parent.mkdir(parents=True, exist_ok=True)
            with package.extractfile(member) as source, target.open("xb") as destination:
                shutil.copyfileobj(source, destination)
    return output / "include"


def build_product(source, includes, architectures, work):
    clang = subprocess.check_output(["/usr/bin/xcrun", "--find", "clang++"], text=True, timeout=30).strip()
    sdk = subprocess.check_output(["/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path"],
                                  text=True, timeout=30).strip()
    flags = [component for arch in architectures for component in ("-arch", arch)] + [
        "-isysroot", sdk, "-mmacosx-version-min=13.0", "-std=c++17", "-O2", "-fPIC", "-DBOOST_REGEX_STANDALONE",
    ]
    library_flags = [*flags, "-dynamiclib", "-liconv", "-install_name", "@rpath/" + LIBRARY]
    library_flags.extend(f"-Wl,-exported_symbol,_{name}" for name in ("load", "request", "unload"))
    command = [
        "/usr/bin/make", "-f", "makefile.posix", "-j4", "CXX=" + shlex.quote(clang), "LD=" + shlex.quote(clang),
        "STRIP=/usr/bin/true", f"LIBAYA5={LIBRARY}", "LIBBOOST_REGEX_A=", "BOOST_INCLUDES=" + shlex.quote(str(includes)),
        "CXXFLAGS=" + shlex.join(flags), "LDFLAGS=" + shlex.join(library_flags),
    ]
    subprocess.run(command, cwd=source, check=True, timeout=240)
    objects = [str(obj) for obj in sorted(source.glob("*.o"))]
    subprocess.run([clang, *flags, str(HERE / "shiolink.cpp"), *objects, "-liconv", "-o", str(work / HOST)],
                   check=True, timeout=60)
    for product in (source / LIBRARY, work / HOST):
        actual = subprocess.check_output(["/usr/bin/lipo", "-archs", str(product)],
                                         text=True, timeout=30).split()
        if set(actual) != set(architectures):
            raise ValueError(f"{product.name} has unexpected architectures {actual}")
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(product)], check=True, timeout=30)
    return source / LIBRARY, work / HOST


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--cache", type=Path, default=ROOT / "build/deps/aya5-original")
    parser.add_argument("--arch", choices=("arm64", "x86_64", "universal2"), default="universal2")
    args = parser.parse_args()
    cache = args.cache.resolve()
    output = args.output.resolve()
    cache.mkdir(parents=True, exist_ok=True)
    output.mkdir(parents=True, exist_ok=True)
    pins = json.loads((HERE / "UPSTREAM.json").read_text())
    names = ("aya5", "boost_regex", "boost_license")
    archives = {name: read_checked(pins[name], cache) for name in names}
    architectures = ["arm64", "x86_64"] if args.arch == "universal2" else [args.arch]

    with tempfile.TemporaryDirectory(prefix=".aya5-build-", dir=output) as directory:
        work = Path(directory)
        source = work / "source"
        extract_source(archives["aya5"], source)
        includes = extract_regex(archives["boost_regex"], work / "regex")
        apply(source)
        library, host = build_product(source, includes, architectures, work)
        metadata = {
            "engine": "AYA5", "version": pins["aya5"]["version"], "abi": "ukagaka",
            "architectures": architectures, "minimum_macos": "13.0", "upstream": pins,
            "files": {path.name: hashlib.sha256(path.read_bytes()).hexdigest() for path in (library, host)},
        }
        library.replace(output / library.name)
        host.replace(output / host.name)
        shutil.copyfile(source / "readme.txt", output / "LICENSE.AYA5.txt")
        shutil.copyfile(archives["boost_license"], output / "LICENSE.Boost.txt")
        mt_license = (source / "mt19937ar.cpp").read_bytes().split(b"*/", 1)[0].removeprefix(b"/*")
        (output / "NOTICE.MT19937.txt").write_bytes(mt_license)
        shutil.copyfile(HERE / "UPSTREAM.json", output / "UPSTREAM.json")
        (output / "BUILD.json").write_text(json.dumps(metadata, indent=2) + "\n")


if __name__ == "__main__":
    main()
