"""Test ODL1 with the synthetic caller and peer assemblies from build.py."""
from hashlib import sha256
from pathlib import Path
import struct
import subprocess
import sys
import unittest


def frame(data):
    return struct.pack("<I", len(data)) + data


END = frame(b"")
BOOT = b"GET SHIORI/3.0\r\nID: OnBoot\r\n\r\n"


def reply(text):
    return frame(("SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: こんにちは、" + text + "！\r\n\r\n").encode())


class LinkedAssemblies(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.caller = (directory / "OurinQuery.dll").read_bytes()
        cls.peer = (directory / "OurinLibrary.dll").read_bytes()

    def invoke(self, files, flags=0x90):
        packet = frame(b"ODL1" + bytes([flags]) + sha256(self.caller).digest() + b"OurinQuery.dll")
        packet += frame(self.caller)
        for name, data in files:
            packet += frame(sha256(data).digest() + name.encode()) + frame(data)
        if flags & 0x88:
            packet += END
        return self.send(packet)

    def send(self, packet):
        return subprocess.run([helper], input=packet + frame(BOOT) + frame("再読😀".encode()) + END,
                              capture_output=True, timeout=10)

    def reject_before_load(self, result):
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b"")

    def test_same_assembly_by_name_or_explicit_subdirectory(self):
        for name in ("OurinLibrary.dll", "sub/OURINLIBRARY.DLL"):
            for flags in (0x90, 0xb0):
                with self.subTest(name=name, flags=flags):
                    result = self.invoke([(name, self.peer)], flags)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(result.stdout, END + reply("表ソ😀") + reply("再読😀") + END)

    def test_member_and_identity_mismatch(self):
        for variant in ("version", "private", "internal-type", "namespace", "class",
                        "cctor", "field", "argument", "return"):
            with self.subTest(variant=variant):
                alternate = (directory / variant / "OurinLibrary.dll").read_bytes()
                self.reject_before_load(self.invoke([("OurinLibrary.dll", alternate)]))

    def test_no_aliases_or_probe_paths(self):
        pair = ("OurinLibrary.dll", self.peer)
        for name in ("OurinQuery.dll", "Other.dll", "../OurinLibrary.dll", "/OurinLibrary.dll",
                     "Microsoft.CSharp.dll", "System.dll", "mscorlib.dll"):
            with self.subTest(name=name):
                self.reject_before_load(self.invoke([(name, self.peer)]))
        self.reject_before_load(self.invoke([pair, ("sub/ourinlibrary.dll", self.peer)]))
        self.reject_before_load(self.invoke([]))

    def test_explicit_managed_consent(self):
        for flags in (0x18, 0x38, 0x80, 0x98, 0x91, 0x94):
            with self.subTest(flags=flags):
                self.reject_before_load(self.invoke([("OurinLibrary.dll", self.peer)], flags))
        result = self.invoke([], flags=0x10)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(result.stdout, (b"", END))

    def test_peer_digest_is_verified_again_by_helper(self):
        packet = frame(b"ODL1\x90" + sha256(self.caller).digest() + b"OurinQuery.dll")
        packet += frame(self.caller) + frame(bytes(32) + b"OurinLibrary.dll") + frame(self.peer) + END
        self.reject_before_load(self.send(packet))


if __name__ == "__main__":
    helper, directory = (Path(arg).resolve(strict=True) for arg in sys.argv[1:3])
    unittest.main(argv=[sys.argv[0], *sys.argv[3:]])
