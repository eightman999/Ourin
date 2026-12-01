#!/usr/bin/env python3
"""Build the fixed Minato release for the Ourin macOS SHIOLINK process."""

import argparse
import hashlib
import io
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

sys.dont_write_bytecode = True
from port import apply


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
BINARY = "minato-shiolink"
DEPLOYMENT_TARGET = "13.0"
TARGETS = {"arm64": "aarch64-apple-darwin", "x86_64": "x86_64-apple-darwin"}
LIMIT = 16 * 1024 * 1024


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def read_archive(args, pin):
    path = args.archive or args.cache / f"minato-{pin['revision']}.tar.gz"
    cached = path.is_file() or args.archive is not None
    stream = path.open("rb") if cached else urllib.request.urlopen(pin["source"], timeout=45)
    with stream:
        data = stream.read(LIMIT + 1)
    if len(data) > LIMIT or sha256(data) != pin["sha256"]:
        raise ValueError("Minato source archive SHA-256 mismatch")
    if not cached:
        with tempfile.TemporaryDirectory(prefix=".minato-fetch-", dir=args.cache) as temp:
            temporary = Path(temp) / path.name
            temporary.write_bytes(data)
            temporary.replace(path)
    return data


def extract(data, work, revision):
    source = f"minato-{revision}"
    expanded = 0
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
        for member in archive:
            parts = PurePosixPath(member.name).parts
            expanded += member.size
            if (not parts or parts[0] != source or ".." in parts or expanded > 4 * LIMIT
                    or not (member.isdir() or member.isfile())):
                raise ValueError(f"Unexpected Minato source member: {member.name}")
            path = work.joinpath(*parts)
            if member.isdir():
                path.mkdir(parents=True, exist_ok=True)
            else:
                path.parent.mkdir(parents=True, exist_ok=True)
                with archive.extractfile(member) as stream, path.open("xb") as output:
                    shutil.copyfileobj(stream, output)
    return work / source


def cargo_environment(target_directory):
    env = {**os.environ, "MACOSX_DEPLOYMENT_TARGET": DEPLOYMENT_TARGET, "CARGO_TARGET_DIR": str(target_directory)}
    flags = env.get("CARGO_ENCODED_RUSTFLAGS")
    if flags is None:
        flags = "\x1f".join(shlex.split(env.get("RUSTFLAGS", "")))
    # Back references keep the original parser's heavily nested Chumsky symbol
    # names within the Apple linker's string limit.
    env["CARGO_ENCODED_RUSTFLAGS"] = "\x1f".join(filter(None, (flags, "-Csymbol-mangling-version=v0")))
    return env


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", required=True, choices=tuple(TARGETS))
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--cache", default=ROOT / "build/deps/minato", type=Path)
    parser.add_argument("--archive", type=Path, help="already downloaded pinned source tarball")
    parser.add_argument("--offline", action="store_true", help="restrict Cargo to cached locked packages")
    parser.add_argument("--check", action="store_true", help="run the kernel sandbox and synthetic SHIOLINK tests")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    args.cache.mkdir(parents=True, exist_ok=True)
    pin_file = HERE / "UPSTREAM.json"
    pin = json.loads(pin_file.read_text())
    archive = read_archive(args, pin)
    target = TARGETS[args.arch]
    with tempfile.TemporaryDirectory(prefix=".minato-build-", dir=args.output.resolve()) as temp:
        work = Path(temp)
        source = extract(archive, work, pin["revision"])
        apply(source)
        cargo_target = args.cache.resolve() / "target"
        env = cargo_environment(cargo_target)
        options = ["--locked", "--release", "-j2", "--target", target, "-p", "minato", "--bin", BINARY,
                   "--features", "ourin-shiolink"]
        if args.offline:
            options.append("--offline")
        subprocess.run(["cargo", "build", *options], cwd=source, env=env, check=True, timeout=600)
        if args.check:
            subprocess.run(["cargo", "test", *options], cwd=source, env=env, check=True, timeout=600)
        product = work / BINARY
        shutil.copy2(cargo_target / target / "release" / BINARY, product)
        slices = subprocess.check_output(["/usr/bin/lipo", "-archs", product], text=True, timeout=30).split()
        if slices != [args.arch]:
            raise ValueError(f"Unexpected Minato architectures: {slices}")
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", product], check=True, timeout=30)
        if args.check:
            subprocess.run([sys.executable, HERE / "test_shiolink.py", product], check=True, timeout=40)

        for original, packaged in (("LICENSE", "LICENSE.Minato.txt"),
                                   ("THIRD-PARTY-LICENSES.toml", "NOTICE.Minato-Third-Party.toml")):
            shutil.copyfile(source / original, work / packaged)
        shutil.copyfile(pin_file, work / "UPSTREAM.json")
        metadata = {
            "engine": "Minato", "version": pin["version"], "kind": "shiolink", "charset": "UTF-8",
            "architectures": slices, "minimum_macos": DEPLOYMENT_TARGET, "upstream": pin,
            "cargo_lock_sha256": sha256((source / "Cargo.lock").read_bytes()),
            "files": {path.name: sha256(path.read_bytes()) for path in work.iterdir() if path.is_file()},
        }
        (work / "BUILD.json").write_text(json.dumps(metadata, indent=2) + "\n")
        for name in (BINARY, "UPSTREAM.json", "LICENSE.Minato.txt", "NOTICE.Minato-Third-Party.toml", "BUILD.json"):
            (work / name).replace(args.output / name)


if __name__ == "__main__":
    main()
