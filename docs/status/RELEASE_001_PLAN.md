# Pridec 0.0.1 release plan — fixing the remaining conformance failures

**Branch:** `arena/ab4be01a-pridec` (base `af8894d`, pushed as `e215ebe`)
**Toolchain:** c3c 0.8.6 restored from Google Drive (`c3-linux-static.tar.gz`, id `1bQYniHyrAtdGHwslsOv4WcST7YAN4Qod`); `./pfrontc` builds with `bash scripts/pfrontc-build.sh`.
**Measurement (current):** `conformance pass=197 fail=65` on 262 cases, measured with `python3 conformance/run.py` after the `./pfrontc` rebuild from `pfront/pfront_resolve.c3`. Baseline at `af8894d` was `183/79`; the window's fixes brought it `183->191->193->196->197`, no regressions. `W4001` down 11→9, `E3005` down 11→7.
**Gating rule (standing):** real fixes only, commit each repair separately, gate after each, push after gating, measure before claiming. `--lint` remains opt-in (165/97 with `--lint`; 18 clean fixtures trip W3100/W4222; EXPECT-CLEAN forbids any diagnostic). `--strict-types` is inert for inference (`Inferencer.strict` never read in `report_mismatch`; always advisory W3100 "Pride is untyped") — type-warn/type-err contracts need real checks implemented.

This document answers: **how to fix the remaining failures, and what "complete" means for a defensible 0.0.1 release.** Every number is measured against the current compiler. Stale `docs/status/*.md` planning snapshots and the superseded `a7a6671`/pear2-wip state are not acceptance criteria; `BUGFIX_ROUND.md` and `tests/pfront/bug/known/README.md` are the authoritative current references for the legacy/AIR ledger.

---

## 1. What this window fixed (committed and pushed as `e215ebe`)

One root-cause repair, committed separately, rebased onto `af8894d`, pushed to `origin/arena/ab4be01a-pridec` (force-with-lease; the remote tip `8a4603e` was the pre-sandbox-reset tip whose fixes are already present at `af8894d`):

| Commit | Fix | Conformance impact |
|--------|-----|--------------------|
| `e215ebe` | `pfront/pfront_resolve.c3` — resolve `use <inline-mod> as x` then `x::member`: (a) `Loader.walk_imports` now checks an inline `mod` declared in the AST **before** calling `l.load()` (which emitted E2002 for inline mods not on disk); (b) `bind_one_import` registers the import-alias symbol in `NS_VALUE` (not `NS_TYPE`) so `try_resolve_qualified_call`'s inline-mod branch finds `m::sq`. Also removes leftover debug `printf`s. | `196/66 -> 197/65`; `58_use_alias` now CLEAN; `59_cross_module_collision` already CLEAN |

No regressions: genuine diagnostics still fire (verified against the baseline cases).

---

## 2. Why the type contracts cannot be satisfied by flipping a flag

`--strict-types` is a no-op for inference diagnostics. `Inferencer.strict` is set but `report_mismatch` never reads it — it always emits advisory `W3100` ("Pride is untyped"). `--lint` is not a viable default: with `--lint` the suite goes to `165/97` (18 clean fixtures trip W3100/W4222; EXPECT-CLEAN forbids any diagnostic). So fixing the type-warn/type-err/effect-warn contracts means **implementing checks**, not re-gating existing ones. Each check must emit the specific message the contract expects as an advisory `W31xx` — these are warnings, not errors, by design ("Pride is untyped").

Corpus-wide grep confirms the expected specific messages ("arithmetic on non-numeric operand", "too few arguments", "assigned value type does not match", "dereference of a non-pointer", "is not a boolean") are **not implemented**; only `3100–3104` exist while contracts expect the `3100–3199` band.

---

## 3. The 65 remaining failures, grouped by root-cause cluster

Measured with `conformance/run.py` against the rebuilt `./pfrontc`.

### Cluster A — Missing type-check diagnostics (~29 cases)

These are `type-warn`/`type-err`/`effect-warn` contracts whose check is not implemented, so the compiler emits nothing where the contract expects a specific message. All are advisory contracts; Pride is untyped by design.

Representative cases: `04_if_cond_not_bool`, `05_arity_too_few`, `06_arity_too_many`, `07_arith_nonnumeric`, `08_mixed_numeric`, `10_field_nonstruct`, `11_logical_nonbool`, `12_index_nonindex`, `15_effect_undeclared`, `21_generic_constraint_violated`, `24_struct_field_mismatch`, `26_mutate_immutable`, `27_assign_type_mismatch`, `28_return_type_mismatch`, `30_union_subtype_bad`, `33_handler_partial_leak`, `36_deref_nonpointer`, `38_shift_float`, `39_compare_kinds`, `41_matmul_mismatch`, `44_if_typed_branch_warns`, `56_concrete_field_still_warns`, `61_aggregate_cmp_warns`, `62_bool_order_warns`, `64_call_nonfn_warns`, `69_tensor_elemwise_mismatch`, `81_clause_guard_typed`, `82_xmod_arg_check`, `83_xmod_field_check`. Type-err subset: `243_enum_payload_oversize`, `244_enum_payload_multi`, `252_enum_pattern_binder_overflow`.

**Fix:** implement the missing checks in `pfront/pfront_infer.c3` (and `pfront/pfront_check.c3` where theory passes honour their own `strict` flags), emitting the specific `W31xx` message each contract expects, starting from the `// type-warn` / `// type-err` contract tag and expected message text in the `.pie` file. Do NOT make these errors.

Confidence: **high** — missing messages verified absent by grep; implementation sites identified.

### Cluster B — Spurious warnings on valid programs (~16 cases) + unimplemented irdl features (~4 cases)

Valid programs that should be `EXPECT-CLEAN` but are rejected by a false-positive warning, plus theory-layer features not yet implemented.

| Diagnostic | Cases | Root cause | Fix |
|------------|-------|------------|-----|
| `W4130` "modulus may be zero" | `129_effect_compose`, `142_ring_buffer`, `143_number_theory`, `147_effect_result`, `188_channel_ops`, `194_compression` | Literal nonzero divisor flagged as possibly zero. | Teach modulus analysis about nonzero constants/ranges. |
| `W3010` "binding shadows" | `74_handler_resume`, `129_effect_compose`, `168_effect_io`, `208_multiarm_handler` | False shadowing across distinct scopes/arms. | Scope-aware shadow check. |
| `W4051`/`W4130` | `90_poison_freeze`, `91_trap_assume`, `134_ub_divide` | `assume`/`ub!` outside `unsafe` on code that is provably safe. | Context-aware handling. |
| `E3422` "guarded irdl rules not supported" | `79_irdl_guarded` | Theory-layer feature; not required for 0.0.1. | Document as known limitation (Cluster D). |
| `E3422` "variadic irdl operands" / `E3412` | `80_irdl_variadic` | Theory-layer feature; not required for 0.0.1. | Document as known limitation (Cluster D). |

Confidence: **high** — each false positive isolated to a single diagnostic code.

### Cluster C — Remaining name-resolution / parse-error cascades (~12 cases)

| Case | Symptom | Disposition |
|------|---------|-------------|
| `01_undefined_name` | E3005 "unresolved name", contract wants "undefined name" text | EXPECT text mismatch; case-by-case. |
| `02_dup_binding_pattern` | W3010 shadow where contract wants "duplicate binding" text | EXPECT text mismatch; case-by-case. |
| `47_class_guidance` | E1050 parse error at 2:1 + 4 compile errors | Parse error; review contract / parser. |
| `66_pgen_metavars` | E1050 parse error + errors | Parse error; review contract / parser. |
| `70_if_assign_hint` | E1050 cascade → E3005 | Parse error cascade; review contract / parser. |
| `75_with_binding` | E1050 "expected an expression" on `with` + E3005 | `with` form not parsed/resolved; case-by-case. |
| `78_standalone_graph` | 9 errors/warnings | Module/graph context resolution; case-by-case. |
| `124_higher_order` | E1050 on `| x -> f(g(x))` closure syntax | Parse error on closure syntax; review contract / parser. |

Confidence: **medium** — these are small repros but touch the parser/EXPECT contract text, not pure resolution.

### Cluster D — Defer to post-0.0.1 (documented known limitations) (~4 cases)

`79_irdl_guarded`, `80_irdl_variadic`, `257_comptime_stage_generic`, and the `ub!`-outside-`unsafe` aspect of `134_ub_divide`. These are feature gaps, not bugs in implemented behavior. Document in `CONFORMANCE.md` / `KNOWN_FAILURES.tsv` with rationale; defer to 0.1.0.

### Cluster E — Lint, opt-in (~4 cases)

`18_match_nonexhaustive`, `35_match_no_catchall`, `260_lint_self_assign`, `261_lint_const_condition`. `--lint` is opt-standing; these are not 0.0.1 acceptance criteria unless run without `--lint`. `35_match_no_catchall` also has an EXPECT lint-text mismatch.

---

## 4. Definition of "complete" for 0.0.1

A defensible, evidence-backed 0.0.1:

**Conformance (the executable spec):** all 262 conformance cases pass (`conformance pass=262 fail=0`). This means no valid program is rejected by a spurious diagnostic (Cluster B), every implementable type-warn/type-err contract produces its expected advisory (Cluster A), and every defined name/reference resolves (Cluster C).

**Gates all green:** `pfront`, `selftest`, `hardening`, `audit`, `exec-c`, `lair --check`, `tokei`, plus conformance `262/0`.

**Explicitly OUT OF SCOPE for 0.0.1** (0.1.0+ language features, per `HONEST_STATUS.md` / `BUGFIX_ROUND.md`): module system beyond inline `mod`, MSP, async, traits, `?`, operator overloading, DWARF, Windows/macOS, cross-compile, incremental compilation, package manager, GC/ARC, concurrency. The AIR 2.2 lowerer defects (`fmt` truncation, ENOSPC silent writes, `add_decl` 4096 cap, short-circuit exponential, 64-arm cap) documented in `tests/pfront/bug/known/README.md` are out of scope for the front-end 0.0.1; tracked separately in that ledger.

**Not a 0.0.1 criterion:** legacy conformance 261/262 and exec 44/47 — `BUGFIX_ROUND.md` marks these as frozen, predating the current pipeline.

---

## 5. Completion path (ordered, measurable)

Per standing rules: **real fixes only, commit each repair separately, gate after each, push after gating.**

1. **Cluster B spurious warnings — quick wins.** Fix `W4130`, `W3010`, `W4051` false positives. Each: minimal repro → implement → measure (zero regressions) → commit → push. Expected ~16 cases.
2. **Cluster C resolution.** Case-by-case fixes for `75_with_binding`, `78_standalone_graph`, `124_higher_order`, and EXPECT-text cases `01`, `02`. Expected ~8 cases.
3. **Cluster A type checks — the big one.** Implement ~29 missing type-check diagnostics one contract at a time, each emitting its expected `W31xx` advisory. Commit each check separately. Expected ~29 cases.
4. **Cluster D.** Document as known limitations; defer to 0.1.0.
5. **Cluster E.** Lint is opt-in; no 0.0.1 action unless run without `--lint`.
6. **Final:** full gate sweep, confirm `conformance pass=262 fail=0`, tag/cut 0.0.1.

**Measurement discipline:** before claiming any fix, run `python3 conformance/run.py --report /tmp/c.json` and diff against the `197/65` baseline; confirm zero regressions in other gates; state confidence per cluster (high for A/B/C; medium for parser/EXPECT-text cases).

---

## 6. Confidence and caveats

- **High confidence** in the 197/65 measurement and cluster breakdown: all numbers re-measured against the restored c3c 0.8.6 toolchain after rebuilding `./pfrontc`.
- **No regressions** introduced by `e215ebe`; `58_use_alias` and `59_cross_module_collision` are now CLEAN.
- The pre-existing in-progress `pear2`/AIR dirty tree (80+ modified tracked files + many untracked files) predates this conformance work and is intentionally **not** part of these commits; only `pfront/pfront_resolve.c3` was committed for this repair. It is unrelated to conformance and left uncommitted in the working tree.
- `docs/status/HONEST_STATUS.md`, `FRONTEND_STATUS.md`, `CONFORMANCE.md` are stale and must not be used for scope or numbers.
