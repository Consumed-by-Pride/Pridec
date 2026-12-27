#!/usr/bin/env python3
"""Corpus coverage gate for clean Pfront/conformance/stdlib .pie programs.

A source is in scope when the normal Pfront frontend accepts it without errors
(warnings remain allowed, matching Pride's default untyped policy). Every such
source must be emitted as AIR 4 and accepted by the independent AIR4 checker.
This gate intentionally fails while any valid source is refused or omitted,
and it blocks `make test` / CI accordingly.
"""
from __future__ import annotations

import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
PFRONTC = Path(os.environ.get("PFRONTC", ROOT / "pfrontc")).resolve()
PIEPARSER = Path(os.environ.get("PIEPARSER", ROOT / "pieparser")).resolve()
AIR4 = Path(os.environ.get("AIR4", ROOT / "AIR/build/air4")).resolve()
SUMMARY = re.compile(rb"errors=(\d+)\s+warnings=(\d+)")


def run(argv: list[str]) -> subprocess.CompletedProcess[bytes]:
    return subprocess.run(argv, cwd=ROOT, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, timeout=60)


def main() -> int:
    for path in (PFRONTC, PIEPARSER, AIR4):
        if not path.is_file() or not os.access(path, os.X_OK):
            print(f"coverage gate: missing executable: {path}", file=sys.stderr)
            return 2

    sources = sorted((ROOT / "tests/pfront").rglob("*.pie"))
    sources += sorted((ROOT / "conformance/cases").glob("*.pie"))
    sources += sorted((ROOT / "stdlib").rglob("*.pie"))
    # Resolve normal imports from both primary suites and the standard library.
    includes = [ROOT / "tests/pfront", ROOT / "conformance/cases",
                ROOT / "stdlib", ROOT]
    include_args = [part for directory in includes for part in ("-I", str(directory))]
    valid = lowered = verified = 0
    gaps: list[str] = []

    with tempfile.TemporaryDirectory(prefix="pie-air4-coverage-") as temp_root:
        temp_root_path = Path(temp_root)
        for number, source in enumerate(sources):
            isolated = temp_root_path / str(number)
            isolated.mkdir()
            staged = isolated / source.name
            shutil.copyfile(source, staged)

            checked = run([str(PFRONTC), "--quiet", str(staged), *include_args])
            summary = SUMMARY.findall(checked.stdout)
            if checked.returncode not in (0, 1) or not summary:
                # The source is invalid under the normal Pfront contract, not a
                # lowering gap. A malformed compiler result is reported below.
                if checked.returncode not in (0, 1, 2) or not summary:
                    gaps.append(f"PFRONT INFRA {source.relative_to(ROOT)}")
                continue
            errors, _warnings = map(int, summary[-1])
            if errors != 0:
                continue
            valid += 1

            emitted = run([str(PIEPARSER), "--quiet", str(staged), *include_args])
            artifact = staged.with_suffix(".air")
            output = emitted.stdout.decode("utf-8", "replace").strip().splitlines()
            air4_lines = [line for line in output if "air4:" in line]
            # Exit 0 is a clean emit; exit 1 means warnings were reported on the
            # same run. Both write the artifact. A documented refusal writes a
            # source-located `air4:` diagnostic and no artifact at all. Anything
            # else -- a signal, an unexpected exit, an artifact on a failed run --
            # is a compiler defect, never filed as a lowering gap.
            refused = (not artifact.is_file() and bool(air4_lines)
                       and ("no AIR 4 file written" in air4_lines[-1]
                            or "refusing to emit AIR 4" in air4_lines[-1]))
            detail = air4_lines[-1] if air4_lines else (output[-1] if output else f"exit {emitted.returncode}")
            if emitted.returncode in (0, 1) and air4_lines and artifact.is_file():
                lowered += 1
            elif emitted.returncode >= 0 and refused:
                gaps.append(f"LOWERING GAP {source.relative_to(ROOT)}: {detail}")
                continue
            else:
                gaps.append(f"EMITTER INFRA {source.relative_to(ROOT)}: rc={emitted.returncode} {detail}")
                continue

            verified_run = run([str(AIR4), "check", str(artifact)])
            if verified_run.returncode != 0:
                detail = verified_run.stdout.decode("utf-8", "replace").strip().splitlines()
                gaps.append(f"AIR4 INVALID {source.relative_to(ROOT)}: " +
                            (detail[-1] if detail else f"exit {verified_run.returncode}"))
                continue
            verified += 1

    print(f"AIR4 source coverage: {verified}/{valid} valid Pfront/conformance/stdlib sources lowered and verified")
    if gaps:
        for gap in gaps:
            print(gap)
        print(f"AIR4 coverage incomplete: {len(gaps)} gap(s)")
        return 1
    print("AIR4 coverage complete for the current Pfront + conformance + stdlib corpus")
    return 0


if __name__ == "__main__":
    sys.exit(main())
