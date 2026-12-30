#!/usr/bin/env python3
"""Generate the stage-1 differential stress file (theory_subtype_tt).

Every ordered pair of set-type expressions over a pool of primitives and closed
records becomes one function `fn gN(x : A) -> B { return x; }`, which asks the
subtype bridge whether A ≤ B. The bridge runs the existing engine and the
TypeTable procedure on the same query and reports any disagreement.

Usage: gen.py [stride] [set|shape]   (stride 1 = every pair; the gate uses 5)
"""
import itertools, sys

ATOMS = ["i64", "u64", "i32", "bool", "char", "str", "()", "P", "Q", "R", "f64"]

# The shape pool: tuples, arrays, slices, functions, references, and nominal
# types. The bridge refuses these, so only the flat relation (the second oracle)
# decides them.
SHAPE_ATOMS = ["(i64, bool)", "(i64, char)", "(i64, i64)", "[i64; 2]", "[bool; 2]",
               "[i64]", "fn(i64) -> bool", "fn(i64) -> char", "&i64", "&bool",
               "P", "Q", "i64", "bool"]

def exprs(atoms):
    out = list(atoms)
    for a in atoms:
        out.append("¬" + a)
    for a, b in itertools.combinations(atoms, 2):
        out.append("(%s ∪ %s)" % (a, b))
        out.append("(%s ∩ %s)" % (a, b))
    trip = [("i64", "u64", "bool"), ("P", "Q", "R"), ("bool", "char", "str"),
            ("i64", "i64", "bool"), ("P", "P", "Q")]
    if atoms is SHAPE_ATOMS:
        trip = [("(i64, bool)", "(i64, char)", "i64"), ("[i64; 2]", "[i64]", "P"),
                ("fn(i64) -> bool", "&i64", "(i64, bool)")]
    for a, b, c in trip:
        out.append("((%s ∪ %s) ∩ %s)" % (a, b, c))
        out.append("(%s ∩ ¬%s)" % (a, b))
        out.append("(¬%s ∪ %s)" % (a, b))
        out.append("¬(%s ∪ %s)" % (a, b))
        out.append("¬(%s ∩ %s)" % (a, b))
    return out

def main():
    stride = int(sys.argv[1]) if len(sys.argv) > 1 else 1
    pool = sys.argv[2] if len(sys.argv) > 2 else "set"
    E = exprs(SHAPE_ATOMS if pool == "shape" else ATOMS)
    lines = ["struct P { x : i64 }", "struct Q { x : i64, y : bool }", "struct R { x : u64 }", ""]
    n = 0
    k = 0
    for a in E:
        for b in E:
            k += 1
            if (k - 1) % stride != 0:
                continue
            lines.append("fn g%d(x : %s) -> %s {" % (n, a, b))
            lines.append("    return x;")
            lines.append("}")
            n += 1
    lines.append("fn main(_) -> i64 { return 0; }")
    sys.stdout.write("\n".join(lines) + "\n")

if __name__ == "__main__":
    main()
