# tests/grown/hunt — executable bug repros

Every `B*.pie` is a MINIMAL repro of one confirmed compiler bug; every `z*.pie`
is a regression guard for a shape that works and once looked broken.
`BUGS.md` (one level up) is the full ledger with root-cause notes.

Run: `bash tests/grown/hunt/run.sh` (builds and runs from /tmp — fresh
executables inside the workspace cannot be executed under the sandbox, and
exact exit codes can wobble between runs; see the caveat below).

## Boundary note (round 15, 2026-11-27)

The `.air -> C` emitter and the executors below it are DELETED (the campaign
boundary is the `.air` emission; the backend is rebuilt later). `run.sh` now
pins the frontier the boundary can see: FRONT / NOLOWER / VERIFY / EMITTED,
and VERIFY=0 is the gate. The table below is the HISTORICAL record from the
era when these repros were classified by executing the generated C; rows
marked WRONG/SIGNAL/CC/CAUGHT describe what the C-target pipeline did back
then. Several repros (B01..B03, B05, B09, B10) have since been fixed and now
EMIT+VERIFY clean -- the fix history is in BUGS.md and the campaign ledger.

## Expected outcome per repro (pfrontc 0.8.6 build, 2026-11-28)

| repro | expected today | evidence |
|---|---|---|
| B01_method_call | FRONT — air-low "not lowered yet (method call)" | deterministic |
| B02_closure_capture | FRONT — air-low "not lowered yet (function type shape): ty-fn" | deterministic |
| B03_generic_inst | FRONT — "name does not resolve ... i64" (`f<T>(x)` parsed as comparison) | 6/6 identical |
| B04_recursive_enum | WRONG — garbage total (observed 66 and 253); corpus 25 form traps SIGILL | wrong value wobbles (reads uninitialised overlap) |
| B05_2d_forin | WRONG — exit 245 (sum 10 vs 21) | deterministic |
| B06_struct_eq | CC — gcc "expected expression before ';'" (`_t6 = /*undef*/;`) | deterministic |
| B07_global_struct | CC — gcc rejects `const P pear_out_origin = ;` | deterministic |
| B07b_global_array | CC — same empty-initialiser emission for arrays | deterministic |
| B07c_global_enum | FRONT — "global initialiser that is not a constant: ident" | deterministic |
| B07d_global_ref | FRONT — same, "binary" (global referencing another global) | deterministic |
| B08_string_eq | WRONG — exit 1 (`"abc" == "abc"` is false: pointer compare) | deterministic |
| B09_alloc_dyn_size | FRONT — "not lowered yet (this access path): field-access" | deterministic |
| B10_letmut_destructure | FRONT — "assignment target that is not a mutable place: ident" | deterministic |
| B11_const_divzero | CAUGHT — fixed earlier: compile-time E3034 "division by zero in constant expression" refuses emission (the battery prints FRONT, which for THIS repro is the correct catch; tests/pfront/11_const_divzero expects the diagnostic and passes) | fixed |
| B12_nondet_resolve | NOT REPRODUCED — 124 consecutive OK runs on the current build (was ~1/6 FRONT); suspected resolver-rehash UB likely fixed incidentally by the resolver-side changes (module-qualified-call fix touched try_resolve_qualified_call). Kept in the battery; if any intermittent unbound-name error reappears, rerun this repro in a loop first | observed-fixed |
| B13_enum_payload_eq | OK — fixed (payload-blind tag equality corrected); row kept for history | fixed |
| B14_dead_store_slot | OK — fixed: the optimizer's liveness dead-store rule ignored WRITES and deleted the binding behind a live assignment (dangling `p = 5`); writes_of now guards the liveness branch too | fixed |
| B15_dead_loop_tail | OK — fixed: the back-to-front splice in theory_opt.flatten_blocks read slots it had already written (let q clobbered, tail duplicated, 8-byte OOB write); now forward compaction (write<=read always) | fixed |
| B16_c_keyword_names | OK — fixed (C emitter): user identifiers spelled as C keywords escaped in declarations (`double_p`) but loaded raw (`float + union`) -- two spellings of one variable; Ctx.name and Ctx.bind now share one escape rule (mangle bytes, then a `_p` suffix when the result is still not a C identifier), the keyword list lost the phantom `_FakeMono`; pinned by tests/grown/regress/41_c_keyword_names.pie | fixed |
| B06b_tuple_eq | CC — same `/*undef*/` emission as B06 | deterministic |
| B06c_array_eq | CC — same `/*undef*/` emission as B06 | deterministic |
| z01_fnretfn | OK | fn value returned from fn, called through let |
| z02_unitlet | OK | `let u = f(...)` where f returns () |
| z03_guardpayload | OK | match guards with payload bindings, fall-through |
| z04_strlit_big | OK | 200-char string literal + syscall write |

## Warnings when reading results

- **Exit codes are 8-bit masked** (`exit = main & 0xFF`). Two separate
  "false bugs" were created by this: 307 & 255 == 51 (a correct 2D program
  that looked broken) and 360 & 255 == 104 (corpus 33). Check any surprise
  against `value & 255` before believing it.
- Exit ≥ 128 in the runner may be a signal OR an explicit return near 256;
  B05's 245 is an ordinary return.
- B12 is nondeterministic BY DESIGN — a single OK run proves nothing; the bug
  is the intermittent FRONT failure.

## Feature areas probed and PASSING (hunt battery, 2026-11-28)

floats (arith/compare/f32-cast/f64→i64 trunc), strings (literals, syscalls,
200-char), char literals + arithmetic, u8/i16/u16/u32 casts incl. -1 → max,
short-circuit `&&`/`||` (no side-effect evaluation), match guards (int),
match guards with enum payloads + fall-through (z03), tuple match patterns,
fn types: param/struct-field/argument/return (h28, h29, z01), unit-typed let
(z02), UFCS plain calls, shadowing, 2D array `m[i]` indexing + row copies,
8-argument calls (ABI), dynamic-size heap alloc from LOCAL arithmetic,
pointer casts (`as *u8`), pointer equality, bounds-checked OOB read → trap,
`while` with `&&`, `for` over 1D arrays and ranges, break-by-flag loops,
enum-in-struct + match extraction, struct/array by-value semantics across
calls, i64 wraparound (max+1 → min), mixed-width equality, `not`/`!`,
unicode escapes in strings, CRLF line endings, long identifiers, deep
expressions, 1..5-deep call nesting, `alloc [T; expr]` with local `expr`,
tuple `let` (immutable) + `.0/.1` projection, empty/degenerate programs.
| B17_fiber_replay_cond | OK — fixed (C emitter false refusal): lower_yielder passed the raw i64 replay flag to t_cond (low-profile conditions are bool), so air_c refused EVERY fiber-mode module ("if condition is not a bool in main.yld2") with rc=2 while still writing correct C; now compares against 0 like lower_drive does. Repro = tests/grown/regress/42_multishot_handler.pie (was FRONT, now OK); 42/43/44 also pin multi-shot, handler stacks and open-row polymorphism on the C line | fixed |

