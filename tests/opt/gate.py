#!/usr/bin/env python3
"""Middle-end gate — rung 17 (problem group ③, optimizations).

Emits the active corpus with pfrontc (same corpus as tests/abi/gate.py),
then for every emitted .air:

  1. `air4 lower`  — the unoptimized LAIR reference,
  2. `air4 optimize` — AIR pass, lowering, LAIR pass (must succeed),
  3. `air4 check` on the optimizer's output (must verify),
  4. `air4 metrics` on both texts for the per-file binding counts.

Counts are compared against the checked-in baseline (tests/opt/BASELINE.tsv):

  * opt bindings must never exceed plain-lower bindings for a file —
    the optimizer never grows a program;
  * opt bindings must not rise against the baseline row;
  * total movement (sum of lower - opt over the corpus) must be positive —
    a disabled or no-op pass moves nothing and fails here, which is the
    roadmap's "a test that fails when the pass is disabled" rule.

`--write-baseline` (make air-baseline) regenerates the TSV; a source that
appears or disappears must be re-recorded, so the diff is the review.
Sources that refuse emission have no .air and are counted, not optimized.
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
OPT_DIR = Path(__file__).resolve().parent
BASELINE = OPT_DIR / "BASELINE.tsv"
PFRONTC = Path(os.environ.get("PFRONTC", ROOT / "pfrontc")).resolve()
AIR4 = Path(os.environ.get("AIR4", ROOT / "AIR/build/air4")).resolve()
EMIT_DIRS = ["tests/pfront", "conformance/cases", "examples", "legacy/tests"]
KNOWN = OPT_DIR / "known.tsv"


def die(msg: str) -> None:
    print(f"opt-gate: {msg}")
    sys.exit(1)


def load_known() -> dict[str, str]:
    rows: dict[str, str] = {}
    if not KNOWN.is_file():
        return rows
    for line in KNOWN.read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        path, reason = line.split("\t", 1)
        rows[path] = reason
    return rows


def run(argv: list[str], stdin: bytes | None = None) -> subprocess.CompletedProcess[bytes]:
    return subprocess.run(argv, cwd=ROOT, input=stdin, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, timeout=120)


def emit_corpus(tmp: Path) -> tuple[list[tuple[str, Path]], int]:
    """Copy each corpus .pie into tmp, emit .air, return ([(rel, air)], refused)."""
    pie_files: list[Path] = []
    for d in EMIT_DIRS:
        pie_files.extend(sorted((ROOT / d).rglob("*.pie")))
    if not pie_files:
        die("corpus produced no .pie files")

    work = tmp / "corpus"
    work.mkdir()

    def emit(indexed: tuple[int, Path]) -> tuple[str, Path | None]:
        i, pie = indexed
        dst = work / f"{i:04d}_{pie.name}"
        shutil.copy(pie, dst)
        r = run([str(PFRONTC), "--quiet", str(dst), "-I", str(ROOT / "tests/pfront"),
                 "-I", str(ROOT / "conformance/cases"), "-I", str(ROOT / "stdlib"),
                 "-I", str(ROOT)])
        air = dst.with_suffix(".air")
        if r.returncode in (0, 1) and air.is_file():
            return str(pie.relative_to(ROOT)), air
        return str(pie.relative_to(ROOT)), None

    mapping: dict[str, Path] = {}
    refused = 0
    with ThreadPoolExecutor(max_workers=4) as pool:
        for rel, air in pool.map(emit, enumerate(pie_files)):
            if air is None:
                refused += 1
            else:
                mapping[rel] = air
    return sorted(mapping.items()), refused


def bindings_of(text: bytes) -> int:
    r = run([str(AIR4), "metrics", "-"], stdin=text)
    if r.returncode != 0:
        die(f"metrics failed:\n{r.stderr.decode(errors='replace')}")
    return json.loads(r.stdout)["bindings"]


def load_baseline() -> dict[str, tuple[int, int]]:
    rows: dict[str, tuple[int, int]] = {}
    if not BASELINE.is_file():
        return rows
    for line in BASELINE.read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        name, lower, opt = line.split("\t")
        rows[name] = (int(lower), int(opt))
    return rows


def main() -> int:
    for path in (PFRONTC, AIR4):
        if not path.is_file() or not os.access(path, os.X_OK):
            die(f"missing executable: {path}")

    write_baseline = "--write-baseline" in sys.argv
    known = load_known()
    baseline = load_baseline()
    if not baseline and not write_baseline:
        die(f"{BASELINE.relative_to(ROOT)} is missing — run `make air-baseline`")

    with tempfile.TemporaryDirectory(prefix="opt-gate-") as temp_root:
        emitted, refused = emit_corpus(Path(temp_root))

        def analyze(item: tuple[str, Path]) -> tuple[str, int, int] | str:
            rel, air = item
            if rel in known:
                return None  # ledgered gap — checked for staleness below
            lowered = run([str(AIR4), "lower", str(air)])
            if lowered.returncode != 0:
                return f"LOWER {rel}: {lowered.stderr.decode(errors='replace').strip().splitlines()[:1]}"
            optimized = run([str(AIR4), "optimize", str(air)])
            if optimized.returncode != 0:
                return f"OPTIMIZE {rel}: {(optimized.stderr or optimized.stdout).decode(errors='replace').strip().splitlines()[:1]}"
            checked = run([str(AIR4), "check", "-"], stdin=optimized.stdout)
            if checked.returncode != 0:
                return f"CHECK {rel}: {checked.stderr.decode(errors='replace').strip().splitlines()[:1]}"
            return rel, bindings_of(lowered.stdout), bindings_of(optimized.stdout)

        results: list[tuple[str, int, int] | str | None] = []
        with ThreadPoolExecutor(max_workers=4) as pool:
            results.extend(pool.map(analyze, emitted))

        # A ledgered source that now flows through the whole pipeline is a
        # stale known row: fail so the entry gets removed.
        stale_known: list[str] = []
        for item, result in zip(emitted, results):
            if result is not None or item[0] not in known:
                continue
            rel, air = item
            probe = run([str(AIR4), "optimize", str(air)])
            if probe.returncode == 0 and \
                    run([str(AIR4), "check", "-"], stdin=probe.stdout).returncode == 0:
                stale_known.append(rel)

    failures = [r for r in results if isinstance(r, str)]
    current = {r[0]: (r[1], r[2]) for r in results
               if isinstance(r, tuple)}
    skipped = sum(1 for r in results if r is None)
    for rel in stale_known:
        print(f"opt-gate: STALE known row (now optimizes cleanly): {rel}"
              f" — remove it from known.tsv")

    if write_baseline:
        if failures:
            for f in failures:
                print(f"opt-gate: {f}")
            die("cannot write baseline while the pipeline fails")
        lines = [f"{rel}\t{lower}\t{opt}" for rel, (lower, opt) in sorted(current.items())]  # known rows carry no counts
        BASELINE.write_text(
            "# per-source LAIR binding counts: plain lower vs air4 optimize\n"
            "# regenerate with `make air-baseline`; commit the diff as the review\n"
            + "\n".join(lines) + "\n"
        )
        print(f"opt-gate: baseline written — {len(current)} rows, {refused} refused")
        return 0

    for f in failures:
        print(f"opt-gate: {f}")

    grew = [rel for rel, (lower, opt) in current.items() if opt > lower]
    for rel in grew[:10]:
        lower, opt = current[rel]
        print(f"opt-gate: GREW {rel}: {lower} -> {opt} bindings")

    stale = [rel for rel in baseline if rel not in current]
    missing = [rel for rel in current if rel not in baseline]
    rose = [(rel, baseline[rel][1], current[rel][1]) for rel in current
            if rel in baseline and current[rel][1] > baseline[rel][1]]
    for rel, was, now in rose[:10]:
        print(f"opt-gate: ROSE {rel}: baseline {was} -> now {now} bindings")
    for rel in stale[:10]:
        print(f"opt-gate: STALE baseline row (source gone): {rel}")
    for rel in missing[:10]:
        print(f"opt-gate: MISSING baseline row (new source): {rel} — run `make air-baseline`")

    movement = sum(lower - opt for lower, opt in current.values())

    if failures or grew or stale or missing or rose or stale_known:
        print(f"opt-gate: FAIL — {len(failures)} pipeline, {len(grew)} grew, "
              f"{len(rose)} rose, {len(stale)} stale, {len(missing)} missing, "
              f"{len(stale_known)} stale-known")
        return 1
    if movement <= 0:
        print(f"opt-gate: FAIL — optimizer moved nothing (movement={movement}); "
              "a disabled pass must fail here")
        return 1

    print(f"opt-gate: PASS — emitted {len(emitted)} ({refused} refused, "
          f"{skipped} ledgered), optimized+verified {len(current)}, "
          f"baseline ok, movement {movement} bindings (lower - opt)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
