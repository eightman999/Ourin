"""Prepare and run a disposable, Seatbelt-confined Mancala test fixture on macOS."""

import argparse
import ctypes as c
import errno
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import resource
import shutil
import signal
import socket
import stat
import subprocess
import sys
from zipfile import ZipFile


ROOT = Path(__file__).resolve().parent
PACKAGE = ROOT / "package"
ARCHIVE_SHA256 = "f563f30707ddc099e9fa8e734ece3995db69a22768de44aaf1ac729e6455efce"
AOSORA_SHA256 = "a37c54fe66f83a9e45a089f3c27c8f3fa646f8548ed870aa747f886922166f4f"
PROOF = "seatbelt: external-rw-denied macho-denied exec-denied network-denied"
EVENTS = {
    "NOTIFY": {"OnInitialize", "OnDestroy"},
    "GET": {"OnBoot", "OnMouseClick", "OnMouseDoubleClick", "OnMancalaStartMenu",
            "OnMancalaUserSelectFirst", "OnMancalaStartVsAiEasy", "tooltip"},
}
DENIED = {errno.EACCES, errno.EPERM}


def sha256(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def prepare(archive, engine):
    if sha256(archive) != ARCHIVE_SHA256 or sha256(engine) != AOSORA_SHA256:
        raise ValueError("Use the pinned author NAR and audited Aosora binary.")
    for folder in (PACKAGE, ROOT / "data", ROOT / "output"):
        folder.mkdir(mode=0o700)
    with ZipFile(archive) as source:
        for entry in source.infolist():
            path = PurePosixPath(entry.filename)
            if path.is_absolute() or ".." in path.parts or stat.S_ISLNK(entry.external_attr >> 16):
                raise ValueError("Unexpected member in the pinned NAR.")
        source.extractall(PACKAGE)
    (PACKAGE / "ghost/master/profile").mkdir(exist_ok=True)
    (ROOT / "sentinel").write_text("Synthetic outside data.\n", encoding="ascii")
    subprocess.run(
        ["/usr/bin/xcrun", "clang", "-x", "c", "-dynamiclib", "-", "-o", str(PACKAGE / ".map-canary.dylib")],
        input=b"int ourin_fixture_probe(void) { return 17; }\n", check=True,
    )
    shutil.copyfile(PACKAGE / ".map-canary.dylib", ROOT / ".map-canary.dylib")
    manifest = {
        "archive": str(archive), "engine": str(engine), "worker": str(Path(__file__).resolve()),
        "baseDirectory": str(ROOT / "data"), "outputDirectory": str(ROOT / "output"),
        "ghostRoot": str(PACKAGE), "python": str(Path(sys.executable).resolve()),
    }
    (ROOT / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="ascii")


def denied(operation):
    try:
        operation()
    except OSError as error:
        if error.errno in DENIED:
            return
        raise
    raise RuntimeError("A prohibited canary succeeded.")


def enter_sandbox(libc, unix_socket):
    sandbox = libc.sandbox_init
    sandbox.argtypes = [c.c_char_p, c.c_uint64, c.POINTER(c.c_char_p)]
    sandbox.restype = c.c_int
    path = json.dumps(str(PACKAGE))
    rules = [
        "(version 1)", "(deny default)", "(allow sysctl-read)",
        '(allow file-read* file-map-executable (subpath "/usr/lib") (subpath "/System/Library"))',
        '(allow file-read* (subpath "/usr/share/i18n"))',
        "(allow file-read* file-write* (subpath " + path + "))",
        "(deny file-map-executable (subpath " + path + "))",
        "(deny network*)", "(deny process-exec)", "(deny process-fork)", "(deny mach-lookup)",
    ]
    rules.extend("(allow file-read-metadata (literal " + json.dumps(str(parent)) + "))"
                 for parent in PACKAGE.parents)
    error = c.c_char_p()
    if sandbox(" ".join(rules).encode(), 0, c.byref(error)) != 0:
        raise RuntimeError(f"Could not apply Seatbelt: {error.value!r}")

    def open_outside(flags):
        os.close(os.open(ROOT / "sentinel", flags))

    def loopback():
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as stream:
            stream.connect(("127.0.0.1", 9))

    def listen():
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as stream:
            stream.bind(("127.0.0.1", 0))
            stream.listen(1)

    def connect_unix():
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as stream:
            stream.connect(str(unix_socket))

    def fork():
        process = os.fork()
        if process == 0:
            os._exit(1)
        os.waitpid(process, 0)

    for operation in (lambda: open_outside(os.O_RDONLY), lambda: open_outside(os.O_WRONLY), loopback, listen, connect_unix,
                      fork, lambda: os.execve("/usr/bin/true", ["/usr/bin/true"], {})):
        denied(operation)
    canary = PACKAGE / ".write-canary"
    with canary.open("xb") as stream:
        stream.write(b"scratch\n")
    canary.unlink()
    for directory in (PACKAGE, ROOT):
        try:
            c.CDLL(str(directory / ".map-canary.dylib"))
        except OSError as error:
            if "sandbox" in str(error).lower() or "file-map-executable" in str(error):
                continue
            raise
        raise RuntimeError("A prohibited executable map was allowed.")


class Aosora:
    def __init__(self, engine):
        self.libc = c.CDLL(None)
        self.libc.malloc.argtypes, self.libc.malloc.restype = [c.c_size_t], c.c_void_p
        self.libc.free.argtypes = [c.c_void_p]
        self.libc.free.restype = None
        module = c.CDLL(str(engine))
        self.load, self.request, self.unload = module.aosora_load, module.aosora_request, module.aosora_unload
        self.load.argtypes, self.load.restype = [c.c_void_p, c.c_long], c.c_long
        self.request.argtypes = [c.c_long, c.c_void_p, c.POINTER(c.c_long)]
        self.request.restype = c.c_void_p
        self.unload.argtypes, self.unload.restype = [c.c_long], c.c_int
        self.instance = 0

    def owned(self, data):
        address = self.libc.malloc(len(data) + 1)
        if not address:
            raise MemoryError("Could not allocate the native request.")
        c.memmove(address, data + b"\0", len(data) + 1)
        return address

    def start(self):
        wire = (str(PACKAGE / "ghost/master") + "/").encode("utf-8")
        self.instance = self.load(self.owned(wire), len(wire))
        return self.instance > 0

    def event(self, method, event, refs):
        lines = [f"{method} SHIORI/3.0", "Charset: UTF-8", "Sender: Ourin", "SecurityLevel: Local", "ID: " + event]
        lines += [f"Reference{index}: {item}" for index, item in enumerate(refs)]
        wire = ("\r\n".join(lines) + "\r\n\r\n").encode("ascii")
        length = c.c_long(len(wire))
        response = self.request(self.instance, self.owned(wire), c.byref(length))
        if not response:
            return {"ok": False}
        try:
            if not 0 < length.value <= 1024 * 1024:
                return {"ok": False}
            lines = c.string_at(response, length.value).split(b"\r\n\r\n", 1)[0].split(b"\r\n")
        finally:
            self.libc.free(response)
        status_line = re.fullmatch(rb"SHIORI/3\.0 (\d+)(?: .*)?", lines[0])
        status = int(status_line[1]) if status_line else None
        fields = {key.lower(): value.lstrip() for key, _, value in map(lambda line: line.partition(b":"), lines[1:])}
        return {"ok": status in (200, 204) and not {b"errorlevel", b"errordescription"} & fields.keys(),
                "status": status, "value": fields.get(b"value", b"").decode("utf-8")}

    def stop(self):
        if self.instance <= 0:
            return False
        instance, self.instance = self.instance, 0
        return bool(self.unload(instance))


def respond(data):
    print(json.dumps(data), flush=True)


def serve():
    config = json.loads((ROOT / "manifest.json").read_text(encoding="ascii"))
    engine = Path(config["engine"]).resolve()
    if sha256(engine) != AOSORA_SHA256:
        raise ValueError("The Aosora binary changed.")
    runtime = Aosora(engine)
    resource.setrlimit(resource.RLIMIT_FSIZE, (32 * 1024 ** 2, 32 * 1024 ** 2))
    signal.alarm(90)
    unix_socket = ROOT / ("canary-" + str(os.getpid()) + ".sock")
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
        listener.bind(str(unix_socket))
        listener.listen(1)
        enter_sandbox(runtime.libc, unix_socket)
    respond({"proof": PROOF})
    try:
        for _ in range(100):
            line = sys.stdin.buffer.readline(32769)
            if not line:
                return 0
            if len(line) > 32768:
                return 65
            message = json.loads(line)
            operation = message["operation"]
            if operation == "load" and not runtime.instance:
                respond({"ok": runtime.start()})
            elif operation == "stop":
                respond({"ok": runtime.stop()})
                return 0
            elif operation == "request" and runtime.instance > 0:
                method, event, refs = message["method"], message["id"], message.get("refs", [])
                if (event not in EVENTS.get(method, ()) or not isinstance(refs, list) or len(refs) > 7 or
                        any(not isinstance(item, str) or len(item) > 64 or not item.isascii() or
                            any(ord(char) < 32 for char in item) for item in refs)):
                    return 65
                respond(runtime.event(method, event, refs))
            else:
                return 65
        return 65
    finally:
        runtime.stop()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["prepare", "serve"])
    parser.add_argument("--archive", type=Path)
    parser.add_argument("--engine", type=Path)
    arguments = parser.parse_args()
    if ROOT.parent != Path("/private/tmp") or not ROOT.name.startswith("ourin-mancala-interaction."):
        parser.error("Copy this script to its dedicated scratch directory under /private/tmp.")
    if arguments.command == "serve":
        raise SystemExit(serve())
    if not arguments.archive or not arguments.engine:
        parser.error("prepare requires --archive and --engine.")
    prepare(arguments.archive.resolve(), arguments.engine.resolve())
