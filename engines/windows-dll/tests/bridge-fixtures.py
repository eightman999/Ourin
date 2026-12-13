"""Prepare only self-authored, disposable DLLs. Prints the new fixture directory."""
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile

from dependency_test import build


def main():
    here = Path(__file__).resolve().parent
    root = Path(tempfile.mkdtemp(prefix="ourin-bridge.", dir="/private/tmp"))
    managed = root / "managed"
    plugin = root / "plugin" / "managed"
    plugin.mkdir(parents=True)
    managed.mkdir()
    options = ["--emulator"]
    for bits in [32, 64]:
        directory = root / str(bits)
        build(directory, bits)
        for name in ("static", "dynamic"):
            dll = directory / (name + ".dll")
            options += ["--shiori", dll, "--dependency", dll, "peer.dll"]
    env = dict(os.environ, TMPDIR=str(root))
    for kind in ["POINTER", "BYTES", "TEXT", "PROTOCOLS"]:
        target = managed / (kind + ".dll")
        source = "managed-protocols.cs" if kind == "PROTOCOLS" else "managed-fixture.cs"
        subprocess.run(["mcs", "-platform:x86", "-target:library", "-nologo", "-optimize+",
                        f"-define:{kind}", f"-out:{target}", here / source], env=env, check=True)
        options += ["--shiori", target, "--managed", target]
    for dst, role in [(plugin / "example.dll", "plugin"), (managed / "function.dll", "saori")]:
        shutil.copyfile(managed / "PROTOCOLS.dll", dst)
        options += ["--" + role, dst, "--managed", dst]
    length = managed / "length.dll"
    subprocess.run(["mcs", "-platform:x86", "-target:library", "-nologo", "-optimize+",
                    f"-out:{length}", here / "managed-length.cs"], env=env, check=True)
    options += ["--saori", length, "--managed", length]
    (plugin / "descript.txt").write_text(
        "charset,UTF-8\nname,Ourin Managed Test\nid,ourin-cil-test\nfilename,example.dll\nsecondchangeinterval,0\n")
    manifest = subprocess.check_output([sys.executable, "-B", here.parent / "manifest.py", *options])
    (root / "manifest.json").write_bytes(manifest)
    print(root)


if __name__ == "__main__":
    main()
