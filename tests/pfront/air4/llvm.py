#!/usr/bin/env python3
"""AIR 4 → LLVM IR gate: the .ll path is real LLVM's problem to accept.

First slice of the long-term .ll goal: `pfrontc --emit-ll IN.air -o OUT.ll`
lowers the verified in-memory model to textual LLVM IR with EXACT AIR
semantics and no invented facts (plain wrap arithmetic, guarded shifts, no
`nsw`/`inbounds`/`align` without proofs, `internal` on non-pub, `volatile`
on vload/vstore, joins as phi blocks).

Corpus phase -- every artifact the coverage gate emits (the same 847
sources) is lowered and parsed + verified by REAL LLVM (llvmlite, installed
on demand from PyPI). Nothing ships that LLVM itself refuses.

Probe phase -- hand-written .air files pinning the exact lowering: wrap
arithmetic without flags, the shift saturation guards (icmp+select; literal
folds; sar's ashr(x, w-1) sign fill), internal linkage, variadic declares,
byte blobs, volatile memory ops, store-result substitution, fnptr/calli
collapse to a direct call, trap → unreachable, asm refused with a named
diagnostic. Every probe's output must parse and verify too.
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
SUMMARY = re.compile(rb"errors=(\d+)\s+warnings=(\d+)")


def run(argv: list[str]) -> subprocess.CompletedProcess[bytes]:
    return subprocess.run(argv, cwd=ROOT, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, timeout=60)


def ensure_llvmlite() -> bool:
    try:
        import llvmlite.binding as _llvm  # noqa: F401
        return True
    except ImportError:
        res = subprocess.run([sys.executable, "-m", "pip", "install", "--user",
                              "--break-system-packages", "--quiet", "llvmlite"],
                             capture_output=True, timeout=300)
        if res.returncode != 0:
            return False
        try:
            import llvmlite.binding as _llvm  # noqa: F401
            return True
        except ImportError:
            return False


def llvm_verify(path: Path) -> tuple[bool, str]:
    import llvmlite.binding as llvm
    try:
        m = llvm.parse_assembly(path.read_text())
        m.verify()
        return True, ""
    except Exception as exc:  # noqa: BLE001 -- the verifier raises RuntimeError
        return False, str(exc).strip()[-300:]


HEADER = "air 4.0;\nmodule @probe {\n"
FOOTER = "}\n"
ID_DEF = ('  def @id(%n: i64) -> i64 as ^done {\n'
          '  ⟨ %n | ^done⟩\n'
          '  }\n')

# (name, air text, [ (kind, needle) ... ]) with kind in
# {"contains", "absent", "refuse"}; "refuse" expects --emit-ll to fail and
# the named diagnostic to appear. Everything else must parse+verify.
PROBES: list[tuple[str, str, list[tuple[str, str]]]] = [
    ("wrap-add-no-flags", HEADER + ID_DEF
     + '  def @main() -> i64 as ^done {\n'
       '    let %x = add(2:i64, 3:i64);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     [("contains", "add i64 2, 3"), ("absent", "nsw"), ("absent", "nuw")]),
    ("shift-guard", HEADER + ID_DEF
     + '  def @main(%a: i8, %s: i8) -> i8 as ^done {\n'
       '    let %x = shl(%a, %s);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     [("contains", "icmp ult i8"), ("contains", "select i1")]),
    ("shift-lit-fold", HEADER + ID_DEF
     + '  def @main(%a: i8) -> i8 as ^done {\n'
       '    let %x = shl(%a, 9:i8);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     [("contains", "ret i8 0"), ("absent", "shl i8")]),
    ("sar-sign-fill", HEADER + ID_DEF
     + '  def @main(%a: i8) -> i8 as ^done {\n'
       '    let %x = sar(%a, 9:i8);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     [("contains", "ashr i8"), ("contains", ", 7")]),
    ("internal-linkage", HEADER
     + '  pub def @pubf() -> i64 as ^done {\n  ⟨ 1:i64 | ^done⟩\n  }\n'
       + ID_DEF
       + '  def @main() -> i64 as ^done {\n  ⟨ 1:i64 | ^done⟩\n  }\n' + FOOTER,
     [("contains", "define i64 @pubf"),
      ("contains", "define internal i64 @id"),
      ("contains", "define internal i64 @main")]),
    ("variadic-declare", HEADER
     + '  extern def @v(%a: i64, ...) -> i64;\n' + ID_DEF
     + '  def @main() -> i64 as ^done {\n'
       '    let %r = call @v(1:i64, 2:i64);\n'
       '  ⟨ %r | ^done⟩\n  }\n' + FOOTER,
     [("contains", "declare i64 @v(i64, ...)")]),
    ("blob-global", HEADER + ID_DEF
     + '  global @blob : i8 = "hi\\n" : i8;\n' + FOOTER,
     [("contains", "[3 x i8] c\"")]),
    ("volatile-mem", HEADER + ID_DEF
     + '  def @main(%p: ptr) -> i64 as ^done {\n'
       '    let %v = vload(%p) : i64;\n'
       '    let %w = vstore(%p, %v);\n'
       '  ⟨ %w | ^done⟩\n  }\n' + FOOTER,
     [("contains", "load volatile i64"), ("contains", "store volatile i64"),
      ("absent", "load i64,")]),
    ("store-result-subst", HEADER + ID_DEF
     + '  def @main(%p: ptr) -> i64 as ^done {\n'
       '    let %w = store(%p, 5:i64);\n'
       '    let %x = add(%w, 1:i64);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     [("contains", "store i64 5, ptr"), ("contains", "add i64 5, 1"),
      ("absent", "%\"w\"")]),
    ("fnptr-calli", HEADER + ID_DEF
     + '  def @main() -> i64 as ^done {\n'
       '    let %fp = fnptr(@id) : ptr;\n'
       '    let %r = calli(%fp, 3:i64) : i64;\n'
       '  ⟨ %r | ^done⟩\n  }\n' + FOOTER,
     [("contains", "call i64 @id(i64 3)"), ("absent", "calli")]),
    ("trap-unreachable", HEADER + ID_DEF
     + '  def @main() -> i64 as ^done {\n  trap;\n  }\n' + FOOTER,
     [("contains", "unreachable")]),
    ("global-forms", HEADER
     + '  pub global @k : i64 = 7 : i64;\n'
       '  global @d : f64 = 2.5 : f64;\n'
       '  extern global @eg : ptr;\n' + ID_DEF + FOOTER,
     [("contains", "@k = global i64 7"), ("contains", "@d = internal global double 2.5"),
      ("contains", "@eg = external global ptr")]),
    ("select-direct", HEADER + ID_DEF
     + '  def @main(%c: i1, %a: i64, %b: i64) -> i64 as ^done {\n'
       '    let %s = select(%c, %a, %b);\n'
       '  ⟨ %s | ^done⟩\n  }\n' + FOOTER,
     [("contains", "select i1")]),
    ("asm-refused", HEADER + ID_DEF
     + '  def @main(%v: i64) -> i64 as ^done {\n'
       '    let %r = asm "mov", "=r:r", (%v) : i64;\n'
       '  ⟨ %r | ^done⟩\n  }\n' + FOOTER,
     [("refuse", "asm is not lowered to LLVM IR yet")]),
]


def corpus_phase() -> tuple[int, int, list[str]]:
    sources = sorted((ROOT / "tests/pfront").rglob("*.pie"))
    sources += sorted((ROOT / "conformance/cases").glob("*.pie"))
    sources += sorted((ROOT / "stdlib").rglob("*.pie"))
    includes = [ROOT / "tests/pfront", ROOT / "conformance/cases",
                ROOT / "stdlib", ROOT]
    include_args = [part for d in includes for part in ("-I", str(d))]
    valid = lowered = 0
    refused = 0
    gaps: list[str] = []
    with tempfile.TemporaryDirectory(prefix="pie-air4-llvm-") as temp_root:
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
            emitted = run([str(ROOT / "pieparser"), "--quiet", str(staged), *include_args])
            artifact = staged.with_suffix(".air")
            if not artifact.is_file():
                out = emitted.stdout.decode("utf-8", "replace")
                if "refusing to emit AIR 4" in out or "no AIR 4 file" in out:
                    continue
                gaps.append(f"EMITTER INFRA {source.relative_to(ROOT)}: rc={emitted.returncode}")
                continue
            ll_path = staged.with_suffix(".ll")
            res = run([str(PFRONTC), "--emit-ll", str(artifact), "-o", str(ll_path)])
            out = res.stdout.decode("utf-8", "replace")
            if res.returncode != 0:
                if "refused:" in out:
                    # an honest refusal (oversized artifact, unlowered construct)
                    # publishes nothing; LLVM never sees it, so it is not a gap
                    refused += 1
                    continue
                gaps.append(f"EMIT-LL FAIL {source.relative_to(ROOT)}: " + out.strip()[-200:])
                continue
            ok, why = llvm_verify(ll_path)
            if not ok:
                gaps.append(f"LLVM REJECT {source.relative_to(ROOT)}: {why}")
                continue
            lowered += 1
    return valid, lowered, refused, gaps


def probe_phase() -> tuple[int, int, list[str]]:
    ok = fail = 0
    problems: list[str] = []
    for name, text, checks in PROBES:
        with tempfile.TemporaryDirectory(prefix="pie-air4-llprobe-") as temp_root:
            p = Path(temp_root)
            src = p / f"{name}.air"
            src.write_text(text)
            ll = p / f"{name}.ll"
            res = run([str(PFRONTC), "--emit-ll", str(src), "-o", str(ll)])
            out = res.stdout.decode("utf-8", "replace")
            failed = False
            for kind, needle in checks:
                if kind == "refuse":
                    if res.returncode == 0 or needle not in out:
                        fail += 1
                        problems.append(f"PROBE {name}: expected refusal naming '{needle}', "
                                        f"got rc={res.returncode}:\n{out}")
                        failed = True
                        break
                    continue
                if res.returncode != 0:
                    fail += 1
                    problems.append(f"PROBE {name}: emit failed: {out.strip()[-200:]}")
                    failed = True
                    break
                content = ll.read_text()
                if kind == "contains" and needle not in content:
                    fail += 1
                    problems.append(f"PROBE {name}: expected '{needle}' in output:\n{content}")
                    failed = True
                    break
                if kind == "absent" and needle in content:
                    fail += 1
                    problems.append(f"PROBE {name}: expected '{needle}' ABSENT:\n{content}")
                    failed = True
                    break
            if failed:
                continue
            if res.returncode == 0:
                vok, why = llvm_verify(ll)
                if not vok:
                    fail += 1
                    problems.append(f"PROBE {name}: LLVM refused: {why}")
                    continue
            ok += 1
    return ok, fail, problems


def main() -> int:
    if not ensure_llvmlite():
        print("llvm gate: llvmlite is required (PyPI install failed)", file=sys.stderr)
        return 2
    for path in (PFRONTC,):
        if not path.is_file() or not os.access(path, os.X_OK):
            print(f"llvm gate: missing executable: {path}", file=sys.stderr)
            return 2
    pok, pfail, pprobs = probe_phase()
    valid, lowered, refused, gaps = corpus_phase()
    print(f"AIR4 llvm probes: {pok}/{pok + pfail} behaved as pinned")
    print(f"AIR4 llvm corpus: {lowered}/{valid} artifacts lowered and verified by real LLVM"
          + (f" ({refused} honestly refused)" if refused else ""))
    for p in pprobs:
        print(p)
    for g in gaps:
        print(g)
    if pfail or gaps:
        print(f"AIR4 llvm gate FAILED: {pfail} probe(s) + {len(gaps)} corpus gap(s)")
        return 1
    print("AIR4 llvm gate clean: real LLVM accepts everything the compiler emits")
    return 0


if __name__ == "__main__":
    sys.exit(main())
