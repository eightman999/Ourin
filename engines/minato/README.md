# Minato SHIORI for macOS

This builds the original Minato 0.5.0 interpreter into an Ourin SHIOLINK helper. The fixed MIT source and upstream dependency notices live with the generated artifacts. The pinned source archive, compiler inputs and release fixture provenance are recorded in `UPSTREAM.json` and `BUILD.json`.

```sh
python3 engines/minato/build.py --arch arm64 --output /private/tmp/ourin-minato-arm64 --check
```

Use `--arch x86_64` to build for Intel. The deployment target is macOS 13. The build requires a Rust toolchain with the selected Darwin target, the Xcode command-line tools and Python 3. `--archive` accepts a local copy of the exact pinned source tarball. `--offline` uses Cargo's already cached locked dependencies. `--check` runs the bounded transport tests, the kernel isolation probe, and the synthetic `example/` dictionary through the actual helper. For an Intel test on Apple Silicon, the system must support running the Intel process.

The output directory contains `minato-shiolink`, `UPSTREAM.json`, `BUILD.json`, `LICENSE.Minato.txt`, and `NOTICE.Minato-Third-Party.toml`. The `.plugin` uses `kind=shiolink`, `moduleNames=["minato.dll"]`, UTF-8, and no executable arguments or sidecar library. The host starts one process per ghost. Its `*L` command supplies the UTF-8 path to the directory containing the declared DLL under the installed `ghost/master`. SHIORI messages in `*S` support the original UTF-8 and Shift_JIS wire behavior. `*U` or EOF unloads the interpreter and saves its data.

The helper closes inherited descriptors and applies a macOS Seatbelt profile before reading the dictionary. The profile permits reads in the selected ghost installation and writes in the exact directory supplied by `*L` and its descendants. The interpreter uses system libraries and ordinary threads. The kernel probe verifies that unrelated file contents, symlink escapes, executable mapping from the ghost, TCP, Unix socket binding, and process creation are denied. Windows SAORI DLL requests return the engine's script diagnostic path. The original direct SSTP `get_property` call observes an unavailable endpoint inside the profile. Baseware events and Sakura Script requests continue to use the normal SHIORI exchange.
