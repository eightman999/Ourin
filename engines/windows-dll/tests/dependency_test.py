"""Build and call only synthetic PE guests. Usage: python3 dependency_test.py HELPER."""
import argparse
from hashlib import sha256
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import unittest

ZERO = bytes(4)


def frame(data):
    return struct.pack("<I", len(data)) + data


def build(directory, bits):
    machine, target, arch = ("x86", "i686", "i386") if bits == 32 else ("x64", "x86_64", "i386:x86-64")
    directory.mkdir()
    tool = shutil.which("llvm-dlltool") or shutil.which(
        "llvm-dlltool", path="/opt/homebrew/opt/llvm/bin:/usr/local/opt/llvm/bin")
    if not tool:
        raise RuntimeError("llvm-dlltool is required to build the dependency fixtures")
    imports = "LoadLibraryA@4 LoadLibraryW@4 FreeLibrary@4 GetModuleHandleA@4 GetProcAddress@8 DisableThreadLibraryCalls@4".split()
    imports += ("LoadLibraryExA@12 LoadLibraryExW@12 GetModuleFileNameA@12 CreateFileA@28 "
                "ReadFile@20 CloseHandle@4 WideCharToMultiByte@32").split()
    if bits == 64:
        imports = [symbol.split("@")[0] for symbol in imports]
    (directory / "kernel32.def").write_text("LIBRARY kernel32.dll\nEXPORTS\n" + "\n".join(imports) + "\n")
    subprocess.run([tool, "-m", arch, "-k", "-d", "kernel32.def", "-l", "kernel32.lib"], cwd=directory, check=True)
    src = Path(__file__).resolve().with_name("dependency_fixture.c")
    (directory / "ordinal.def").write_text("LIBRARY ordinal.dll\nEXPORTS\nprobe @37 NONAME\nspare @39 NONAME\n")
    for name in ("peer", "reject", "fixed", "leaf", "bridge", "static", "dynamic", "denied",
                 "subfolder", "ordinal", "byordinal", "lateordinal", "exacttext"):
        macro = "PEER" if name == "fixed" else name.upper()
        subprocess.run(["clang", "-target", f"{target}-pc-windows-msvc", "-std=c11", "-ffreestanding",
                        "-nostdinc", "-fno-stack-protector", "-fno-builtin", "-Oz", "-Wall", "-Wextra",
                        "-Werror", "-D" + macro, "-c", src, "-o", name + ".obj"], cwd=directory, check=True)
        args = ["lld-link", "/dll", "/nodefaultlib", "/timestamp:0", "/machine:" + machine,
                "/base:0x18000000" if bits == 32 else "/base:0x180000000", "/out:" + name + ".dll", name + ".obj", "kernel32.lib"]
        if name in ("peer", "reject", "fixed", "leaf", "bridge", "ordinal"):
            args.append("/entry:DllMain")
        else:
            args.append("/noentry")
        if name == "fixed":
            args.append("/fixed")
        if name == "bridge":
            args.append("leaf.lib")
        if name == "static":
            args.append("peer.lib")
        if name == "ordinal":
            args.append("/def:ordinal.def")
        if name == "byordinal":
            args.append("ordinal.lib")
        subprocess.run(args, cwd=directory, check=True)
    return {file.stem: file.read_bytes() for file in directory.glob("*.dll")}


class Dependencies(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with tempfile.TemporaryDirectory() as directory:
            cls.pe = {i: build(Path(directory) / str(i), i) for i in (32, 64)}

    def run_guest(self, bits, name, items, success=True, corrupt=False, error=None):
        image = self.pe[bits][name]
        payload = frame(b"ODL1" + bytes([8 if items else 0]) + sha256(image).digest() + b"main.dll") + frame(image)
        for filename, data in items:
            payload += frame((bytes(32) if corrupt else sha256(data).digest()) + filename.encode()) + frame(data)
        if items:
            payload += ZERO
        result = subprocess.run([self.helper], input=payload + frame(b"?") + ZERO, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, 0 if success else 13, result.stderr)
        if error:
            self.assertIn(error, result.stderr)
        self.assertEqual(result.stdout, ZERO + frame(b"Y") + ZERO if success else b"", (bits, name, result.stderr))

    def test_static_and_dynamic(self):
        for bits, images in self.pe.items():
            for name in ("static", "dynamic"):
                with self.subTest(bits=bits, name=name):
                    self.run_guest(bits, name, [("PeEr.dll", images["peer"])])

    def test_transitive_dependency_order(self):
        for bits, images in self.pe.items():
            items = [("peer.dll", images["bridge"]), ("leaf.dll", images["leaf"])]
            for name in ("static", "dynamic"):
                self.run_guest(bits, name, items)
                self.run_guest(bits, name, items[::-1])
            self.run_guest(bits, "dynamic", items[:1], False)
            # A leaf with a self-reference is rejected before any entry point.
            cyclic = images["bridge"].replace(b"leaf.dll", b"peer.dll").replace(b"probe\0", b"leaf\0\0")
            self.run_guest(bits, "denied", [("peer.dll", cyclic)], False, error=b"cyclic DLL imports")

    def test_approved_relative_paths_are_read_only_and_not_searched(self):
        for bits, images in self.pe.items():
            self.run_guest(bits, "subfolder", [("sub/peer.dll", images["peer"])])
            self.run_guest(bits, "subfolder", [("sub/peer.dll", images["bridge"]), ("sub/leaf.dll", images["leaf"])])
            self.run_guest(bits, "denied", [("sub/peer.dll", images["peer"])])
            self.run_guest(bits, "static", [("sub/peer.dll", images["peer"])], False)
            self.run_guest(bits, "denied", [("sub/peer.dll", images["peer"]), ("PEER.dll", images["peer"])], False)

    def test_static_and_dynamic_ordinal_bindings(self):
        for bits, images in self.pe.items():
            for name in ("byordinal", "lateordinal"):
                self.run_guest(bits, name, [("ordinal.dll", images["ordinal"])])
            self.run_guest(bits, "byordinal", [("ordinal.dll", images["peer"])], False)
            self.run_guest(bits, "byordinal", [], False)

    def test_no_best_fit_characters(self):
        for bits in self.pe:
            self.run_guest(bits, "exacttext", [])

    def test_unapproved_and_rejected_attach(self):
        for bits, images in self.pe.items():
            self.run_guest(bits, "denied", [])
            self.run_guest(bits, "denied", [("other.dll", images["peer"])])
            self.run_guest(bits, "denied", [("peer.dll", images["reject"])])
            self.run_guest(bits, "static", [("peer.dll", images["reject"])], False)

    def test_invalid_manifests_or_dependencies(self):
        for bits, images in self.pe.items():
            peer = images["peer"]
            for name in ("../peer.dll", "main.dll", "kernel32.dll", "user32.dll", ".peer.dll",
                         "sub/USER32.dll", "sub/../peer.dll", "sub/main.dll", "sub//peer.dll",
                         "hidden./peer.dll", ".hidden/peer.dll", "/peer.dll", "sub\\peer.dll",
                         "foo..dll", "api-ms-test.dll", "C:\\peer.dll", "bad name.dll", "peer.txt"):
                with self.subTest(bits=bits, name=name):
                    self.run_guest(bits, "denied", [(name, peer)], False)
            self.run_guest(bits, "static", [("other.dll", peer)], False)
            self.run_guest(bits, "denied", [(f"dep{i}.dll", peer) for i in range(9)], False)
            self.run_guest(bits, "static", [("peer.dll", peer), ("PEER.dll", peer)], False)
            self.run_guest(bits, "static", [("peer.dll", self.pe[64 if bits == 32 else 32]["peer"])], False)
            self.run_guest(bits, "static", [("peer.dll", images["fixed"])], False)
            self.run_guest(bits, "static", [("peer.dll", images["static"])], False)
            self.run_guest(bits, "static", [("peer.dll", peer)], False, corrupt=True)
            # The isolated .reloc block must never refer outside the DLL.
            location = peer.index(b".reloc\0\0")
            start = struct.unpack_from("<I", peer, location + 20)[0]
            for field, replacement in ((0, 0xfffff000), (4, 6), (4, 0xffffffff)):
                damaged = bytearray(peer)
                struct.pack_into("<I", damaged, start + field, replacement)
                self.run_guest(bits, "denied", [("peer.dll", damaged)], False, error=b"relocation")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("helper", type=Path)
    Dependencies.helper = parser.parse_args().helper.resolve(strict=True)
    unittest.main(argv=[parser.prog], verbosity=2)
