#!/usr/bin/env python3
"""Ourin のテストが書き出した観測結果（OURIN_ORACLE_DUMP）から、既知の差分一覧を作る。

使い方:
  python3 tools/ssp-oracle/known_diffs.py <dump-dir> [--write]

<dump-dir> には sstp/・script/・boot/ があり、各ケースの {"id", "expected", "actual"} が入っている。
食い違う観点を "<id>#<aspect>" として数え、--write を付けると
OurinTests/Fixtures/ssp-oracle/{sstp,script,boot}_oracle_known_diffs.json に書く。
"""
from __future__ import annotations

import json
import sys
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FIXTURES = ROOT / "OurinTests/Fixtures/ssp-oracle"

# script-to-shiori のケースでは SSTP の栞側の観点を比べない（SSPOracleSSTPTests と同じ扱い）。
SSTP_SHIORI_ASPECTS = {"shioriEventIDs", "shioriMethods", "shioriReferences", "shioriSecurityLevel", "shioriOtherHeaders"}
# SSTP で比べる観点（SSPOracleSSTPTests と同じファイルを読む）。
SSTP_ASPECTS = set(json.loads((FIXTURES / "sstp_oracle_aspects.json").read_text(encoding="utf-8"))["compared"])
# テスト環境では比べられない観点（SSPOracleSSTPTests.identityDependent と同じ）。
IDENTITY_DEPENDENT = {
    "ifghost_match#script", "ifghost_sakura_only#script",
    # SSPOracleScriptTests.environmentDependent と同じ。
    "get_property_tag#events", "property_currentghost#events", "property_scope#events", "property_lists#events",
    "raise_env_property#translateReference0", "env_text_property#translateReference0", "raiseother_self#events",
}


def diffs_for(suite_dir: Path, skip_shiori_for: set[str], aspects: set[str] | None = None) -> list[str]:
    keys = []
    for f in sorted(suite_dir.glob("*.json")):
        entry = json.loads(f.read_text(encoding="utf-8"))
        expected, actual = entry["expected"], entry["actual"]
        for aspect in sorted(set(expected) | set(actual)):
            if aspects is not None and aspect not in aspects:
                continue
            if entry["id"] in skip_shiori_for and aspect in SSTP_SHIORI_ASPECTS:
                continue
            if f"{entry['id']}#{aspect}" in IDENTITY_DEPENDENT:
                continue
            if aspect == "referenceCount" and not actual.get("spec", True):
                continue  # 仕様表に無いイベントは数を比べない（SSPOracleBootTests と同じ）
            if expected.get(aspect) != actual.get(aspect):
                keys.append(f"{entry['id']}#{aspect}")
    return keys


def main() -> None:
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    dump = Path(sys.argv[1])
    write = "--write" in sys.argv
    fixture = json.loads((FIXTURES / "sstp_oracle.json").read_text(encoding="utf-8"))
    script_ids = {c["id"] for c in fixture["cases"] if c["category"] == "script-to-shiori"}
    for suite, skip, aspects in (("sstp", script_ids, SSTP_ASPECTS), ("script", set(), None), ("boot", set(), None)):
        suite_dir = dump / suite
        if not suite_dir.exists():
            print(f"{suite}: no dump")
            continue
        keys = diffs_for(suite_dir, skip, aspects)
        count = len(list(suite_dir.glob("*.json")))
        by_aspect = Counter(k.split("#")[1] for k in keys)
        print(f"{suite}: {len(keys)} differing aspects over {count} cases {dict(by_aspect)}")
        for k in keys:
            print("  ", k)
        if write:
            out = FIXTURES / f"{suite}_oracle_known_diffs.json"
            out.write_text(json.dumps(sorted(keys), indent=1) + "\n", encoding="utf-8")
            print(f"wrote {out.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
