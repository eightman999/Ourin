#!/usr/bin/python3 -I
"""Offline IPC peer for the GhostSpeaker integration test. No sound or network."""

import json
from pathlib import Path
import sys


def main():
    folder = Path(__file__).resolve().parent
    with (folder / "worker-events.jsonl").open("a", encoding="utf-8") as events:
        for line in sys.stdin:
            command = json.loads(line)
            tag = command if isinstance(command, str) else next(iter(command))
            response = "Ok"
            record = {"method": tag}
            if tag == "Init":
                assert Path(command[tag]["dll_dir"]).resolve() == folder
            elif tag == "GetEngineStatus":
                response = {"EngineStatus": {key: {} for key in (
                    "speakers_info", "connection_status", "engine_paths", "engine_auto_start"
                )}}
            elif tag == "PopDialog":
                response = {"Dialog": {"message": None}}
            elif tag == "SpeakAsync":
                record["expected"] = command[tag] == {"ghost_name": "桜", "text": r"\0音声テスト\e"}
            elif tag not in ("GracefulShutdown", "Shutdown"):
                response = {"Error": {"message": "Unsupported test command"}}
            print(json.dumps(record), file=events, flush=True)
            print(json.dumps(response), flush=True)
            if tag in ("GracefulShutdown", "Shutdown"):
                break


if __name__ == "__main__":
    main()
