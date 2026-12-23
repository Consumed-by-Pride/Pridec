"""opt-gate: the corpus-wide optimizer gate. Compares four pipelines.

For every `.pie` source in tests/pfront, conformance/cases, examples and
legacy/tests that `pfrontc` emits AIR for, and for every source the
optimizer handles:

  1. `air4 lower`        — plain lowering (the control)
  2. `air4 optimize`     — AIR pass, lowering, LAIR pass (must succeed)
  3. `air4 check`        — the optimized result must verify
  4. `air4 optimize-air` — AIR pass only; its output is re-read and verified
     by `air4 ops`, and the AIR-stage join/jump/calli counters are taken
     before and after (`air4 ops` on the input and on the output)

Failures: a source that lowers but does not optimize, whose optimized result
fails `check`, or whose AIR-stage output fails to re-read is a failure; a
source that refuses to lower is a refusal and is counted, not optimized.
Every optimized source is compared against BASELINE.tsv: the LAIR binding
count may not grow past `lower` or rise above the recorded `opt`, and the
AIR-stage join and transfer (jump+cut) counts may not rise above the
recorded after-counts. Corpus-wide, the LAIR movement must be positive and
the AIR-stage join and transfer totals must move strictly down — a disabled
or no-op pass moves nothing and fails here, which is the roadmap's
"a test that fails when the pass is disabled" rule.

The pass itself is allowed to rewrite joins: a single-entry join is inlined
into its one jump site (β-reduction), unused join parameters are dropped
(a unary join's last parameter rewrites its cut sites to `jump ^j()`), and
a join with no entry from outside its continuation is deleted. `jumps` in
this gate counts jump AND cut ends, so those rewrites cannot register as a
spurious regression.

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
    """Stage the corpus tree in tmp, emit .air, return ([(rel, air)], refused).

    The whole tree is staged — not one file per run — because sibling
    modules resolve next to their importers: a lone copy turned every
    multi-module program into a false refusal. pfrontc writes .air only
    for the target file, so the shared tree stays race-free.
    """
    pie_files: list[Path] = []
    for d in EMIT_DIRS:
        pie_files.extend(sorted((ROOT / d).rglob("*.pie")))
    if not pie_files:
        die("corpus produced no .pie files")

    work = tmp / "src"
    ignore = shutil.ignore_patterns("*.air", "*.o", "*.out", "__pycache__")
    for d in [*EMIT_DIRS, "stdlib"]:
        src = ROOT / d
        if not src.is_dir():
            continue
        shutil.copytree(src, work / d, ignore=ignore, dirs_exist_ok=True)

    def emit(indexed: tuple[int, Path]) -> tuple[str, Path | None]:
        i, pie = indexed
        staged = work / pie.relative_to(ROOT)
        if not staged.is_file():
            return str(pie.relative_to(ROOT)), None
        r = run([str(PFRONTC), "--quiet", str(staged),
                 "-I", str(work / "tests/pfront"),
                 "-I", str(work / "conformance/cases"),
                 "-I", str(work / "stdlib"),
                 "-I", str(work)])
        air = staged.with_suffix(".air")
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


def ops_of(text: bytes) -> dict[str, int]:
    """IR counters of one AIR program: joins, jumps, cuts, callis, ..."""
    r = run([str(AIR4), "ops", "-"], stdin=text)
    if r.returncode != 0:
        raise RuntimeError(r.stderr.decode(errors='replace').strip()[:300])
    return json.loads(r.stdout)


def transfers(ops: dict[str, int]) -> int:
    """Jump and cut ends together: both are transfers to a continuation."""
    return ops["jumps"] + ops["cuts"]


def load_baseline() -> dict[str, tuple]:
    """name -> (lower, opt) or (lower, opt, air) with air the six AIR-stage
    counts (joins, joins_o, transfers, transfers_o, callis, callis_o).
    Rows written before the AIR-stage columns existed carry no air tuple."""
    rows: dict[str, tuple] = {}
    if not BASELINE.is_file():
        return rows
    for line in BASELINE.read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) < 3:
            die(f"malformed baseline row: {line!r}")
        name, lower, opt = parts[0], int(parts[1]), int(parts[2])
        air = tuple(int(v) for v in parts[3:9]) if len(parts) >= 9 else None
        rows[name] = (lower, opt, air)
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

        def analyze(item: tuple[str, Path]) -> tuple | str | None:
            rel, air = item
            if rel in known:
                return None  # ledgered gap — checked for staleness below
            try:
                air_before = ops_of(air.read_bytes())
            except RuntimeError as e:
                return f"OPS {rel}: {e}"
            lowered = run([str(AIR4), "lower", str(air)])
            if lowered.returncode != 0:
                return f"LOWER {rel}: {lowered.stderr.decode(errors='replace').strip().splitlines()[:1]}"
            optimized = run([str(AIR4), "optimize", str(air)])
            if optimized.returncode != 0:
                return f"OPTIMIZE {rel}: {(optimized.stderr or optimized.stdout).decode(errors='replace').strip().splitlines()[:1]}"
            checked = run([str(AIR4), "check", "-"], stdin=optimized.stdout)
            if checked.returncode != 0:
                return f"CHECK {rel}: {checked.stderr.decode(errors='replace').strip().splitlines()[:1]}"
            optimized_air = run([str(AIR4), "optimize-air", str(air)])
            if optimized_air.returncode != 0:
                return (f"OPTIMIZE-AIR {rel}: "
                        f"{(optimized_air.stderr or optimized_air.stdout).decode(errors='replace').strip().splitlines()[:1]}")
            try:
                air_after = ops_of(optimized_air.stdout)  # re-reads and verifies the output
                # Run 25: trap blocks in the LAIR stages — plain lower
                # versus the full optimize pipeline.
                low_traps = ops_of(lowered.stdout)["traps"]
                opt_traps = ops_of(optimized.stdout)["traps"]
            except RuntimeError as e:
                return f"AIR-CHECK {rel}: {e}"
            return rel, bindings_of(lowered.stdout), bindings_of(optimized.stdout), \
                air_before, air_after, low_traps, opt_traps

        results: list = []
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

        # Run 27: count the specialized handler machinery while the emitted
        # corpus still exists on disk (the temp dir dies with this block).
        hose_push = 0
        hose_perf = 0
        witness = None
        for rel, air in emitted:
            text = air.read_bytes()
            hose_push += text.count(b"call @__pride_push_handler(")
            hose_perf += text.count(b"call @__pride_perform(")
            if rel.endswith("260_handler_dead_frame.pie"):
                witness = (text.count(b"call @__pride_push_handler("),
                           text.count(b"call @__pride_perform("),
                           text.count(b"call @__pride_complete("))

    failures = [r for r in results if isinstance(r, str)]
    current = {r[0]: (r[1], r[2], r[3], r[4]) for r in results if isinstance(r, tuple)}
    traps = {r[0]: (r[5], r[6]) for r in results if isinstance(r, tuple)}
    skipped = sum(1 for r in results if r is None)
    for rel in stale_known:
        print(f"opt-gate: STALE known row (now optimizes cleanly): {rel}"
              f" — remove it from known.tsv")

    if write_baseline:
        if failures:
            for f in failures:
                print(f"opt-gate: {f}")
            die("cannot write baseline while the pipeline fails")
        # known rows carry no counts
        lines = [f"{rel}\t{lower}\t{opt}\t"
                 f"{ab['joins']}\t{aa['joins']}\t"
                 f"{transfers(ab)}\t{transfers(aa)}\t"
                 f"{ab['callis']}\t{aa['callis']}"
                 for rel, (lower, opt, ab, aa) in sorted(current.items())]
        BASELINE.write_text(
            "# per-source counts: plain lower vs air4 optimize (LAIR bindings), then\n"
            "# AIR-stage joins, transfers (jump+cut ends) and callis before/after\n"
            "# `air4 optimize-air` (a cut to ^f.exit is a return, not a transfer)\n"
            "# regenerate with `make air-baseline`; commit the diff as the review\n"
            + "\n".join(lines) + "\n"
        )
        print(f"opt-gate: baseline written — {len(current)} rows, {refused} refused")
        return 0

    for f in failures:
        print(f"opt-gate: {f}")

    grew = [rel for rel, (lower, opt, _, _) in current.items() if opt > lower]
    for rel in grew[:10]:
        lower, opt = current[rel][:2]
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

    # AIR-stage: per-file join/transfer counts may not rise (live) or above
    # the recorded after-counts (baseline); the corpus totals must fall.
    air_regress = [rel for rel, (_, _, ab, aa) in current.items()
                   if aa["joins"] > ab["joins"] or transfers(aa) > transfers(ab)]
    air_rose = [(rel, baseline[rel][2], current[rel][3]) for rel in current
                if rel in baseline and baseline[rel][2] is not None
                and (current[rel][3]["joins"] > baseline[rel][2][1]
                     or transfers(current[rel][3]) > baseline[rel][2][3])]
    for rel, _, _ in air_regress[:10]:
        ab, aa = current[rel][2], current[rel][3]
        print(f"opt-gate: AIR REGRESSION {rel}: joins {ab['joins']}->{aa['joins']}, "
              f"transfers {transfers(ab)}->{transfers(aa)}")
    for rel, was, now in air_rose[:10]:
        print(f"opt-gate: AIR ROSE {rel}: baseline joins {was[1]}/transfers {was[3]} -> "
              f"now {now['joins']}/{transfers(now)}")

    movement = sum(lower - opt for lower, opt, _, _ in current.values())
    joins_before = sum(ab["joins"] for _, _, ab, _ in current.values())
    joins_after = sum(aa["joins"] for _, _, _, aa in current.values())
    jumps_before = sum(transfers(ab) for _, _, ab, _ in current.values())
    jumps_after = sum(transfers(aa) for _, _, _, aa in current.values())
    callis_before = sum(ab["callis"] for _, _, ab, _ in current.values())
    callis_after = sum(aa["callis"] for _, _, _, aa in current.values())

    if failures or grew or stale or missing or rose or stale_known or air_regress or air_rose:
        print(f"opt-gate: FAIL — {len(failures)} pipeline, {len(grew)} grew, "
              f"{len(rose)} rose, {len(stale)} stale, {len(missing)} missing, "
              f"{len(stale_known)} stale-known, {len(air_regress)} air-regress, "
              f"{len(air_rose)} air-rose")
        return 1
    if movement <= 0:
        print(f"opt-gate: FAIL — optimizer moved nothing (movement={movement}); "
              "a disabled pass must fail here")
        return 1
    if joins_after >= joins_before:
        print(f"opt-gate: FAIL — AIR joins did not fall ({joins_before} -> {joins_after}); "
              "a disabled cut-elimination pass must fail here")
        return 1
    if jumps_after >= jumps_before:
        print(f"opt-gate: FAIL — AIR transfers did not fall ({jumps_before} -> {jumps_after}); "
              "a disabled cut-elimination pass must fail here")
        return 1

    # Run 24b: pure bindings that could still sink inside their block.
    # The corpus must contain some (a number that moves) and optimize-air
    # must drain every one of them (a disabled scheduler fails here).
    mis_before = sum(o.get("misplaced", 0) for _, _, o, _ in current.values())
    mis_after = sum(a.get("misplaced", 0) for _, _, _, a in current.values())
    if mis_after:
        print(f"opt-gate: FAIL — {mis_after} pure bindings still misplaced after "
              "optimize-air; a disabled scheduler must fail here")
        return 1
    if mis_before <= 0:
        print("opt-gate: FAIL — no misplaced pure bindings in the corpus "
              "(the scheduling gate needs a number that moves)")
        return 1

    # Run 26: ifs whose arms are equal up to renaming must exist on input
    # and be gone from optimize-air output — a disabled merge fails here.
    mer_before = sum(o.get("mergeable", 0) for _, _, o, _ in current.values())
    mer_after = sum(a.get("mergeable", 0) for _, _, _, a in current.values())
    if mer_after:
        print(f"opt-gate: FAIL — {mer_after} mergeable ifs still present after "
              "optimize-air; a disabled arm merge must fail here")
        return 1
    if mer_before <= 0:
        print("opt-gate: FAIL — no mergeable ifs in the corpus "
              "(the merging gate needs a number that moves)")
        return 1

    # Run 27 (counts collected above, inside the temp dir): the corpus
    # must keep some live frames and performs — numbers that move, from
    # the pre-specialization 69 pushes / 143 performs — and the dead-frame
    # witness must emit exactly one of each (it started at 3/2/3: one
    # dead frame elided, one direct perform dispatched). A disabled
    # specialization fails here. The anchors are the pre-specialization
    # totals for the corpus as it stands: Rung 27 measured 62/134 on the
    # then-emitting set, and Rung 28 admitted examples/pride/
    # make_any_computer_nerd_go_crazy{,_tiny} (7 pushes / 9 performs even
    # after specialization, so at least that many before it) while fp01,
    # kernel, fs02 and the asm fixtures carry no hose machinery.
    if witness is None:
        print("opt-gate: FAIL — dead-frame witness missing from the corpus")
        return 1
    if witness != (1, 1, 1):
        print(f"opt-gate: FAIL — dead-frame witness emitted push/perform/complete "
              f"{witness[0]}/{witness[1]}/{witness[2]}, expected 1/1/1 "
              "(elision or direct dispatch disabled must fail here)")
        return 1
    if not (0 < hose_push < 69):
        print(f"opt-gate: FAIL — handler pushes {hose_push} outside (0, 69); "
              "the corpus must keep live frames but fewer than the "
              "pre-specialization 69")
        return 1
    if not (0 < hose_perf < 143):
        print(f"opt-gate: FAIL — perform walks {hose_perf} outside (0, 143); "
              "direct dispatch must cut runtime walks below the "
              "pre-specialization 143")
        return 1

    # Run 25: a trap block may not appear where the lowered form had none,
    # and the corpus total must strictly fall — a disabled proof pass fails
    # here. The AIR stage may only lose traps, never gain them.
    trap_rise = [(rel, before, after) for rel, (before, after) in traps.items()
                 if after > before]
    for rel, before, after in trap_rise[:10]:
        print(f"opt-gate: TRAP RISE {rel}: {before} -> {after} trap blocks")
    air_trap_rise = [rel for rel, (_, _, ab, aa) in current.items()
                     if aa.get("traps", 0) > ab.get("traps", 0)]
    for rel in air_trap_rise[:10]:
        print(f"opt-gate: AIR TRAP RISE {rel}: "
              f"{current[rel][2]['traps']} -> {current[rel][3]['traps']} trap blocks")
    traps_before = sum(before for before, _ in traps.values())
    traps_after = sum(after for _, after in traps.values())
    if trap_rise or air_trap_rise:
        print(f"opt-gate: FAIL — {len(trap_rise)} trap-rise, "
              f"{len(air_trap_rise)} air-trap-rise")
        return 1
    if traps_after >= traps_before:
        print(f"opt-gate: FAIL — traps did not fall ({traps_before} -> {traps_after}); "
              "a disabled trap-pruning pass must fail here")
        return 1

    print(f"opt-gate: PASS — emitted {len(emitted)} ({refused} refused, "
          f"{skipped} ledgered), optimized+verified {len(current)}, "
          f"baseline ok, movement {movement} bindings (lower - opt), "
          f"AIR joins {joins_before}->{joins_after}, "
          f"transfers {jumps_before}->{jumps_after}, "
          f"callis {callis_before}->{callis_after}, "
          f"misplaced {mis_before}->{mis_after}, "
          f"traps {traps_before}->{traps_after}, "
          f"mergeable {mer_before}->{mer_after}, "
          f"hose pushes {hose_push} (was 69), performs {hose_perf} (was 143)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
