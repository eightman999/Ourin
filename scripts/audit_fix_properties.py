"""List non-merge fix candidates and their corresponding test files.

Use --all-subjects to inspect commits with uninformative subjects too. The output
includes documentation and test maintenance so they can be reviewed separately.
Property references are explicit "// Fixes: <sha>" markers in OurinTests Swift
sources in the current checkout. Each identifies one or more tested behaviors.
"""

import argparse
from pathlib import Path
import re
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]
FIX_WORDS = re.compile(
    r"\b(?:bugfix(?:es)?|fix(?:es|ed|ing)?|bugs?|regressions?|repair(?:s|ed)?)\b"
    r"|\badd missing\b|\bresolv(?:e|es|ed)\b.*\b(?:error|issue)\b|修正|不具合|バグ|問題を解消", re.I
)


def is_test_path(path):
    parts = Path(path).parts
    return any(part in {"OurinTests", "OurinUITests", "Tests", "tests"} for part in parts) or Path(path).name.startswith("test_")


def change_scope(paths):
    if not paths:
        return "empty"
    if all(is_test_path(path) for path in paths):
        return "tests only"
    if all(path.startswith("docs/") or path.lower().endswith((".md", ".html")) for path in paths):
        return "docs tree or markup only"
    return "code or other files"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--all-subjects", action="store_true")
    parser.add_argument("--all-refs", action="store_true", help="also count local branches and other refs")
    args = parser.parse_args()
    log = subprocess.check_output(
        ["git", "log", "--all" if args.all_refs else "HEAD", "--no-merges",
         "--name-only", "--format=%x1e%H%x09%s"], cwd=ROOT, text=True
    )
    history = {}
    historical_tests = {}
    scopes = {}
    for record in log.split("\x1e")[1:]:
        header, *paths = record.splitlines()
        sha, title = header.split("\t", 1)
        history[sha] = title
        paths = [path for path in paths if path]
        historical_tests[sha] = [path for path in paths if is_test_path(path)]
        scopes[sha] = change_scope(paths)
    links = {}
    for suite in sorted((ROOT / "OurinTests").rglob("*.swift")):
        for line_number, line in enumerate(suite.read_text().splitlines(), start=1):
            marker = re.match(r"\s*//\s*Fixes:\s*(.*)", line)
            if not marker:
                continue
            location = f"{suite.relative_to(ROOT)}:{line_number}"
            identifiers = re.sub(r"\([^()]*\)", "", marker[1]).rstrip(". ").split(",")
            for identifier in identifiers:
                prefix = identifier.strip()
                if not re.fullmatch(r"[0-9a-f]{7,40}", prefix):
                    sys.exit(f"{location}: invalid fix commit {prefix!r}")
                matches = [sha for sha in history if sha.startswith(prefix)]
                if len(matches) != 1:
                    sys.exit(f"{location}: {prefix} matched {len(matches)} commits")
                locations = links.setdefault(matches[0], [])
                if location not in locations:
                    locations.append(location)

    candidates = {sha for sha, title in history.items() if FIX_WORDS.search(title)} | links.keys()
    selected = history.keys() if args.all_subjects else candidates
    print("commit\tproperty references\ttest paths changed in commit\tsubject\tchanged paths scope")
    for sha, title in history.items():
        if sha in selected:
            print("\t".join([sha[:12], ",".join(links.get(sha, [])) or "-",
                             ",".join(historical_tests[sha]) or "-", title, scopes[sha]]))
    print(f"{len(history)} non-merge commits, {len(candidates)} candidates, "
          f"{len(links)} with explicit property references, "
          f"{len(candidates) - len(links)} candidates without a reference", file=sys.stderr)


if __name__ == "__main__":
    main()
