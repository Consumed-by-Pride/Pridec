# Pride — roadmap

**This document is the handoff.** If you are a fresh instance with no context,
read §1–§4 before touching code. Every number here was measured, not estimated.
Every number has the command that produces it.

> **Status (2026-12-26).** The phase plan below is the long view and still
> governs priority. Its numbers are from `54f179b` (2026-12-13) and have moved:
> the optimizer is no longer two passes (the corpus gate reports movement 2791
> bindings over 666 sources), the front end holds 506/506 lowering coverage and
> 262/262 conformance, and the AIR 4 interpreter can compute values. The
> near-term, gate-checked plan is `docs/dev/ALPHA_ROADMAP.md`.

Last measured: `54f179b`, 2026-12-13.

---

## 1. The goal

Pride is a systems language. The target:

- **Runtime speed: at or above Rust.** The lever is not the frontend — it is
  monomorphization, the AIR optimizer, and codegen.
- **Compile speed: far faster than Rust** for ordinary `.pie` source. Slowdowns
  from IRDL / PGN metaprogramming are acceptable and expected — that is the
  programmer choosing to do more work.
- **The programmer is treated as competent.** Errors are precise and
  convoluted, not hand-holding. Rust's ~700 `E0xxx` codes is the right shape;
  Pride currently emits **142** distinct codes. Exit code 1 means warnings.
- **Nothing is hidden.** Every layer — AST, types, AIR, optimization passes —
  is inspectable and overridable from the language.
- **C++ with functional flavor, extreme metaprogramming, few restrictions.**

The frontend is everything that emits AIR: `pfront/*.c3` and
`pfront/pear_ir/*.c3`. The backend consumes `.air`. That boundary is settled.

---

## 2. Invariants — read these before writing any code

These exist because the project drifted badly once. Each one is a rule that a
previous failure earned.

1. **No padding, no stubs.** A line of code must back a capability with a probe
   and a gate run. The 2026-11-27 reality audit found stubs and shamed them;
   they were deleted. Do not reintroduce them.
2. **Every campaign row lands with its gates green.** Never a commit that
   trades a gate for LoC. Baselines live in `tests/baselines.tsv`.
3. **A theory pass that nothing consumes is decoration.** If a module cannot
   influence a decision the compiler makes, it does not count toward
   capability — only toward line count. Prefer wiring to writing (§5 Phase 2).
4. **Refusals must be honest.** A construct the lowerer cannot model must
   refuse loudly, never lower silently to something wrong. `air_low` already
   does this; keep it.
5. **Do not grow Stage A by widening the grammar.** Grammar growth is a design
   decision for the owner. Stage A grows through recovery, diagnostics,
   attributes and pretty-printing (§5 Phase 0).
6. **The document must stay true.** If you change behaviour, change this file
   or the doc that describes it, in the same commit.

---

## 2a. The goal this plan serves

Quoted from `VISION.md`, because every phase budget below is justified by it and
a plan without the goal is just numbers:

> **"The genuinely most complex language of all time which works better than any
> other language if you could use it"**

Three clauses, all binding: *expressive reach* (the theory), *demonstrably
better* (the optimiser and the backend), *if you could use it* (the precondition
that is currently unmet). When a phase choice is ambiguous, clause three decides —
see `docs/dev/WHERE_PRIDE_IS.md` for the measurement that makes it binding.

## 3. Baseline — measured, not remembered

| Metric | Value | Command |
|---|---:|---|
| Frontend `.c3` lines | **117,145** | `find pfront -name '*.c3' \| xargs wc -l \| tail -1` |
| Modules | 119 | `ls pfront/*.c3 pfront/pear_ir/*.c3 \| wc -l` |
| Theory layer | **46,594** (39.8%) | `find pfront -name 'theory_*.c3' \| xargs wc -l \| tail -1` |
| AIR / pear_ir | **17,238** | `find pfront/pear_ir -name '*.c3' \| xargs wc -l \| tail -1` |
| Stage A (lex+parse+resolve+fmt+ext) | **17,340** | `wc -l pfront/pfront_{lex,parse,resolve,fmt,ext}.c3` |
| Optimizer passes (AIR-level) | **9,063** | see §4 |
| Type layer (`types`+`obligation`+`query`+`trail`+`diff`+`gate`) | **5,028** | `cat pfront/pfront_{types,obligation,typequery,typetrail,typediff}.c3 pfront/theory_gate.c3 \| wc -l` |
| Const eval (`pfront_constfold.c3`) | **909** | `wc -l pfront/pfront_constfold.c3` |
| AST pretty-printer (`pfront_dump.c3`) | **3,640** | `wc -l pfront/pfront_dump.c3` |
| Distinct diagnostic codes | **155** | `grep -rhoE "PH_[A-Z]+, *[0-9]{3,5}" pfront/*.c3 \| grep -oE "[0-9]{3,5}" \| sort -u \| wc -l` |
| Self-compile time | **2.3 s** | timed `c3c` build of all 119 modules |

**Gates (all green at baseline):**

```
pfront 346/0 · conformance 291/0 (29 advisory) · stdlib 261/261 @ 524
fmt 713/0 · roundtrip 857+/857 (floor 857) · exec 96/0 · contracts 12/0
grown 58/58 · abi-gate/opt-gate PASS · AIR4 839+/839 · subtype-tt-kinds 33/0
```

Corpus sanity: **857 of 998** sources under `tests/ legacy/ examples/ stdlib/`
compile with 0 errors (the round-trip gate's valid set). The 141 that do not
are almost entirely intentional negative fixtures and files the theory gate
refuses on purpose. Do not "fix" them without checking `EXPECT_*` lines first.

---

## 4. The diagnosis — why it got messy

**Five incompatible notions of "what a program is" coexist:**

1. **PNode** — the untyped AST. This is what actually gets compiled.
2. **AIR 1.0** — the λ̄μμ̃ vision (`docs/specs/AIR-1.0-vision.md`, deleted
   2026-12-11). Aspirational; recoverable via
   `git show dc3b8ad^:docs/specs/AIR-1.0-vision.md`.
3. **AIR 3.1** — the implemented text format (`docs/specs/AIR.md`). This is a
   **serialization boundary**, not an analysis site.
4. **The theory layer** — 46 modules, **46,629 lines**, modelling types,
   records, effects, linearity, subtyping, session types, modal TT, SSA, … in
   47 separate worlds.
5. **`legacy/pride1`** — the previous compiler, 47,187 lines — deleted at the owner's request (git history only).

Rust has one chain — `source → HIR → MIR → codegen` — and every line serves it.
That is why 450k lines there are not messy.

**The structural bug:** the theory layer operates on the *untyped* PNode and is
**entirely advisory**. From `pfront/README.md`: *"no theory pass rejects a
program. They report."* And measured:

Measured from real `import` statements, the theory layer is a **genuine
dependency lattice**, not a flat list:

- `theory_term` is imported by ~32 modules — its `Term` type is shared.
- `theory_bidi` builds on `theory_cmtt` + `theory_modal`;
  `theory_eclass` on `theory_egraph`; `theory_irdlssa` on `theory_irdl`;
  `theory_cmtt_meta` on `theory_cmtt` + `theory_setops` + `theory_hered`.
- `theory_check.c3` imports ~45 of them and sequences the pipeline.

So **the theory layer does compose with itself.** That is real structure and it
should not be thrown away.

**The actual gap is narrower and sharper:** the lattice never touches the
*compiler's* decisions. `theory_check` runs after resolution, reads PNode,
collects verdicts into diagnostics, and nothing feeds back into typing or
lowering. `theory_subtype_engine.c3` computes real DNF emptiness and the answer
becomes a diagnostic string.

So the typing stayed *advisory* relative to compilation — not because the
theory modules cannot talk to each other, but because the seam to the compiler
does not exist. That is a much smaller missing piece than a rewrite, and it is
why Phase 2 is mostly *plumbing* rather than new theory.

**Against Rust's stage table:**

| Stage | Rust | Pride | Ratio |
|---|---:|---:|---:|
| Stage A — lex/parse/expand | 116,838 | 17,602 | 15% |
| MIR build (source → IR emit) | 21,572 | **22,183** | **103%** |
| Type checking + inference | ~113,000 | 6,625 | 6% |
| MIR optimization passes | 33,932 | 9,063 | 27% |
| Const eval | 21,007 | 983 | 5% |
| Trait selection / solver | 66,000 | 0 consumable | — |

**AIR emission is already at parity with rustc.** That is not the problem and
should not be rewritten. The hole is Stage B, and within Stage B it is
concentrated almost entirely in one place:

> **`pfront_types.c3` is 1,153 lines.** In rustc the equivalent data structure
> (`rustc_type_ir`) anchors ~138,000 lines of typeck, trait selection,
> inference and the solver.

You cannot build 300k lines of Stage B on a 1.1k-line type module. That is the
whole of it.

---

## 5. The plan

Order matters. Doing these out of order produces 190k lines with 80k orphaned.

### Phase 0 — Benchmark harness (~500 lines) — **DEFERRED BY OWNER**

> **Owner decision (2026-12-13): Phase 0 starts only after Stage A (Phase 3) is
> complete.** Do not start it early. It remains the first thing after Stage A.
> The reasoning below still stands; it is a sequencing decision, not a reversal.

`docs/pfront/REPORT.md` says *"Performance is unknown. No benchmarks have been
run."* — so there is no measured target while Stage A is being finished.

- Wall-clock benchmark harness over the corpus (compile time per source).
- Steady-state runtime benchmarks: `examples/tokei` is the natural candidate
  (a real multi-module program, already in tree).
- Record in a tracked file so trends are visible across commits.

**Exit:** a committed table of numbers. No optimization work before this
exists.

### Phase 1 — `pfront_types` becomes a real type IR (~5–7k) — **IN PROGRESS**

The keystone. Nothing else in Stage B works without it.

- Interned types with canonical forms. **Already present** (`TypeTable.interm`,
  hash-consed; that part of the phase was smaller than budgeted).
- Inference variables on a proper union-find in the compiler's path.
  **Already present** — `TypeTable.find` has path compression and level-based
  generalisation. `theory_subtype_engine.c3`'s copy is still parallel; folding it
  in is Phase 2's job, not this one.
- An `Obligation` type: something the checker can be *asked* and can *answer*.
  **LANDED** — `pfront_obligation.c3`, 1,275 lines.
- A query/caching layer so checking is incremental. **LANDED** —
  `pfront_typequery.c3`, 420 lines.

**Exit:** an obligation can be created, deferred, and solved; `pfront_check`
and `pfront_infer` are its only clients; existing gates stay green.
**Met** — `pfront_infer` routes through it; gates green.

**Landed beyond the bullets, because the bullets were not sufficient:**

`pfront_typetrail.c3` (290 lines) — an undo log. Unification was destructive and
irreversible, and a FAILED unification can still bind variables before reaching
the element that disagrees: unifying `(*T, bool)` against `(*i64, u8)` binds
`T := i64` and *then* fails, leaving the table holding a binding from a reported
failure. Every union-find `link` write now goes through one function (there were
five separate assignments), path compression included — a rollback that skips it
leaves the table's answers depending on the order of previous queries, which is a
nondeterministic compiler.

`pfront_typediff.c3` (355 lines) — locates WHERE two types diverge, as a path
("element 1 > pointee"), composed with the obligation's reason rather than
competing with it.

**Measured, not assumed:** `stdlib/hash.pie` reports 687 query entries and a 63%
hit rate (1,170 annotation mappings that no longer re-walk the type structure),
and a harness proved that a failed obligation leaves a variable free afterwards
while a successful one commits.

**What is deliberately absent:** parallelism, cross-file incrementality, a
dependency graph between queries, and a real scheduler. rustc_query_system has
all four and each is worth building only once the layer below is known correct.
The exit criterion is obligations created, deferred and solved — not a
scheduler. Building the scheduler first would be guessing at the shape of a
workload nobody has measured.

**Do not:** make this a rewrite of `pfront_types`. Extend it. Its 1,153 lines
are the correct starting shape.

### Phase 2 — make the theory layer consumable (~10–15k) — **the payoff phase**

This is where 45,872 existing lines start earning.

Wire each theory module to a real consumer. Each seam is 1–3k and converts
5–10k of dead theory into load-bearing analysis:

| Theory module | Becomes the consumer for |
|---|---|
| `theory_subtype_engine` | the `Obligation` solver that typeck calls |
| `theory_records` | field access and struct-literal checking |
| `theory_linearity` | ownership of `alloc` only (double free, use after free, leak). **No borrow or escape checker**: withdrawn, see THEORY.md §7 |
| `theory_effects` | handler coverage and monomorphisation. Effect rows: `theory_rowinfer` |
| `theory_rowinfer` | row inference driven by the type IR |
| `theory_stratified` | positivity/termination that rejects a bad definition |

**Entry criterion:** Phase 1 landed. Note the lattice already composes
internally (§4) — the work here is the *seam to the compiler*, which is why it
is plumbing-heavy and could come in under budget. **This phase is not
optional** — if the theory layer must stay advisory, Phases 1 and 2 evaporate
and the plan tops out near 170k. Owner decision required; see §7.

**Exit:** at least three theory modules can *reject* a program (exit code 2,
not a note), and each has a `tests/pfront` fixture that proves it.

**Exit criterion: MET (2026-12-10).** Four modules refuse, one fixture each:

| Module | Code | Fixture | Mechanism |
|---|---|---|---|
| `theory_linearity` | E4160/61/66 | `87_ownership.pie`, `98_ownership_gate.pie` | promoted by `theory_gate` |
| `theory_symexe` | E4055/57 | `82_symexe_paths.pie`, `40_interval_divzero.pie`, `98_ownership_gate.pie` | promoted by `theory_gate` |
| `theory_mu` | E4250 | `95_mu.pie`, `98_ownership_gate.pie` | promoted by `theory_gate` |
| `theory_stratified` | E4240 | `94_strata.pie` (+ fuzz corpus) | emits `SEV_ERROR` directly |

Two mechanisms, one contract: `theory_gate` promotes what two analyses proved by
moving warning→error in the finished bag, and `theory_stratified` raises its own
error. Both end at exit 2, and neither bypasses the harness rule that `errors`
equals the number of `error[` lines. Any further module may join either class;
what must not happen is a fourth mechanism.

**Status (updated 2026-12-31): COMPLETE. Exit criterion met; every seam
landed; the three open items are closed (two of them by the TypeTable
programme, one by this seam).**

| Seam | State |
|---|---|
| `theory_subtype_engine` → solver | landed (bridge); intersection and negation types in the surface syntax (E3111) |
| `theory_linearity` + `theory_symexe` → gate | landed (E4160/61/66, E4055/57) |
| `theory_mu` → gate | landed (E4250) |
| `theory_stratified` | landed (E4243 rejects non-regular recursion) |
| `theory_rowinfer` → E3290 | landed, default build; the duplicate in `theory_effects` retired (`faf7153`); **driven by the type IR** — the signature check and the call-site latent reads take the interned `EffRow` (fixture `163` pins the open tail, named and anonymous); the syntax walk is the fallback for a declaration the inferencer never typed |
| `theory_records` → field and literal checks | field and literal checks landed in the inferencer (E3104, E3100), per the §7 design decision; `theory_records` still runs for record relations and formulas (E4274) |
| `at Stage` surface | landed: `quote[Γ] e at Stage L` parses (`58e4cea`); `box` is not a form |

The three items that were still open are closed:

1. **Row inference is driven by the type IR.** `theory_rowinfer` reads the
   interned `EffRow` through the declaration's cached type: the signature
   check (`declared_row`) and the call-site latent read (`latent_row`) take
   the labels and the open flag the inferencer interned during its first
   pass, and `eff > 0` distinguishes "written" (including the explicit empty
   `! []`) from "no row written". The syntax walk survives only as the
   fallback for a declaration the inferencer never typed, and the theory
   report counts which source served each read (`row sources : N reads from
   the type IR, M from syntax`) — on the row fixtures it is `M = 0`. Closing
   this surfaced one faithfulness hole in the IR: a bare `..` tail sets the
   row node's flag without adding a tail element, so `row_of_node` read only
   the element and interned `! [IO, ..]` as a CLOSED row. The flag is now the
   authority; fixture `163` pins named and anonymous tails, and
   `row_ir_seam` pins that 105 and 163 are IR-served with the fallback idle.
2. **`pfront_check.c3` as an obligation client: decided and closed.** Field
   misses are answered through the solver (`OB_FIELD`, `1c046d3`). The checker's
   declaration checks (duplicate names, enum payload width, duplicate
   discriminants) stay direct: they are structural rules, not type relations
   (THEORY.md §7). The field-miss fallbacks that duplicated the inferencer are
   removed, and E3353 now means only the enum payload rule.
3. **The two-store problem: resolved by deletion.** The staged TypeTable plan
   (the decision below) ran its course — the procedure decides directly over
   `TypeTable` nodes, and Stage 5 deleted `TypeStore`, the engine, the bridge,
   and `theory_subtype_full` (3,320 lines). There is one store, one oracle,
   and nothing left to fold.

Landed since the audit: module-qualified calls (`mod::f(x)`, `Program.f(x)`)
are argument-checked, and a C-style variadic declaration accepts any count at
or above its fixed parameters (`da25555`). A structural-row field miss is one
decision, recorded by the inferencer and answered by the checker with E3705
(`1c046d3`).

Item 1 progress: the effect row is part of a function type's identity in
the `TypeTable` (slice 1), and a function value that performs effects its
expected row omits is E3293 (slice 2; warning by default, error under
`--refuse`). Slice 3 reads a callee's inferred row (`TY_FN.eff`) in the row checker, so a call
through an unannotated local is found (E3290 / W3290). The clause-body `let`
gap found in slice 2 is closed: such a `let` is type-checked (fixture 161).
Declaration typing now carries a parameter-list function's row to its type, and
`() -> R` has zero parameters. Next: Phase 2 item 3's "parallel union-find" premise does
not match the code. `theory_subtype_engine.c3` and `theory_setops.c3` have no
union-find; their "union" is set union over `TypeStore` nodes. The only
union-find is `TypeTable`'s variable links. The remaining question is whether
the engine should work on `TypeTable` nodes directly (a design change, not a
fold), so this item needs a decision before code.

Decision (user, 2026-12-31): the subtype engine decides directly over
`TypeTable` nodes, and `TypeStore` is retired. Scope, measured: `TypeStore` is
used by ten files (about 4,000 lines of engine, mu, record, and bidi code, with
`theory_subtype.c3` and `theory_subtype_full.c3` at 1,600 and 1,000 lines).
`TypeTable` already has the set kinds (`TY_TOP`, `TY_UNION`, `TY_INTERSECT`,
`TY_NEGATION`). It lacks `ST_MU`, `ST_OPTION`, and a structural record kind.
Staged plan, each stage verified against the current engine by differential
testing before `TypeStore` is removed: (1) a decision procedure over `TypeTable`
for the core fragment (bottom, top, union, intersection, negation, primitives,
named, tuple, function, array), cross-checked on every query the bridge already
answers; (2) add record, option, and mu kinds to `TypeTable`; (3) move the
remaining engine modules; (4) delete `TypeStore` and the bridge translation.

*Stage 1 status (2027-01-01).* `pfront/theory_subtype_tt.c3` decides the core
fragment over `TypeTable` nodes (`tt_subtype`: bottom, top, union, intersection,
negation, primitives, closed rows). Two oracles check it:

- The engine, through `SubtypeBridge.ask`, on every query both translations
  accept. The engine's answer is still the one used.
- The flat relation (`TypeTable.subtype`), which the solver consults for every
  shaped type, on every query. It covers tuples, functions, and arrays, which the
  bridge refuses to translate.

`make test-subtype-tt` (`tests/subtype_tt/run.sh`) compiled a stride-5 sample of
every ordered pair of set-type expressions over the primitive and closed-record
pool with `--subtype-tt-diff`. It failed on any disagreement, and when either
oracle saw no comparisons. Measured at the time: 741 engine comparisons and
2,580 flat comparisons, 0 disagreements. The full stride-1 set (4,070 engine
comparisons) agreed before the flat leg was added. The gate retired with Stage
5: both of its oracles were the deleted bridge and engine; its flat-relation
leg survives as a core leg of `tests/harness/subtype_tt_kinds.c3` (4,111 flat
comparisons per run, over a pool that also carries options, records, and μ).

The flat leg found real gaps in the flat relation, now fixed in
`pfront_types.c3`: distinct integer widths and signedness were not disjoint
(`i64 ∩ u64` was not empty); a negation on the left was refused (`¬u64 ≤
¬(i64 ∩ u64)`); an intersection holding `A` and `¬A` was not empty; and a union on
the right was tested only member by member. Each rule is a Boolean-algebra
identity. The flat relation still disagrees on four corpus queries (fixtures
146, 147, 152, 155): distinct structural declarations that the bridge accepts by
row reasoning, which the flat relation does not do. Those are not new.

Shapes are covered too. Tuples, arrays, slices, functions, references, pointers,
and nominal types are a shape family in the procedure. A shape literal is empty
only through a proof: a positive shape inside a negative one (flat `P ≤ N`). The
procedure never answers "no" on a shape, because it builds no witness for one, so
those queries come out unknown rather than wrong. The shape pool
(`gen.py 5 shape`, 6,076 flat comparisons) agrees wherever it decides; 134 of them
decide. Stage 1 counts as covered only for that proof-only shape behaviour.

The shape pool also found that `[i64; 2] ∩ ¬[i64]` was not empty in the flat
relation (an array is a slice), now fixed by `TypeTable.contradicts`, which
generalizes the complement test to containment.

Scale, found on the way: the identifier table had 16384 buckets for up to 65536
names. Past 16384 names a lookup returned 0 silently, so a large file lost its
prelude import and reported E3001 at 0:0. The table is now 131072 buckets, and a
probe that finds no empty bucket sets `g_intern_overflow`. The type table
and the obligation set also drop checks silently when full; a crash on a full
obligation set (indexing with `OB_NO_ID`) is fixed. All three are reported as
E3800, and `tests/pfront/scale.sh` (17,000 names) guards the name table. A
diagnostic beyond the 4,096-item buffer is counted but not printed; the exit code
still shows it.

*Stage 2 status (2027-01-01).* Record, option, and mu kinds are now first-class
`TypeTable` nodes, and the decision procedure decides over them:

- `pfront/pfront_types.c3` gains `TY_OPTION` (payload in `args[0]`), `TY_MU`
  (body in `args[0]`, bind depth in `length`), and `TY_RECORD` (fields stored
  as sorted `(label, type)` pairs in `args`, so the existing hash-cons covers
  them with no hash changes). Builders `mk_option`/`mk_mu`/`mk_record` mirror
  the engine's `TypeStore` builders; `mk_record` sorts by label and keeps the
  first type written for a duplicate label, so field order is canonical. The
  flat relation gains matching `TY_OPTION`/`TY_RECORD` cases and the
  disjointness rules the engine's semantics require: `t?` and `s?` share no
  value exactly when their payloads do, and two closed records are disjoint
  when their label sets differ or a field's types are.
- `pfront/theory_subtype_tt.c3` classifies the new kinds (`CK_OPTION`,
  `CK_RECORD` over both `TY_NAMED` rows and `TY_RECORD` atoms) and decides
  them with the engine's rules: `t? ∧ s?` is empty exactly when the payload
  intersection is, a positive option inside a negative one is empty exactly
  when the payload intersection is contained in the negative's payload, and
  records are exact (label sets must agree, then fieldwise). `TY_MU` is an
  opaque atom, as in the engine.
- `pfront/pfront_subtypebridge.c3` translates the three kinds into the engine's
  store, so the engine remains an oracle for them.

`make test-subtype-tt-kinds` (`tests/harness/subtype_tt_kinds.c3`, a C3 unit
linked against the real modules) builds the pool directly on the `TypeTable` —
the parser has no surface syntax for options or recursive types — and checks
every stride-11 ordered pair against both oracles wherever the procedure
decides. Measured: 8,513 pairs, 4,111 decided, 0 disagreements with the engine
or the flat relation. The Stage-1 gate (`make test-subtype-tt`) and the engine
self-test (47/47) remain green.

Open: named, function, and array kinds still answer only by proof, and tuples
have no positional-record encoding. Stage 3 (move the remaining engine modules
onto `TypeTable`) is the next numbered stage, followed by Stage 4 (delete
`TypeStore` and the bridge translation). The procedure itself is now wired
into the real solver (item 3 of the staged plan, landed 2026-12-30):

*Wiring status (2026-12-30).* The decision procedure is wired into the real
solver: `ObligationSet.solve_subtype` in `pfront/pfront_obligation.c3` now asks
`tt_subtype` **first** over the set-shaped fragment (a new `ob_has_set` gate
mirroring the bridge's `tsb_has_set`, depth <= 24), and consults the engine
through `SubtypeBridge.ask` only afterwards.

The design rule the wiring obeys: the engine's verdict is **final wherever it
decides**. `BR_YES` solves the obligation and `BR_NO` rejects it exactly as
before; the procedure's `TRI_TRUE`/`TRI_FALSE` is honoured only where the
engine defers (`BR_UNKNOWN`) or skips (`BR_SKIP`), with `TRI_FALSE` taking the
same `OB_DISJOINT` + reason path. A bug in the procedure can therefore never
change an engine-proven answer, while the engine's own tt-vs-engine
differential still runs on every query the engine decides. The payoff is the
queries the engine cannot represent: the procedure refutes `¬(*i32 ∪ i32) ∩
i32` directly (the engine's `translate` skips pointer complements), which is
why fixture `107_uninhabited_let` gains one W3111 -- a correct, fixture-intent
matching refutation, baseline updated 2 -> 3.

Measured after the wiring: `make test-subtype-tt-kinds` green (8,513 pairs,
`tt_subtype` vs the flat relation vs the engine, 0 disagreements), Stage-1
harness green (engine self-test 47/47; 56 queries 40 proved, 15 refuted, 1
unknown), MSP probe `269_msp_runtime_eval.pie` 0 errors / 0 warnings, and
full `make test` green (pfront 343/343, roundtrip 854/857, conformance 291/291,
fmt 713/713, stdlib 261/261 @ warning floor 524, abi/opt gates PASS, AIR4
839/839).

Item 4 (move the remaining engine modules onto `TypeTable`) has started with
the thinnest consumer. `MatchRefiner` in `theory_subtype.c3` -- the advisory
W3291/W3292 emptiness hints -- keeps the engine as its primary oracle and now
consults `tt_subtype` only where the engine is silent: queries its translation
cannot represent (pointer and reference atoms, which `TypeStore` has no node
for) or answers unknown. A new `ast_type_to_tt_type` translates the same AST
fragment the engine's `ast_type_to_set_type` does, plus pointer/reference
atoms; the engine's query counts and verdicts are untouched. Verified:
fixture `107_uninhabited_let` byte-for-byte in its diagnostics, a probe proves
`*i32 ∩ ¬*i32` empty through the procedure where the engine stays silent, and
`*i32 ∩ i32` correctly remains unrefuted. Remaining `TypeStore` consumers:
`theory_mu`, `theory_subtype_full`, `theory_bidi`, `theory_cmtt_meta` (the
μ-type algebra, the shared substrate, the bidirectional checker, CMTT
meta-variables), plus the bridge itself, which Stage 5 deletes. (`theory_records`
has moved — see below.)

The second and third slices moved the machinery and then a real consumer.
Slice 2 built the replacements `theory_records` and `theory_mu` call into —
`tt_is_empty` and `tt_semantic_subtype` in `theory_subtype_tt.c3`, composing
the procedure's verdict with the flat relation — and verified them against
`theory_subtype_full`'s own relation over the harness pool (wherever the full
relation proves, the replacement must agree; replacement-only proofs count as
coverage gains). The differential caught four real proof losses on the way
in, all one shape: the full relation proves a wider record a subtype of a
narrower one (`{10: i64, 11: bool} ≤ {11: bool}`), while the procedure and
the flat relation are pinned to the engine's exact record semantics. The fix
carries the width semantics as an explicit overlay (`tt_record_width_le`,
applied to a record against a record or a union member), so every proof it
adds is one the full relation already made. Measured: full-empty 42/306
compared (264 untranslatable skips, 9 gains, 0 losses), full-pair 8386/8513
compared (3027 gains, 0 losses).

Slice 3 ported `theory_records` — the record certificate — onto `TypeTable`
outright. `RecordLattice` now holds a `TypeTable*`, rows materialize as
`TY_RECORD` nodes, payloads translate through `ast_type_to_tt_type` plus a
`mk_named` fallback for nominal fields (never fails, mirroring
`translate_type`'s top-widening), and every oracle call goes through
`tt_is_empty`/`tt_semantic_subtype`. Two semantic reconciliations came out of
the port. First, the row algebra is now exact like TypeTable's record
semantics: two rows with different field sets intersect to a canonical empty
row (a sentinel field whose payload is ⊥), and the empty row is the bottom of
the row algebra — the width direction survives in subtyping, where the
overlay reproduces it. Second, the procedure's positive-positive record rule
learned to propagate UNKNOWN from an undecided field conjunction instead of
declaring the clause inhabited — a decisive not-empty would have masked the
flat relation's knowledge that two distinct nominal types are disjoint.
Third, TypeTable itself learned to store wide records: `MAX_TYPE_ARGS` grew
32 → 160 so a `TY_RECORD` carries 80 field pairs in-node (the widest corpus
struct has 70 fields, the widest stdlib struct 30); before that, the
certificate's materialization silently truncated wide rows. And the algebra
audit that used to run over `TypeStore` through `verify_semantic_laws` now
runs in its TypeTable port (`tt_verify_semantic_laws`, ~380 checks) — same
law content, two deliberate expectation changes: record width/depth follows
the exact semantics (a wider and a narrower record are disjoint, not
inhabited), and arrays follow flat's invariance (mutable in place) rather
than the TypeStore audit's covariant idealization — slices, tuples, options
stay covariant, arrows keep their contravariant domains. The certificate
passes cleanly on every fixture and stdlib module: `record-semantic : 398
Boolean checks, soundness errors=0`, 141 typed fields on the wide fixture,
and the `record_semantics` harness case is green again after the audit port.

Measured after slice 3: full `make test` green (pfront 343/343 including
`record_semantics`, roundtrip 854/857, conformance 291/291, fmt 713/713,
stdlib 261/261 @ warning floor 524, abi/opt gates PASS), the subtype
self-test 47/47, MSP probe 0/0, and the differential harness unchanged
(pass=14 fail=0, gains intact). The fourth slice moved the μ-type algebra. `theory_mu`'s working syntax is
TypeTable itself now: the missing de Bruijn variable representation was added
to TypeTable as `TY_MUVAR` (index in `length`, interned by index alone —
sound for de Bruijn templates, whose indices are relative to their own
binders), refused by the bridge (the engine never sees μ-terms), answered
identity-only by the flat subtype/disjoint relations, and rendered `X<k>` by
`write`. `MuState` holds a `TypeTable*`; contractivity, shift, substitution,
unfolding, the coinductive `mu_subtype`, and inhabitation are rewritten over
`TyNode`, with the constructors mapping to TypeTable builders (n-ary tuples,
`mk_fn` arrows, flattened unions). TypeStore allocated a fresh node per
construction while TypeTable hash-conses — which only ever strengthens the
`a == b` identities the coinductive memo relies on. Two reconciliations came
out of the differential. First, μ-term arrays are built with length 1: the
TypeStore array carried no length and its emptiness treated `array(⊥)` as
empty, which is exactly what flags `[S; n]` recursion cycles as uninhabited
(W4250); a length-0 TypeTable array is provably inhabited (`[⊥; 0]` is the
empty array) and would have silently disabled that detection — fixture
`15_array_cycle` caught it. Second, primitive comparison is width-exact:
the old prim tag merged all integer widths, so `struct A { x : i64 }` and
`struct B { x : u32 }` counted as structurally identical; the TypeTable
atoms distinguish them.

Verified two ways. Fixture level: the μ report lines are byte-identical to
the pre-port implementation on every μ-bearing fixture (`08_typecycle`,
`15_array_cycle`, `95_mu`, the enum fixtures, `100_records_semantics`).
Harness level: the differential gained a μ leg — the legacy TypeStore algebra
is copied into `tests/harness/subtype_tt_kinds.c3` as the `hmu_*` oracle over
its own fresh store, mirrored synthetic families are built over both stores
(list / list′ / bool-payload / twice-unfolded, mutual recursion, non-
contractive bodies, the uninhabited `μX.(tag × (i64 × X))` and
`μX.(X × i64)`), and 23 decision probes must agree: contractivity, coinductive
subtype pairs in both directions, unfold-below-and-above-μ, substitution and
shift (including under a binder), and inhabitation. All 23 agree;
`subtype-tt-kinds` is pass=39 fail=0 overall. One harness defect bit on the
way: the legacy probes originally ran against the bridge's TypeStore, whose
smart constructors return `bot_idx` once full — every degenerate probe
answers "bot ≤ x = true" — so the oracle gets its own store.

Measured after slice 4: full `make test` green (pfront 343/343, roundtrip
854/857, conformance 291/291, fmt 713/713, stdlib 261/261 @ warning floor
524, abi/opt gates PASS), subtype self-test 47/47, MSP probe 0/0.

*Stage 5 (landed 2026-12-31): the TypeTable procedure is the only set-algebra
oracle in the tree.* `theory_subtype_engine.c3` (1,014 lines), `theory_setops.c3`
(646, the `TypeStore`), `pfront_subtypebridge.c3` (615, the translation layer),
and `theory_subtype_full.c3` (1,045, the substrate relation) are deleted —
3,320 lines of store, translation, and duplicate union-find — and every query
site they served now asks `theory_subtype_tt` directly:

- `MatchRefiner` (theory_subtype.c3) loses `attach_engine`, the `SetStore`/
  `Engine` fields, and the `ast_type_to_set_type` translation; `attach_tt` is
  THE oracle. The engine's report line is replaced by the procedure's own
  counters: `type procedure : %d queries, %d proved empty, %d refuted`
  (`tt_queries`/`tt_proved`/`tt_refuted`), where a query is counted only after
  `ast_type_to_tt_type` translated it and a refutation only when the procedure
  fully decided FALSE. `SemanticSubtyper` (the AST DNF) stays as the fallback
  for standalone callers without a TypeTable; W3111 is untouched.
- `theory_check.c3` stops allocating, destroying, and reporting the store and
  the engine; `tp.refiner.attach_tt(tp.tt)` is the wiring, one line.
- `ObligationSet.solve_subtype` keeps the third attempt's shape but the
  procedure answers directly, over exactly the scope the deleted bridge
  covered: any set-shaped pair (the clause walk refutes through one decidable
  arm even when an unrelated arm holds an opaque nominal — this rejects
  `0i32` against `¬(Opaque ∪ i32) ∩ i32` without translating the pointer),
  plus pairs inside the bridge's translation grammar (`ob_tt_scope`: prims,
  structural rows, options, μ — no shapes, no ordinary nominals, numerics only
  when the pair is set-shaped). `TRI_TRUE` admits; `TRI_FALSE` records
  OB_DISJOINT with the algebra's reason sentence; UNKNOWN is silent. The
  diagnostic surface is unchanged — `separates bool from str` and every
  structural message survive verbatim, pinned by fixtures 128/102/109.
- `pfront_main.c3` drops the bridge allocation and points `--subtype-selftest`
  at `theory_subtype_tt::tt_selftest`: the engine's 47-case table ported onto
  TypeTable with three documented expectation changes (records subtype by
  width while intersecting exactly; arrays are invariant like every mutable
  shape; the μ case keeps kind=4, expecting unknown). 49/49. The
  `--subtype-tt-diff` flag retired with the bridge that fed it.
- The procedure gained the two semantic laws the engine's DNF decided
  structurally: a product or sequence is empty iff a component is (a pair of
  inhabitants is an inhabitant), an intersection is empty when either conjunct
  is, and `tt_semantic_subtype` now implements the engine's own definition —
  `a ≤ b` iff `a ∩ ¬b` is empty — as its third attempt. These close the two
  gaps the port surfaced (`int×(int∧bool) ≃ ⊥`, `[int×(int∧bool)] ≃ ⊥`).
- The harness retires its store legs: `tests/harness/type_store_records.c3`
  and the `test-type-store` target are gone, and `subtype_tt_kinds`'s
  legacy μ oracle (`hmu_*` over its own `TypeStore`) is replaced by 23 PINNED
  verdicts — each was differential-verified against the legacy algebra in
  slice 4, and a changed verdict now means the μ layer changed semantics.
  One pin was corrected on the way: the shift-under-binder target is
  `μ.(v0,v1)⁺¹ = μ.(v0,v2)` — `shift` maintains the de Bruijn cutoff under
  the binder (node-identical under hash-consing), and the old differential
  target `μ.(v1,v2)` passed vacuously with both sides false.
- `tests/subtype_tt/` (the Stage-1 stride-5 differential) is retired; its
  purpose is absorbed by the harness above and by the compiler-level gates.

Coverage the engine never had: on `107_uninhabited_let`, the procedure proves
FOUR of six queries where the engine proved three — `¬Alias ∩ i32` now decides
(the transparent primitive alias is resolved beneath negation, a first-class
clause), so the lint gate pins `W3292×3, W3291×1` plus the procedure line
`6 queries, 4 proved empty, 1 refuted`; the opaque pointer complement
correctly stays silent. The pfront baseline locks at 343 (was 331): twelve
gates that reported deleted modules' telemetry now pin the procedure's.

Measured after Stage 5: full `make test` green (pfront 343/343, roundtrip,
conformance 291/291, fmt 713/713, stdlib 261/261 @ 524, abi/opt PASS,
experiments 14/14), self-test 49/49, `subtype-tt-kinds` pass=33 fail=0
(8,513-pair flat differential + 23 pinned μ checks). No `TypeStore` consumers
remain.

*Taken from the parent branch (`arena/38f62d5f-pridec`, tip `22623c7`).* The
parent carries the same campaign on a parallel line — it kept the engine where
Stage 5 here deletes it — so only two of its changes were portable, and both
were taken:

- The printer fixes (`78bd29f`): a function-typed parameter keeps its own
  parentheses (`(i64 -> () ! [IO]) -> ()`), the arrow spelling closes its
  parameter group when a row is present, a clause-body `let` prints as the
  declaration it is, and a function-typed `let` annotation is parenthesised
  (a bare row-bearing annotation is E1050 on reparse). Round trip went
  854/857 → **857/857** (fixtures 157, 158, 161) and the floor rose to 857.
- Errors are never hidden by the diagnostic render cap (`3f00c2e`): a late
  error — E3800 taking a warning's slot on a full buffer — must print; only
  non-errors are suppressed.

Deliberately not taken, with reasons: the parent's μ decision machinery
(`TY_BOUND`, `CK_MU`, the coinductive assumption stack in `tt_conj_le`) and
its option mixed-clause rewrites (`t? ∩ P = t ∩ P`,
`option(A ∪ B) ≐ option(A) ∪ option(B)`). The μ machinery conflicts with this
line's design — μ decisions live in `theory_mu`'s algebra over `TY_MUVAR`, and
the self-test and harness pin the procedure's μ verdicts as honestly unknown;
adopting it would invalidate those pins for a partial decision procedure (the
parent documents μ equality as incomplete). The option rewrites are precision
only — this procedure's option cover logic is already sound (it marks unknown
rather than manufacturing a witness, the exact bug the parent's differential
caught in its engine) — and none of the corpus needs them; they can be ported
later if a fixture wants the extra decisions. The parent's engine and bridge
fixes have no destination here: both modules are deleted.

*Landed: `theory_subtype_engine` → `ObligationSet.solve_subtype`.*
`pfront/pfront_subtypebridge.c3` (352 lines) translates `TypeTable` ids into
`theory_setops::TypeStore` and asks `theory_subtype_engine::Engine.decide_le`.
It is the solver's **third** opinion — after `unify` (which also binds
variables) and after the flat structural walk (which is cheap and covers shaped
types the bridge refuses to represent).

Measured on a 14×14 grid of set-shaped types (196 pairs, `bool`, `char`,
`string`, `unit`, `never`, `top`, three unions, two intersections, two
complements, a nested union):

| | |
|---|---:|
| pairs where both agree the answer is YES | 89 |
| pairs where both agree the answer is NO | 104 |
| containments the flat walk **cannot prove** | 3 |
| pairs where the flat walk says YES and the engine says NO | **0** |

The capability gain is `(bool ∩ char) ≤ never`: a disjoint intersection is
bottom, and bottom is a subtype of bottom, but the flat walk has no rule that
`bool` and `char` are disjoint. The other two are the same type id reached by a
different construction.

*Design constraint worth keeping:* the bridge honours `TRI_TRUE` by **admitting**
the obligation, but `TRI_FALSE` does **not** reject on its own — it only
supplies the reason text. The engine sees a fragment of the type language, and a
fragment is not entitled to condemn a whole type. `TRI_UNKNOWN` (cap fired,
uneliminable negation) maps to *defer*, never to *no*. Types containing a
`TY_VAR`, and pointers, arrays, tuples, functions and named types, are **not
translated**. Sized ints and floats get their own tag (one per width and
signedness) only inside a query that contains a set type; ordinary numeric
checks never reach the engine, so they keep their structural reasons.

*Landed seam #2: `theory_linearity` + `theory_symexe` → `theory_gate`.* `pfront/theory_gate.c3`
(301 lines) is not a checker: it reads the finished `DiagBag` and decides what a
finding MEANS for the build. The decision is a table of classes, not a severity
flag:

- double free, use-after-free, overwrite-while-owned, division by zero on a
  feasible path, assertion false on a feasible path → **undefined**, promoted to
  errors, no flag.
- a recursive type with no finite value (E4250) → **proof**, promoted. The
  line the table draws is proof vs. certificate, not severity: a structural
  claim holds for every input, while a certificate resting on sampled values or
  on a policy choice (a leak is defined, just wasteful) needs an opt-in.
- a leak → provable but **defined**, so it stays a warning unless the owner
  passes `--deny-leaks`.
- a `may` finding (a note: frees on one branch, not the other) → never promoted,
  in either mode. "may leak if n <= 0" is a claim about an input the gate does
  not have.

Measured on 1,142 corpus + stdlib + conformance files: **4 rejected, all of them
fixtures written to contain the bug.** Zero false positives is what licenses the
promotion; the class table is the one place that judgement lives, so the next
analysis joins by naming a code rather than by inventing a standard.

*Consumed, not just produced:* `pfront_obligation.c3`'s `explain()` now reads
`o.reason` (`OB_DISJOINT`, code 3716) instead of rebuilding "X is not Y" from the
two type names. A refuted set relation therefore reads "the set algebra separates
`str` from `(bool ∪ char)`: they share no value", which is the fact only the third
opinion knows. The bridge itself still only explains. Rejection comes from `report_mismatch_in`:
a written `∩` or `¬` that the algebra refutes is E3111 (exit 2).

*Effects (landed):* E3290, an effect performed but not listed in a written row,
is `theory_rowinfer`'s signature check and is an error in the default build
(THEORY.md §7; fixture `105_effect_row_undeclared`).

*`theory_effects` (landed):* its handler checks emit W4070–4072 and its
monomorphiser emits E3260. Its own row inference only printed counts, duplicated
`theory_rowinfer`, and is retired; effect rows are checked in one place.
Field and struct-literal checks are done in the inferencer (E3104, E3100,
THEORY.md §7), not through `theory_records`. The borrow/escape
check once listed under `theory_linearity` is withdrawn: Pride does not enforce
memory discipline in the compiler; the programmer defines it.

*Still not done from Phase 1:* — nothing. `pfront_check.c3` answers field
misses through the solver (see the closed items above), and the two-store
problem ended with Stage 5's deletion of the engine, the bridge, and
`TypeStore`; the third seam's 352-line translation layer no longer exists.

### Phase 3 — Stage A beyond parity (~28–32k) — owner wants this

Stage A is 17,602 lines, 15% of rustc's. But rustc's Stage A is dominated by
things Pride does differently on purpose (`rustc_expand` 12.5k,
`rustc_builtin_macros` 12.7k — Pride does metaprogramming at the AST level via
IRDL/quote/splice/reify). **Do not grow Stage A by widening the grammar.**

Four items are genuinely missing and each is independently verifiable:

**3a. Diagnostics overhaul (~7k).** 142 codes → 400+.
- Rich spans, labels, machine-applicable suggestions.
- Every `Obligation` failure from Phase 1 gets a code. Do not invent codes;
  let them fall out of the solver's failure modes.
- `rustc_lint_defs` alone is 6,624 lines — the definitions are the work.

*Landed (slice 1, 2026-12-31): the diagnostic CARRIES its second place and its
fix.* `Diag` gains secondary labels (up to two, same file, text owned by the
bag's pool) and a machine-applicable suggestion (kind insert/replace/delete,
span as line/col/width, replacement text and description). The renderer prints
a label as its own snippet row with the caret under the label's span and the
text beside it, and the suggestion as `= fix (replace) at FILE:L:C: \`text\`
-- description` under the help line; in `--plain` mode both degrade to one
`note:` line. Two producers, both falling out of failure modes that already
existed — no new codes:

- the E3104 field miss labels the struct declaration (the parser now records
  the struct NAME's own position for this) and, when a declared name sits
  within edit distance 2 of the miss, offers it as a replace edit —
  the `did you mean` is a fixit, not prose;
- W4001 (unused binding) carries the underscore rename its hint describes.

Fixture `164` exercises both; the `diag_rich` gate pins label text, both fix
records, and the default build's sovereignty (still warnings, never errors).
The old Span-based `FixItTable` in `pfront_source` had no producer and no
caller — a suggestion nobody could make; the Diag-carried form is the one
producers can fill (they hold line/col, not global spans) and is the one that
renders.

*Landed (slice 2, same day): the applier.* `--fix` consumes the carried
records: edits are collected from the finished bag, filtered to the INPUT FILE
(imports are never rewritten — a fix belongs to the file the owner pointed the
compiler at), and applied back to front so every earlier offset stays valid,
with an overlap fence skipping any edit whose region reaches into one already
claimed. The fixed file is written in place and the edits are listed
(`line 17:11 replace (1 bytes) -> \`_unused_total\``). The `fix_apply` gate
copies fixture 164, runs `--fix`, checks the summary and the rewritten text,
and recompiles the fixed file clean (0 errors, 0 warnings). Remaining 3a
scope: codes 155 → 400+ as failure modes earn them, cross-file labels,
and producers for the next failure modes that deserve a fixit.

**3b. AST pretty-printer with round-trip property (~5k). — IN PROGRESS**

`pfront_dump.c3` was 374 lines (a debug renderer); `rustc_ast_pretty` is 5,211.

**Landed:** `--print-src` emits re-parseable `.pie` from the final tree,
`-o FILE` writes it to a separate stream. `tests/pfront/roundtrip.sh` is the
gate, with a recorded floor in `tests/pfront/roundtrip.floor`.

**Current: 857 of 857 valid sources round-trip (100%)**, floor recorded at
857. The backlog is empty: the last four printer bugs — a function-typed
parameter losing its parentheses, a row-bearing arrow spelling leaving its
parameter group unclosed, a clause-body `let` printing as an unparseable
placeholder, and a function-typed `let` annotation re-parsing as E1050 — were
fixed by taking the parallel line's printer fixes (`5c55e21`), and the corpus
has grown by 116 valid sources since the 709 mark with every one of them
round-tripping. New printer bugs now show up as the gate's first failure.

The climb from 570 to 709 was 25 printer bugs, and they were not one kind of
mistake. Three classes are worth naming because they generalise:

1. **Constructs with no case at all.** `perform`, `alloc`'s bare-identifier type,
   interface members, pointer-to-array types. A missing case falls through to a
   `/* unprintable */` placeholder that is not valid source.
2. **Two spellings, one node kind.** A function has a clause form and a brace
   form, and `type_ann` means different things in each; `dialect`, `interface`
   and the unnamed IRDL block are all `N_DECL_INTERFACE`; a `rewrite` block is
   an `N_DECL_FN`. `NF_SYNTHETIC` and `name_id` are the discriminators.
3. **The tree the printer reads is not always the tree that was parsed.** The
   CRDT split-reduction pass splices synthesized nodes into the program in
   place, and the printer emitted the transformation -- output naming bindings
   that exist nowhere in the source. Everything a transform synthesizes carries
   `NF_SYNTHETIC`; a consumer must filter it or it prints fiction.

A fourth class was not a printer bug at all: **the gate was wrong about 16
files**. `use a.b` resolves against the importing file's directory, so writing
the round-trip output into a temp directory made every intra-project import fail
with E2002 and counted it against the printer. The gate now writes beside the
source. A gate that lies about what failed is worse than no gate, because it
sends you to fix the wrong file -- this one cost two analysis passes before the
failure list was trustworthy.

*Method note that cost a wasted measurement:* the first version of the gate
filtered the printer's stdout with `grep -vE '^  [a-z]'` to drop the diagnostic
trailer. That pattern also matches indented source, so it deleted half of every
file and reported 625 passes on source it had eaten. **Never filter the
printer's output; use `-o`.**

**3c. Attribute system (~4–6k).** Currently ~nothing; `rustc_attr_parsing` is
17,095. Parse `#attr(args)`, validate against a known set, lint unknown ones,
carry them to AIR. The `#extern`/`#cc`/`#packed` cases already work ad hoc —
make the mechanism real.

*Landed (2026-12-31): the known set and the validation.* `pfront_attr.c3`
holds the spec-§9 table — `extern` (string arg; fns, globals), `cc`
(identifier arg; fns), `align` (integer; structs/unions), `packed`, `inline`,
`noinline`, `test`, `cold` (no arg; fns) — and the walk that checks every
attached attribute against it. Sovereignty, per the plan's own line: an
UNKNOWN name is lint advice (W4280, --lint only — the attribute is ignored
either way, so it cannot change a program's meaning), while a KNOWN attribute
that cannot be honoured is a default warning: wrong declaration kind (W4281),
wrong argument shape (W4282), duplicate on one declaration (W4283). The
checker runs in the theory pipeline (`attributes : N attached, M unknown, K
misuse, D duplicates` in the report) and fixture `165` + the `attr_check`
gate pin all four verdicts; stdlib's own `#extern`/`#cc` uses stay silent and
the warning floor is unchanged. Carried to AIR: `#extern("sym")` already
names the emitted symbol (ext registry or attribute table, both read by the
emitter); `cc`/`align`/`packed`/`inline` are validated and recorded — their
lowerings (calling convention in the extern declaration, layout in the
global) are the remaining slices of this item.

*Landed (2026-12-31, slice 2): the lowerings.* `#extern("sym")` on a bodyless
fn now names the emitted import through the attribute side table — the
leading `#[extern("sym"), ...]` form filled the table but `register_fn` read
only the ext registry, so the symbol silently fell back to the source name
(the same fallback `emit_extern_global` always had for `let` globals).
`#cc(c)` rides the emitted `extern def` as a trailing comment: AIR 4's
extern production (`AIR/specs/air.md`) has no convention operand and the
grammar stays frozen until a native link path consumes one, so the comment
is the contract's artifact-level carrier — the checker lexes comments
without interpreting them, and `air4`'s summary counts what it wrote.
`#align(N)` is a real layout rule: the record's size rounds up to a multiple
of N (field offsets stay packed), so sizeof, alignof and array strides
answer from the rounded rule — a 9-byte packed record with `#align(64)`
answers 64/64/64; a non-power-of-two or >2^20 N is W4282 at check time and
never honoured. `#packed` on an extern aggregate global is load-bearing: the
accessors address fields at this module's packed offsets, the other object's
layout is undeclarable, so `#packed` is the author's promise that the other
side packs the same way and the lowerer refuses (rc 3, no .air) without it —
`c_line` joins the owed ledger so the promise stays pinned by the abi gate.
The executable side is pinned too: exec `68_align_layout` drives the stride
through the interpreter (size 64, align 64, overlay-free field writes). The
formatter used to DROP attributes on print — invisible until a bodyless
extern made the stripped reparse invalid, and silently meaning-changing for
every other case — so the printer now carries them back as leading `#name`
lines, including an ext-registry symbol the table does not know about.
Two gate blind spots fell out of the first emitted `extern global` in the
corpus: the abi gate's extraction regex covered `extern def` only, so the
extern-global class (libc's `environ`, the linker's `__bss_start`,
`__kernel_start`/`__kernel_end` in the bare-metal kernel) had never been
resolution-checked at all — the regex now covers both spellings, `environ`
joins the libc allowlist, the linker-script symbols join the owed ledger,
and the checked extern count went 63 -> 68.
`#inline`/`#noinline`/`#test`/`#cold` stay validated and recorded, honestly:
the inliner is the LAIR optimizer's `inline_calls`, which cannot see source
attributes, `pfront_inline`'s own buckets feed nothing that transforms, and
there is no test harness or code-layout consumer — forcing advisory data no
one reads would be decoration, not a lowering.

*Landed (2026-12-31): the theory layer's stubs are gone.* The SSA builder's
phi placement is pruned (Cytron pruned IDF): a join gets a variable's phi only
when the variable is live-in there, the IDF audit filters its expected set by
the same test (a regression to unpruned placement fails the audit instead of
silently re-adding dead phis), and the `ssa-prune` report line counts the
suppressed placements. Fixture `166` + the `theory_finishes` gate pin the
property end to end — 1 suppression, 1 live phi, every SSA certificate at 0.
The CMTT meta context no longer placeholder-solves: a meta-variable with no
statically reducible definition stays unsolved (the report states the split:
`N solved, M unsolved`), a real solution term is stored on the meta-variable
when `solve` receives one, and a null solution is refused. The remaining
"not yet" texts were audited and are honest: `theory_egraph`'s fixpoint
extraction comment describes iteration order, the capacity-exceeded paths in
`theory_live`/`theory_dataflow` report explicitly partial results, and the
AIR lowering limits are hard `fail()` errors outside the theory layer.

**3d. Parser error recovery (~4–5k).** Today a syntax error aborts the file.
Real recovery produces a tree anyway, so one bad line does not hide the next
twenty — which matters enormously for a compiler whose users are expected to
make few mistakes but complex ones.

*Landed (2026-12-31): parser error recovery.* The cascade had two layers.
The lexer suppressed every INDENT/DEDENT/NEWLINE while a paren or bracket
group was open — so one unclosed `(` lexed the REST OF THE FILE as a
layout-free run and each later declaration lost its body before the parser
even ran; and the expression scanners consumed whatever followed as operand
soup (`skip_layout` crossed line boundaries freely, and the infix loop parsed
operands unconditionally). Both are fixed: the lexer's suppression lifts at
the first column-1 line while a paren/bracket group is still open (a group
cannot legally continue at the top level — continuation lines are indented —
so the group stops being a grouping there and layout resumes; an unclosed
brace keeps the old behavior because `fn ... { ... }` legally closes at the
margin), and the scanners cut at a declaration boundary: the group loops and
the infix operand fetch stop when the cursor reaches a declaration-start
spelling (E1041/E1042 report the cut). A first clause arm with a missing
leading bar is parsed AS an arm, with E1084 at the bar's position; a garbage
line inside a record body is E1088, skipped, and the fields after it attach.
`fn` disambiguates from lambdas by its next two tokens (`fn NAME :` / `fn
NAME (` are declarations; `fn (`, `fn |`, `fn x ->` are lambdas — the corpus
pipes into `|> fn | t -> 0i64`), and every other declaration keyword requires
a name after it, because B16 makes C-keyword spellings legal user identifiers
(the corpus uses `union` as a variable; `float + union + short` keeps parsing
as an operand). Fixture `168` + the `parser_recovery` gate: five errors, one
per broken construct, twelve declarations reaching the checker. The
round-trip floor rose 857 -> 861: two corpus files the old parser consumed
now parse and print.

**Exit:** all four with gates; round-trip property green across the corpus;
cases where a single syntax error previously masked others now report all.

### Phase 4 — Stage B depth (~15–25k)

- **Const evaluation as an interpreter (~6–10k).** Rust 21,007; Pride 983 lines
  of folding in `pfront_constfold.c3`.
- **Shared dataflow framework (~3–5k).** `licm`/`gvn`/`dfe`/`adce`/`cp` each
  hand-roll liveness. A framework (Rust `rustc_mir_dataflow` = 6,952) makes
  every pass smaller and adds capability.
- **Real enforcement of effects/linearity on the compiled path (~8–12k).**
  Phase 2 makes these checks exist; this makes them complete.

### Phase 5 — AIR becomes an analysis site (~15–25k)

Today the 9,063 lines of optimizer passes run on **PNode**, and AIR is a
lossless text format. rustc's `rustc_mir_transform` is 33,932 lines of passes
over MIR with a framework around it.

- AIR verifier and transformation framework.
- Migrate the optimizer onto AIR.
- This is what makes "AIR is a better HIR" true rather than aspirational.

### Running total

| Phase | Lines | Cumulative |
|---|---:|---:|
| 0 benchmarks | 0.5k | 111.5k |
| 1 type IR | 5–7k | ~117k |
| 2 theory wired | 10–15k | ~130k |
| 3 Stage A parity | 28–32k | ~160k |
| 4 Stage B depth | 15–25k | ~180k |
| 5 AIR framework | 15–25k | **~200k** |

200k is reachable — but only if Phase 2 happens. Reaching it by padding theory
would mean 80k of lines that still cannot influence anything.

---

## 6. Environment — how to actually build and test here

**Toolchain** (present in this sandbox, may need refetching in a new one):

```bash
~/.cache/c3tool/c3c086      # c3c 0.8.6
~/c3lib086                  # its stdlib
```

**Build (2.4 s):**

```bash
~/.cache/c3tool/c3c086 compile --max-stack-object-size 262144 \
  --stdlib ~/c3lib086 pfront/*.c3 pfront/pear_ir/*.c3 -o pfrontc
```

**Test.** The `Makefile` wants c3c **v0.8.4** from a GitHub release URL that is
**blocked** in this sandbox. Override both paths:

```bash
make test-pfront C3C=$HOME/.cache/c3tool/c3c086 C3C_LIB=$HOME/c3lib086
```

**Gotchas that cost time:**

- `pfrontc`'s diagnostic output is printed even on rc=0 for warnings. Exit
  code **1 means warnings**, not failure — do not chain invocations with `&&`.
- `--quiet` suppresses the summary line. If you are parsing output for
  `errors=N`, do not pass `--quiet`.
- A `.pie` file invoked by bare relative path fails with `E2004 cannot open
  input file`. Pass the path as the compiler expects it from the repo root, and
  for multi-module programs add `-I <root>`.
- `examples/tokei` is a real multi-module program: compile it with
  `cd examples && pfrontc tokei/main.pie -I . -I <repo>/stdlib`.
- The theory report is enormous. Grep for the line you want; never dump it.
- Headless Chromium cannot be downloaded here (blocked host). Do not waste time
  on browser-based verification.

---

## 7. Open decisions — the owner must answer these

1. **May the theory layer stop being advisory?** *Answered: yes, reject by
   default, for field access and struct literals first.* An unknown field on a
   nominal struct (E3104) and field access on a scalar (E3100) are errors in the
   default build; each has a fixture that exits 2 (`tests/pfront/100`–`102`).
   THEORY.md §7 lists the policy. Other advisories stay advisory for now.
2. **Is `legacy/pride1` (47,187 lines) dead weight to delete, or reference to
   keep?** *Answered: deleted (owner, 2026-12-29). Recoverable from git history.*
3. **Grammar growth.** Phase 3 deliberately does *not* add constructs. If new
   constructs are wanted (an error model, `defer`, richer patterns), that is a
   separate design track and should be specified before it is coded.
4. **Backend boundary.** *Answered (owner, 2026-01-02): neither — the
   backend is Pride's own code walking the verified in-memory model, calling
   the LLVM C API of the substrate LLVM (23.1.8) directly, publishing LLVM
   bitcode; the textual `.ll` emitter and the `.lair → .ll` framing are
   retired. First slice: `pfrontc --emit-bc` (pfront/pear_ir/air4_llvm.c3);
   the gate is real LLVM tools only (`opt -verify-each`, `llvm-dis` —
   tests/pfront/air4/llvm.py), full corpus, nothing that LLVM refuses ships.
   No other transpilation middle layers; gcc/clang are not in Pride's
   pipeline; LLVM is substrate, not backend.*

---

## 8. Explicit non-goals

- Rewriting `pear_ir` / AIR emission. **Already at parity with rustc.**
- Growing Stage A by adding grammar.
- Any line of theory that has no named consumer.
- Deleting the theory layer. It is the crown jewels — Phase 2 makes it load
  bearing rather than ornamental. That is the opposite of deleting it.

---

## 9. How to resume — first hour of a fresh instance

1. `git log --oneline -10` and `git status`. Read this file top to bottom.
2. Verify the baseline in §3 with those exact commands. If numbers disagree
   with this file, **this file is stale — fix it in the same commit as your
   first change.**
3. Build (§6). Run `make test-pfront` with the override (§6). Confirm 187/0.
4. Find which phase is furthest along: `grep -c "" pfront/pfront_types.c3` for
   Phase 1, count `theory_*.c3` importers for Phase 2.
5. Pick the earliest phase that is not complete. **Do not start Phase 3 before
   Phase 1**, and never before Phase 0.
6. Land small: one seam, one gate, one commit. Update §3 in that commit.

`docs/CODEMAP.md` has the measured module map and guided tours.
`docs/codemap.html` is the same data as an interactive page.
`docs/specs/AIR.md` is the normative AIR format and is **not stale** — trust it.
`docs/design/FRONTEND_150K.md` is the old campaign log. **It is stale**: its
last 40 rows cite `see git log` instead of commits, and it has not been updated
since 110,848 lines. Treat this roadmap as its replacement.
