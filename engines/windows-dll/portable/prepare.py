"""Prepare a local, deterministic Cargo path override without editing the registry."""
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile

PACKAGE = 'unicorn-engine-sys-2.1.5'
CHECKSUM = '685282714d35a6fbfed0ae14d81bb11c91838bc7a165cac778321679a7bb91d8'


def prepare(out):
    destination = out / (PACKAGE + '-apple4')
    if destination.is_dir():
        return destination
    cargo_home = Path(os.getenv('CARGO_HOME', Path.home() / '.cargo'))
    archives = (cargo_home / 'registry/cache').glob('*/' + PACKAGE + '.crate')
    archive = next((p for p in archives if hashlib.sha256(p.read_bytes()).hexdigest() == CHECKSUM), None)
    if archive is None:
        sys.exit('Missing pinned Unicorn source. Run cargo fetch --locked from engines/windows-dll/portable.')
    out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out) as folder:
        subprocess.run(['tar', '-xzf', str(archive), '-C', folder], check=True)
        # macOS can deny hw.cachelinesize in a sandbox. Reading ctr_el0
        # directly then traps on Apple Silicon. Keep sysctl, and let Unicorn
        # use its own fallback when sysctl fails.
        package = Path(folder) / PACKAGE
        cache = package / 'qemu/util/cacheinfo.c'
        text = cache.read_text()
        guard = '#if defined(__aarch64__)\n'
        if text.count(guard) != 1:
            sys.exit('Unexpected Unicorn cache detection source')
        cache.write_text(text.replace(guard, '#if defined(__aarch64__) && !defined(__APPLE__)\n'))
        # The crate probes clang and invokes qemu/configure outside CMake's
        # normal compilation rules. Without -arch both probes can pick the
        # build machine's instruction generator for the other Mach-O slice.
        # Hardened Runtime requires MAP_JIT for the Intel translator too.
        # Retain the upstream pthread write-protection logic on Apple Silicon.
        header = package / 'qemu/include/qemu/osdep.h'
        text = header.read_text()
        marker = '#define USE_MAP_JIT'
        if text.count(marker) != 1:
            sys.exit('Unexpected Unicorn JIT mapping guard')
        header.write_text(text.replace(marker, marker + '\n#elif defined(__APPLE__) && defined(__x86_64__)\n' + marker))
        cmake = package / 'CMakeLists.txt'
        text = cmake.read_text()
        probe = 'execute_process(COMMAND ${CMAKE_C_COMPILER} -dM -E -'
        flags = 'set(EXTRA_CFLAGS "--extra-cflags=")'
        configure = 'execute_process(COMMAND sh ${CMAKE_CURRENT_SOURCE_DIR}/qemu/configure\n'
        result = '        OUTPUT_FILE ${CMAKE_BINARY_DIR}/config-host.h\n    )'
        if any(text.count(marker) != 1 for marker in (probe, flags, configure, result)):
            sys.exit('Unexpected Unicorn architecture probes')
        text = text.replace(probe, probe.replace(' -dM', ' -arch ${CMAKE_OSX_ARCHITECTURES} -dM'))
        text = text.replace(flags, '''if(CMAKE_OSX_ARCHITECTURES STREQUAL "arm64" AND UNICORN_TARGET_ARCH STREQUAL "aarch64")
        set(OURIN_HOST aarch64)
    elseif(CMAKE_OSX_ARCHITECTURES STREQUAL "x86_64" AND UNICORN_TARGET_ARCH STREQUAL "i386")
        set(OURIN_HOST x86_64)
    else()
        message(FATAL_ERROR "Unicorn compiler does not match the requested macOS architecture")
    endif()
    set(EXTRA_CFLAGS "--extra-cflags=-arch ${CMAKE_OSX_ARCHITECTURES} ")''')
        text = text.replace(configure, configure + '        --cpu=${OURIN_HOST}\n')
        text = text.replace(result, result + '''
    string(TOUPPER "${OURIN_HOST}" OURIN_HOST_MACRO)
    file(STRINGS "${CMAKE_BINARY_DIR}/config-host.h" OURIN_CHECK
         REGEX "^#define HOST_${OURIN_HOST_MACRO} 1$")
    if(NOT OURIN_CHECK)
        message(FATAL_ERROR "Unicorn host configuration does not match the requested macOS architecture")
    endif()''')
        cmake.write_text(text)
        # The published crate flattens bindings/rust/sys into the root.
        # Do not watch the parent project's nonexistent uc.c on every build.
        build = package / 'build.rs'
        text = build.read_text()
        path = 'std::path::Path::new(&current_dir)'
        start = text.index(path, text.index('fn watch_source_files()')) + len(path)
        build.write_text(text[:start] + text[text.index(';', start):])
        try:
            package.rename(destination)
        except OSError:
            if not destination.is_dir():
                raise
    return destination


if __name__ == '__main__':
    print(prepare(Path(sys.argv[1]).resolve()))
