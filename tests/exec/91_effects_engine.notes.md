# 91_effects_engine — round-02 agent 010 notes

An event system on algebraic effects: handlers, generics, and modules on the
axis agent 009 does not cover. One line per construct attempted: what happened,
and the exact diagnostic when something was refused.

## Acceptance (measured, 2026-12-14)

| gate | result |
|---|---|
| `./pfrontc tests/exec/91_effects_engine.pie -I stdlib -I . --plain --quiet` | `errors=0 warnings=14 modules=9` (all 14 are W4070, see findings) |
| `--emit-air-low --plain` | `errors=0` (exit 1 = warnings only; `air-low: 106 function(s) lowered`) |
| `./tmp/airtool verify-low tests/exec/91_effects_engine.low.air` | `verify-low: 0 error(s)` |
| `wc -l` | 843 (target ≥800) |
| `--dead-code` | `reachability: 0 unreachable of 74` — every function is reachable from `main` |
| `make test-pfront` | `pass=191 fail=0` |
| `bash tests/pfront/audit.sh` | `lowering audit: PASS (no file got worse)` (my file is new; baseline untouched) |

## The five "push hardest" items — 5/5 exercised

1. **Handler performing another effect (nesting)** — §6 `audited` (inner
   `handle` does not catch the `Audit` it performs; the outer arm does),
   §6 `nested_pair` (a `Log` performed under an inner handle, an `Ask`
   escaping to the outer arm, in one expression), §7 `dispatch_input`
   (performs `Fail` and `Ask` out of an arm-less computation into the
   scheduler's arms).
2. **Handler around a loop calling through 3 modules deep** — §8
   `run_scheduler` installs its four arms around a `while`; each iteration
   calls `dispatch_one` (this file) → `route.pump` (engine/dispatch) →
   `reduce.fold_ptr` / `util.mix` (engine/core) — three modules under one
   handler extent.
3. **Generic struct instantiated at ≥2 types in one program** — §2
   `Cell<i64>`/`Cell<*i64>`, `Pair<(i64,i64)>`/`Pair<(*i64,i64)>`, and a
   second container `Bag<i64>`/`Bag<*i64>` (Law 2: the pointer payload is
   how a struct-shaped payload reaches an `i64`-valued world).
4. **`enum` event type with several payload shapes dispatched by `match`** —
   §1 `Event` with six variants covering scalar (`Tick(i64)`), pointer
   (`Input(*i64)`), struct (`Route(RouteRec)`), enum (`Tagged(Phase)`),
   two-scalar (`Batch(i64,i64)`), and payload-free (`Quit`); §7
   `dispatch_one` dispatches all six by `match`.
5. **State threaded through handlers rather than globals** — no globals
   anywhere: `tl_log`/`g_log`/`rp_log`/`log_writes` are frame locals updated
   through the pointer-call pattern (`tally(&cell, v)`), and §6 `sampled`
   answers its two `Ask`s from a `table` binding that lives in the handler's
   own frame (read-only in the arm — see E3360 below).

## Construct ledger — one line per construct (attempted → worked/refused → exact error)

**Worked (all errors=0; the file also lowers with `verify-low: 0 error(s)`):**

- single-param function clauses `| x ->` → worked, errors=0.
- multi-param fns, tuple type + tuple pattern `fn f : (i64, i64) -> i64 | (a, b) ->`, incl. 3-param and mixed `(*[i64;8], i64, i64)` (Law 1) → worked, errors=0; every call site flattened to comma args.
- multi-file modules via `use engine.effects` / `use engine.core.util` / `use engine.core.reduce` / `use engine.dispatch.route` → worked, `modules=9`; also compiles with **no** `-I` at all (audit.sh runs it that way).
- generic structs at two instantiations each: `Cell<i64>`/`Cell<*i64>`, `Pair<(i64,i64)>`/`Pair<(*i64,i64)>`, `Bag<i64>`/`Bag<*i64>` → worked, errors=0.
- generic fn result `event_pair : Event -> Pair<i64, i64>` → worked, errors=0.
- function passed by name `apply_i(negate, 9i64)` (Law 3) → worked, errors=0.
- `type Str = str` + `.len` on `label_len("scheduler")` (Law 4) → worked, errors=0.
- array of structs by value `[i64; 16] -> i64` and `*[i64; 8]` params → worked, errors=0.
- array literal in `let`, mixed-constructor `[Event; 8]` queue, `[ev_tick(1i64); 8]` repeat → worked, errors=0.
- array index read `queue[head]`, `table[q …]` and write `(*p)[i] = v` → worked, errors=0.
- nested `match` on enums, wildcard `_` arms, payload binders `Tick(n)` / `Batch(a, b)` → worked, errors=0.
- statement `if` without `else` → worked, errors=0.
- `let x = match …` spanning lines → worked, errors=0.
- `while`, `for`, `do..while` loops → worked, errors=0.
- `let mut i = if <cond> then a else b` → worked in default mode (costs a silent `modal errors` counter — finding 3), errors=0.
- `effect E` / `op : i64 -> i64` decls + rows `! [Log, Ask, Fail, Audit]` → worked, errors=0.
- perform forms `E.op(x)` and `perform E.op(x)` → worked, errors=0.
- `handle` arms with `resume v` / `k v` / `k ()` → worked, errors=0.
- abort arm without `resume` (`Fail.abort c k -> c * 10i64`) → worked, errors=0.
- handle around a `while` loop with required annotation `let out : i64 = handle …` → worked, errors=0, lowered.
- handler arm calling a 2-arg module fn with an outer binding `k (store_peek(sp, q))` → worked, errors=0.
- handler arm reading outer frame state `k (table[q - …])` (read-only) → worked, errors=0.
- arm performing another effect with honest row (`dispatch_input : … ! [Fail, Ask]`) → worked, errors=0.
- nested `handle handle` in one arm expression (unparenthesized) → worked, errors=0.
- struct construction `RouteRec { src: .., dst: .. }` + field read `r.src` → worked, errors=0.
- struct payload inside enum `Event.Route(RouteRec)` and enum inside generic positions → worked, errors=0.
- `E.A(_)` underscore binder → worked, errors=0.
- `&arr[i]`, `*p.left`, `*[Event;4]` params, Event as param/return → worked, errors=0.

**Refused → exact error, workaround taken:**

- struct as enum payload `enum E | W(P)` → `E3353: enum payload field must be a single word: enum payloads are i64-valued (a scalar, a pointer, or the enum itself) -- box an array, tuple or struct behind *T` → boxed behind `*T` (`Input(*i64)`, `Bag<*i64>`); `Batch(i64, i64)` kept (two scalars are legal).
- `| Event.Batch(_)` for the 2-payload variant → `E3354: variant pattern has fewer binders than the variant has payloads` → two binders `Batch(a, b)`.
- assigning an outer local in an arm `x = v` → `E3360: effect handler arm assigns an outer local: handler frames do not persist outer state (the write is dropped between performs) -- accumulate through the resume value or the computation's dataflow` → pointer call `tally(&cell, v)` + resume-value threading + read-only frame state.
- `let x = a + b` with **two or more** leading-`+` continuation lines → binding vanishes: `E3005/resolve: undefined name` at next use + `W4001/resolve: unused binding (prefix with '_' if intentional)` → single-line sums across `part_a … part_c2` (one continuation line also works; two do not) — compiler defect, finding in the card's "refused" spirit.
- field access through pointer inside an arm `(*r).a` → front-end clean, `air-low: error: 11:35: in 'main.arm1': not lowered yet (this access path): field-access` → auto-deref read `k (p.a)` / pass value out first.
- tuple payload pattern in an arm `| Log.write (a, b) -> k (a + b)` → `E3005/resolve: undefined name` (the `k` binding is lost; earlier probes also hit lowerer `pat-tuple not lowered`) → single-binder payloads only; tuple *values* passed as comma args (tuples not first-class).
- block-bodied `handle` **without** result annotation → front-end clean, `air-low: error: 7:15: in 'main': cannot determine the result type of the handle expression` → `let r : i64 = handle …` annotation on every block-bodied handle.
- `use` of a non-`pub` decl under `--strict-vis` → `E3050/resolve: cross-module use of a non-pub declaration` (note-level W3050 by default) → not chased: no `pub mod` exists anywhere in stdlib/tests, no acceptance gate passes `--strict-vis` for this file.

**Not attempted (documented unavailable by the card):** string `++`, string indexing, `|x| expr` closure literals, `+=` (Agent-4 §49 defect — every accumulation here is `x = x + y`).

## Findings (compiler defects found while building this file)

Each has a minimal reproduction; none affect the acceptance gates.

1. **W4070 on every handler arm naming an imported effect op** —
   `warning [W4070/resolve] handler arm does not name a known effect
   operation`. Root cause read in `pfront/theory_effects.c3:280–370`:
   `HandlerCheck.collect` walks only the **entry root** tree for
   `N_DECL_EFFECT`, so ops declared in an imported module are invisible to
   it. The warning is spurious: downstream passes do see the arms
   (`eff-cont: 5 handlers (9 op arms)`, `row inference: 9 effects
   discharged`, emit+verify 0), and inlining the effect decl into the entry
   file silences it. My file's 14 warnings are exactly this (9 at the first
   checkpoint, +5 for the later handlers). Acceptance allows any warning
   count.
2. **Zero-parameter call increments the silent `arity errors` counter** —
   minimal repro: `fn zero : () -> E | () -> E.Q` called once as
   `let z = zero()` → summary `arity errors: 1` with **no diagnostic and no
   location** (8 calls → 8). My file has exactly one such call
   (`ev_quit()` in the §8 queue) → its `arity errors: 1`. `errors` stays 0
   and emit+verify are unaffected. Reference tests all show 0 because none
   call a `() -> T` function.
3. **If-expression as a `let` initializer increments `modal errors`** —
   minimal repro: `let i = if from < 0i64 then 0i64 else from` → summary
   `modal errors: 1 mismatches` (silent in default mode). My file has three
   such lets (`store_tail_sum`, `store_sum_range` ×2) → `modal errors: 3`.
4. **`--strict-types` segfaults on an if-expression `let`** — same repro as
   (3) compiled with `--strict-types` → **exit 139 (SIGSEGV)** inside
   `DiagBag.dump` (`pfront_core.c3:972`, called from `pfront_main.c3:1038`
   while printing diagnostics). Controls (`25`, `43`, `50`, `27`, skeleton)
   pass `--strict-types`; `tests/pfront/21_nested_init_if.pie` does *not*
   crash under it (its if-let shape differs), so this is a narrow,
   reproducible hardening bug: a compiler crash instead of a diagnostic.
   Not part of any acceptance gate; filed here as the minimal repro.
5. **W4012 fires on an exhaustive match whose scrutinee is an array
   element** — `match arr[0i64]` over an enum with every variant covered →
   `warning [W4012/resolve] match is non-exhaustive` (spurious: the
   lowerer still lowers it). Plain-parameter scrutinees are clean. My file
   avoids indexing inside `match` (the queue element is bound to `let ev`
   first, and `ev` is matched) — actually measured: binding to a local
   *before* the match silences it; only the direct `arr[i]` scrutinee
   warns.
6. **Audit marker gaps (7 nodes, benign)** — `--air-audit` on this file
   reports `examined=2252 unlowered=7`: the `type Str = str` alias decl,
   the `[0i64; 8]` array literal under its `let`, and five qualified
   variant references (`Phase.Blocked`/`Phase.Done`/`Phase.Ready`) that the
   audit labels `field-access`. All are consumed by other passes (the
   program emits and verifies); audit.sh only compares files already in
   `LOWERING_BASELINE.tsv`, so this is recorded, not gated.

## Shape notes worth keeping

- `handle handle x | …` (unparenthesized nesting) parses; a *parenthesized*
  handle `(handle … | …)` at statement level also parses (measured
  `errors=0`) — nesting trouble only appears when parens wrap an inner
  handle inside an arm.
- A handler arm may call any function whose row includes the op it resumes
  into; rows on *declarations* stay honest: pure fns (`dispatch_tick`,
  `dispatch_batch`, all of §4/§5) declare no row, `dispatch_input` declares
  `! [Fail, Ask]`, `dispatch_one` declares `! [Log, Ask, Fail, Audit]`, and
  `run_scheduler` declares nothing because its handle discharges every
  perform inside its own extent.
- `--dead-code` is the gate that matters for this card: 0 unreachable of 74
  means the §2 bag fns, §4 store ops, §5 classifiers, §6 handlers, §7
  dispatch split, and §8 scheduler are all reachable from `main`.
