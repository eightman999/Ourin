#!/usr/bin/env python3
"""公式 yaya.dll（SSP 同梱）を CrossOver 上で実行し、YAYA ケースの正解データを作る。

使い方:
  python3 tools/ssp-oracle/yaya_oracle.py record   # SSP 側の値を記録して fixture を書く
  python3 tools/ssp-oracle/yaya_oracle.py compare  # fixture と Ourin の yaya_core を比べる

record には CrossOver のボトル（既定: ourin-ssp-oracle）と、そこに展開した SSP が必要。
compare は yaya_core/build/yaya_core だけで動き、CrossOver は不要。
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TOOLS = Path(__file__).resolve().parent
CASES = TOOLS / "yaya_cases.txt"
FIXTURE = ROOT / "OurinTests/Fixtures/ssp-oracle/yaya_oracle.json"
WINE = "/Applications/CrossOver.app/Contents/SharedSupport/CrossOver/bin/wine"
BOTTLE = os.environ.get("OURIN_ORACLE_BOTTLE", "ourin-ssp-oracle")
BOTTLE_C = Path.home() / f"Library/Application Support/CrossOver/Bottles/{BOTTLE}/drive_c"
YAYA_DLL = Path(os.environ.get("OURIN_ORACLE_YAYA_DLL", BOTTLE_C / "oracle-dl/yaya-Tc608-6/yaya.dll"))
MESSAGETXT = BOTTLE_C / "oracle-dl/messagetxt"
YAYA_CORE = ROOT / "yaya_core/build/yaya_core"

# 各ケースから呼ぶ補助関数。Ourin 側でも同じ辞書を連結して評価する。
SUPPORT_DIC = """\
Helper
{
\t'h:' + _argv[0]
}

Helper2
{
\t_argc + ':' + _argv[0] + _argv[1] + _argv[2]
}

Helper3
{
\t"%(_argv[1])-%(_argv[0])"
}

ReturnInt
{
\t42
}

VoidFunc : void
{
\t_r = 'changed'
}

SeqFunc : sequential
{
\t'a'
\t'b'
\t'c'
}

JoinFunc
{
\t'a'
\t--
\t'b'
\t--
\t'c'
}

EmptyFunc
{
}

GlobalSetter
{
\tglobal_probe_value = 'g'
}

LocalShadow
{
\t_x = 'callee'
}

Factorial
{
\tif _argv[0] <= 1 {
\t\t1
\t}
\telse {
\t\t_argv[0] * Factorial(_argv[0] - 1)
\t}
}
"""

# SSP 側だけで使う SHIORI 入口。ID の関数を呼び、改行を記号に置き換えて Value へ載せる。
WRAPPER_DIC = r"""
request
{
	_d = RE_SEARCH(_argv[0], 'ID: ([A-Za-z0-9_]+)')
	_id = RE_GETSTR[1]
	_v = EVAL(_id)
	_t = GETTYPE(_v)
	_s = REPLACE(REPLACE(REPLACE('' + _v, CHR(13), '[CR]'), CHR(10), '[LF]'), CHR(1), '[01]')
	"SHIORI/3.0 200 OK" + CHR(13) + CHR(10) + "Charset: UTF-8" + CHR(13) + CHR(10) + "X-Type: " + _t + CHR(13) + CHR(10) + "Value: " + _s + CHR(13) + CHR(10) + CHR(13) + CHR(10)
}
"""


def parse_cases() -> list[dict]:
    cases: list[dict] = []
    current: dict | None = None
    for line in CASES.read_text(encoding="utf-8").splitlines():
        if line.startswith("## "):
            parts = line[3:].split()
            current = {"id": parts[0], "category": parts[1], "lines": []}
            cases.append(current)
        elif current is not None:
            current["lines"].append(line)
    out = []
    for c in cases:
        body = "\n".join(c["lines"]).strip("\n")
        if not re.fullmatch(r"[A-Za-z0-9_]+", c["id"]):
            raise SystemExit(f"bad id: {c['id']}")
        out.append({"id": c["id"], "category": c["category"], "body": body})
    ids = [c["id"] for c in out]
    if len(ids) != len(set(ids)):
        raise SystemExit("duplicate case id")
    return out


def function_source(name: str, body: str) -> str:
    indented = "\n".join("\t" + l if l else l for l in body.split("\n"))
    return f"{name}\n{{\n{indented}\n}}\n"


def win_path(p: Path) -> str:
    rel = p.relative_to(BOTTLE_C)
    return "C:\\" + str(rel).replace("/", "\\")


def record(args) -> None:
    cases = parse_cases()
    work = BOTTLE_C / "oracle/yaya"
    if work.exists():
        shutil.rmtree(work)
    master = work / "ghost/master"
    master.mkdir(parents=True)
    shutil.copy(YAYA_DLL, master / "yaya.dll")
    shutil.copytree(MESSAGETXT, master / "messagetxt")
    (master / "yaya.txt").write_text(
        "charset, UTF-8\ncharset.dic, UTF-8\ncharset.output, UTF-8\ncharset.file, UTF-8\n"
        "messagetxt, messagetxt/japanese.txt\n"
        "log, yaya_oracle.log\n"
        "dic, support.dic\ndic, cases.dic\ndic, wrapper.dic\n",
        encoding="utf-8",
    )
    (master / "support.dic").write_text(SUPPORT_DIC, encoding="utf-8")
    (master / "wrapper.dic").write_text(WRAPPER_DIC, encoding="utf-8")
    (master / "cases.dic").write_text(
        "\n".join(function_source(f"Case_{c['id']}", c["body"]) for c in cases), encoding="utf-8"
    )
    reqs = "".join(
        f"GET SHIORI/3.0\r\nCharset: UTF-8\r\nSender: ourin-oracle\r\nID: Case_{c['id']}\r\n\r\n" for c in cases
    )
    (work / "requests.txt").write_bytes(reqs.encode("utf-8"))
    shutil.copy(TOOLS / "shiori_probe.exe", work / "shiori_probe.exe")
    out = work / "responses.txt"
    cmd = [WINE, "--bottle", BOTTLE, "--wait-children", win_path(work / "shiori_probe.exe"),
           win_path(master / "yaya.dll"), win_path(master), win_path(work / "requests.txt"), win_path(out)]
    subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=600)
    raw = out.read_bytes().decode("utf-8", errors="replace")
    if "=====LOAD ok=====" not in raw:
        raise SystemExit("yaya.dll load failed")
    blocks = re.split(r"=====RESPONSE (\d+)=====\r\n", raw)
    responses = {}
    for i in range(1, len(blocks), 2):
        responses[int(blocks[i])] = blocks[i + 1]
    result = []
    for index, c in enumerate(cases):
        body = responses.get(index, "")
        value = re.search(r"^Value: (.*?)\r$", body, re.M)
        rtype = re.search(r"^X-Type: (\d+)\r$", body, re.M)
        expected = value.group(1) if value else None
        if expected is not None:
            expected = expected.replace("[CR]", "\r").replace("[LF]", "\n").replace("[01]", "\x01")
        result.append({**c, "expected": expected, "expectedType": int(rtype.group(1)) if rtype else None})
    digest = hashlib.sha256(YAYA_DLL.read_bytes()).hexdigest()
    FIXTURE.parent.mkdir(parents=True, exist_ok=True)
    FIXTURE.write_text(json.dumps({
        "reference": {
            "product": "official YAYA Tc608-6 yaya.dll (github.com/YAYA-shiori/yaya-shiori release Tc608-6)",
            "sha256": digest,
            "runner": "tools/ssp-oracle/shiori_probe.exe on CrossOver 26.3",
        },
        "support": SUPPORT_DIC,
        "cases": result,
    }, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    missing = [c["id"] for c in result if c["expected"] is None]
    print(f"recorded {len(result)} cases -> {FIXTURE.relative_to(ROOT)} (no value: {missing})")
    log = master / "yaya_oracle.log"
    if log.exists():
        shutil.copy(log, TOOLS / "last_yaya_oracle.log")


def evaluate_with_yaya_core(dictionary: str) -> tuple[str | None, str]:
    with tempfile.TemporaryDirectory(prefix="ourin-yaya-oracle-") as tmp:
        Path(tmp, "t.dic").write_text(dictionary, encoding="utf-8")
        proc = subprocess.Popen([str(YAYA_CORE)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True, encoding="utf-8")
        msgs = [
            {"cmd": "load", "ghost_root": tmp, "encoding": "UTF-8",
             "dic_entries": [{"path": "t.dic", "encoding": "UTF-8"}]},
            {"cmd": "request", "method": "GET", "id": "Test", "headers": {"Charset": "UTF-8"}, "ref": []},
        ]
        try:
            out, err = proc.communicate("\n".join(json.dumps(m) for m in msgs) + "\n", timeout=20)
        except subprocess.TimeoutExpired:
            proc.kill()
            return None, "timeout"
        lines = [l for l in out.splitlines() if l.strip()]
        if len(lines) < 2:
            return None, f"no response: {out[-300:]} {err[-300:]}"
        resp = json.loads(lines[1])
        return resp.get("value"), json.dumps(resp, ensure_ascii=False)[:300]


def compare(args) -> None:
    data = json.loads(FIXTURE.read_text(encoding="utf-8"))
    diffs = []
    for c in data["cases"]:
        if c["expected"] is None:
            continue
        dictionary = data["support"] + "\n" + function_source("Test", c["body"])
        actual, detail = evaluate_with_yaya_core(dictionary)
        if (actual or "") != c["expected"]:
            diffs.append({"id": c["id"], "expected": c["expected"], "actual": actual})
    for d in diffs:
        print(f"DIFF {d['id']}: expected={d['expected']!r} actual={d['actual']!r}")
    print(f"{len(diffs)} differences / {sum(1 for c in data['cases'] if c['expected'] is not None)} cases")
    if args.write_known:
        known = ROOT / "OurinTests/Fixtures/ssp-oracle/yaya_oracle_known_diffs.json"
        known.write_text(json.dumps(sorted(d["id"] for d in diffs), indent=1) + "\n", encoding="utf-8")
        print(f"wrote {known.relative_to(ROOT)}")


def main() -> None:
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("record").set_defaults(func=record)
    c = sub.add_parser("compare")
    c.add_argument("--write-known", action="store_true")
    c.set_defaults(func=compare)
    args = p.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
