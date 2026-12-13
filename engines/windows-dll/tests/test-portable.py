"""Manifest checks. These never run Wine, an emulator, or a DLL."""
import hashlib
import itertools
import json
import os
import stat
import struct
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "manifest.py"


def pe_fixture(bits=32, clr=None):
    """Synthetic structural headers only. No code, exports or actual assembly."""
    image = bytearray(1024)
    image[:2] = b"MZ"
    struct.pack_into("<I", image, 60, 128)
    machine, magic, optional = (0x14c, 0x10b, 224) if bits == 32 else (0x8664, 0x20b, 240)
    struct.pack_into("<4sHH12xHHH", image, 128, b"PE", machine, 1, optional, 0x2002, magic)
    table = 152 + optional
    dirs = table - 128
    struct.pack_into("<I", image, dirs - 4, 16)
    struct.pack_into("<8sIIII12xI", image, table, b".text", 512, 4096, 512, 512, 0x60000020)
    if clr is not None:
        struct.pack_into("<II", image, dirs + 14 * 8, 4096, 72)
        struct.pack_into("<I4xIII", image, 512, 72, 4096 + 72, 64, clr)
        image[584:588] = b"BSJB"
    return image


def plugin_fixture(bits=32, exports=("request", "unload")):
    """Structural export table with inert targets in the synthetic .text section."""
    image = pe_fixture(bits)
    directory = 152 + (96 if bits == 32 else 112)
    struct.pack_into("<II", image, directory, 0x1000, 0x100)
    struct.pack_into("<7I", image, 0x200 + 12, 0x1030, 1, len(exports), len(exports), 0x1040, 0x1060, 0x1080)
    image[0x230:0x239] = b"test.dll\0"
    pos = 0x290
    for i, name in enumerate(sorted(exports)):
        struct.pack_into("<I", image, 0x240 + 4 * i, 0x1180 + i)
        struct.pack_into("<I", image, 0x260 + 4 * i, 0x1000 + pos - 0x200)
        struct.pack_into("<H", image, 0x280 + 2 * i, i)
        encoded = name.encode("ascii") + b"\0"
        image[pos:pos + len(encoded)] = encoded
        pos += len(encoded)
    return image


class ManifestTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="ourin-manifest-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.dll = self.root / "テスト.DLL"
        self.dll.write_bytes(b"manifest hashing test")
        # Only path and executable checks are needed for the legacy format.
        for filename in ("system.reg", "ourin-dll32.exe", "ourin-dll64.exe"):
            (self.root / filename).touch()
        self.wine_options = [("--wine", sys.executable), ("--prefix", self.root), ("--helpers", self.root)]

    def manifest(self, *args, valid=True):
        result = subprocess.run([sys.executable, SCRIPT, *args], capture_output=True, text=True)
        if valid:
            self.assertEqual(result.returncode, 0, result.stderr)
            return json.loads(result.stdout)
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertEqual(result.stdout, "")

    def test_default_and_explicit_emulator(self):
        options = ("--prefer-shiori", self.dll, "--plugin", self.dll)
        default = self.manifest(*options)
        self.assertEqual(default, self.manifest("--emulator", *options))
        record = dict(path=str(self.dll), sha256=hashlib.sha256(self.dll.read_bytes()).hexdigest())
        self.assertEqual(default, dict(backend="emulator", modules=[
            dict(record, role="plugin"), dict(record, role="shiori", preferWindows=True)
        ]))

    def test_legacy_requires_all_options_and_rejects_mixed_modes(self):
        for mask in itertools.product([False, True], repeat=3):
            options = [s for pair, include in zip(self.wine_options, mask) if include for s in pair]
            if options:
                self.manifest("--emulator", *options, "--shiori", self.dll, valid=False)
                result = self.manifest(*options, "--shiori", self.dll, valid=all(mask))
                if all(mask):
                    self.assertEqual(set(result), {"wine", "helpers", "prefix", "modules"})
                    self.assertEqual(result["wine"], str(Path(sys.executable).resolve()))

    def test_rejects_duplicate_links_and_implicit_selection(self):
        alias = self.root / "other.dll"
        alias.symlink_to(self.dll)
        self.manifest("--shiori", self.dll, "--prefer-shiori", self.dll, valid=False)
        self.manifest("--saori", alias, valid=False)
        self.manifest("--emulator", valid=False)

    def test_explicit_dependencies_dialogs_and_managed_are_per_module(self):
        self.dll.write_bytes(pe_fixture(64))
        deps = [self.root / "peer.DLL", self.root / "peer-2.lib.dll"]
        for index, file in enumerate(deps):
            file.write_bytes(pe_fixture(64) + bytes([index]))
        managed = self.root / "other.dll"
        managed.write_bytes(pe_fixture(clr=1))
        plain = self.root / "plain.dll"
        plain.write_bytes(b"uninspected")
        result = self.manifest("--managed", managed, "--dependency", self.dll, deps[0].name,
                               "--allow-dialog", self.dll, "--dependency", self.dll, deps[1],
                               "--plugin", self.dll, "--prefer-shiori", managed, "--saori", plain)
        items = {entry["role"]: entry for entry in result["modules"]}
        self.assertEqual(items["plugin"], dict(role="plugin", path=str(self.dll), allowGUI=True,
            sha256=hashlib.sha256(self.dll.read_bytes()).hexdigest(), dependencies=[
                dict(path=file.name, sha256=hashlib.sha256(file.read_bytes()).hexdigest()) for file in deps]))
        self.assertEqual(items["shiori"], dict(role="shiori", path=str(managed), managed=True,
            preferWindows=True, sha256=hashlib.sha256(managed.read_bytes()).hexdigest()))
        self.assertEqual(set(items["saori"]), {"role", "path", "sha256"})

    def test_new_options_require_one_declared_owner_and_emulator(self):
        other = self.root / "other.dll"
        other.write_bytes(pe_fixture())
        peer = self.root / "peer.dll"
        peer.write_bytes(pe_fixture())
        wine = list(itertools.chain.from_iterable(self.wine_options))
        for option in (("--managed", self.dll), ("--allow-dialog", self.dll), ("--dependency", self.dll, peer)):
            self.dll.write_bytes(pe_fixture(clr=1 if option[0] == "--managed" else None))
            primary = ("--saori", self.dll)
            self.manifest(*primary, *option)
            for roles in [(), ("--plugin", other), (*primary, "--shiori", self.dll),
                          (*primary, *option), (*primary, *wine)]:
                with self.subTest(option=option, roles=roles):
                    self.manifest(*roles, *option, valid=False)

    def test_dependency_names_links_and_collisions(self):
        directory = self.root / "module"
        directory.mkdir()
        dll = directory / "main.dll"
        dll.write_bytes(pe_fixture())
        peer = directory / "peer.dll"
        peer.write_bytes(pe_fixture())
        outside = self.root / peer.name
        outside.write_bytes(pe_fixture())
        (directory / "link.dll").symlink_to(peer)
        (directory / "sub").mkdir()
        (directory / "sub" / peer.name).write_bytes(pe_fixture())
        (directory / "sub" / "kernel32.dll").write_bytes(pe_fixture())
        (directory / "linkdir").symlink_to(directory / "sub")
        (self.root / "alias").symlink_to(directory)
        os.link(dll, directory / "hard.dll")
        os.mkfifo(directory / "pipe.dll")
        options = ("--plugin", dll, "--dependency", dll)
        for raw in ["MAIN.DLL", "kernel32.dll", "api-ms-other.dll", "ext-ms-custom.dll",
                    "space name.dll", "文字.dll", "a..b.dll", ".hidden.dll", "a" * 125 + ".dll"]:
            (directory / raw).write_bytes(pe_fixture())
            self.manifest(*options, raw, valid=False)
        for raw in ["sub/peer.dll", directory / "sub" / peer.name]:
            entry = self.manifest(*options, raw)["modules"][0]
            self.assertEqual(entry["dependencies"], [dict(path="sub/peer.dll",
                             sha256=hashlib.sha256(pe_fixture()).hexdigest())])
        self.manifest(*options, peer, "--dependency", dll, "sub/peer.dll", valid=False)
        for raw in [outside, "./peer.dll", "../peer.dll", "sub//peer.dll", "sub/../peer.dll",
                    "sub/kernel32.dll", "sub/./peer.dll", "linkdir/peer.dll",
                    f"{directory}//peer.dll", f"{directory}/./peer.dll", "pipe.dll", "hard.dll",
                    "link.dll", self.root / "alias" / "peer.dll"]:
            with self.subTest(name=raw):
                self.manifest(*options, raw, valid=False)
        linked = self.root / "alias" / "main.dll"
        self.manifest("--plugin", linked, "--dependency", dll, peer, valid=False)
        self.manifest("--plugin", dll, "--allow-dialog", linked, valid=False)
        self.manifest(*options, peer, "--dependency", dll, "PEER.dll", valid=False)

    def test_native_and_managed_images_are_checked(self):
        self.dll.write_bytes(pe_fixture())
        other = self.root / "other.dll"
        for image in (pe_fixture(64), pe_fixture(clr=1), pe_fixture()[:200], b"not PE"):
            other.write_bytes(image)
            self.manifest("--plugin", self.dll, "--dependency", self.dll, other, valid=False)
        for flags in (None, 0, 0x11):
            other.write_bytes(pe_fixture(clr=flags))
            self.manifest("--plugin", other, "--managed", other, valid=False)
        for index in (512, 520, 552, 584):
            image = pe_fixture(clr=1)
            image[index] ^= 1
            other.write_bytes(image)
            self.manifest("--plugin", other, "--managed", other, valid=False)
        for index, value in [(132, 0xaa64), (150, 2), (152, 0x20b), (248 + 9*8, 1),
                             (248 + 13*8, 1), (376 + 36, 0xa0000000)]:
            image = pe_fixture()
            struct.pack_into("<H" if index <= 152 else "<I", image, index, value)
            other.write_bytes(image)
            self.manifest("--plugin", other, "--allow-dialog", other, valid=False)

    def test_delay_imports_accept_only_unbound_rva_tables(self):
        for bits in (32, 64):
            directory = 152 + (96 if bits == 32 else 112)
            image = pe_fixture(bits)
            image.extend(bytes(1024))
            image[134] = 3
            struct.pack_into("<I", image, 152 + 56, 0x4000)
            struct.pack_into("<I", image, 152 + (28 if bits == 32 else 24), 0x100000)
            for index, (name, flags) in enumerate(((b".rdata", 0x40000040), (b".data", 0xc0000040),
                                                   (b".text", 0x60000020))):
                struct.pack_into("<8sIIII12xI", image, directory + 128 + index * 40,
                                 name, 512, 4096 * (index + 1), 512, 512 * (index + 1), flags)
            struct.pack_into("<II", image, directory + 13 * 8, 0x1000, 64)
            struct.pack_into("<8I", image, 512, 1, 0x1040, 0x2000, 0x2010, 0x1080, 0, 0, 0)
            image[576:585] = b"peer.dll\0"
            fmt = "<III" if bits == 32 else "<QQQ"
            struct.pack_into(fmt, image, 640, 0x10b0, (1 << (bits - 1)) | 7, 0)
            struct.pack_into(fmt, image, 1040, 0x103000, 0x103020, 0)
            image[690:694] = b"say\0"
            struct.pack_into("<II", image, directory + 8, 0x1100, 40)
            struct.pack_into("<5I", image, 768, 0x1140, 0, 0, 0x1040, 0x2040)
            struct.pack_into(fmt, image, 832, 0x10b0, 0, 0)
            self.dll.write_bytes(image)
            options = ("--plugin", self.dll, "--allow-dialog", self.dll)
            self.manifest(*options)
            for where, value in ((directory + 13 * 8 + 4, 63), (512, 0), (516, 0), (520, 0x3000),
                                 (524, 0x11ff), (528, 0x11ff), (532, 1), (536, 1), (540, 1),
                                 (544, 1), (1024, 1), (640, 0), (640, 0x1ffe),
                                 (directory + 128 + 36, 0xc0000040), (576, 0x20202020),
                                 (520, 0x2010), (520, 0x2001), (524, 0x2011), (528, 0x1081),
                                 (784, 0x2010), (784, 0x2000), (1040, 0x102000), (1040 + bits // 4, 1)):
                invalid = bytearray(image)
                struct.pack_into("<I", invalid, where, value)
                self.dll.write_bytes(invalid)
                self.manifest(*options, valid=False)
            struct.pack_into("<II", image, directory + 14 * 8, 0x1100, 72)
            self.dll.write_bytes(image)
            self.manifest(*options, valid=False)

    def test_static_tls_native_headers_and_limits(self):
        peer = self.root / "peer.dll"
        options = ("--plugin", self.dll, "--dependency", self.dll, peer)
        for bits in (32, 64):
            width = bits // 8
            fmt = "I" if bits == 32 else "Q"
            base = 0x18000000 if bits == 32 else 0x180000000
            dirs = 152 + (96 if bits == 32 else 112)
            tls = dirs + 9 * 8
            image = pe_fixture(bits)
            struct.pack_into("<" + fmt, image, 152 + (28 if bits == 32 else 24), base)
            struct.pack_into("<I", image, 152 + 56, 0x2000)
            struct.pack_into("<I", image, dirs + 128 + 36, 0xc0000040)
            struct.pack_into("<II", image, tls, 0x1100, width * 4 + 8)
            struct.pack_into("<" + fmt * 4 + "II", image, 0x300, base + 0x1180, base + 0x1184,
                             base + 0x1190, base + 0x11a0, 1024 * 1024 - 4, 0)
            self.dll.write_bytes(image)
            peer.write_bytes(image)
            self.manifest(*options)
            for offset, value in [(tls, 0), (tls, 0x11fc), (tls + 4, 40 if bits == 32 else 24),
                                  (152 + 56, 0xffffffff), (152 + 56, 0x1190),
                                  (0x300 + width, 1), (0x300 + width * 2, 0),
                                  (0x300 + width * 3, 0xffffffff), (0x300 + width * 4, 1024 * 1024 - 3),
                                  (0x304 + width * 4, 0xf00000), (dirs + 128 + 36, 0x40000040)]:
                with self.subTest(bits=bits, offset=offset, value=value):
                    bad = bytearray(image)
                    struct.pack_into("<I", bad, offset, value)
                    peer.write_bytes(bad)
                    self.manifest(*options, valid=False)
                    peer.write_bytes(image)
                    self.dll.write_bytes(bad)
                    self.manifest(*options, valid=False)
                    self.dll.write_bytes(image)
            managed = pe_fixture(bits, clr=1)
            managed[tls:tls+8] = image[tls:tls+8]
            managed[152+24:152+32] = image[152+24:152+32]
            managed[152+56:152+60] = image[152+56:152+60]
            managed[dirs+128+36:dirs+128+40] = image[dirs+128+36:dirs+128+40]
            managed[0x300:] = image[0x300:]
            self.dll.write_bytes(managed)
            self.manifest("--plugin", self.dll, "--managed", self.dll, valid=False)

    def test_managed_excludes_native_options_and_limits_size(self):
        dll = self.root / "yaya.dll"
        dll.write_bytes(pe_fixture(64, clr=1))
        self.dll.write_bytes(pe_fixture(64))
        (self.root / "input.dic").touch()
        args = ("--shiori", dll, "--managed", dll)
        for option in [("--allow-dialog", dll), ("--dependency", dll, self.dll),
                       ("--resource", dll, "input.dic"), ("--private-saves", dll, "--resource", dll, "input.dic")]:
            self.manifest(*args, *option, valid=False)
        self.manifest("--shiori", dll, "--allow-dialog", dll, valid=False)
        os.truncate(dll, 32 * 1024 * 1024 + 1)
        self.manifest(*args, valid=False)

    def test_managed_dependency_has_separate_consent_and_pinned_hash(self):
        self.dll.write_bytes(pe_fixture(64, clr=1))
        peer = self.root / "Helper.dll"
        peer.write_bytes(pe_fixture(64, clr=1) + b"companion")
        primary = ("--plugin", self.dll)
        args = (*primary, "--managed", self.dll)
        permission = ("--managed-dependency", self.dll, peer)
        entry = self.manifest(*args, *permission)["modules"][0]
        self.assertTrue(entry["managed"] and entry["allowManagedDependencies"])
        self.assertNotIn("allowManagedDialog", entry)
        self.assertNotIn("allowManagedDependencies", self.manifest(*args)["modules"][0])
        self.assertEqual(entry["dependencies"], [dict(path=peer.name,
                         sha256=hashlib.sha256(peer.read_bytes()).hexdigest())])
        dialog = self.manifest(*args, *permission, "--allow-managed-dialog", self.dll)["modules"][0]
        self.assertEqual(dialog, dict(entry, allowManagedDialog=True))
        self.manifest(*primary, *permission, valid=False)
        self.manifest(*args, "--dependency", self.dll, peer, valid=False)
        self.manifest(*args, *permission, *permission, valid=False)
        self.manifest(*args, *permission, "--dependency", self.dll, peer, valid=False)
        self.manifest(*args, *permission, *itertools.chain.from_iterable(self.wine_options), valid=False)
        for name in ("System.Core.dll", "mscorlib.dll", "Microsoft.CSharp.dll"):
            reserved = self.root / name
            reserved.write_bytes(peer.read_bytes())
            self.manifest(*args, "--managed-dependency", self.dll, reserved, valid=False)
        for invalid in (pe_fixture(32, clr=1), pe_fixture(64), b"invalid"):
            peer.write_bytes(invalid)
            self.manifest(*args, *permission, valid=False)

    def test_managed_dialog_requires_its_own_explicit_permission(self):
        dll = self.root / "managed.dll"
        dll.write_bytes(pe_fixture(clr=1))
        self.dll.write_bytes(pe_fixture())
        args = ("--plugin", dll, "--managed", dll)
        dialog = ("--allow-managed-dialog", dll)
        entry = self.manifest(*args, *dialog)["modules"][0]
        self.assertTrue(entry["managed"] and entry["allowManagedDialog"])
        self.assertNotIn("allowGUI", entry)
        self.assertNotIn("allowManagedDialog", self.manifest(*args)["modules"][0])
        self.manifest("--plugin", self.dll, "--allow-managed-dialog", self.dll, valid=False)
        self.manifest(*args, *dialog, *dialog, valid=False)
        self.manifest(*args, *dialog, "--allow-dialog", dll, valid=False)
        self.manifest(*args, *dialog, "--dependency", dll, self.dll, valid=False)
        self.manifest(*args, *dialog, *itertools.chain.from_iterable(self.wine_options), valid=False)

    def test_dependency_count_and_total_size_limits(self):
        self.dll.write_bytes(pe_fixture())
        args = ["--shiori", self.dll]
        for i in range(9):
            peer = self.root / f"{i}.dll"
            peer.write_bytes(pe_fixture())
            args.extend(["--dependency", self.dll, peer])
        self.manifest(*args[:-3])
        self.manifest(*args, valid=False)
        for i in range(2):
            os.truncate(self.root / f"{i}.dll", 32 * 1024 * 1024)
        self.manifest(*args[:8])
        self.manifest(*args[:11], valid=False)
        os.truncate(self.root / "0.dll", 32 * 1024 * 1024 + 1)
        self.manifest(*args[:5], valid=False)

    def test_plugin_database_is_virtual_optional_and_per_plugin(self):
        other = self.root / "second.dll"
        other.write_bytes(plugin_fixture(64))
        self.dll.write_bytes(plugin_fixture())
        (self.root / "input.ini").touch()
        options = ("--plugin", self.dll, "--plugin", other, "--allow-dialog", self.dll,
                   "--resource", self.dll, "input.ini")
        baseline = self.manifest(*options)
        self.assertTrue(all("pluginDatabase" not in m for m in baseline["modules"]))
        args = ("--plugin-database", self.dll, "mailBox.dB")
        selected = self.manifest(*args, "--emulator", *options)
        self.assertEqual(selected["modules"][0].pop("pluginDatabase"), "mailbox.db")
        self.assertEqual(selected, baseline)
        self.assertFalse((self.root / "mailbox.db").exists())
        for name in ("0.db", "A_9-.DB", "Z" * 64 + ".Db", "mailBox.db"):
            with self.subTest(name=name):
                result = self.manifest(*options, *args, "--plugin-database", other, name)
                self.assertEqual([m["pluginDatabase"] for m in result["modules"]], ["mailbox.db", name.lower()])

    def test_plugin_database_requires_one_native_emulator_plugin(self):
        self.dll.write_bytes(plugin_fixture())
        other = self.root / "other.dll"
        other.write_bytes(plugin_fixture())
        request = ("--plugin-database", self.dll, "test.db")
        plugin = ("--plugin", self.dll)
        for args in [(), ("--plugin", other), ("--shiori", self.dll), ("--prefer-shiori", self.dll),
                     ("--saori", self.dll), (*plugin, "--saori", self.dll), (*plugin, *plugin),
                     (*plugin, *request), (*plugin, "--plugin-database", self.dll, "other.db"),
                     (*plugin, "--private-saves", self.dll), (*plugin, "--dependency", self.dll, other),
                     (*plugin, *itertools.chain.from_iterable(self.wine_options))]:
            with self.subTest(args=args):
                self.manifest(*args, *request, valid=False)
        special = self.root / "ShArEd_VaLuE.DlL"
        special.write_bytes(plugin_fixture())
        self.manifest("--plugin", special, "--plugin-database", special, "test.db", valid=False)
        (self.root / "alias").symlink_to(self.root)
        linked = self.root / "alias" / self.dll.name
        self.manifest("--plugin", linked, *request, valid=False)
        self.manifest(*plugin, "--plugin-database", linked, "test.db", valid=False)
        self.dll.write_bytes(pe_fixture(clr=1))
        self.manifest(*plugin, *request, "--managed", self.dll, valid=False)
        self.manifest(*plugin, *request, valid=False)
        self.dll.write_bytes(b"not a native module")
        self.manifest(*plugin, *request, valid=False)

    def test_plugin_database_requires_matching_unload(self):
        args = ("--plugin", self.dll)
        multi = ("multi_request", "multi_load", "multi_unload")
        for bits in (32, 64):
            for exports, valid in [
                (("request", "unload"), True), (multi, True),
                (("multi_request", "multi_loadu", "multi_unload"), True),
                (("request", "unload", *multi), True), (("request", *multi), False),
                (("request",), False), (("request", "Unload"), False), (("unload",), False),
                (("multi_request", "multi_unload"), False), (("multi_request", "multi_load", "unload"), False),
                (("multi_load", "multi_unload"), False), (("request", "unload", "unload"), False),
            ]:
                with self.subTest(bits=bits, exports=exports):
                    self.dll.write_bytes(plugin_fixture(bits, exports))
                    self.manifest(*args, "--allow-dialog", self.dll)
                    self.manifest(*args, "--plugin-database", self.dll, "mail.db", valid=valid)

    def test_plugin_database_checks_export_array_bounds_and_targets(self):
        args = ("--plugin", self.dll, "--plugin-database", self.dll, "mail.db")
        self.dll.write_bytes(pe_fixture())
        self.manifest(*args, valid=False)
        for offset, value in [(248, 0), (252, 39), (252, 0xffffffff),
                              (0x214, 4097), (0x218, 4097), (0x21c, 0x11fc),
                              (0x220, 0x11fc), (0x224, 0x11fe), (0x280, 2),
                              (0x260, 0xfffffff0), (0x240, 0), (0x244, 0x1030),
                              (0x244, 0x1200), (376 + 36, 0x40000040)]:
            with self.subTest(offset=offset, value=value):
                image = plugin_fixture()
                struct.pack_into("<I", image, offset, value)
                self.dll.write_bytes(image)
                self.manifest(*args, valid=False)
        image = plugin_fixture()
        image[0x290:] = b"x" * (len(image) - 0x290)
        self.dll.write_bytes(image)
        self.manifest(*args, valid=False)

    def test_plugin_database_rejects_paths_and_ambiguous_names(self):
        self.dll.write_bytes(plugin_fixture())
        for name in ("", ".db", "_a.db", "-a.db", "a.b.db", "a.db-wal", "a.db ", "a.db\n",
                     "a" * 65 + ".db", "a.sqlite", "K.db", "あ.db", "a b.db", "a:b.db", "../a.db",
                     "dir/a.db", "dir\\a.db", self.root / "a.db"):
            with self.subTest(name=name):
                self.manifest("--plugin", self.dll, "--plugin-database", self.dll, name, valid=False)

    def test_plugin_database_reserves_only_its_own_root_names(self):
        self.dll.write_bytes(plugin_fixture())
        args = ("--plugin", self.dll, "--resource", self.dll)
        opt = ("--plugin-database", self.dll, "mailBox.db")
        for suffix in ("", "-Journal", "-WAL", "-sHM", "-copy"):
            path = Path("MaIlBOX.DB" + suffix) / "data.ini"
            for nested in (False, True):
                resource = Path("sub") / path if nested else path
                file = self.root / resource
                file.parent.mkdir(parents=True)
                file.touch()
                with self.subTest(resource=resource):
                    self.manifest(*args, resource)
                    self.manifest(*args, resource, *opt, valid=nested or suffix == "-copy")

    def test_private_saves_require_selected_load_and_unload(self):
        dll = self.root / "yaya.dll"
        (self.root / "input.dic").touch()
        args = ("--shiori", dll, "--resource", dll, "input.dic")
        multi = ("multi_request", "multi_loadu", "multi_unload")
        for bits in (32, 64):
            for exports, valid in [
                (("request",), False), (("request", "load"), False),
                (("request", "unload"), False), (("request", "load", *multi), False),
                (("request", "loadu", "unload"), True), (multi, True),
                (("multi_request", "multi_load", "unload"), False),
            ]:
                with self.subTest(bits=bits, exports=exports):
                    dll.write_bytes(plugin_fixture(bits, exports))
                    self.manifest(*args)
                    self.manifest(*args, "--private-saves", dll, valid=valid)

    def test_private_saves_are_per_shiori_and_require_explicit_opt_in(self):
        options = ["--plugin", self.dll]
        (self.root / "input.dic").touch()
        selected = []
        for name in ("YAYA.DLL", "Aya.Dll", "aya5.dll", "satori.dll", "Satoriya.dll"):
            dll = self.root / name
            dll.write_bytes(plugin_fixture(exports=("load", "request", "unload")))
            role = "--prefer-shiori" if name == "YAYA.DLL" else "--shiori"
            options.extend([role, dll, "--resource", dll, "input.dic"])
            selected.extend(["--private-saves", dll])
        old = self.manifest(*options)
        self.assertTrue(all("privateSaves" not in entry for entry in old["modules"]))
        result = self.manifest(*selected, "--emulator", *options)
        for entry in result["modules"]:
            if entry["role"] == "shiori":
                self.assertIs(entry.pop("privateSaves"), True)
        self.assertEqual(result, old)
        one = self.manifest(*options, *selected[:2])
        self.assertEqual([Path(m["path"]).name for m in one["modules"] if "privateSaves" in m], ["YAYA.DLL"])

    def test_private_saves_require_one_supported_shiori_with_its_own_dictionary(self):
        dll = self.root / "yaya.dll"
        dll.write_bytes(plugin_fixture(exports=("load", "request", "unload")))
        (self.root / "input.dic").touch()
        opt = ("--private-saves", dll)
        resource = ("--resource", dll, "input.dic")
        valid = ("--shiori", dll, *resource)
        other = self.root / "other/YAYA.DLL"
        other.parent.mkdir()
        other.write_bytes(plugin_fixture(64, ("loadu", "request", "unload")))
        for args in [(), ("--shiori", self.dll), ("--shiori", dll), ("--plugin", dll, *resource),
                     ("--saori", dll, *resource), (*valid, "--plugin", dll), (*valid, *opt),
                     ("--shiori", dll, "--plugin", self.dll,
                      "--resource", self.dll, "input.dic"), (*valid, *itertools.chain.from_iterable(self.wine_options))]:
            with self.subTest(args=args):
                self.manifest(*args, *opt, valid=False)
        self.manifest("--shiori", self.dll, "--resource", self.dll, "input.dic",
                      "--private-saves", self.dll, valid=False)
        # Separate ghosts routinely ship different engines with the same basename.
        (other.parent / "input.dic").write_text("second dictionary")
        result = self.manifest(*valid, *opt, "--prefer-shiori", other, "--resource", other, "input.dic",
                               "--private-saves", other)
        self.assertEqual({x["path"] for x in result["modules"] if x["privateSaves"]}, {str(dll), str(other)})

    def test_private_saves_reject_linked_and_noncanonical_module_paths(self):
        dll = self.root / "yaya.dll"
        dll.write_bytes(plugin_fixture(exports=("load", "request", "unload")))
        (self.root / "input.dic").touch()
        (self.root / "sub").mkdir()
        (self.root / "alias").symlink_to(self.root)
        (self.root / "aya.dll").symlink_to(dll)
        for alias in ("alias/yaya.dll", "aya.dll", "./yaya.dll", "sub/../yaya.dll", "/yaya.dll", "yaya.dll/"):
            path = f"{self.root}/{alias}"
            for index in range(3):
                with self.subTest(alias=alias, index=index):
                    paths = [dll] * 3
                    paths[index] = path
                    self.manifest("--shiori", paths[0], "--private-saves", paths[1],
                                  "--resource", paths[2], "input.dic", valid=False)

    def test_private_saves_reserve_only_root_files_of_the_selected_family(self):
        folder = self.root / "nested"
        folder.mkdir()
        for module, reserved, allowed in [
            ("Aya5.dll", ["YAYA_variable.CFG", "aya_variable.cfg", "aya5_variable.cfg",
                          "yaya_variable.cfg.ays", "aya_variable.cfg.ays", "aya5_variable.cfg.ays"], "satori_savedata.txt"),
            ("Satoriya.dll", ["SATORI_savedata.TXT", "satori_savebackup.txt", "satori_savedata.sat",
                              "satori_savedata.tmp", "satori_savebackup.sat"], "aya_variable.cfg")
        ]:
            dll = self.root / module
            dll.write_bytes(plugin_fixture(exports=("load", "request", "unload")))
            options = ("--prefer-shiori", dll, "--resource", dll)
            for name in reserved:
                with self.subTest(file=name):
                    (self.root / name).touch()
                    self.manifest(*options, name, "--private-saves", dll, valid=False)
            (folder / reserved[0]).touch()
            (self.root / allowed).touch()
            self.manifest(*options, reserved[0])
            self.manifest(*options, allowed, "--resource", dll, folder / reserved[0], "--private-saves", dll)

    def test_resources_are_explicit_relative_and_per_module(self):
        folder = self.root / "辞書"
        folder.mkdir()
        data = folder / "input.DiC"
        data.write_bytes(b"read")
        (folder / "neighbor.txt").touch()
        empty = self.root / "empty.KIS"
        empty.touch()
        library = folder / "library.AYM"
        library.write_bytes(b"script")
        (folder / "unselected.aym").touch()
        plugin = self.root / "main.UkA"
        plugin.write_bytes(b"OnMenuExec")
        (folder / "unselected.uka").touch()
        other = self.root / "other.dll"
        other.write_bytes(b"other")
        for role in ("--shiori", "--prefer-shiori", "--saori", "--plugin"):
            with self.subTest(role=role):
                manifest = self.manifest("--resource", self.dll, data, role, self.dll, "--plugin", other,
                                         "--resource", self.dll, empty.name, "--resource", self.dll, library,
                                         "--resource", self.dll, plugin)
                attached = {m["path"]: m for m in manifest["modules"]}
                self.assertNotIn("resources", attached[str(other)])
                self.assertEqual(attached[str(self.dll)]["resources"], [
                    dict(path="辞書/input.DiC", sha256=hashlib.sha256(b"read").hexdigest()),
                    dict(path=empty.name, sha256=hashlib.sha256(b"").hexdigest()),
                    dict(path="辞書/library.AYM", sha256=hashlib.sha256(b"script").hexdigest()),
                    dict(path="main.UkA", sha256=hashlib.sha256(b"OnMenuExec").hexdigest()),
                ])

    def test_resource_must_have_one_authorized_owner_and_no_wine(self):
        cfg = self.root / "test.cfg"
        cfg.touch()
        other = self.root / "other.dll"
        other.write_bytes(b"other")
        for args in [("--plugin", other), ("--plugin", self.dll, "--shiori", self.dll),
                     ("--saori", self.dll, *itertools.chain.from_iterable(self.wine_options))]:
            self.manifest(*args, "--resource", self.dll, cfg, valid=False)
        self.manifest("--shiori", self.dll, "--resource", self.dll, cfg,
                      "--resource", self.dll, "TEST.CFG", valid=False)

    def test_rejects_unsafe_spelling_even_when_file_exists(self):
        (self.root / "sub").mkdir()
        (self.root / "input.txt").touch()
        for unsafe in ("", "./input.txt", "sub/../input.txt", "sub//input.txt", ".hidden/file.txt",
                       ".file.txt", "bad:dir/file.txt", "bad./file.txt", "bad /file.txt", "bad\tfile.txt",
                       "bad\x7ffile.txt", "bad\u200bfile.txt", "bad\\file.txt", "bad.dll", "bad.exe",
                       "bad.Kis", "bad.ini.", "bad.ini "):
            with self.subTest(unsafe=unsafe):
                if unsafe:
                    file = self.root / unsafe
                    file.parent.mkdir(parents=True, exist_ok=True)
                    file.touch()
                self.manifest("--shiori", self.dll, "--resource", self.dll, unsafe, valid=False)

    def test_rejects_escape_links_and_nonfiles(self):
        folder = self.root / "module"
        folder.mkdir()
        module = folder / "test.dll"
        module.write_bytes(b"module")
        outside = self.root / "outside.txt"
        outside.touch()
        local = folder / "local.ini"
        local.touch()
        (folder / "link.txt").symlink_to(local)
        (folder / "alias").symlink_to(folder)
        (folder / "folder.dic").mkdir()
        os.mkfifo(folder / "pipe.kis")
        for unsafe in (outside, "../outside.txt", "link.txt", "alias/local.ini", "folder.dic", "pipe.kis"):
            with self.subTest(unsafe=unsafe):
                self.manifest("--shiori", module, "--resource", module, unsafe, valid=False)
        linked = folder / "alias/test.dll"
        self.manifest("--shiori", linked, "--resource", module, local, valid=False)
        self.manifest("--shiori", module, "--resource", linked, local, valid=False)

    def test_resource_name_limit_is_utf8_bytes(self):
        for extra in ("", "x"):
            # 3 * (160 + slash) + 8 three-byte characters + 'a.ini' = 512 bytes.
            path = Path(*["z" * 160] * 3, "栞" * 8 + extra + "a.ini")
            file = self.root / path
            file.parent.mkdir(parents=True, exist_ok=True)
            file.touch()
            self.manifest("--shiori", self.dll, "--resource", self.dll, path, valid=not extra)

    @unittest.skipUnless(hasattr(os, "chflags") and hasattr(stat, "UF_HIDDEN"), "macOS hidden flag")
    def test_hidden_file_and_directory_are_not_resources(self):
        folder = self.root / "dictionary"
        folder.mkdir()
        file = folder / "text.ini"
        file.touch()
        for target in (file, folder):
            os.chflags(target, stat.UF_HIDDEN)
            try:
                self.manifest("--saori", self.dll, "--resource", self.dll, file, valid=False)
            finally:
                os.chflags(target, 0)

    def test_text_encodings_preserve_original_digest_and_reject_binary(self):
        file = self.root / "input.txt"
        args = ("--plugin", self.dll, "--resource", self.dll, file)
        for encoding in ("utf-8", "cp932", "euc_jp", "utf-16"):
            data = "辞書\x01桜\x02辞書\x01鈴\x05引数\r\n".encode(encoding)
            file.write_bytes(data)
            resource = self.manifest(*args)["modules"][0]["resources"][0]
            self.assertEqual(resource["sha256"], hashlib.sha256(data).hexdigest())
        for invalid in (b"MZ\x00payload", b"a\x03b", b"\xff\xfe\x01", "a\0b".encode("utf-16")):
            file.write_bytes(invalid)
            self.manifest(*args, valid=False)

    def test_resource_size_and_count_boundaries(self):
        args = ["--shiori", self.dll]
        for index in range(129):
            file = self.root / f"{index}.txt"
            file.touch()
            args.extend(["--resource", self.dll, file])
        self.manifest(*args[:-3])
        self.manifest(*args, valid=False)
        for index in range(4):
            (self.root / f"{index}.txt").write_bytes(b"a" * (8 * 1024 * 1024))
        self.manifest(*args[:14])
        (self.root / "4.txt").write_bytes(b"a")
        self.manifest(*args[:17], valid=False)
        os.truncate(self.root / "0.txt", 8 * 1024 * 1024 + 1)
        self.manifest(*args[:5], valid=False)


if __name__ == "__main__":
    unittest.main()
