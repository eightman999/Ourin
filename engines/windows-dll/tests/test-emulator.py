"""Exercise the ODL1 helper over pipes with the SDK-free build-portable.sh fixtures."""
import argparse
from hashlib import sha256
from pathlib import Path
import struct
import subprocess
import unittest


MIB = 1024 * 1024
WORD = struct.Struct("<I")
ZERO = WORD.pack(0)
BOOT = b"GET SHIORI/3.0\r\nID: OnBoot\r\n\r\n"
FIRST = b"SHIORI/3.0 200 OK\r\nCharset: Shift_JIS\r\nValue: \x82\xa0\r\n\r\n"
SECOND = b"SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: second\r\n\r\n"
DICTIONARY = "辞書/input.dic"


def frame(data):
    return WORD.pack(len(data)) + data


def attachment(path, data):
    return frame(sha256(data).digest() + path.encode()) + frame(data)


class EmulatorTests(unittest.TestCase):
    def handshake(self, name, flags=0):
        file = self.fixtures / (name + ".dll")
        self.assertFalse(file.is_symlink())
        image = file.read_bytes()
        return frame(b"ODL1" + bytes([flags]) + sha256(image).digest() + file.name.encode()) + frame(image)

    def exchange(self, payload, expected, error=None):
        # The helper itself must abort an unresponsive guest. A Python timeout
        # is a test failure, never an acceptable substitute for that deadline.
        result = subprocess.run([self.helper], input=payload, capture_output=True, timeout=20)
        self.assertEqual(result.returncode, 0 if error is None else 13, result.stderr)
        self.assertEqual(result.stdout, expected)
        if error is None:
            self.assertEqual(result.stderr, b"")
        else:
            self.assertIn(error, result.stderr)
            self.assertNotIn(b"PRIVATE-MARKER", result.stderr)

    def test_classic_multi_and_request_only(self):
        binary = b"\x00\xff\x80\x00raw"
        legacy = b"GET Sentence SHIORI/2.2\r\nEvent: OnBoot\r\n\r\n"
        legacy_reply = b"SHIORI/2.2 200 OK\r\nSentence: legacy\r\n\r\n"
        for kind in ("test", "multi", "stateless"):
            for bits in ("32", "64"):
                with self.subTest(kind=kind, bits=bits):
                    self.exchange(self.handshake(kind + bits) + frame(binary) + frame(legacy)
                                  + frame(BOOT) * 2 + ZERO,
                                  ZERO + frame(binary) + frame(legacy_reply) + frame(FIRST) + frame(SECOND) + ZERO)

    def test_plugin_and_saori(self):
        plugin = b"GET PLUGIN/2.0\r\nID: OnMenuExec\r\n\r\n"
        menu = b"PLUGIN/2.0 200 OK\r\nCharset: UTF-8\r\nScript: \\0menu\\e\r\n\r\n"
        version = b"GET Version SAORI/1.0\r\n\r\n"
        execute = b"EXECUTE SAORI/1.0\r\nArgument0: test\r\n\r\n"
        ok = b"SAORI/1.0 200 OK\r\n\r\n"
        echo = b"SAORI/1.0 200 OK\r\nResult: echoed\r\n\r\n"
        for bits in ("32", "64"):
            with self.subTest(bits=bits):
                start = self.handshake("test" + bits)
                self.exchange(start + frame(plugin) + ZERO, ZERO + frame(menu) + ZERO)
                self.exchange(start + frame(version) + frame(execute) + ZERO, ZERO + frame(ok) + frame(echo) + ZERO)

    def test_private_state_is_opt_in_and_round_trips_on_failed_load(self):
        for bits in ("32", "64"):
            with self.subTest(bits=bits):
                name = "firstload" + bits
                # No state capability: the virtual values.dat cannot be created.
                self.exchange(self.handshake(name), WORD.pack(8))
                start = self.handshake(name, 1)
                self.exchange(start + ZERO, WORD.pack(8) + frame(b"init"))
                self.exchange(start + frame(b"init") + frame(BOOT) + ZERO,
                              ZERO + frame(FIRST) + ZERO + frame(b"init"))
                self.exchange(start + frame(b"nope"), WORD.pack(8) + frame(b"nope"))
                self.exchange(start + ZERO, WORD.pack(8) + frame(b"init"))

    def test_only_attached_dictionary_is_readable(self):
        item = attachment(DICTIONARY, b"read")
        other = attachment("辞書/neighbor.txt", b"not authorized by the fixture")
        state = frame(b"\x00private\xff")
        for bits in ("32", "64"):
            with self.subTest(bits=bits):
                name = "resource" + bits
                self.exchange(self.handshake(name), WORD.pack(8))
                start = self.handshake(name, 2)
                self.exchange(start + item + ZERO + frame(BOOT) + ZERO, ZERO + frame(FIRST) + ZERO)
                self.exchange(start + attachment(DICTIONARY, b"oops") + ZERO, WORD.pack(8))
                # Granting the neighbor must trigger this particular fixture's negative check.
                self.exchange(start + item + other + ZERO, WORD.pack(8))
                self.exchange(self.handshake(name, 3) + state + item + ZERO + ZERO, ZERO + ZERO + state)

    def test_digest_mismatch_before_guest_initialization(self):
        # unsupported32 would fail in loadu, so a status 3 proves the hash check won.
        start = self.handshake("unsupported32")
        self.exchange(start[:-1] + bytes([start[-1] ^ 1]), WORD.pack(3))
        item = attachment(DICTIONARY, b"read")
        self.exchange(self.handshake("resource64", 2) + item[:-4] + b"nope" + ZERO, b"", b"changed dictionary")

    def test_invalid_dictionary_names_and_limits(self):
        start = self.handshake("test32", 2)
        for name in ("../a.txt", "d/../a.txt", "d//a.txt", "d/./a.txt", "/abs.ini", "C:/file.txt",
                     "d\\a.txt", ".secret.txt", "bad\x00name.txt", "a./b.txt", "a /b.txt", "a.dll"):
            with self.subTest(name=name):
                self.exchange(start + attachment(name, b"PRIVATE-MARKER") + ZERO, b"", b"invalid dictionary path")
        self.exchange(start + attachment("a.txt", b"") + attachment("A.TXT", b"") + ZERO,
                      b"", b"duplicate dictionary")
        self.exchange(start + frame(bytes(32)) + ZERO, b"", b"missing dictionary name")
        self.exchange(start + attachment("a" * 509 + ".txt", b"") + ZERO, b"", b"frame too large")
        items = b"".join(attachment(f"{i}.txt", b"") for i in range(128))
        self.exchange(start + items + ZERO + ZERO, ZERO + ZERO)
        self.exchange(start + items + attachment("extra.cfg", b"") + ZERO, b"", b"dictionary limit")

    def test_handshake_and_frame_bounds(self):
        self.exchange(frame(b"ODL2" + bytes(33) + b"a.dll"), b"", b"bad handshake")
        self.exchange(self.handshake("test32", 4), b"", b"bad handshake")
        self.exchange(frame(b"ODL1" + bytes(33) + b"../test32.dll"), b"", b"invalid module name")
        for prefix, maximum, output in (
            (b"", 4096, b""),
            (frame(b"ODL1" + bytes(33) + b"a.dll"), 256 * MIB, b""),
            (self.handshake("test32", 1), 4 * MIB, b""),
            (self.handshake("test32", 2) + frame(bytes(32) + b"a.txt"), 8 * MIB, b""),
            (self.handshake("test32"), 16 * MIB, ZERO),
        ):
            with self.subTest(maximum=maximum):
                self.exchange(prefix + WORD.pack(maximum + 1), output, b"frame too large")
        self.exchange(self.handshake("test64") + WORD.pack(32) + b"PRIVATE-MARKER", ZERO, b"[Ourin DLL]")

    def test_guest_failures_never_return_partial_replies(self):
        for bits in ("32", "64"):
            with self.subTest(bits=bits):
                self.exchange(self.handshake("unsupported" + bits), b"", b"MessageBoxA")
                for event in ("OnBadLength", "OnNegativeLength", "OnShortBuffer", "OnExit"):
                    with self.subTest(event=event):
                        packet = f"GET SHIORI/3.0\r\nID: {event}\r\nReference0: PRIVATE-MARKER\r\n\r\n".encode()
                        self.exchange(self.handshake("test" + bits) + frame(packet) + ZERO, ZERO,
                                      b"guest exited" if event == "OnExit" else b"invalid DLL response length")

    def test_guest_timeout(self):
        packet = b"GET SHIORI/3.0\r\nID: OnTimeout\r\n\r\n"
        self.exchange(self.handshake("test32") + frame(packet) + ZERO, ZERO, b"guest call deadline")

    def test_dialog_wire_and_declined_choices(self):
        # No actual window here: the test is the other end of the pipe.
        marker = WORD.pack(0xffffffd0)
        wide = marker + WORD.pack(0x124) + frame("表示テスト".encode()) + frame("テスト用の桜を表示しますか？".encode())
        ansi = marker + WORD.pack(1) + frame(b"Ourin") + frame("あ".encode())
        indirect = marker + WORD.pack(5) + frame("確認".encode()) + frame("もう一度".encode())
        for bits in ("32", "64"):
            with self.subTest(bits=bits):
                start = self.handshake("dialog" + bits, 32)
                self.exchange(self.handshake("dialog" + bits) + frame(BOOT), ZERO, b"MessageBoxW")
                for event, dialog, answer, value in [
                    ("OnBoot", wide, 6, "Charset: UTF-8\r\nValue: \\0\\s[0]桜を表示しました。\\e"),
                    ("OnBoot", wide, 7, "Charset: UTF-8\r\nValue: \\0\\s[0]いいえを受け取りました。\\e"),
                    ("OnBoot", wide, 0, "Value: no reply"),
                    ("OnDialogA", ansi, 2, "Value: cancel"),
                    ("OnDialogIndirect", indirect, 4, "Value: retry"),
                ]:
                    packet = frame(BOOT.replace(b"OnBoot", event.encode()))
                    reply = frame(("SHIORI/3.0 200 OK\r\n" + value + "\r\n\r\n").encode())
                    self.exchange(start + (packet + WORD.pack(answer)) * 2 + ZERO, ZERO + (dialog + reply) * 2 + ZERO)
                self.exchange(start + frame(BOOT) + WORD.pack(1), ZERO + wide, b"invalid native dialog choice")
                twice = frame(BOOT.replace(b"OnBoot", b"OnDialogTwice"))
                self.exchange(start + twice + WORD.pack(7), ZERO + wide, b"dialog count limit")
                loaded = marker + WORD.pack(0) + frame(b"Ourin test") + frame(b"Unsupported import")
                self.exchange(self.handshake("unsupported" + bits, 32) + WORD.pack(1), loaded + WORD.pack(8))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("helper", type=Path)
    parser.add_argument("fixture_dir", type=Path)
    args = parser.parse_args()
    EmulatorTests.helper = args.helper.resolve(strict=True)
    EmulatorTests.fixtures = args.fixture_dir.resolve(strict=True)
    unittest.main(argv=[parser.prog], verbosity=2)
