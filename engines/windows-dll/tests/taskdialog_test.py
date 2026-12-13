"""Verify TaskDialog without opening a GUI or passing arbitrary strings to the host."""
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
from dependency_test import frame, ZERO
from guest_fixture import build_guest

word = struct.Struct("<I").pack


class TaskDialogTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with tempfile.TemporaryDirectory() as tmp:
            cls.guests = {bits: build_guest(Path(tmp), bits, "taskdialog", "comctl32",
                                            ["TaskDialog@32", "TaskDialogIndirect@16"], strings=True)
                          for bits in (32, 64)}
            cls.resources = {
                bits: build_guest(Path(tmp), bits, "stringtable", "user32",
                                  ["MessageBoxIndirectA@4", "MessageBoxIndirectW@4",
                                   "LoadStringA@16", "LoadStringW@16"], strings=True)
                for bits in (32, 64)
            }

    def exchange(self, start, message, expected, error=b"", allowed=True):
        header = start if not allowed else start[:8] + bytes([32]) + start[9:]
        result = subprocess.run([self.helper], input=header + message, capture_output=True, timeout=10)
        self.assertEqual(result.stdout, ZERO + expected, result.stderr)
        if error:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(error, result.stderr)
        else:
            self.assertEqual(result.returncode, 0, result.stderr)

    @staticmethod
    def prompt(style, *extra):
        return (word(0xffffffd0) + word(style) + frame("桜鈴".encode())
                + frame("\n\n".join(("質問", "確認しますか？", *extra)).encode()))

    def test_static_footer_and_expanded_text(self):
        for bits, start in self.guests.items():
            for code, paragraphs in [
                (b"a", ("注意事項",)), (b"b", ("補足情報",)),
                (b"c", ("補足情報", "注意事項")),
                (b"d", ("注意事項", "補足情報")),
                (b"e", ("A表Z", "末尾")),
                (b"o", ("注意事項", "補足情報")),
            ]:
                with self.subTest(bits=bits, code=code):
                    self.exchange(start, frame(code) + word(7) + frame(b"I") + word(7) + ZERO,
                                  self.prompt(0x1010e, *paragraphs) + frame(b"Y")
                                  + self.prompt(0x1010e) + frame(b"Y") + ZERO)

    def test_extra_fields_do_not_enable_features_or_exceed_prompt_limits(self):
        for bits, start in self.guests.items():
            with self.subTest(bits=bits):
                self.exchange(start, frame(b"c"), b"", b"TaskDialogIndirect", allowed=False)
                self.exchange(start, frame(b"c") + word(8), self.prompt(0x1010e, "補足情報", "注意事項"),
                              b"invalid native dialog choice")
                for codes, error in [(b"fp", b"unsupported task dialog feature"),
                                     (b"ghijkqr", b"unsupported task dialog controls"),
                                     (b"ls", b"unsupported custom task buttons"),
                                     (b"m", b"missing dialog string resource"),
                                     (b"n", b"dialog size limit")]:
                    for code in codes:
                        with self.subTest(code=chr(code)):
                            self.exchange(start, frame(bytes([code])), b"", error)

    def test_result_and_default_index(self):
        for bits, start in self.guests.items():
            for code, style, answer in [(b"C", 0x10028, 8), (b"I", 0x1010e, 7),
                                        (b"O", 0x10001, 1), (b"T", 0x10028, 0)]:
                with self.subTest(bits=bits, code=code):
                    self.exchange(start, (frame(code) + word(answer)) * 2 + ZERO,
                                  (self.prompt(style) + frame(b"Y")) * 2 + ZERO)

    def test_no_permission_or_unrepresentable_dialog(self):
        for bits, start in self.guests.items():
            with self.subTest(bits=bits):
                self.exchange(start, frame(b"C"), b"", b"TaskDialog", allowed=False)
                for code, reason in [(b"B", b"invalid default task button"),
                                     (b"F", b"unsupported task dialog controls"),
                                     (b"R", b"unsupported task dialog controls"),
                                     (b"P", b"invalid task dialog result")]:
                    self.exchange(start, frame(code), b"", reason)

    def test_no_forged_answer_or_second_dialog(self):
        for bits, start in self.guests.items():
            with self.subTest(bits=bits):
                self.exchange(start, frame(b"C") + word(7), self.prompt(0x10028),
                              b"invalid native dialog choice")
                self.exchange(start, frame(b"D") + word(8), self.prompt(0x10028), b"dialog count limit")

    def test_load_string_needs_no_gui_and_keeps_guest_addresses(self):
        for bits, start in self.resources.items():
            with self.subTest(bits=bits):
                self.exchange(start, frame(b"L") + frame(b"S") + ZERO, frame(b"Y") * 2 + ZERO, allowed=False)
                self.exchange(start, frame(b"P"), b"", b"invalid guest write", allowed=False)
                self.exchange(start, frame(b"A"), b"", b"MessageBoxIndirectA", allowed=False)

    def test_dialog_resources_use_the_guest_and_prefer_japanese(self):
        for bits, start in self.resources.items():
            with self.subTest(bits=bits):
                prompt = word(0xffffffd0) + word(4) + frame("桜鈴".encode()) + frame("確認しますか？".encode())
                for cmd in (b"A", b"W"):
                    self.exchange(start, frame(cmd) + word(6) + ZERO, prompt + frame(b"Y") + ZERO)
                for cmd in (b"M", b"H"):
                    self.exchange(start, frame(cmd), b"", b"missing dialog string resource")
                for cmd, style, answer in [(b"S", 0x10028, 8), (b"W", 0x1010e, 7)]:
                    self.exchange(self.guests[bits], frame(cmd) + word(answer) + ZERO,
                                  self.prompt(style) + frame(b"Y") + ZERO)


if __name__ == "__main__":
    TaskDialogTests.helper = Path(sys.argv.pop(1)).resolve(strict=True)
    unittest.main(verbosity=2)
