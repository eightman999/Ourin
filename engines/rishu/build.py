#!/usr/bin/env python3
"""Build the Rishu isolation launcher against the macOS system Perl SDK."""

import argparse
from pathlib import Path
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]


def output(command, *, env=None):
    return subprocess.check_output(command, text=True, timeout=30, env=env).strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / "build/engines/rishu")
    parser.add_argument("--arch", choices=("universal2", "arm64", "x86_64"), default="universal2")
    parser.add_argument("--deployment-target", default="11.0")
    args = parser.parse_args()
    product = args.output.resolve()
    product.mkdir(parents=True, exist_ok=True)

    sdk = Path(output(["/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path"]))
    architecture_library = output(
        ["/usr/bin/perl", "-MConfig", "-e", 'print $Config{archlibexp}'], env={"LANG": "C"}
    )
    core = sdk / architecture_library.lstrip("/") / "CORE"
    if not (core / "perl.h").is_file() or not (core / "libperl.tbd").is_file():
        raise RuntimeError("The selected macOS SDK lacks headers for this system Perl")
    slices = ["arm64", "x86_64"] if args.arch == "universal2" else [args.arch]
    arch_flags = [item for arch in slices for item in ("-arch", arch)]

    with tempfile.TemporaryDirectory(prefix=".ourin-rishu-", dir=product) as directory:
        temporary = Path(directory) / "ourin-rishu"
        subprocess.run(
            ["/usr/bin/xcrun", "--sdk", "macosx", "clang++", "-std=c++17", "-O2", *arch_flags,
             f"-mmacosx-version-min={args.deployment_target}", "-isysroot", str(sdk),
             "-DPERL_USE_SAFE_PUTENV", "-fno-strict-aliasing", "-I", str(core),
             str(HERE / "src/launcher.cpp"), str(core / "libperl.tbd"), "-o", str(temporary)],
            check=True, timeout=90,
        )
        if set(output(["/usr/bin/lipo", "-archs", str(temporary)]).split()) != set(slices):
            raise RuntimeError("Unexpected Rishu launcher architectures")
        subprocess.run(["/usr/bin/codesign", "--sign", "-", "--force", str(temporary)], check=True, timeout=30)
        temporary.replace(product / temporary.name)
    print(f"Built Rishu launcher: {product / 'ourin-rishu'}")


if __name__ == "__main__":
    main()
