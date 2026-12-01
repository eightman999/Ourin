#!/usr/bin/env python3
"""Exercise the real Pasta runtime using only Ourin's synthetic dictionary."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import platform
import shutil
import subprocess
import tempfile


HERE = Path(__file__).resolve().parent


def call(serial, event, *, method='GET', version='3.0', reference=None):
    wire = (
        f'*S:{serial}\r\n{method} SHIORI/{version}\r\n'
        f'Charset: UTF-8\r\nSender: Ourin\r\nSecurityLevel: Local\r\nID: {event}\r\n'
    ).encode('utf-8')
    if reference is not None:
        wire += b'Reference0: ' + reference + b'\r\n'
    return wire + b'\r\n'


def frames(output, serials):
    packets = output.decode('utf-8').split('\r\n\r\n')
    assert len(packets) == len(serials) + 1 and packets[-1] == '', packets
    responses = []
    for serial, packet in zip(serials, packets):
        echo, status, *fields = packet.split('\r\n')
        assert echo == '*S:' + str(serial), echo
        assert status.startswith('SHIORI/3.0 '), status
        headers = dict(line.split(': ', 1) for line in fields)
        responses.append((int(status.split(' ')[1]), headers))
    return responses


def fixture(master, suffix):
    shutil.copytree(HERE / 'fixture/ghost/master', master)
    script = master / 'dic/lifecycle.pasta'
    contents = script.read_text(encoding='utf-8')
    script.write_text(contents.replace('試験。', f'試験{suffix}。'), encoding='utf-8')


def run_child(command, master, suffix, unload):
    load = f'*L:{master}\r\n'.encode('utf-8')
    wire = load + b''.join([
        call(1, 'version'),
        call(2, 'OnInitialize', method='NOTIFY'),
        call(3, 'OnBoot', reference='風景😀'.encode()),
        call(4, 'OnBoot', reference=b'\xff'),
        call(5, 'version', version='2.6'),
        call(6, 'OnClose'),
    ])
    result = subprocess.run(command, input=wire + unload, capture_output=True, timeout=15)
    assert result.returncode == 0, result.stderr.decode('utf-8', errors='replace')
    responses = frames(result.stdout, range(1, 7))
    assert [status for status, _ in responses] == [204, 204, 200, 500, 400, 200], responses
    assert 'Value' not in responses[1][1], responses[1]
    assert '桜鈴のPasta起動試験' + suffix + '。' in responses[2][1]['Value']
    assert '桜鈴のPasta終了試験' + suffix + '。' in responses[5][1]['Value']


def kernel_probe(temp, executable_arch):
    module = temp / 'probe-"📎\\' / 'GhOsT/MaStEr/engine/subdirectory'
    module.mkdir(parents=True)
    master = module.parent.parent
    shell = master.parent.parent / 'shell'
    shell.mkdir()
    (shell / 'shell.txt').write_text('shell')
    (master / 'outside-module.txt').write_text('master')
    (module / 'allowed.txt').write_text('module')
    outside = temp / 'outside.txt'
    outside.write_text('outside canary')
    (module / 'outside-link').symlink_to(outside)
    binary = temp / 'pasta-sandbox-probe'
    arch = executable_arch or platform.machine()
    subprocess.run(['/usr/bin/clang++', '-std=c++17', '-O2', '-Wall', '-Wextra', '-Werror',
                    '-arch', arch, '-mmacosx-version-min=13.0',
                    str(HERE / 'test_sandbox.cpp'), str(HERE / 'sandbox.cpp'), '-o', str(binary)],
                   check=True, timeout=30)
    dylib = module / 'executable-canary.dylib'
    subprocess.run(['/usr/bin/clang', '-arch', arch, '-mmacosx-version-min=13.0',
                    '-dynamiclib', '-x', 'c', '-', '-o', str(dylib)],
                   input=b'int ourin_test_canary(void) { return 1; }\n', check=True, timeout=30)
    command = [str(binary)]
    if executable_arch:
        command = ['/usr/bin/arch', '-' + executable_arch, *command]
    subprocess.run([*command, '--preflight', str(dylib)], check=True, timeout=12)
    with outside.open('rb') as canary:
        fd = canary.fileno()
        result = subprocess.run([*command, str(module), str(outside), str(fd)], pass_fds=(fd,),
                                text=True, capture_output=True, timeout=12)
    assert result.returncode == 0 and result.stdout.startswith('PASS: Pasta Seatbelt'), result.stderr
    assert (module / 'written.txt').read_text() == 'ok'
    assert outside.read_text() == 'outside canary'
    print(result.stdout.strip())


def test(products, executable_arch):
    command = [str(products / 'pasta-shiolink'), '--library', str(products / 'libpasta.dylib')]
    if executable_arch:
        command = ['/usr/bin/arch', '-' + executable_arch, *command]
    with tempfile.TemporaryDirectory(prefix='ourin-pasta-test-') as temporary:
        temp = Path(temporary).resolve()
        first = temp / '桜-甲😀' / 'ghost/master'
        second = temp / '桜-乙😀' / 'ghost/master/engine/nested'
        fixture(first, '甲')
        fixture(second, '乙')
        alias = temp / 'nested-alias'
        alias.symlink_to(second, target_is_directory=True)
        with ThreadPoolExecutor(max_workers=2) as pool:
            active = [pool.submit(run_child, command, first, '甲', b'*U:\r\n'),
                      pool.submit(run_child, command, alias, '乙', b'')]
            for result in active:
                result.result()
        for master in (first, second):
            assert any((master / 'profile/pasta/cache/lua').rglob('*.lua')), 'Pasta cache was not saved'

        invalid_path = subprocess.run(command, input=b'*L:relative\r\n', capture_output=True, timeout=10)
        assert invalid_path.returncode == 4 and invalid_path.stdout == b''
        outside_layout = subprocess.run(command, input=f'*L:{temp}/\r\n'.encode(), capture_output=True, timeout=10)
        assert outside_layout.returncode == 4 and outside_layout.stdout == b''
        foreign = temp / 'libpasta.dylib'
        shutil.copyfile(products / 'libpasta.dylib', foreign)
        wrong_library = subprocess.run([*command[:-1], str(foreign)], capture_output=True, timeout=10)
        assert wrong_library.returncode == 3 and wrong_library.stdout == b''
        invalid_request = subprocess.run(
            command, input=f'*L:{first}/\r\n*S:oversize\r\n'.encode('utf-8') + (1_048_577 * b'a'),
            capture_output=True, timeout=10)
        assert invalid_request.returncode == 7 and invalid_request.stdout == b'*S:oversize\r\n'
        kernel_probe(temp, executable_arch)
    print('PASS: two Pasta processes, UTF-8, version/NOTIFY/boot/close, rejected input, unload and EOF')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('products', type=Path)
    parser.add_argument('--arch', choices=['arm64', 'x86_64'])
    args = parser.parse_args()
    test(args.products.resolve(), args.arch)
