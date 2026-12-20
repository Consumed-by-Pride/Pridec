# Lowering-semantics freeze audit

*Status (rung 19, this branch): every recorded ledger is enumerated below
with its current row count and what each remaining row blocks. The audit
closes with the complete list of items that must land — or be explicitly
accepted as permanent — before AIR 4 lowering semantics can be declared
frozen.*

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
| `tests/grown/AIR4_KNOWN.tsv` | 5 | grown corpus sources air4 refuses to lower (NOLOWER) |
| `tests/abi/owed.tsv` | 4 | emitted externs intentionally unprovided (`emit`, `keep`, `sink`, `take`, owner `defer_exec`) |
| `examples/STATUS.tsv` `air4` column | 1 | `integration.pie` — tensor-matmul operator has no AIR 4 form |
| `tests/opt/BASELINE.tsv` | 630 | measurement rows (not deltas); gate target is `630/630, zero ledgered` |
| RUNTIME_ABI §8 | 6 | recorded ABI 3.1 → AIR 4 + HOSE semantic deltas |

## 2. Open items before semantics are frozen

Each item is `must-fix` (blocks the freeze), `decide` (needs an explicit
accepted-delta ruling), or `accept` (already an accepted delta; listed so
the freeze statement can cite it).

### 2.1 NOLOWER refusals — `tests/grown/AIR4_KNOWN.tsv` (must-fix or accept per row)

1. **`15_match_tuple.pie`** — *clause pattern does not match the
   parameter list (tuple patterns)*: `register_fn`'s spread branch
   requires `fp.child_count == input.child_count`; this source's clause
   pattern disagrees with its signature tuple. Needs clause-pattern
   elaboration (or an accepted-delta ruling that mismatched patterns
   refuse honestly).
2. **`21_array_of_structs.pie`** — *field access on aggregates not yet
   elaborated*: the `N_EXPR_FIELD` aggregate path only reads fields whose
   base already carries an `AggInfo` layout; this source's array-of-struct
   access does not. Needs aggregate elaboration through array elements.
3. **`37_clauses_multi.pie`** — *clause pattern does not match the
   parameter list*: multi-clause declarations whose per-clause patterns do
   not re-spread the signature tuple. Same blocker as row 1, multi-clause
   form.
4. **`51_atomic_c_target.pie`** — *assignment only to plain locals
   (atomics)*: atomic stores require a plain-local destination; this
   source assigns through a richer place. Needs atomic place lowering
   (AIR 4 kernel has `atomic_*` ops; the frontend place restriction is
   what refuses).
5. **`m03_method_refusals_and_shapes.pie`** — *cast target not
   representable in AIR 4 (enum Area)*: casting to an enum has no AIR 4
   cast form (enums lower as integer tags; the cast site has not adopted
   the retag). Small, but it is the last cast-family refusal.

### 2.2 Owed externs — `tests/abi/owed.tsv` (decide)

6. **`emit`, `keep`, `sink`, `take`** — source-declared lowering-only
   test stubs (owner `defer_exec`). They are never linked because no
   `.pie` execution harness exists (execution moved out with the backend
   layer). Freeze requires either an execution story (harness + these
   stubs implemented or the tests re-pointed at real providers) or an
   explicit ruling that lowering-only tests stay non-executable
   permanently.

### 2.3 Refusal ledger — `examples/STATUS.tsv` (must-fix or accept)

7. **`integration.pie`** — `@` (tensor matmul) has no AIR 4 form; open
   in `AIR4_NEEDS`. Either lower it or record it as a permanent refusal
   in the freeze statement (the file remains front-end-verified).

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
19. **Infer's silent arity advisories**: `pfrontc` reports
    `arity errors : 2` on the showcase (N3102 counted by
    `pfront_infer.c3`, no diagnostic printed in default mode, emission
    unaffected). Pre-existing; identify the two call sites and either fix
    the inference or clear the count before the freeze statement claims a
    clean arity story.
20. **`pfrontc` exits 1 with `errors: 0`** on some sources (repros
    `a_ptrlet`, `e_spawnonly`, `g_plainextern`, `k_spawn1`, `l_arity` in
    the rung-19 scratch suite). Gates treat exit ∈ {0,1} as success, so
    nothing fails today, but the exit-1 source must be identified before
    the frontend contract is frozen.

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

## 4. Gate state at this audit

- `make test` — vision, pfront (261), conform, fmt (614/0), harness,
  experiments, subtype, type-store, bounty, grown (53 pass / 5 known /
  0 refuse), tokei, runtime, **abi-gate PASS**, **opt-gate PASS
  (630/630, zero ledgered, movement 2751)**.
- `make -C AIR test` — 385 programs, 95488 oracle observations + facts:
  PASS.
- `make test-pfront-air4-coverage` — 497/497.
- `make test-tokei` — contract PASS.
