#!/usr/bin/env python3
"""CrossOver 上の SSP に SSTP を送り、SSTP 応答と SSP が栞へ送った SHIORI 要求を記録する。

前提:
  - ボトル ourin-ssp-oracle で SSP が起動し、検証用ゴースト（ghost/oracle、栞は oracle_shiori.dll）が
    表示されていること。手順は README.md にある。

使い方:
  python3 tools/ssp-oracle/sstp_oracle.py record [--only ID ...]

ケースは sstp_cases.py にある。結果は OurinTests/Fixtures/ssp-oracle/sstp_oracle.json に書く。
"""
from __future__ import annotations

import argparse
import json
import os
import re
import socket
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from sstp_cases import CASES, NOISE_EVENTS, NOISE_PREFIXES  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
FIXTURE = ROOT / "OurinTests/Fixtures/ssp-oracle/sstp_oracle.json"
BOTTLE = os.environ.get("OURIN_ORACLE_BOTTLE", "ourin-ssp-oracle")
BOTTLE_C = Path.home() / f"Library/Application Support/CrossOver/Bottles/{BOTTLE}/drive_c"
LOG = BOTTLE_C / "oracle/shiori_log.txt"
RESPOND = BOTTLE_C / "oracle/respond"


def send_raw(raw: bytes, timeout: float = 15.0) -> bytes:
    s = socket.create_connection(("127.0.0.1", 9801), timeout=timeout)
    s.sendall(raw)
    try:
        s.shutdown(socket.SHUT_WR)
    except OSError:
        pass
    data = b""
    try:
        while True:
            chunk = s.recv(65536)
            if not chunk:
                break
            data += chunk
    except socket.timeout:
        data += b"\r\n[[timeout]]"
    s.close()
    return data


def parse_message(text: str) -> dict:
    """SSTP・SHIORI の要求／応答を、開始行・ヘッダ（順序つき）・本文に分ける。"""
    head, _, body = text.partition("\r\n\r\n")
    lines = head.split("\r\n")
    start = lines[0] if lines else ""
    headers = []
    for line in lines[1:]:
        if not line:
            continue
        name, sep, value = line.partition(":")
        if sep:
            headers.append([name.strip(), value[1:] if value.startswith(" ") else value])
        else:
            headers.append([line, None])
    return {"startLine": start, "headers": headers, "body": body}


def read_log_entries(offset: int) -> list[dict]:
    if not LOG.exists():
        return []
    data = LOG.read_bytes()[offset:].decode("utf-8", errors="replace")
    parts = re.split(r"=====(REQ|RES|LOAD|UNLOAD) (\d+)(?: \d+)?=====\r\n", data)
    entries = []
    for i in range(1, len(parts) - 2, 3):
        kind, seq, payload = parts[i], int(parts[i + 1]), parts[i + 2]
        if payload.endswith("\r\n"):
            payload = payload[:-2]
        entries.append({"kind": kind, "seq": seq, "raw": payload})
    return entries


def shiori_requests(entries: list[dict], wanted: str = "") -> list[dict]:
    out = []
    for e in entries:
        if e["kind"] != "REQ":
            continue
        msg = parse_message(e["raw"])
        ident = next((v for k, v in msg["headers"] if k == "ID"), None) or ""
        # 雑音を除く: 定期イベント・マウス操作、および小文字で始まるリソース取得（sakura.defaultx 等）。
        if ident in NOISE_EVENTS or ident.startswith(NOISE_PREFIXES) or (ident[:1].islower() and ident != wanted):
            continue
        out.append({"startLine": msg["startLine"], "headers": msg["headers"]})
    return out


def event_of(raw: str) -> str:
    m = re.search(r"^Event: (.*?)\r?$", raw, re.M)
    return m.group(1) if m else ""


def prepare_responses(responses: dict[str, str]) -> None:
    RESPOND.mkdir(parents=True, exist_ok=True)
    for f in RESPOND.iterdir():
        f.unlink()
    for event, wire in responses.items():
        (RESPOND / f"{event}.txt").write_bytes(wire.encode("utf-8"))


def run_case(case: dict) -> dict:
    prepare_responses(case.get("shioriResponses", {}))
    offset = LOG.stat().st_size if LOG.exists() else 0
    raw = case["request"]
    encoding = case.get("encoding", "utf-8")
    sent = raw.encode(encoding)
    response = send_raw(sent)
    time.sleep(case.get("settle", 1.2))
    entries = read_log_entries(offset)
    resp_text = response.decode(case.get("responseEncoding", encoding), errors="replace")
    return {
        "id": case["id"],
        "category": case["category"],
        "note": case.get("note", ""),
        "request": raw,
        "requestEncoding": encoding,
        "shioriResponses": case.get("shioriResponses", {}),
        "sstpResponse": parse_message(resp_text),
        "sstpResponseRaw": resp_text,
        "shioriRequests": shiori_requests(entries, wanted=event_of(raw)),
    }


# --- 公開してよい形に整える -------------------------------------------------------
# 記録には、記録した Mac の情報（フォント一覧・CPU・メモリ・画面・壁紙のパスなど）が混ざる。
# テストが使わない値は伏せ字にし、空かどうかと Reference の数だけを残す。
BOOT_KEEP_VALUES = {
    "version", "OnInitialize", "ownerghostname", "basewareversion", "capability", "OnNotifySelfInfo",
    "OnNotifyBalloonInfo", "OnNotifyShellInfo", "OnLanguageChange", "OnFirstBoot", "OnBoot",
    "installedsakuraname", "installedkeroname", "installedghostname", "installedballoonname",
    "installedshellname", "ghostpathlist", "balloonpathlist", "pluginpathlist",
}
# 値ではなく形（数字の桁）だけを比べるケース。数字を 9 に置き換えて保存する。
DIGIT_SHAPE_CASES = {
    "raise_env_time_shapes", "raise_env_screen", "raise_env_exh",
    "env_text_time_shapes", "env_text_screen", "env_text_exh",
}


def _redact_refs(headers: list, keep: bool) -> list:
    out = []
    for name, value in headers:
        if not keep and name and name.startswith("Reference") and value:
            value = "(redacted)"
        out.append([name, value])
    return out


def sanitize_boot(requests: list[dict]) -> list[dict]:
    result = []
    for r in requests:
        ident = next((v for k, v in r["headers"] if k == "ID"), None)
        result.append({**r, "headers": _redact_refs(r["headers"], ident in BOOT_KEEP_VALUES)})
    return result


def sanitize_case(case: dict) -> dict:
    case = dict(case)
    if case["id"].startswith("property_"):
        reqs = []
        for r in case["shioriRequests"]:
            ident = next((v for k, v in r["headers"] if k == "ID"), None)
            if ident == "OnOracleProp":
                r = {**r, "headers": [[k, "(value)" if k and k.startswith("Reference") and v else v]
                                      for k, v in r["headers"]]}
            reqs.append(r)
        case["shioriRequests"] = reqs
    if case["id"] in DIGIT_SHAPE_CASES:
        case["shioriRequests"] = [{**r, "headers": [[k, re.sub(r"[0-9]", "9", v) if k and k.startswith("Reference") and v else v]
                                                    for k, v in r["headers"]]} for r in case["shioriRequests"]]
    return case


def sanitize(args) -> None:
    data = json.loads(FIXTURE.read_text(encoding="utf-8"))
    data["cases"] = [sanitize_case(c) for c in data["cases"]]
    FIXTURE.write_text(json.dumps(data, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    boot = ROOT / "OurinTests/Fixtures/ssp-oracle/boot_sequence.json"
    if boot.exists():
        b = json.loads(boot.read_text(encoding="utf-8"))
        b["requests"] = sanitize_boot(b["requests"])
        boot.write_text(json.dumps(b, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    print("sanitized fixtures")


def record(args) -> None:
    existing = {}
    if FIXTURE.exists() and args.only:
        existing = {c["id"]: c for c in json.loads(FIXTURE.read_text(encoding="utf-8"))["cases"]}
    version = send_raw(b"EXECUTE SSTP/1.1\r\nSender: ourin-oracle\r\nCommand: GetVersion\r\nCharset: UTF-8\r\n\r\n")
    results = dict(existing)
    for case in CASES:
        if args.only and case["id"] not in args.only:
            continue
        result = run_case(case)
        results[case["id"]] = result
        status = result["sstpResponse"]["startLine"]
        events = [next((v for k, v in r["headers"] if k == "ID"), "?") for r in result["shioriRequests"]]
        print(f"{case['id']}: {status} shiori={events}", flush=True)
    ordered = [sanitize_case(results[c["id"]]) for c in CASES if c["id"] in results]
    prepare_responses({})
    FIXTURE.parent.mkdir(parents=True, exist_ok=True)
    FIXTURE.write_text(json.dumps({
        "reference": {
            "product": version.decode("utf-8", errors="replace").split("\r\n\r\n")[1].strip(),
            "ghost": "tools/ssp-oracle ghost 'OracleGhost' (sakura.name Oracle, kero.name OracleKero) with oracle_shiori.dll",
            "transport": "TCP 127.0.0.1:9801",
        },
        "cases": ordered,
    }, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    print(f"wrote {len(ordered)} cases -> {FIXTURE.relative_to(ROOT)}")


def boot(args) -> None:
    """起動時の SHIORI 要求列（LOAD から最初の OnBoot 系まで）を fixture に書く。"""
    entries = read_log_entries(0)
    reqs = []
    for e in entries:
        if e["kind"] == "REQ":
            msg = parse_message(e["raw"])
            reqs.append({"startLine": msg["startLine"], "headers": msg["headers"]})
    out = ROOT / "OurinTests/Fixtures/ssp-oracle/boot_sequence.json"
    cut = []
    for r in reqs:
        cut.append(r)
        ident = next((v for k, v in r["headers"] if k == "ID"), None)
        if ident in ("OnBoot", "OnFirstBoot", "OnGhostChanged"):
            break
    out.write_text(json.dumps({"requests": sanitize_boot(cut)}, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    print(f"wrote {len(cut)} boot requests -> {out.relative_to(ROOT)}")


def main() -> None:
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("record")
    r.add_argument("--only", nargs="*")
    r.set_defaults(func=record)
    sub.add_parser("boot").set_defaults(func=boot)
    sub.add_parser("sanitize").set_defaults(func=sanitize)
    args = p.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
