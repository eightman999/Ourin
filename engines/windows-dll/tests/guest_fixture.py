"""Build a disposable SDK-free Windows test module for the portable interpreter."""
from hashlib import sha256
from pathlib import Path
import shutil
import subprocess

from dependency_test import frame


def build_guest(directory, bits, stem, library, imports, *, strings=False):
    machine, target, arch = ("x86", "i686", "i386") if bits == 32 else ("x64", "x86_64", "i386:x86-64")
    tool = shutil.which("llvm-dlltool") or shutil.which(
        "llvm-dlltool", path="/opt/homebrew/opt/llvm/bin:/usr/local/opt/llvm/bin")
    if not tool:
        raise RuntimeError("llvm-dlltool is required to build the test module")
    if bits == 64:
        imports = [name.split("@")[0] for name in imports]
    definition = f"LIBRARY {library}.dll\nEXPORTS\n" + "\n".join(imports) + "\n"
    (directory / "imports.def").write_text(definition)
    subprocess.run([tool, "-m", arch, "-k", "-d", "imports.def", "-l", "imports.lib"], cwd=directory, check=True)
    src = Path(__file__).resolve().with_name(f"{stem}_fixture.c")
    subprocess.run(["clang", "-target", f"{target}-pc-windows-msvc", "-std=c11", "-ffreestanding", "-nostdinc",
                    "-fno-stack-protector", "-fno-builtin", "-Oz", "-Wall", "-Wextra", "-Werror",
                    "-c", src, "-o", "guest.obj"], cwd=directory, check=True)
    filename = f"{stem}.dll"
    extra = []
    if strings:
        rc = shutil.which("llvm-rc") or shutil.which("llvm-rc", path=str(Path(tool).parent))
        if not rc:
            raise RuntimeError("llvm-rc is required to build the string resource fixture")
        source = src.with_name("dialog_strings.rc")
        shutil.copyfile(source, directory / "dialog_strings.rc")
        subprocess.run([rc, "/no-preprocess", "/C", "65001", "/FO", "strings.res", "dialog_strings.rc"],
                       cwd=directory, check=True)
        extra.append("strings.res")
    subprocess.run(["lld-link", "/dll", "/nodefaultlib", "/noentry", "/timestamp:0", "/machine:" + machine,
                    f"/out:{filename}", "guest.obj", "imports.lib", *extra], cwd=directory, check=True)
    image = (directory / filename).read_bytes()
    return frame(b"ODL1\0" + sha256(image).digest() + filename.encode("ascii")) + frame(image)
