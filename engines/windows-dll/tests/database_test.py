"""python3 -B database_test.py HELPER — only synthetic ODL1 guests and pages."""
from hashlib import sha256
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from dependency_test import frame, ZERO
from guest_fixture import build_guest


def build(directory, bits):
    imports = ("CreateFileA@28 CloseHandle@4 ReadFile@20 WriteFile@20 LockFile@20 UnlockFile@20 "
               "LockFileEx@24 UnlockFileEx@20 GetLastError@0 GetFullPathNameA@16 GetFullPathNameW@16").split()
    return build_guest(directory, bits, "database", "kernel32", imports)


def snapshot(marker):
    page = bytearray(512)
    page[:20] = b"SQLite format 3\0\x02\0\x01\x01"
    page[31] = 1
    page[500] = ord(marker)
    body = b"ODB1" + page
    return body + sha256(body).digest()


class DatabaseTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.guests = {}
        for bits in (32, 64):
            with tempfile.TemporaryDirectory() as tmp:
                cls.guests[bits] = build(Path(tmp), bits)

    def invoke(self, guest, command, state=b"", *, stop=True, status=0):
        if state is not None:
            # Four-byte frame length, ODL1 magic, flags, digest and basename.
            guest = guest[:8] + bytes([64]) + guest[9:] + frame(b"letters.db") + frame(state)
        packet = guest + frame(command) + (ZERO if stop else b"")
        result = subprocess.run([self.helper], input=packet, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, status, result.stderr)
        return result.stdout

    def test_restart_and_update(self):
        for bits, guest in self.guests.items():
            with self.subTest(bits=bits):
                ack = ZERO + frame(b"Y") + ZERO
                output = self.invoke(guest, b"W")
                self.assertEqual(output, ack + frame(snapshot("1")))
                first = output[len(ack) + 4:]
                self.assertEqual(self.invoke(guest, b"R", first), ZERO + frame(b"1") + ZERO + ZERO)
                output = self.invoke(guest, b"U", first)
                self.assertEqual(output, ack + frame(snapshot("2")))
                second = output[len(ack) + 4:]
                self.assertEqual(self.invoke(guest, b"R", second), ZERO + frame(b"2") + ZERO + ZERO)

    def test_no_permission_and_invalid_state(self):
        for bits, guest in self.guests.items():
            with self.subTest(bits=bits):
                self.assertEqual(self.invoke(guest, b"N", None), ZERO + frame(b"Y") + ZERO)
                corrupt = bytearray(snapshot("1"))
                corrupt[-1] ^= 1
                self.assertEqual(self.invoke(guest, b"R", corrupt, status=13), b"")

    def test_uncommitted_changes_never_return_a_snapshot(self):
        for bits, guest in self.guests.items():
            for command, case in [(b"F", "unload false"), (b"H", "open handle"),
                                  (b"J", "live journal"), (b"U", "EOF before unload")]:
                with self.subTest(bits=bits, case=case):
                    stop = command != b"U"
                    output = self.invoke(guest, command, snapshot("1"), stop=stop, status=0 if stop else 13)
                    self.assertEqual(output, ZERO + frame(b"Y") + (b"\x08\0\0\0" if stop else b""))


if __name__ == "__main__":
    DatabaseTests.helper = Path(sys.argv.pop(1)).resolve(strict=True)
    unittest.main(verbosity=2)
