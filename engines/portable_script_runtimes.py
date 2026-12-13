"""Portable runtimes for the --portable-archives option of package-script-engines.py.

Staging is offline. Use the filenames and exact archives in PINS. Installer
scripts are never executed and no global toolchain is modified.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

from macho_bundle import is_macho, sign_local_binary

# Ruby bottles from Homebrew/brew f7e971a54fdfc031e95a75e36cde6425143d53cc.
# Source archive for the corresponding Ruby notices, Python.org macOS
# universal2 installer and Node.js official release SHASUMS256.txt.
PINS = {
    'ruby-arm64.tar.gz': (
        'https://ghcr.io/v2/homebrew/core/portable-ruby/blobs/sha256:832729e175b3c0864c8417ebc2bdcf1509e3856a08bd866c8bb0de806da6964e',
        '832729e175b3c0864c8417ebc2bdcf1509e3856a08bd866c8bb0de806da6964e'),
    'ruby-x86_64.tar.gz': (
        'https://ghcr.io/v2/homebrew/core/portable-ruby/blobs/sha256:c4f59d993944de5b080720477b9608eab8cf0ecace745d2058de5c1924c3037e',
        'c4f59d993944de5b080720477b9608eab8cf0ecace745d2058de5c1924c3037e'),
    'ruby-source.tar.gz': (
        'https://cache.ruby-lang.org/pub/ruby/4.0/ruby-4.0.10.tar.gz',
        'b53eef3371fa5d3e3b74340edcd015f06d5d8853968d4e539a5264fce41ed9f1'),
    'python.pkg': (
        'https://www.python.org/ftp/python/3.14.11/python-3.14.11-macos11.pkg',
        'ce89b7aaf6567e80fb08ff2e99626c5779ebf40cba81bcae477060a4b7eefbf9'),
    'node-v26.15.0-darwin-arm64.tar.xz': (
        'https://nodejs.org/dist/v26.15.0/node-v26.15.0-darwin-arm64.tar.xz',
        '301ba5407ac685098145d542eebcba79937595064d4b65a57a94321821c2cf1f'),
    'node-v26.15.0-darwin-x64.tar.xz': (
        'https://nodejs.org/dist/v26.15.0/node-v26.15.0-darwin-x64.tar.xz',
        '6ea62e191315c53c3151e0e28ea4bf7c170b72872774d34f9d7176b5f411aa22'),
}
LICENSES = Path(__file__).resolve().parent / 'script-runtime-licenses'
VERSIONS = {'node': 'v26.15.0', 'ruby': '4.0.10', 'python3': '3.14.11'}
RIDS = {'arm64': 'osx-arm64', 'x86_64': 'osx-x64'}


def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as f:
        for data in iter(lambda: f.read(1024 * 1024), b''):
            h.update(data)
    return h.hexdigest()


def run(*cmd, cwd=None):
    return subprocess.check_output(cmd, cwd=cwd, text=True).strip()


def write_json(path, data):
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + '\n')


def dependencies(file):
    return [line.strip().split(' (compatibility version')[0]
            for line in run('/usr/bin/otool', '-L', file).splitlines() if line.startswith('\t')]


def system(path):
    return path.startswith(('/usr/lib/', '/System/Library/'))


def record(target, tool, source, archives, arch):
    binaries = [p for p in target.rglob("*") if is_macho(p)]
    if not binaries or any(p.is_symlink() for p in target.rglob("*")):
        raise ValueError(f"Unexpected runtime contents in {target}")
    for file in binaries:
        if run('/usr/bin/lipo', '-archs', file) != arch:
            raise ValueError(file)
        for dep in dependencies(file):
            if system(dep):
                continue
            if dep == '@rpath/' + file.name:
                continue
            if not dep.startswith('@loader_path/'):
                raise ValueError((file, dep))
            lib = (file.parent / dep[len('@loader_path/'):]).resolve(strict=True)
            lib.relative_to(target.resolve())
    versions = re.findall(r'\bminos (\d+(?:\.\d+)*)', run('/usr/bin/otool', '-l', *binaries))
    minimum = max(versions, key=lambda v: tuple(map(int, v.split('.'))))
    write_json(target / 'RUNTIME.json', {
        'version': VERSIONS[tool], 'source_executable_sha256': digest(source),
        'archives': [{'url': PINS[name][0], 'sha256': PINS[name][1]} for name in archives],
        'architecture': arch, 'minimumOSVersion': minimum,
        'files': [{'path': str(f.relative_to(target)), 'sha256': digest(f)}
                  for f in sorted(target.rglob('*')) if f.is_file()]})
    print(tool, VERSIONS[tool], minimum, flush=True)


def python_runtime(work, target, arch):
    src = work / 'Versions/3.14'
    main = src / 'Resources/Python.app/Contents/MacOS/Python'
    stdlib = 'lib/python3.14'
    shutil.copytree(src / stdlib, target / stdlib, ignore=shutil.ignore_patterns(
        '__pycache__', '*.pyc', 'site-packages', 'test', 'tests', 'idlelib', 'ensurepip',
        'turtledemo', 'config-3.14-darwin', 'lib-dynload', 'tkinter'))
    shutil.copyfile(src / stdlib / 'LICENSE.txt', target / 'LICENSE.Python.txt')
    shutil.copyfile(work / 'Resources/License.rtf', target / 'LICENSE.Python-installer.rtf')
    for name in ('ncurses', 'OpenSSL', 'zstd'):
        shutil.copyfile(LICENSES / (name + '.txt'), target / ('LICENSE.' + name + '.txt'))
    prefix = '/Library/Frameworks/Python.framework/Versions/3.14/'
    mapping = {main: target / 'bin/python3', src / 'Python': target / 'lib/Python'}
    for ext in sorted((src / stdlib / 'lib-dynload').glob('*.so')):
        if not ext.name.startswith('_tkinter.'):
            mapping[ext] = target / ext.relative_to(src)
    for lib in ('libcrypto.3', 'libssl.3', 'libpanel.6', 'libncurses.6', 'libzstd.1'):
        path = 'lib/' + lib + '.dylib'
        mapping[src / path] = target / path
    for original, dest in mapping.items():
        dest.parent.mkdir(parents=True, exist_ok=True)
        run('/usr/bin/lipo', original, '-thin', arch, '-output', dest)
        changes = []
        if dest.parent == target / 'lib':
            changes.extend(['-id', '@rpath/' + dest.name])
        for dep in dependencies(dest):
            if system(dep):
                continue
            if not dep.startswith(prefix):
                raise ValueError(dep)
            lib = src / dep[len(prefix):]
            if lib.resolve() == original.resolve():
                continue
            changes.extend(['-change', dep, '@loader_path/' + os.path.relpath(mapping[lib], dest.parent)])
        if changes:
            run('/usr/bin/install_name_tool', *changes, dest)
        run('/usr/bin/codesign', '-f', '-s', '-', dest)
    record(target, 'python3', main, ['python.pkg'], arch)


def node_runtime(cache, work, target, arch):
    cpu = 'x64' if arch == 'x86_64' else arch
    package = f"node-{VERSIONS['node']}-darwin-{cpu}"
    archive = package + '.tar.xz'
    run('/usr/bin/tar', 'xf', cache / archive, package + '/bin/node', package + '/LICENSE', cwd=work)
    (target / 'bin').mkdir(parents=True)
    main = work / package / 'bin/node'
    shutil.copy2(main, target / 'bin/node')
    shutil.copyfile(work / package / 'LICENSE', target / 'LICENSE.Node.txt')
    record(target, 'node', main, [archive], arch)


def ruby_runtime(cache, work, target, arch):
    package = 'portable-ruby/' + VERSIONS['ruby']
    archive = 'ruby-' + arch + '.tar.gz'
    run('/usr/bin/tar', 'xf', cache / archive, package + '/bin/ruby', package + '/lib/ruby/4.0.0',
        package + '/COPYING', package + '/COPYING.ja', cwd=work)
    (target / 'bin').mkdir(parents=True)
    main = work / package / 'bin/ruby'
    shutil.copy2(main, target / 'bin/ruby')
    # The portable Intel bottle has an unsigned executable. Only the
    # temporary staged copy is writable during local code signing.
    if arch == 'x86_64':
        executable = target / 'bin/ruby'
        executable.chmod(0o755)
        sign_local_binary(executable)
        executable.chmod(main.stat().st_mode & 0o777)
    shutil.copytree(work / package / 'lib/ruby/4.0.0', target / 'lib/ruby/4.0.0')
    if not (target / 'lib/ruby/4.0.0' / (arch + '-darwin20')).is_dir():
        raise ValueError('Ruby architecture directory missing')
    for name in ('COPYING', 'COPYING.ja', 'BSDL', 'LEGAL'):
        base = package if name.startswith('COPYING') else 'ruby-' + VERSIONS['ruby']
        shutil.copyfile(work / base / name, target / ('LICENSE.Ruby.' + name))
    for name in ('libyaml', 'OpenSSL'):
        shutil.copyfile(LICENSES / (name + '.txt'), target / ('LICENSE.' + name + '.txt'))
    record(target, 'ruby', main, [archive, 'ruby-source.tar.gz'], arch)


def prepare(cache, output):
    for filename, (_, expected) in PINS.items():
        if digest(cache / filename) != expected:
            raise ValueError('SHA-256 mismatch: ' + filename)
    output.mkdir(parents=True)
    with tempfile.TemporaryDirectory(dir=output) as directory:
        work = Path(directory)
        run('/usr/bin/xar', '-xf', cache / 'python.pkg', 'Python_Framework.pkg/Payload', 'Resources/License.rtf', cwd=work)
        run('/usr/bin/tar', 'xf', 'Python_Framework.pkg/Payload', './Versions/3.14/Python',
            './Versions/3.14/Resources/Python.app/Contents/MacOS/Python', './Versions/3.14/lib', cwd=work)
        for arch, rid in RIDS.items():
            node_runtime(cache, work, output / 'node' / rid, arch)
            ruby_work = work / rid
            ruby_work.mkdir()
            prefix = 'ruby-' + VERSIONS['ruby']
            run('/usr/bin/tar', 'xf', cache / 'ruby-source.tar.gz', prefix + '/LEGAL', prefix + '/BSDL', cwd=ruby_work)
            ruby_runtime(cache, ruby_work, output / 'ruby' / rid, arch)
            python_runtime(work, output / 'python' / rid, arch)


def platform_info(directory):
    versions = []
    for arch, rid in RIDS.items():
        folder = directory / rid
        info = json.loads((folder / 'RUNTIME.json').read_text())
        if info['architecture'] != arch:
            raise ValueError(f'Incorrect CPU in {folder}')
        versions.append(info['minimumOSVersion'])
        files = {str(f.relative_to(folder)): digest(f) for f in folder.rglob('*')
                 if f.is_file() and f != folder / 'RUNTIME.json'}
        if files != {entry['path']: entry['sha256'] for entry in info['files']}:
            raise ValueError(f'Runtime files differ in {folder}')
    return {'architectures': list(RIDS), 'minimumOSVersion': max(
        versions, key=lambda v: tuple(map(int, v.split('.'))))}
