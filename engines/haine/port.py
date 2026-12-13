"""Adapt the pinned upstream's platform boundary in a disposable build tree."""
import shutil
from pathlib import Path

HERE = Path(__file__).resolve().parent


def apply(source, shiorust, dll_digest):
    manifest = source / "Cargo.toml"
    original = manifest.read_text()
    # Drop Win32 ABI and unused dependencies, keeping upstream dependency versions.
    dependencies = original.split("[target.")[0].splitlines(keepends=True)
    unused = ("tokio =", "shiori_hglobal =", "md5 =", "rodio =", "encoding_rs =", "shiorust =")
    text = "".join(line for line in dependencies if not line.startswith(unused))
    # tempfile is already locked by the upstream test suite.
    text = text.replace("[dev-dependencies]", "")
    text = text.replace("[dependencies]", f'''[dependencies]
shiorust = {{ path = "../{shiorust.name}" }}
libc = "0.2"''')
    manifest.write_text(text + '''
[[bin]]
name = "haine-shiolink"
path = "src/shiolink/main.rs"

[profile.release]
strip = true
''')
    src = source / "src"
    lib = src / "lib.rs"
    original = lib.read_text()
    preamble = original.split("#[no_mangle]", 1)[0]
    preamble = "".join(line for line in preamble.splitlines(keepends=True)
                       if not line.startswith(("use winapi::", "use shiori_hglobal::")))
    preamble = preamble.replace("use std::panic::{self, catch_unwind, AssertUnwindSafe};", "use std::panic;")
    load = original[original.index("fn common_load_procedure"):].split("#[no_mangle]", 1)[0]
    macros = original[original.index("#[macro_export]"):].split("#[allow(clippy::missing_safety_doc)]", 1)[0]
    size = (source / "haine.dll").stat().st_size
    lib.write_text(preamble + load + macros +
                   f"const DLL_SHA256: [u8; 32] = {list(bytes.fromhex(dll_digest))};\n"
                   f"const DLL_SIZE: u64 = {size};\n" + (HERE / "session.rs").read_text())
    modules = src / "system/mod.rs"
    modules.write_text(modules.read_text().replace("#[cfg(windows)]\n", ""))
    shutil.copyfile(HERE / "local_time.rs", src / "system/windows.rs")
    variables = src / "system/variables.rs"
    text = variables.read_text()
    for old, new in (
        ("std::fs::copy(path, backup_path)?;", "crate::replace_file(backup_path, &std::fs::read(path)?)?;"),
        ("std::fs::write(path, json_str_indent)?;", "crate::replace_file(path, json_str_indent.as_bytes())?;"),
    ):
        if text.count(old) != 1:
            raise ValueError("Unexpected Haine save implementation")
        text = text.replace(old, new)
    variables.write_text(text)

    # Share the bounded transport, diagnostics pipe and macOS sandbox with Minato.
    host = src / "shiolink"
    shutil.copytree(HERE.parent / "minato/src/shiolink", host)
    main = host / "main.rs"
    code = main.read_text().replace("minato::ourin::Session", "haine::Session")
    code = code.replace("minato-shiolink", "haine-shiolink")
    # Only a clean *U may commit state, never malformed IPC or premature EOF.
    code = code.replace('if line == b"*U:" {\n            return Ok(());',
                        'if line == b"*U:" {\n            return session.unload();')
    if code.count("return session.unload();") != 1:
        raise ValueError("Unexpected SHIOLINK unload path")
    main.write_text(code)
