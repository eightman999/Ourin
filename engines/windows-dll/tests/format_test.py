"""Exercise bounded wsprintfA/W with packaged x86 and x64 guest modules."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from dependency_test import frame, ZERO
from guest_fixture import build_guest


class FormatTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with tempfile.TemporaryDirectory() as tmp:
            cls.guests = {bits: build_guest(Path(tmp), bits, "format", "user32", ["wsprintfA", "wsprintfW"])
                          for bits in (32, 64)}

    def test_ansi_unicode_and_cdecl(self):
        for bits, start in self.guests.items():
            with self.subTest(bits=bits):
                result = subprocess.run([self.helper], input=start + frame(b"?") * 2 + ZERO,
                                        capture_output=True, timeout=5)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, ZERO + frame(b"Y") * 2 + ZERO)

    def test_reject_oversized_or_unsupported_fields(self):
        for bits, start in self.guests.items():
            for command in (b"L", b"F"):
                with self.subTest(bits=bits, command=command):
                    result = subprocess.run([self.helper], input=start + frame(command) + ZERO,
                                            capture_output=True, timeout=5)
                    self.assertEqual(result.returncode, 13, result.stderr)
                    self.assertIn(b"wsprintf", result.stderr)
                    self.assertEqual(result.stdout, ZERO)


if __name__ == "__main__":
    FormatTests.helper = Path(sys.argv.pop(1)).resolve(strict=True)
    unittest.main(verbosity=2)
