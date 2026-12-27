#!/usr/bin/env python3
"""`tests/exec/values.tsv` against the programs it names, without a compiler.

`tests/exec/run.sh` checks the table by compiling and evaluating, so it can only
run where `pfrontc`, `air4` and `aireval` exist. This script checks the same
table statically: every row must name a program that exists, a function that
program declares, an arity that function has, and a number of expected values
that matches the row's shape. That is what keeps the oracle from rotting under
a rename — the failure then names the row instead of surfacing later as a
confusing "function not found" from the evaluator.

It also prints the coverage census the roadmap quotes: how many programs in
`tests/exec` expose a function the evaluator can reach at all.

    python3 tools/exec_table.py            # check, exit 1 on a broken row
    python3 tools/exec_table.py --quiet    # check, print only the census line
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CORPUS = ROOT / "tests" / "exec"
TABLE = CORPUS / "values.tsv"

DECL = re.compile(r"^\s*fn\s+([A-Za-z_][A-Za-z0-9_]*)\s*[:({]")


def split_top(text: str) -> list:
    """Split on commas that are not inside (), [] or {}."""
    out, depth, piece = [], 0, ""
    for ch in text:
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        if ch == "," and depth == 0:
            out.append(piece.strip())
            piece = ""
            continue
        piece += ch
    if piece.strip():
        out.append(piece.strip())
    return out


def top_arrow(text: str) -> int:
    depth = 0
    for i, ch in enumerate(text):
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        elif ch == "-" and depth == 0 and text[i:i + 2] == "->":
            return i
    return -1


def results(text: str) -> str:
    """`i64 -> i64 ! [IO]` becomes `i64`: the type an evaluator can print."""
    for cut in ("!", "where"):
        if cut in text:
            text = text[:text.index(cut)]
    return text.strip()


def signatures(path: Path) -> dict:
    """{name: (params, result)} from `fn` declarations; `params` may be None."""
    found = {}
    for line in path.read_text().splitlines():
        if not DECL.match(line):
            continue
        name = DECL.match(line).group(1)
        body = line[line.index(name) + len(name):].lstrip()
        if body.startswith(":"):
            body = body[1:].strip()
        elif body.startswith("("):           # C-style parameter list
            close = body.index(")")
            found[name] = (None, body[close + 1:].strip().lstrip("->").strip())
            continue
        arrow = top_arrow(body)
        if arrow < 0:
            found[name] = (None, body)
            continue
        params, result = body[:arrow].strip(), results(body[arrow + 2:])
        if params.startswith("(") and params.endswith(")"):
            params = [p for p in split_top(params[1:-1]) if p]
        elif params in ("", "()"):
            params = []
        else:
            params = [params]
        found[name] = (params, result)
    return found


def rows() -> list:
    out = []
    for number, line in enumerate(TABLE.read_text().splitlines(), 1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        cells = line.split("\t")
        if len(cells) != 5:
            out.append({"line": number, "error": f"expected 5 tab-separated cells, found {len(cells)}"})
            continue
        program, fn, lo, hi, expected = cells
        out.append({"line": number, "program": program, "fn": fn, "lo": lo, "hi": hi,
                    "expected": expected.split()})
    return out


CONTRACT = re.compile(r"^-- (EXPECT|EXIT):(.*)$")
# Three ways to reach a file descriptor: the io helpers, `sys_write`, and a raw
# `syscall(1, ...)` — 01_hello.pie prints with the last one.
PRINTS = re.compile(r"\bprint|sys_write|syscall\(\s*1\s*,")
KNOWN_ESCAPES = {"n", "t", "\\"}


def contracts(path: Path) -> dict:
    """The output contract a program declares in its header comments.

    `tests/exec` is what a backend will one day run as processes, so each
    program states what it prints (`-- EXPECT:`) or the status it exits with
    (`-- EXIT:`). Nothing checks those lines today — the evaluator returns
    values, not stdout — but they are the only description of the corpus'
    output, and a program that prints without one gives the future backend
    gate nothing to compare against.
    """
    found = {"expect": None, "exit": None, "problems": []}
    for number, line in enumerate(path.read_text().splitlines(), 1):
        if not line.startswith("--") and found["expect"] is not None:
            break
        match = CONTRACT.match(line)
        if not match:
            continue
        kind, body = match.group(1), match.group(2)
        if kind == "EXPECT":
            if not body.strip():
                found["problems"].append(f"line {number}: empty `-- EXPECT:`")
            for escape in re.findall(r"\\(.)", body):
                if escape not in KNOWN_ESCAPES:
                    found["problems"].append(f"line {number}: unknown escape `\\{escape}` "
                                             "in the expected output")
            found["expect"] = body
        else:
            if not body.strip().lstrip("-").isdigit():
                found["problems"].append(f"line {number}: `-- EXIT:` is not a status: {body.strip()!r}")
            found["exit"] = body.strip()
    return found


def census() -> tuple:
    """(programs, table-able programs, table-able programs with a row)."""
    covered = {r["program"] for r in rows() if "program" in r}
    programs = sorted(p.name for p in CORPUS.glob("*.pie"))
    table_able = []
    for name in programs:
        for fn, (params, result) in signatures(CORPUS / name).items():
            if params == ["i64"] and result == "i64":
                table_able.append(name)
                break
    return programs, table_able, [p for p in table_able if p in covered]


def main(argv: list) -> int:
    quiet = "--quiet" in argv
    problems, values = [], 0
    for row in rows():
        if "error" in row:
            problems.append(f"line {row['line']}: {row['error']}")
            continue
        source = CORPUS / row["program"]
        where = f"line {row['line']} ({row['program']})"
        if not source.is_file():
            problems.append(f"{where}: no such program")
            continue
        declared = signatures(source)
        if row["fn"] not in declared:
            known = ", ".join(sorted(declared)) or "none"
            problems.append(f"{where}: no function `{row['fn']}` (declares: {known})")
            continue
        params, result = declared[row["fn"]]
        if row["lo"] == "at":
            if params is not None:
                want = 0 if row["hi"] == "-" else len(row["hi"].split(","))
                if len(params) != want:
                    problems.append(f"{where}: `{row['fn']}` takes {len(params)} "
                                    f"parameter(s), the row gives {want}")
            if len(row["expected"]) != 1:
                problems.append(f"{where}: an `at` row carries exactly one value, "
                                f"found {len(row['expected'])}")
        else:
            try:
                lo, hi = int(row["lo"]), int(row["hi"])
            except ValueError:
                problems.append(f"{where}: bounds {row['lo']}..{row['hi']} are not integers")
                continue
            if params is not None and params != ["i64"]:
                problems.append(f"{where}: the sweep form needs one `i64` parameter, "
                                f"`{row['fn']}` has {params or 'none'}")
            if result not in ("i64", ""):
                problems.append(f"{where}: the sweep form needs an `i64` result, "
                                f"`{row['fn']}` returns `{result}`")
            if hi < lo:
                problems.append(f"{where}: bounds {lo}..{hi} are inverted")
            if len(row["expected"]) != hi - lo + 1:
                problems.append(f"{where}: {hi - lo + 1} inputs in {lo}..{hi}, "
                                f"but {len(row['expected'])} expected values")
        values += len(row["expected"])

    # ── the corpus' own output contracts ──────────────────────────────────
    prints = declared = exits = 0
    for source in sorted(CORPUS.glob("*.pie")):
        contract = contracts(source)
        for problem in contract["problems"]:
            problems.append(f"{source.name}: {problem}")
        if contract["expect"] is not None:
            declared += 1
        if contract["exit"] is not None:
            exits += 1
        if PRINTS.search(source.read_text()):
            prints += 1
            if contract["expect"] is None:
                problems.append(f"{source.name}: prints but declares no `-- EXPECT:` line")

    programs, table_able, covered = census()
    swept = len({r["program"] for r in rows() if "program" in r})
    say = print if not quiet else (lambda *a, **k: None)
    if not quiet:
        say(f"==> tests/exec: {len(rows())} rows, {values} values, {swept} programs in the table")
        say(f"==> corpus: {len(programs)} programs, {len(table_able)} expose an effect-free "
            f"`i64 -> i64` function, {len(covered)} of those have a row")
        say(f"==> output: {prints} programs print, {declared} declare `-- EXPECT:`, "
            f"{exits} declare `-- EXIT:`")
    else:
        print(f"exec table: {len(rows())} rows / {values} values / {swept} programs; "
              f"{len(table_able)} of {len(programs)} programs table-able; "
              f"{declared} of {prints} printing programs declare their output")
    if problems:
        for problem in problems:
            print(problem, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
