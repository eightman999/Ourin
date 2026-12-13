"""Compile IL-only data for the Ourin interpreter without executing any guest.

python3 -B build.py /path/to/sdk-401/dotnet /path/to/fixtures
The root pair returns a UTF-8 SHIORI response with Value: こんにちは、<input>！
An OnBoot request always uses the input 表ソ😀.
Each subdirectory supplies one incompatible replacement for OurinLibrary.dll.
"""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile


HERE = Path(__file__).resolve().parent
NEGATIVES = ("version", "private", "internal-type", "namespace", "class",
             "cctor", "field", "argument", "return")


def build(dotnet, output):
    dotnet = dotnet.resolve(strict=True)
    compiler = dotnet.parent / "sdk/10.0.401/Roslyn/bincore/csc.dll"
    runtime = dotnet.parent / "packs/Microsoft.NETCore.App.Ref/10.0.12/ref/net10.0/System.Runtime.dll"
    command = [dotnet, compiler, "-nologo", "-noconfig", "-nostdlib+", "-target:library",
               "-platform:x64", "-optimize+", "-deterministic+", "-langversion:10",
               f"-reference:{runtime}"]
    output = output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output) as work:
        env = dict(os.environ, HOME=work, TMPDIR=work, DOTNET_CLI_HOME=work,
                   DOTNET_NOLOGO="1", DOTNET_SKIP_FIRST_TIME_EXPERIENCE="1",
                   DOTNET_CLI_TELEMETRY_OPTOUT="1", DOTNET_EnableDiagnostics="0",
                   DOTNET_CLI_WORKLOAD_UPDATE_NOTIFY_DISABLE="1", DOTNET_PROCESSOR_COUNT="1")

        def compile_to(path, *options):
            path.parent.mkdir(parents=True, exist_ok=True)
            subprocess.run([*command, *options, f"-out:{path}", HERE / (path.stem + ".cs")],
                           env=env, cwd=work, check=True, timeout=30)

        library = output / "OurinLibrary.dll"
        compile_to(library)
        compile_to(output / "OurinQuery.dll", f"-reference:{library}")
        for variant in NEGATIVES:
            symbol = variant.upper().replace("-", "_")
            compile_to(output / variant / library.name, f"-define:{symbol}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dotnet", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    build(args.dotnet, args.output)
