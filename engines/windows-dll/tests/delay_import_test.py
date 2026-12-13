"""Exercise native eager delay binding using only generated test DLLs."""
from hashlib import sha256
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest

from dependency_test import frame, ZERO

PEER = """
__declspec(dllexport) int probe(void) { return 42; }
"""

MAIN = """
__declspec(dllimport) int probe(void);
__declspec(dllimport) unsigned GetCurrentThreadId(void);
void *__stdcall __delayLoadHelper2(void *d, void *p) { return 0; }
__declspec(dllexport) char *request(char *s, int *n) {
    if (*n == 1 && GetCurrentThreadId() == 1 && probe() == 42) *s = 'Y';
    return s;
}
"""


def build(directory, bits):
    target = "x86_64" if bits == 64 else "i686"
    for name, source in (("peer", PEER), ("main", MAIN), ("single", MAIN.replace(" && probe() == 42", ""))):
        subprocess.run(["clang", "-target", target + "-pc-windows-msvc", "-ffreestanding",
                        "-fno-stack-protector", "-Oz", "-x", "c", "-c", "-", "-o", name + ".obj"],
                       input=source.encode(), cwd=directory, check=True)
        args = ["lld-link", "/dll", "/noentry", "/nodefaultlib", "/timestamp:0",
                "/out:" + name + ".dll", name + ".obj"]
        if name != "peer":
            (directory / "kernel32.def").write_text("LIBRARY kernel32.dll\nEXPORTS\nGetCurrentThreadId\n")
            subprocess.run(["lld-link", "/lib", "/def:kernel32.def",
                            "/machine:" + ("x64" if bits == 64 else "x86"), "/out:kernel32.lib"],
                           cwd=directory, check=True)
            # Import order changes the PE digest pinned by WindowsDLLDelayImportTests.
            if name == "main":
                args.extend(["peer.lib", "/delayload:peer.dll"])
            args.extend(["kernel32.lib", "/delayload:kernel32.dll"])
        else:
            args.append("/base:0x28000000")
        subprocess.run(args, cwd=directory, check=True)
    return tuple((directory / name).read_bytes() for name in ("main.dll", "peer.dll", "single.dll"))


class DelayImports(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.images, cls.singles = {}, {}
        for bits in (32, 64):
            with tempfile.TemporaryDirectory() as directory:
                main, peer, cls.singles[bits] = build(Path(directory), bits)
                cls.images[bits] = (main, peer)

    def guest(self, image, peer=None, success=False):
        payload = frame(b"ODL1" + bytes([8 if peer else 0]) + sha256(image).digest() + b"main.dll") + frame(image)
        if peer:
            payload += frame(sha256(peer).digest() + b"peer.dll") + frame(peer) + ZERO
        result = subprocess.run([self.helper], input=payload + frame(b"?") + ZERO, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0 if success else 13, result.stderr)
        self.assertEqual(result.stdout, ZERO + frame(b"Y") + ZERO if success else b"", result.stderr)

    def test_explicit_peer_and_kernel(self):
        for bits, (image, peer) in self.images.items():
            with self.subTest(bits=bits):
                self.guest(image, peer, success=True)

    def test_system_api_without_peers(self):
        for bits, image in self.singles.items():
            with self.subTest(bits=bits):
                self.guest(image, success=True)
                self.guest(image.replace(b"kernel32.dll", b"kernel33.dll"))
                self.guest(image.replace(b"GetCurrentThreadId", b"GetUnknownThreadId"))

    def test_denied_before_load(self):
        for bits, (image, peer) in self.images.items():
            with self.subTest(bits=bits):
                self.guest(image)
                for src, dst in [(b"GetCurrentThreadId", b"GetUnknownThreadId"),
                                 (b"kernel32.dll", b"kernel33.dll"), (b"probe", b"other")]:
                    self.assertIn(src, image)
                    self.guest(image.replace(src, dst), peer)

    def test_bad_delay_tables(self):
        for bits, (image, peer) in self.images.items():
            def u32(offset):
                return struct.unpack_from("<I", image, offset)[0]

            pe = u32(0x3c)
            directory = pe + 24 + (96 if bits == 32 else 112) + 13 * 8

            def raw(rva):
                for off in range(directory + 24, directory + 24 + image[pe + 6] * 40, 40):
                    delta = rva - u32(off + 12)
                    if 0 <= delta < u32(off + 16):
                        return u32(off + 20) + delta
                raise AssertionError("missing fixture section")

            first = raw(u32(directory))
            handle, iat, names = [u32(first + i) for i in (8, 12, 16)]
            width = bits // 8
            # A valid peer ordinal still requires explicit authorization.
            peer_desc = next(at for at in (first, first + 32)
                             if image.startswith(b"peer.dll\0", raw(u32(at + 4))))
            peer_int = raw(u32(peer_desc + 16))
            for ordinal in (0, 1, 2):
                modified = bytearray(image)
                modified[peer_int:peer_int + width] = ((1 << (bits - 1)) | ordinal).to_bytes(width, "little")
                self.guest(bytes(modified), peer, success=ordinal == 1)
                self.guest(bytes(modified))
            cases = [(directory, 0xfffffff0), (directory + 4, 63), (directory + 4, 66 * 32),
                     (first, 0), (first, 3), (first + 4, 0xffffffff),
                     (first + 8, iat), (first + 12, names), (first + 16, 0xfffffffc),
                     (first + 20, names), (first + 24, names), (first + 28, 1),
                     (first + 64, 1), (raw(handle), 1), (raw(iat), 0),
                     (raw(iat) + width, 1), (raw(names), 0), (raw(names), 0xffffffff),
                     (raw(names) + width, u32(raw(names)))]
            for offset, value in cases:
                with self.subTest(bits=bits, offset=offset, value=value):
                    bad = bytearray(image)
                    struct.pack_into("<I", bad, offset, value)
                    self.guest(bytes(bad), peer)


if __name__ == "__main__":
    DelayImports.helper = sys.argv.pop(1)
    unittest.main()
