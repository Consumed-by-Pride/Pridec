# pfront — Pride untyped AST front end

`pfront` is Pride's parser/resolver/semantic checker and **theory layer**, all
operating on an untyped AST. The front end produces a single PNode tree per
compilation unit; the theory layer walks it with a zoo of paper-accurate
analyses — semantic subtyping, CMTT/contextual modal TT, IRDL-SSA dialect
verification, delimited continuations, sized types, abstract interpretation,
SSA construction, size-change termination, session types, defunctionalization,
symbolic execution, NbE, hereditary substitution, CRDT/CALM, effects-and-handlers,
and many more.


## Directory layout

```
pfront/
├── pfront_*.c3           — passes + utilities over PNode
│                           lex/parse/sema/resolve/cfg/infer/...
│                           plus some legacy dead passes kept compiling.
├── pear_ir/              — AIR (the IR) + its readers/writers/emitters
└── theory_*.c3           — THE THEORY LAYER (core sources, wired through
                            theory_check.c3 — no separate folder, no optional
                            subsystem: TheoryPipeline is constructed per file
                            in pfront_main.c3:compile_one() like any other
                            front-end stage). Thematic map of the modules:

    SORTS / TYPES   theory_check PART A (gradual sorts), subtype, subtype_full,
                    records, rowinfer, bidi, stratified, session, sct, setops,
                    mu
    META-THEORY     term, cmtt, cmtt_meta, hered, nbe, modal, msp, stage, poly,
                    quals
    EFFECTS         effects, effects_full, effcont, cps, ub, linearity
    REWRITE / OPT   trs, egraph, eclass, opt, crdt, rwsite, pglcert
    IR / LOWERING   irdl, irdlssa, irdlverify, matching, ssa, defun, dataflow,
                    live
    ANALYSES        absint, bridge, verify, symexe
```

## Entry points

- `theory_check::TheoryPipeline` — constructed once per file in
  `pfront_main.c3:compile_one()`. Call `.init/run/report/destroy` in order.
- All submodules expose a uniform lifecycle: `init`, (per-run methods),
  `report`, `destroy`. The pipeline wires them in dependency order so passes
  that depend on the output of earlier ones see populated state.

## Design notes

- **Untyped, advisory**: no theory pass rejects a program. They report. Pride
  is a gradually-typed systems language; hard errors come only from the
  sort-level checker in `theory_check.c3` PART A.
- **Fast by default**: the whole layer is O(N) per walk with tight allocation
  budgets; a file the size of `c89c/lex.pie` (~900 LOC) processes in ~50ms.
- **Paper-accurate**: each submodule's header cites the originating paper(s)
  and implements the core algorithms — semantic subtyping's DNF emptiness,
  CMTT's hereditary substitution, IRDL-SSA's union-find over constraint
  variables, Maranget's pattern-matrix compiler, Cooper-Harvey-Kennedy SSA,
  size-change closure, Gay/Hole coinductive session subtyping, etc.

## Building / testing

```
make pfrontc pieparser
./pieparser FILE.pie             # Pfront parser/resolver -> experimental AIR 4 subset (.air4)
pfrontc --emit-air-low FILE.pie  # legacy AIR 3.0 low-profile output
make test-pfront-air4              # builds AIR/build/air4 from checked-in AIR/ when needed
```

`pieparser` is a focused driver over Pfront's existing parser, not a forked
parser or a claim of full `.pie` coverage. It refuses constructs outside the
current AIR 4 subset. The legacy AIR 3 output stays available during migration.

```
bash /tmp/quick_regress.sh     # rebuilds + runs c89c modules (0 errors each) +
                               # asserts every theory subsystem reports
```

---

*Writing code in Pride is a piece of cake... well, a piece of `.pie`.*
