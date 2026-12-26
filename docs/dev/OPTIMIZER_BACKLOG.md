# Optimizer backlog — C0…C17

_Evidence-based compiler backlog distilled from the HTP hand-tuning lab
(`HTP/COMPILER_NOTES.md` in the lab workspace: 24 kernels written naive vs
hand-tuned, compiled `pfrontc → AIR 4 → LAIR → optimized LAIR` on this
branch, emissions + diffs in `HTP/results/`, source equivalence proven in
`HTP/models.py` with 2,000 randomized cases per kernel). Line counts are
LAIR-level proxies — there is no native backend yet, so "cost" means
instruction/block/trap/call counts, not cycles. Re-measured 2026-12-24
after the C0 fix (`143bedc`); every OPT number below is post-fix._

## Priority matrix

| # | Change | Evidence | Impact | Effort | Risk | Status |
|---|--------|----------|--------|--------|------|--------|
| **C0** | Optimizer deleted runtime-bound loops | exp18, exp24 | correctness | S | — | **DONE — `143bedc`** |
| C1 | Native signed compares (`slt`) | exp01/11/15 bias adds | every loop header | M | low | **done 2026-12-25** |
| C2 | Bounds-check elision via dominance/facts | exp01, exp11 | every indexed access | M | med | open (backend bring-up) |
| C3 | Native `and/or/xor/shl/sar/shr` ops | exp04, exp05, exp14 | kills helper ladders | M | low | done 2026-12-25 |
| C4 | Scaled addressing (`addr` with scale) | all loops (`mul i,8`) | every access | S–M | low | **done 2026-12-25** (`addr base, index, scale` + `scale_addresses`) |
| C5 | Tail self-recursion → loop jump in emitter | exp12 | recursion-heavy code | S | low | done (join-wrap in `emit_fn`; exp12 rec OPT 0 self-calls, 25 = loop) |
| C6 | Load GVN/CSE | exp03 | hot loops | M | med (aliasing) | **done 2026-12-25** (`forward_memory` opaque-base keys + `pure(addr)`) |
| C7 | Divmod-pair fusion + helper specialization | exp06, exp04 | formatting/indexing | M | low | open (backend bring-up) |
| C8 | Aggregate/array params: no stack copies | exp08, exp03 | ABI — **decide before freeze!** | M | med | **decided 2026-12-25** (ptr+extent, elide read-only copies); impl. with backend |
| C9 | Match emission as range tree / switch | exp02, exp17 | dispatch | M | low | **done 2026-12-25** (consecutive literal arms → one span test + balanced `slt` search) |
| C10 | Loop-invariant code motion (LAIR opt) | exp15 | loops | M | low | **done 2026-12-25** (`hoist_invariants`) |
| C11 | Integer reassociation (depth reduction) | exp16, exp01 | ILP | S–M | low (mod 2⁶⁴) | **done 2026-12-25** (`rebalance_chain`) |
| C12 | `assume` honesty + emission cost report | exp11 | dev UX | S | none | done (`air4 stats` + W4062-W4064 advisories) |
| C13 | `select` kernel op (branchless data flow) | exp13, exp19, exp20 | hot branches | M | low | **done 2026-12-25** (`select` in both surfaces + opt-in `if_convert`) |
| C14 | Inline small pure fns in loops | exp22 | helper calls in loops | M | low | **done 2026-12-25** (`inline_calls`, size-safe; emitter advisory open) |
| C15 | Factoring (distributive) in optimizer/e-graph | exp23 | arithmetic | M | med (overflow) | **done 2026-12-25** (`factor_terms`, distributive; ring identity, no overflow contract) |
| C16 | Clean do-while rotation (no phase flag) | exp24 | loop entry | S | low | **done 2026-12-25** (body in the head block, condition in a latch join) |
| C17 | Loop unroll/dual-acc for runtime counts | exp18 | latency-bound loops | L | med | **done 2026-12-25** (`split_reduction`: two accumulators over an unrolled pair, step binding reused, on by default under a size budget — it may spend only rows the module's own passes saved, so 12 loops in 4 sources split and no source grows; `split_growth` is the latency-bound profile that takes the size cost on purpose) |

## C0 — done: the optimizer deleted runtime-bound loops

`air4 optimize` turned `while i < count` (count a parameter) into `ret 0`;
literal-bound and do-while loops survived; `air4 check` passed on the broken
output. Root cause was not the fold itself: `reassociate()` in
`AIR/src/air_optimize.cpp` looked up the nested operand's definition among
prior bindings, and a **failed** scan landed on index 0 while the not-found
test checked `== previous.size()` — so every miss matched `previous[0]` and
rewrote the binding against an unrelated definition:

```
add(%n, 2^63) → (wrong-matched against add(%i_1, 2^63)) → add(%i_1, 0)
→ simplify → %i_1 → ult(i+2^63, i) ≡ false → whole loop deleted
```

Fixed in `143bedc`; the optimize-test oracle that should have caught it was
itself revived in the same commit (it returned nullopt for every
observation since the vendor commit — see `AIR/tests/optimize.cpp`). The
exp18-shaped regression case executes both sides and fails with the fix
reverted.

Post-fix lab re-run (OPT line counts, recorded → fixed):

| Variant | before | after | note |
|---|---:|---:|---|
| exp18 naive | 7 | **26** | loop restored |
| exp18 tuned | 7 | **53** | dual-acc loop restored (statically bigger, dynamically half the depth) |
| exp24 while | 7 | **26** | loop restored |
| exp24 dowhile | 27 | 28 | survived C0 all along (body-first) |
| exp04 ring naive/tuned | 48 / 60 | 70 / 81 | wrong-match folds elsewhere in the header arithmetic |
| exp06 divmod naive/tuned | 96 / 56 | 98 / 57 | reconstruction win unchanged |
| exp14 div/shift | 52 / 52 | 53 / 53 | unchanged conclusion |

Corpus-wide: 128 sources had optimized output partly or wholly deleted
(`115_for_range`, `116_nested_loops`, `117_alloc_array`, … sat at opt 0).
Baseline movement re-recorded **4667 → 3406** — the old figure was
inflated by code the bug deleted. `HTP/models.py`: ALL EQUIVALENT after
the fix.

**Rule learned:** structural gates certify shape, not behavior. The
execution-based oracle in `AIR/tests/optimize.cpp` is now the gate that
fails on wrong answers; keep new passes covered by it.

## Detail (condensed from COMPILER_NOTES)

- **C1 — signed compares tax every loop.** `i < 16` emits
  `add i, 2⁶³; add 16, 2⁶³; ult`; the RHS folds when constant, the LHS
  bias add runs per iteration forever. Add `slt` to AIR 4 + LAIR (verifier
  rule trivial, backend maps 1:1 to `icmp slt`). _Test:_ exp01 naive OPT
  drops 2 `add`s from the header.
  **Done 2026-12-25:** `slt` in AIR 4 + LAIR (token/grammar via
  `primitive()`, verifier float-rejection, const folds in both
  optimizers + e-graph, facts signed transfer/refinement, specs);
  emitter `emit_cmp` emits `slt` for signed ordered compares
  (`emit_bias` deleted). exp01 naive: bias adds 0 in .air/.opt,
  opt 25->24 lines. Known limit: facts loses the bias-alias
  refinement chain (two-interval signed sets are not representable
  as one unsigned range) — 2 corpus files rose by <=3 bindings
  (re-recorded in BASELINE.tsv; movement 3415->1540 as `lower`
  shed the bias adds). Signed-shadow ranges are the follow-up if
  C2 needs them.
- **C2 — bounds traps are emitted unconditionally.** The loop header
  proves `i < 16` yet the body still traps per iteration; literal indices
  are discharged (16 traps → 0), runtime ones are not, and `assume` is
  stripped (exp11). The frontend's abstract-interpretation facts already
  exist — emit the check only when unproven (emitter-side), or
  dominance-based elision in LAIR opt. Keep the trap whenever the fact is
  unknown. _Test:_ exp01 naive OPT traps 1→0; exp11 converges with 0 traps.
- **C3 — missing bitwise/shift ops become software loops.** `&` →
  `call @air4_and_i64`, a bit-serial helper whose closure pulls in
  umod/udiv (one `&` in a ring buffer dragged three helpers). `>>` on
  constants canonicalizes to `sdiv` — pin down `>>` on negatives
  explicitly (arithmetic shift is floor division; truncating `/` differs).
  _Test:_ exp04 tuned emits one `and`, zero helpers; exp14 one `sar`.
  **Done 2026-12-25:** six native ops (`and/or/xor/shl/sar/shr`) in
  syntax, verifier, both optimizers (literal folds + commutative CSE
  for and/or/xor) and facts (conservative sound ranges). The emitter
  drops the bit-serial and/or/xor helpers, the iterated-shift helpers
  and the const-shift fast path; itoa's sign test is a native `sar`.
  Pinned semantics: signed `>>` is `sar` (floor division) \u2014 the old
  truncating-`sdiv` canonicalization is replaced; shift amounts
  saturate at the width (unsigned \u2192 0, `sar` \u2192 sign fill).
- **C4 — every access pays a scaling `mul`.** `xs[i]` → `mul i, 8` +
  `addr`; literal indices fold, runtime indices pay forever. Add a
  scaled-address form (one op, maps to a single LLVM GEP).
  _Test:_ exp01 naive OPT `mul` count 1→0.
  **Done 2026-12-25, in the optimizer rather than the emitter.** LAIR's
  `addr` gains an optional third operand, the element size: `addr base,
  index, scale` is `base + index*scale` — the same address, one
  operation, no multiply to carry it. AIR 4 is deliberately untouched:
  the front end still emits `mul i, k` + `addr base, product`, and
  `scale_addresses` (`AIR/src/optimize.cpp`) absorbs the multiply into
  the address afterwards, so every optimized module gets the win without
  moving the AIR dispatch the corpus leans on. The verifier refuses the
  scaled form above LAIR (`air addr takes a pointer and a byte offset`)
  and wants 1 ≤ scale ≤ 4096, a literal. Emitting it directly from the
  front end is a one-line emitter change for later, once the AIR surface
  is willing to grow an operand.
  Rules the fold keeps: the address keeps its name and position and the
  multiply loses a use, so a product with another user simply stays (the
  address is no worse off) and dead-result cleanup takes it when this was
  the last use. Only a 64-BIT product folds — below 64 the multiply
  truncates, while the scaled form computes `index*scale` in the index's
  own width, so folding a narrow product would move the address of a
  large index. The product is looked up FUNCTION-WIDE, not just in the
  accessed block: the e-graph merges an expression's identical multiplies
  and leaves its users wherever they are, so the multiply an access
  scales by is often defined in a dominating block (measured first: the
  second and third `xs[i]` of a loop kept their `mul` until the lookup
  went cross-block).
  Measured: exp01/93_commute's `sum_sq` loop goes from 11 operations to 7
  with `mul` 3 → 0 in the body (the function's only remaining multiply is
  `@sq`'s `x*x`), and the address reads the cell the multiply used to
  produce. Corpus, `make test-opt-gate` with the baseline untouched:
  movement **2125 → 6847** bindings, and with the pass disabled exactly
  2125 again — but the 6847 was partly a **counting artifact**, corrected
  by C13 (see the syntax-only arity bug there): `air4 metrics` parses
  through the syntax-only product, which rejected the very three-operand
  `addr %p, %i, 8` this item introduced, so the optimized side of any
  module holding a scaled address was under-counted. With that fixed the
  same pipeline reads movement **2125 → 2301** (+176 on the corpus) while
  the AIR-stage totals are unchanged (joins 2700→1508, transfers
  4052→3087, callis 72→56, misplaced 15→0, traps 831→692, mergeable 85→0,
  hose pushes 58, performs 135 unchanged — those come from `air4 ops`,
  not `air4 metrics`). The local win is the real one: every runtime
  indexed access stops paying a multiply, which 4,722 corpus-wide
  *bindings* never measured. A
  124-program sample of the pfront fixtures: `mul` 90 → 47 emitted vs
  optimized (59 with the pass off) and bindings 3048 → 2707.
  Gates: `AIR/tests/optimize.cpp` 585 programs / 132,032 observations →
  590 / 132,164. The oracle models the scaled form on the SAME cell key
  the multiply produced, so a mistaken address shows up as a wrong
  answer, not as a plausible other one. Fixtures: the emitted shape folds
  and still reads the seeded cell; the loop shape folds with the oracle
  over n=0..8; an i32 product is left alone (multiply and all); a product
  with a second user keeps its binding; the scale is part of the C6
  address identity (one scaled address twice is one load, the same index
  at 8 and at 4 is two); `OptimizeBudget{.no_scale = true}` puts the
  multiply back and the answers do not move. Positive control: with
  `scale_addresses` reverted the suite fails at `C4: the scaling multiply
  survived`. Not done, on purpose: `shl`-scaled addresses stay (they need
  the same width proof for no extra gain), and both C10's hoister and the
  e-graph still only understand two-operand operations, so a scaled
  address is not hoisted out of a loop — it is cheap where it sits, which
  is the point.
- **C5 — tail self-recursion is not fused.** ~~Per-element `call` +
  join stays through optimization; static size even looks smaller
  (24 vs 25) — the cost is dynamic.~~ **Done:** `emit_fn` wraps a body
  that contains a tail-position self-call in a parameter join
  (`join ^air4_tc_N` + producer `jump`); the call site lowers to
  `jump ^air4_tc_N(args)` and AIR's loop passes take it from there.
  Effect-taking and variadic fns keep the call. _Test:_ exp12 rec OPT
  has 0 `call @sum_from` (25 lines = loop variant); non-tail recursion
  (fib/fact) untouched; HTP models all equivalent. The "prefer `while`"
  advice (HTP T16) is retired for tail recursion.
- **C6 — repeated loads are never CSE'd.** `p.x * p.x` emits two
  loads; hand `let`-binding halves them and the win survives opt.
  Emitter-side hash-cons of `addr`+`load` in straight-line regions
  (conservative on store/call/trap) or full GVN later.
  _Test:_ exp03 AoS OPT loads 7→4 without source changes.
  **Done 2026-12-25 in the optimizer, not the emitter.** The rewrite was
  already written: `forward_memory` keeps `stored`/`loaded` fact maps
  keyed by `(base, offset)` and its `loaded` map IS load CSE. It never
  fired outside local slots because `resolve()` accepted only chains
  bottoming out at a `stack` allocation (or an `addr` with a literal
  offset), so a pointer PARAMETER — every `p.x` in a struct accessor —
  resolved to nothing and both the store-forward and the load-reuse path
  were skipped. The key is now a canonical address: a `slot` flag, a base
  name, a literal offset and the name of a non-literal offset. A base
  with no definition in the block (a parameter, a `gptr`, a loaded
  pointer) is *opaque*: the name is its identity, so two loads at
  `(p, 0)` and `(p, 8)` are two addresses, and `addr %p, %i` twice is one
  address because SSA makes `%i` its own identity. Invalidation is the
  part that must not be relaxed: a store is narrowed only when its
  address resolves to a `slot`, where disjointness is real (the run-24a
  byte-range rule, unchanged); a store through an opaque base — which may
  write anywhere — clears both maps, exactly what the old resolver did to
  everything by failing. Calls and `vstore`s clear as before. `addr` also
  joins `pure()`: pointer arithmetic reads no memory and traps on
  nothing, so two identical addresses are one value and an unused one may
  disappear (that is where most of the corpus win is).
  Measured on the real emitted program: the `.pie` dot product
  `p.x*p.x + p.y*p.y` compiles to `@dot(%p: ptr)` with four `addr`s and
  four `load`s, and `air4 optimize` now returns two of each with
  `mul %x,%x` — 4+4 → 2+2, no source change. Corpus (`make
  test-opt-gate`, baseline untouched): movement **1540 → 2125**
  bindings, of which the address CSE alone accounts for 2059 (measured by
  reverting only the opaque-base key) and the load reuse the remaining
  66; joins, transfers, callis, misplaced, traps, mergeable, hose pushes
  and performs are all unchanged, i.e. the win is loads and addresses and
  nothing else moved. Gates: `AIR/tests/optimize.cpp` 585 programs /
  132,032 oracle observations, and the shape fixtures run against the
  independent oracle through a caller that allocates the struct, so the
  loads read real memory on both sides — AoS 4→2 loads (and 4→2 addrs),
  one dynamic offset twice 2→1, two different dynamic offsets still 2, a
  store through a SECOND opaque pointer keeps 2 (it may alias), a call
  keeps 2, and `OptimizeBudget{.no_mem = true}` puts the four loads back.
  Reverting the resolver to its old `nullopt` makes the suite fail at
  `C6: repeated loads through a pointer survived`. The W4064 emission
  advisory still fires on the duplicate-load shape; it is now a hint the
  optimizer discharges, and retiring it is a separate pfront change.
- **C7 — divmod pairs run two software ladders.** Same-divisor
  `sdiv`/`smod` → `r = x − q*d` fusion in LAIR opt (backend `divrem`
  later). _Test:_ exp06 naive OPT ≈ tuned (57).
- **C8 — aggregates/arrays copied at boundaries (ABI decision).**
  Struct params arrive as stack copies (24 vs 12 lines for a dot
  product). Decide *before the backend ABI freezes*: read-only
  array/struct params pass pointer+extent; small structs scalarize or
  get explicit copy semantics. Cheapest now; flag day later.
  **Decided 2026-12-25:** aggregates pass as `ptr` (freeze the
  current IR shape); arrays/slices pass `ptr` + explicit extent
  (today bare `ptr`, extent implicit); the emitter elides the
  caller stack-copy for read-only, non-escaping aggregates.
  Small-struct scalarization is not an ABI rule — deferred as a
  future emitter optimization. Implementation lands with backend
  bring-up; the decision is frozen now so the backend ABI can be
  designed against it. Evidence re-verified 2026-12-25: exp08
  struct = 24 lines (addr=6, load=6) vs scalars = 12 (load=0).
- **C9 — match emits a linear equality chain.** Literal `match` ≡
  if-chain (8×`eq`), while the frontend already built decision trees.
  Emit a balanced range tree (`ult` splits, ≤ ⌈log₂n⌉ compares) or add a
  switch op. _Test:_ exp02 match OPT compares ≤3 worst-case.
  **Done 2026-12-25: a run of consecutive literal arms is a search, not a
  chain.** `match_dense_run` (`pfront/pear_ir/air4_emit.c3`) accepts the
  longest PREFIX of arms whose patterns pin one untyped integer/char
  literal each, at consecutive values `base..base+n-1`, `n ≥ 4`, no
  guards. That run is dispatched by `emit_match_dense`: `%off = sub(x,
  base)`, one unsigned span test `ult(%off, n)`, then
  `emit_dense_search` — a balanced binary search on `%off < mid`, whose
  leaves ARE the arm bodies. Everything else — a gap in the values, a
  range arm, a guard, a typed literal, a variant pattern — keeps the
  linear chain, because those do not name one value per arm: a search
  over a partition that is not total would run a different arm than the
  chain does, and that is the one failure a shape test cannot see.
  The run is only ever the FRONT of the match: values inside the span can
  only match the run (each is one arm's exact value), so the tree's miss
  branch is the chain for the arms after the run — the `_` default, a
  range tail, anything — emitted once, at the span test. First-match-wins
  is preserved by construction.
  Static cost: `n-1` splits + 2 (`sub`, `ult`) instead of `n` equalities
  — **+1 binding** per run, and no join/transfer/callis change at all,
  because the tree branches in place (every side still ends in the
  block's dest). Dynamic: `⌈log₂ n⌉ + 2` blocks per dispatch instead of
  up to `n + 2`.
  Measured with the new `AIR/tests/aireval.cpp`, which lowers and EXECUTES
  an emitted program, so these are results, not text: the 8-arm
  `match_dense.pie` returns 100..107 for 0..7 and the `_` arm for 8, -1
  and -2, and an 18-input sweep executes **60 blocks instead of 134**; the
  corpus fixture `legacy/tests/lowering/c09_match_dense.pie` (4 dense arms
  + `_`) is **20 steps instead of 24**, same checksum
  (`0xef7803b800e81e20`). Edge shapes were diffed old-vs-new on the same
  sweeps and all agree: `u8` scrutinee (width masking), base `-3`
  (negative span), and `i32` arms at `2147483644..2147483647` (a value
  past the top wraps to the `_` arm, not the last arm).
  Corpus reach, stated plainly: **1 of 815 sources changes**, and it is
  the fixture named after this item (`c09_match_dense.pie`, +1 binding,
  baseline row `5 5` → `6 5`). The opt gate stays at joins 2709→1511,
  transfers 4057→3085, callis 72→56 with movement 2816 → **2819**, and
  663 → 666 rows (the three new fixtures). This language dispatches through
  clause sets (`fn f | 0 -> ...`) at least as often as through `match`,
  and no clause set in the corpus has ≥ 4 consecutive literal heads, so
  wiring the same tree to clauses is a change to make when one appears.
  Tests: `tests/pfront/air4/match_dense.pie` (shape: `sub`+`ult`+7 `slt`,
  no `eq`), `match_sparse.pie` (control: 0,2,4,6 keeps `eq` and gets no
  span test), `match_tail.pie` (the run's miss branch reaches a literal
  arm after the run, then `_`), and eight value tables in
  `tests/pfront/air4/run.sh` that fail if any input selects a neighbouring
  arm or the wrong miss branch. Making the span test
  signed (`ult` → `slt`) fails those tables on `dense(-2)`: a below-span
  offset wraps to a huge width value, so the test has to be unsigned.
- **C10 — no loop-invariant motion.** `k*k` stays in the body through
  optimization; static counts identical, dynamic 16× vs 1× — which is
  why count-based gates miss it (block placement is the metric).
  Arithmetic-only LICM to the preheader.
  _Test:_ exp15 naive OPT matches tuned placement.
  **Done 2026-12-25:** `hoist_invariants` (`AIR/src/optimize.cpp`). A
  natural loop is a header `H` with a back edge from a block `H`
  dominates; the body is `H` plus everything reaching a back-edge source
  without passing `H`. The pass needs a UNIQUE PREHEADER (the only
  predecessor of `H` from outside the loop) and appends the hoisted
  bindings there, so the preheader dominates every use inside the loop
  and every use after it. Only total, effect-free primitives move —
  `pure()`: add/sub/mul, comparisons, bitwise, shifts, all integer and
  all trapping-free, so speculating one on a path where the body runs
  zero times is harmless. Division/modulo (they trap), loads (they read
  memory), `gptr`/`asm`/calls (not pure) and conversions (a folded
  constant cannot carry a conversion's input width) all stay put. Blocks
  are visited in RPO, so a value hoisted a moment ago is already
  invariant for its users, and one loop is done per call — the round
  loop drives the rest, which is also how a value keeps climbing through
  nested loops.
  Measured: the exp15 shape (`%sq = mul %k,%k` in `^step`) lands in
  `^entry` with the loop body keeping only the counter-dependent
  `sub`/`add`; binding COUNTS do not move at all (this pass is invisible
  to `tests/opt`, which still reports movement 1540 — placement is
  asserted in `AIR/tests/optimize.cpp` instead, which asks WHICH BLOCK
  holds the opcode). Controls, each a real rule of the pass: a header
  with two outside predecessors moves nothing (appending to either
  predecessor would compute the value on a path that never enters the
  loop), a call never moves, a counter-dependent value never moves, the
  second run is a no-op, and `OptimizeBudget{.no_hoist = true}` proves
  this pass is what moved the binding. Preheader append order matches
  the jump terminator even when the hoisted value is the back edge's own
  argument.
- **C11 — sequential chains are not reassociated.** Left-deep depth-7
  stays; balanced tree (depth 3) is hand-written. Reassociate pure
  `add`/`mul` to balanced depth (wrapping i64 is sound; if overflow
  traps, gate on absint facts). Note: the LAIR e-graph exists but did
  not fire on exp16/exp23 shapes — debug why.
  _Test:_ exp16 seq OPT depth ≤3.
  **Done 2026-12-25: the e-graph was never the right tool.** Its
  associativity rules do derive the balanced shape and unite it into the
  chain's class, but `eg_extract` substitutes NAME for NAME among the
  block's existing bindings, params and literals, and derived enodes have
  no name. A shape no binding spells can therefore never be extracted —
  the stage only pays off when a derivation lands on a literal or on an
  existing earlier binding (its cancellation cases), which is exactly the
  movement exp16/exp23 never showed. `rebalance_chain`
  (`AIR/src/optimize.cpp`) materialises the tree instead: one block, one
  opcode and width, every intermediate used exactly once and nothing
  outside the block, ≥4 terms, and only when the balanced tree is
  strictly shallower. Terms keep their left-to-right order, the root
  keeps its name and location, the interior nodes take the names of the
  links they replace (all dead afterwards), and the stranded links are
  ordinary unused pure results that dead-result cleanup removes.
  Measured: a 7-term add chain is 6 bindings deep before and **3**
  after (ceil(log2 7)); an already-balanced tree is untouched (the first
  cut compared BINDING COUNT instead of depth and looped forever);
  `sub` is left alone (it is not associative without sign flips).
  **Ordering defect, fixed in the same pass:** run before the fold
  ladders, the rewrite hides `(x + k) - k` and the corpus gains
  bindings — measured `legacy/tests/air3/prog/cl01_escaping_closure.pie`
  199 → **201**. The pass now runs last and only on a round where no
  other stage moved, so constants and cancellations settle first; the
  same file is back at 199 and `tests/opt` movement is unchanged
  (1540), i.e. the win is on exp16-shaped kernels (HTP), not in this
  corpus. Gates: `AIR/tests/optimize.cpp` 576 programs / 131,520 oracle
  observations (new: depth ≤3 assertion, all-widths chain fuzz,
  balanced-tree no-churn control, extra-use control, cancellation
  regression — each verified to fail with the hook reverted);
  `make -C AIR test`, `make test-opt-gate` PASS.
- **C12 — honesty tooling.** ~~`assume` silently does nothing; one `&`
  silently pulls a 3-helper stack.~~ **Done:** `air4 stats FILE`
  prints a per-function op histogram (ops/loads/calls/traps/ctrl/
  helpers) plus a module line that equals the HTP grep table verbatim
  (`exp04 tuned: … trap=3 … helpers=3 {air4_and_i64,air4_udiv_i64,
  air4_umod_i64}`). Three `--lint` advisories: **W4062** no-effect
  `assume` (statement position — the hint is dropped and no analysis
  consumes it), **W4063** helper-pulling operator inside a loop
  (bitwise / non-literal div-mod; i1 and literal divisors exempt),
  **W4064** duplicate load of one address in an expression. The
  tail-self-call lint was retired by C5 (the transform removed the
  shape). Fixtures `tests/pfront/261-264` (positive + quiet negative).
- **C13 — no `select`.** ~~Three hand-rolled branchless idioms
  (arithmetic select, flag-mul filter, sign-flag abs) work around the
  missing op, each correct only under range contracts. Add
  `select(cond, a, b)` → LLVM `select`; define bool's canonical LAIR
  form (i1 vs i64) first.~~ **Done 2026-12-25: the op is in both
  surfaces, the conversion exists, and it stays opt-in on purpose.**
  The canonical bool question answers itself from the IR: `eq`, `ult`,
  `slt`, `feq`, `flt`, `fle` already bind `i1` (`Binding::result()`),
  `if` and `br` already demand `i1`, so `select`'s condition is `i1` too
  and no second bool form is introduced. LAIR spells it
  `%s = select %c, %a, %b : i64;`, AIR `let %s = select(%c, %a, %b);`;
  the alternatives fix the width, the condition must be `i1`, and a
  fourth operand is `P035` in both. The verifier clause sits with the
  comparison ops in `src/verify.cpp`; the printer, the predictive
  grammar (each surface gets its own `select` alternative, outside
  `R::Primitive`, because it is the one three-operand operator),
  completion and `explain` all know it.
  `select` is PURE: `pure()`, `pure_expression()` (the three-operand
  path `addr` already needed) and `simplify()` fold an equal pair to
  that value and a literal condition to the chosen side; two identical
  selects common through the e-graph. It is never speculated *from* an
  `if`: `if` promises the unselected arm does not execute, so converting
  an arm that traps or computes is refused (tested).
  `if_convert` (`AIR/src/optimize.cpp`, after the fold ladders, before
  the e-graph) rewrites two shapes, both proved by the oracle over every
  argument: (a) `br c, ^j(x…), ^j(y…)` where both edges reach the SAME
  join becomes one `select` per differing position, the branch becomes a
  jump and the now single-entry join threads away; (b) two arms with no
  parameters and no bindings that each end in `ret` become `select` +
  `ret`. Arm parameters are block-scoped, so an arm with parameters is
  skipped (measured the hard way: `%y` from the arm was non-dominating).
  Measured on a corpus-shaped sample (a signed-divide helper and a
  quieting pass over the same data, `tmp/c13/cond.air`, run with the pass
  forced on): the module goes from
  `ops=24 ctrl={join=5,jump=8,if=9,br=0,cut=2,ret=4} trap=3` to
  `ops=27 select=4 ctrl={join=0,jump=3,if=0,br=5,cut=0,ret=3} trap=3` —
  every join and every `if` is gone, `@air4_sdiv_i64` drops from
  `ctrl={join=2,jump=4,if=4,ret=2}` to `{join=0,jump=0,if=0,br=1,ret=1}`
  through `select %an, %aa, %a` + `select %neg, %sq, %uq`, and `@quiet`
  from `{join=5,jump=3,if=4,ret=1}` to `{join=0,jump=2,if=0,br=2,ret=1}`
  (its multiply disappears with the branch). The three extra operations
  are the price: four selects bought nine ifs and five joins.
  **Why it is opt-in** (`OptimizeBudget::convert_select`, default
  false): every conversion buys a branch with a binding, and
  `tests/opt/gate.py` forbids an optimized file whose binding count
  exceeds its own lowering or its recorded baseline. Measured across the
  662 emitted sources with the pass on: LAIR branches **7715 → 7324**,
  blocks **21589 → 21025**, selects 392, bindings **100193 → 100581**
  (+0.39%) — but 82 files end above their `lower` count and 98 above
  their baseline, so the gate fails honestly. Turning it on is a gate
  decision (re-record the baseline with the diff as review, or add a
  control-flow counter that can pay for a binding), not something this
  pass may take for itself. With the flag off the corpus output is
  byte-identical to before (same joins 2700→1508); the gate now *reads*
  movement 2301 instead of 6847 because the counter bug below is fixed,
  not because anything regressed — see C4.
  Gates: `AIR/tests/optimize.cpp` 590 programs / 132,164 observations →
  594 / 132,246, five new cases: the two converted shapes with the oracle
  over every argument, the pass-off control (the default budget keeps the
  branch, both blocks and the same answers), trap-arm and computing-arm
  refusals, and the literal/equal/duplicate folds; positive control: with
  `if_convert` reverted the suite fails at
  `C13: a value-choosing branch survived`.
  Three real bugs this item exposed and fixed, none of them optional:
  (1) the syntax-only parser decided instruction arity from the
  operator's TEXT, which a syntax-only parse never copies — so both
  `select` and C4's scaled `addr` were rejected by `air4 diagnostics`,
  `explain`, `complete` and **`air4 metrics`** while `check` accepted
  them; arity now keys on the tag, and the code counts what the parser
  reads. That last one mattered: `tests/opt/gate.py` weighs programs with
  `air4 metrics`, so the gate had been under-counting any optimized
  module containing a scaled address (`examples/tokei/main.pie`: 8,413
  counted vs 12,959 real, i.e. 4,546 bindings invisible), which is where
  C4's inflated "movement 6847" came from. `AIR/tests/syntax.cpp` now
  parses a scaled `addr` and a `select` in BOTH products and rejects a
  fourth operand in both.
  (2) `R::LairScale`, the factored optional scale, was missing from
  `title()` in `explain.cpp`, which threw (`AIR4 internal failure`) on
  every caret inside a two-operand `addr`.
  (3) `tests/grammar.py` only drew 1,200 AIR modules, which stopped
  covering every operator alternative once `select` joined the list; both
  languages now draw 4,000 and the operator list is covered again.
  Still open, on purpose: the AIR 4 emitter does not choose `select` for
  an `if` in value position (`pfront/pear_ir/air4_emit.c3`), and the lab
  kernels' hand-rolled idioms are source-level, so T17/T23/T24 are
  expressible now but not yet retired — retiring them needs the emitter
  (which would also have to take the same size decision) or an idiom
  recogniser that rewrites the flag-mul/arith-select shapes, which IS
  binding-negative and would pass the gate on its own.
- **C14 — no inlining.** ~~`sq(xs[i])` keeps `call @sq` per iteration
  (61 vs 26 OPT hand-inlined). Inline small pure single-purpose
  same-module helpers, loops first; watch `pub`/separate-compilation.~~
  **Done 2026-12-25: `inline_calls` (`AIR/src/optimize.cpp`), and it is
  size-safe, so it runs by default.** Worth recording what "no inlining"
  actually meant: `pfront/pfront_inline.c3` has *scored* call sites since
  the lab (`INLINE_ALWAYS`/`INLINE_HOT`/`INLINE_BENIGN`/`INLINE_NEVER`,
  printed under `--time-passes`), but its own header says "no
  transformation happens", so nothing was ever inlined anywhere. The
  pass now does the transform on LAIR, where the widths, the dominator
  tree and the verifier already live.
  What qualifies: a same-module, non-extern, non-variadic callee with ONE
  block, at most four parameters, ending in `ret`, whose body is at most
  one binding and that binding is total and effect-free — a pure
  primitive (`pure()`) or a conversion. The call site is rewritten to the
  callee's body specialised to the arguments (`%air4_inl_N`), or to the
  argument itself (`ret <param>`) or to a literal (`ret <k>`); the call
  binding leaves and at most one binding arrives, so a file can only stay
  the same size or shrink — which is why it needs no gate decision, unlike
  C13. The callee is never removed, so `pub` keeps its address and ABI
  (tested: a `pub` callee's call is inlined and the definition stays).
  Every argument must already carry its parameter's width, so a narrower
  value cannot leak into the copied body.
  **A bug it exposed, and the guard that closes it:** a conversion's
  operand width is not part of the binding annotation, and LAIR's printer
  has nowhere to put it — `%t = sext %x : i64` inlined with a literal
  argument prints as `sext 7 : i64`, which re-reads as an i64-to-i64 sext
  and fails `air4 check`. `air4 optimize` *verified its in-memory output
  and passed*; only the read-back failed, and the corpus gate caught it on
  `examples/pride/make_any_computer_nerd_go_crazy.pie` and `_tiny.pie`
  ("sext result i64 does not differ from operand i64"). The pass now
  refuses exactly two shapes: a copied conversion whose operand is a
  literal, and substituting a literal where a conversion reads it
  (`conversion_reads`). Both are tested, including the read-back.
  Measured across the 662 emitted sources (A/B against
  `OptimizeBudget{.no_inline = true}`): **523 call sites inlined**, call
  bindings 7504 → 6981, total LAIR bindings 100691 → 100209, and **0
  files grew**. The gate's movement reads **2301 → 2813** bindings with
  every other counter unchanged (joins 2700→1508, transfers 4052→3087,
  callis 72→56, misplaced 15→0, traps 831→692, mergeable 85→0) — the
  inlined bodies then feed the fold, hoist and reuse ladders, so a
  one-binding callee can still come out ahead of the call it replaced.
  The corpus advertised 786 candidate sites (545 into empty bodies, 241
  into one-binding bodies) and leaves 703 sites into a four-block helper
  alone on purpose: multi-block and multi-binding callees would grow the
  file, which is C13's gate trade and not this pass's.
  Gates: `AIR/tests/optimize.cpp` 594 programs / 132,246 observations →
  **599 / 132,308**, five new groups: the loop call inlined with the
  oracle over a 11×5 grid plus the `no_inline` control and the fixpoint
  check; `ret <param>` and `ret <literal>` shrinking to their value; the
  three refusals (two-binding, loading, multi-block callee); the `pub`
  callee with its definition kept; and the conversion/literal guard with
  its read-back. Three existing tests had to change because they used a
  *one-binding identity callee as a barrier* — `C6`'s "a call may write
  anywhere" case, `C10`'s "a call is never hoisted" case and the CSE
  "two calls are never merged" case — each now uses a two-binding callee
  and says why: a call the optimizer can prove effect-free is no longer a
  barrier, and a one-binding callee is now legitimately inlined away.
  ~~Pair with a C12 "call inside loop" warning.~~ Still open, and
  deliberately so: W4063 already flags the loop-local *operator* cost,
  and after this pass the calls left in loops are exactly the ones the
  optimizer refused (multi-block, effectful, or too big) — a call in a
  loop is normal code, so an advisory there needs the owner's call, not
  this item's. _Test:_ exp22 call OPT converges to 26 — the corpus half
  is the 523 sites above; exp22 lives in the external lab and needs a
  re-run (`HTP/run.sh`).
- **C15 — distributivity not applied.** ~~`a*k+b*k` stays two muls
  (exp23). Add factoring rewrites to the e-graph set, gated on overflow
  semantics.~~ **Done 2026-12-25: `factor_terms`, and the overflow gate
  the item asked for turns out to be unnecessary — but not in the
  e-graph, and the corpus never asks for it.**
  `add(mul(a,k), mul(b,k))` is `mul(add(a,b),k)` and the `sub` shape is
  `mul(sub(a,b),k)`. Wrapping `add`/`sub`/`mul` form a ring mod 2^width,
  so distribution is an identity at every width: unlike C11 (which needed
  the same argument for reassociation) and unlike a *narrowing* rewrite,
  there is no overflow contract to check — bit patterns match exactly.
  Two muls and an add become one mul and one add: the block shrinks by one
  binding and the machine does one multiply less.
  **Why it is not in the e-graph** (which is where the item put it): the
  stage's extraction only renames existing bindings among themselves
  (`eg_extract` walks classes with two or more *members* and points the
  later ones at the representative). It never re-associates a binding's
  own operator, and a derived node with no member in the block is
  invisible to it — so `mul(add(a,b),k)` could be *proved* equal to the
  three-binding form and would still never be materialised. The rewrite
  has to happen where the names are, so it sits in `clean_block` beside
  the constant ladder (`factor_terms`).
  The shape it accepts: `%s = add|sub %x, %y` where `%x` and `%y` are
  `mul` bindings earlier in the same block, of the add's width, sharing
  one multiplicand in any operand position on either side, each with
  exactly one use (this add) and none outside the block. The LATER of the
  two muls becomes the addend sum, not the earlier one: an addend of the
  earlier mul may only be defined between the two, so rewriting the
  earlier one could reference a value that does not dominate it yet.
  Chains collapse: `(a*k + b*k) + c*k` becomes `mul(add(add(a,b),c),k)`,
  five bindings to three.
  **Corpus result: zero.** Measured over the 662 emitted sources, A/B
  against `OptimizeBudget{.no_factor = true}`: 0 factorings, bindings
  100209 → 100209, muls 3263 → 3263. No source in the corpus multiplies
  one factor twice and adds the products; the shape comes from hand
  written code (the lab's exp23) and from any future emitter that
  strength-reduces index arithmetic that way. The pass is size-negative
  by construction and its meter cost is one charge per binding, so it
  stays on by default; the gate's movement stays at C14's 2813 and the
  unit fixtures below are what prove it fires.
  Gates: `AIR/tests/optimize.cpp` 599 programs / 132,308 observations →
  **604 / 132,646**, two new groups: four positive shapes (`+`, `-`,
  factor on either side, a literal factor at i8, the three-term chain)
  each checked for the mul count, the block's binding count, a stable
  print/re-read and 64 randomized full-range observations; and two
  refusals (a mul with a second reader, two different factors).
  `no_factor` is the causality control.
  _Test:_ exp23 distributed OPT mul 2→1 — the unit fixture is the same
  shape at 2 muls → 1; exp23 lives in the external lab and needs
  `HTP/run.sh` re-run.
- **C16 — do-while via phase flag, not rotation.** ~~`%ph: i1` header
  pays a branch per iteration to save one block (9 vs 7 blocks). Emit
  true rotation (entry → body → latch compare → body).~~ **Done
  2026-12-25: rotated in the AIR 4 emitter, and the phase bit is gone.**
  The old shape carried `%ph: i1` through the loop join and spent a branch
  per iteration asking "body or condition?", then another on the condition
  itself. The emitter (`emit_while` in `pfront/pear_ir/air4_emit.c3`) now
  puts the body in the head block and the condition in a **latch join**
  that carries the loop's values:

  ```
  join ^air4_loop_1(%x_1: i32) {
    join ^air4_latch_2(%x_2: i32) {
      let %air4_cond_1 = slt(0:i32, %x_2);
      if %air4_cond_1 { jump ^air4_loop_1(%x_2); }
      else { jump ^air4_j_0(%x_2); }
    }
    in { <body>; jump ^air4_latch_2(<current values>); }
  }
  in { jump ^air4_loop_1(%n); }
  ```

  `continue` jumps to the same latch (through the join-edge path, so it
  passes the current values), which is exactly what "phase 0" used to
  mean. Labels say `air4_latch_` so the emitted text is self-describing
  (`open_join_prefixed`, the same join with a say in its label).
  **Two things had to be right, and both were wrong first:**
  (1) AIR wants a *final command* in every block, so the condition cannot
  simply follow the body — a `join` declaration may not sit after a
  statement that already terminated (`P052: expected AIR final command`).
  The latch join *is* the head block's one command, and the body becomes
  its `in` block. (2) The latch must CARRY values: a condition that reads
  the head's parameters tests the value from *before* the body ran, which
  turned `do { x = x - 1 } while x > 0` into `while x > 0` over the old x
  — silently wrong, and the checker does not catch it. Routing the body
  through `open_join` gives the latch parameters and rebinds them for the
  condition, so the post-test reads the updated values.
  Measured: the corpus has **7** do-while sources (6 plus the new
  `tests/pfront/air4/do_while.pie` fixture). LAIR binding movement rises
  **2813 → 2816**, and the big pride example drops
  **1735 → 1659** optimized bindings (−76). AIR-stage counts after
  `optimize-air`: joins 2709 → 1511 (was 2700 → 1508) and transfers
  4057 → 3085 (was 4052 → 3087) — the latch is single-entry in every
  source that has no `continue`, so cut elimination folds it away and the
  rotated loop is the *only* thing left; `157_do_while_continue.pie` keeps
  its latch because `continue` is a second entry, and that is the one row
  whose join count rises (1 → 2), bought back by one fewer branch per
  iteration. `tests/opt/BASELINE.tsv` re-records exactly those 7 rows and
  the new fixture's row, nothing else.
  Gates: `AIR/tests/optimize.cpp` 604 programs / 132,646 observations →
  **608 / 132,686** with a C16 group that runs the pre- and post-change
  LAIR shapes of a plain loop, a `continue` loop and a `break` loop
  through the oracle (13 inputs each, both shapes agreeing), asserts the
  rotated shape has one branch and one block fewer, and pins the answers
  by hand (the body runs at least once; `continue` skips to the
  condition; `break` leaves with the right value).
  `tests/pfront/air4/run.sh` gains a `do_while` case that fails if the
  emitted AIR has no `air4_latch_` join, if anything jumps to it, if a
  join parameter is `i1`-typed again, or if `%ph` comes back; AIR source
  coverage 502 → 503/503. Roundtrip 761 pass / 35 fail (floor 709) and
  hardening 3/0 unchanged.
  _Test:_ exp24 while 26 vs dowhile 28 — the block and branch counts are
  now what the item asked for (one fewer of each per loop); the 26/28
  operation totals live in the external lab and need `HTP/run.sh`.

- **C17 — runtime-count loops get no unroll help.** Humans
  dual-accumulate stride-2 by hand (exp18 tuned: 53 OPT vs naive 26 —
  statically larger, dynamically half the dependency depth). Unroll-by-2/4
  with scalar tail in the LAIR optimizer, sequenced last and gated
  behind C12's cost report.
  _Census 2026-12-25:_ `tmp/c15/scan_loops.py` counts back edges in the
  optimized corpus — **2065 loops, mean body 3.36 bindings** (min 1, max
  259). That settled the shape of the item: duplicating a 3.4-binding
  body while removing one iteration of control makes the median loop
  **bigger**, and unrolling alone leaves the dependency chain exactly as
  long as the trip count. The thing that halves the chain is a SECOND
  accumulator, so C17 was implemented as that and not as a bare unroll
  (owner's call, 2026-12-25: "the real thing: dual-accumulate").
  **Built 2026-12-25: `split_reduction` (`AIR/src/optimize.cpp`).** A
  loop carried by exactly `(acc, i)` whose body folds one element into
  `acc` with a wrapping associative op (`add`/`mul`), steps `i` by one,
  reads `%acc` nowhere else, and runs no effect (only pure ops and loads)
  is split in two:
  `^H(%acc,%i)` becomes `^H(%acc,%i,%accB)`; the original body folds the
  even elements, its mid-loop test (`%i+1 < X`) either runs the second
  copy on `%i+1` — folding the odd elements into `%accB` — or leaves for
  `^H.combine(%acc,%accB,%i)`; the combine is the one place the chains
  meet (`add|mul`, then the edge the loop used to take). `%accB` starts
  at the fold's identity (0 for `add`, 1 for `mul`) on the preheader
  edge, and the loop's own test is untouched, so no counter value can
  wrap past the exit the loop used to take. Two rules earned their place
  during the work: the back-edge arguments are placed by the header's
  parameter index (a `mul` fixture with the accumulator in position 1
  caught the order bug), and the exit block, which the emitter often
  lets read `%acc` BY NAME instead of taking it as an edge argument, has
  its reads redirected to the combine — without that the loop returns
  one accumulator's half (`legacy/tests/air3/prog/fe04_join_binders.pie`
  was the case).
  Measured (oracle, same inputs before and after, identical results):
  `@sum` over 0..10 executes **113 blocks instead of 143**, `@guarded`
  (the corpus fixture above) over 0..8 **79 instead of 144**, and a `mul`
  reduction over 0..7 64 instead of 80. The loop now carries two
  folds, one fold per TWO elements per chain, which is the recurrence
  halving the item asked for.
  **Second size rule (2026-12-25): the step binding is reused, not
  duplicated.** The second element's index *is* the first element's step
  value, so when nothing but the back edge reads that value the pass
  renames the step in place (`%i.1 = add %i, 1` becomes the pair's second
  index) instead of emitting a binding beside it. When the body also
  folds the step (`s += i + 1` is one `add` doing both jobs) the rename
  would strand those reads, so there the index gets its own binding.
  **Third rule, the one that let it default on: the split spends only
  rows the module already saved.** The growth is not slack, it is the
  transform — a split loop runs the element work twice, so it costs its
  body's rows plus the mid-pair test plus the combine, and no tuning
  removes the second copy (`@sum_to`'s two-row body grows +4:
  `%air4_cond_0`, `%acc_2`, `%i_2` become `%air4_cond_0`, `%acc_2`,
  `%i_1.1` — the reused step — `%i_1.mid`, `%acc_1.b2`, `%i_1.2`,
  `%acc_1.sum`). Nor can the rows be found in those files: the ten that
  used to grow hold between them a handful of `slt` guards, not the +49 a
  full unroll wants. So the pass got a budget instead of an exemption.
  `optimize` now runs a module twice when the split is on — first exactly
  as it ran before C17 existed, then again with the split offered the
  result and allowed to spend, at most, the rows the first pass removed
  (`binding_rows(module)`, the gate's own column). A split that does not
  fit leaves its function rolled and its counters with it. The two passes
  are what make the budget honest: the splitter cannot spend rows that
  arrive later, and no module ends above its lowering. `split_growth` is
  the latency-bound profile and skips the accounting on purpose.
  **Measured 2026-12-25 with the split on by default (`make
  test-opt-gate`, baseline untouched):** 666 sources, **12 split loops in
  4 sources** — `178_sorting_algorithms` 39 → 37 rows, `195_matrix_ops`
  50 → 47, `ar01_repeat` 843 → 835, `examples/pride/template.pie`
  175 → 162 — **no source grows, no baseline row moves**, movement 2791
  bindings (2819 was the no-split reading: the 28 rows between them are
  what the twelve splits spent out of the pass's own savings), joins
  2709 → 1511, transfers 4057 → 3085, callis 72 → 56, traps 831 → 692,
  mergeable 93 → 0. The shadow of that budget is reach: most loops in the
  corpus live in files with nothing to spare, so 654 of 666 sources keep
  their rolled loop. The latency-bound profile (`split_growth`, off by
  default) is the rest of the story and the reason the transform exists:
  with it on, 10 of 666 sources grow by +49 bindings in total
  (`195_matrix_ops` 50 → 63, `rd01_reduction_split` 23 → 29,
  `117_alloc_array` 7 → 12, `162_pointer_ops` 15 → 19, `96_while_loop`
  3 → 7, `210_perform_coerce` 7 → 11, `fe04_join_binders` 20 → 24,
  `18_flow` 6 → 10, `c04_while` 10 → 13, `149_alloc_patterns` 23 → 25),
  and `@sum` over 0..10 executes **113 blocks instead of 143**,
  `@guarded` over 0..8 **79 instead of 144**, a `mul` reduction over 0..7
  64 instead of 80 — same answers at every trip count. That is the
  owner's trade, and it stays a switch: nothing grows unless the caller
  says the loop is latency-bound.
  Tests in `AIR/tests/optimize.cpp` cover both settings: one case proves
  a bare-loop module stays rolled under the default budget (nothing
  saved, nothing to spend), one proves a module that did save rows gets
  its loop split and does not end above its lowering, and the shape cases
  ask for `split_growth` — two folds, one combine block, oracle equality
  over trip counts 0…40, a `mul` identity, idempotence, and four controls
  that must NOT split (an effect in the body, `%acc` read twice, a stride
  of two, and the by-name exit, which must split *and* return the whole
  sum). _Whoever turns on `split_growth` as the default:_ the C4 case
  asserts `count_arity(f, "addr", 3) == 1` for a loop that indexes an
  array, and the growth profile legitimately duplicates that `addr`; that
  assertion has to become "one per element copy" first.

## Sequencing (from the lab)

1. **Now, pre-backend, cheap:** ~~C5~~ (done), ~~C12~~ (done),
   ~~C8 decision~~ (done 2026-12-25: ptr+extent, elide read-only
   copies), ~~C1~~ done, ~~C3~~ done, ~~C4~~ done, ~~C13~~ done
   (`select` in both surfaces; the conversion is opt-in), ~~C14~~ done
   (`inline_calls`), ~~C15~~ done (`factor_terms`), ~~C16~~ done
   (rotated do-while, no phase bit).
2. **With backend bring-up:** C2 (emitter-side bounds elision while
   facts are in hand), C7 (or backend `divrem`).
3. **Optimizer maturity:** ~~C10~~, ~~C11~~, ~~C6~~, ~~C4~~ and ~~C14~~
   done 2026-12-25 — each validated by its HTP pair converging, and the
   last three by corpus movement (2301 → 2813 after C14; the reading
   before the metrics fix was 6847). What is left without a backend:
   ~~C17~~ done 2026-12-25 (`split_reduction`, two accumulators over an
   unrolled pair; on by default under a size budget — it spends only the
   rows the module's own passes saved, so no source outgrows its lowering,
   and `split_growth` is the latency-bound profile for callers who want
   the full trade). ~~C9~~ done
   2026-12-25 (emitter-side dispatch search; it held the 815-source
   corpus, the conformance cases and the AIR 4 slice — shape and value —
   while it moved).

## What is already good (don't break it)

- Pure-arithmetic CSE (exp10), constant folding, static bounds discharge
  (literal-index traps 16→0).
- The emitter+verifier contract: every HTP file verified at every stage.
  When adding kernel ops (C1/C3/C4): verifier rule + optimizer fold +
  spec line + HTP fixture in the same commit.
- Determinism: `air4 optimize` is byte-identical across runs.

## Measurement infrastructure

- **Execution gate (in-repo):** `AIR/tests/optimize.cpp` — independent
  oracle, now live; the C0 regression runs both sides. `make -C AIR test`.
- **Shape gate (in-repo):** `tests/opt/gate.py` + `tests/opt/BASELINE.tsv`
  — corpus binding/air-stage counts; catches disabled passes, not wrong
  answers (movement 2816 after C16, 2813 after C14, 2301 after the C13
  metrics fix).
- **Lab (external):** `HTP/run.sh` regenerates every experiment against a
  Pridec checkout; `HTP/models.py` proves each naive≡tuned source pair.
  Re-run after any optimizer change: `PRIDEC_DIR=/path/to/Pridec ./run.sh`.
