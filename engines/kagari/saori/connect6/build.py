#!/usr/bin/env python3
"""Build a macOS static library from the pinned upstream Connect6 engine."""

import argparse
import hashlib
import os
from pathlib import Path
import platform
import shutil
import shlex
import subprocess
import tarfile
import tempfile
import urllib.request

HERE = Path(__file__).resolve().parent
VERSION = "5a67d02dddd8736e8d66b207ba2f0280964265ae"
DIGEST = "6cb67a868115092eb4358e85dc8154117b11b0322c1b0fe7d3fdbf054e1c83b8"
ARCHIVE_ROOT = f"connect6_mio-{VERSION}"
URL = f"https://codeload.github.com/Tatakinov/connect6_mio/tar.gz/{VERSION}"
FILES = ("LICENSE", "connect6.cc", "connect6.h", "misc.h", "node.h", "or_node.h", "and_node.h")


def verify(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(65536), b""):
            digest.update(chunk)
    if digest.hexdigest() != DIGEST:
        raise RuntimeError(f"SHA-256 mismatch for {path}")


def fetch(cache):
    cache.mkdir(parents=True, exist_ok=True)
    archived = cache / f"{ARCHIVE_ROOT}.tar.gz"
    if archived.exists():
        verify(archived)
        return archived
    with tempfile.TemporaryDirectory(prefix=".connect6-download-", dir=cache) as directory:
        temporary = Path(directory) / archived.name
        with urllib.request.urlopen(URL, timeout=30) as remote, temporary.open("wb") as local:
            shutil.copyfileobj(remote, local)
        verify(temporary)
        temporary.replace(archived)
    return archived


def extract(download, work):
    with tarfile.open(download, "r:gz") as archive:
        for name in FILES:
            member = archive.getmember(f"{ARCHIVE_ROOT}/{name}")
            if not member.isfile() or member.size > 1024 * 1024:
                raise RuntimeError(f"Unexpected archive member {member.name}")
            with archive.extractfile(member) as source, (work / name).open("xb") as local:
                shutil.copyfileobj(source, local)
    if (work / "LICENSE").read_bytes() != (HERE / "LICENSE.mio.txt").read_bytes():
        raise RuntimeError("The repository's upstream license differs from the pinned archive")


def tool(name, default):
    return shlex.split(os.environ.get(name, default))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=("arm64", "x86_64"), default=platform.machine())
    parser.add_argument("--cache", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if args.arch not in ("arm64", "x86_64"):
        parser.error("A supported macOS architecture is required")
    archive = fetch(args.cache.resolve())
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory(prefix=".connect6-build-", dir=output) as directory:
        work = Path(directory)
        extract(archive, work)
        with (HERE / "upstream.patch").open("rb") as patch:
            subprocess.run(["/usr/bin/patch", "-F", "0", "-p1", "-i", "-"], cwd=work,
                           stdin=patch, check=True, timeout=30)
        flags = ["-arch", args.arch, "-mmacosx-version-min=13.0", "-std=c++17",
                 "-O3", "-DNDEBUG", "-fvisibility=hidden", "-I", str(work)]
        objects = []
        for source in (work / "connect6.cc", HERE / "module.cpp"):
            obj = work / (source.stem + ".o")
            subprocess.run(tool("CXX", "/usr/bin/clang++") + [*flags, "-c", str(source), "-o", str(obj)],
                           check=True, timeout=90)
            objects.append(str(obj))
        library = work / "libmio.a"
        subprocess.run(tool("AR", "/usr/bin/ar") + ["rcs", str(library), *objects], check=True, timeout=30)
        architecture = subprocess.check_output(["/usr/bin/lipo", "-archs", str(library)], text=True, timeout=30).split()
        if architecture != [args.arch]:
            raise RuntimeError(f"Unexpected Connect6 archive architectures: {architecture}")
        library.replace(output / library.name)
        (work / "LICENSE").replace(output / "LICENSE.mio.txt")


if __name__ == "__main__":
    main()
