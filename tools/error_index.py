#!/usr/bin/env python3
"""Generate docs/reference/ERRORS.md from the front end's own diagnostic sites.

Every diagnostic carries a numeric code and a message chosen at the call site,
so the index is derived, never hand-written: `make test-codes` regenerates it
and fails when the committed file is stale, which is how the document stays
true as codes are added.

The message and the help note are read from the call's OWN argument list. An
earlier version read the first string literal within 600 characters of the
code, which quietly attributed the next statement's literal to any call that
builds its text at run time: 13 of 183 sites (codes 2010, 3240, 4060, 4210,
4223, 4251, ...) were documented with a printf template or a path that belonged
to their neighbour. Those sites now say the message is built at run time.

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
SITE = re.compile(r"\.(?P<method>[a-z_]+)\(\s*[^()]*?Phase\.(?P<phase>PH_[A-Z_]+)\s*,\s*(?P<code>\d{3,4}|(?:[a-z][a-z0-9_]*::)?[A-Z][A-Z0-9_]{2,})\b")
LITERAL = re.compile(r'"((?:[^"\\]|\\.)*)"')
# Named code constants: some sites pass `E_DEFASSIGN_USE` instead of `3060`,
# which the first generator revision could not see -- a live refusal (definite
# assignment) was missing from the index entirely. Resolve identifier spellings
# through `const int NAME = 3060;` declarations scanned from the same tree.
CONST = re.compile(r"const\s+(?:int|uint)\s+([A-Z][A-Z0-9_]{2,})\s*=\s*(\d{3,4})\b")
# Two spellings reach the same bag: the named helpers (`error`, `warn`, `note`,
# `advisory`) and the generic `add(severity, phase, code, line, col, msg, hint,
# file)` that they all forward to. `add` carries the severity as its first
# argument, so it is read from the call rather than from the method name — the
# index used to print `add` in the severity column for its eleven sites.
SEVERITY = {"error": "error", "error_hint": "error", "error_hint_firm": "error",
            "warn": "warning", "warn_hint": "warning",
            "note": "note", "note_hint": "note",
            "advisory": "advisory", "advisory_hint": "advisory",
            "advisory_note": "advisory",
            # HM findings: always a warning in the default build (see
            # DiagBag.typed in pfront_core.c3); --strict-types promotes them.
            "typed": "warning", "typed_hint": "warning"}
CARRIED_ARGUMENT = {"add": 5}   # index of the message argument; 4 for the rest


def call_arguments(text: str, open_paren: int) -> str:
    """The text between a call's parentheses, strings skipped as units."""
    depth, i = 0, open_paren
    while i < len(text):
        c = text[i]
        if c == '"':
            i += 1
            while i < len(text) and text[i] != '"':
                i += 2 if text[i] == "\\" else 1
        elif c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
            if depth == 0:
                return text[open_paren + 1:i]
        i += 1
    return ""


def split_arguments(args: str) -> list:
    """Split a call's argument text on commas that are not nested."""
    out, depth, piece, i = [], 0, "", 0
    while i < len(args):
        c = args[i]
        if c == '"':
            piece += c
            i += 1
            while i < len(args):
                piece += args[i]
                if args[i] == "\\":
                    i += 1
                    if i < len(args):
                        piece += args[i]
                elif args[i] == '"':
                    break
                i += 1
        elif c in "([{":
            depth += 1
            piece += c
        elif c in ")]}":
            depth -= 1
            piece += c
        elif c == "," and depth == 0:
            out.append(piece.strip())
            piece = ""
        else:
            piece += c
        i += 1
    if piece.strip():
        out.append(piece.strip())
    return out


def severity_of(method: str, arguments: list) -> str:
    if method in SEVERITY:
        return SEVERITY[method]
    if method == "add" and arguments:
        found = re.search(r"Severity\.SEV_([A-Z]+)", arguments[0])
        if found:
            return {"ERROR": "error", "WARNING": "warning", "NOTE": "note"}.get(found.group(1), "?")
    return method


def site_texts(text: str, match) -> tuple:
    """(message, help, where) from this call and no other call.

    `where` is the argument that carries the text when it is not a literal:
    the message of `3100` is composed into `composed_buf`, so the honest index
    entry names the buffer instead of borrowing the next line's string.
    """
    open_paren = text.index("(", match.start() + len(match.group("method")) + 1)
    arguments = split_arguments(call_arguments(text, open_paren))
    literals = [LITERAL.fullmatch(a) for a in arguments]
    texts = [m.group(1) for m in literals if m]
    at = CARRIED_ARGUMENT.get(match.group("method"), 4)
    carried = arguments[at] if len(arguments) > at else ""
    return (texts[0] if texts else "",
            texts[1] if len(texts) > 1 else "",
            "" if texts else carried,
            arguments)


def scan() -> dict[int, dict]:
    codes: dict[int, dict] = {}
    constants: dict[str, int] = {}
    unresolved: list[str] = []
    paths = sorted((ROOT / "pfront").rglob("*.c3"))
    # Pass 1: the named-code table, from every file first -- a site in
    # pfront_check.c3 may use a constant declared in pfront_obligation.c3,
    # which sorts later.
    for path in paths:
        text = path.read_text(errors="replace")
        for m in CONST.finditer(text):
            constants.setdefault(m.group(1), int(m.group(2)))
    # Pass 2: the diagnostic sites.
    for path in paths:
        text = path.read_text(errors="replace")
        for m in SITE.finditer(text):
            message, help_note, carried, arguments = site_texts(text, m)
            spelled = m.group("code")
            if spelled.isdigit():
                code = int(spelled)
            else:
                # A site may qualify the constant with its module
                # (`pfront_obligation::E_ROW_NO_FIELD`); the constant table
                # is keyed by the bare name.
                bare = spelled.split("::")[-1]
                if bare in constants:
                    code = constants[bare]
                else:
                    unresolved.append(spelled)
                    continue
            entry = codes.setdefault(code, {
                "code": code,
                "phase": m.group("phase")[3:].lower(),
                "severity": severity_of(m.group("method"), arguments),
                "message": message,
                "carried": carried,
                "help": [],
                "sites": [],
            })
            if help_note and help_note not in entry["help"]:
                entry["help"].append(help_note)
            where = text[:m.start()].count("\n") + 1
            entry["sites"].append(f"{path.relative_to(ROOT)}:{where}")
    if unresolved:
        print(f"error_index: unresolved code constants: {sorted(set(unresolved))}", file=sys.stderr)
        sys.exit(1)
    return codes


def clean(text: str) -> str:
    """Source-literal text as a reader should see it in a table cell."""
    text = text.replace("\\n", " ").replace('\\"', '"').replace("\\\\", "\\")
    text = " ".join(text.split())
    return text.replace("|", "\\|")


def cell(text: str, carried: str = "") -> str:
    text = clean(text)
    if not text:
        return f"_(built at run time: `{clean(carried)}`)_" if carried else "_(built at run time)_"
    return f"`{text}`" if "%" in text else text


def render(codes: dict[int, dict]) -> str:
    runtime = sum(1 for e in codes.values() if not e["message"])
    helps = sum(1 for e in codes.values() if e["help"])
    out = ["# Diagnostic index", "",
           "Generated from the front end's call sites by `tools/error_index.py`;",
           "`make test-codes` fails when this file is stale. Messages are the",
           "templates the code was first emitted with — the text at a given site",
           "may carry names and values; a template is shown in backticks.", "",
           "A code whose message is composed at run time (into a buffer, by",
           "`snprintf` or a string builder) names that buffer instead of quoting",
           "some other statement's string. `help` is the suggestion the call site",
           "attaches, which is what `--help`-style output prints under the message.", "",
           f"**{len(codes)} distinct codes**: {len(codes) - runtime} pass the message literally,",
           f"{runtime} compose it at run time, {helps} attach a help note. A code is",
           "stable; the message is not a contract. Run the compiler on a",
           "file (`./pfrontc FILE.pie`) to see a code with its line, column,",
           "snippet and help note.", "",
           "| code | phase | severity | message | help | sites |",
           "|---:|---|---|---|---|---:|"]
    for code in sorted(codes):
        e = codes[code]
        helps = [clean(h) for h in e["help"] if clean(h)]
        if len(helps) > 2:
            help_cell = "; ".join(helps[:2]) + " …"
        else:
            help_cell = "; ".join(helps) if helps else "—"
        out.append(f"| {code} | {e['phase']} | {e['severity']} | "
                   f"{cell(e['message'], e.get('carried', ''))} | {help_cell} | {len(e['sites'])} |")
    out.append("")
    return "\n".join(out)


def main() -> int:
    codes = scan()
    # An extractor that cannot see a call's own arguments degrades silently into
    # quoting something else, which is the defect this file's header describes.
    # A runtime-built message must at least name the expression that carries it.
    anonymous = sorted(c for c, e in codes.items() if not e["message"] and not e["carried"])
    if anonymous:
        print(f"error index: cannot see the message argument of {anonymous} — "
              "the call shape changed; fix the extractor rather than the doc")
        return 1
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
