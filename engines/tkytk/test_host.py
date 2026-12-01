#!/usr/bin/env python3
"""Exercise the built host with Ourin-authored Lua dictionaries over SHIOLINK."""

import argparse
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


HERE = Path(__file__).resolve().parent
NO_CONTENT = b"SHIORI/3.0 204 No Content\r\n\r\n"
ERROR = b"SHIORI/3.0 500 Internal Server Error\r\n\r\n"


def request(event, *, reference=None, method="GET", charset="UTF-8"):
    frame = f"{method} SHIORI/3.0\r\nCharset: {charset}\r\nID: {event}\r\n"
    if reference is not None:
        frame += f"Reference0: {reference}\r\n"
    return (frame + "\r\n").encode(codec(charset))


def response(value, charset="UTF-8"):
    return f"SHIORI/3.0 200 OK\r\nCharset: {charset}\r\nValue: {value}\r\n\r\n".encode(codec(charset))


def codec(charset):
    return "cp932" if charset == "Shift_JIS" else "utf-8"


def serial(index):
    return f"*S:ticket-{index}\r\n".encode("ascii")


class HostTests(unittest.TestCase):
    executable = HERE.parents[1] / "build/engines/tkytk/tkytk-shiolink"

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="ourin-tkytk-test-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name) / "日本語の辞書"
        shutil.copytree(HERE / "example", self.root)

    def invoke(self, requests=(), *, finish=b"*U:\r\n", charset="UTF-8"):
        options = ["--load-path-charset", "CP932"] if charset == "Shift_JIS" else []
        wire = f"*L:{self.root}/\r\n".encode(codec(charset))
        wire += b"".join(serial(index) + frame for index, frame in enumerate(requests)) + finish
        result = subprocess.run([str(self.executable), *options], input=wire, capture_output=True, timeout=10)
        return result

    def expected(self, *frames):
        return b"".join(serial(index) + frame for index, frame in enumerate(frames))

    def test_round_trip_output_isolation_and_reload(self):
        first = self.invoke([request("version"), request("OnBoot"), request("OnEcho", reference="桜🌸"),
                             request("OnSecondChange", method="NOTIFY")])
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertEqual(first.stdout, self.expected(response("Lua 5.2/6"), response(r"\01\e"),
                                                     response("桜🌸"), NO_CONTENT))
        self.assertIn(b"fixture load output", first.stderr)
        self.assertIn(b"fixture request output", first.stderr)
        self.assertEqual((self.root / "counter.txt").read_text(), "1\n")
        second = self.invoke([request("OnBoot")], finish=b"")
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual(second.stdout, self.expected(response(r"\02\e")))
        self.assertEqual((self.root / "counter.txt").read_text(), "2\n")

    def test_cp932_only_decodes_the_load_path(self):
        charset = "Shift_JIS"
        result = self.invoke([request("OnEcho", reference="桜鈴", charset=charset)], charset=charset)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, self.expected(response("桜鈴", charset)))
        self.assertTrue((self.root / "counter.txt").is_file())

    def test_invalid_script_responses_are_bounded_and_recover(self):
        result = self.invoke([request(event) for event in ("Raise", "Malformed", "NoValue", "Framing", "OnBoot")])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, self.expected(ERROR, ERROR, ERROR, ERROR, response(r"\01\e")))

    def test_legacy_request_table_and_encoding_globals(self):
        program = r"""
function load()
    local value = "桜鈴"
    for _, charset in ipairs({"Shift_JIS", "EUC-JP", "ISO-2022-JP"}) do
        local encoded = assert(encoding(value, "UTF-8", charset))
        assert(encoded ~= value and conv_enc(encoded, charset, "UTF-8") == value)
    end
    assert(encoding("sample", "unsupported", "UTF-8") == nil)
    assert(encoding(string.char(255), "UTF-8", "UTF-8") == nil)
    return true
end
function request(wire)
    local frame = reqparse(wire)
    local value = frame.command .. " " .. frame.version
    if frame.Reference0 then
        value = value .. "|" .. assert(encoding(frame.Reference0, frame.Charset, "UTF-8"))
    end
    return "SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: " .. value .. "\r\n\r\n"
end
function unload() return true end
"""
        (self.root / "index.lua").write_text(program, encoding="utf-8")
        frames = [
            b"GET Version SHIORI/2.6\r\n\r\n",
            request("OnEcho", reference="桜: 鈴", charset="Shift_JIS"),
            b"NOTIFY SHIORI/3.0\r\nReference0: \r\nCharset: UTF-8\r\n\r\n",
            b"BROKEN\r\n\r\n",
            b"GET SHIORI/3.0\r\n\r\n",
        ]
        result = self.invoke(frames)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, self.expected(
            response("GET Version SHIORI/2.6"), response("GET SHIORI/3.0|桜: 鈴"),
            response("NOTIFY SHIORI/3.0|"), ERROR, response("GET SHIORI/3.0"),
        ))

    def test_incomplete_frame_runs_unload(self):
        result = self.invoke([request("OnBoot"), b"GET SHIORI/3.0\r\n"], finish=b"")
        self.assertEqual(result.returncode, 7, result.stderr)
        self.assertEqual(result.stdout, self.expected(response(r"\01\e"), b""))
        self.assertEqual((self.root / "counter.txt").read_text(), "1\n")

    def test_failed_load_cannot_reply_to_requests(self):
        for program in ("broken Lua }", "function load() return false end", "function load() end"):
            with self.subTest(program=program):
                (self.root / "index.lua").write_text(program, encoding="utf-8")
                result = self.invoke([request("version")])
                self.assertEqual(result.returncode, 5, result.stderr)
                self.assertEqual(result.stdout, b"")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--executable", type=Path, default=HostTests.executable)
    args, remaining = parser.parse_known_args()
    HostTests.executable = args.executable.resolve()
    unittest.main(argv=[__file__, *remaining])
