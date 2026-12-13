"""Prepare a one-use, Wine-free manifest for the unmodified standalone NAR.

Only hashes go into the manifest. NarInstaller in the app performs the install
into a new directory for the test. No archive members are extracted here.
"""

import argparse
import hashlib
import io
import json
from pathlib import Path
import tempfile
import zipfile


ARCHIVE = "9aaca3c6fa56a1939882bf91339791caa376bb0155fedee6daab24493c0bc28e"
MASTER = "ghost/master/"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("nar", type=Path)
    args = parser.parse_args()
    blob = args.nar.read_bytes()
    if hashlib.sha256(blob).hexdigest() != ARCHIVE:
        parser.error("Expected the pinned Lost_You_Somewhere.nar")

    with zipfile.ZipFile(io.BytesIO(blob)) as package:
        def resource(name):
            content = package.read(MASTER + name)
            return dict(path=name, sha256=hashlib.sha256(content).hexdigest())

        names = sorted(n[len(MASTER):] for n in package.namelist() if n.startswith(MASTER))
        parent = [n for n in names if "/" not in n and (
            n.lower().startswith("dic") and n.lower().endswith(".txt")
            or n in ("satori_conf.txt", "satori_bootconf.txt"))]
        child = [n for n in names if n.startswith("saori/") and n.count("/") == 1
                 and (n.lower().endswith(".aym") or n == "saori/yaya.txt")]
        if (len(parent), len(child)) != (68, 20):
            parser.error("Unexpected dictionary layout")
        entry = dict(resource("satori.dll"), role="shiori", preferWindows=True,
                     privateSaves=True, resources=list(map(resource, parent + child)),
                     dependencies=[resource("saori/yaya.dll")])

    directory = Path(tempfile.mkdtemp(prefix="ourin-lys-window.", dir="/private/tmp"))
    # Each case gets a different absolute module identity, including for the
    # state store opened on the background loader's thread.
    modules = [dict(entry, path=str(directory / case / "ghost/Lost_You_Somewhere" / MASTER / entry["path"]))
               for case in ("puzzle", "character")]
    manifest = directory / "config.json"
    manifest.write_text(json.dumps(dict(backend="emulator", modules=modules)), encoding="utf-8")
    print(manifest)


if __name__ == "__main__":
    main()
