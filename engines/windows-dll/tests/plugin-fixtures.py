"""Stage pinned local PLUGIN packages for the opt-in, Wine-free Xcode tests.

Print just the new private directory. No download, DLL execution or profile import.
"""

import argparse
from hashlib import sha256
import os
from pathlib import Path
import secrets
import subprocess
import sys
from zipfile import ZipFile, ZipInfo


# Hash the exact inputs (path, NUL, binary SHA-256), in relative path order.
# No native ports, .plugin caches, variable files or existing databases.
PACKAGES = {
    "inventory": ("ukagakaPlugin_Inventory", "ac76913bb9b2a2820e93d12f15158410cf487e932eb7f629b3a68397eaab1f57"),
    "diary": ("UkagakaPlugin_DBdiary", "6e31f7216c597fc19df95d5bf503e7f9ca7fa9adc39b665cc1d9ea2028f88aaa"),
    "stamp": ("stampcollection", "d6a247e61876d44fb8e54ff4ad069d79f3bcd1a62a4c12d6c6c46aa4e6dc372d"),
    "console": ("ukagakaPlugin_console", "e8b9036668dda8020abe2de03aa8f5fed4f95ea6213f955cbc41f98ef56f7015"),
    "mailbox": ("ukagakaPlugin_mailBox", "adfd81d56bdead026b09070e61781411bd46a70840025d2c66dcd65dcdc321d1"),
}
YAYA = ["yaya.txt", "main.uka", "System_yaya/yaya_plugin2.dic", "System_yaya/yaya_optional.dic"]
STAMP = ["yaya.txt", "system_config.txt", "sc.dic", "system/yaya_plugin2.dic", "system/yaya_optional.dic"]

# Separate macOS port test. Read only these three public files. Never copy
# Config.json or call a calendar or AI service from this offline fixture.
MAC_PORTS = {
    "GoogleCalendar": "b29c80bdcff29a0f79f35abd4c1262a7837a8b44f07b4e41b1b940b179a90586",
    "simpleChatGPT": "9edee9fff501841303ed8de6669930df7aecb1e70815ad91b7aab9a7d1792248",
}

SPEAKER_SHA256 = "0df5c6da0eb6e6267d4d69a9a5d15bd2a8c1dfafedcacb4c379880b9188daf6b"

# An independent dictionary for the real SHIORI. No calls into the PLUGIN dictionaries.
SETTINGS = """charset, UTF-8
charset.dic, UTF-8
charset.output, UTF-8
charset.file, UTF-8
save.auto, on
dic, test.dic
"""
DICTIONARY = """request
{
  _crlf = CHR(13) + CHR(10)
  _raw = _argv[0]
  _afterID = _raw[1,'ID: ']
  _event = _afterID[0,_crlf]
  _v = 'absent'
  if _event == 'OnRead'
  {
    _v = '未保存'
    if ISVAR('TestSavedValue')
    {
      _v = TestSavedValue
    }
  }
  elseif _event == 'OnSet'
  {
    _afterRef = _raw[1,'Reference0: ']
    TestSavedValue = _afterRef[0,_crlf]
    _v = 'saved'
  }
  'SHIORI/3.0 200 OK' + _crlf + 'Charset: UTF-8' + _crlf + 'Value: ' + _v + _crlf + _crlf
}
"""


def checked_files(source, names, expected):
    result = {}
    digest = sha256()
    for name in sorted(names):
        path = source / name
        if path.resolve(strict=True) != path or not path.is_file() or path.stat().st_size > 32 * 1024 * 1024:
            raise ValueError(f"expected an ordinary fixture file: {path}")
        data = path.read_bytes()
        digest.update(name.encode() + b"\0" + sha256(data).digest())
        result[name] = data
    if digest.hexdigest() != expected:
        raise ValueError(f"{source.name}: package differs from the tested version")
    return result


def write_files(folder, files):
    for name, data in files.items():
        path = folder / name
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("xb") as output:
            output.write(data)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="parent directory containing the original packages")
    parser.add_argument("--group", choices=["native", "yaya", "both", "mac-ports", "speaker"], default="both")
    args = parser.parse_args()
    source = args.source.resolve(strict=True)
    root = Path("/private/tmp") / ("ourin-plugins." + secrets.token_hex(8))
    os.umask(0o077)
    root.mkdir()
    if args.group == "speaker":
        # Use the real macOS PLUGIN. Do not run its production audio worker,
        # probe voice services, or import any saved voice settings.
        files = checked_files(source / "GhostSpeaker" / "build" / "nar",
                              ["descript.txt", "install.txt", "ghost_speaker.dylib"], SPEAKER_SHA256)
        files["ghost_speaker_worker"] = Path(__file__).with_name("speaker-worker.py").read_bytes()
        with ZipFile(root / "GhostSpeaker.nar", "x") as archive:
            for filename, data in files.items():
                member = ZipInfo(filename)
                member.create_system = 3
                member.external_attr = (0o100700 if filename == "ghost_speaker_worker" else 0o100600) << 16
                archive.writestr(member, data)
        print(root)
        return
    if args.group == "mac-ports":
        for name, digest in MAC_PORTS.items():
            package = source / ("ukagakaPlugin_" + name)
            files = checked_files(package, ["install.txt", "descript.txt", "main.dylib"], digest)
            files["Config.json"] = b'{"StartMin":0}\n'
            with ZipFile(root / (name + ".nar"), "x") as archive:
                for filename, data in files.items():
                    archive.writestr(ZipInfo(filename), data)
        print(root)
        return
    options = [sys.executable, "-B", str(Path(__file__).resolve().parents[1] / "manifest.py"), "--emulator"]
    for label, (package, digest) in PACKAGES.items():
        native = label in {"console", "mailbox"}
        kind = "native" if native else "yaya"
        if args.group not in ("both", kind):
            continue
        module = "main.dll" if native else "yaya.dll"
        resources = [] if native else (STAMP if label == "stamp" else YAYA)
        files = checked_files(source / package, [module, "descript.txt", "install.txt", *resources], digest)
        folder = root / (kind + "-plugins") / "plugin" / label
        write_files(folder, files)
        dll = str(folder / module)
        options += ["--plugin", dll]
        for name in resources:
            options += ["--resource", dll, str(folder / name)]
        if label == "mailbox":
            options += ["--plugin-database", dll, "mailBox.db"]
        if label in ("inventory", "stamp"):
            saves = root / "pe-saves" / label
            guest = str(saves / module)
            write_files(saves, {module: files[module], "yaya.txt": SETTINGS.replace("\n", "\r\n").encode(),
                                "test.dic": DICTIONARY.replace("\n", "\r\n").encode()})
            options += ["--prefer-shiori", guest, "--private-saves", guest]
            for name in ("yaya.txt", "test.dic"):
                options += ["--resource", guest, str(saves / name)]
    (root / "test-data").mkdir()
    manifest = subprocess.check_output(options)
    (root / "manifest.json").write_bytes(manifest)
    print(root)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(str(exc))
