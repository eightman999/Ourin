#!/usr/bin/env python3
"""Build a local-only version-specific Haine SHIORI plugin for Ourin."""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import platform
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
PIN = json.loads((HERE / "UPSTREAM.json").read_text())
TARGETS = {"arm64": "aarch64-apple-darwin", "x86_64": "x86_64-apple-darwin"}
BINARY = "haine-shiolink"
LIMIT = 16 * 1024 * 1024


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def extract(name, work, cache, offline):
    pin = PIN[name]
    archive = cache / (pin["sha256"] + ".tar.gz")
    if archive.exists() or offline:
        with archive.open("rb") as f:
            data = f.read(LIMIT + 1)
    else:
        with urllib.request.urlopen(pin["source"], timeout=60) as f:
            data = f.read(LIMIT + 1)
    if len(data) > LIMIT or hashlib.sha256(data).hexdigest() != pin["sha256"]:
        raise ValueError(f"{name} source archive SHA-256 mismatch")
    if not archive.exists():
        archive.write_bytes(data)
    destination = work / name
    expanded = 0
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tar:
        for member in tar:
            parts = PurePosixPath(member.name).parts[1:]
            if name == "haine":
                if parts[:2] != ("ghost", "master"):
                    continue
                parts = parts[2:]
            if not parts or parts[0] not in {"src", "Cargo.toml", "Cargo.lock", "haine.dll", "LICENSE"}:
                continue
            if member.isdir():
                continue
            expanded += member.size
            if not member.isfile() or ".." in parts or expanded > LIMIT:
                raise ValueError(f"Invalid source member: {member.name}")
            path = destination.joinpath(*parts)
            path.parent.mkdir(exist_ok=True, parents=True)
            with tar.extractfile(member) as stream, path.open("xb") as out:
                shutil.copyfileobj(stream, out)
    return destination


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=(*TARGETS, "universal2"), default=platform.machine())
    parser.add_argument("--output", type=Path, default=ROOT / "build/haine")
    parser.add_argument("--cache", type=Path, default=ROOT / "build/deps/haine")
    parser.add_argument("--offline", action="store_true")
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    output, cache = args.output.resolve(), args.cache.resolve()
    cache.mkdir(parents=True, exist_ok=True)
    architectures = list(TARGETS) if args.arch == "universal2" else [args.arch]
    env = {**os.environ, "MACOSX_DEPLOYMENT_TARGET": "13.0", "CARGO_TARGET_DIR": str(cache / "target")}
    if args.offline:
        env["CARGO_NET_OFFLINE"] = "true"
    with tempfile.TemporaryDirectory(prefix="ourin-haine-") as tmp:
        work = Path(tmp)
        source = extract("haine", work, cache, args.offline)
        shiorust = extract("shiorust", work, cache, args.offline)
        dll = source / "haine.dll"
        if digest(dll) != PIN["haine"]["dll_sha256"]:
            raise ValueError("Haine DLL digest mismatch")
        apply(source, shiorust, digest(dll))
        slices = []
        for arch in architectures:
            target = TARGETS[arch]
            # Prune unused Windows dependencies from the original lock and
            # verify the pinned graph before building each slice.
            subprocess.run(["cargo", "metadata", "--format-version=1", "--filter-platform", target],
                           cwd=source, env=env, check=True, stdout=subprocess.DEVNULL, timeout=180)
            if digest(source / "Cargo.lock") != PIN["macos_lock_sha256"]:
                raise ValueError("Unexpected macOS dependency graph")
            options = ["--locked", "--release", "--target", target, "--bin", BINARY]
            subprocess.run(["cargo", "build", *options], cwd=source, env=env, check=True, timeout=600)
            binary = cache / "target" / target / "release" / BINARY
            slices.append(binary)
            if args.check:
                subprocess.run(["cargo", "test", *options, "--lib", "--", "--test-threads=1"],
                               cwd=source, env=env, check=True, timeout=600)
        stage = work / "stage"
        payload = stage / "haine"
        payload.mkdir(parents=True)
        product = payload / BINARY
        if len(slices) == 1:
            shutil.copy2(slices[0], product)
        else:
            subprocess.run(["/usr/bin/lipo", "-create", *slices, "-output", product], check=True)
        subprocess.run(["codesign", "--force", "--sign", "-", product], check=True)
        subprocess.run(["codesign", "--verify", "--strict", "--all-architectures", product], check=True)
        if set(subprocess.check_output(["/usr/bin/lipo", "-archs", product], text=True).split()) != set(architectures):
            raise ValueError("Unexpected SHIOLINK architectures")
        if args.check:
            for arch in architectures:
                subprocess.run([sys.executable, HERE / "test_shiolink.py", product, dll, "--arch", arch],
                               check=True, timeout=45)
        shutil.copyfile(HERE / "UPSTREAM.json", payload / "UPSTREAM.json")
        shutil.copyfile(shiorust / "LICENSE", payload / "LICENSE.shiorust")
        shutil.copyfile(source / "Cargo.lock", payload / "Cargo.lock")
        entry = {
            "id": "haine", "name": "Crave The Grave (Haine " + PIN["haine"]["version"] + ")",
            "kind": "shiolink", "moduleNames": ["haine.dll"], "charset": "UTF-8",
            "executable": BINARY, "architectures": architectures, "minimumOSVersion": "13.0",
            "licenseScope": "local-use-only", "limitations": "同一バージョンの haine.dll 専用。更新版は再検証が必要です。",
        }
        (stage / "haine-manifest.json").write_text(json.dumps([entry], ensure_ascii=False))
        subprocess.run([sys.executable, HERE.parent / "package-plugins.py",
                        "--output", output, "--stage", stage], check=True)


if __name__ == "__main__":
    main()
