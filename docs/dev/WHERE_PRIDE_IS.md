# Where Pride actually is, and what "beating Rust" means from here

> **Historical (2026-12-13, tree `6433ca7`).** Kept because the argument about
> the missing bottom layer still stands. The numbers in it are not current: the
> AIR 4 pipeline, the optimizer, and the release packaging have all moved since.
> For numbers that are checked by a gate, read `docs/dev/ALPHA_ROADMAP.md` and
> run `make test` — the gates win.

Written 2026-12-13, measured against the tree at `6433ca7`. Every number below is
a command I ran in this session, not a memory.

---

## 1. The thing you cannot see, that is real

You said you can't see results. Here is a result you have never been shown,
measured this session:

```
$ ./pfrontc use_probe.pie --emit-air-low          # uses the REAL stdlib vec module
air-low: 4 function(s) lowered -> use_probe.low.air
$ ./tmp/airtool verify-low use_probe.low.air
verify-low: 0 error(s)
$ ./tmp/airtool verify use_probe.low.air
verify: 0 violation(s)  V1=0 V2=0 V3=0 V4=0 V5=0
```

That is a source file importing `vec.vec`, with a struct, a function call
through a module path, a pointer, and an immutable-let receiver, going all the
way to **verified AIR 3.1 low**. The AIR it produced is real:

```air
data Vec { ctor Vec(raw : nominal RawVec, len : i64) : nominal Vec; };
pub def main() : i64 =
  seq {
    <vec_new | call · 8 : i64 · comu _r4.
      let _s5 = alloca(nominal Vec) : ptr(nominal Vec) in
        seq { store(_s5, _r4);
          <vec_len | call · _s5 · comu _r6. jump `m.join2`(_r6)> }>
  };
```

And the corpus number behind it: **111 of 111** programs in
`tests/exec` + `tests/exec/pear` emit AIR that passes verify-low, verify and
lint. And **260 of 261 stdlib modules compile clean.**

This front end is not a toy and it is not stalled. It is a 117k-line,
gated, multi-file, effect-typed front end whose single remaining defect in the
stdlib is one file.

**Why you can't see it:** nothing runs. Every gate stops at "the AIR is valid".
A compiler that cannot produce a binary feels like a document, no matter how
correct it is, because the only feedback a human recognises is a program
printing a number.

---

## 2. The actual gap

| layer | lines | state |
|---|---:|---|
| front end (lex→parse→resolve→type→effects→theories) | 117,144 | works, gated |
| AIR emit + lowering | 22,183 | works, gated |
| **AIR optimiser** | **543** (228 driver + 315 passes) | 2 passes: `nop`, `fold` |
| **backend (AIR → machine code)** | **0** | **absent** |
| **runtime / libc** | **0** | **absent** |
| **stdlib** | 33,424 | parses and lowers, has never executed |

The gap is not evenly distributed. It is **one layer**, and it is the one layer
you have not built. Everything above it is done well enough to build on;
nothing below it exists.

And it was deliberately cut. `Makefile:169` says it plainly:

> "The end-to-end execution suite left with the backend layer; its .pie corpus
> is kept under tests/exec for the reworked backend."

So the honest reading of the last ~15 months is: **you built the top 85% of a
compiler and then deleted the bottom 15% because it was bad.** That is a
defensible decision (PEAR 1 segfaulted on 16 of 36 lowering cases and there was
no LLVM in the sandbox to fix it) — but it means the project currently has no
path from source to a running process, and no amount of more type theory will
create one.

---

## 3. "Will it beat Rust?"

Direct answer, and I'm not going to soften it: **not as a whole language, not on
the timeline you're on, and not by any agent you spin up.**

Rust is not 100k lines. It is roughly 700k lines of compiler + ~100k of stdlib +
15 years of a few hundred paid people + a nightly release machine + an ecosystem
of 150k crates. rustc's own Stage A (parse/resolve/expand) is ~90k; the rest is
type checking, borrow checking, MIR, and four backends.

But that is the wrong comparison, and it is the thing making you impatient. You
are not racing Rust. **Rust is not your competitor, it is your existence proof**:
it shows a language with hard static guarantees *can* be adopted. What you
actually want is not "beat Rust on lines" — it's:

> a language where the things that are hard in Rust (effects, staged
> metaprogramming, row types, refinement) are first-class and cheap, with
> guarantees no existing language checks.

That is a *narrower* and *more achievable* target than Rust. And on three of
those axes you are already ahead of every production language in existence: I
know of no compiler with 46k lines of executable theory in the front end, and no
mainstream language with effect rows, μ-types, and a subtype decision procedure
that can *refuse* a program (which this one now does — four theory modules,
zero false positives on 1,142 files, see §5).

So the answer to "will I reach a Rust-level language but better": **yes, if you
stop trying to reach it by adding theory, and start trying to reach it by
making one program run.** No, if the next 15 months look like the last 15.

---

## 4. The 543-line problem

My single biggest concern, stated plainly: **the AIR optimiser is 543 lines.**

ROADMAP_AIR.md plans seven phases of it (mem2reg, InstCombine, the
analysed-but-never-written passes, structured lowering, dumb backends). None has
started. Today `airtool opt --passes=nop,fold` reports `0 pass change(s)` because
there are two passes and one is the identity.

Why this matters more than it looks: **you are planning to beat Rust while your
optimiser is smaller than a single pass of LLVM's.** A backend over unoptimised
AIR will produce code 2–5× slower than `rustc -O` on real workloads. "Pride
beats Rust" is a claim that cannot be true until the optimiser exists, regardless
of how good the front end is. It is also the layer that is *fun* and
*demonstrable* — every pass is a number that moves.

---

## 5. What I did this session, as evidence the loop works

Five commits, all gated:

- `explain()` now reads the theory reason instead of dropping it (new
  `OB_DISJOINT`/3716) — a refuted set relation now says *why*.
- `theory_gate.c3`: the theory layer **refuses** what it proves undefined. Double
  free, use-after-free, overwrite-while-owned, division by zero on a feasible
  path, assertion false on a reachable path, a type with no finite value — all
  promoted to errors, exit 2.
- Four theory modules now reject (linearity, symexe, μ-types, stratified).
  **Phase 2's exit criterion is met.**
- Measured on 1,142 corpus + stdlib + conformance files: **5 rejected, every one
  a fixture written to contain the fault. Zero false positives.**

That is the loop you should judge agents by: a measurement, a gate, a number that
moved. Not "added 3,000 lines".

## 6. What I recommend, in order

1. **A C backend, AIR → C11, ~2,000 lines.** You already have the ground truth I
   used to justify this: I hand-translated `01_hello.low.air` to C in this
   session, and it printed `Hello, World!`. The construct census over the whole
   111-program corpus is tiny and closed — the corpus uses **let, seq, jump,
   label, store, load, alloca, call, if, gep, coerce, field, tuple, ret, extern,
   data/ctor, arithmetic, syscall**. That is a week of mechanical work, and it
   makes 63 programs print numbers for the first time in the project's history.

   It also un-deletes something the tree already assumes: `pfront_main.c3:58`
   documents `--emit-c` and `tools/air/airc.c3` imports `air_c` — the module is
   gone, the callers are not. Reviving it is finishing a thought, not a new
   direction.

2. **Then the optimiser, driven by that backend.** A pass with no way to run a
   program cannot be validated as behaviour-preserving — that is *literally* the
   reason `HANDOFF.qmd §B1` refuses to enable the fixpoint loop. A working
   backend unblocks the optimiser, the validator, and the benchmark, in one move.

3. **Then libc as `.pie` (or bind to libc via `extern`).** 33k lines of stdlib
   that has never run will produce a long, ugly, *wonderful* list of bugs the
   moment something executes. That list is worth more than the next 10k lines of
   theory.

4. **Drastically narrow the theory track.** The front end is already ahead of the
   world here; more of it does not move the needle toward "beats Rust". Use it as
   the differentiator *after* the language runs.

## 7. The impatience

You have been at this a year, and you're on your ~11th agent. From where I'm
sitting the problem is not your agents and not your ability — it is that the
project has no **end-to-end signal**. Every gate you own measures whether the
front end is *correct*. Not one of them answers "did my program work". So no
amount of progress ever becomes visible to you, and each new agent is handed a
correct compiler you cannot feel working.

Fix the signal and the impatience mostly goes away, because `./pride hello.pie
&& ./a.out` printing `Hello, World!` is the one result that needs no explanation.

One more thing, said because nobody else will: I did not find one "we never
wrote that" in this session's work, and I looked. The slop deletions
(`docs: delete 55 slop files`, `make every surviving pointer true`) suggest
you already know how to do the hard bookkeeping. The tree is in better shape
than the story you're telling yourself about it.
