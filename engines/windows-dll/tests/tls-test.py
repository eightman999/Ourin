"""Build inert x86/x64 TLS fixtures and exercise them only via Ourin's ODL1 VM."""
from hashlib import sha256
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest

from dependency_test import ZERO, frame

REQUEST = frame(b"GET PLUGIN/2.0\r\nID: OnMenuExec\r\nSender: Ourin\r\nCharset: UTF-8\r\n\r\n")
EXPECTED = ZERO + b"".join(frame(b"PLUGIN/2.0 200 OK\r\nCharset: UTF-8\r\nScript: \\0tls%d\\e\r\n\r\n" % n)
                           for n in (1, 2)) + ZERO


def fixture(image, bits, damage=None):
    """Edit only the TLS metadata of our own fixed-layout lld-link output."""
    buf = bytearray(image)
    ptr = struct.Struct("<Q" if bits == 64 else "<I")
    width = ptr.size

    def u32(offset):
        return struct.unpack_from("<I", buf, offset)[0]

    def pointer(offset):
        return ptr.unpack_from(buf, offset)[0]

    pe = u32(60)
    optional = pe + 24
    base = pointer(optional + (24 if bits == 64 else 28))
    assert base == (0x180000000 if bits == 64 else 0x18000000)
    table = optional + struct.unpack_from("<H", buf, pe + 20)[0]
    sections = [table + 40 * i for i in range(struct.unpack_from("<H", buf, pe + 6)[0])]

    def offset(rva):
        for s in sections:
            delta = rva - u32(s + 12)
            if 0 <= delta < u32(s + 16):
                return u32(s + 20) + delta
        raise ValueError("fixture RVA has no raw data")

    tls = offset(u32(optional + (112 if bits == 64 else 96) + 9 * 8))
    start, end, index, callbacks = [pointer(tls + i * width) for i in range(4)]
    raw = offset(start - base)
    marker = struct.pack("<II", 0x13579bdf, 0xaabbccdd)
    suffix = buf.index(marker, raw, raw + end - start) + 4 - raw
    ptr.pack_into(buf, tls + width, start + suffix)
    struct.pack_into("<I", buf, tls + 4 * width, end - start - suffix)
    array = offset(callbacks - base)
    assert pointer(array) and not pointer(array + width)
    if damage == "unterminated":
        # Place a single valid callback pointer in the final word of the
        # mapped image. There is no readable terminator past the end.
        last = sections[-1]
        size = u32(optional + 56) - u32(last + 12)
        file_end = u32(last + 20) + size
        assert file_end - width >= len(buf)
        buf.extend(bytes(file_end - len(buf)))
        for field in (8, 16):
            struct.pack_into("<I", buf, last + field, size)
        ptr.pack_into(buf, file_end - width, pointer(array))
        ptr.pack_into(buf, tls + 3 * width, base + u32(optional + 56) - width)
    elif damage == "callback-in-data":
        ptr.pack_into(buf, array, index)
    elif damage == "oversized":
        struct.pack_into("<I", buf, tls + 4 * width, 0xffffffff)
    elif damage == "readonly-index":
        ptr.pack_into(buf, tls + 2 * width, callbacks)
    elif damage == "reversed":
        ptr.pack_into(buf, tls + width, start - 1)
    else:
        assert damage is None
    return bytes(buf)


def build(directory, bits):
    machine, target, arch = ("x86", "i686", "i386") if bits == 32 else ("x64", "x86_64", "i386:x86-64")
    directory.mkdir()
    env = dict(os.environ, TMPDIR=str(directory))
    tool = shutil.which("llvm-dlltool") or shutil.which(
        "llvm-dlltool", path="/opt/homebrew/opt/llvm/bin:/usr/local/opt/llvm/bin")
    if not tool:
        raise RuntimeError("llvm-dlltool required")
    compiler = shutil.which("clang", path=str(Path(tool).parent)) or "clang"

    def run(*args):
        subprocess.run(args, cwd=directory, env=env, check=True)

    symbols = ["LoadLibraryA@4", "FreeLibrary@4", "GetProcAddress@8"]
    if bits == 64:
        symbols = [s.split("@")[0] for s in symbols]
    (directory / "kernel32.def").write_text("LIBRARY kernel32.dll\nEXPORTS\n" + "\n".join(symbols) + "\n")
    run(tool, "-m", arch, "-k", "-d", "kernel32.def", "-l", "kernel32.lib")
    source = Path(__file__).resolve().with_name("tls_fixture.c")
    for name in ("plugin", "peer", "dynamic"):
        run(compiler, "-target", target + "-pc-windows-msvc", "-std=c11", "-ffreestanding", "-nostdinc",
            "-fno-stack-protector", "-fno-builtin", "-Oz", "-Wall", "-Wextra", "-Werror",
            "-D" + name.upper(), "-c", source, "-o", name + ".obj")
        run("lld-link", "/dll", "/nodefaultlib", "/timestamp:0", "/machine:" + machine, "/entry:DllMain",
            "/base:0x18000000" if bits == 32 else "/base:0x180000000",
            "/include:__tls_used" if bits == 32 else "/include:_tls_used",
            "/out:" + name + ".dll", name + ".obj", "kernel32.lib")
    return {p.stem: p.read_bytes() for p in directory.glob("*.dll")}


class StaticTLS(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        work = tempfile.TemporaryDirectory(dir="/private/tmp", prefix="ourin-tls-")
        cls.addClassCleanup(work.cleanup)
        cls.root = Path(work.name)
        cls.images = {bits: build(cls.root / str(bits), bits) for bits in (32, 64)}

    def guest(self, bits, dependency=False, damage=None):
        images = self.images[bits]
        image = fixture(images["dynamic" if dependency else "plugin"], bits, None if dependency else damage)
        payload = frame(b"ODL1" + bytes([8 if dependency else 0]) + sha256(image).digest() + b"plugin.dll")
        payload += frame(image)
        if dependency:
            peer = fixture(images["peer"], bits, damage)
            payload += frame(sha256(peer).digest() + b"peer.dll") + frame(peer) + ZERO
        result = subprocess.run([self.helper], input=payload + REQUEST * 2 + ZERO, capture_output=True,
                                cwd=self.root, timeout=15, env={"PATH": "/usr/bin:/bin", "TMPDIR": str(self.root)})
        self.assertEqual(result.returncode, 13 if damage else 0, result.stderr)
        self.assertEqual(result.stdout, b"" if damage else EXPECTED, result.stderr)
        if damage:
            # A guest fault during callback execution is too late. The PE
            # loader must have rejected this image before DLL activation.
            self.assertIn(b"tls", result.stderr.lower())
            self.assertNotIn(b"guest CPU stopped", result.stderr)
        else:
            self.assertEqual(result.stderr, b"")

    def test_plugin_template_callbacks_and_persistence(self):
        for bits in self.images:
            with self.subTest(bits=bits):
                self.guest(bits)

    def test_relocated_dependency_detach_and_reload(self):
        for bits in self.images:
            with self.subTest(bits=bits):
                self.guest(bits, dependency=True)

    def test_invalid_tls_rejected_before_load(self):
        for bits in self.images:
            for damage in ("unterminated", "callback-in-data", "oversized", "readonly-index", "reversed"):
                for dependency in (False, True):
                    with self.subTest(bits=bits, damage=damage, dependency=dependency):
                        self.guest(bits, dependency, damage)


if __name__ == "__main__":
    StaticTLS.helper = Path(sys.argv.pop(1)).resolve(strict=True)
    unittest.main(verbosity=2)
