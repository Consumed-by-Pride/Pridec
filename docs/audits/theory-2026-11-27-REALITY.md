# Theory-layer reality check — 2026-11-27

Question: **is the theory layer really working — what is stub and what works,
as of tip `4a83481` (+ the driver fix in this commit)?** The 2026-10-01 audit
(`theory-2026-10-01/`) traced call paths at pinned commit `7e25543` on the
PEAR/LLVM line. This one re-verifies on TODAY's tree and TODAY's shipping
backend — the C emitter (`--emit-c`, air_low → air_c) — with live A/B probes.

Method: pipeline read (`theory_check.c3` init/run/report, all 1,212 lines),
driver read (`pfront_main.c3` call sites), cross-consumer greps (core ↔ theory,
NF flag writers→readers), and **execution probes**: every claim below marked
`probe` was run against the freshly built binary, theory ON vs `--no-theory`,
compiled by gcc and executed.

---

## 1. Live A/B probes (the layer's load-bearing claims)

| probe | theory ON | --no-theory | verdict |
|---|---|---|---|
| `comptime` forced evaluation (`comptime.pie`) | exit **42** | FRONT (no C emitted) | **T: real** — comptime/peval is the only implementation of the feature |
| user rewrite at `\|>` (`rewrite_semantic_change.pie`) | exit **42** | FRONT | **T: real** — RwSites/TRS is the only implementation |
| scoped effect `handle perform ask * 2 \| ask -> resume(21)` | exit **42** (3/3 runs) | exit **42** | handlers lower end-to-end in air_low (`N_EXPR_HANDLE`); theory-independent on the C line — **October audit said exit 0 = unimplemented; that was the LLVM line** |
| plain / higher-order lambda | 42 / 42 | 42 / 42 | air_low lowers lambdas itself now; NbE is no longer the only path on this line |
| optimizer: dead local + `x*1` + `x+0` + `if false` | dead var GONE, `x*1→x`, `x+0→x`, 2 temps | dead var stored, identities literal, 5 temps | **T: proven** — theory_opt+theory_live change the emitted C (diff in §4) |
| match 5 arms + wildcard | exit 129, correct | exit 129 | correct if-chain on the C line; `NF_DENSE_SWITCH` hint has **no consumer on this line** (its reader lives in air_lower, the λ̄μμ̃ path, which pfrontc never invokes) |
| non-exhaustive match | report: `1 non-exhaustive (1 with witness)` | — | pglcert produces a real counterexample |
| stage escape | **E3202** hard | accepted | MSP staging enforces |
| alias cycle `type T = T` | **E4240** hard | accepted | stratified checker enforces |
| unknown dialect opcode | **E3210** hard | accepted | IRDL name validation enforces |
| registered opcode without lowering rule | air-low refuses: "no lowering rule for these operands, no executable meaning" | same | honest refusal (October: silently returned 0) |
| `--subtype-selftest` | **47/47 PASS** (56 queries, 40 proved, 15 refuted) | — | engine selftest |
| `--theory-metadata-selftest` | **PASS (0 failures)** | — | egraph clone metadata preservation |
| `--no-verify` (was audit H5) | **FIXED now** — emits and runs (42) | — | previously skipped theory+lowering+emission while printing `errors: 0`; only the AST verifier is optional now |

The optimizer A/B, in full (`opt1.pie`, pride_main only):

```c
/* theory ON */                    /* --no-theory */
int64_t _m6;                       int64_t _m8, dead;
_t4 = (x + x);                     dead = INT64_C(99);
_t5 = (_t4 - x);                   _t4 = (x * INT64_C(1));
_m6 = _t5;  return _m6;            _t5 = (x + INT64_C(0));
                                   _t6 = _t4 + _t5; _t7 = _t6 - x;
                                   return _m8;
```

## 2. Wiring (all 47 modules)

`TheoryPipeline.init` mallocs and inits **every** module (nothing is left
null), `run()` walks them in the documented order, `report()` prints honest
per-pass counters (zero rows when nothing happened), and `pfront_main`
constructs one pipeline per file in `compile_one()`. `setengine` is allocated
and attached to the MatchRefiner (`refiner.attach_engine`) — the October note
"dev lacks the bridge" predates PR #17 landing; the bridge is live.

`--no-theory` skips ONLY the pipeline; dialect **elaboration** still runs
(driver re-creates the DialectTable when theory didn't) — mandatory semantics
stay mandatory.

## 3. Per-module verdicts

Classes: **T** = mutates the AST you compile (end-to-end); **F** = fact a
consumer reads; **A** = real analysis, diagnostics/report only; **S** =
support used by T/F modules; **D** = real machinery, no production consumer.
Line counts are today's.

| module | LoC | class | evidence / limit |
|---|---:|---|---|
| theory_stage (comptime+peval) | 896 | **T** | probe: 42 vs FRONT; forced comptime, static-loop unroll, partial eval |
| theory_rwsite | 394 | **T** | probe: rewrite 42 vs FRONT; replaces `\|>` subjects |
| theory_trs (+trs_proof) | 1096+804 | **T/S** | ordered rewriting w/ fuel at sites; LPO/critical-pairs run on each used rule set |
| theory_egraph (+eclass) | 962+286 | **T/S at sites** | saturation inside RwSites (`use_egraph=true` default); metadata selftest PASS; NOT global saturation over all arithmetic |
| theory_nbe | 919 | **T** (redundant on C line) | mutates AST; probe: lambdas run with or without it here — its end-to-end necessity is backend-dependent |
| theory_opt (+live) | 1670+1039 | **T/F** | probe: DCE + algebra in emitted C; live's dead-def set is the consumer |
| theory_term | 509 | **S** | hash-cons/clone under the rewriters |
| theory_irdl | 1438 | **T(validate)/D(lower)** | E3210 probe; elaborate lowers only registered rules — `add_lowering` still has no caller, so user opcodes refuse with a diagnostic instead of compiling |
| theory_msp | 665 | **A→hard** | E3201/E3202 probes (via resolve) |
| theory_stratified | 710 | **A→hard** | E4240 probe |
| theory_verify | 461 | **A (guard)** | snapshot diff runs every pipeline; catches tree corruption at the pass |
| theory_pglcert | 835 | **A** | witness probe; NF_EXHAUSTIVE has no downstream reader (front ext writes its own) |
| theory_subtype (+engine, setops, subtype_full) | 1564+1014+639+1045 | **A/S** | 47/47 selftest; MatchRefiner bridge live; W-lints only |
| theory_quals | 1061 | **F(narrow)/A** | NF_PURE_FN/NF_READONLY_PARAM consumers are in air_lower (λ̄μμ̃ path, not invoked by pfrontc); CRDT eats NF_PURE_FN internally. H1 capture-claim hazard unreachable on the C line — C emits no LLVM attrs |
| theory_crdt | 1066 | **A** | NF_INDEPENDENT/NF_REDUCTION: writers=1, readers=0 (dormant) |
| theory_matching | 1345 | **A→F(other line)** | NF_DENSE_SWITCH: reader only in air_lower (not pfrontc) |
| theory_absint | 1259 | **A** | intervals/signs/nullness; NF_BOUNDS_PROVEN: readers=0 (dormant) |
| theory_symexe | 1479 | **A** | bounded path forking, contradiction notes |
| theory_effects (+effcont, cps, ub, linearity) | 722+1024+1883+599+1207 | **A** | handler/row diagnostics; CPS/cont-tree are models — no emitter consumes them |
| theory_modal | 764 | **A/S** | scoped registry feeds handlers checks; subtype cache used by bidi |
| theory_cmtt (+cmtt_meta, hered) | 649+286+1407 | **A** | judgments reported (4 on probe file); hered normalizes aux terms, no reification |
| theory_dataflow | 1011 | **D** | four bitvector solvers, no consumer of DfBundle |
| theory_ssa | 1393 | **D** | real dominance/frontier/phis, dump only |
| theory_irdlssa | 309 | **A** | constraint union-find reports |
| theory_defun | 636 | **A/S** | NF_ADDR_TAKEN feeds NbE/CRDT; NF_NOESCAPE dormant |
| theory_mu/records/session/sct/bidi/rowinfer | 845/1061/1235/997/767/834 | **A** | real decision procedures; diagnostics only |
| theory_bridge | 525 | **S** | feature scan gates report rows |
| theory_check | 1212 | **S/T/A** | the pipeline itself + gradual sorts |
| theory_poly | 804 | **A/F(narrow)** | solves signatures; type_slot fallback only |

## 4. Line accounting (of the 44,051 theory lines)

| class | lines | share |
|---|---:|---:|
| T — production transforms (stage, rwsite, trs, egraph+eclass, opt, nbe, term, trs_proof, irdl-validate half) | ~9,700 | 22% |
| F — facts with a live consumer (live, quals-narrow, matching-hint, poly, defun-narrow) | ~4,900 | 11% |
| A — real analyses, diagnostics/verification only (the rest of the advisory layer) | ~23,800 | 54% |
| D — disconnected machinery (dataflow, ssa, irdl-lowering half) | ~3,900 | 9% |
| S — support/orchestration (term, bridge, check, setops…) counted within above | — | — |

So: roughly a **third of the layer changes the program you compile or blocks
bad programs at compile time**; half is genuine advisory analysis whose output
no downstream stage reads yet; ~9% is honest machinery waiting for consumers.

## 5. What changed vs the October audit

1. **Handlers work end-to-end now** (was exit-0-unimplemented on the LLVM line; the C line lowers handle/perform/resume).
2. **Optimizer proven on the shipping line** with an artifact diff (DCE + identities).
3. **Dialect opcodes refuse loudly** instead of silently lowering to nothing.
4. **H5 fixed in this commit**: `--no-verify` no longer skips theory/lowering/emission.
5. **H1/H2/H4 (LLVM attribute hazards) are unreachable on the shipped C line** — their consumer, air_lower, is never invoked by pfrontc. They remain valid for the λ̄μμ̃/LLVM research path.
6. Dormant facts (bounds/independent/reduction/recursive-ty/noescape/tail/exhaustive) remain dormant — see the table above; do not cite them as features.

## 6. What "working" still does not mean

- No pass except comptime/rewrite/staging/alias-cycle/dialect-names can reject a program — everything else advises.
- The selftests (47/47, metadata PASS, 386 record-law checks) test the algorithms' internal laws, not your program's correctness.
- IRDL is a name validator + refuser, not a dialect compiler (zero registered lowering rules).
- Reports count invocations, not proven properties.
