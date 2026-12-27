# LAIR · range facts, as implemented

**Status: implemented.** This file describes the one branch-sensitive
analysis the reference core actually runs over LAIR — forward unsigned
interval facts (`AIR/src/facts.hpp`, `AIR/src/facts.cpp`) and the optimizer passes
that consume them (`AIR/src/optimize.cpp`). It replaces an earlier design note
that described extended-SSI σ-identities and γ/θ region graphs as the
optimizing form. Neither exists as a data structure in the code: there is
no σ table, no region index, and no demand-driven SSI materialization. What
exists is narrower and sufficient for its consumers: a work-metered,
flow-sensitive interval analysis whose facts are recomputed from scratch
whenever the graph changes. (The design ambitions that note recorded for
regional scheduling on the AIR side are tracked in
[optimization.md](../AIR/specs/optimization.md); they are not LAIR facts.)

Nothing here is a producer obligation. A standalone LAIR reader works
without computing any of this; facts are derived on demand by the optimizer
(and reported by `air4 facts`), never serialized into the file.

## The `Facts` analysis

For one verified LAIR function, `Facts` computes a sound unsigned interval
`[lo, hi]` (inclusive) for values at three query points:

- `at_block(block, name)` — the range at block entry;
- `result_of(block, name)` — the range of a binding's result immediately
  after it runs in that block;
- `parameter(block, index)` — the range of a block parameter at entry
  (the hull of its incoming edge arguments, refined — see below).

`reachable(block)`, `exhausted()` and `work()` report coverage and cost.
Intervals are over the value's declared width: `iN` means `[0, 2^N − 1]` at
full width, and `ptr` is treated as the full 64-bit range (the analysis
reasons about bit patterns, not addresses). Float values carry no useful
range — decimal operands and float operations stay at full width; there is
no IEEE reasoning in this domain.

### Transfer rules

Per binding, in block order (`transfer_instruction`), with the environment
carrying entry ranges:

| Instruction | Result range |
|---|---|
| literal operand | the singleton of its value |
| `eq` | disjoint operand ranges → `[0,0]`; both singleton → the exact bit; otherwise `[0,1]` |
| `ult` | `hi₁ < lo₂` → `[1,1]`; `lo₁ ≥ hi₂` → `[0,0]`; otherwise `[0,1]` |
| `add` / `sub` / `mul` | exact when both operands are singleton (masked to width); the interval result only when it provably cannot wrap (`add`: `hi₁ + hi₂` fits; `sub`: `lo₁ ≥ hi₂`; `mul`: `hi₁ ≤ max / hi₂`, or an operand known `0`); otherwise full width |
| conversions | the source range when the move is representable without changing the value — `zext` widening, `bitcast` same-width, `trunc` whose range fits the result width, `sext` of a range wholly on one side of the sign bit (sign-extended by lifting for the negative side). Float conversions, widening-as-reinterpretation and wrapping ranges stay full |
| everything else (`call`, `calli`, `load`, `store`, `addr`, `stack`, `vload`, `vstore`, `gptr`, `fnptr`, `asm`, float arithmetic and comparisons) | full width of the result |

The wrapping discipline matters: LAIR integer arithmetic is modulo `2^N`,
so interval arithmetic is only applied where wrap is excluded position by
position. A range that might wrap widens to full rather than guessing.

### Branch refinement (the edge-sensitive part)

A comparison against a constant classifies as a *test* when exactly one
operand is a natural literal and the other is a local
(`ult %x, 16`, `eq 0, %i` — either side may be the subject). Crossing a
`br` edge narrows the subject's range in the environment that flows into
the successor:

- `ult`: true edge (`subject < k`, subject left) → `[0, k−1]`; false edge →
  `[k, max]`; mirrored when the subject is the right operand.
- `eq`: true edge → the singleton `[k, k]`. False edge only at the ends:
  `k = 0` → `[1, max]`, `k = max` → `[0, max−1]`; removing an interior point
  is not an interval, so no refinement happens.
- A branch on a boolean negation — `sub(1, %t)` or `sub(%t, 1)` where `%t`
  is itself a test result — refines `%t` as if the slots were flipped.
  (This is the `ne = sub(1, eq)` shape a producer emits for `!=`.)

Refinement only ever intersects with the range the value already has. If
the intersection is empty, the edge is infeasible; the analysis keeps the
prior range rather than inventing a value, and the edge still transfers its
arguments. A known-singleton branch condition disables the infeasible slot
outright. Edge arguments are read in the **refined** source environment, so
a fact established by the branch rides the edge into the successor's
parameter range — the closest thing this analysis has to an SSI σ, except
it is just an environment entry, not a named virtual value with an identity
of its own.

### Merges, loops, exhaustion

Block entries merge incoming environments by interval hull (union of
bounds); unknown incoming ranges contribute the full width. The solver is a
worklist pass closed by a reverse-postorder fixpoint sweep. One widening
rule keeps loops sound: when a **back-edge** (`rank[successor] ≤
rank[source]`) would change a value's range, that range widens to the full
width instead of iterating toward an unproven inductive invariant. So
`%acc` in `sum.lair` is `[0, i32max]` at the loop header, not `0` from the
first entry — the back-edge carries `%total`.

The analysis is metered in the same currency as the optimizer's work
budget. On exhaustion **every** fact is discarded: entries, exits and
results clear, `reachable` reports false everywhere, and each query answers
"unknown". A partial environment is never exposed as a fact.

`air4 facts FILE` prints this report as JSON (per function: work,
exhausted flag, and per block the parameter ranges and result ranges).
It is for inspection and tests; the verifier never consumes it.

## Worked example: the guard

In [guard.lair](examples/guard.lair), `%fits = ult %x, 16 : i8;` branches to
`^pass` (then `jump ^accept(%x)`) or `^fail` (`trap`). The facts report
(raw `air4 facts`):

```json
{"functions":[
  {"name":"@checked_square","work":32,"exhausted":false,"blocks":[
    {"label":"^entry","reachable":true,"parameters":[],
     "results":[{"name":"%fits","range":[0,1]}]},
    {"label":"^pass","reachable":true,"parameters":[],"results":[]},
    {"label":"^fail","reachable":true,"parameters":[],"results":[]},
    {"label":"^accept","reachable":true,"parameters":[[0,15]],
     "results":[{"name":"%result","range":[0,255]}]}]},
  {"name":"@square", …}]}
```

`%y` enters `^accept` as `[0,15]` — only the true edge reaches it, carrying
`%x` refined by `ult`. The repeated comparison in `@square`'s caller is
therefore provably `1` there, and the trap arm is the only thing keeping
the function partial: nothing here makes `@square` itself assume `[0,15]`,
and discarding the `^fail` block would change the program's meaning at
input 16. Changing the threshold to 17 moves the fact to `[0,16]`; merging
both branch slots into `^accept` hulls it back to `[0,255]`. Both are
pinned in `AIR/tests/facts.cpp`.

## Who consumes the facts

In the LAIR optimizer (`AIR/src/optimize.cpp`, refreshed each round):

- a comparison result with a proven singleton range folds to that constant;
- a `br` on a proven-singleton condition collapses to a `jump` to the taken
  edge, and the untaken block, once orphaned, is deleted — counted as a
  *trap pruning* when the deleted block is a `trap` (this is how a
  bounds-check trap whose guard the facts retire leaves the program);
- the representable-conversion and negation-refinement rules above exist
  because they are what let those folds fire through real producer shapes
  (`zext` widening a guarded value, `ne` tests); disabling the trap-proof
  rules (`OptimizeBudget::no_trap`) turns both off and the facts revert to
  the plainer transfers.

The structured AIR stage has its own mirror of this analysis
(`AIR/src/air_optimize.cpp`, behind `optimize_air`); the two share the rules,
not the code. Cross-block legality in the LAIR stage is guarded separately:
a binding that is used in another block is never deleted or substituted
from under that use by same-block cleanup, whatever the facts say.

## Soundness obligations (tested)

`AIR/tests/facts.cpp` enforces, over all 256 `i8` inputs on probe graphs:
every value observed at a reached block entry falls inside the reported
interval, and every binding result inside its reported range. The pinned
probes are exactly the failure modes a careless version of this analysis
gets wrong:

1. **Guard threshold** — `ult %x, 16` refines, threshold 17 refines
   differently; no cached constant survives an edit (facts are recomputed
   per round, per function).
2. **Both slots to one block** — `br %c, ^a(%x), ^a(%x)` merges to the hull
   `[0,255]`, never to one arm's range.
3. **Loop-carried values** — the sum loop's accumulator widens on the
   back-edge; `sum(3)` still evaluates to 6 under the optimizer.
4. **Multi-entry cycles** — facts stay safe (unknown/full) without rejecting
   or duplicating blocks.
5. **Exhaustion** — with a zero budget the report is explicit
   (`exhausted: true`, all ranges absent), never a partial answer.
