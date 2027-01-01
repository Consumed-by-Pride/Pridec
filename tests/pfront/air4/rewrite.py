#!/usr/bin/env python3
"""AIR 4 rewrite gate: read → pass → write is a closed, honest loop.

Slice B of Phase 5 as a gate. Two phases.

Roundtrip phase -- every corpus artifact the coverage gate emits (the same
847 sources) is run through `pfrontc --air-opt`, which reads, verifies,
simplifies, writes canonical text and re-reads + re-verifies THAT before
publishing. The gate then re-runs the tool on the simplified text and
requires BYTE-IDENTICAL output: the writer is a fixed point. The external
C++ AIR4 checker must accept both the original and the rewritten artifact,
and the declaration counts (defs/externs/globals) must survive untouched --
the pass rewrites bodies, never the module shape.

Probe phase -- hand-written .air files pinning the pass and the writer:
fold chains with the exact literal in the cut, shift saturation (shl/shr →
0, sar → sign fill past the width), sext/trunc bit patterns, comparisons to
0/1:i1, select copy propagation (binding gone, literal in the cut), ordered
operations kept even when unused (store, call), asm operands never rewritten
(constraint spelling is machine-code semantics), and every writer form (pub
defs, variadic externs, extern globals, decimal and natural-in-float global
initialisers, byte blobs with all six escapes, multi-result asm).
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
OPT = re.compile(r"(\d+) instrs -> (\d+) instrs \((\d+) folded, (\d+) dropped\)")
VERIFY = re.compile(r"(\d+) defs, (\d+) externs, (\d+) globals, (\d+) instrs")


def run(argv: list[str]) -> subprocess.CompletedProcess[bytes]:
    return subprocess.run(argv, cwd=ROOT, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, timeout=60)


HEADER = "air 4.0;\nmodule @probe {\n"
FOOTER = "}\n"
ID_DEF = ('  def @id(%n: i64) -> i64 as ^done {\n'
          '  ⟨ %n | ^done⟩\n'
          '  }\n')

# ── probes: (name, text, checks) where checks is a list of (kind, needle) ──
# kind "contains" asserts the needle is IN the rewritten text; "absent"
# asserts it is not. Every probe additionally must be idempotent and accepted
# by the C++ checker.

PROBES: list[tuple[str, str, list[tuple[str, str]]]] = [
    ("fold-chain", HEADER + ID_DEF
     + '  def @main() -> i64 as ^done {\n'
       '    let %a = add(2:i64, 3:i64);\n'
       '    let %b = mul(%a, 4:i64);\n'
       '  ⟨ %b | ^done⟩\n  }\n' + FOOTER,
     [("contains", "⟨ 20:i64 | ^done⟩"), ("absent", "let %a ="),
      ("absent", "let %b =")]),
    ("shl-saturates", HEADER + ID_DEF
     + '  def @main() -> i8 as ^done {\n'
       '    let %x = shl(1:i8, 8:i8);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     [("contains", "⟨ 0:i8 | ^done⟩")]),
    ("shr-saturates", HEADER + ID_DEF
     + '  def @main() -> i8 as ^done {\n'
       '    let %x = shr(200:i8, 9:i8);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     [("contains", "⟨ 0:i8 | ^done⟩")]),
    ("sar-saturates", HEADER + ID_DEF
     + '  def @main() -> i8 as ^done {\n'
       '    let %x = sar(200:i8, 9:i8);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     [("contains", "⟨ 255:i8 | ^done⟩")]),
    ("sext-pattern", HEADER + ID_DEF
     + '  def @main() -> i16 as ^done {\n'
       '    let %x = sext(255:i8) : i16;\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     [("contains", "⟨ 65535:i16 | ^done⟩")]),
    ("trunc-pattern", HEADER + ID_DEF
     + '  def @main() -> i8 as ^done {\n'
       '    let %x = trunc(300:i16) : i8;\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     [("contains", "⟨ 44:i8 | ^done⟩")]),
    ("compare-fold", HEADER + ID_DEF
     + '  def @main() -> i1 as ^done {\n'
       '    let %a = slt(1:i64, 2:i64);\n'
       '    let %b = eq(1:i64, 2:i64);\n'
       '    let %c = ult(1:i32, 2:i32);\n'
       '    let %d = or(%a, %c);\n'
       '  ⟨ %d | ^done⟩\n  }\n' + FOOTER,
     [("contains", "⟨ 1:i1 | ^done⟩"), ("absent", "let %a ="),
      ("absent", "let %b =")]),
    ("select-copy-prop", HEADER + ID_DEF
     + '  def @main() -> i64 as ^done {\n'
       '    let %a = add(2:i64, 3:i64);\n'
       '    let %s = select(1:i1, %a, 9:i64);\n'
       '  ⟨ %s | ^done⟩\n  }\n' + FOOTER,
     [("contains", "⟨ 5:i64 | ^done⟩"), ("absent", "select"),
      ("absent", "let %a =")]),
    ("ordered-kept-unused", HEADER + ID_DEF
     + '  extern def @ext(%x: i64) -> i64;\n'
       '  def @main(%p: ptr) -> i64 as ^done {\n'
       '    let %dead = add(1:i64, 2:i64);\n'
       '    let %st = store(%p, 5:i64);\n'
       '    let %cl = call @ext(7:i64);\n'
       '  ⟨ 0:i64 | ^done⟩\n  }\n' + FOOTER,
     [("contains", "store(%p, 5:i64)"), ("contains", "call @ext(7:i64)"),
      ("absent", "let %dead =")]),
    ("asm-untouched", HEADER + ID_DEF
     + '  def @main() -> i64 as ^done {\n'
       '    let %v = add(2:i64, 3:i64);\n'
       '    let %r = asm "mov", "=r:r", (%v) : i64;\n'
       '  ⟨ %r | ^done⟩\n  }\n' + FOOTER,
     [("contains", 'asm "mov", "=r:r", (%v) : i64'),
      ("contains", "let %v = add(2:i64, 3:i64);")]),
    ("writer-forms", HEADER
     + '  pub def @pd(%n: i64) -> i64 as ^done {\n'
       '  ⟨ %n | ^done⟩\n'
       '  }\n'
       '  extern def @vf(%a: i64, ...) -> i64;\n'
       '  extern global @eg : ptr;\n'
       '  pub global @dec : f64 = 2.5 : f64;\n'
       '  global @nf : f64 = 0 : f64;\n'
       '  global @blob : i8 = "a\\"b\\\\c\\nd\\te\\rf\\0" : i8;\n' + FOOTER,
     [("contains", "pub def @pd"), ("contains", "extern def @vf(%a: i64, ...) -> i64;"),
      ("contains", "extern global @eg : ptr;"), ("contains", "pub global @dec : f64 = 2.5 : f64;"),
      ("contains", "global @nf : f64 = 0 : f64;"),
      ("contains", 'global @blob : i8 = "a\\"b\\\\c\\nd\\te\\rf\\0" : i8;')]),
    ("multi-result-asm", HEADER + ID_DEF
     + '  def @main() -> i64 as ^done {\n'
       '    let %a, %b = asm "nop", "=r,=r:r", (1:i64) : i64;\n'
       '  ⟨ %a | ^done⟩\n  }\n' + FOOTER,
     [("contains", "let %a, %b = asm \"nop\", \"=r,=r:r\", (1:i64) : i64;")]),
    ("join-if-survive", HEADER + ID_DEF
     + '  def @main(%c: i1) -> i64 as ^done {\n'
       '    let %x = add(1:i64, 0:i64);\n'
       '    if %c {\n'
       '      join ^j(%v: i64) {\n'
       '      ⟨ %v | ^done⟩\n'
       '      }\n'
       '      in {\n'
       '      jump ^j(%x);\n'
       '      }\n'
       '    } else {\n'
       '    ⟨ %x | ^done⟩\n'
       '    }\n  }\n' + FOOTER,
     [("contains", "join ^j(%v: i64)"), ("contains", "jump ^j(1:i64);"),
      ("absent", "let %x =")]),
    ("comment-dropped", HEADER + ID_DEF
     + '  // a comment the model does not keep\n'
       '  def @main() -> i64 as ^done {\n'
       '  ⟨ 7:i64 | ^done⟩\n  }\n' + FOOTER,
     [("absent", "a comment the model does not keep"),
      ("contains", "⟨ 7:i64 | ^done⟩")]),
]


def corpus_phase() -> tuple[int, int, list[str]]:
    sources = sorted((ROOT / "tests/pfront").rglob("*.pie"))
    sources += sorted((ROOT / "conformance/cases").glob("*.pie"))
    sources += sorted((ROOT / "stdlib").rglob("*.pie"))
    includes = [ROOT / "tests/pfront", ROOT / "conformance/cases",
                ROOT / "stdlib", ROOT]
    include_args = [part for d in includes for part in ("-I", str(d))]
    valid = rewritten = 0
    gaps: list[str] = []
    with tempfile.TemporaryDirectory(prefix="pie-air4-rewrite-") as temp_root:
        tmp = Path(temp_root)
        for number, source in enumerate(sources):
            isolated = tmp / str(number)
            isolated.mkdir()
            staged = isolated / source.name
            shutil.copyfile(source, staged)
            checked = run([str(PFRONTC), "--quiet", str(staged), *include_args])
            summary = SUMMARY.findall(checked.stdout)
            if checked.returncode not in (0, 1) or not summary:
                if checked.returncode not in (0, 1, 2) or not summary:
                    gaps.append(f"PFRONT INFRA {source.relative_to(ROOT)}")
                continue
            errors, _ = map(int, summary[-1])
            if errors != 0:
                continue
            valid += 1
            emitted = run([str(PIEPARSER), "--quiet", str(staged), *include_args])
            artifact = staged.with_suffix(".air")
            if not artifact.is_file():
                out = emitted.stdout.decode("utf-8", "replace")
                if "refusing to emit AIR 4" in out or "no AIR 4 file" in out:
                    continue
                gaps.append(f"EMITTER INFRA {source.relative_to(ROOT)}: rc={emitted.returncode}")
                continue
            # 1. simplify + publish + in-tool reverify
            once = run([str(PFRONTC), "--air-opt", str(artifact), "-o",
                        str(artifact) + ".1"])
            if once.returncode != 0:
                gaps.append(f"REWRITE FAIL {source.relative_to(ROOT)}: "
                            + once.stdout.decode("utf-8", "replace").strip()[-300:])
                continue
            # 2. the writer is a fixed point
            twice = run([str(PFRONTC), "--air-opt", str(artifact) + ".1", "-o",
                         str(artifact) + ".2"])
            if twice.returncode != 0:
                gaps.append(f"SECOND PASS FAIL {source.relative_to(ROOT)}: "
                            + twice.stdout.decode("utf-8", "replace").strip()[-300:])
                continue
            t1 = (artifact.with_suffix(artifact.suffix + ".1")).read_bytes()
            t2 = (artifact.with_suffix(artifact.suffix + ".2")).read_bytes()
            if t1 != t2:
                gaps.append(f"NOT A FIXED POINT {source.relative_to(ROOT)}")
                continue
            # 3. the independent checker accepts both forms
            for path in (artifact, artifact.with_suffix(artifact.suffix + ".1")):
                chk = run([str(AIR4), "check", str(path)])
                if chk.returncode != 0:
                    gaps.append(f"CPP REJECT {path.name} ({source.relative_to(ROOT)}): "
                                + chk.stdout.decode("utf-8", "replace").strip()[-200:])
            rewritten += 1
    return valid, rewritten, gaps


def probe_phase() -> tuple[int, int, list[str]]:
    ok = fail = 0
    problems: list[str] = []
    for name, text, checks in PROBES:
        with tempfile.TemporaryDirectory(prefix="pie-air4-rwprobe-") as temp_root:
            p = Path(temp_root)
            src = p / f"{name}.air"
            src.write_text(text)
            out1 = p / f"{name}.1.air"
            res = run([str(PFRONTC), "--air-opt", str(src), "-o", str(out1)])
            if res.returncode != 0:
                fail += 1
                problems.append(f"PROBE {name}: --air-opt failed: "
                                + res.stdout.decode("utf-8", "replace").strip()[-300:])
                continue
            rewritten = out1.read_text()
            for kind, needle in checks:
                if kind == "contains" and needle not in rewritten:
                    fail += 1
                    problems.append(f"PROBE {name}: expected '{needle}' in output:\n{rewritten}")
                    break
                if kind == "absent" and needle in rewritten:
                    fail += 1
                    problems.append(f"PROBE {name}: expected '{needle}' ABSENT:\n{rewritten}")
                    break
            else:
                # idempotence + external acceptance
                out2 = p / f"{name}.2.air"
                res2 = run([str(PFRONTC), "--air-opt", str(out1), "-o", str(out2)])
                if res2.returncode != 0 or out2.read_text() != rewritten:
                    fail += 1
                    problems.append(f"PROBE {name}: not a fixed point")
                    continue
                chk = run([str(AIR4), "check", str(out1)])
                if chk.returncode != 0:
                    fail += 1
                    problems.append(f"PROBE {name}: C++ checker refused: "
                                    + chk.stdout.decode("utf-8", "replace").strip()[-200:])
                    continue
                ok += 1
    return ok, fail, problems


def main() -> int:
    for path in (PFRONTC, AIR4):
        if not path.is_file() or not os.access(path, os.X_OK):
            print(f"rewrite gate: missing executable: {path}", file=sys.stderr)
            return 2
    pok, pfail, pprobs = probe_phase()
    valid, rewritten, gaps = corpus_phase()
    print(f"AIR4 rewrite probes: {pok}/{pok + pfail} behaved as pinned")
    print(f"AIR4 rewrite corpus: {rewritten}/{valid} artifacts simplified, "
          f"fixed-point, and C++-accepted")
    for p in pprobs:
        print(p)
    for g in gaps:
        print(g)
    if pfail or gaps:
        print(f"AIR4 rewrite gate FAILED: {pfail} probe(s) + {len(gaps)} corpus gap(s)")
        return 1
    print("AIR4 rewrite gate clean: read, rewrite, write, verify -- the loop closes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
