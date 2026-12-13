"""Exercise the headless USER32 monitor APIs through the ODL1 guest boundary."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from dependency_test import frame, ZERO
from guest_fixture import build_guest


def build(directory, bits):
    imports = "EnumDisplayMonitors@16 GetMonitorInfoA@8 GetMonitorInfoW@8 EqualRect@8 GetSystemMetrics@4".split()
    return build_guest(directory, bits, "monitor", "user32", imports)


class MonitorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with tempfile.TemporaryDirectory() as tmp:
            cls.guests = {bits: build(Path(tmp), bits) for bits in (32, 64)}

    def test_headless_enumeration_and_callback_state(self):
        for bits, start in self.guests.items():
            with self.subTest(bits=bits):
                result = subprocess.run([self.helper], input=start + frame(b"?") * 2 + ZERO,
                                        capture_output=True, timeout=15)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, ZERO + frame(b"Y") * 2 + ZERO)

    def test_recursive_callback_and_unmapped_pointer_rejected(self):
        for bits, start in self.guests.items():
            for command in (b"R", b"P"):
                with self.subTest(bits=bits, command=command):
                    result = subprocess.run([self.helper], input=start + frame(command) + ZERO,
                                            capture_output=True, timeout=15)
                    self.assertEqual(result.returncode, 13, result.stderr)
                    self.assertEqual(result.stdout, ZERO)
                    if command == b"R":
                        self.assertIn(b"nested monitor callback", result.stderr)


if __name__ == "__main__":
    MonitorTests.helper = Path(sys.argv.pop(1)).resolve(strict=True)
    unittest.main(verbosity=2)
