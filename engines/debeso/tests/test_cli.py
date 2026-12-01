"""Run the debeso command helper against temporary SQLite 2 fixtures."""

from contextlib import contextmanager
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import unittest

HELPER = Path(sys.argv.pop(1)).resolve()
TEST_TIMEOUT = 5


def frame(*arguments):
    return "Q" + "".join("\t" + argument.encode("utf-8").hex() for argument in arguments)


class DebesoTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="ourin-debeso-tests-")
        self.addCleanup(scratch.cleanup)
        self.directory = Path(scratch.name)
        self.master = self.directory / "fixture" / "ghost" / "master"
        self.saori = self.master / "saori"
        self.saori.mkdir(parents=True)
        self.database = self.saori / "debeso.db"
        self.database.touch()

    def launch(self, data=""):
        return subprocess.run(
            [str(HELPER), "--ghost-root", str(self.master)], input=data, text=True,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False, timeout=TEST_TIMEOUT,
            env={"LANG": "en_US.UTF-8", "TMPDIR": str(self.directory)},
        )

    @contextmanager
    def session(self):
        process = subprocess.Popen(
            [str(HELPER), "--ghost-root", str(self.master)], stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            env={"LANG": "en_US.UTF-8", "TMPDIR": str(self.directory)},
        )
        try:
            def read_response():
                self.assertTrue(select.select([process.stdout], [], [], TEST_TIMEOUT)[0], "helper response timed out")
                line = process.stdout.readline()
                self.assertTrue(line)
                return json.loads(line)

            ready = read_response()
            self.assertEqual(ready, {"ready": True})

            def send(command):
                process.stdin.write(command + "\n")
                process.stdin.flush()
                return read_response()

            yield send
            process.stdin.close()
            self.assertEqual(process.wait(timeout=TEST_TIMEOUT), 0, process.stderr.read())
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=TEST_TIMEOUT)
            for pipe in (process.stdin, process.stdout, process.stderr):
                pipe.close()

    def assert_reply(self, send, expected_result, expected_values, *args):
        self.assertEqual(send(frame(*args)), {
            "status": 200, "result": expected_result, "values": expected_values,
        })

    def assert_sql_error(self, reply):
        self.assertEqual(reply["status"], 200)
        self.assertLess(int(reply["result"]), 0)
        self.assertTrue(reply["values"][0])

    def seed(self, send):
        self.assert_reply(send, "0", [], "CREATE TABLE Poesy(ID INTEGER PRIMARY KEY, 作者 TEXT, text TEXT)")
        texts = ["异体字\ue000", "诗と俳句", "第二行"]
        for index, text in enumerate(texts):
            self.assert_reply(send, "0", [], f"INSERT INTO Poesy VALUES ({index + 1}, '作者{index + 1}', '{text}')")
        return texts

    def test_version_query_modes_utf8_and_persistence(self):
        with self.session() as send:
            self.assertEqual(send("V"), {"status": 200, "result": "0", "values": []})
            self.assert_reply(send, "0", [])
            self.assert_reply(send, "0", [], "", "")
            texts = self.seed(send)
            self.assert_reply(send, "3", ["作者1", "作者2", "作者3"], "-f", "SELECT 作者, text FROM Poesy ORDER BY ID",)
            self.assert_reply(send, "\x01".join(texts), [], "-f -j", "SELECT text FROM Poesy ORDER BY ID")
            self.assert_reply(send, "作者1\x01" + texts[0], [], "-j", "SELECT 作者, text FROM Poesy WHERE ID=1")
            self.assert_reply(send, "1", [texts[1]], "SELECT text FROM Poesy WHERE ID=(SELECT MAX(ID)-1 FROM Poesy)", "")
            result = send(frame("-r", "SELECT 作者, text FROM Poesy"))
            self.assertEqual(result["result"], "1")
            self.assertIn(result["values"], [[f"作者{i+1}", text] for i, text in enumerate(texts)])
            self.assert_reply(send, "0", [], "-f", "SELECT text FROM Poesy WHERE ID=0")
            self.assert_reply(send, "", [], "-j", "SELECT text FROM Poesy WHERE ID=0")
            self.assert_reply(send, "0", [], "BEGIN")
            self.assert_reply(send, "0", [], "DELETE FROM Poesy WHERE ID=3")
            self.assert_reply(send, "0", [], "ROLLBACK")
        with self.session() as send:
            self.assert_reply(send, "1", ["3"], "SELECT count(*) FROM Poesy")

    def test_invalid_frame_and_sql_leave_previous_data_intact(self):
        with self.session() as send:
            for malformed in ("INVALID", "Q\t0", "Q\t00", "Q\t6g", "Q\t00\t\t", frame("-Z", "SELECT 1")):
                self.assertEqual(send(malformed)["status"], 400)
            self.seed(send)
            self.assert_sql_error(send(frame("UPDATE Poesy SET text='changed'; DELETE FROM Poesy")))
            self.assert_sql_error(send(frame("SELECT missing FROM Poesy")))
            self.assert_reply(send, "1", ["诗と俳句"], "SELECT text FROM Poesy WHERE ID=2; -- trailing comment")
            self.assert_reply(send, "1", ["a;b"], "SELECT 'a;b'; /* comment */")

    def test_schema_change_in_another_connection_keeps_the_first_query_usable(self):
        with self.session() as reader:
            self.seed(reader)
            query = ("-f", "SELECT 作者 FROM Poesy ORDER BY ID")
            authors = ["作者1", "作者2", "作者3"]
            self.assert_reply(reader, "3", authors, *query)
            with self.session() as writer:
                self.assert_reply(writer, "0", [], "CREATE TABLE Others(value TEXT)")
            self.assert_reply(reader, "3", authors, *query)

    def test_external_database_operations_are_denied(self):
        with self.session() as send:
            self.seed(send)
            self.assert_sql_error(send(frame("ATTACH DATABASE 'outside.db' AS external")))
            self.assert_sql_error(send(frame("PRAGMA writable_schema=ON")))
            self.assert_reply(send, "1", ["3"], "SELECT count(*) FROM Poesy")
        self.assertFalse((self.directory / "outside.db").exists())

    def test_expensive_query_is_interrupted_and_session_remains_usable(self):
        with self.session() as send:
            self.assert_reply(send, "0", [], "CREATE TABLE rows(id INTEGER)")
            for item in range(20):
                self.assert_reply(send, "0", [], f"INSERT INTO rows VALUES ({item})")
            tables = ", ".join(f"rows AS r{item}" for item in range(8))
            reply = send(frame(f"SELECT count(*) FROM {tables} WHERE r0.id + r1.id + r7.id > 0"))
            self.assert_sql_error(reply)
            self.assertEqual(reply["result"], "-9")
            self.assert_reply(send, "1", ["20"], "SELECT count(*) FROM rows")

    def test_rejects_unsafe_or_missing_database(self):
        outside = self.directory / "outside.db"
        outside.write_text("outside database marker")
        self.database.unlink()
        self.assertEqual(json.loads(self.launch().stdout)["ready"], False)
        self.database.symlink_to(outside)
        self.assertEqual(json.loads(self.launch().stdout)["ready"], False)
        self.database.unlink()
        os.link(outside, self.database)
        self.assertEqual(json.loads(self.launch().stdout)["ready"], False)
        self.database.unlink()
        self.database.touch()
        (self.saori / "debeso.db-journal").symlink_to(outside)
        self.assertEqual(json.loads(self.launch().stdout)["ready"], False)
        self.assertEqual(outside.read_text(), "outside database marker")

    def test_request_limit_closes_connection(self):
        result = self.launch("Q\t" + "aa" * (33 * 1024) + "\n")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertEqual(result.stdout.splitlines(), ['{"ready":true}'])


if __name__ == "__main__":
    unittest.main()
