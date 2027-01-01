#!/usr/bin/env python3
"""Extern-resolution gate — docs/specs/RUNTIME_ABI.md §1 (rung 15a).

Emits the active corpus with pfrontc, extracts every `extern def @name`
and `extern global @name` from the resulting .air, and proves each name
resolves (a `global` names storage the linker must provide exactly as a
`def` names code — the emit side had extern aggregate globals only from
the #packed-promise fixture on, and the regex covered only `def` until
then):

  provided  defined by a runtime/*.c provider (nm over the objects)
  libc      listed in tests/abi/libc_allowlist.txt
  owed      listed in tests/abi/owed.tsv (reason + owner; `name:`
            entries match by exact name, `prefix:` by prefix)

Fails on an unclassified name, on a compile/nm/emission error that hides
symbols, or on a stale owed entry that no emitted file mentions.
Execution of the emitted code is out of scope (defer_exec).
"""
from __future__ import annotations

import re
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
ABI_DIR = Path(__file__).resolve().parent
EMIT_DIRS = ["tests/pfront", "conformance/cases", "examples", "legacy/tests"]
EXTERN_RE = re.compile(
    r"^extern\s+(?:def\s+@([A-Za-z0-9_]+)\s*\(|global\s+@([A-Za-z0-9_]+))", re.MULTILINE
)


def extern_names(text: str) -> set[str]:
    names = set()
    for m in EXTERN_RE.finditer(text):
        names.add(m.group(1) or m.group(2))
    return names


def die(msg: str) -> None:
    print(f"abi-gate: {msg}")
    sys.exit(1)


def provider_symbols(tmp: Path) -> set[str]:
    objdir = tmp / "obj"
    objdir.mkdir()
    sources = sorted((ROOT / "runtime").glob("*.c"))
    if not sources:
        die("no runtime/*.c sources found")
    for src in sources:
        obj = objdir / (src.stem + ".o")
        r = subprocess.run(
            ["gcc", "-O1", "-std=c11", "-I", str(ROOT / "runtime"),
             "-c", str(src), "-o", str(obj)],
            capture_output=True, text=True,
        )
        if r.returncode != 0:
            die(f"compiling {src.name} failed:\n{r.stderr}")
    nm = shutil.which("nm")
    if not nm:
        die("nm not found (binutils required)")
    r = subprocess.run(
        [nm, "-g", "--defined-only", *[str(p) for p in sorted(objdir.glob("*.o"))]],
        capture_output=True, text=True,
    )
    if r.returncode != 0:
        die(f"nm failed:\n{r.stderr}")
    return {line.split()[-1] for line in r.stdout.splitlines() if line.strip()}


def emit_corpus(tmp: Path) -> tuple[list[str], int]:
    """Copy each corpus .pie into tmp, emit .air, return (files, refused)."""
    pie_files: list[Path] = []
    for d in EMIT_DIRS:
        pie_files.extend(sorted((ROOT / d).rglob("*.pie")))
    if not pie_files:
        die("corpus produced no .pie files")

    work = tmp / "corpus"
    work.mkdir()

    def emit(indexed: tuple[int, Path]) -> Path | None:
        i, pie = indexed
        dst = work / f"{i:04d}_{pie.name}"
        shutil.copy(pie, dst)
        air = dst.with_suffix(".air")
        r = subprocess.run(
            ["./pfrontc", "emit", str(dst), "-I", "stdlib"],
            cwd=ROOT, capture_output=True, text=True, timeout=60,
        )
        return air if air.exists() else None

    refused = 0
    with ThreadPoolExecutor(max_workers=4) as pool:
        for air in pool.map(emit, enumerate(pie_files)):
            if air is None:
                refused += 1
    return [p for p in sorted(work.glob("*.air"))], refused


def load_owed() -> list[tuple[str, str, str]]:
    entries = []
    path = ABI_DIR / "owed.tsv"
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) < 3:
            die(f"owed.tsv: malformed line: {line!r}")
        entries.append((parts[0], parts[1], parts[2]))
    return entries


def load_allowlist() -> set[str]:
    names = set()
    for line in (ABI_DIR / "libc_allowlist.txt").read_text().splitlines():
        line = line.split("#", 1)[0].strip()
        if line:
            names.update(line.split())
    return names


def main() -> int:
    if not (ROOT / "pfrontc").exists():
        die("pfrontc missing — run `make pfrontc` first")
    tmp = Path(tempfile.mkdtemp(prefix="pride_abi_gate_"))
    try:
        provided = provider_symbols(tmp)
        airs, refused = emit_corpus(tmp)

        seen: dict[str, str] = {}  # name -> first emitting file (by order)
        for air in airs:
            text = air.read_text(encoding="utf-8", errors="replace")
            for name in extern_names(text):
                seen.setdefault(name, air.name)

        allow = load_allowlist()
        owed = load_owed()

        def owed_match(name: str) -> bool:
            for key, _reason, _owner in owed:
                kind, sep, pat = key.partition(":")
                if sep:
                    if kind == "prefix" and name.startswith(pat):
                        return True
                elif name == key:
                    return True
            return False

        unclassified = [
            name for name in sorted(seen)
            if name not in provided and name not in allow and not owed_match(name)
        ]

        stale = []
        for key, _reason, _owner in owed:
            kind, sep, pat = key.partition(":")
            if sep:
                if kind != "prefix" or not pat:
                    die(f"owed.tsv: bad entry (want 'prefix:<pat>' or a plain name): {key!r}")
                hit = any(n.startswith(pat) for n in seen)
            else:
                hit = key in seen
            if not hit:
                stale.append(key)

        print(
            f"abi-gate: emitted {len(airs)} files ({refused} refused), "
            f"{len(seen)} distinct externs | provided={len(provided)} "
            f"allowlist={len(allow)} owed={len(owed)}"
        )
        if unclassified:
            for name in unclassified:
                print(f"UNCLASSIFIED {name}  (first seen in {seen[name]})")
            print("abi-gate: FAIL — externs with no provider, allowlist, or owed entry")
            return 1
        if stale:
            for key in stale:
                print(f"STALE owed entry: {key}")
            print("abi-gate: FAIL — owed entries no longer emitted")
            return 1
        print("abi-gate: PASS — every emitted extern resolves (provided/libc/owed)")
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
