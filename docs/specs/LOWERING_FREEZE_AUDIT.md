# Lowering-semantics freeze audit

*Status (rung 21, this branch): every recorded ledger is enumerated below
with its current row count and what each remaining row blocks. The audit
closes with the complete list of items that must land — or be explicitly
accepted as permanent — before AIR 4 lowering semantics can be declared
frozen. Rung 20 cleared §2.1 rows 1–3, §2.3 row 7, and §2.5 items 19–20;
rung 21 cleared §2.1 rows 4–5 (volatile + dyn), resolved §2.5 items 16,
17, 20 and §2.6 item 21 (execution frozen lowering-only "for now"), and
renamed every `syscall` shape; the fixes are recorded in §5.*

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
| `tests/grown/AIR4_KNOWN.tsv` | **0** | grown corpus sources air4 refuses to lower (NOLOWER) — rows 15/21/37 cleared by rung 20, rows 51/m03 (volatile, dyn cast) by rung 21 (§5); the file is comment-only |
| `tests/abi/owed.tsv` | 4 | emitted externs intentionally unprovided (`emit`, `keep`, `sink`, `take`, owner `defer_exec`) |
| `examples/STATUS.tsv` `air4` column | **0** | `integration.pie`'s `@` refusal cleared by rung 20 — the tensor matmul lowers (§5) |
| `tests/opt/BASELINE.tsv` | 634 | measurement rows (not deltas); gate target is `634/634, zero ledgered` (rung 21 regenerated it: dy02/if02 and one more legacy file now emit) |
| RUNTIME_ABI §8 | 6 | recorded ABI 3.1 → AIR 4 + HOSE semantic deltas |

## 2. Open items before semantics are frozen

Each item is `must-fix` (blocks the freeze), `decide` (needs an explicit
accepted-delta ruling), or `accept` (already an accepted delta; listed so
the freeze statement can cite it).

### 2.1 NOLOWER refusals — `tests/grown/AIR4_KNOWN.tsv` (must-fix or accept per row)

Rows 1–3 were **cleared by rung 20**; rows 4–5 were **cleared by rung
21** (§5). The ledger is empty (comment-only):

4. **`51_atomic_c_target.pie`** — *assignment only to plain locals
   (volatile `*vp` place)* — **cleared by rung 21**: AIR 4 gained a
   volatile pair in the spec, checker, and optimizer (`vload` /
   `vstore`, `AIR/specs/air.md` + `AIR/src/*`), and the emitter
   lowered `volatile *vp = 3` to `vstore` and `let v = volatile *vp`
   to `vload`. The optimizer keeps both (they are not `pure`) and a
   `vstore` invalidates all forwarded load/store facts.
5. **`m03_method_refusals_and_shapes.pie`** — *cast target not
   representable in AIR 4 (`dyn Area`)* — **cleared by rung 21**: the
   emitter now builds the trait object at the cast (a per-cast stack
   vtable of `{fnptr, env}` pairs resolved against the operand's
   static type, plus the `{vtable, data}` slot the dyn type names) and
   dispatches `d.area()` through `calli` with the receiver riding the
   env operand (env-first: the callee's first parameter is `Self`).
   Static interface calls (`sq.area()`, `Area.area(ci)`, bare
   `area(b)`) call the impl directly under a qualified
   `Iface_Base_method` name.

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
    `syscall`** — **resolved by rung 21 (user ruling)**: every shape is
    renamed at the source — `stdlib/os/linux.pie`'s `syscall0..syscall6`
    now declare `#extern("syscall_1")` … `#extern("syscall_7")`, matching
    the providers `runtime/pride_abi.c` already exports, and the glibc
    `syscall` row is dropped from `tests/abi/libc_allowlist.txt` (the
    abi-gate classifies the new symbols as `provided`). The register_fn
    arity-rename fallback stays as a safety net. A proper variadic
    `@syscall` AIR 4 ABI attribute is planned for the backend rung and
    is not needed for lowering.
17. **RUNTIME_ABI §7 doc drift** — **resolved by rung 21 (user
    ruling)**: the phantom `air4g_<name>_rd` / `_wr` accessor line is
    deleted from the §7 table (no emitted file references the accessors;
    the globals rung adds real rows if/when emission lands).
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
    failure. Gates treat ∈ {0,1} as success by design. **Frozen as
    rung 21 (user ruling)**: the 0/1/2/3 exit contract stands as
    identified — 0 clean, 1 warnings, 2 source errors, 3 AIR 4
    refusal — with no change to `pfront_main.c3:1224-1227`.

### 2.6 Execution claim (decide)

21. **No `.pie` execution harness exists** (removed with the backend
    layer; `tests/exec/*.air` are static reference artifacts). "Runtime
    execution" today means `make test-runtime` (C provider tests: fiber,
    HOSE, syscalls, atomics). The showcase and
    `tests/exec/44_hybrid_scoped_effects.pie` are emission-verified and
    runtime-honest (real `fiber_entry`, handle-not-cell arguments,
    i64-typed resume), ready for a harness when one exists.
    **Frozen by rung 21 (user ruling)**: the execution story is
    *lowering-only for now — we will come to it soon*; the freeze
    statement uses that meaning and no harness is owed by this rung.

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

## 4. Gate state after rung 21

- `make test` — vision (4/4 after restoring the goal sentence the
  external README revision dropped), pfront (260), conform (262), fmt
  (616/0), harness (examples STATUS: integration's marker cleared and
  the row matches rc=0/errors=0), experiments, subtype, type-store,
  bounty, grown (**58 pass / 0 known / 0 refuse** — both remaining
  rows cleared), tokei, runtime,
  **abi-gate PASS** (628 emitted,180 refused, 62 distinct externs,
  owed=4 — three previously-refused legacy files now emit),
  **opt-gate PASS (634/634, zero ledgered, movement 2755)**.
- `make -C AIR test` — 385 programs, 95488 oracle observations +1548
  input checks + facts + the markdown-EBNF differential (3070 accepted)
  and DFA/LR stream agreement (20525 checks) with the new `vload`/
  `vstore` witnesses: PASS.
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

## 6. Closed by rung 21 (the fixes behind the cleared rows)

- **Volatile load/store (§2.1 row 4)** — AIR 4 gained `vload` and
  `vstore` end-to-end: keyword/Tag/classification/suggestion entries,
  parsing as the annotated-unary and binary memory bindings (the
  `mem` EBNF rule now reads `"store" | "addr" | "vstore"` and the
  `operation` production a `vload` line — `grammar.py`'s markdown
  differential and the C++ grammar rules were updated in lockstep),
  verify typing that mirrors `load`/`store`, write-back annotation for
  `vload`, and optimizer rules: neither op is `pure` (no fold, CSE,
  or dead-result removal), a `vstore` clears the whole
  forwarded load/store fact map, and a `vload` is never a forwarding
  source. The emitter unwraps `volatile *p` in both directions —
  assignment emits `vstore`, the value form emits `vload` — and a
  `volatile` over anything but a dereference refuses with its own
  message.
- **`dyn` interface cast + dispatch (§2.1 row 5)** — `ty_from_node`
  maps an interface-resolved type name to the memoized `{vtable,
  data}` pair layout and `Self`-in-impl to the implementing type; the
  cast `e as dyn I` builds a per-cast stack vtable (one `{fnptr, env}`
  slot per interface method, env `0 : ptr` for static impls, impl
  picked by the operand's static type) and stores `{vtable, data}`.
  `d.m(…)` loads the slot for the method's position and emits
  `calli(%fn, %data, args…) : T` — the receiver rides the env operand
  under the env-first convention (the callee's first parameter is
  `Self`), the explicit argument list carries only the declared
  parameters after `Self`. No AIR spec change was needed: `fnptr` and
  `calli` already exist (decision 5).
- **Static and bare interface calls (uncovered by row 5's file)** —
  `sq.area()`, `Area.area(ci)`, and bare `area(b)` all bind to the
  impl (qualified `Iface_Base_method` name, receiver as argument 0 or
  the first argument for the type-name spelling) instead of falling
  into the trap/import path; a dyn first argument dispatches through
  the vtable. This cleared three previously-refused legacy corpus
  files (`dy02_dyn_trait_objects`, `if02_bare_method_call`, +1) —
  their two phantom method externs (`area`, `scale`) disappeared with
  it, and the opt baseline regenerated to 634 rows.
- **`syscall` shape renames (§2.5 item 16)** — see the item: source
  `#extern` names now match `runtime/pride_abi.c`'s `syscall_1..7`,
  and the glibc `syscall` allowlist row is gone.
- **RUNTIME_ABI §7 phantom accessor line (§2.5 item 17)** — deleted.
- **README goal sentence (gate fix)** — the external `a63e24a`
  ("Revise README…") replaced the verbatim goal quote, which broke
  `tests/vision/run.sh` (4/4 required); the original sentence is
  restored under its heading and the revised pitch is kept as a
  separate quote.
