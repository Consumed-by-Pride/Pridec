#!/usr/bin/env python3
"""AIR 4 read-back gate: the compiler reads its own artifact contract.

Two phases, one gate.

Roundtrip phase -- every corpus source the normal frontend accepts (the same
discovery rule coverage.py uses) is emitted through pieparser, then the
artifact is read back and verified by the IN-COMPILER reader/verifier
(`pfrontc --verify-air`, air4_read.c3 + air4_verify.c3). The external C++
AIR4 checker is a different gate (coverage.py); this one proves the compiler
itself owns the contract it emits.

Probe phase -- hand-written .air files pinning the lexer, the parser and the
verifier rules: a BOM, a NUL byte, a wrong version spelling, a leading-zero
natural, a bad escape, a string crossing a line, shadowing (even in disjoint
branches), the typing matrix (same-width conversion, float in an integer op,
i1 condition on `if`, arity and type mismatches on calls and joins, cut to an
unknown destination, jump to the return consumer, join parameters bleeding
into C, destination declared twice, gptr to an undeclared global, out-of-scope
operands) and one positive battery exercising the whole legal surface
(globals with natural/decimal/string initialisers, externs including a
variadic one, every conversion, the memory ops, select, fnptr/gptr/calli,
nested joins with `if`, `trap`).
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
SUMMARY = re.compile(rb"errors=(\d+)\s+warnings=(\d+)")
VERIFY = re.compile(r"(\d+) checks, (\d+) errors")


def run(argv: list[str]) -> subprocess.CompletedProcess[bytes]:
    return subprocess.run(argv, cwd=ROOT, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, timeout=60)


# ── the probes ──────────────────────────────────────────────────────────────
# (name, text, expect) with expect in {"accept", "reject"}; `needle` is a
# diagnostic substring the rejection must contain, when pinned.

HEADER = "air 4.0;\nmodule @probe {\n"
FOOTER = "}\n"

# The reference body used by several probes: identity of an i64.
#   def @id(%n: i64) -> i64 as ^done { ⟨ %n | ^done⟩ }
ID_DEF = ('  def @id(%n: i64) -> i64 as ^done {\n'
          '  ⟨ %n | ^done⟩\n'
          '  }\n')

POSITIVE = HEADER + """  pub global @k : i64 = 7 : i64;
  global @blob : i8 = "hi\\n" : i8;
  global @ratio : f64 = 2.5 : f64;
  extern def @libc_put(%p: ptr) -> i64;
  extern def @var(%a: i64) -> i64;
  def @id(%n: i64) -> i64 as ^done {
  ⟨ %n | ^done⟩
  }
  def @all(%n: i64, %f: f64, %p: ptr) -> i64 as ^done {
    let %t = trunc(%n) : i32;
    let %z = zext(%t) : i64;
    let %s = sext(%t) : i64;
    let %fp = sitofp(%z) : f32;
    let %fp2 = fpext(%fp) : f64;
    let %fn = fptrunc(%fp2) : f32;
    let %ui = fptoui(%fp2) : i32;
    let %si = fptosi(%fn) : i32;
    let %u2 = uitofp(%si) : f32;
    let %b = bitcast(%n) : ptr;
    let %b2 = bitcast(%b) : i64;
    let %q = select(1:i1, %n, %z);
    let %fnv = fnptr(@id) : ptr;
    let %gp = gptr(@k) : ptr;
    let %ci = calli(%fnv, 5:i64) : i64;
    let %st = stack(16:i64) : ptr;
    let %a1 = addr(%st, 4:i64);
    let %w = store(%a1, %n);
    let %ld = load(%a1) : i64;
    let %vs = vstore(%p, %ld);
    let %vl = vload(%p) : i64;
    let %ad = add(%ld, %vl);
    let %lt = slt(%ad, %q);
    join ^j(%v: i64) {
      let %or = or(%v, 1:i64);
      let %neg = slt(%v, 0:i64);
      if %neg {
        trap;
      } else {
        jump ^j(%or);
      }
    }
    in {
      jump ^j(%ad);
    }
    }
""" + FOOTER

PROBES: list[tuple[str, bytes, str, str]] = [
    # ── lexer ──────────────────────────────────────────────────────────────
    ("positive-battery", POSITIVE.encode(), "accept", ""),
    ("bom", b"\xef\xbb\xbf" + POSITIVE.encode(), "reject", "byte-order mark"),
    ("nul", POSITIVE.encode().replace(b"7 : i64", b"7\x00 : i64", 1), "reject", "NUL"),
    ("version-4.00", (HEADER.replace("4.0;", "4.00;") + ID_DEF + FOOTER).encode(), "reject", "exactly 4.0"),
    ("version-4.1", (HEADER.replace("4.0;", "4.1;") + ID_DEF + FOOTER).encode(), "reject", "exactly 4.0"),
    ("version-int", (HEADER.replace("4.0;", "4;") + ID_DEF + FOOTER).encode(), "reject", "exactly 4.0"),
    ("leading-zero", (HEADER + ID_DEF + '  def @z() -> i64 as ^done {\n  ⟨ 01:i64 | ^done⟩\n  }\n'
                      + FOOTER).encode(), "reject", "leading zeros"),
    ("bad-escape", (HEADER + ID_DEF + '  def @z() -> i64 as ^done {\n  ⟨ 0:i64 | ^done⟩\n  }\n'
                    + '  global @s : i8 = "a\\x9b" : i8;\n' + FOOTER).encode(),
     "reject", "unknown string escape"),
    ("string-across-line", (HEADER + ID_DEF
                            + '  global @s : i8 = "first\nline" : i8;\n'
                            + FOOTER).encode(), "reject", "never spans a line"),
    ("literal-range", (HEADER + ID_DEF + '  def @z() -> i64 as ^done {\n  ⟨ 256:i8 | ^done⟩\n  }\n'
                       + FOOTER).encode(), "reject", "outside its type's range"),
    ("literal-neg-shape", (HEADER + ID_DEF
                           + '  def @z() -> i64 as ^done {\n  ⟨ -1:i64 | ^done⟩\n  }\n'
                           + FOOTER).encode(), "reject", "bare '-'"),
    ("unknown-type", (HEADER + ID_DEF + '  def @z(%v: i128) -> i64 as ^done {\n  ⟨ 0:i64 | ^done⟩\n  }\n'
                      + FOOTER).encode(), "reject", "unknown type spelling"),

    # ── module structure ───────────────────────────────────────────────────
    ("flat-namespace", HEADER + ID_DEF
     + '  global @id : i64 = 1 : i64;\n' + FOOTER, "reject", "declared twice"),
    ("dup-def", HEADER + ID_DEF + ID_DEF + FOOTER, "reject", "declared twice"),
    ("global-type-mismatch", HEADER + '  global @g : i64 = 2.5 : f64;\n' + FOOTER,
     "reject", "does not match"),
    ("string-global-not-i8", HEADER + '  global @g : i64 = "x" : i8;\n' + FOOTER,
     "reject", "string initialiser defines i8 bytes"),

    # ── scoping ────────────────────────────────────────────────────────────
    ("shadow-let", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n    let %x = add(1:i64, 2:i64);\n'
       '    let %x = add(3:i64, 4:i64);\n  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "shadows"),
    ("shadow-branches", HEADER + ID_DEF
     + '  def @z(%c: i1) -> i64 as ^done {\n'
       '    if %c {\n      let %v = add(1:i64, 1:i64);\n    ⟨ %v | ^done⟩\n'
       '    } else {\n      let %v = add(2:i64, 2:i64);\n    ⟨ %v | ^done⟩\n'
       '    }\n  }\n' + FOOTER,
     "reject", "shadows"),
    ("shadow-param", HEADER + ID_DEF
     + '  def @z(%n: i64) -> i64 as ^done {\n    let %n = add(1:i64, 1:i64);\n'
       '  ⟨ %n | ^done⟩\n  }\n' + FOOTER,
     "reject", "shadows"),
    ("out-of-scope", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n  ⟨ %nope | ^done⟩\n  }\n' + FOOTER,
     "reject", "not in scope"),
    ("two-bindings", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n    let %x = add(1:i64, 2:i64);\n'
       '    let %y = add(3:i64, 4:i64);\n  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "accept", ""),
    # a second END command cannot even be spelled: a body is bindings plus
    # exactly one end command, so the following cut lands after the body's
    # closing brace and is refused as trailing tokens.
    ("two-ends", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n  ⟨ 1:i64 | ^done⟩\n  }\n'
       '  ⟨ 2:i64 | ^done⟩\n' + FOOTER,
     "reject", "expected a declaration"),

    # ── ends and joins ─────────────────────────────────────────────────────
    ("cut-unknown-dest", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n  ⟨ 1:i64 | ^nowhere⟩\n  }\n' + FOOTER,
     "reject", "not a join in scope"),
    ("cut-type-mismatch", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n'
       '    join ^j(%v: i32) {\n    ⟨ %v | ^done⟩\n    }\n'
       '    in {\n    ⟨ 1:i32 | ^j⟩\n    }\n  }\n' + FOOTER,
     "reject", "return consumer expects"),
    ("cut-to-join-wrong-type", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n'
       '    join ^j(%v: i32) {\n    ⟨ %v | ^done⟩\n    }\n'
       '    in {\n    ⟨ 1:i64 | ^j⟩\n    }\n  }\n' + FOOTER,
     "reject", "does not match the join's parameter"),
    ("cut-arity", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n'
       '    join ^j(%a: i64, %b: i64) {\n    ⟨ %a | ^done⟩\n    }\n'
       '    in {\n    ⟨ 1:i64 | ^j⟩\n    }\n  }\n' + FOOTER,
     "reject", "one parameter"),
    ("jump-return-dest", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n  jump ^done(1:i64);\n  }\n' + FOOTER,
     "reject", "second spelling for function return"),
    ("jump-arity", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n'
       '    join ^j(%a: i64) {\n    ⟨ %a | ^done⟩\n    }\n'
       '    in {\n    jump ^j(1:i64, 2:i64);\n    }\n  }\n' + FOOTER,
     "reject", "exactly"),
    ("jump-type", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n'
       '    join ^j(%a: i32) {\n    ⟨ %a | ^done⟩\n    }\n'
       '    in {\n    jump ^j(1:i64);\n    }\n  }\n' + FOOTER,
     "reject", "exactly"),
    ("dest-twice", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n'
       '    join ^j(%a: i64) {\n'
       '      join ^j(%b: i64) {\n      ⟨ %b | ^done⟩\n      }\n'
       '      in {\n      ⟨ %a | ^done⟩\n      }\n'
       '    }\n'
       '    in {\n    ⟨ 1:i64 | ^j⟩\n    }\n  }\n' + FOOTER,
     "reject", "declared once per function"),
    ("join-param-in-C", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n'
       '    join ^j(%a: i64) {\n    ⟨ %a | ^done⟩\n    }\n'
       '    in {\n    ⟨ %a | ^done⟩\n    }\n  }\n' + FOOTER,
     "reject", "not in scope"),
    ("dest-and-local-distinct", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n'
       '    let %j = add(1:i64, 2:i64);\n'
       '    join ^j(%a: i64) {\n    ⟨ %a | ^done⟩\n    }\n'
       '    in {\n    ⟨ 1:i64 | ^j⟩\n    }\n  }\n' + FOOTER,
     "accept", ""),
    # destinations and %locals live in separate namespaces (the corpus and
    # the C++ checker agree); the uniqueness rule is destinations among
    # themselves only.

    # ── the typing matrix ──────────────────────────────────────────────────
    ("add-floats-ok", HEADER + ID_DEF
     + '  def @z() -> f64 as ^done {\n    let %x = add(1.0:f64, 2.0:f64);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "accept", ""),
    ("eq-floats-ok", HEADER + ID_DEF
     + '  def @z(%a: f64, %b: f64) -> i1 as ^done {\n    let %x = eq(%a, %b);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "accept", ""),
    ("xor-floats", HEADER + ID_DEF
     + '  def @z() -> f64 as ^done {\n    let %x = xor(1.0:f64, 2.0:f64);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "integer-only"),
    ("add-widths", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n    let %x = add(1:i32, 2:i64);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "add/sub/mul take two equal integer"),
    ("eq-widths", HEADER + ID_DEF
     + '  def @z() -> i1 as ^done {\n    let %x = eq(1:i32, 2:i64);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "equal integer widths"),
    ("eq-ptr-ok-positive", HEADER + ID_DEF
     + '  def @z(%p: ptr, %q: ptr) -> i1 as ^done {\n'
       '    let %x = eq(%p, %q);\n  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "accept", ""),
    ("ult-floats", HEADER + ID_DEF
     + '  def @z() -> i1 as ^done {\n    let %x = ult(1.0:f64, 2.0:f64);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "ult/slt take two equal integer widths"),
    ("fdiv-mixed-lit", HEADER + ID_DEF
     + '  def @z() -> f64 as ^done {\n    let %x = fdiv(1.0:f64, 2:f64);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "accept", ""),
    ("fdiv-int-really", HEADER + ID_DEF
     + '  def @z() -> f64 as ^done {\n    let %x = fdiv(1.0:f64, 2:i64);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "fdiv"),
    ("fdiv-mixed", HEADER + ID_DEF
     + '  def @z() -> f64 as ^done {\n    let %x = fdiv(1.0:f32, 2.0:f64);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "fdiv"),
    ("trunc-same-width", HEADER + ID_DEF
     + '  def @z() -> i32 as ^done {\n    let %x = trunc(7:i32) : i32;\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "same-width conversion"),
    ("trunc-widen", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n    let %x = trunc(7:i32) : i64;\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "trunc narrows"),
    ("zext-narrow", HEADER + ID_DEF
     + '  def @z() -> i8 as ^done {\n    let %x = zext(7:i32) : i8;\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "zext/sext widen"),
    ("bitcast-width", HEADER + ID_DEF
     + '  def @z() -> i8 as ^done {\n    let %x = bitcast(7:i64) : i8;\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "equal bit sizes"),
    ("bitcast-float-int-illegal", HEADER + ID_DEF
     + '  def @z() -> i32 as ^done {\n    let %x = bitcast(1.0:f64) : i32;\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "equal bit sizes"),
    ("sitofp-int-result", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n    let %x = sitofp(7:i32) : i64;\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "sitofp/uitofp"),
    ("fptosi-float-result", HEADER + ID_DEF
     + '  def @z() -> f64 as ^done {\n    let %x = fptosi(1.0:f64) : f64;\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "fptosi/fptoui"),
    ("load-non-ptr", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n    let %x = load(7:i64) : i64;\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "load reads through a ptr"),
    ("store-non-ptr", HEADER + ID_DEF
     + '  def @z(%v: i64) -> i64 as ^done {\n    let %w = store(7:i64, %v);\n'
       '  ⟨ %v | ^done⟩\n  }\n' + FOOTER,
     "reject", "writes through a ptr"),
    ("bare-statement", HEADER + ID_DEF
     + '  def @z(%p: ptr) -> i64 as ^done {\n    store(%p, 1:i64);\n'
       '  ⟨ 0:i64 | ^done⟩\n  }\n' + FOOTER,
     "reject", "expected a final command"),
    ("addr-int-base", HEADER + ID_DEF
     + '  def @z() -> ptr as ^done {\n    let %x = addr(7:i64, 1:i64);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "advances a ptr"),
    ("addr-float-offset", HEADER + ID_DEF
     + '  def @z(%p: ptr) -> ptr as ^done {\n    let %x = addr(%p, 1.0:f64);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "byte offset"),
    ("stack-ann", HEADER + ID_DEF
     + '  def @z() -> ptr as ^done {\n    let %x = stack(16:i64) : i64;\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "stack's annotation"),
    ("select-cond", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n    let %x = select(1:i64, 2:i64, 3:i64);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "select's condition is i1"),
    ("select-arms", HEADER + ID_DEF
     + '  def @z(%c: i1) -> i64 as ^done {\n    let %x = select(%c, 2:i64, 3:i32);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "arms share one type"),
    ("if-cond", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n'
       '    if 1:i64 {\n    ⟨ 1:i64 | ^done⟩\n    } else {\n    ⟨ 0:i64 | ^done⟩\n    }\n  }\n'
       + FOOTER,
     "reject", "condition is i1"),
    ("call-unknown", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n    let %x = call @nope(1:i64);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "not declared in this module"),
    ("call-arity", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n    let %x = call @id(1:i64, 2:i64);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "argument count"),
    ("call-type", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n    let %x = call @id(1:i32);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "does not match the callee's declared parameter"),
    ("call-variadic-ok", HEADER
     + '  extern def @v(%a: i64, ...) -> i64;\n' + ID_DEF
     + '  def @z() -> i64 as ^done {\n    let %x = call @v(1:i64, 2:i64, 3:i64);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "accept", ""),
    ("call-variadic-prefix", HEADER
     + '  extern def @v(%a: i64, %b: i32) -> i64;\n' + ID_DEF
     + '  def @z() -> i64 as ^done {\n    let %x = call @v(1:i32);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "does not match"),
    ("fnptr-unknown", HEADER + ID_DEF
     + '  def @z() -> ptr as ^done {\n    let %x = fnptr(@nope) : ptr;\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "fnptr names a declared function"),
    ("gptr-unknown", HEADER + ID_DEF
     + '  def @z() -> ptr as ^done {\n    let %x = gptr(@nope) : ptr;\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "gptr names a declared global"),
    ("calli-non-ptr", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n    let %x = calli(7:i64, 1:i64) : i64;\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "calli's target must be a ptr"),
    ("store-result-flow", HEADER + ID_DEF
     + '  def @z(%p: ptr) -> i64 as ^done {\n'
       '    let %w = store(%p, 9:i64);\n'
       '    let %x = add(%w, 1:i64);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "accept", ""),   # store returns the stored value and stays forwardable
    ("opname-typo", HEADER + ID_DEF
     + '  def @z() -> i64 as ^done {\n    let %x = addx(1:i64, 2:i64);\n'
       '  ⟨ %x | ^done⟩\n  }\n' + FOOTER,
     "reject", "unknown operation spelling"),
    ("trailing-tokens", HEADER + ID_DEF + FOOTER + "junk\n", "reject",
     "trailing tokens"),
]


def roundtrip_phase() -> tuple[int, int, list[str]]:
    sources = sorted((ROOT / "tests/pfront").rglob("*.pie"))
    sources += sorted((ROOT / "conformance/cases").glob("*.pie"))
    sources += sorted((ROOT / "stdlib").rglob("*.pie"))
    includes = [ROOT / "tests/pfront", ROOT / "conformance/cases",
                ROOT / "stdlib", ROOT]
    include_args = [part for d in includes for part in ("-I", str(d))]
    valid = verified = 0
    gaps: list[str] = []
    with tempfile.TemporaryDirectory(prefix="pie-air4-reader-") as temp_root:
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
                # a documented lowering refusal is not a reader problem
                out = emitted.stdout.decode("utf-8", "replace")
                if "refusing to emit AIR 4" in out or "no AIR 4 file" in out:
                    continue
                gaps.append(f"EMITTER INFRA {source.relative_to(ROOT)}: "
                            f"rc={emitted.returncode}")
                continue
            verified_run = run([str(PFRONTC), "--verify-air", str(artifact)])
            text = verified_run.stdout.decode("utf-8", "replace")
            m = VERIFY.search(text)
            if verified_run.returncode != 0 or not m or int(m.group(2)) != 0:
                detail = [ln for ln in text.strip().splitlines() if ":" in ln]
                gaps.append(f"READER REJECT {source.relative_to(ROOT)}: "
                            + (detail[-1] if detail else f"rc={verified_run.returncode}"))
                continue
            verified += 1
    return valid, verified, gaps


def probe_phase() -> tuple[int, int, list[str]]:
    ok = fail = 0
    problems: list[str] = []
    for name, text, expect, needle in PROBES:
        with tempfile.TemporaryDirectory(prefix="pie-air4-probe-") as temp_root:
            path = Path(temp_root) / f"{name}.air"
            path.write_bytes(text if isinstance(text, bytes) else text.encode())
            res = run([str(PFRONTC), "--verify-air", str(path)])
            out = res.stdout.decode("utf-8", "replace")
        if expect == "accept":
            if res.returncode == 0:
                ok += 1
            else:
                fail += 1
                problems.append(f"PROBE {name}: expected accept, got reject:\n{out}")
        else:
            if res.returncode != 0 and (not needle or needle in out):
                ok += 1
            else:
                fail += 1
                problems.append(f"PROBE {name}: expected reject"
                                + (f" mentioning '{needle}'" if needle else "")
                                + f", got rc={res.returncode}:\n{out}")
    return ok, fail, problems


def main() -> int:
    for path in (PFRONTC, PIEPARSER):
        if not path.is_file() or not os.access(path, os.X_OK):
            print(f"read-back gate: missing executable: {path}", file=sys.stderr)
            return 2
    pok, pfail, pprobs = probe_phase()
    valid, verified, gaps = roundtrip_phase()
    print(f"AIR4 read-back probes: {pok}/{pok + pfail} probes behaved as pinned")
    print(f"AIR4 read-back corpus: {verified}/{valid} emitted artifacts verified "
          f"by the in-compiler reader")
    for p in pprobs:
        print(p)
    for g in gaps:
        print(g)
    if pfail or gaps:
        print(f"AIR4 read-back gate FAILED: {pfail} probe(s) + {len(gaps)} corpus gap(s)")
        return 1
    print("AIR4 read-back gate clean: the compiler owns the contract it emits")
    return 0


if __name__ == "__main__":
    sys.exit(main())
