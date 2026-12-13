"""python3 -B event_test.py HELPER: build synthetic guests and test virtual event handles."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from dependency_test import frame, ZERO
from guest_fixture import build_guest


def build(directory, bits):
    imports = ("CreateEventA@16 CreateEventW@16 SetEvent@4 ResetEvent@4 WaitForSingleObject@8 "
               "CloseHandle@4 GetLastError@0 CreateSemaphoreA@16 CreateSemaphoreW@16 ReleaseSemaphore@12 "
               "WaitForSingleObjectEx@12 GetCurrentProcess@0 GetCurrentThread@0 GetThreadPriority@4 "
               "DuplicateHandle@28 GetHandleInformation@8 GetSystemInfo@4 AllocConsole@0 FreeConsole@0 "
               "AddVectoredExceptionHandler@8").split()
    return build_guest(directory, bits, "event", "kernel32", imports)


class EventTests(unittest.TestCase):
    def test_event_state_and_handle_lifetime(self):
        for bits in (32, 64):
            with self.subTest(bits=bits), tempfile.TemporaryDirectory() as tmp:
                start = build(Path(tmp), bits)
                # A repeated request also checks that the fixed-size pool is reusable.
                result = subprocess.run([self.helper], input=start + frame(b"?") * 2 + ZERO,
                                        capture_output=True, timeout=5)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, ZERO + frame(b"Y") * 2 + ZERO)


if __name__ == "__main__":
    EventTests.helper = Path(sys.argv.pop(1)).resolve(strict=True)
    unittest.main(verbosity=2)
