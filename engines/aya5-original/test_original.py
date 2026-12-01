#!/usr/bin/env python3
"""Exercise the original AYA5 POSIX ABI and SHIOLINK executable with our dictionary."""

import argparse
import ctypes as C
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
LIMIT = 1 << 20


class Runtime:
    def __init__(self, library):
        self.library = C.CDLL(str(library), mode=C.RTLD_LOCAL)
        self.libc = C.CDLL(None)
        self.libc.malloc.argtypes = [C.c_size_t]
        self.libc.malloc.restype = C.c_void_p
        self.libc.free.argtypes = [C.c_void_p]
        self.library.load.argtypes = [C.c_void_p, C.c_long]
        self.library.load.restype = C.c_int
        self.library.request.argtypes = [C.c_void_p, C.POINTER(C.c_long)]
        self.library.request.restype = C.c_void_p
        self.library.unload.argtypes = []
        self.library.unload.restype = C.c_int

    def owned(self, data):
        result = self.libc.malloc(len(data) + 1)
        if not result:
            raise MemoryError("ABI allocation failed")
        C.memmove(result, data + b"\0", len(data) + 1)
        return result

    def load(self, folder):
        data = os.fsencode(str(folder) + "/")
        return self.library.load(self.owned(data), len(data))

    def request(self, wire):
        size = C.c_long(len(wire))
        buffer = self.library.request(self.owned(wire), C.byref(size))
        try:
            if not 0 <= size.value <= LIMIT:
                raise ValueError("unexpected ABI response length")
            return C.string_at(buffer, size.value) if buffer else b""
        finally:
            self.libc.free(buffer)

    def unload(self):
        return self.library.unload()


def event(identifier, ref=None, method="GET"):
    lines = [f"{method} SHIORI/3.0", "Charset: Shift_JIS", "Sender: Ourin", f"ID: {identifier}"]
    if ref is not None:
        lines.append(f"Reference0: {ref}")
    return ("\r\n".join(lines) + "\r\n\r\n").encode("cp932")


def response(wire):
    assert wire.endswith(b"\r\n\r\n")
    lines = wire[:-4].decode("cp932").split("\r\n")
    assert lines[0] == "SHIORI/3.0 200 OK"
    headers = dict(line.split(": ", 1) for line in lines[1:])
    assert headers["Charset"] == "Shift_JIS"
    return headers["Value"]


def verify_dylib(library, root):
    runtime = Runtime(library)
    assert runtime.load(root / "missing") == 0
    assert runtime.load(root) == 1
    assert response(runtime.request(event("version"))) == "5.8.0.240"
    assert response(runtime.request(event("OnBoot"))) == r"\0原本の文で起動。\e"
    assert response(runtime.request(event("OnRegex"))) == "matched"
    assert response(runtime.request(event("OnSet", "表ソ①髙ｶﾅ"))) == "表ソ①髙ｶﾅ"
    assert runtime.unload() == 1
    assert runtime.request(event("OnBoot")) == b""
    assert runtime.unload() == 1
    assert runtime.load(root) == 0
    verify_save(root, "表ソ①髙ｶﾅ")


def verify_save(root, expected):
    data = (root / "aya5_variable.cfg").read_bytes().decode("cp932")
    assert "ourin_phase" in data and expected in data
    assert "ourin_ended" in data and "unloaded" in data


def exchange(child, serial, wire):
    control = f"*S:{serial}\r\n".encode("ascii")
    child.stdin.write(control)
    child.stdin.flush()
    assert child.stdout.readline(LIMIT) == control
    child.stdin.write(wire)
    child.stdin.flush()
    lines = []
    total = 0
    while True:
        line = child.stdout.readline(LIMIT)
        total += len(line)
        if not line or total > LIMIT:
            raise ValueError("incomplete or oversized broker response")
        lines.append(line)
        if line == b"\r\n":
            return response(b"".join(lines))


def verify_brokers(executable, a, b):
    children = []
    try:
        for directory in (a, b):
            child = subprocess.Popen([str(executable), "--load-path-charset", "CP932"], stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            children.append(child)
            child.stdin.write(f"*L:{directory}/\r\n".encode("cp932"))
            child.stdin.flush()
        first, second = children
        assert exchange(first, 1, event("version")) == "5.8.0.240"
        assert exchange(second, 1, event("OnRead")) == "loaded"
        assert exchange(first, 2, event("OnSet", "表ソ①髙ｶﾅ")) == "表ソ①髙ｶﾅ"
        assert exchange(second, 2, event("OnRead")) == "loaded"
        assert exchange(second, 3, event("OnSet", "二人目の状態")) == "二人目の状態"
        assert exchange(first, 3, event("OnRead")) == "表ソ①髙ｶﾅ"
        first.stdin.write(b"*U:\r\n")
        first.stdin.close()
        assert first.wait(timeout=5) == 0 and first.stdout.read() == b""
        # Closing the host side mid-request must still execute unload and save.
        second.stdin.write(b"*S:4\r\nGET SHIORI/3.0\r\n")
        second.stdin.close()
        assert second.wait(timeout=5) == 0 and second.stdout.read() == b"*S:4\r\n"
    finally:
        for child in children:
            if child.poll() is None:
                child.kill()
            child.wait(timeout=5)
            child.stdin.close()
            child.stdout.close()
    verify_save(a, "表ソ①髙ｶﾅ")
    verify_save(b, "二人目の状態")


def local_checks(build):
    with tempfile.TemporaryDirectory(prefix="ourin-aya5-test-") as directory:
        root = Path(directory).resolve()
        paths = [root / name for name in ("dylib", "一人目", "二人目")]
        for path in paths:
            shutil.copytree(HERE / "example", path)
        verify_dylib(build / "libaya5original.dylib", paths[0])
        verify_brokers(build / "aya5-original-shiolink", paths[1], paths[2])

        invalid = subprocess.run([str(build / "aya5-original-shiolink")],
                                 input=b"*L:/directory-that-does-not-exist/\r\n", capture_output=True, timeout=5)
        assert invalid.returncode == 5 and invalid.stdout == b""
        oversized = subprocess.run([str(build / "aya5-original-shiolink")],
                                   input=f"*L:{paths[0]}/\r\n*S:1\r\n".encode() + b"a" * (LIMIT + 1) + b"\r\n\r\n",
                                   capture_output=True, timeout=5)
        assert oversized.returncode == 7 and oversized.stdout == b"*S:1\r\n"
    print("AYA 5.8: ABI, CP932, Boost.Regex, two concurrent profiles, unload/EOF saves and wire limits passed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("build", type=Path)
    parser.add_argument("--child", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    build = args.build.resolve(strict=True)
    if args.child:
        local_checks(build)
    else:
        subprocess.run([sys.executable, __file__, str(build), "--child"], check=True, timeout=25)


if __name__ == "__main__":
    main()
