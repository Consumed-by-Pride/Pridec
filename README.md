# Pridec — the Pride compiler 

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="logo/final/banner-horizontal-dark.png">
  <img src="logo/final/banner-horizontal-light.png" alt="Pride — Computation is a cut.">
</picture>

> *"The over-engineered systems language.*"
>     
> "*Computation is a cut."* ~ idk bro

**The goal, verbatim** (quoted in `VISION.md`; the four files a new agent is
told to read carry it word for word):

> **"The genuinely most complex language of all time which works better than any
> other language if you could use it"**

The revised pitch:

> **"Lowkenuinely one of the most complex languages ever made. 
> exposes the entire compiler for you to hijack whatever you want, and goes way further than C/C++, Zig, Mojo, Nim, etc. (not yet though)."**

### Pride's founding principles include:

1. Programmer sovereignty. (an original idea by a non-slop human)


2. Unrestricted compiler metaprogramming. (also very original)


3. AOT systems programming.


4. FASTER THAN RUST


5. Bunch of theory-heavy stuff like Term Rewriting and HOSE wizardry (LLMs implemented tis i just saw the results)


6. Absolutely zero Rust propaganda in the build pipeline. (pls no bro)

#### FYI: this thing is very early so incomplete. The first tagged alpha is **0.0.1-alpha.1** (front end → verified AIR 4, plus an interpreter that evaluates values); the `v0.0.1` milestone proper is still expected by mid-2027.

Pride is a gradually-sorted systems language built on the classical sequent calculus λ̄μμ̃ (Curien–Herbelin 2000). Instead of bolting features on later, it bakes multi-stage programming, algebraic effects, semantic subtyping, IRDL dialects (à la MLIR), and PGL decision-tree pattern matching straight into the core. Basically: every term produces something, every context consumes it, and actual computation is just the cut where they collide.
Right now, this repo ships pfrontc (the front end), which spits out canonical AIR 4.0 (Abstractive Intermediate Representation) text. The PEAR backend eats that file to produce LLVM bitcode or native binaries for whatever programs it currently supports. Backend coverage is still partial.

(yeah bro ik the bunch of text up theya is long and unstructured but i cant write READMEs like Fable)

---

## A totally quick start

### Prerequisites
* **c3c 0.8.7+** - the C3 compiler (Pride is written in C3 you know bro). Run `make c3c` if you want it to fetch a static build to `~/c3bin/c3c` for you.
* **libLLVM 23** - PEAR hits the LLVM-C API directly with LLVM-23 attribute IDs, so older stuff like LLVM 19 won't cut it for optimized native builds.
* **Linux x86-64** with `ld`, a C compiler, Python 3, and `nm` for the runtime inventory. (The old `legacy/pride1/` LLVM-22 path is still in the repo, just not the default anymore.)

### Build the compiler

```bash
bash scripts/agent3-env.sh    # grabs c3c + C3 stdlib + libLLVM 23
make                         # builds ./pfrontc
export LD_LIBRARY_PATH="\$HOME/.cache/llvm23:/usr/lib/x86_64-linux-gnu"
```

### Run

The shortest path from a `.pie` file to a number, with the version it is:

```bash
./pride-run --version                     # 0.0.1-alpha.1 (VERSION at the root)
./pride-run examples/fib.pie fib 0 10     # @fib(0) = 0 ... @fib(10) = 55
./pride-run --optimize examples/fib.pie fib 0 10   # same values via optimized LAIR
```

`pride-run` walks the whole compiler as it exists today — front end to AIR 4,
`air4` lowering to LAIR, `aireval` evaluating a function by sweep or by explicit
arguments.
**The value comes from the AIR 4 interpreter, not from native code: there is no
backend in this tree yet.** What runs, computes; what needs memory, syscalls or
effects lowers and verifies but does not evaluate.

The pieces, if you want them separately:

```bash
./pfrontc path/to/file.pie               # dumps file.air (AIR 4.0) next to your source and stops there
./AIR/build/air4 lower file.air          # AIR 4 -> LAIR (verified), text on stdout
./AIR/build/air4 optimize file.air       # AIR 4 -> optimized LAIR
./AIR/build/aireval file.lair @fn 0 8         # evaluate @fn over 0..8 in the LAIR
./AIR/build/aireval file.lair @fn --at 3,4    # one call with explicit arguments
./pfrontc path/to/file.pie --dump-ast     # prints the resolved, post-theory AST
./pfrontc path/to/file.pie --strict-types # turns sort/type hints into hard errors
./pfrontc --help                          # shows the rest of the flags
```

**LAIR 4.0** — the lowered, block/SSA form of AIR that `air4 lower` emits
and `aireval` evaluates — lives in [`LAIR/`](LAIR/README.md) (spec +
`.lair` examples), implemented in `AIR/src/` (`syntax/lair.cpp`, `lower.cpp`,
`ir.hpp`).

Every tool reports the same number (`--version`), and `make test-version` fails
if `VERSION`, the front end's constant and the AIR tools ever disagree.

### Run the test suites

```bash
make test                            # the gate set a release must pass (see ci/README.md)
make test-version                    # every tool still reports the same version
make test-pfront                     # pfront regression suite under tests/pfront/
make test-conform                    # semantic conformance under conformance/
bash scripts/c89c_pfront_regress.sh  # rebuilds + runs known-good workloads
```

Heads up: a green test run just means **zero regressions against current baselines**, not full language conformance. Check `tests/baselines.tsv` and `conformance/KNOWN_FAILURES.tsv` to see what's actually expected to pass right now. *(The old harness used to happily report passes even without a working compiler; the fix is documented in `docs/dev/CONFORMANCE_GATE_REPAIR.md`.)*

### Quick notes on modules & flags
* **Include paths:** Pass directory module roots with `-I dir` (raw positional directories get rejected).
* **File-based resolution:** Modules resolve by file name (`use mm` looks for `mm.pie` or `mm/mm.pie`), not by a `mod` declaration inside a random file.
* **Dead-code elimination:** `--dead-code` is opt-in. `main`, `pub`, and `extern` functions count as roots; files with zero roots are treated as libraries and won't spam you with dead-function warnings.

---

look at my glorius **[ARCHITECTURE.md](ARCHITECTURE.md)** for a pipeline walkthrough and
**[AIR/specs/air.md](AIR/specs/air.md)** for the AIR 4 contract the emitter
targets.

---

## Compilation pipeline (according to some random free LLM)

```
.pie source
   │
   ▼
pfront_lex ── tokens ──► pfront_parse ── PNode AST
   │
   ▼
pfront_resolve  (module loader + name resolution)
   │
   ▼
pfront_sema / pfront_infer / pfront_narrow / pfront_check / pfront_flow
   (SCC, visibility, exhaustiveness, HM inference, coercions, call graph)
   │
   ▼
theory pipeline  (~40 passes — see pfront/theory_check.c3, theory_*.c3)
   0. scan + audit
   1. register dialects + effects
   2. stage check → μ-types/CMTT/effect rows/bidi/rowinfer/polymorphism
   3. PGL decision trees → TRS fixpoint → comptime/PE → e-graph saturation
   4. IRDL dialect lowering → conttree → UB → gradual sorts
   5. PGL certs → semantic subtyping + match refinement → absint
   6. liveness (SP-ERM-e-SSI) → optimizer (const-fold, DCE, branch-fold)
   7. handler linearity → tree verifier
   │
   ▼  post-theory PNode tree
air4_emit  →  AIR 4.0 text  (FILE.air; pfrontc ends here, no LLVM yet)
   │
   ├─ AIR/build/air4         the independent AIR 4 checker (make -C AIR test)
   └─ legacy/pear1 (pear1c)  HISTORICAL: consumed AIR 3.1 text; retired with
                             the 3.1 writers (rung 14b), see legacy/README.md
```

## Status

* **Front-end and AIR emission:** Checked by pfront and current conformance contracts; known unmet cases stay recorded, not hidden.
* **Legacy PEAR 1 backend (`legacy/pear1`):** read AIR 3.1 `.air` text, which pfrontc stopped emitting at rung 14b (default output is AIR 4.0). Its fixtures (`tests/exec/pear/`, `tests/exec/`) record where the frozen backend stood; an AIR 4 consumer is the Runtime ABI work ahead — the contract, C providers, and extern gate landed at rung 15a (`docs/specs/RUNTIME_ABI.md`), execution still pending (see `docs/dev/AIR4_NEEDS.md`).
* **Examples:** 21/37 are front-end error-free; the 16 preserved broken showcases are labeled in `examples/README.md` and `examples/STATUS.tsv`. AIR artifacts are diagnostic output, not proof of native execution.
* **Theory passes:** Analyses and optimizations have varying consumer coverage; don't infer runtime support from an advisory counter or checklist.

## Contributing (pls bro pls contribute even if yo first time)

Pridec is written in C3; and just idk

For bug reports, push a reduced `.pie` case under `tests/pfront/bug/` (forgot to add a 's' in  `tests/pfront/bug/`'s bug and too lazy to do) with
a short comment at the top (or bottom whichever your prefrontal cortex prefers) describing the expected vs actual behavior.

## License

See [LICENSE](LICENSE).
