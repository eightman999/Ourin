"""Run in-tree DLL fixtures against the AppKit presenter in a disposable test process.

Usage: python3 -B dialog_flow.py PATH/ourin-dll-emulator PATH/OurinPanelTest
The second argument is the test binary built with DialogPanelTests.swift.
No Apple Events, Accessibility permission or input to other processes is used.
"""
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
import json
import re
import select
import struct
import subprocess
import sys
import tempfile
from guest_fixture import build_guest

U32 = struct.Struct("<I")
spec = spec_from_file_location("managed", Path(__file__).with_name("managed-test.py"))
managed = module_from_spec(spec)
spec.loader.exec_module(managed)


def word(pipe):
    if not select.select([pipe], [], [], 10)[0]:
        raise TimeoutError("Missing ODL1 reply")
    return U32.unpack(pipe.read(4))[0]


def string(pipe, limit):
    length = word(pipe)
    if length > limit:
        raise ValueError("Oversized ODL1 string")
    return pipe.read(length).decode("utf-8")


def run(helper, panel, kind, header, packet, expected, reply, expected_text=None):
    with subprocess.Popen([helper], stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0) as child:
        try:
            child.stdin.write(header + managed.frame(packet))
            if word(child.stdout) != 0 or word(child.stdout) != 0xffffffd0:
                raise ValueError("Missing dialog prompt")
            data = dict(source="fixture.dll", style=word(child.stdout),
                        caption=string(child.stdout, 512), message=string(child.stdout, 8192))
            if expected_text is not None and (data["caption"] != "桜鈴" or data["message"] != expected_text):
                raise ValueError("Unexpected TaskDialog text or paragraph order")
            output = subprocess.run([panel, "--wire"], input=json.dumps(data).encode(),
                                    stdout=subprocess.PIPE, check=True, timeout=12)
            answer = int(re.fullmatch(rb"PASS [^\n]+ -> (\d+)\n", output.stdout)[1])
            if answer != expected:
                raise ValueError("Unexpected default button")
            result, _ = child.communicate(U32.pack(answer) + managed.END, timeout=10)
            if child.returncode or result != managed.frame(reply) + managed.END:
                raise ValueError("The guest did not receive the AppKit choice")
            print(f"PASS {kind} -> {answer} -> guest result")
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()


def main(helper, panel):
    with tempfile.TemporaryDirectory(prefix="ourin-dialog-test-") as tmp:
        root = Path(tmp)
        for bits in (32, 64):
            guest = build_guest(root, bits, "taskdialog", "comctl32",
                                ["TaskDialog@32", "TaskDialogIndirect@16"], strings=True)
            header = guest[:8] + bytes([32]) + guest[9:]
            for packet, name, choice in [(b"Q", "TaskDialog", 8), (b"I", "TaskDialogIndirect", 7),
                                         (b"W", "TaskDialogIndirect RT_STRING", 7)]:
                run(helper, panel, f"x{bits} {name}", header, packet, choice, b"Y")
            for packet, paragraphs in [(b"c", ("補足情報", "注意事項")),
                                       (b"d", ("注意事項", "補足情報")),
                                       (b"e", ("A表Z", "末尾"))]:
                run(helper, panel, f"x{bits} TaskDialogIndirect {packet.decode()}", header, packet, 7, b"Y",
                    "\n\n".join(("質問", "確認しますか？", *paragraphs)))
            guest = build_guest(root, bits, "stringtable", "user32",
                                ["MessageBoxIndirectA@4", "MessageBoxIndirectW@4", "LoadStringA@16", "LoadStringW@16"],
                                strings=True)
            header = guest[:8] + bytes([32]) + guest[9:]
            run(helper, panel, f"x{bits} MessageBoxIndirectW RT_STRING", header, b"W", 6, b"Y")
        images = managed.compile_fixtures(root, modern=False)
        for kind, choice in [("DIALOG", 7), ("WPF", 2), ("VB", 5)]:
            header = managed.handshake(images["Framework", kind], 16 | 32)
            run(helper, panel, kind, header, managed.BOOT, choice, managed.OK + str(choice).encode() + b"\r\n\r\n")


if __name__ == "__main__":
    main(*sys.argv[1:])
