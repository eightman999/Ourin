"""Run synthetic SHIORI DLLs via the Ourin helper only. Usage: crt-test.py HELPER."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from dependency_test import frame, ZERO
from guest_fixture import build_guest


class CrtTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        imports = ("malloc calloc realloc free _strdup strlen wcslen strchr strrchr strcmp strncmp "
                   "strstr memcpy memmove memcmp memchr memset atoi ourin_unsupported_crt "
                   "_errno _lock _unlock system getenv fflush freopen_s setlocale mbstowcs _msize "
                   "strtok strcoll strxfrm strcspn time localtime _initterm _initterm_e").split()
        with tempfile.TemporaryDirectory() as tmp:
            cls.guests = {bits: build_guest(Path(tmp), bits, "crt", "msvcrt", imports)
                          for bits in (32, 64)}

    def test_cdecl_and_raw_bytes(self):
        for bits, start in self.guests.items():
            with self.subTest(bits=bits):
                result = subprocess.run([self.helper], input=start + frame(b"?") * 3 + ZERO,
                                        capture_output=True, timeout=10)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, ZERO + frame(b"Y") * 3 + ZERO)

    def test_invalid_operations(self):
        for bits, start in self.guests.items():
            for command in (b"O", b"F", b"R", b"S", b"P", b"L", b"U", b"A", b"B"):
                with self.subTest(bits=bits, command=command):
                    result = subprocess.run([self.helper], input=start + frame(command) + ZERO,
                                            capture_output=True, timeout=10)
                    self.assertEqual(result.returncode, 13, result.stderr)
                    self.assertEqual(result.stdout, ZERO)


if __name__ == "__main__":
    CrtTests.helper = Path(sys.argv.pop(1)).resolve(strict=True)
    unittest.main(verbosity=2)
