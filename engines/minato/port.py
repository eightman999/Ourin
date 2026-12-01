"""Apply the macOS process and source interfaces to the fixed Minato release."""

from pathlib import Path
import shutil


HERE = Path(__file__).resolve().parent


def replace(path, old, new):
    original = path.read_text(encoding="utf-8")
    if original.count(old) != 1:
        raise ValueError(f"Unexpected upstream source in {path.name}: {old!r}")
    path.write_text(original.replace(old, new), encoding="utf-8")


def apply(source):
    lib = source / "src/lib.rs"
    replace(lib, "mod saori;", '''#[cfg(windows)]
mod saori;
#[cfg(not(windows))]
#[path = "saori_unsupported.rs"]
mod saori;
#[cfg(all(target_os = "macos", feature = "ourin-shiolink"))]
pub mod ourin;''')
    for declaration in (
        "use std::ffi::c_long;",
        "use winapi::um::winbase::{GlobalAlloc, GlobalFree, GMEM_FIXED};",
        "use winapi::shared::minwindef::HGLOBAL;",
        "fn safe_len(len: c_long) -> usize {",
    ):
        replace(lib, declaration, "#[cfg(windows)]\n" + declaration)
    for name in ("loadu", "load", "request"):
        decl = f'#[no_mangle]\npub extern "C" fn {name}('
        replace(lib, decl, "#[cfg(windows)]\n" + decl)
    replace(lib, '#[no_mangle]\npub extern "C" fn unload()',
            '#[cfg_attr(windows, no_mangle)]\npub extern "C" fn unload()')
    declaration = "fn is_already_initialized() -> bool {"
    replace(lib, declaration, "#[cfg(any(windows, test))]\n" + declaration)

    manifest = source / "Cargo.toml"
    # The macOS helper statically links the interpreter. The original DLL build
    # would compile a redundant second artifact on this path.
    replace(manifest, 'crate-type = ["cdylib", "rlib"]', 'crate-type = ["rlib"]')
    replace(manifest, '[features]\n', '[features]\nourin-shiolink = []\n')
    replace(manifest, '[profile.test]', '''[[bin]]
name = "minato-shiolink"
path = "src/ourin_shiolink/main.rs"
required-features = ["ourin-shiolink"]

[target.'cfg(target_os = "macos")'.dependencies]
libc = "=0.2.186"

[profile.test]''')
    replace(source / "Cargo.lock", ''' "chumsky",
 "encoding_rs",
 "indexmap",
 "once_cell",''', ''' "chumsky",
 "encoding_rs",
 "indexmap",
 "libc",
 "once_cell",''')

    shutil.copyfile(HERE / "src/native.rs", source / "src/ourin.rs")
    shutil.copyfile(HERE / "src/saori_unsupported.rs", source / "src/saori_unsupported.rs")
    shutil.copytree(HERE / "src/shiolink", source / "src/ourin_shiolink")
