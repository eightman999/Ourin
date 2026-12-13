"""Print a launch manifest for explicitly named, trusted modules. Never scan a package."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import struct
import unicodedata


MIB = 1024 * 1024
RESOURCE_EXTENSIONS = {".txt", ".dic", ".aym", ".uka", ".kis", ".cfg", ".ini"}
AYA_SAVES = {f"{engine}_variable.{ext}" for engine in ("yaya", "aya", "aya5") for ext in ("cfg", "cfg.ays")}
SATORI_SAVES = {"satori_savedata.sat", "satori_savedata.txt", "satori_savedata.tmp",
                "satori_savebackup.sat", "satori_savebackup.txt"}
PRIVATE_SAVES = {"yaya.dll": AYA_SAVES, "aya.dll": AYA_SAVES, "aya5.dll": AYA_SAVES,
                 "satori.dll": SATORI_SAVES, "satoriya.dll": SATORI_SAVES}


SYSTEM_DLLS = set("""
    kernel32 kernelbase ntdll user32 gdi32 advapi32 shell32 shlwapi msvcrt ucrtbase
    mscoree ole32 oleaut32 comdlg32 comctl32 ws2_32 wininet winmm version crypt32 imm32
""".split())


def private_module(raw):
    # Path would silently collapse "./" and repeated separators.
    for part in raw.removeprefix("/").split("/"):
        if not part or part.endswith(".") or part[-1].isspace() or set(part) & set('\\:*?<>"|') or any(
                unicodedata.category(c) in ("Cc", "Cf") for c in part):
            raise ValueError("invalid DLL path")
    path = Path(raw).absolute()
    if path.resolve(strict=True) != path:
        raise ValueError("DLL paths may not traverse symlinks")
    return path


def resource_path(raw, directory):
    """Validate the original spelling before Path can discard dot or empty components."""
    if "\\" in raw or any(part in ("", ".", "..") for part in raw.removeprefix("/").split("/")):
        raise ValueError("expected a slash-separated resource path without empty or dot components")
    path = Path(raw)
    if path.is_absolute():
        path = path.relative_to(directory)
    if not path.parts or not path.suffix.isascii() or path.suffix.lower() not in RESOURCE_EXTENSIONS:
        raise ValueError("expected a .txt, .dic, .aym, .uka, .kis, .cfg or .ini resource")
    for part in path.parts:
        if part.startswith(".") or part.endswith(".") or part[-1].isspace() or set(part) & set(':*?<>"|') or any(
                unicodedata.category(c) in ("Cc", "Cf") for c in part):
            raise ValueError("invalid resource path component")
    if len(path.as_posix().encode("utf-8")) > 512:
        raise ValueError("resource path exceeds 512 UTF-8 bytes")
    return path


def check_visible(fd):
    info = os.fstat(fd)
    if getattr(info, "st_flags", 0) & getattr(stat, "UF_HIDDEN", 0):
        raise ValueError("hidden files and directories are not allowed")
    return info


def is_text(data):
    # Match the launcher's dictionary encodings without altering the hashed bytes.
    if data.startswith((b"\xff\xfe", b"\xfe\xff")):
        try:
            return "\0" not in data.decode("utf-16")
        except UnicodeDecodeError:
            return False
    # Preserve UKADOC field/group separators and SATORI's ENQ argument delimiter.
    if re.search(rb"[\x00\x03\x04\x06-\x08\x0b\x0e-\x1f]", data):
        return False
    for encoding in ("utf-8", "cp932", "euc_jp"):
        try:
            data.decode(encoding)
            return True
        except UnicodeDecodeError:
            pass
    return False


def resource_digest(directory, path, remaining):
    # Walk from the physical module directory without following any symlinks.
    flags = os.O_RDONLY | os.O_NOFOLLOW
    parent = os.open(directory, flags | os.O_DIRECTORY)
    try:
        for part in path.parts[:-1]:
            child = os.open(part, flags | os.O_DIRECTORY, dir_fd=parent)
            os.close(parent)
            parent = child
            check_visible(parent)
        fd = os.open(path.name, flags | os.O_NONBLOCK, dir_fd=parent)
    finally:
        os.close(parent)
    with os.fdopen(fd, "rb") as source:
        info = check_visible(source.fileno())
        if not stat.S_ISREG(info.st_mode):
            raise ValueError("expected a regular resource file")
        limit = min(8 * MIB, remaining)
        if info.st_size > limit:
            raise ValueError("resources exceed 8 MiB per file or 32 MiB per DLL")
        data = source.read(limit + 1)
        if len(data) != info.st_size:
            raise ValueError("resource changed while hashing")
        if not is_text(data):
            raise ValueError("expected a text resource in UTF-8, CP932, EUC-JP or UTF-16 with BOM")
        return hashlib.sha256(data).hexdigest(), len(data)


def validate_save_exports(data, directory, offset, executable, option):
    """Private state commits only when the selected request ABI unloads."""
    rva, size = directory
    if not 40 <= size <= 4 * MIB or rva + size > 1 << 32:
        raise ValueError("missing or oversized DLL export directory")
    header = offset(rva, size)
    functions, names, addresses, pointers, ordinals = struct.unpack_from("<5I", data, header + 20)
    if not (1 <= functions <= 4096 and 1 <= names <= 4096):
        raise ValueError("invalid DLL export table size")
    addresses = offset(addresses, functions * 4)
    pointers = offset(pointers, names * 4)
    ordinals = offset(ordinals, names * 2)
    exports = set()
    for i in range(names):
        name_rva = struct.unpack_from("<I", data, pointers + i * 4)[0]
        ordinal = struct.unpack_from("<H", data, ordinals + i * 2)[0]
        start = offset(name_rva, 1)
        end = data.find(b"\0", start, start + 257)
        if end <= start or ordinal >= functions:
            raise ValueError("invalid DLL export name or ordinal")
        offset(name_rva, end - start + 1)
        name = data[start:end]
        if name in exports or not name.isascii():
            raise ValueError("duplicate or non-ASCII DLL export")
        exports.add(name)
        if name in (b"request", b"unload", b"multi_load", b"multi_loadu", b"multi_request", b"multi_unload") or (
                option == "--private-saves" and name in (b"load", b"loadu")):
            target = struct.unpack_from("<I", data, addresses + ordinal * 4)[0]
            if rva <= target < rva + size or not any(lo <= target < hi for lo, hi in executable):
                raise ValueError("forwarded or non-code DLL export")
            offset(target, 1)
    if b"request" in exports:
        if option == "--private-saves" and not exports & {b"load", b"loadu"}:
            raise ValueError("--private-saves requires load or loadu when request is exported")
        if b"unload" not in exports:
            raise ValueError(f"{option} requires unload when request is exported")
    elif not ({b"multi_request", b"multi_unload"} <= exports and exports & {b"multi_load", b"multi_loadu"}):
        raise ValueError(f"{option} requires request/unload or the complete multi API")


def validate_delay_imports(data, directory, offset, sections, writable, readonly, executable,
                           width, image_size, base, imports):
    """Only the unbound RVA form. The guest loader checks the actual bindings."""
    rva, size = directory
    if (not 4096 <= image_size <= 128 * MIB or not 64 <= size <= 65 * 32 or size % 32
            or not rva or rva % 4 or rva + size > image_size):
        raise ValueError("invalid delay import directory")

    def metadata(at, length):
        if not any(lo <= at and at + length <= hi for lo, hi in readonly) or at + length > image_size:
            raise ValueError("expected read-only delay metadata")
        return offset(at, length)

    start = metadata(rva, size)
    if any(data[start + size - 32:start + size]):
        raise ValueError("missing delay descriptor terminator")

    def writable_span(at, length):
        if (not at or at + length > image_size
                or sum(lo <= at and at + length <= hi for lo, hi in writable) != 1):
            raise ValueError("invalid delay import storage")

    def name_at(at, limit, skip=0):
        first = metadata(at, skip + 1) + skip
        last = data.find(b"\0", first, first + limit + 1)
        if last <= first or not all(33 <= b <= 126 for b in data[first:last]):
            raise ValueError("invalid delay import name")
        metadata(at, skip + last - first + 1)

    slots = set()

    def reserve(at):
        if at % width or at in slots:
            raise ValueError("unaligned or overlapping import slots")
        slots.add(at)

    total = 0
    # Regular imports consume the same symbol budget and may not share an
    # address with a module handle, delayed import or its terminator.
    normal, length = imports
    if normal or length:
        if not normal or length < 20:
            raise ValueError("invalid import directory")
        for index in range(min(length // 20, 2049)):
            pos = offset(normal, (index + 1) * 20) + index * 20
            lookup, _, _, name, target = struct.unpack_from("<5I", data, pos)
            if not name:
                break
            if not target:
                raise ValueError("missing import address table")
            count = 0
            while True:
                at = offset(lookup or target, (count + 1) * width) + count * width
                if not any(data[at:at + width]):
                    break
                total += 1
                if total > 2048:
                    raise ValueError("too many imports")
                reserve(target + count * width)
                count += 1
        else:
            raise ValueError("unterminated import directory")

    flag = 1 << (8 * width - 1)
    for pos in range(start, start + size - 32, 32):
        attrs, dll, handle, iat, names, bound, unload, stamp = struct.unpack_from("<8I", data, pos)
        if attrs != 1 or bound or unload or stamp or not all((dll, handle, iat, names)) or names % width:
            raise ValueError("expected unbound RVA delay imports")
        name_at(dll, 128)
        reserve(handle)
        writable_span(handle, width)
        # The handle may lie in the zero-filled tail of a data section.
        for origin, raw_size, raw in sections:
            if origin <= handle < origin + raw_size:
                first = raw + handle - origin
                if any(data[first:min(first + width, raw + raw_size)]):
                    raise ValueError("nonempty delay module handle")
        count = 0
        while True:
            length = (count + 1) * width
            slot = metadata(names, length) + count * width
            entry = int.from_bytes(data[slot:slot + width], "little")
            reserve(iat + count * width)
            writable_span(iat, length)
            at = offset(iat, length) + count * width
            thunk = int.from_bytes(data[at:at + width], "little")
            if entry == 0:
                if not count or thunk:
                    raise ValueError("invalid delay terminator")
                break
            if not any(lo <= thunk - base < hi for lo, hi in executable):
                raise ValueError("invalid delay thunk")
            total += 1
            if total > 2048:
                raise ValueError("too many delay imports")
            if entry & flag:
                if not 1 <= entry - flag <= 65535:
                    raise ValueError("invalid delay import ordinal")
            else:
                name_at(entry, 256, skip=2)
            count += 1


def pe_machine(data, managed, save_option=None):
    """Structural preflight only. The launcher verifies exports and IL metadata."""
    if len(data) < 64 or data[:2] != b"MZ":
        raise ValueError("expected a PE DLL")
    pe = struct.unpack_from("<I", data, 60)[0]
    optional = pe + 24
    if pe < 64 or optional + 2 > len(data) or data[pe:pe+4] != b"PE\0\0":
        raise ValueError("invalid PE header")
    cpu, count, size, flags, magic = struct.unpack_from("<HH12xHHH", data, pe + 4)
    if not flags & 0x2000 or (cpu, magic) not in ((0x14c, 0x10b), (0x8664, 0x20b)):
        raise ValueError("expected an x86 or x64 DLL")
    dirs = optional + (96 if cpu == 0x14c else 112)
    table = optional + size
    if not 1 <= count <= 96 or dirs > table or table + count * 40 > len(data):
        raise ValueError("invalid PE sections")
    ndirs = struct.unpack_from("<I", data, dirs - 4)[0]
    if ndirs > 16 or dirs + 8 * ndirs > table:
        raise ValueError("invalid PE data directories")

    def directory(index):
        return struct.unpack_from("<II", data, dirs + index * 8) if index < ndirs else (0, 0)

    sections = []
    writable = []
    readonly = []
    executable = []
    for start in range(table, table + count * 40, 40):
        rva, length, raw, attrs = struct.unpack_from("<III12xI", data, start + 12)
        if attrs & 0xa0000000 == 0xa0000000 or (length and raw + length > len(data)):
            raise ValueError("writable code or truncated PE section")
        sections.append((rva, length, raw))
        if attrs & 0xe0000000 == 0x40000000:
            readonly.append((rva, rva + length))
        if attrs & 0x20000000:
            executable.append((rva, rva + length))
        if attrs & 0x80000000:
            virtual = struct.unpack_from("<I", data, start + 8)[0]
            writable.append((rva, rva + max(length, virtual)))

    def offset(rva, length):
        matches = [raw + rva - base for base, size, raw in sections
                   if base <= rva and rva + length <= base + size]
        if not rva or len(matches) != 1:
            raise ValueError("invalid PE directory or data address")
        return matches[0]

    if any(directory(13)):
        if managed or any(directory(14)):
            raise ValueError("managed DLLs cannot contain delay imports")
        width = 4 if cpu == 0x14c else 8
        base = struct.unpack_from("<I" if width == 4 else "<Q", data, optional + (28 if width == 4 else 24))[0]
        validate_delay_imports(data, directory(13), offset, sections, writable, readonly, executable, width,
                               struct.unpack_from("<I", data, optional + 56)[0], base, directory(1))
    tls, size = directory(9)
    if tls or size:
        width = 4 if cpu == 0x14c else 8
        image_size = struct.unpack_from("<I", data, optional + 56)[0]
        if managed or any(directory(14)) or size != 4 * width + 8 or tls + size > image_size:
            raise ValueError("invalid native TLS directory")
        # TLS fields hold virtual addresses. The emulator performs the full
        # callback and relocation checks on the mapped image before execution.
        fmt = "I" if width == 4 else "Q"
        base = struct.unpack_from("<" + fmt, data, optional + (28 if width == 4 else 24))[0]
        ceiling = 1 << (32 if width == 4 else 47)
        if not 4096 <= image_size <= 128 * MIB or base < 0x10000 or base % 4096 or base + image_size > ceiling:
            raise ValueError("invalid TLS image range")
        start, end, index, callbacks, zero, flags = struct.unpack_from("<" + fmt * 4 + "II", data, offset(tls, size))
        if not 0 <= end - start <= MIB - zero or flags & ~0xf00000 or flags > 0xe00000:
            raise ValueError("invalid TLS size or alignment")
        if (not index or index + 4 > base + image_size or
                not any(lo <= index - base <= hi - 4 for lo, hi in writable)):
            raise ValueError("invalid TLS index")
        for address, count in ((start, end - start), (callbacks, width if callbacks else 0)):
            if not address and not count:
                continue
            if not address or not base <= address < base + image_size or address + count > base + image_size:
                raise ValueError("invalid TLS address")
            offset(address - base, max(1, count))

    rva, length = directory(14)
    if not managed:
        if rva or length:
            raise ValueError("expected a native DLL, found a CLR image")
        if save_option:
            validate_save_exports(data, directory(0), offset, executable, save_option)
        return cpu
    if length < 72:
        raise ValueError("--managed requires a CLR header")
    header = offset(rva, length)
    cb, metadata, size, flags = struct.unpack_from("<I4xIII", data, header)
    if cb != 72 or flags & 0x11 != 1 or any(data[header+40:header+72]):
        raise ValueError("--managed requires an IL-only DLL without a native entry point")
    root = offset(metadata, size)
    if size < 20 or data[root:root+4] != b"BSJB":
        raise ValueError("invalid CLR metadata signature")
    return cpu


def pe_snapshot(path, limit, managed=False, save_option=None):
    # Check the same bounded file descriptor used for the digest. Re-open every
    # component without following links even if the directory has changed.
    flags = os.O_RDONLY | os.O_NOFOLLOW
    parent = os.open(path.anchor, flags | os.O_DIRECTORY)
    try:
        for part in path.parts[1:-1]:
            child = os.open(part, flags | os.O_DIRECTORY, dir_fd=parent)
            os.close(parent)
            parent = child
        fd = os.open(path.name, flags | os.O_NONBLOCK, dir_fd=parent)
    finally:
        os.close(parent)
    with os.fdopen(fd, "rb") as source:
        info = check_visible(fd)
        if not stat.S_ISREG(info.st_mode) or not info.st_size:
            raise ValueError(f"expected a nonempty regular DLL: {path.name}")
        if info.st_size > limit:
            raise ValueError(f"{path.name} exceeds the remaining DLL size limit ({limit} bytes)")
        data = source.read(info.st_size + 1)
        if len(data) != info.st_size:
            raise ValueError("DLL changed while hashing")
        try:
            cpu = pe_machine(data, managed, save_option)
        except ValueError as error:
            raise ValueError(f"{path.name}: {error}") from error
        return cpu, hashlib.sha256(data).hexdigest(), len(data), (info.st_dev, info.st_ino)


def apply_options(path, entry, options):
    managed = options.get("managed", False)
    if "pluginDatabase" in options:
        if entry["role"] != "plugin" or path.name.lower() == "shared_value.dll":
            raise ValueError("--plugin-database requires a native --plugin other than shared_value.dll")
        if managed or options.get("dependencies"):
            raise ValueError("--plugin-database cannot be combined with --managed or --dependency for the same DLL")
        entry["pluginDatabase"] = options["pluginDatabase"]
    save_option = None
    if "pluginDatabase" in options:
        save_option = "--plugin-database"
    elif options.get("privateSaves"):
        save_option = "--private-saves"
    cpu, entry["sha256"], _, identity = pe_snapshot(path, (32 if managed else 256) * MIB, managed, save_option)
    if managed:
        entry["managed"] = True
        if options.get("allowManagedDependencies"):
            entry["allowManagedDependencies"] = True
        if options.get("allowManagedDialog"):
            entry["allowManagedDialog"] = True
    if options.get("allowGUI"):
        entry["allowGUI"] = True
    seen = {path.name.lower()}
    identities = {identity}
    remaining = 64 * MIB
    for raw in options.get("dependencies", []):
        # Preserve every separator until validation. Path normalizes "./" and
        # repeated separators, which must not create alternative approvals.
        name = raw.removeprefix(str(path.parent) + "/")
        parts = name.split("/")
        key = parts[-1].lower()
        if (len(name) > 128 or not name.isascii() or not key.endswith(".dll")
                or any(not re.fullmatch(r"[a-zA-Z0-9_-][a-zA-Z0-9_.-]*", part)
                       or part.endswith(".") or ".." in part for part in parts)):
            raise ValueError("expected a relative ASCII DLL path below the module (128 bytes maximum)")
        child = path.parent / name
        if key in seen or key[:-4] in SYSTEM_DLLS or key.startswith(("api-ms-", "ext-ms-")):
            raise ValueError(f"duplicate, parent or system DLL: {name}")
        seen.add(key)
        if not remaining:
            raise ValueError("dependencies exceed 64 MiB total")
        if managed and (key in {"mscorlib.dll", "netstandard.dll", "system.dll", "presentationframework.dll"}
                        or key.startswith(("system.", "microsoft."))):
            raise ValueError("managed framework assemblies cannot be replaced")
        other_cpu, digest, size, identity = pe_snapshot(child, min(32 * MIB, remaining), managed)
        if identity in identities:
            raise ValueError(f"duplicate or parent file: {name}")
        identities.add(identity)
        if other_cpu != cpu:
            raise ValueError(f"dependency architecture mismatch: {name}")
        remaining -= size
        entry.setdefault("dependencies", []).append(dict(path=name, sha256=digest))


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--emulator", action="store_true", help="use the built-in emulator (default)")
    parser.add_argument("--wine", type=Path)
    parser.add_argument("--prefix", type=Path)
    parser.add_argument("--helpers", type=Path)
    roles = ("shiori", "plugin", "saori")
    for role in roles:
        parser.add_argument("--" + role, action="append", default=[])
    parser.add_argument("--prefer-shiori", action="append", default=[],
                        help="use the named DLL even if an Ourin built-in recognizes the engine")
    parser.add_argument("--resource", nargs=2, metavar=("DLL", "FILE"), action="append", default=[],
                        help="attach a read-only file under the listed DLL's directory (emulator only)")
    parser.add_argument("--private-saves", metavar="DLL", action="append", default=[],
                        help="enable private saves for one listed AYA/YAYA or Satori SHIORI with dictionaries")
    parser.add_argument("--plugin-database", nargs=2, metavar=("DLL", "NAME.db"), action="append", default=[],
                        help="allow a private virtual database for one native emulator plugin (name only, no host path)")
    parser.add_argument("--dependency", nargs=2, metavar=("DLL", "FILE"), action="append", default=[],
                        help="approve one native DLL in the same directory or below it (8 files, 32 MiB each, 64 MiB total)")
    parser.add_argument("--allow-dialog", metavar="DLL", action="append", default=[],
                        help="allow supported dialogs for this emulator module")
    parser.add_argument("--managed", metavar="DLL", action="append", default=[],
                        help="use the limited IL interpreter for this IL-only DLL (32 MiB maximum)")
    parser.add_argument("--managed-dependency", nargs=2, metavar=("DLL", "FILE"), action="append", default=[],
                        help="approve a stateless IL-only library for a --managed module")
    parser.add_argument("--allow-managed-dialog", metavar="DLL", action="append", default=[],
                        help="allow a WinForms MessageBox.Show during Request for this --managed module")
    args = parser.parse_args()
    wine_options = (args.wine, args.prefix, args.helpers)
    manifest = {"backend": "emulator"}
    if any(wine_options):
        if args.plugin_database:
            parser.error("--plugin-database cannot be used with Wine options")
        if args.dependency or args.managed_dependency or args.allow_dialog or args.managed or args.allow_managed_dialog:
            parser.error("dependencies, dialogs and --managed are emulator only")
        if args.private_saves:
            parser.error("--private-saves cannot be used with Wine options")
        if args.resource:
            parser.error("--resource requires the emulator and cannot be used with Wine options")
        if args.emulator or not all(wine_options):
            parser.error("pass --wine, --prefix and --helpers together, without --emulator")
        if not (args.prefix / "system.reg").is_file():
            parser.error("initialize a dedicated Wine prefix first")
        if not args.wine.is_file() or not os.access(args.wine, os.X_OK) or not all(
                (args.helpers / f"ourin-dll{bits}.exe").is_file() for bits in (32, 64)):
            parser.error("expected Wine and both host executables")
        manifest = dict(wine=str(args.wine.resolve()), prefix=str(args.prefix.resolve()),
                        helpers=str(args.helpers.resolve()))
    options = {}
    try:
        for raw, name in args.plugin_database:
            if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}\.[dD][bB]", name):
                parser.error("--plugin-database expects an ASCII basename with 1 to 64 characters before .db")
            selected = options.setdefault(private_module(raw), {})
            if "pluginDatabase" in selected:
                parser.error("duplicate --plugin-database for one DLL")
            selected["pluginDatabase"] = name.lower()
        for flag, values in (("privateSaves", args.private_saves), ("managed", args.managed), ("allowGUI", args.allow_dialog),
                             ("allowManagedDialog", args.allow_managed_dialog)):
            for raw in values:
                selected = options.setdefault(private_module(raw), {})
                if flag in selected:
                    parser.error("duplicate execution or dialog option for one DLL")
                selected[flag] = True
        for raw, child in args.dependency:
            children = options.setdefault(private_module(raw), {}).setdefault("dependencies", [])
            if len(children) >= 8:
                parser.error("expected at most 8 dependencies per DLL")
            children.append(child)
        if any(opt.get("allowManagedDialog") and not opt.get("managed") for opt in options.values()):
            parser.error("--allow-managed-dialog requires --managed for the same DLL")
        if any(opt.get("managed") and (opt.get("dependencies") or opt.get("allowGUI")) for opt in options.values()):
            parser.error("--managed cannot be combined with --dependency or --allow-dialog for the same DLL")
        for raw, child in args.managed_dependency:
            selected = options.setdefault(private_module(raw), {})
            if not selected.get("managed"):
                parser.error("--managed-dependency requires --managed for the same DLL")
            selected["allowManagedDependencies"] = True
            children = selected.setdefault("dependencies", [])
            if len(children) >= 8:
                parser.error("expected at most 8 managed dependencies per DLL")
            children.append(child)
    except (OSError, ValueError, RuntimeError) as error:
        parser.error(f"invalid emulator DLL path: {error}")
    modules = []
    by_path = {}
    seen = set()
    for option in (*roles, "prefer_shiori"):
        role = "shiori" if option == "prefer_shiori" else option
        for raw in getattr(args, option):
            path = Path(raw)
            if not path.is_file() or path.is_symlink() or path.suffix.lower() != ".dll":
                parser.error(f"expected a regular DLL: {path}")
            if not 0 < path.stat().st_size <= 256 * 1024 * 1024:
                parser.error(f"expected a non-empty DLL up to 256 MiB: {path}")
            key = (role, path.resolve())
            if key in seen:
                parser.error(f"duplicate {role} module: {path}")
            seen.add(key)
            entry = dict(role=role, path=str(key[1]))
            if key[1] in options:
                try:
                    if private_module(raw) != key[1]:
                        raise ValueError("DLL option must match the declared path")
                    if key[1] in by_path:
                        parser.error("emulator options require a DLL declared for exactly one role")
                    apply_options(key[1], entry, options[key[1]])
                except (OSError, ValueError, RuntimeError) as error:
                    parser.error(f"invalid emulator module: {error}")
            else:
                digest = hashlib.sha256()
                with path.open("rb") as source:
                    for block in iter(lambda: source.read(1024 * 1024), b""):
                        digest.update(block)
                entry["sha256"] = digest.hexdigest()
            if option == "prefer_shiori":
                entry["preferWindows"] = True
            modules.append(entry)
            by_path.setdefault(key[1], []).append((raw, entry))
    if not modules:
        parser.error("name at least one trusted DLL")
    if options.keys() - by_path.keys():
        parser.error("--dependency, --allow-dialog, --managed, --allow-managed-dialog, --private-saves and --plugin-database require a declared DLL")
    reserved = {}
    for raw in args.private_saves:
        try:
            physical = private_module(raw)
            name = physical.name.lower()
            if name not in PRIVATE_SAVES:
                parser.error("--private-saves requires yaya.dll, aya.dll, aya5.dll, satori.dll or satoriya.dll")
            if physical in reserved:
                parser.error("duplicate --private-saves DLL")
            matches = by_path.get(physical, [])
            if len(matches) != 1 or matches[0][1]["role"] != "shiori":
                parser.error("--private-saves requires a single --shiori or --prefer-shiori declaration")
            declared, entry = matches[0]
            if entry.get("managed"):
                parser.error("--managed cannot be combined with --private-saves")
            if private_module(declared) != physical:
                parser.error("private-save DLL must match the declared path")
            reserved[physical] = PRIVATE_SAVES[name]
            entry["privateSaves"] = True
        except (OSError, ValueError, RuntimeError) as error:
            parser.error(f"invalid --private-saves: {error}")
    sizes = {}
    names = set()
    for dll, raw in args.resource:
        try:
            requested = Path(dll).absolute()
            physical = requested.resolve(strict=True)
            matches = by_path.get(physical, [])
            if len(matches) != 1:
                parser.error("--resource requires a DLL declared for exactly one role")
            declared, entry = matches[0]
            if entry.get("managed"):
                parser.error("--managed cannot be combined with --resource")
            if requested != physical or Path(declared).absolute() != physical:
                parser.error("resource DLL paths may not traverse symlinks")
            path = resource_path(raw, physical.parent)
            key = (physical, unicodedata.normalize("NFC", path.as_posix()).casefold())
            if "pluginDatabase" in entry:
                private_module(dll)
                root = key[1].split("/", 1)[0]
                if root in {entry["pluginDatabase"] + suffix for suffix in ("", "-journal", "-wal", "-shm")}:
                    parser.error("resource conflicts with the plugin database or its sidecar files")
            if physical in reserved:
                private_module(dll)
                if key[1].split("/", 1)[0] in reserved[physical]:
                    parser.error("a private save cannot also be attached as a read-only dictionary")
            if key in names:
                parser.error("duplicate resource for this DLL")
            names.add(key)
            resources = entry.setdefault("resources", [])
            if len(resources) >= 128:
                parser.error("expected at most 128 resources per DLL")
            total = sizes.get(physical, 0)
            digest, size = resource_digest(physical.parent, path, 32 * MIB - total)
            sizes[physical] = total + size
            resources.append(dict(path=path.as_posix(), sha256=digest))
        except (OSError, ValueError, RuntimeError) as error:
            parser.error(f"invalid resource: {error}")
    if any(path not in sizes for path in reserved):
        parser.error("--private-saves requires at least one --resource for the same DLL")
    manifest["modules"] = modules
    print(json.dumps(manifest, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
