#!/usr/bin/env python3
"""Exercise the built Minato SHIOLINK process with only a synthetic dictionary."""

import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


EXAMPLE = Path(__file__).resolve().parent / "example"


def request(serial, event, *, method="GET", charset="UTF-8", refs=()):
    headers = [f"*S:{serial}", f"{method} SHIORI/3.0", f"ID: {event}", f"Charset: {charset}"]
    headers.extend(f"Reference{i}: {value}" for i, value in enumerate(refs))
    return ("\r\n".join(headers) + "\r\n\r\n").encode(charset)


def run(binary, master, requests, *, unload=True):
    wire = f"*L:{master}/\r\n".encode() + b"".join(requests)
    if unload:
        wire += b"*U:\r\n"
    result = subprocess.run([binary], input=wire, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=15)
    if result.returncode:
        raise AssertionError(result.stderr.decode(errors="replace"))
    responses = result.stdout.split(b"\r\n\r\n")
    assert len(responses) == len(requests) + 1 and responses[-1] == b"", result.stdout
    for index, response in enumerate(responses[:-1], start=1):
        assert response.startswith(f"*S:{index}\r\nSHIORI/3.0 ".encode()), response
    return responses[:-1]


def contains(response, expected):
    assert expected in response, response


def main(binary):
    with tempfile.TemporaryDirectory(prefix="ourin-minato-synthetic-", dir="/private/tmp") as root:
        master = Path(root) / "試験ゴースト" / "ghost/master"
        shutil.copytree(EXAMPLE, master)
        responses = run(binary, master, [
            request(1, "version"),
            request(2, "OnBoot"),
            request(3, "OnMouseDoubleClick"),
            request(4, "OnOurinEcho", charset="CP932", refs=("日本語",)).replace(b"Charset: CP932", b"Charset: Shift_JIS"),
            request(5, "OnOurinUnsupportedSaori"),
            request(6, "OnNotifyExample", method="NOTIFY"),
            request(7, "OnClose"),
        ])
        contains(responses[0], b"Value: 0.5.0")
        contains(responses[1], "起動しました".encode())
        contains(responses[2], "選択しました".encode())
        contains(responses[3], "日本語".encode())
        contains(responses[4], "macOS版MinatoはWindows SAORI DLLを実行できません".encode())
        contains(responses[5], b"SHIORI/3.0 204 No Content")
        contains(responses[6], "終了します".encode())
        assert isinstance(json.loads((master / "save.json").read_text()), dict)

        config = master / "config.toml"
        config.write_text(config.read_text().replace('"UTF-8"', '"Shift_JIS"'))
        response, = run(binary, master, [request(1, "OnBoot")])
        contains(response, b"Charset: Shift_JIS")
        contains(response, "起動しました".encode("CP932"))

        nested = Path(root) / "nested" / "ghost/master/engine"
        shutil.copytree(EXAMPLE, nested)
        boot, close = run(binary, nested, [request(1, "OnBoot"), request(2, "OnClose")], unload=False)
        contains(boot, "起動しました".encode())
        contains(close, "終了します".encode())
        assert (nested / "save.json").is_file() and not (nested.parent / "save.json").exists()
    print("Minato SHIOLINK synthetic fixture: UTF-8/CP932, root and nested lifecycle, save and unsupported SAORI passed")


if __name__ == "__main__":
    main(Path(sys.argv[1]).resolve())
