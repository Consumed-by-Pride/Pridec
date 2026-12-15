# `null` was declared a type and never was one

Fixed 2026-12-14. Found while chasing the negation refusal; turned out to be a separate and
simpler defect, and it is the reference document's own canonical example that was broken.

## The defect

`pfront/pfront_resolve.c3:678` registers `null` as a builtin **type** name, with a comment
saying exactly why:

> `null` is a TYPE as well as a literal: the singleton set holding only the null pointer.
> Semantic subtyping needs it by name — spec §13.1's canonical example is `T ∩ ¬null`.

`pfront/pfront_types.c3` agrees it is a type — `primitive_of` maps `i128`, `any`, `never`,
`byte`, … but it has **no arm for `null`**. So resolving the name counted as a builtin hit,
then `TypeMapper.map` fell through to `m.unknown_names` and returned a **fresh unification
variable**.

The result is the worst of both: no diagnostic, because the name resolved. Measured before the
fix:

| source | `types mapped` |
|---|---|
| `type X = any` | 1 (**0** unknown) |
| `type X = null` | 1 (**1** unknown) |
| `type X = ¬any` | 2 (**0** unknown) |
| `type X = ¬null` | 2 (**1** unknown) |

So `T ∩ ¬null` was `T ∩ ¬?t`. `disjoint(ra, ?t)` and `subtype(ra, ?t)` both return `false` for
an unbound variable — correctly, since an unknown type could be anything — so **no** value could
ever satisfy `T ∩ ¬null`, and `docs/reference/v.md:714`'s headline example
`type NonNull<T> = T ∩ ¬null` was silently unsatisfiable.

This is the fourth instance in two rounds of the same pattern: **a failure that produces a
successful-looking result.** The name resolved; nothing was reported; the program was simply
rejected at a counter.

## The fix

`null` is `ptr(never)` — a pointer that contains no addressable value. That is what the spec
means by "the singleton set holding only the null pointer", and it needs **no new `TyKind`**,
which matters because `TyKind` is switched over 60 times across `pfront/`.

Four small changes in `pfront/pfront_types.c3`:

1. `int t_null` on `TypeTable`, initialised to `mk_ptr(t_never, false)`.
2. `primitive_of` maps `null` and `nullptr` (the C23 spelling, which the parser already
   accepted) to it.
3. `disjoint` gains a `TY_PTR` case: `ptr(never)` shares no value with a pointer into a real
   type, because one of them has no members. This is what makes `i32 <: ¬null` provable.
   Every other pointer pair is *not* disjoint — a `*i32` could be null.
4. `write` prints it as `null` rather than `*never`, so diagnostics read in the language the
   programmer wrote.

## Measured after

`tests/pfront/109_null_singleton.pie`, added as a fixture with a matching gate:

```
set algebra      : 4 assignability checks (3 accepted, 1 rejected)
types mapped     : 51 (0 unknown names)
errors           : 0
```

| case | expected | got |
|---|---|---|
| `i32 -> i32 ∩ ¬null` | accept — an i32 has no null | **accepted** |
| `*i32 -> i32 ∩ ¬null` | reject — a pointer could be null | **rejected** |
| `*i32 -> *i32 ∩ ¬null` | accept | **accepted** |
| `i32 -> ¬bool`, `bool -> ¬bool` | 1 accept, 1 reject | unchanged |

The negative direction is the important half. It would have been easy to "fix" this by making
`¬null` mean nothing, which would accept every program and prove nothing.

## Gates

| gate | before | after |
|---|---|---|
| `tests/pfront/run.sh` | 191 pass | **195 pass, 0 fail** |
| stdlib self-clean | 261/261 | **261/261** |
| `audit.sh` | 204 / 20629 / 305 / 139 | 206 / 20645 / 315 / **139**, PASS |
| `test-air-syntax` | PASS | **PASS** |
| `generics_demo.pie` / `sigils.pie` | refuse | still refuse (not this bug) |

`tests/baselines.tsv` raised 191 → 195 with the reason recorded, because the suite genuinely
gained four passing cases. No floor was lowered.

The audit's file/construct counts rise because two new fixtures are in the corpus. The
unlowered count rises 305 → 315 for the same reason: the new fixtures contain `¬null` and
`¬bool` types, which have no AIR representation yet. That is the **parked** item
(`AIR_PHASE.md`), counted honestly rather than hidden by not adding fixtures.

## What this does *not* fix

`examples/generics_demo.pie` still refuses. `type NotBool = ¬bool` never involved `null`; that
one is the *lowering* problem in `FINDINGS_NEGATION.md`. But the two are now cleanly separated,
which they were not before: the checker defect was masking the lowerer's, because a program has
to typecheck before anyone asks whether it can be lowered.

## The lesson, and the second fix it caused

> A name that resolves is not a name that has a type.

`install_builtins` and `primitive_of` are two lists that must agree and nothing checked it.
Auditing the whole resolver list found **four more** names in the same state:

| name | declared as a type | mapped by `primitive_of` | became |
|---|---|---|---|
| `null` | yes | **no** | fresh variable (fixed above) |
| `i128`, `u128` | yes | **no** | fresh variable |
| `Rewrite`, `Rule` | yes | **no** | fresh variable |
| `rune` | yes | **no** | fresh variable |

**A fresh variable is not a neutral fallback — it is a wildcard.** It accepts an assignment of
anything, and no disjointness can be proven against it. Measured before the fix:

```pride
let r : Rewrite = 42
let s : Rule = "hello"
```

→ `type mismatches: 0`, `errors: 0`. Both accepted. The compile-time-only types of spec §16
silently accepted an integer and a string.

### Fixed

- **`i128` / `u128`** map to real `TY_INT` widths. Note the reference spec §4 lists only
  `i8..i64` / `u8..u64`, while the resolver declares 128-bit and AIR accepts the width. That
  discrepancy is the owner's to settle; mapping them is correct either way, because an unmapped
  name is a wildcard, which is never the right answer.
- **`Rewrite` / `Rule` / `rune`** get a *nominal synthetic declaration*: `TY_NAMED` with a
  non-null `decl` (four other modules dereference it) pointing into a `calloc`'d table that
  lives as long as the interned type universe. They stay distinct from every concrete type, so
  `Rewrite` rejects an `i64` — and exactly one such table exists per process.
  The storage location matters: this bug class is "a buffer died while a type still pointed at
  it", and the certificate layer already made that mistake once with a stack buffer.

Neither fix needed a new `TyKind`, which is the point — `TyKind` is switched over 60 times and
a new member would have been a far larger and riskier change than the defect justified. The
general pattern is: *prefer a existing kind with different data over a new kind*.

### Now gated

`tests/pfront/110_builtin_type_coverage.pie` plus a `builtin_type_coverage` gate that asserts
`types mapped ... (0 unknown names)` for **every** name on the list, individually, and that the
wildcard probe produces exactly `2 mismatches`. The gate was verified by reverting the fix: it
reports `unmapped builtin type wildcard still accepts anything Rewrite unresolved Rule
unresolved` and fails. A gate that has never failed is not known to work.

**The residual risk is a name added to `install_builtins` later.** The gate enumerates today's
list, so a future addition is not covered until someone adds it. The durable form would be for
the resolver to hand its list to the mapper, or for `map` to report every unmapped builtin by
name rather than counting it — this is the difference between `unknown_names: 1` and
`unknown type name 'Rewrite' at no position`. That is the next thing worth doing here.

---

# Second finding: a documented flag with no backend

`--strict-types` was parsed into `inf.strict`, printed in `--help` as *"report type mismatches
as errors"*, and **never read**. One writer, zero readers, since the flag existed.

```pride
fn takes_bool : bool -> i64
  | b -> 1i64
fn bad : () -> i64
  | () -> takes_bool(42i64)
```

| mode | before | after |
|---|---|---|
| default | `errors: 0`, 1 advisory | `errors: 0`, 1 advisory (**unchanged**) |
| `--strict-types` | `errors: 0`, 1 advisory | **`errors: 1`**, `E3100` |

The message text is identical in both modes. Only the severity moves — which is precisely the
line `OWNER_ANSWERS.md` answer 1 draws between *what the compiler knows* and *what policy does
with it*. Pride's default stays untyped; the promotion is opt-in.

## Why nothing noticed: two tests cancelled each other

The suite had a genuine contradiction, and only because the flag was dead could both sides pass.

```
declare -A ADVISORY=( [13_typemismatch]=1 [14_arity]=1 [38_immutable_assign]=1 )
# half 1: zero errors even with every strict switch on
errs=$("$BIN" ... --strict-types --strict-vis 2>&1 | grep -c "error\[")
```

That loop asserted **0 errors under `--strict-types`** for the same three fixtures whose
mismatches `--strict-types` is documented to promote. The `STRICT` loop asserted `[14_arity]=0`
— also zero. So with the flag live, one of the two had to lose. It lost, and repairing the
*test* rather than the *product* was the wrong move, so the test was repaired to say what each
switch actually does:

- `--strict-types` **promotes** shape mismatches. Asserted by the new `strict_types_promote` gate.
- `--strict-vis` stays a visibility switch. The `ADVISORY` half now uses it alone.

A second check, `semantic_type_values`, counted `\[W3100\] == 3` in a `--strict-types --lint`
run. With the flag wired those three are `E3100`, so the count fell to 0 and the case failed for
a reason that had nothing to do with the set algebra. It now counts `[[EW]3100]`, because the
**count** is the invariant and the **severity** is policy.

## The general lesson

> A flag that nothing reads cannot be tested, and a test of a dead flag encodes the bug.

Both halves were present here: the flag was dead, and the assertions around it were written
against its dead behaviour. When wiring a dormant feature, expect the tests that covered it to
have been asserting the wrong thing — a passing suite is not evidence that a flag works, only
that something is consistent.

`--dead-code`, `--no-verify`, `--no-theory`, `--no-opt` and `--strict-vis` were checked the same
way (behavioural diff, not grep, because flags travel through parameters) and all change
observable output. `--strict-types` was the only dead one.

---

# Third finding: a function had no type, so a quotation blamed itself

`examples/sigils.pie` was one of two corpus programs that never emitted:

```
air-low: error: 31:22: in `main`: cannot determine the type of the quoted code
```

The message blames the **quotation**. The missing answer was the **identifier**. `Low.hint`
answers for `N_DECL_VAR`, `N_DECL_CONST` and `N_DECL_STATIC` — and for nothing else. A bare
function name fell through to `return null`, so any construct that needed the *type* of a
function used as a value had nothing to ask.

Isolated by trying each sigil in `sigils.pie` separately:

| expression | before | after |
|---|---|---|
| `~Tree (x + y * z)` | emits | emits |
| `~Data my_vec3f` | emits | emits |
| **`~Bytes my_function`** | **refuses** | **emits** |
| `~Bytes (f(x) + g(y))` | emits | emits |

The fix is `hfi.fnty`, **not** `hfi.ret`: a function *value* has its closure-record type, not
its return type. Getting that wrong would have made `~Bytes my_function` type as `i64` and
produce a silently wrong quotation — a worse outcome than the refusal.

Errors are saved and restored around the probe. `fn_for` reports unsupported shapes (a generic
function used without type arguments), and a hint must never turn a probe into a diagnostic:
`hint` returns null and the *caller* reports once.

## Measured

| | before | after |
|---|---:|---:|
| corpus programs that emit cleanly | 234 / 237 | **235 / 237** |
| corpus programs that refuse | 2 | **1** |
| clean audit files | 139 | **140** |
| pfront | 197 | **199** |

Only `examples/generics_demo.pie` refuses now, and that one needs a representation decision,
not a missing arm.

## The pattern, stated once

Three findings in a row had the same shape:

1. `null` resolved as a builtin type and had no type → wildcard.
2. `--strict-types` parsed into a field nothing read → dead flag.
3. A function identifier was a value nothing could type → refusal blamed the wrong construct.

> **A name that resolves is not a value that has a type, a field that is written is not a flag
> that works, and a diagnostic names where it surfaced, not where it is missing.**

Each was found by asking "what would have to be true for this to work?" rather than by reading
the error message. The error messages were, in all three cases, pointing at the wrong thing.

---

# Two false alarms, recorded so they are not re-investigated

The method that found the three real defects produced two wrong answers. They are written down
because a session that only records its successes teaches the next one the wrong lesson.

## 1. "`A ∩ ¬A` is not normalised" — the fix was a no-op

I added a complement-pair rule to `mk_set` and claimed it fixed an unsound union. It did not.

**Measured properly:** a 24-case matrix (`6 set shapes × 4 source types`) compared with the rule
enabled and disabled was **byte-identical**. The rule never changed an answer. It also could not
have: `mk_negation` already normalises `¬¬A → A`, and `subtype` already handles a negation on
the right via `disjoint`. The change was reverted rather than shipped with an unverified claim.

**Why the first measurement lied.** I flipped the flag with an inline `if (false && …)` and
re-ran *one* probe. For the union case the answer was `1 accepted` both before and after, and I
read the "before" value from memory instead of re-measuring it. The rule I broke was already in
my notes: *measure before claiming.* A single probe with a remembered baseline is not a
measurement.

## 2. "`any ∩ i64` skips the algebra" — that is the correct answer

`bool ∩ bool` and `any ∩ i64` produce **no set-algebra check at all**, which looked like a
missing analysis. It is `mk_set` doing its job:

- `bool ∩ bool` deduplicates to `bool`, which is not a set type.
- `any ∩ i64` drops the identity member and returns `i64`.

`check_type` only runs the algebra when `has_set_type` is true, so a type that is *already*
collapsed needs no check. Reporting "0 assignability checks" there is correct, not absent.

## What both had in common

Neither came from the error messages. Both came from a plausible story about the code, checked
against **one** data point. The real findings all survived a second, differently-shaped
measurement — a second file, a reverted build, or a matrix. The rule that actually holds:

> Re-measure the baseline. Do not remember it.

The complement-pair reasoning is still probably worth having eventually — a normalised
`A ∪ ¬A → any` would let the *reports* say "this union is everything" rather than leaving the
reader to derive it — but it is a clarity improvement, and there is no evidence it changes an
answer, so it is not worth the risk to `mk_set` today.

---

# Fourth finding: `never` was an equivalence, not a bottom

A real soundness bug, found by a subtyping matrix rather than by an error message.

```pride
fn f : i64 -> never
  | x -> x
```

**Before:** `type mismatches : 0 (1 suppressed in permissive mode)`, and — at the same
time — `set algebra : 1 assignability checks (0 accepted, 1 rejected)`.

Read those two lines together. The set algebra **rejected** the program correctly. Its answer
was then thrown away. A function declared to return the empty type accepted a body returning an
`i64`, and reported zero mismatches.

## The cause is a one-directional fact used in a symmetric place

`unify` is symmetric. `never` is a *subtype* of everything — a fact about direction. The check
was:

```c
// `never` is a subtype of everything (an expression that diverges).
if (na.kind == TyKind.TY_NEVER || nb.kind == TyKind.TY_NEVER) { return UnifyResult.UNIFY_OK; }
```

The comment states a subtype rule; the code makes it an equivalence. `solve_subtype` tries
`unify` **first**, so the wrong yes won before `subtype` could give the right no. The fix makes
`never` bind only to a *variable* (it may be what the variable is); against a concrete type it
falls through to `subtype`, where `never <: T` still holds on the left and `T <: never` is
correctly refused.

## Verified both directions

| case | expected | got |
|---|---|---|
| `never → bool` | accept | **0 mismatches** |
| `panic(...)` in an `i64` function | accept | **0** |
| `unreachable` as a value | accept | **0** |
| `i64 → never` | reject | **1** |
| `bool → never` | reject | **1** |
| `() → never` | reject | **1** |
| `(i64 -> i64) → never` | reject | **1** |

A 13-case subtyping matrix (`i64`, `str`, unions, intersections, `any`, `never`) is otherwise
clean, and this was the only failure in it.

## A second, latent defect found while chasing it

`report_mismatch_in` tested `obls.ask(oid)` before `obls.obls[oid].deferred`. But `ask` returns
**true** for a deferred obligation:

```c
if (o.deferred) { s.queue_deferred(id); return true; }
```

So the `deferred` branch was unreachable, and a parked obligation was reported as *"compatible
after all"* rather than as unknown. `deferred` is 0 everywhere in today's corpus, so this is not
observable — it is recorded as a logic error fixed in passing, not as a fix with evidence.

## What the four findings of this session share

Each was a value or fact that existed in one layer and was **not carried to the next**:

1. a builtin type name that resolved but had no type,
2. a flag field that was written but never read,
3. a function identifier that was a value nothing could type,
4. a subtype rule used where an equivalence was required.

> The bug is not usually in the layer that is wrong. It is in the seam where one layer's answer
> is discarded by the next.

That is why the matrix found this one and the error messages did not: the message said
`1 suppressed in permissive mode`, which reads like a footnote, and the algebra's rejection was
in a different section of the report from the mismatch count.

---

# Fifth finding: a type parameter is a schema, not a type

`fn id<T> : T -> T` called at two different types in one function produced
`type mismatches : 2` — for a generic identity function that should be 0. Each
call was fine alone; only together did they fail.

Two defects, same root:

1. **Per-node, not per-declaration.** Every occurrence of `T` in a signature
   resolves to the same `N_DECL_TYPEPARAM`, but they are separate annotation
   nodes. `TypeMapper.map` gave each node its own `fresh_var`, so `T -> T` was
   mapped to `?t4 -> ?t9` — the argument and the result were *different*
   variables. `T` now keys to one variable by declaration
   (`TypeMapper.tparam_var_for`), so `T -> T` is `?t -> ?t`.
2. **One variable shared by the whole program.** That variable was cached, so
   the first call bound `T = i64` and every later call was checked against the
   binding: `id("hi")` was reported as `i64 is not str`. Each call now gets a
   fresh copy (`TypeTable.instantiate_fn`, called in `infer_call`).

A third subtlety: the instantiation must recognise a type parameter *before*
`find` follows its link. If the body constrains it (`fn add1<T> | x -> x + 1`
binds `T = i64`), `find(T)` returns `i64` and the parameter has vanished — the
signature then instantiates to a concrete `(i64) -> i64` shared by every call.
`subst_tparams` tests the raw node's `is_tparam` flag first.

Measured:

| program | before | after |
|---|---|---|
| `id(1)` then `id("hi")` (both valid) | 2 mismatches | **0** |
| `id(1)` alone | 0 | 0 |
| `id(1)`, `id("hi")`, `id(true)` + 2 wrong calls | 2 | **2** (the wrong ones) |
| `fst<T,U>` at two types | 2 | **0** |
| `head<T> : [T] -> T` at `[i64]` and `[str]` | — | **0** |
| `examples/generics_demo.pie` | refused (corpus's sole refusal) | **types clean; 304/304 corpus clean** |

Also worth noting from the same probe: a *non-generic* call site reports a
mismatch twice (once at the argument, once at the call) with the same rendered
message — pre-existing, not introduced here.

---

# Sixth finding: the sink held pointers into one reused buffer

`DiagBag.add` stored the caller's `char*` as-is. The type checker hands it
`&inf.composed_buf[0]` and `&inf.found_buf[0]` — **one pair of buffers on the
Inferencer, reused for every mismatch**. Every diagnostic in the bag therefore
pointed at the same bytes and rendered the *last* mismatch's text. Four different
call errors printed one sentence, wrong for three of them:

    before:  line 7:31  call argument type does not match: bool is not i64
             line 7:32  call argument type does not match: bool is not i64
             line 8:31  call argument type does not match: bool is not i64
             line 8:32  call argument type does not match: bool is not i64

The comments on those buffers already record that they live on the Inferencer
"because DiagBag keeps the pointer and renders it after that frame is gone" — the
*stack-frame* case was fixed; the *reuse* case was not. The bag is the sink; it
now owns a copy of `msg` and `hint` (`DiagBag.pool_dup` into a 3 MB pool).

Unblocked, a second defect became visible: a call mismatch has two roles and
both said "call argument type does not match". An argument that does not fit
and a call's **result** that does not fit its context are different errors.
`check_type_in` now threads the call node as the construct (so a literal argument
is named as an argument rather than falling back to the generic sentence), and
`report_mismatch_in` says `call result type does not match` when `at` *is* the call.

    after:   line 7:32  call argument type does not match: str is not i64
             line 7:31  call result type does not match: i64 is not bool
             line 8:32  call argument type does not match: the set algebra separates str from bool
             line 8:31  call result type does not match: bool is not i64

## All six findings are one shape

A value present in one layer and dropped at the seam: a type name with no type,
a flag written never read, a function value nothing could type, a subtype rule
used as an equivalence, a type parameter shared instead of instantiated, and
now **a message stored as a pointer into a buffer the next message overwrites**.

> A struct that stores `char*` has not stored a string. It has stored a promise
> that nobody will write there later.

---

# Seventh through tenth findings: probing the type rules

After the diagnostic sink was fixed, the rule checkers could be probed for
**wrong verdicts**. Four silent acceptances / wrong types, in one batch:

1. **`type_of_decl` read the wrong cache.** It checked only `d.type_slot`, but
   `cache_type` stores the TypeId into `type_id` when there is no `type_slot`
   marker node — which is the normal case. A `let` binding's type was
   therefore invisible: every `N_EXPR_IDENT` read of a bound name created a
   *fresh* variable. Two reads of the same binding were unrelated, so
   `let t = s` then `if true then t else 0i64` inferred `i64 ∪ ?t1`.
   Fix: read through `cached_type` (handles both storage forms).
   *A gate that counts mismatches could not see this* — the fixture always had
   one genuinely-correct mismatch; the gate asserts on the text.
2. **Struct literal / update field values were never checked.** `P { x:
   "nope" }` for `struct P { x : i64 }` produced 0 diagnostics, and
   `mismatch_text` already carried the sentence "a field initialiser does not
   match the field's type" for a check that did not exist. Both the literal
   (`e.resolved` is the struct) and the update (`e.resolved` is the binding,
   type comes from the base in child 0) are now checked.
3. **`ARRAY_REPEAT` was written by the parser and read by nothing** in the
   inferencer (the lowerer matches the raw `aux == 8`). `[v; n]` has children
   `[value, count]`; treating it as an element list inferred `[0i64; 128]` as
   a **two-element** array `[(i64 ∪ {integer}); 2]`. Exposed only once (2)
   checked a struct field's declared `[i64; 128]`.
4. **`!` on an integer is bitwise not** — the lowerer dispatches on the
   operand type (`AUN_NOT` for bool, `AUN_BITNOT` otherwise) — but the
   inferencer returned `bool` and unified the operand with `bool`. Every
   `!s.lo` bitwise mask became a bool and reported `bool is not u64`.

Corpus effect: 401 mismatches -> 335, because (1) and (4) were producing false
positives across the stdlib (8 in `stdlib/ast.pie`, 9 in `stdlib/io.pie`, 4-5
in several math files, 6 in `os/linux/structs.pie`, ...), while the genuine
findings from (2) (`str` initialising a `*u8` field, `0.0` as `f32`) remain.

> A probe that finds nothing is evidence about the probe. Four silent
> acceptances only surfaced once the rules were walked one construct at a time.

---

# Eleventh finding: a lambda carried no type

The `N_EXPR_LAMBDA` arm walked its children for side effects and returned a
`fresh_var`. So a closure was an unconstrained variable, and **nothing checked
its body**:

    let g = fn () -> i64 { "not an i64" }      -- 0 diagnostics
    take(fn (x: str) -> i64 { 1i64 })          -- accepted for `fn(i64) -> i64`

A lambda now gets the fn type it declares (its `N_DECL_PARAM` children carry
the parameter annotations, `type_ann` the result), its parameters are bound,
and the body is checked against the result — the shape of `check_fn`, per
expression. The two bad closures above now report `str is not i64` and
`(str) -> i64 is not (i64) -> i64`.

---

# Twelfth finding: a one-line clause body was never checked

`| () -> return "s"` in a `() -> i64` function reported **0 mismatches**. The
same `return` on its own indented line did report. The AST shows why: the
one-line form's clause body is the bare `N_STMT_RETURN` node (`clause -> return
-> string`), while the indented form wraps it in an `N_BLOCK`.

`infer_inner` had no arm for any statement kind. A statement arriving there fell
to the `default:` walker, which inferred the children and returned a fresh
variable — so the return value was inferred and then discarded. The statement
kinds (`N_STMT_EXPR/RETURN/BREAK/CONTINUE/DEFER/ASSIGN/COMPOUND_ASSIGN`) now
dispatch to `infer_stmt`, which is where their checking lives.

---

# Thirteenth finding: `perform` and `handle` had no type

Both fell to the default walker and returned a fresh variable:

    fn f : () -> str | () -> perform Ask.ask()      -- 0 mismatches
    fn f : () -> str | () -> handle ... | arm       -- 0 mismatches

A `perform` has the operation's declared result type (`op ask : () -> i64` →
`i64`) — the same answer `Low.hint` computes. The resolver does not link the
path segments of `Ask.ask`, so the effect and op are found by name from the
root, which is the by-name matching the lowerer's `eff_path` already does.
A `handle body | arms` has its **body's** type. Both now report.

---

# Fourteenth finding: `assume` / `freeze` / `invariant` had no type

`N_EXPR_ASSUME` carries three syntaxes, distinguished by `p.aux`: 0 =
`assume e` (condition), 1 = `freeze e` (a value that stops UB propagation),
2 = `invariant e` (condition). None had an arm in `infer_inner`, so:

    fn f : () -> () | () -> assume 1i64        -- 0 mismatches

and `let a = freeze x + 1` was never arithmetically checked, because the
node's value was a fresh variable. `assume`/`invariant` now unify the condition
with `bool` and yield `bool`; `freeze` passes its operand's type through.

---

# Fifteenth finding: the machine ops and the discard rule

Five expression kinds the lowerer already types via `Low.hint` had no arm in
`infer_inner`; each fell to the default walker and returned a fresh variable:

    fn f : () -> str | () -> syscall(1)     -- 0 mismatches
    fn f : () -> str | () -> fence()        -- 0 mismatches

`syscall(...)` is `i64` and its operands are checked as `i64` (the lowerer
lowers each with `want = i64`); `fence(...)` is unit; `atomic_store` is unit and
every other atomic op is the pointee of its first argument; `volatile e` is
`e`'s type; `asm { ... }` is its output constraint's operand type or unit.

Separately, `check_type_in` never applied the `CO_TO_UNIT` rule that
`CoercionRules.classify` states ("anything may be discarded in statement
position"), so a unit-returning block ending in a valued expression reported
`i64 is not ()` — a warning about a difference the language allows (and
`Low.finish_ret` ignores). Applying it removed 33 false warnings from the
corpus (334 → 301).

---

# Sixteenth finding: a destructuring `let` bound nothing

`infer_stmt`'s `let` arm bound the pattern only when it was an ident:

    let (a, b) = g(x)     -- a and b are fresh variables, not the components

so `fn f : i64 -> str | x -> let (a, b) = g(x); a` was accepted with 0
mismatches. `bind_pattern_type` already distributes a tuple's component types
to the sub-patterns (recursively, honouring component annotations) and was
used for parameters; route every non-ident pattern through it.

---

# Seventeenth finding: a match arm's pattern bound nothing

`N_EXPR_MATCH` inferred each arm's body without binding its pattern, and
`bind_pattern_type`'s variant/struct arms gave every sub-pattern a fresh
variable. So:

    match e | A(x) -> x | B -> 0i64        -- inferred (i64 ∪ ?t1)
    match p | P { x: a, y: b } -> b        -- str result accepted, 0 mismatches

The arm pattern is now bound from the scrutinee's type; variant payload types
come from the enum declaration's variant children, struct field types from the
struct's `N_DECL_FIELD` declarations. `stdlib/opt/option.pie` drops 5 → 0.

---

# Eighteenth finding: a `for` binder bound nothing

`N_EXPR_FOR` inferred the iterable and the body but never bound the loop
pattern, so the binder was an unconstrained name:

    for x in xs        -- xs : [str]
      s = x            -- s : i64; accepted, 0 mismatches

The arm now binds the pattern to `element_of(iterable_type)` via
`bind_pattern_type`.

---

# Nineteenth finding: an unsuffixed float literal never adapted

An unsuffixed integer literal adopts its expected type (`let x : i32 = 0`),
but a float literal did not — and the lowerer already adopted it
(`Low.lit`, `air_low.c3:2299`: `want != null && ty_is_float(want) ? want : f64`):

    fn f : () -> f32 | () -> 1.5                  -- "f64 is not f32"
    let mut x : f32 = 0.0; x = 2.5                -- two warnings
    g(1.5)   with g : f32 -> f32                  -- "f64 is not f32"

The parser stamps both `3.14` and `3.14f64` with width 64, so the suffix is
read off the literal text (an `f` in a `TOKEN_LIT_FLOAT` is the width suffix).
`check` adopts a float expectation for an unsuffixed literal, and `infer_call`
checks each argument against its parameter type (`infer_arg_for`) so the
literal adapts in argument position as well. An explicit `1.5f64` in an `f32`
position still warns. `examples/tensor_demo.pie` 14 → 1.

---

# Twentieth finding: a method call was always a fresh variable

`N_EXPR_METHOD` inferred its children and returned a fresh variable, whatever
the method resolved to:

    fn area : i64 -> i64 | x -> x
    fn f : i64 -> str | q -> q.area()          -- 0 mismatches

Resolution fills `e.resolved` for UFCS and module-qualified calls; the checker
fills it for impl methods. When that is a function declaration, the node is a
call whose arguments are the receiver followed by the written arguments —
except a TYPE receiver (`Type.method(inst)`), which is disambiguation only,
the same rule the lowerer applies. Type it like a call. Corpus 279 → 232.

---

# Twenty-first finding: struct literals never checked unknown/missing fields

`docs/reference/v.md:502` says construction validates *"unknown / missing /
mistyped fields"*; only the mistyped half existed in the inferencer:

    P { x: 1, y: 2, z: 3 }     -- P has no z: 0 diagnostics
    P { x: 1 }                 -- P also declares y: 0 diagnostics

`N_EXPR_STRUCT_LIT` now reports `W3104 no such field on this struct: <name>`
for an unknown field initialiser and, for a literal (an update carries the
base's remaining fields), `W3105 struct literal is missing a declared field:
<name>`.

---

# Twenty-second finding: enum variant payloads never checked

An enum variant constructor is not a `fn`, so `infer_call` fell through to the
`TY_NAMED` branch and ignored every argument:

    type E = enum A(i64)
    fn f : () -> E | () -> A("s")     -- 0 diagnostics

A call whose callee resolved to `N_DECL_VARIANT` is now typed from the
variant's declared payload fields; each argument is checked against its field
type (arity mismatches also report W3102).

---

# Twenty-third finding: struct pattern fields never validated

A struct pattern naming a field the struct does not declare was silently
accepted; the binder became a fresh variable:

    type P = struct x : i64
    fn bad : P -> i64 | P { q: a } -> a     -- 0 diagnostics

`N_PAT_STRUCT` now reports `W3104 no such field on this struct: q`.

---

# Twenty-fourth finding: fixed array length not checked in the checking direction

`check()` on an array literal against `[T; N]` checked the elements and then
cached the literal at the expected type without comparing lengths:

    let a : [i64; 3] = [1i64, 2i64]     -- 0 mismatches
    a = [1i64, 2i64, 3i64]              -- a : [i64; 2]: 0 mismatches

Call arguments were fine only because `unify` compares `length`. The array
branch now reports `[i64; 2] is not [i64; 3]` (repeat form `[v; n]` included).

---

# Twenty-fifth finding: array-to-slice decay missing from subtype

`CoercionRules.classify` carries `CO_ARRAY_TO_SLICE` (pfront_check.c3:215) and
the slice conformance case (254_slice_basics) passes an array where a slice is
wanted, but `TypeTable.subtype` had no `[T; N] <: [T]` rule:

    sum(arr)            -- arr : [i64; 4], sum : [i64] -> i64 -> "[i64; 4] is not [i64]"
    sum([9, 1])         -- "[(i64 ∪ i64); 2] is not [i64]"

Added the subtype rule; `infer_arg_for` now checks a literal array against
`[T]`/`[T; N]` so its elements adopt T (which also makes `[i64; 2] is not
[i64; 3]` report the exact length mismatch).

---

# Twenty-sixth finding: range indexing inferred an element instead of a slice

`a[lo..hi]` parses as `N_EXPR_INDEX` with an `N_EXPR_RANGE` child; the lowerer
explicitly treats that shape as a slice (air_low.c3:1225). The inferencer
returned `element_of(base)` for every index, though, so for `a : [i64; 6]`:

    let b = a[1..4]         -- b was i64, not [i64]
    b.len                   -- not typed as a slice
    take(a[1..4])           -- take : [i64] -> i64, rejected

The range-index branch now returns a slice of the base element type. Ordinary
`a[i]` indexing remains element-typed.

---

# Twenty-seventh finding: known non-function call targets returned a fresh type

`infer_call` handled functions and unknown type variables, but a scalar or
aggregate callee fell through to `fresh_var(false)`. Thus a known value could
be called without a type mismatch:

    let x : i64 = 1i64; x()       -- 0 mismatches
    (1i64)()                      -- 0 mismatches
    ("s")()                       -- 0 mismatches
    let p : P = ...; p()          -- 0 mismatches

Calls through a known non-function source shape now report W3100
`call target is not callable` at the callee; permissive calls still get a
fresh result type, while `--strict-types` promotes the mismatch. Function
values and closures remain callable. The gradual sort pass suppresses its
coarser W4060 for a call already diagnosed precisely by inference.

---

# Twenty-eighth finding: indexing a known non-container returned a fresh type

`N_EXPR_INDEX` always returned `element_of(base)`. That helper returns a fresh
variable for a known scalar/tuple/struct/function base, so these were accepted
with 0 mismatches:

    let x = 1i64; x[0i64]
    let t = (1i64, 2i64); t[0i64]
    let p = P { x: 1i64 }; p[0i64]

The index arm now reports W3100 `index base is not indexable` for known
non-container shapes while leaving unknown types permissive. Arrays, slices,
strings and pointers retain their element types. The gradual sort pass avoids a
duplicate W4060 when the precise W3100 already covers that base.

---

# Twenty-ninth finding: `for` accepted non-iterable values

`N_EXPR_FOR` used `element_of(it)` to bind its pattern, and `element_of`
returns a fresh variable for known unsupported types. Consequently:

    for x in 5i64       -- 0 mismatches
    for x in p          -- p : *i64, 0 mismatches

The lowerer only handles range syntax, arrays, slices and strings. The
inferencer now reports W3100 `for iterable is not iterable` for other known
shapes, leaving unknown values permissive and preserving supported iterables.

---

# Thirtieth finding: unary minus and bitwise complement skipped operand checks

`N_EXPR_UNARY` returned its operand unchanged for `-` and `~`, so matching
result annotations hid invalid operators:

    fn f : () -> bool | () -> -true       -- 0 mismatches
    fn f : () -> bool | () -> ~true       -- 0 mismatches
    fn f : () -> f64  | () -> ~1.5        -- 0 mismatches

Unary minus now accepts known integers/floats and constrains unbound operands
to the numeric family; `~` accepts known integers. `!`, `not`, and `¬` share
the bool-or-integer overload. For set-valued operands, every union member must
support the operator; an intersection is accepted when one of its constraints
is sufficient (or it is empty). This preserves valid numeric, integer, and
bool/integer unions while reporting invalid unions. A known bad operand reports
W3100 once and retains its operand type as the permissive result, avoiding a
second mismatch from an enclosing annotation. The numeric constraint also
resolves five spurious `i64 ∪ ?tN` mismatches in `stdlib/io.pie`,
`stdlib/os/linux/io_uring.pie`, and `stdlib/os/linux/tls.pie` (corpus 220 → 215).
Fixture `141_unary_operands.pie` covers nine invalid operands, strict promotion,
and valid scalar and union alternatives; the `unary_operands` gate was verified
to fail when the inference fix was reverted.

---

# Thirty-first finding: `self` expressions lost their binder type

The parser emits a `N_PAT_IDENT` for a `self` pattern but a separate
`N_EXPR_SELF` for the expression spelling. The resolver did not look up that
expression, and the inferencer had no `N_EXPR_SELF` case, so the expression
fell through to a fresh type:

    fn f : i64 -> str | self -> self                 -- 0 mismatches
    fn g : (i64, str) -> str | (self, _) -> self    -- 0 mismatches

The resolver now resolves the keyword expression through the ordinary value
scope, marking the matching binder used; inference reads the binder's cached
type. An unbound `self` now gets the same E3005 undefined-name diagnostic as
other unbound values. Fixture `142_self_binding_type.pie` covers scalar and
tuple binders, valid uses, an unbound reference, and `--strict-types`; the gate
was verified to fail when the resolver/inference changes were reverted.
