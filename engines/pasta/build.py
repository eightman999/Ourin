#!/usr/bin/env python3
"""Build the pinned Pasta SHIORI and its SHIOLINK broker for macOS."""

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import platform
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
TARGETS = {'arm64': 'aarch64-apple-darwin', 'x86_64': 'x86_64-apple-darwin'}
MINIMUM_MACOS = '13.0'
MAX_ARCHIVE = 32 * 1024 * 1024
MAX_SOURCE = 128 * 1024 * 1024
PRODUCTS = ('libpasta.dylib', 'pasta-shiolink')


def sha(path):
    digest = hashlib.sha256()
    with path.open('rb') as source:
        for block in iter(lambda: source.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def verify(path, expected):
    if sha(path) != expected:
        raise ValueError(f'Pinned SHA-256 does not match {path.name}')


def archive_for(pin, supplied, cache, offline):
    if supplied is not None:
        archive = supplied.resolve(strict=True)
        verify(archive, pin['sha256'])
        return archive

    archive = cache / (pin['revision'] + '.tar.gz')
    if not archive.is_file():
        if offline:
            raise FileNotFoundError(f'Populate the pinned archive cache or supply {archive.name}')
        with urllib.request.urlopen(pin['url'], timeout=60) as source:
            content = source.read(MAX_ARCHIVE + 1)
        if len(content) > MAX_ARCHIVE or hashlib.sha256(content).hexdigest() != pin['sha256']:
            raise ValueError('Downloaded source exceeds bounds or does not match its pin')
        with tempfile.TemporaryDirectory(dir=cache) as temporary:
            downloaded = Path(temporary) / archive.name
            downloaded.write_bytes(content)
            downloaded.replace(archive)
    verify(archive, pin['sha256'])
    return archive


def unpack(archive, target, archive_top):
    target.mkdir()
    total = 0
    with tarfile.open(archive) as source:
        for index, member in enumerate(source):
            parts = PurePosixPath(member.name).parts
            if (index >= 5000 or not parts or parts[0] != archive_top or '..' in parts or
                    not (member.isdir() or member.isfile())):
                raise ValueError(f'Unsafe source archive member: {member.name}')
            destination = target.joinpath(*parts[1:])
            if member.isdir():
                destination.mkdir(parents=True, exist_ok=True)
            else:
                total += member.size
                if total > MAX_SOURCE:
                    raise ValueError('Expanded source archive exceeds bounds')
                destination.parent.mkdir(parents=True, exist_ok=True)
                with source.extractfile(member) as incoming, destination.open('xb') as output:
                    shutil.copyfileobj(incoming, output)


def dependency_notices(cargo, target, env, source, output):
    metadata = json.loads(subprocess.check_output(
        [*cargo, 'metadata', '--format-version', '1', '--filter-platform', target],
        cwd=source, env=env, timeout=180))
    by_id = {item['id']: item for item in metadata['packages']}
    nodes = {item['id']: item for item in metadata['resolve']['nodes']}
    pending = [package for package, details in by_id.items()
               if details['name'] == 'pasta_shiori' and details['source'] is None]
    visited = set()
    packages = []
    while pending:
        package = pending.pop()
        if package in visited:
            continue
        visited.add(package)
        details = by_id[package]
        if details['source'] is not None:
            packages.append(details)
        pending.extend(
            dependency['pkg'] for dependency in nodes[package]['deps']
            if any(kind['kind'] != 'dev' for kind in dependency['dep_kinds'])
        )
    if not packages:
        raise ValueError('No locked Pasta dependencies found for notices')
    with output.open('wb') as notices:
        for package in sorted(packages, key=lambda item: (item['name'], item['version'])):
            directory = Path(package['manifest_path']).parent
            files = {path for path in directory.iterdir() if path.is_file() and path.name.upper().startswith(
                ('LICENSE', 'LICENCE', 'COPYING', 'COPYRIGHT', 'NOTICE'))}
            if package['license_file']:
                files.add(directory / package['license_file'])
            if package['name'] == 'luajit-src':
                files.add(directory / 'luajit2/COPYRIGHT')
            title = f"\n{package['name']} {package['version']} ({package['license'] or 'see license'})\n"
            notices.write(title.encode('utf-8'))
            for path in sorted(files):
                notices.write(f'\n--- {path.relative_to(directory)} ---\n'.encode('utf-8'))
                notices.write(path.read_bytes())
                notices.write(b'\n')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=ROOT / 'build/engines/pasta')
    parser.add_argument('--cache', type=Path, default=ROOT / 'build/deps/pasta')
    parser.add_argument('--arch', choices=TARGETS, default=platform.machine())
    parser.add_argument('--archive', type=Path, help='Pre-fetched pinned Pasta archive')
    parser.add_argument('--abi-archive', type=Path, help='Pre-fetched pinned shiori4 archive')
    parser.add_argument('--offline', action='store_true')
    parser.add_argument('--jobs', type=int, choices=range(1, 17), default=2)
    args = parser.parse_args()
    if args.arch not in TARGETS:
        parser.error('Use --arch arm64 or --arch x86_64')
    output, cache = args.output.resolve(), args.cache.resolve()
    cache.mkdir(parents=True, exist_ok=True)
    pins = json.loads((HERE / 'UPSTREAM.json').read_text())
    pasta, abi = pins['pasta'], pins['shiori4_abi']
    pasta_archive = archive_for(pasta, args.archive, cache, args.offline)
    abi_archive = archive_for(abi, args.abi_archive, cache, args.offline)

    cargo_path = shutil.which('cargo')
    if cargo_path is None:
        raise FileNotFoundError('Cargo is required to build Pasta from its pinned source')
    cargo = [cargo_path]
    locked = ['--locked', *(['--offline'] if args.offline else [])]
    env = dict(os.environ, CARGO_TARGET_DIR=str(cache / 'target'), MACOSX_DEPLOYMENT_TARGET=MINIMUM_MACOS)
    target = TARGETS[args.arch]

    with tempfile.TemporaryDirectory(prefix='ourin-pasta-', dir=cache) as temporary:
        work = Path(temporary)
        pasta_source, abi_source = work / 'pasta', work / 'shiori4'
        unpack(pasta_archive, pasta_source, 'pasta-' + pasta['revision'])
        unpack(abi_archive, abi_source, 'shiori4-' + abi['revision'])
        abi_crate = abi_source / 'shiori4_abi'
        verify(pasta_source / 'Cargo.lock', pasta['cargo_lock_sha256'])
        verify(pasta_source / 'LICENSE', pasta['license_sha256'])
        verify(abi_crate / 'LICENSE', abi['license_sha256'])
        verify(abi_crate / 'include/shiori4_abi.h', abi['header_sha256'])

        subprocess.run([*cargo, 'build', '--release', *locked, '--package', 'pasta_shiori', '--target', target,
                        '--jobs', str(args.jobs)], cwd=pasta_source, env=env, timeout=1200, check=True)
        stage = work / 'products'
        stage.mkdir()
        module, executable = (stage / product for product in PRODUCTS)
        shutil.copyfile(cache / 'target' / target / 'release/libpasta.dylib', module)
        subprocess.run(['/usr/bin/install_name_tool', '-id', '@rpath/libpasta.dylib', str(module)],
                       check=True, timeout=60)
        subprocess.run(['/usr/bin/clang++', '-std=c++17', '-O2', '-Wall', '-Wextra', '-Werror',
                        '-arch', args.arch, '-mmacosx-version-min=' + MINIMUM_MACOS,
                        '-I', str(abi_crate / 'include'), str(HERE / 'shiolink.cpp'), str(HERE / 'sandbox.cpp'),
                        '-o', str(executable)],
                       check=True, timeout=60)
        for product in (module, executable):
            architectures = subprocess.check_output(['/usr/bin/lipo', '-archs', str(product)], text=True).split()
            if architectures != [args.arch]:
                raise ValueError(f'{product.name} has unexpected architectures: {architectures}')
            subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(product)], check=True, timeout=60)

        shutil.copyfile(pasta_source / 'LICENSE', stage / 'LICENSE.Pasta.txt')
        shutil.copyfile(abi_crate / 'LICENSE', stage / 'LICENSE.shiori4_abi.txt')
        dependency_notices([*cargo, *locked], target, env, pasta_source, stage / 'LICENSE.Pasta.dependencies.txt')
        shutil.copyfile(HERE / 'UPSTREAM.json', stage / 'UPSTREAM.json')
        build = {
            'arch': args.arch,
            'rust_target': target,
            'minimum_macos': MINIMUM_MACOS,
            'cargo': subprocess.check_output([*cargo, '--version'], text=True, timeout=20).strip(),
            'shiori_abi': 3,
            'sandbox': {
                'backend': 'macOS Seatbelt',
                'stage': 'before ghost load',
                'package_read': True,
                'module_write': True,
                'network': False,
                'process_execution': False,
                'package_executable_mapping': False,
            },
            'sha256': {product.name: sha(product) for product in (module, executable)},
        }
        (stage / 'BUILD.json').write_text(json.dumps(build, indent=2, sort_keys=True) + '\n', encoding='utf-8')
        output.mkdir(parents=True, exist_ok=True)
        for file in stage.iterdir():
            shutil.copy2(file, output / file.name)


if __name__ == '__main__':
    main()
