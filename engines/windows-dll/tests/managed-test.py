"""Build self-authored PE/CIL fixtures and exercise only Ourin's ODL1 subprocess.
Usage: python3 managed-test.py PATH/ourin-dll-emulator [--dotnet]
mcs builds the Framework fixtures. --dotnet adds SDK Roslyn with local ref assemblies.
The test never passes generated DLLs to a CLR, a resolver, or an OS module loader.
"""
import argparse
from hashlib import sha256
import os
from pathlib import Path
import re
import struct
import subprocess
import tempfile
import unittest


SOURCE = Path(__file__).with_name("managed-fixture.cs").resolve()
U32 = struct.Struct("<I")
END = U32.pack(0)
BOOT = b"GET SHIORI/3.0\r\nID: OnBoot\r\n\r\n"
OK = b"SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: "


def frame(data):
    return U32.pack(len(data)) + data


def handshake(image, flags=16):
    return frame(b"ODL1" + bytes([flags]) + sha256(image).digest() + b"Fixture.dll") + frame(image)


def compile_fixtures(folder, modern):
    env = dict(os.environ, TMPDIR=str(folder), DOTNET_CLI_HOME=str(folder), DOTNET_CLI_TELEMETRY_OPTOUT="1",
               DOTNET_SKIP_FIRST_TIME_EXPERIENCE="1", DOTNET_NOLOGO="1", DOTNET_CLI_WORKLOAD_UPDATE_NOTIFY_DISABLE="1")
    compilers = {"Framework": ["mcs", "-platform:x86"]}
    if modern:
        # Run the SDK compiler directly, without package restore or project tooling.
        sdks = subprocess.check_output(["dotnet", "--list-sdks"], env=env, text=True)
        version, base = re.findall(r"^(\S+) \[(.+)\]$", sdks, re.M)[-1]
        major = version.split(".")[0]
        pack = Path(base).parent / "packs/Microsoft.NETCore.App.Ref"
        ref = sorted(pack.glob(f"{major}.*/ref/net{major}.0"))[-1]
        compilers["Roslyn"] = ["dotnet", Path(base) / version / "Roslyn/bincore/csc.dll",
                                "-platform:x64", "-nostdlib+", f"-r:{ref}/System.Runtime.dll",
                                f"-r:{ref}/System.Runtime.InteropServices.dll"]
    assemblies = {}
    reference = folder / "PresentationFramework.dll"
    subprocess.run(["mcs", "-r:System.Windows.Forms", "-define:WPF_REFERENCE", "-target:library",
                    f"-out:{reference}", SOURCE], check=True, env=env, cwd=folder, timeout=60)
    for compiler, cmd in compilers.items():
        variants = ["TEXT", "BYTES", "POINTER", "LENGTH", "BUILDER", "NAMED", "EASTASIA", "JIS"]
        if compiler == "Framework":
            variants += ["WRONG", "NATIVE", "EXTERNAL", "LOOP", "RECURSE", "ALLOCATE", "REJECT"]
            variants += ["BUILD_LIMIT", "BUILD_GROW", "BUILD_STATIC", "OBJ", "DIALOG", "WPF", "VB"]
        for variant in variants:
            path = folder / f"{compiler}{variant}.dll"
            refs = {"DIALOG": ["-r:System.Windows.Forms"],
                    "WPF": ["-r:System.Windows.Forms", f"-r:{reference}"],
                    "VB": ["-sdk:4.7.2", "-r:Microsoft.VisualBasic"]}.get(variant, [])
            source = SOURCE.with_name("managed-length.cs") if variant == "LENGTH" else SOURCE
            subprocess.run([*cmd, *refs, "-nologo", "-target:library", "-optimize+", f"-define:{variant}",
                            f"-out:{path}", source], check=True, env=env, cwd=folder, timeout=60)
            assemblies[compiler, variant] = path.read_bytes()
    return assemblies


class ManagedTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with tempfile.TemporaryDirectory(prefix="ourin-cil-") as folder:
            cls.images = compile_fixtures(Path(folder), cls.modern)

    def exchange(self, payload, expected, error=None):
        proc = subprocess.run([self.helper], input=payload, capture_output=True, timeout=5)
        self.assertEqual(proc.returncode, 13 if error else 0, proc.stderr)
        self.assertEqual(proc.stdout, expected)
        if error:
            self.assertIn(error, proc.stderr)
            self.assertNotIn(b"PRIVATE-MARKER", proc.stderr)
        else:
            self.assertEqual(proc.stderr, b"")

    def compiled(self, variant):
        return [(tool, handshake(image)) for (tool, key), image in self.images.items() if key == variant]

    def test_text_branch_call_state_unicode_and_unload(self):
        echo = "GET SHIORI/3.0\r\nID: OnEcho\r\nReference0: 🍎 表ソ\r\n\r\n".encode()
        packet = frame(BOOT) * 2 + frame(echo) + frame(b"other") + END
        expected = b"".join(frame(OK + s.encode() + b"\r\n\r\n") for s in ("起動😀5", "起動😀6", "🍎 表ソ"))
        expected += frame(b"SHIORI/3.0 204 No Content\r\n\r\n")
        for compiler, header in self.compiled("TEXT"):
            with self.subTest(compiler=compiler):
                self.exchange(header + packet, END + expected + END)
                self.exchange(header + frame(BOOT) + END, END + frame(OK + "起動😀5\r\n\r\n".encode()) + END)

    def test_byte_array_and_encoding(self):
        raw = bytes(range(256))
        for compiler, header in self.compiled("BYTES"):
            with self.subTest(compiler=compiler):
                self.exchange(header + frame(raw) + frame(BOOT) + frame(b"cp932") + END,
                              END + frame(raw) + frame(BOOT.replace(b"GET", b"ANSWER"))
                              + frame("表ソ".encode("cp932")) + END)

    def test_builder_preserves_windows_lines_aliases_and_unicode(self):
        for compiler, header in self.compiled("BUILDER"):
            with self.subTest(compiler=compiler):
                data = "表ソ😀".encode()
                answer = OK + data + b" 4\r\n\r\n"
                self.exchange(header + frame(data) * 2 + END, END + frame(answer) * 2 + END)

    def test_named_code_pages(self):
        for compiler, header in self.compiled("NAMED"):
            with self.subTest(compiler=compiler):
                text = "応答：表ソ"
                self.exchange(header + frame(text.encode("cp932")) + END,
                              END + frame(text.encode()) + END)

    def test_euc_jp_and_jis_switch_back_to_ascii(self):
        text = "A桜B鈴C日本語"
        for compiler, header in self.compiled("EASTASIA"):
            with self.subTest(compiler=compiler):
                self.exchange(header + frame(text.encode("euc_jp")) + END,
                              END + frame(text.encode("iso2022_jp")) + END)

    def test_halfwidth_kana_in_jis_variants(self):
        original = "日ｶﾅ本".encode()
        for compiler, header in self.compiled("JIS"):
            for mode, encoded in enumerate([b"\x1b$BF|%+%JK\\\x1b(B", b"\x1b$BF|\x1b(I6E\x1b$BK\\\x1b(B",
                                            b"\x1b$BF|\x0e6E\x0fK\\\x1b(B"]):
                with self.subTest(compiler=compiler, page=50220 + mode):
                    decoded = original if mode else "日カナ本".encode()
                    payload = frame(bytes([mode, 0]) + original) + frame(bytes([mode, 1]) + encoded)
                    self.exchange(header + payload + END, END + frame(encoded) + frame(decoded) + END)

    def test_builder_limits_and_object_allowlist(self):
        for key, error in [
            ("BUILD_LIMIT", b"CLI builder limit"), ("BUILD_GROW", b"CLI builder limit"),
            ("BUILD_STATIC", b"unsupported CLI static storage"), ("OBJ", b"unsupported CLI constructor"),
        ]:
            with self.subTest(variant=key):
                packet = b"PRIVATE-MARKER" * (11000 if key == "BUILD_GROW" else 1)
                self.exchange(handshake(self.images["Framework", key]) + frame(packet) + END, END, error)

    def test_managed_dialog_is_opt_in_and_returns_only_the_offered_choice(self):
        image = self.images["Framework", "DIALOG"]
        prompt = U32.pack(0xffffffd0) + U32.pack(0x124) + frame(b"Ourin CIL Test") + frame("続けますか？".encode())
        self.exchange(handshake(image) + frame(BOOT), END, b"managed dialog not permitted")
        header = handshake(image, 16 | 32)
        packet = header
        expected = END
        for choice in (6, 7, 0):
            packet += frame(BOOT) + U32.pack(choice)
            expected += prompt + frame(OK + str(choice).encode() + b"\r\n\r\n")
        self.exchange(packet + END, expected + END)
        self.exchange(header + frame(BOOT) + U32.pack(1), END + prompt, b"invalid native dialog choice")

    def test_managed_dialog_limits(self):
        image = self.images["Framework", "DIALOG"]
        header = handshake(image, 16 | 32)
        self.exchange(header + frame(b"oversize"), END, b"invalid managed dialog flags")
        self.exchange(header + frame(b"long:" + b"x" * 8192), END, b"dialog size limit")
        first = U32.pack(0xffffffd0) + U32.pack(0) + frame(b"") + frame(b"Test only")
        self.exchange(header + frame(b"twice") + U32.pack(1), END + first, b"dialog count limit")

    def check_prompt(self, variant, request, style, choice, caption="確認"):
        header = handshake(self.images["Framework", variant], 16 | 32)
        prompt = U32.pack(0xffffffd0) + U32.pack(style) + frame(caption.encode()) + frame("本文".encode())
        response = frame(OK + str(choice).encode() + b"\r\n\r\n")
        self.exchange(header + frame(request) + U32.pack(choice) + END, END + prompt + response + END)

    def test_wpf_overloads_and_default_positions(self):
        self.check_prompt("WPF", b"one", 0, 1, "")
        for request, style, choice in [(b"two", 0, 1), (b"three", 1, 2), (b"four", 0x34, 6),
                                       (b"yes", 0x23, 6), (b"second", 0x121, 2), (b"no", 0x124, 7),
                                       (BOOT, 0x223, 2), (BOOT, 0x223, 0)]:
            with self.subTest(request=request, choice=choice):
                self.check_prompt("WPF", request, style, choice)

    def test_visual_basic_optional_arguments_and_results(self):
        self.check_prompt("VB", b"one", 0, 1, "")
        for choice in (3, 4, 5, 0):
            self.check_prompt("VB", BOOT, 0x212, choice)

    def test_other_dialogs_permission_count_and_invalid_flags(self):
        for variant in ("WPF", "VB"):
            with self.subTest(variant=variant):
                image = self.images["Framework", variant]
                self.exchange(handshake(image) + frame(BOOT), END, b"managed dialog not permitted")
                header = handshake(image, 16 | 32)
                first = U32.pack(0xffffffd0) + END + frame(b"") + frame(b"first")
                self.exchange(header + frame(b"twice") + U32.pack(1), END + first, b"dialog count limit")
                for packet in (b"buttons", b"missing"):
                    self.exchange(header + frame(packet), END, b"invalid managed dialog flags")
                one = U32.pack(0xffffffd0) + END + frame(b"") + frame("本文".encode())
                self.exchange(header + frame(b"one") + U32.pack(7), END + one, b"invalid native dialog choice")

    def test_wpf_wrong_enum_and_unsupported_overload(self):
        header = handshake(self.images["Framework", "WPF"], 16 | 32)
        for packet in (b"wrong", b"six"):
            self.exchange(header + frame(packet), END, b"unsupported managed dialog overload")

    def test_visual_basic_rejects_host_flags_and_non_strings(self):
        header = handshake(self.images["Framework", "VB"], 16 | 32)
        self.exchange(header + frame(b"modal"), END, b"invalid managed dialog flags")
        for packet in (b"bytes", b"title"):
            self.exchange(header + frame(packet), END, b"invalid managed dialog text")

    def test_guest_pointer_length_ownership(self):
        reply = "SHIORI/3.0 200 OK\r\nValue: 仮想メモリ\r\n\r\n".encode()
        for compiler, header in self.compiled("POINTER"):
            with self.subTest(compiler=compiler):
                self.exchange(header + frame(BOOT) + frame(b"a\0b") + END,
                              END + frame(reply) + frame(b"a\0b") + END)
                self.exchange(header + frame(b"overrun") + END, END, b"invalid CLI reply length")
                self.exchange(header + frame(b"freed") + END, END, b"invalid CLI handle")
                self.exchange(header + frame(b"persist") + END, END, b"unsupported CLI static storage")

    def test_intptr_length_cell_cp932_and_per_request_scope(self):
        query = "EXECUTE SAORI/1.0\r\nArgument0: 伺か\r\n\r\n".encode("cp932")
        reply = "SAORI/1.0 200 OK\r\nCharset: Shift_JIS\r\nResult: 表ソ\r\n\r\n".encode("cp932")
        for compiler, header in self.compiled("LENGTH"):
            with self.subTest(compiler=compiler):
                self.exchange(header + frame(query) + frame(b"empty") + frame(b"a\0b") + END,
                              END + frame(reply) + frame(b"") + frame(b"a\0b") + END)

    def test_intptr_length_cell_is_not_a_memory_handle(self):
        for compiler, header in self.compiled("LENGTH"):
            for command, error in [
                (b"return", b"invalid CLI length pointer return"),
                (b"persist", b"unsupported CLI static storage"),
                (b"freed", b"invalid CLI handle"),
                *((cmd, b"invalid CLI reply length") for cmd in (b"negative", b"oversize", b"overrun")),
                *((cmd, b"unsupported managed library call") for cmd in
                  (b"free", b"copy", b"offset", b"read-packet", b"write-packet")),
            ]:
                with self.subTest(compiler=compiler, command=command):
                    self.exchange(header + frame(command) + END, END, error)

    def test_denied_calls_and_limits(self):
        for key, error in [
            ("WRONG", b"unsupported CLI request signature"), ("NATIVE", b"external interop"),
            ("EXTERNAL", b"unsupported managed library call"), ("ALLOCATE", b"unsupported CLI array"),
            ("LOOP", b"CLI instruction limit"), ("RECURSE", b"CLI recursion limit")
        ]:
            with self.subTest(variant=key):
                before_load = key in ("WRONG", "NATIVE")
                self.exchange(handshake(self.images["Framework", key]) + frame(b"PRIVATE-MARKER") + END,
                              b"" if before_load else END, error)
        self.exchange(handshake(self.images["Framework", "REJECT"]), U32.pack(8))

    def test_invalid_headers_and_frame_limits(self):
        image = self.images["Framework", "TEXT"]
        prefix = handshake(image)
        for flags in (17, 18, 20, 24, 49, 50, 52, 56, 80):
            self.exchange(handshake(image, flags), b"", b"bad handshake")
        self.exchange(prefix[:-1] + bytes([prefix[-1] ^ 1]), U32.pack(3))
        self.exchange(frame(b"ODL1\x10" + bytes(32) + b"x.dll") + U32.pack((32 << 20) + 1),
                      b"", b"frame too large")
        self.exchange(prefix + U32.pack((1 << 20) + 1), END, b"frame too large")
        self.exchange(prefix + frame(b"\xffPRIVATE-MARKER") + END, END, b"utf-8")

    def test_corrupt_metadata_and_truncated_image(self):
        image = self.images["Framework", "TEXT"]
        root = image.index(b"BSJB")
        for position in (0, 60, root, root+12, image.index(b"#Strings\0")-8, image.index(b"#Blob\0")-4):
            with self.subTest(offset=position):
                damaged = image[:position] + b"\xff" * 4 + image[position+4:]
                self.exchange(handshake(damaged) + END, b"", b"[Ourin DLL]")
        for size in (1, 60, 512, root+1):
            with self.subTest(size=size):
                self.exchange(handshake(image[:size]) + END, b"", b"[Ourin DLL]")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("helper", type=Path)
    parser.add_argument("--dotnet", action="store_true")
    options = parser.parse_args()
    ManagedTests.helper = options.helper.resolve(strict=True)
    ManagedTests.modern = options.dotnet
    unittest.main(argv=[parser.prog], verbosity=2)
