# Lowering-semantics freeze audit

*Status (rung 20, this branch): every recorded ledger is enumerated below
with its current row count and what each remaining row blocks. The audit
closes with the complete list of items that must land — or be explicitly
accepted as permanent — before AIR 4 lowering semantics can be declared
frozen. Rung 20 cleared §2.1 rows 1–3, §2.3 row 7, and §2.5 items 19–20;
the fixes are recorded in §5.*

Method: sweep every ledger in the repository that records a lowering
delta, refusal, or owed item (`tests/opt/known.tsv`,
`tests/grown/AIR4_KNOWN.tsv`, `tests/abi/owed.tsv`,
`examples/STATUS.tsv`'s `air4` column, `docs/specs/RUNTIME_ABI.md` §7–§8,
and the decision records in `docs/dev/AIR4_NEEDS.md`), plus the
infra-level gaps found while closing rung 19.

## 1. Ledger inventory (current state)

| ledger | rows | meaning |
|---|---|---|
| `tests/opt/known.tsv` | **0** | sources the middle-end gate skips — cleared by rung 19 (the `hybrid_scoped_effects_showcase` fiber row is gone; the showcase flows through emit → check → optimize → verify) |
| `tests/grown/AIR4_KNOWN.tsv` | **2** | grown corpus sources air4 refuses to lower (NOLOWER) — rows 15/21/37 cleared by rung 20 (§5) |
| `tests/abi/owed.tsv` | 4 | emitted externs intentionally unprovided (`emit`, `keep`, `sink`, `take`, owner `defer_exec`) |
| `examples/STATUS.tsv` `air4` column | **0** | `integration.pie`'s `@` refusal cleared by rung 20 — the tensor matmul lowers (§5) |
| `tests/opt/BASELINE.tsv` | 630 | measurement rows (not deltas); gate target is `630/630, zero ledgered` |
| RUNTIME_ABI §8 | 6 | recorded ABI 3.1 → AIR 4 + HOSE semantic deltas |

## 2. Open items before semantics are frozen

Each item is `must-fix` (blocks the freeze), `decide` (needs an explicit
accepted-delta ruling), or `accept` (already an accepted delta; listed so
the freeze statement can cite it).

### 2.1 NOLOWER refusals — `tests/grown/AIR4_KNOWN.tsv` (must-fix or accept per row)

Rows 1–3 are **cleared by rung 20** (§5); two rows remain:

4. **`51_atomic_c_target.pie`** — *assignment only to plain locals
   (volatile `*vp` place)*: the refusal is the `volatile *vp = 3` place —
   AIR 4 has no volatile form in its spec (no volatile op in
   `AIR/specs/*.md`), so a volatile load/store would lower only as a
   plain load/store and the optimizer's dead-store elimination could
   then remove it. Atomic *calls* (`atomic_store(cell, …)`) already
   lower. Needs either an accepted-delta ruling (volatile is not
   representable; the row stays as an honest refusal) or a spec-level
   volatile op (out of scope for this rung).
5. **`m03_method_refusals_and_shapes.pie`** — *cast target not
   representable in AIR 4 (`dyn Area`)*: the refusing line is
   `let d : dyn Area = &sq as dyn Area` — an interface (dyn) cast, not
   the enum retag the row text used to say. Lowering it needs vtable
   materialization at the cast and interface dispatch at `d.area()`;
   `AIR/specs` has no vtable/dyn form at all (spec-level work). The
   file's own header contract says refusal shapes live in comments so
   the file can emit — moving the dyn probe to comments (recording the
   refusal string there) would restore emit/verify; implementing dyn
   lowering would clear it as a fix. Decide below.

Fixed by rung 20 (kept for the record):

1. **`15_match_tuple.pie`** — the refusal was the *catch-all* clause
   `| _ ->` over a spread parameter list (the tuple clauses spread
   fine); the clause emitter only accepted `pat-tuple` patterns at
   arity ≥ 2 (and arity 0). A wildcard catch-all now emits with no test
   (§5).
2. **`21_array_of_structs.pie`** — the refusal was `p.x` on a `for p in
   pts` binder: `emit_for`'s index variable took the source binder's
   spelling whenever it was still free, so the element's `reg_var` was
   shadowed by the index's and the binder read back as i64 with no
   aggregate. The index now falls back to `binder_1` (§5). This also
   fixed a *silent* mis-lowering: back-edges pushed the index where the
   element belonged (`jump ^loop(%x, %x)`), and `s = x` accumulated the
   index instead of the loaded element.
3. **`37_clauses_multi.pie`** — same catch-all root cause as row 1
   (multi-clause form).

### 2.2 Owed externs — `tests/abi/owed.tsv` (decide)

6. **`emit`, `keep`, `sink`, `take`** — source-declared lowering-only
   test stubs (owner `defer_exec`). They are never linked because no
   `.pie` execution harness exists (execution moved out with the backend
   layer). Freeze requires either an execution story (harness + these
   stubs implemented or the tests re-pointed at real providers) or an
   explicit ruling that lowering-only tests stay non-executable
   permanently.

### 2.3 Refusal ledger — `examples/STATUS.tsv` (must-fix or accept)

7. **`integration.pie`** — **cleared by rung 20**: `@` now lowers as an
   unrolled contraction over the operands' compile-time shapes (the
   parser desugars `Tensor<T; d…>` to nested fixed arrays, so the
   `AggInfo` carries the ranks): vector·vector (dot), matrix·vector, and
   matrix·matrix; other ranks, non-scalar elements, mismatched inner
   dimensions, and >4096 products refuse honestly (§5). The `air4`
   column is empty again.

### 2.4 Recorded semantic deltas (accept — cite in the freeze statement)

From `docs/specs/RUNTIME_ABI.md` §8:

8. Unhandled effect operation **aborts** (`hose_fatal`) instead of
   lowering to an AIR trap.
9. **Resume is one-shot** at execution time; the multi-shot lint
   (`N4182`) only reports intent.
10. **`free` declared `-> i8`**, C returns `void` (§3 wart).
11. **`syscall_N` is raw** (−errno, no libc translation) — not
    libc-compatible.
12. **x86-64 only** — `syscall`, atomics, and the HOSE engine assume
    System V AMD64; other targets fail at compile time.
13. **`free` is a no-op** in AIR 4 emission (3.1→4 conversion decision 2);
    heap boxes are not reclaimed by emitted code.

From `docs/dev/AIR4_NEEDS.md` decision records:

14. **Pointer ↔ integer casts trap** (decision 2; rung 12 lowered the
    cast sites as trap-joins). The AIR 4 kernel has no ptr↔int conversion
    instruction; a real conversion belongs to a runtime-ABI rung. Every
    executed `ptr as int` / `int as ptr` and every implicit binding of
    mismatched families traps by design.
15. **i128/u128 truncate to their low 64 bits** where an AIR 4 integer of
    that width is not representable.

### 2.5 Items discovered by rung 19 (decide)

16. **Plain `@syscall` (first-registered shape) links to glibc's variadic
    `syscall`**: `syscall0..syscall6` all declare `#extern("syscall")`
    with arities 1–7. `register_fn` now keeps the first shape under the
    plain symbol and renames later shapes `syscall_<arity>`
    (`runtime/pride_abi.c` provides `syscall_1..7` exactly so). The plain
    shape is a fixed-arity call into a variadic C function — the SysV
    `al` register protocol for varargs is unverified. Decide before any
    execution rung: rename *every* shape to `syscall_<arity>` (drops the
    glibc `syscall` allowlist row) or accept the plain call as-is.
17. **RUNTIME_ABI §7 doc drift**: the §7 table lists an `air4g_<name>_rd`
    / `_wr` globals-accessor family that has **no row** in
    `tests/abi/owed.tsv` (no emitted file references those accessors
    today). Reconcile when the globals rung lands — add the rows then, or
    delete the doc line now.
18. **`fiber_resume` is `-> i64` end-to-end** (rung 19 change to
    `stdlib/pride/effects.pie`): the C symbol returns `void*`, one
    pointer-width word; reading it as i64 keeps resume sites clear of the
    decision-2 ptr↔int trap. The ABI gate classifies by name, so the
    signature change is gate-neutral; note it here because it changed a
    stdlib declaration.
19. **Infer's silent arity advisories** — **resolved by rung 20**: the
    two showcase advisories were `demo_fiber_generator()` and
    `demo_scoped_prompt_continuations()` — zero-argument calls to
    `() -> T` functions. A `() -> T` signature stores its unit input as
    one parameter in the inference's `TY_FN` node, so `np = arg_count-1`
    counted1 against `na = 0` and every zero-argument call took the
    `np != na` branch's N3102 "too few arguments" (counted silently —
    N3102 prints only under `--lint`). `infer_call` now counts a *lone*
    unit parameter as zero parameters; `arity errors : 0` on the
    showcase, `--lint` clean on the repro (§5).
20. **`pfrontc` exits 1 with `errors: 0`** — **identified by rung 20**:
    it is the deliberate exit contract at `pfront_main.c3:1224-1227` —
    `2` = source errors, `3` = AIR 4 refusal, `1` = warnings present
    with zero errors, `0` = clean. The rung-19 scratch repros each
    carried ≥1 warning (ptr-let, spawn-only, extern, arity classes), so
    `errors: 0` with exit 1 is warnings-exit, not a crash or a masked
    failure. Gates treat ∈ {0,1} as success by design. Freezing the
    contract as this0/1/2/3 table is the remaining ruling (decide).

### 2.6 Execution claim (decide)

21. **No `.pie` execution harness exists** (removed with the backend
    layer; `tests/exec/*.air` are static reference artifacts). "Runtime
    execution" today means `make test-runtime` (C provider tests: fiber,
    HOSE, syscalls, atomics). The freeze statement must say which meaning
    it uses — or an execution harness must return. The showcase and
    `tests/exec/44_hybrid_scoped_effects.pie` are emission-verified and
    runtime-honest (real `fiber_entry`, handle-not-cell arguments,
    i64-typed resume), ready for a harness when one exists.

## 3. Closed by rung 19 (do not re-audit)

- **Fiber-op emission owed (RUNTIME_ABI §6)** — root cause was
  `register_fn` giving every bodyless multi-param `#extern` arity 1, so
  every ≥2-arg extern call became a wrong-arity trap-join. Fixed
  generically (signature-tuple expansion for bodyless externs); all fiber
  and non-fiber multi-arg externs now emit real calls. `known.tsv` row
  removed; showcase emits, checks, optimizes, and verifies (gate
  `630/630, zero ledgered`).
- **Module-alias value chains** — `try_resolve_module_chain` now has the
  alias path its call-side twin already had (`use os.linux.syscalls` +
  `syscalls.NR_CLOSE` used to leave the chain unbound and the emitter
  refused the module head as a value).
- **Module-qualified global reads** — `N_EXPR_FIELD` now handles a
  resolver-bound `LET`/`CONST`/`STATIC` target through its accessor
  instead of lowering the module namespace as a value.
- **Same-symbol / different-arity externs** — `register_fn`'s symbol
  dedup reused an entry regardless of shape, so `syscall0` could not
  register after `syscall2`. The dedup is now arity-aware (reuse only on
  identical shape; otherwise rename `sym_<arity>`), with a reuse
  fallback at both call sites.
- **`b_coerce` garble** — a trap-join opened inside `emit_loop_args`'s
  argument list because a carried variable had been retyped `ptr` by an
  earlier bad coercion; with types clean the back-edge emits normally.
  The general `let : T = <mismatched>` path was verified to trap per
  decision 2.
- **Showcase runtime honesty** — `fiber_spawn` gets a real `fiber_entry`
  (yields 1, 2, returns null — the `tests/exec/44` shape), resume/fuse
  take handles rather than cells, and `fiber_resume`'s i64 contract is
  documented at its declaration.

## 4. Gate state after rung 20

- `make test` — vision, pfront (260), conform (262), fmt (616/0),
  harness (examples STATUS: integration's marker cleared and the row
  now matches rc=0/errors=0), experiments, subtype, type-store, bounty,
  grown (**56 pass / 2 known / 0 refuse**), tokei, runtime,
  **abi-gate PASS** (625 emitted,183 refused, owed=4),
  **opt-gate PASS (631/631, zero ledgered, movement 2750)**.
- `make -C AIR test` — 385 programs, 95488 oracle observations +1548
  input checks + facts: PASS.
- `make test-pfront-air4-coverage` — 497/497.
- `make test-tokei` — contract PASS.

## 5. Closed by rung 20 (the fixes behind the cleared rows)

- **Clause catch-all patterns (§2.1 rows 1, 3)** — the refusal fired on
  the `| _ ->` clause, not on the tuple clauses: the clause emitter
  required `pat-tuple` at arity ≥ 2 (and at arity 0), so a wildcard
  catch-all over a spread parameter list refused honestly. A wildcard
  now emits with no per-slot test — it always matches, `bind_clause`
  binds nothing for it, and a non-terminal catch-all drops the
  unreachable clauses behind it.
- **`for` element binders (§2.1 row 2)** — `emit_for` allocated the
  loop *index* with `fresh(c, binder)`, which returns the plain binder
  spelling whenever it is still free; the element's `reg_var` a few
  lines later was then shadowed by the index's, so the binder read back
  as the i64 index and `p.x` over an array-of-structs element refused
  with no aggregate. The index now reserves `binder_1`. The same
  collision was a *silent* mis-lowering in passing tests: back-edges
  pushed the index twice (`jump ^loop(%x, %x)`) and `s = x` accumulated
  the index instead of the loaded element — the element path now emits
  the load (with a `zext` for narrow elements), which is why four
  `tests/opt/BASELINE.tsv` rows rose by 1–2 bindings (regenerated;
  movement 2749).
- **Trap-joins inside jump argument lists** — with the binder fix, a
  decision-2 mismatched carry (ptr pushed into an i64 loop parameter)
  opened its trap-join *between* `jump ^head(` and the argument,
  emitting `join … {` mid-line and producing unparseable AIR.
  `emit_loop_args` and the `for` entry edge now coerce every argument
  to plain strings first — the same rule `emit_edge` already states for
  join jumps — so conversions and trap-joins land before `jump ^head(`.
- **Silent arity advisories (§2.5 item 19)** — a `() -> T` signature's
  unit input is stored as one `TY_FN` parameter, so zero-argument calls
  compared `np = 1` against `na = 0` and advisory-ed N3102. `infer_call`
  counts a lone unit parameter as zero parameters (`np0` and `np`);
  showcase `arity errors : 0`.
- **Exit-1 source (§2.5 item 20)** — identified as the warnings exit in
  `pfront_main.c3` (`errors → 2`, `air refusal → 3`, `warnings → 1`,
  clean → 0), not a failure path.
- **Tensor `@` (§2.3 row 7)** — `lower_binary` routes `TOKEN_AT` to
  `lower_tensor_at`: both operands lower to their aggregate slots, the
  ranks/counts come from the `AggInfo` chain (the parser desugars
  `Tensor<T; d…>` to nested fixed arrays), and the contraction unrolls
  straight-line — `stack` for the result slot, `addr`/`load` per
  operand element, `mul`/`add` per product, `store` per output element.
  Covers dot (rank1·rank1), matrix·vector, and matrix·matrix with
  scalar `f32`/`f64`-width elements; inner-dimension mismatch, other
  ranks, non-scalar elements, and >4096 products refuse with their own
  messages. `examples/integration.pie` emits6 functions and verifies;
  `examples/STATUS.tsv`'s `air4` marker cleared (warnings/exit updated
  to the current0/0 — the old row's single warning no longer appears in
  default mode).
