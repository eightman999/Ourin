"""Build the opt-in Xcode test inputs. Never execute guest code or modify defaults."""
from pathlib import Path
import argparse
import subprocess
import sys
import tempfile

from delay_import_test import build


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dotnet", type=Path, help="dotnet executable from the 10.0.401 SDK")
    args = parser.parse_args()
    here = Path(__file__).resolve().parent
    root = Path(tempfile.mkdtemp(prefix="ourin-compat.", dir="/private/tmp"))
    managed = root / "linked-managed"
    (root / "test-data").mkdir()
    for bits in (32, 64):
        folder = root / "delay" / str(bits)
        folder.mkdir(parents=True)
        build(folder, bits)
    subprocess.run([sys.executable, "-B", here / "managed-dependency/build.py",
                    args.dotnet, managed], check=True, stdout=sys.stderr)
    dll = managed / "OurinQuery.dll"
    data = subprocess.check_output([sys.executable, "-B", here.parent / "manifest.py",
                                    "--managed", dll, "--managed-dependency", dll,
                                    managed / "OurinLibrary.dll", "--prefer-shiori", dll])
    (managed / "config.json").write_bytes(data)
    print(root)


if __name__ == "__main__":
    main()
