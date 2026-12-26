#!/usr/bin/env python3
"""Generate docs/reference/ERRORS.md from the front end's own diagnostic sites.

Every diagnostic carries a numeric code and a message chosen at the call site,
so the index is derived, never hand-written: `make test-codes` regenerates it
and fails when the committed file is stale, which is how the document stays
true as codes are added.

Usage: tools/error_index.py [--write]
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DOC = ROOT / "docs/reference/ERRORS.md"

# A call site looks like
#   r.diags.error_hint(pfront_core::Phase.PH_RESOLVE, 3005, line, col,
#                      "undefined name",
#                      "check spelling, ...")
# The phase enum and the code are adjacent; the message is the first string
# literal after them (the second literal is the help note).
SITE = re.compile(r"\.(?P<method>[a-z_]+)\(\s*[^()]*?Phase\.(?P<phase>PH_[A-Z_]+)\s*,\s*(?P<code>\d{3,4})\b")
LITERAL = re.compile(r'"((?:[^"\\]|\\.)*)"')
SEVERITY = {"error": "error", "error_hint": "error", "warning": "warning",
            "warn_hint": "warning", "note": "note", "note_hint": "note"}


def scan() -> dict[int, dict]:
    codes: dict[int, dict] = {}
    for path in sorted((ROOT / "pfront").rglob("*.c3")):
        text = path.read_text(errors="replace")
        for m in SITE.finditer(text):
            tail = text[m.end():m.end() + 600]
            lit = LITERAL.search(tail)
            code = int(m.group("code"))
            entry = codes.setdefault(code, {
                "code": code,
                "phase": m.group("phase")[3:].lower(),
                "severity": SEVERITY.get(m.group("method"), m.group("method")),
                "message": lit.group(1) if lit else "",
                "sites": [],
            })
            where = text[:m.start()].count("\n") + 1
            entry["sites"].append(f"{path.relative_to(ROOT)}:{where}")
    return codes


def render(codes: dict[int, dict]) -> str:
    out = ["# Diagnostic index", "",
           "Generated from the front end's call sites by `tools/error_index.py`;",
           "`make test-codes` fails when this file is stale. Messages are the",
           "templates the code was first emitted with — the text at a given site",
           "may carry names and values.", "",
           f"**{len(codes)} distinct codes.** A code is stable; the message is not a",
           "contract. Run the compiler on a file (`./pfrontc FILE.pie`) to see a",
           "code with its line, column, snippet and help note.", "",
           "| code | phase | severity | message | sites |",
           "|---:|---|---|---|---:|"]
    for code in sorted(codes):
        e = codes[code]
        msg = e["message"].replace("|", "\\|") or "_(message built at run time)_"
        out.append(f"| {code} | {e['phase']} | {e['severity']} | {msg} | {len(e['sites'])} |")
    out.append("")
    return "\n".join(out)


def main() -> int:
    codes = scan()
    text = render(codes)
    if "--write" in sys.argv:
        DOC.parent.mkdir(parents=True, exist_ok=True)
        DOC.write_text(text)
        print(f"error index: wrote {DOC.relative_to(ROOT)} ({len(codes)} codes)")
        return 0
    if not DOC.is_file():
        print(f"error index: {DOC.relative_to(ROOT)} is missing — run `make codes`")
        return 1
    if DOC.read_text() != text:
        print(f"error index: {DOC.relative_to(ROOT)} is stale — run `make codes`")
        return 1
    print(f"error index: up to date ({len(codes)} codes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
