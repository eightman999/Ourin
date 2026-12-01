#!/usr/bin/env python3
"""Build Ourin's isolated debeso-compatible helper from pinned SQLite 2 source."""

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
MAX_ARCHIVE_BYTES = 8 * 1024 * 1024
MAX_SOURCE_BYTES = 24 * 1024 * 1024
DEPLOYMENT_TARGET = "13.0"


def verify(payload, pin):
    if len(payload) > MAX_ARCHIVE_BYTES or hashlib.sha256(payload).hexdigest() != pin["sha256"]:
        raise ValueError("SQLite 2 source archive has an unexpected size or SHA-256")


def acquire(args, pin):
    archive = args.archive or args.cache / "sqlite-2.8.17.tar.gz"
    if args.archive is not None or archive.exists():
        with archive.open("rb") as stream:
            verify(stream.read(MAX_ARCHIVE_BYTES + 1), pin)
        return archive

    args.cache.mkdir(parents=True, exist_ok=True)
    with urllib.request.urlopen(pin["url"], timeout=45) as response:
        payload = response.read(MAX_ARCHIVE_BYTES + 1)
    verify(payload, pin)
    with tempfile.NamedTemporaryFile(dir=args.cache, delete=False) as temporary:
        temporary_path = Path(temporary.name)
        try:
            temporary.write(payload)
            temporary.close()
            temporary_path.replace(archive)
        finally:
            temporary_path.unlink(missing_ok=True)
    return archive


def unpack(archive, source):
    allowed = {"src", "tool", "main.mk", "Makefile.linux-gcc", "VERSION", "manifest.uuid"}
    total_bytes = 0
    with tarfile.open(archive, "r:gz") as upstream:
        for member in upstream:
            path = PurePosixPath(member.name)
            if path.is_absolute() or ".." in path.parts or not (member.isfile() or member.isdir()):
                raise ValueError("unsafe SQLite source archive member")
            relative = path.parts[1:]
            if not relative or relative[0] not in allowed:
                continue
            destination = source.joinpath(*relative)
            if member.isdir():
                destination.mkdir(parents=True, exist_ok=True)
            else:
                total_bytes += member.size
                if total_bytes > MAX_SOURCE_BYTES:
                    raise ValueError("expanded SQLite source exceeds the limit")
                destination.parent.mkdir(parents=True, exist_ok=True)
                with upstream.extractfile(member) as stream, destination.open("xb") as output:
                    shutil.copyfileobj(stream, output)


def run(command, **kwargs):
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            text=True, timeout=180, **kwargs)
    if result.returncode:
        print(result.stdout, end="")
        result.check_returncode()
    return result.stdout


def build_slice(source, working, architecture):
    working.mkdir()
    rules = (source / "main.mk").read_text().replace("\\\n", " ")
    match = re.search(r"^LIBOBJ[ \t]*=(.*)$", rules, re.MULTILINE)
    if not match or "tclsqlite.o" not in match[1].split():
        raise ValueError("unexpected SQLite 2 build rules")
    # Tcl exposes a separate API and is not linked into the command engine.
    objects = [obj for obj in match[1].split() if obj != "tclsqlite.o"]
    arch_flags = ["-arch", architecture, f"-mmacosx-version-min={DEPLOYMENT_TARGET}"]
    run([
        "/usr/bin/make", "-f", "../source/Makefile.linux-gcc",
        "TOP=../source",
        "BCC=/usr/bin/clang -O2 -include stdlib.h -include unistd.h -Wno-deprecated-non-prototype",
        "TCC=/usr/bin/clang -O2 -Wno-int-conversion -Wno-implicit-function-declaration " + " ".join(arch_flags),
        "ENCODING=ISO8859", "THREADSAFE=-DTHREADSAFE=1", "LIBOBJ=" + " ".join(objects),
        "-j", str(min(os.cpu_count() or 1, 6)), "libsqlite.a",
    ], cwd=working)
    executable = working / "ourin-debeso"
    run([
        "/usr/bin/clang++", "-std=c++17", "-O2", *arch_flags, "-I", str(working),
        str(HERE / "src" / "debeso.cpp"), str(working / "libsqlite.a"), "-liconv",
        "-o", str(executable),
    ])
    return executable


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / "build" / "engines" / "debeso")
    parser.add_argument("--cache", type=Path, default=ROOT / "build" / "deps" / "debeso")
    parser.add_argument("--archive", type=Path, help="Use an existing pin-verified SQLite source archive.")
    parser.add_argument("--arch", choices=("universal2", "arm64", "x86_64"), default="universal2")
    args = parser.parse_args()
    args.output = args.output.resolve()
    args.cache = args.cache.resolve()
    args.output.mkdir(parents=True, exist_ok=True)

    pin = json.loads((HERE / "UPSTREAM.json").read_text())
    archive = acquire(args, pin)
    architectures = ["arm64", "x86_64"] if args.arch == "universal2" else [args.arch]
    with tempfile.TemporaryDirectory(prefix=".ourin-debeso-", dir=args.output) as directory:
        working = Path(directory)
        # Keep the archive bytes validated at the point of extraction as well as acquisition.
        snapshot = working / "upstream.tar.gz"
        with archive.open("rb") as stream:
            payload = stream.read(MAX_ARCHIVE_BYTES + 1)
        verify(payload, pin)
        snapshot.write_bytes(payload)
        source = working / "source"
        unpack(snapshot, source)
        if (source / "manifest.uuid").read_text().strip() != pin["fossil_revision"]:
            raise ValueError("unexpected SQLite fossil revision")

        products = [build_slice(source, working / arch, arch) for arch in architectures]
        final = working / "ourin-debeso"
        if len(products) == 1:
            shutil.copy2(products[0], final)
        else:
            run(["/usr/bin/lipo", "-create", *map(str, products), "-output", str(final)])
        slices = run(["/usr/bin/lipo", "-archs", str(final)]).split()
        if set(slices) != set(architectures):
            raise ValueError("unexpected architecture slices in the debeso helper")
        run(["/usr/bin/codesign", "--force", "--sign", "-", str(final)])
        compiler = run(["/usr/bin/clang++", "--version"]).splitlines()[0]
        (working / "BUILD.json").write_text(json.dumps({
            "upstream": pin,
            "architectures": architectures,
            "deployment_target": DEPLOYMENT_TARGET,
            "compiler": compiler,
            "compiled_sqlite_text_mode": "ISO8859 byte mode with GB18030 conversion at the helper boundary",
            "artifact_sha256": hashlib.sha256(final.read_bytes()).hexdigest(),
        }, indent=2) + "\n")
        for file in ("UPSTREAM.json", "NOTICE.sqlite2-public-domain.txt"):
            shutil.copyfile(HERE / file, working / file)
        for file in ("UPSTREAM.json", "NOTICE.sqlite2-public-domain.txt", "BUILD.json", "ourin-debeso"):
            (working / file).replace(args.output / file)
    print(f"Built debeso helper: {args.output / 'ourin-debeso'}")


if __name__ == "__main__":
    main()
