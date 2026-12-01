# pfront — Pride untyped AST front end

`pfront` is Pride's parser/resolver/semantic checker and **theory layer**, all
operating on an untyped AST. The front end produces a single PNode tree per
compilation unit; the theory layer walks it with a zoo of paper-accurate
analyses — semantic subtyping, CMTT/contextual modal TT, IRDL-SSA dialect
verification, delimited continuations, sized types, abstract interpretation,
SSA construction, size-change termination, session types, defunctionalization,
symbolic execution, NbE, hereditary substitution, CRDT/CALM, effects-and-handlers,
and many more.

> A complete feature-by-feature tour of this layer (HOSE, unrestricted MSP,
> the TRS stack, every diagnostic code) is in
> [docs/design/THEORY_FEATURES.md](../../../docs/design/THEORY_FEATURES.md).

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
c3c compile pfront/*.c3 pfront/pear_ir/*.c3 -o pfrontc

bash /tmp/quick_regress.sh     # rebuilds + runs c89c modules (0 errors each) +
                               # asserts every theory subsystem reports
```

---

*Writing code in Pride is a piece of cake... well, a piece of `.pie`.*
