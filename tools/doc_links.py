#!/usr/bin/env python3
"""Every relative link in the tree's Markdown points at a file that exists.

Documentation rots by moves, not by lies: a file is renamed, a directory is
retired, and every link into it keeps its old text. Nothing noticed — 14 links
pointed at `pfront/pear_ir/README.md`, `docs/specs/AIR.md`, `docs/specs/AIR3.md`
and the seven `pear_ir/air_*.c3` files that went with the AIR 3.1 backend.

Two documents are allowed to keep their stale links, and both say so in their
own first lines: a file whose head carries the repo's `> **Historical (...)`
banner is the record of a tree that no longer exists. The skip is reported, not
silent — a banner is a statement, and this gate makes you write one.

    python3 tools/doc_links.py            # check, exit 1 on a dead link
    python3 tools/doc_links.py --quiet    # one line
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LINK = re.compile(r"\[[^\]]*\]\(([^)\s]+)\)")
SKIP_DIRS = {"legacy", ".git", "node_modules", "__pycache__"}
EXTERNAL = ("http://", "https://", "mailto:", "#")
HEAD_LINES = 25


def historical(path: Path) -> bool:
    head = "\n".join(path.read_text(errors="replace").splitlines()[:HEAD_LINES])
    return "**Historical" in head


def targets(text: str) -> list:
    for raw in LINK.findall(text):
        if raw.startswith(EXTERNAL) or raw in ("...", "…"):
            continue
        path = raw.split("#")[0]
        if not path or "." not in path.split("/")[-1]:
            continue          # a bare directory link or a stray reference
        yield raw, path


def main(argv: list) -> int:
    broken, skipped, checked = [], [], 0
    for doc in sorted(ROOT.rglob("*.md")):
        if any(part in SKIP_DIRS for part in doc.relative_to(ROOT).parts):
            continue
        if historical(doc):
            skipped.append(doc.relative_to(ROOT))
            continue
        for raw, path in targets(doc.read_text(errors="replace")):
            checked += 1
            if not (doc.parent / path).exists():
                broken.append(f"{doc.relative_to(ROOT)}: {raw}")
    if "--quiet" not in argv:
        for doc in skipped:
            print(f"skipped (historical banner): {doc}")
        for line in broken:
            print(f"dead link: {line}", file=sys.stderr)
        print(f"doc links: {checked} checked, {len(broken)} dead, {len(skipped)} historical file(s)")
    else:
        print(f"doc links: {checked} checked, {len(broken)} dead")
    return 1 if broken else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
