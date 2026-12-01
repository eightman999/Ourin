#!/usr/bin/env python3
"""Build the pinned TexasHoldemUtil classifier for the KAGARI SAORI bridge."""

import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
import urllib.request
import zipfile


ROOT = Path(__file__).resolve().parent
MAX_ARCHIVE_BYTES = 1024 * 1024
CLASSIFIER = ('estimate.h', 'estimate.cc')
REFERENCE = ('saori.h', 'saori.cc', 'header.h', 'header.cc', 'request.h', 'request.cc', 'response.h', 'response.cc')


def digest(data):
    return hashlib.sha256(data).hexdigest()


def source_archive(cache, manifest):
    location = cache / ('TexasHoldemUtil-' + manifest['revision'] + '.zip')
    if location.exists():
        with location.open('rb') as existing:
            data = existing.read(MAX_ARCHIVE_BYTES + 1)
    else:
        with urllib.request.urlopen(manifest['archive'], timeout=30) as stream:
            data = stream.read(MAX_ARCHIVE_BYTES + 1)
    if len(data) > MAX_ARCHIVE_BYTES or digest(data) != manifest['archive_sha256']:
        raise ValueError('TexasHoldemUtil dependency archive checksum mismatch')
    if not location.exists():
        with tempfile.NamedTemporaryFile(dir=cache, prefix='.texas-holdem-', delete=False) as temporary:
            temp_path = Path(temporary.name)
            try:
                temporary.write(data)
                temporary.close()
                temp_path.replace(location)
            finally:
                temp_path.unlink(missing_ok=True)
    return data


def extract(data, manifest, destination, testing):
    prefix = 'TexasHoldemUtil-' + manifest['revision'] + '/'
    files = ('LICENSE', *CLASSIFIER, *REFERENCE) if testing else ('LICENSE', *CLASSIFIER)
    destination.mkdir()
    with zipfile.ZipFile(io.BytesIO(data)) as source:
        for name in files:
            entry = source.getinfo(prefix + name)
            if entry.is_dir() or stat.S_IFMT(entry.external_attr >> 16) not in (0, stat.S_IFREG) or entry.file_size > MAX_ARCHIVE_BYTES:
                raise ValueError('unexpected TexasHoldemUtil archive entry: ' + name)
            (destination / name).write_bytes(source.read(entry))
    if digest((destination / 'LICENSE').read_bytes()) != manifest['license_sha256']:
        raise ValueError('TexasHoldemUtil license checksum mismatch')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--arch', required=True, choices=('arm64', 'x86_64'))
    parser.add_argument('--cache', required=True, type=Path)
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--test', action='store_true')
    args = parser.parse_args()
    cache, output = args.cache.resolve(), args.output.resolve()
    for path in (cache, output):
        path.mkdir(parents=True, exist_ok=True)
    manifest = json.loads((ROOT / 'UPSTREAM.json').read_text())
    archive = source_archive(cache, manifest)
    flags = [os.environ.get('CXX', 'clang++'), '-std=c++17', '-arch', args.arch,
             '-mmacosx-version-min=13.0', '-O2', '-fPIC']

    with tempfile.TemporaryDirectory(dir=output, prefix='texas-holdem-') as directory:
        work = Path(directory)
        upstream, ported = work / 'upstream', work / 'ported'
        extract(archive, manifest, upstream, args.test)
        ported.mkdir()
        for name in CLASSIFIER:
            shutil.copyfile(upstream / name, ported / name)
        subprocess.run(['patch', '-s', '-F', '0', '-p1', '-i', str(ROOT / 'port.patch')], cwd=ported, check=True)
        objects = [work / 'texas_holdem.o', work / 'texas_upstream.o']
        subprocess.run([*flags, '-Wall', '-Wextra', '-Werror', '-I' + str(ported), '-c',
                        str(ROOT / 'texas_holdem.cpp'), '-o', str(objects[0])], check=True)
        subprocess.run([*flags, '-c', str(ported / 'estimate.cc'), '-o', str(objects[1])], check=True)
        library = work / 'libtexas_holdem.a'
        subprocess.run([os.environ.get('AR', 'ar'), 'rcs', str(library), *(str(path) for path in objects)], check=True)

        if args.test:
            binary = work / 'test_texas_holdem'
            original_sources = [upstream / (name + '.cc') for name in ('estimate', 'saori', 'header', 'request', 'response')]
            subprocess.run([*flags, str(ROOT / 'test_texas_holdem.cpp'), *(str(path) for path in original_sources),
                            str(library), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True, timeout=90)

        library.replace(output / library.name)
        (upstream / 'LICENSE').replace(output / 'LICENSE.texas_holdem.txt')


if __name__ == '__main__':
    main()
