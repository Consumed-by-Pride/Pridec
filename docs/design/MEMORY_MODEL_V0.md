# MEMORY_MODEL_V0 — a novel data layout & memory model for Pride

Status: **V0 skeleton + P1 measured** (design frozen 2026-12-16; P1/B2 measured
2026-12-17 on this box — see §4). Goal: a memory model that reaches
**≥1.25× geometric mean vs hand-tuned ("expert") C++** on the 16-benchmark suite,
on one machine, with held-outs — and then beats Goose by flipping its remaining
loss classes.

---

## 0. Calibration — what 1.25× means

| comparison (Goose's own suite, their machine) | geomean, large |
|---|---|
| Goose vs idiomatic C++ | 3.51× / 3.54× |
| **Goose vs expert (hand-tuned) C++** | **1.24× / 1.26×** |
| Goose vs best safe Rust | 1.13× / 1.19× |

So "1.25× faster than hand-tuned C++" **is Goose's own bar**. The target has two rungs:

1. **Reach the bar** with a novel model: ≥1.25× geomean vs expert C++, measured
   same-machine in *our* harness (their numbers are cross-machine; do not stack).
2. **Beat Goose** by flipping the classes where expert C++ still matches or beats it:

| loss class (Goose vs expert, large) | benchmark | why expert C++ holds |
|---|---|---|
| 0.91× (clang) / 1.07× (v145) | `calc` | interpreter: instruction throughput |
| 0.88× (v145) / 1.09× (clang) | `lru` | hash + pointer-chase: index structure |
| 1.00–1.07× | `particles` | physics loop: SIMD |
| 1.01–1.09× | `respond` | small-alloc churn |

Everything else (records, sexp, bintrees, strlist, tree, graph, words…) is a win
to **protect** — mostly won by compaction (inline nested data, variable-size
enums, stable refs, no allocator). A model that only copies Goose's rules tops
out near 1.24×. Passing 1.25× requires mechanisms expert C++ cannot hand-tune.

**Lesson from the failed round-2 search:** evolutionary search without a frozen
fitness function, held-outs, and a generation budget spirals (the agent optimizes
proxy noise). Therefore: **design first; search later, only as a bounded knob
tuner inside a fixed design space.**

---

## 1. Pillars

### P1 · Substrate: data stacks + nursery/huge-tier page policy — ADOPT

Goose's discipline, adopted wholesale as the floor:

- N compiler-assigned data stacks (address-space reservations, bump pointers);
  scope exit restores the watermark (one store).
- At most one growable value per stack, always on top → growth never moves
  memory → **stable references into growing arrays**.
- Nested data stored **inline, no pointers inside records**; strings are byte
  arrays; enums in fixed or variable mode chosen at point of use.
- In-place construction guarantee (values built at final destination through any
  depth of calls).
- **B2 page policy (round-1 discovery; v1 default N = 2 MB):** each region
  2 MB-aligned; first 2 MB on 4 KB pages (stock's own nursery); above that,
  huge pages. Rationale (measured): a huge page costs ~0.3 ms whether 4 KB or
  2 MB of it is used → break-even ~1 MB → *a stack only pays for huge pages
  once it has proved it is big.* Their box, round 3 (11 interleaved rounds):
  large 1.071× vs stock (CI 1.058–1.088), RSS 1.015×. This box: §4 —
  medium 1.304× / large 1.390× vs fastest C++. Nursery N swept here too:
  2 MB > 8 MB > 32/64 MB > huge-tier-off. **Adopt the patch; stop searching
  it.**

Novelty vs Goose: none — this pillar exists to *protect* the compaction wins.
Target benchmarks: push, strlist, words, sum (allocation/TLB-bound).

### P2 · Proof-carrying layout — REPRESENTATIONS EXPERTS DON'T DARE

Expert C++ avoids packed layouts, narrow links, and elided checks because doing
it by hand is unsafe. Pride's theory layer makes those choices **safe by proof**:

- **Row types** → byte-exact field offsets as compile-time literals
  (`THEORY_FEATURES.md` §11.9 already designs this: per-shape monomorphization,
  literal offset loads, zero vtables).
- **absint / refinement** → bounds checks discharged statically where possible;
  check-freedom becomes the *default*, not an annotation (their
  `checkfree fn bfs` had to be hand-declared; we prove it).
- **linearity (`theory_linearity`: LIVE→FREED/ESCAPED)** → aliasing and
  single-free proven, so the model may choose aliasing representations that
  hand-tuning avoids.

Consequence: the model may pick packed structs, 1/2/4-byte relative links
(position-independent, serializable), and aggressive field packing **because
every aggressive choice carries a certificate**.

Novelty vs Goose: Goose has fixed layout *rules*; we have *synthesized + proven*
layout choices. Novelty vs C++: proofs, not `unsafe`.
Target benchmarks: records, sexp, strlist, tree (protect + extend compaction).

### P3 · Whole-program layout synthesis — GLOBAL > LOCAL TUNING

Hand-tuned C++ tunes one structure at a time. The compiler sees the whole
static access graph and synthesizes, globally:

- field order (hot fields forward, per traversal),
- AoS↔SoA partitions (per loop nest),
- link widths (8B pointer → proven 4B/2B relative where the extent allows),
- index structures (open addressing synthesized from probe patterns).

Local optima < global optimum. This is the mechanism aimed at **`lru`** (index
structure), `graph`, `words`.

Novelty: neither Goose (fixed rules) nor hand-tuning (per-site) does global
synthesis. Risk: the synthesis itself must be cheap (compile-time budget) and
its output must be re-provable (P2 certificates over synthesized layouts).

### P4 · Derived batch operations — FLIP THE COMPUTE CLASS

`calc` and `particles` are not won by representation — they are won by
instructions. The model makes bulk operations first-class:

- collections expose `map` / `scan` / `reduce` / `zip` as model operations;
- lowered from P2's row layout into **unit-stride, no-alias loops** that gcc
  auto-vectorizes (intrinsics only when a proof licenses them);
- the layout proof *is* the vectorization proof (contiguity + no-alias by
  construction).

Hand-tuned C++ gets SIMD only when a human writes it. This pillar is the only
one that can flip `calc` (interpreter dispatch → batched dispatch) and
`particles` (structure-of-arrays derived, not hand-written).

### P5 · Staged zero-copy I/O — A CLASS NEITHER COMPETITOR HAS

Serializers/deserializers derived at compile time (Pride's `~Tree`/`~Data`
staging), with hostile-input verification folded into the construction pass:

- vs Goose `from_bytes`: runtime verification pass → static/merged verification;
- vs C++: manual parsing → derived code.

New benchmark class (load/parse/serialize round-trips). First place the model
shows as *more than* a tie on Goose's own turf.

---

## 2. Process

| step | what | gate |
|---|---|---|
| 1 | This document (design freeze) | pillars each name a target loss class |
| 2 | Harness: port round-1 `lab/` (Apache-2.0, attribution) + expert-C++ baseline rows + **held-out set** | stock-Goose-vs-expert table reproduced **on this machine** |
| 3 | P1 runtime in C (data stacks + B2 nursery, ~few hundred lines) | B2 wins reproduced within CI on this machine |
| 4 | P2–P5 one at a time as harness variants; **ablation each** | per-pillar delta vs P1, losses published |
| 5 | Search returns as **knob tuner only** (nursery size, packing, link widths) — frozen fitness, held-outs, generation budget | never designs again |

Hard rules (borrowed from the round-1 report's discipline):

- same machine for every row; never stack cross-machine ratios;
- interleaved rounds, bootstrap CIs, sign tests; a claim needs CI excluding 1.00;
- checksum-verified runs; losses published, never hidden;
- held-out kernels the tuner never sees, evaluated once at round end;
- one pillar per experiment — no compound mutations without ablation.

## 3. Open questions (for the owner)

1. **P4's vectorization floor:** gcc -O2 auto-vectorization is unreliable on
   complex loops — do we accept intrinsics-under-proof, or is -O3/-march native
   in-bounds for the harness?
2. **P3's compile-time budget:** global synthesis over the whole access graph —
   seconds are fine, minutes are not. What's the budget?
3. **P2's packed-layout risk:** unaligned access on some ISAs is a real cost —
   proofs make it *safe*, not always *fast*. Need a microbenchmark before
   committing to packing as default.
4. **Benchmark suite:** extend the 16 with serialization + held-out kernels, or
   keep the suite byte-identical to Goose's for comparability (and add a second
   suite)?

---


## 4. Measured: P1 floor (B2n2) on this machine — 2026-12-17

Harness: upstream `bench/run_bench.py` (Apache-2.0, `vendor/goose`), gcc 12.2.0
`-O2`, 2-vCPU KVM, THP `madvise`, `--no-jit`. Best of 5 (small/medium) or 3
(large) whole-process wall clocks after two discarded warm-ups, sequential
rows, checksums verified (`mismatch: {}`). Metric: per row, fastest C++ variant
÷ fastest Goose variant; geomean over the 16 rows. Patch:
`docs/design/b2n2_nursery2m.patch` — 2 MB-aligned regions, first 2 MB
`MADV_NOHUGEPAGE` (stock's own prefix), `MADV_HUGEPAGE` above; this is the
spec's v1 default `N = 2 MB`.

| size | stock vs fastest C++ | B2n2 run 1 | B2n2 run 2 | **B2n2 mean** |
|---|---|---|---|---|
| small | 1.307× | 1.184× | 1.202× | 1.193× |
| medium | 1.298× | 1.320× | 1.287× | **1.304×** |
| **large** | 1.222× | 1.402× | 1.378× | **1.390×** |

- **Target: medium 1.304× and large 1.390× sit inside the 1.3–1.5× band vs
  hand-tuned C++; small 1.193× does not** — small programs barely touch
  memory (round-1 measured small as a wash by design); the goal rows are the
  allocation-bound ones (`sum`, `push`, `words` …).
- B2n2 vs stock, same day: **large 1.14×**, medium 1.00×, small 0.91×.
- Cross-validation: stock-large 1.222× vs the published 1.24× on different
  hardware — the harness still reproduces their headline. Session drift on
  stock geomeans is ±0.05 (previous session: 1.251/1.189/1.245).
- Run-to-run: B2n2 geomeans stable to ±0.02–0.03 across two runs, but
  individual rows swing ±20–30% *in both directions* (Goose rows and C++
  rows alike) — per-row claims below are only rows consistent across both
  runs. A single run cannot settle a row.
- Large wins (B2n2 mean of 2): bintrees 2.15×, sum 2.05×, records 1.94×,
  interp 1.84×, words 1.75×, sexp 1.61×, push 1.57×, lru 1.39×. Only
  large row below 1.00×: strlist 0.80× — and stock is 0.68× there, so the
  policy *helps* that row without flipping it. Medium sub-1 rows: scene
  0.88× (stock 0.98×), particles 0.96× (stock 1.21×), strlist 0.96×.
- **Nursery sweep, this box (focused 7 rows, medium+large):** N = 2 MB
  beats N = 8 MB (focused geomean medium 1.257 vs 1.140, large 1.268 vs
  1.216) and removes the 8 MB config's medium regressions — particles
  0.81→1.33, scene 0.86→1.13. Huge-tier-off, 32 MB and 64 MB nurseries
  were all worse. Same verdict as the spec's 11-round sweep: **N = 2 MB is
  the speed default.**
- Their round-3 spec (different box, 11 interleaved rounds): B2n2 1.071×
  vs stock at large (CI 1.058–1.088, 13/16 rows), RSS 1.015×. TRS v2
  (recycling) = B2 speed parity + memory return; nothing measured beats
  B2 on speed; kernel-time ceiling over B2 = 1.044×.
- Honest gap vs their report: their 7-round run had B2 small at parity
  (1.002×); this box measures B2n2 small at 0.91× vs stock (goose-side
  ~6%, the rest cpp-side noise ~3%) — plausibly small stacks crossing the
  2 MB huge-page threshold; unconfirmed, and small is not the target
  size.
- Artifacts: `docs/design/measurements/{stock,b2n2_run1,b2n2_run2}_results.json`,
  `docs/design/b2n2_nursery2m.patch`,
  `vendor/goose/bench/compare_variants.py` (statefiles live under the
  gitignored `vendor/`).

Remaining from the process table: held-out set (step 2 incomplete without
it), then P2–P5 pillars, then bounded knob-tuning.
