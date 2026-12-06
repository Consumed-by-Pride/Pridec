# The frontend >150k LoC campaign

Scope per the owner: **the frontend is everything that emits AIR** —
`pfront/*.c3` (front end + theory layer) and `pfront/pear_ir/*.c3` (AIR and its
emitters). The separate backend consumes AIR → `.lair` (`lairc`); the
`.lair → .ll` vs "rewrite LLVM in Pride" decision stays with the owner and is
out of scope here.

## Where we are

| date | frontend `.c3` LoC | commit |
|---|---:|---|
| 2026-11-27 start | 104,486 | 4a83481 |
| theory-to-work pass 1 (switch dispatch, bounds elision, LICM, strength reduction) | ~104,900 | ee178fe, fe7b0d9, ae880e5 |
| §11.9 phase 1 (record params, anytype, zero-cost coercion) | 105,106 | 19acf08 |
| §11.9 open rows + field checking | 105,306 | 889eded |
| §11.7 multi-shot resumption (replay + stale trap) | 105,399 | d9a13b4 |
| dormant-fact consumers (NF_TAIL fuse, NF_RECURSIVE_TY fwd typedefs, NF_NOESCAPE env elision) | 105,530 | 5583e1f |
| semantic batch (definite assignment E3060, static-range for unroll, pure-result W4200) | 106,353 | cf16fa4 |
| string-switch dispatch + fat-equality fix (str compares by content, length jump table, PGL W4040 fix) | 106,586 | 9c53199 |
| §11.10 callconv plumbing (attrs ride source -> AIR -> GCC attrs, prototype ABI fix) | 106,622 | eb39b02 |
| AIR 3.1 lambda-text refresh (mu/mu~ to Greek, infer to ?, result dot to `to`, explicit `low`; +generic reader fix, nop covar name) | 106,647 | 6e293cc |
| IRDL real lowering (guarded rules on literal operands, variadic `..rest` sequence splicing, wider template fragment, per-rule arity) | 106,991 | ba79546 |
| NF_INDEPENDENT consumer (CRDT scheduler: conflict-checked sinking of pure local assigns toward first use; +B14 dead-store bug row) | 107,111 | c1ef5cc |
| §11.7 handler stacks + CPS-as-handler (lexical direct dispatch via compile-time stack, inert-handler elision, NF_HND_* census cross-checked theory<->lowerer) | 107,464 | 9d0a41d |
| Capability lifts: 10-op handlers, 32-deep handle nesting, 32 defers, 128-field struct literals, 32 asm inputs, 256 arms (was refusals) | 107,470 | 565a4f7 |
| Capability lifts II: 12-field variant/union payloads + 12-binder patterns (was refusals) | 107,464 | see git log |
| Do-while (post-test) lowering + for-over-string iteration; hunt B15 (optimizer deletes live let after static-cond loop) | 107,498 | see git log |
| stdlib/bits (15 pure-Pride primitives), prelude stubs real, assert/todo trap via ub! | 107,498 | see git log |
| Module-qualified calls lower correctly (recv.resolved = N_MODULE root; UFCS no longer eats module paths as arg 0) | 107,509 | see git log |
| Type-capacity lifts II: 16 type params, 128 slice types, 64 unions, 256 enums, 256 handler cells (was refusals) | 107,509 | see git log |
| Perfect .air emission I: variant/struct/range/ref/rest patterns port to the canonical lowerer (corpus 237->254 emit; ctor fields 64->256); PIR_ROADMAP.md | 107,647 | see git log |
| Perfect .air emission II: rewrite-rule decls emit (skip-as-metadata; corpus 254->260; every compiling source now emits a .air) | 107,650 | see git log |
| Fix B15: flatten_blocks forward compaction (splice clobbered unread slots: live let deleted, tail duplicated, OOB write); 45_opt_branch V3 fixed | 107,662 | see git log |
| Meta primitives bind: quote/splice/reify/eval emit explicit declares; VERIFY_KNOWN.tsv empty -- corpus verifies 0 0 0 0 | 107,683 | see git log |
| Repo separation (pear2/lair/A2A/experiments/bench -> legacy/), tests/modules runtime suite (4 cases), fix B14 (liveness dead-store ignored writes; dangling assignments) | 107,697 | see git log |
| Fix B16 (C-keyword identifiers escaped at every emit site; phantom `_FakeMono` dropped from the keyword list), repair pre-existing gate failures (air_low 256-arm crash: end buffers 128 vs guard 256 + silent clause drop past 256; air_kind_coverage ledger: 3 resolver-consumed kinds recorded, 2 stale pattern entries removed; stale synthetic-rewrite assertion), regress case 41, item-8 probes fully green | 107,738 | see git log |
| §11.7 verified complete on the C line: multi-shot resume (42), handler stacks / perform-from-arm to outer handler (43), open-row effect polymorphism + higher-order fn value (44) all pinned as exec regressions; fix B17 (lower_yielder raw i64 replay flag into t_cond made air_c refuse every fiber-mode module with rc=2 while emitting correct C); regress runner links runtime/compiler_rt*.c so fiber cases can link | 107,743 | see git log |
| NF_TAIL consumed: tail calls in air_low (direct `return f(x);` per branch, gcc sibling-calls it; 45_tail_recursion pins 1e6-deep self-recursion at O(1) stack under -O2; runner grew the `-- OPT:` header line); lowering audit caught cps flagging calls inside rewrite-rule templates that the TRS splices into user code (early-return truncation) — cps.walk skips synthetic rule decls | 107,777 | see git log |
| Verification sweep, no source changes needed: queue item 3 (IRDL op-site lowering to fixpoint) and item 4 (dormant-fact consumers: NF_NOESCAPE -> NbE fully inlines non-escaping let-bound lambdas with shared mut slots, lam_escapes stack-env fallback, heap+box only for real escapes; NF_TAIL consumed) and §11.9 core (open-record duck typing `{ x, y, .. }` = prefix-view struct + reinterpret, zero cost) all VERIFIED end-to-end on the C line; regress 46 (IRDL two-dialect chain) + 47 (structural poly over two shapes) pin them | 107,777 | see git log |
| Showcase-driven hardening (PR #34 blockers root-caused + fixed): Parser.expr_stop (un-braced rewrite block swallowed the following body expression — column anchor + postfix/binary loops honor the stop); quals: effect-op calls are R_EFFECT (UFCS shadowing proved an effectful fn PURE → handler elided → runtime trap); both inert-handle censuses: open row tail [..r] answers may-perform (r53 forwarding elided the handler of a forwarded perform, both models agreed wrongly); air_c catches up with the LLVM consumer: fn-ref/global-ref static initializers, forward typedefs for every struct, abstract cast spelling (no `_p` in `(*)[N]`), atomics 8..13 (nand/cmpxchg/max/min/umax/umin + derived failure ordering + per-etype CAS-loop helpers), #packed on the struct not the typedef; regress 48..53 pin each fix; exec/50 rewritten to the harness contract | 108,007 | see git log |
| Module-qualified calls lower with the right arity (resolver): the `use`-alias path of try_resolve_qualified_call now marks the receiver with the module root (N_MODULE or aggregate N_PROGRAM) exactly like the literal-name path — the missing marker sent every `module.fn(a, b)` through UFCS, which prepends the receiver as argument 0 ("wrong number of arguments" across tests/exec 44+45+46 and 17 stdlib modules); seg_is_local_value no longer lets an imported module-level FN shadow the module reading (`use os.linux` brings fn mmap into scope; `mmap.mmap_anon` meant the os.mmap module, never a method on the 6-arg fn) — stdlib sweep 261 OK 0 fail, exec corpus 104/104 first time; air_lower.if_ emits a join label instead of duplicating the continuation into both arms (the writer inlines shared nodes: n report-ifs made the showcase .air grow 2^n — 17 GB stopped; now 690 KB, fmt a fixed point; same recipe as shortcircuit_join's measured 20.6 GB tokei fix); regress 54 pins the arity shape; stdlib_stat.sh self-locates libLLVM like low_corpus.sh | 108,091 | see git log |
| Canonical formatter (--fmt) 273/30/0 on tests+examples; then the gate widened to the WHOLE repo corpus (740 sources incl. stdlib, maxdepth 3): 597 pass/143 skip/0 fail; LAYOUT-under-expression-header hazards pinned (binary left-spine minus/deref/ref detection; `if c then -1` / `if c then {` corpus spellings; `;` before dangerous follower statements; parens under while/for since `then` parses as an IDENT there); wt_tup shape-resolve keeps constraint-wrapped rets (a naive print turned one into a real row) | 110,848 | d2ac66a |
| Overflow narrowing notes (pfront_ovf, queue item 7 closed): interval classification of every plain + - * << site from let-const literals + inferencer types (TY_VAR resolved through the union-find), PROVEN/OPEN/WRAPPED/UNKNOWN/SHIFT taxonomy, N4244/N4245 SEV_NOTE only (rc untouched), masked-context variant suggests the wrapping spelling; corpus noise policy: unknown operands noted only below 64 bits | see git log | this commit |
| Analysis-capacity maturity: flow InitTracker / defuse / spillcost locals 512-1024 → 4096 (probes at 600/1100/4200 locals); the silent drop became an honest census ("init-tracking partial: N locals past capacity are unchecked" only when it fires) | see git log | this commit |
| Frontend bug hunt, round 1 (backend deletion fallout chased to root cause): (1) air_lower fn clauses with a guarded multi-parameter pattern emitted a poisoned ub body — now a tuple-scrutinee match mirroring air_low.arms (guard to a covar, whole-tuple binder, dense-switch); the single-clause poison fallback is gone with it; (2) N_EXPR_UB never audit-marked its message string, so --air-audit reported 102 phantom UNLOWERED strings in every file importing the prelude — tests/lowering was 0/35 on that alone; (3) parse_handle consumed the DEDENT closing an indented handler BODY as the arm-level closer (arms_deeper was unconditional), so the enclosing block swallowed the enclosing handler's arms — the advance now matches the DEDENT's carried level; (4) stale gate artifacts repaired: ef07 expected the pre-§11.7 one-shot trap (d9a13b4 made a later resume replay with the new answer; header now pins exit 5), test_c3_target greped for the pre-rename C3.cmd/C3.prd dispatch bodies, test_pie_diff tested the deleted pie-diff-report.py, examples/STATUS.tsv kept 5 rows for sources deleted at 8379aeb, legacy/experiments/run.sh still cd-ed one level short of its new home; make test is exit 0 end-to-end (conform at baseline, fmt 597/143/0, modules 4/4, air 298/0, air3 full green incl. native corpus 11/11, lowering 35/35, bounty 32 emitted/14 refused/0 crashes, grown regress 55/0, tokei PASS) | 111,758 | this commit |
| Frontend bug hunt, round 2 (the --air-audit instrument swept over every corpus file): (1) the SINGLE-clause poison fallback survived round 1's edit (stale anchor, lost change) — `| (a, b) if a > b -> a` still emitted the poisoned ub body at rc 0; removed, the tuple-scrutinee dispatch lowers it; (2) `volatile *p = v` degraded to a rebinding of `_` — the STORE WAS SILENTLY DROPPED (assign_place never saw the VOLATILE-wrapped place); unwrap the keyword, audit-mark it; the 3.0 line carries the qualifier through store_v/load_v and the C artifact reads back `(*(volatile int64_t*)p)` for plain/element/compound stores; (3) closure bodies were never lowered: a lambda written `fn | (x) -> x * 2` published `lam(). <unit|ret>` at rc 0 — the clause-blind lambda/lambda_prd paths registered no binders and unit bodies (audit: `binary under clause` UNLOWERED); both now bind the pattern and lower the body, multi-clause/guarded/>16-param closures refuse honestly; (4) WIDTH TRUNCATION: prd() tuple/array capped at 64, array_lit/tuple_lit/call/method_generic at 16 — ar03's 150-element array published 64 elements at rc 0, a 40-argument call published 16; all-value shapes are now unbounded (add_sub/stack-chain grow) and wide+compound refuses with a diagnostic (tests/lowering/wide_refut.pie, KNOWN.tsv NOBIN row); (5) impl blocks audit-marked (the dictionary consumed them at compile time); the audit now sweeps the ENTIRE corpus (lowering+exec+grown+bounty+examples+air3+experiments+demos+conformance: 700+ files) with ZERO UNLOWERED findings; (6) the pearc wide_constructs gate block was dead since the backend deletion — ported to pfrontc's 2.0 artifact (call=20 args, nested re-entrant at the 16-compound cap, tup/arr/record=20, m80 arms=80 read back from the .air), test_lambda_param_cap's two-leaf invariant generalized to every-exit-unwinds; make test exit 0 (fmt 597/143/0, lowering 36/36, pfront regression 182/0, air 297/0, grown 55/0, bounty 32/14/0) | 112,051 | this commit |
| Frontend bug hunt, round 3 (the checks OUTSIDE make test): test_c_target (air_c vs air_ll consumer agreement + prelude self-containment) and tests/air3/c/run.sh (the C target's output compiled and executed under ASan/UBSan) were silently red — check-targets was never in the test aggregate, and both still greped for the pre-rename C.cmd/C.prd/C.jump/C.prelude dispatch bodies (now Ctx.*). Fixed the stale names; the rmw-extremum helpers are exempted as self-emitted definitions (rmw_ext_helper prints their full static definition on first use); air_c no longer imports pfront_core — the three report counters it bumps (g_rec_fwd/g_tail_fused/g_cc_plumb) moved to air_util, the shared floor a consumer may use; check-targets is wired into make test so this battery can never silently red again; the 14 bounty refusals spot-checked: every one carries a real diagnostic ("N error(s) -- refusing to emit a .air; first error:"); make test exit 0 end-to-end with the C target inside it | 112,051 | this commit |
| Frontend bug hunt, round 4 (capacity + differential sweeps): (1) stdlib/os/linux.pie — a REAL stdlib module — refused .air emission: the whole-program module (source + import graph) blew the fixed AirDecl*[4096] decls array, honestly refused by the writer but still a module that could not ship; AirModule.decls now grows on demand (AirPrd.subs shape, geometric doubling, decl_overflow latches only on allocation failure), and the reader's lockstep 4096 refusal went with it — linux.air is 4201 decls / 696 KB and verifies V1–V5 all 0 through airtool; (2) --emit-c differential sweep over the whole corpus (1250 files): ok=710 / refused=540 / crashes=0; (3) the fmt gate's skip census audited: 126 of 141 skips are the fuzz/grammar negative corpus by design, tokei's pride.pie fixture is intentionally pseudo-code, the remaining skip was linux.pie — now emitting (fmt 598/142/0); (4) test_decl_cap rewritten from "the cap must match the array" to the stronger growth invariant (no cap exists to mismatch; the writer's refusal remains a real OOM net); air tests 298/0 (275 of 303 emit), make test exit 0 | 112,067 | this commit |
| Frontend bug hunt, round 5 (the C target's OUTPUT finally runs against the exec corpus's own headers — tests/air3/c/cdiff.sh, now a check-targets prerequisite: every tests/exec case emitted to C, compiled with gcc, executed, stdout and exit compared with the file's -- EXPECT: / -- EXIT:): 52 of 56 agreed on day one and the four disagreements were all real air_c bugs. (1) the let-arm's array-field copy hand-rolled the source operand and printed memcpy((void*)(&f), &(_r).vals), sizeof(...) — the field access's closing paren ENDED the memcpy call, so slice-from-struct-field did not even compile; the spell now goes through the same (const void*)(&rhs) agg_src prints for the store arms; (2) fiber programs (44_hybrid_scoped_effects, 46_mlcee_contextual_effects) segfaulted: ptr(u8)/ptr(char) equality was rewritten into strcmp(a, b) ("byte-pointer equality is content equality", a B08 the spec does not contain) — comparing a continuation pointer against null is strcmp(p, NULL), a guaranteed crash, and the low profile cannot tell a string from a byte buffer; pointer equality is pointer equality again, the same icmp air_ll emits, and both fiber tests run to exit 0; genuine string content equality stays with the ATYP_STR branch where the TYPE says string; (3) the differential is part of make test (56/56 PASS, WRONG=0, BUILD=0) and preserves tracked golden .c files beside the corpus it moves; (4) the corpus-wide --emit-c sweep re-run: rc0=717 / rc1=275 warnings-only (exit-code-only, the C text is complete and compiles — sample of 6 verified with gcc -c) / rc2-3=273 honest refusals / crashes=0; make test exit 0 end-to-end with the runtime differential inside it | 112,074 | this commit |
| Frontend bug hunt, round 6 (the differential went UNDER the sanitizers — cdiff.sh now compiles every exec case with ASan+UBSan -fno-sanitize-recover=all; leaks off: pride_alloc's arena never frees by design): 101 of 104 exec+pear cases were already clean, and the three UBSan findings were one real air_c bug. SIGNED ARITHMETIC IS WRAPPING: air_ll emits add/sub/mul (and sub 0,x for neg) with no nsw flag — LLVM defines the overflow result as two's-complement wraparound, and the corpus relies on it (06_wrapping_ops EXPECTs INT32_MAX+1 == INT32_MIN; 10_fnv1a multiplies past i64 max; 54_bits adds past i64 max) — but air_c spelled plain C + - *, which is undefined at the overflow point and UBSan-flagged every one of those sites; the emitter now computes add/sub/mul/shl (and neg) in the unsigned type of the same width and reinterprets — (int32_t)((uint32_t)(a) + (uint32_t)(b)) — while div/rem stay plain (INT_MIN/-1 traps in BOTH consumers: sdiv and C alike); the sanitizer differential is 104/104 pass, 0 UB, 0 wrong, 0 buildfail (the pear corpus's own exits reach 252 — a nonzero exit is the header's business, only sanitizer TEXT is a verdict); the cdiff gate now carries the sanitizers for every future emitter change; corpus-wide --emit-c sweep unchanged (rc0=717 / rc1=275 warnings-only / rc2-3=273 honest refusals / crashes=0); make test exit 0 end-to-end | 112,074 | this commit |
| AIR boundary rule D1 (air_verify): a `dense` dispatch hint must be honest — >=3 cases, scalar int/char table cases (trailing default excluded), no duplicates, cases fill >= half the span, span <= 4096; corpus's 3 producer-stamped hints all pass, doctored lie caught; closes the trust gap between theory_matching's certification and any backend that builds a jump table | see git log | this commit |
| Backend layer DELETED at the owner's request (legacy/pear1 pear1c, legacy/pear2 pear2c, legacy/lair lairc, tests/legacy fixtures, pie-exe/diff/ll-bc drivers, exec runner + XFAIL): the owner reworks the backend against the .air boundary; repo is frontend-only (pfrontc + airtool AIR-side tools); tests/exec .pie corpus kept as gate input + rework fixtures; bounty runner reduced to its frontend half (rc0/clean-refusal/never-crash: 32/14/0); lowering runner reduced to audit+verify steps | see git log | this commit |
| **target** | **200,000** | — |

Rules of the campaign: every line is a running capability with a probe and a
gate run (tests/pfront 181/0, grown regress 40/40, hunt battery, selftests).
No padding, no stubs — the owner's metric is "more lines = more cases handled,
matured", and the reality audit (docs/audits/theory-2026-11-27-REALITY.md)
already shamed the stubs once.

## Work queue (largest first, each lands with probes + gates)

1. **§11.9 zero-cost structural polymorphism** — `anytype`-style duck typing
   resolved at compile time to concrete field offsets; no runtime cost. Needs
   records lattice + rowinfer to drive air_low's member access. (~3-5k)
2. **§11.7 compiled effect handlers on the C line** — handlers lower now;
   deepen: multi-shot resumption, handler stacks, effect-row polymorphism in
   air_low. (~2-4k)
3. **IRDL becomes a real dialect compiler** — `add_lowering` gets callers:
   user-registered `D.op(args) -> body` rules rewrite the AST at the `D.op`
   site (elaborate already runs mandatory). (~1.5-3k)
4. **Dormant-fact consumers** (each is a shipped feature):
   - NF_DENSE_SWITCH → jump-table C emission when density ≥ threshold
     (switch exists; table selection does not) (~0.4k)
   - NF_NOESCAPE → closure env elision in air_low (escape analysis exists) (~1-2k)
   - NF_TAIL → musttail-shaped `return f(x);` recognition in air_c (~0.3k)
   - NF_INDEPENDENT/NF_REDUCTION → statement reordering within a block when
     CRDT proved independence (~0.8k)
   - NF_RECURSIVE_TY → forward-declared C structs for recursive types (~0.5k)
5. **CPS/cont-tree become the handler lowering** instead of parallel models —
   deletes duplication AND makes the models real. (~2-3k net)
6. **§11.10 custom calling conventions** — `#abi(...)` attribute plumbing from
   AIR decls through air_c to GCC attributes (callee-cleaned, interrupt,
   naked). (~1-2k)
7. **More semantic passes in pfront proper** (each ~0.4-0.8k, real checks):
   definite assignment, unreachable-code detection (absint-backed), useless
   pure-call results, string-switch dispatch, `for` loop unrolling for
   static ranges (comptime already partial), integer overflow narrowing notes.
8. **stdlib-facing conveniences that live in the frontend**: string formatting
   lowering (printf-style interp → air_c string builder), array literals with
   computed elements, slice operations (copy/clone semantics). (~2-3k)
9. **Round out the C emitter**: while→goto structured emission options,
   label-scoped blocks, switch on strings via two-level dispatch, better
   aggregate initializers (nested designated init). (~1-2k)

## Session hygiene (this sandbox resets often)

- Re-anchor git first: `git fetch origin arena/587b0851-pridec && git diff
  origin/arena/587b0851-pridec --stat` — if the diff is all deletions the
  disk is stale; `git reset --hard origin/arena/587b0851-pridec` (verified
  safe: the pre-reset diff shows only what the reset removes).
- Toolchain: google_drive connector → `c3-linux-static.tar.gz`
  (id `1bQYniHyrAtdGHwslsOv4WcST7YAN4Qod`) → `~/.cache/c3tool/c3c086` +
  `~/c3lib086`; build from repo root:
  `~/.cache/c3tool/c3c086 compile --max-stack-object-size 262144 --stdlib
  ~/c3lib086 pfront/*.c3 pfront/pear_ir/*.c3 -o /tmp/build086/pfrontc && cp
  /tmp/build086/pfrontc pfrontc` (theory is core now — no theory paths).
- Probes: run pfrontc from /tmp (artifacts land in CWD); pfrontc exits 1 on
  warnings — do not chain it with `&&`.
- The theory report is huge; grep specific lines, never dump it whole.
