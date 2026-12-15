# Grown-test bug ledger (`tests/grown/`)

Bugs found by using the compiler at scale: Project 1 (`plexer/`, a self-hosted
lexer, ~2.4 kLoC of Pride) and Project 2 (`regress/`, a 40-case corpus), plus
a 40-program feature hunt (`hunt/`). Each bug has an executable repro in
`hunt/B*.pie`; run `bash tests/grown/hunt/run.sh`.

Status vocabulary: **open** (repro fails today), **worked-around** (documented
avoid-list pattern), **fixed** (patch landed, corpus green), **env** (toolchain
or harness issue, not a Pride compiler bug).

---

## 1. Compiler bugs (all fixed as of 2026-11-27)

### B01 — method-call syntax is not lowered — FIXED (79fc099)
- repro: `hunt/B01_method_call.pie` (corpus 28, 30)
- `recv.method(args)` and `Type.method(inst)` reach air-low and die:
  `not lowered yet (method call): method`. The checker resolves them fine
  (0 errors), so this is purely an air-low gap. Plain `fn` + direct call works.

### B02 — capturing closure literal fails to lower — FIXED (7f06f79)
- repro: `hunt/B02_closure_capture.pie` (corpus 27)
- A lambda that captures and mutates a local, bound through a fn-typed let:
  `not lowered yet (function type shape): ty-fn`.
- Non-capturing lambdas returned as values WORK (`hunt/z01_fnretfn.pie`),
  fn-typed params/args/struct fields WORK (h28/h29) — the gap is specific to
  the capture path of the closure-literal form.

### B03 — explicit generic instantiation `f<T>(x)` is not parsed — FIXED (8ee2746)
- repro: `hunt/B03_generic_inst.pie` (corpus 29)
- `pairify<i64>(3i64, 4i64)` is read as the comparison `pairify < i64`, so the
  type name becomes an unbound identifier:
  `name does not resolve to a local, function or global: i64` (6/6 runs).
  An older binary surfaced the later stage instead ("generic function used
  without type arguments" in air-low). Inference (`pairify(3i64, 4i64)`) works.
- Workaround: always rely on inference.

### B04 — recursive enum payload layout truncates — FIXED (51c288b)
- repro: `hunt/B04_recursive_enum.pie` (corpus 25)
- Enum payload storage is sized by the largest variant's FIELD COUNT, not its
  byte size. Emitted C: `struct Tree { int64_t tag; int64_t payload[2]; }` —
  but a `Node(Tree, Tree)` payload needs 2 × sizeof(Tree) bytes. Self-
  referential fields count as ONE slot. Consequences: every tag/payload access
  overlaps; totals come back as garbage that WOBBLES BETWEEN RUNS (66, 253
  observed — uninitialised overlap), and deeper trees trap (corpus 25 SIGILL).
- Non-recursive enums with struct payloads size CORRECTLY (a 3-field struct
  variant yields `payload[3]`), so only recursion (or any variant whose field
  byte-size exceeds its field-slot count) is broken.

### B05 — `for row in m` iterates a 2D array wrongly — FIXED (b96413f)
- repro: `hunt/B05_2d_forin.pie` (hunt battery h08)
- Summing all elements of `[[i64;2];3]` via for-in gives 10 instead of 21
  (exit 245). Explicit `m[i]` indexing and row copies are CORRECT — an earlier
  suspicion against them was an exit-mask oracle error (307 & 255 == 51).
  The iteration path feeds wrong row pointers.

### B06 — aggregate equality emits an undefined value — FIXED (c9750ca, family)
- repros: `hunt/B06_struct_eq.pie`, `B06b_tuple_eq.pie`, `B06c_array_eq.pie`
  (hunt battery h14/k04/k05)
- `a == b` on struct, tuple, AND array values all lower to `_t6 = /*undef*/;`
  — a literal comment as an expression — which gcc rejects ("expected
  expression before ';'"). Expected: field-wise compare / memcmp, or a clean
  front-end rejection. (Integer `==` is fine; see B13 for enums.)

### B07 — aggregate global initializers are broken — FIXED (33b14db, family: B07/b/c/d)
- repros: `hunt/B07_global_struct.pie` (a), `B07b_global_array.pie` (b),
  `B07c_global_enum.pie` (c), `B07d_global_ref.pie` (d)
- a. struct-literal global → air_c emits `const P pear_out_origin = ;`
     (empty initialiser; gcc error).
- b. array-literal global → same empty-initialiser emission.
- c. enum-constructor global (`let base : Color = Red`) → air-low
     "global initialiser that is not a constant: ident".
- d. global referencing another global (`let k2 : i64 = k * 2i64`) → same,
     "binary".
- Scalar-literal globals of i64/bool type work (h31/h32 pass). Globals of
  enum/struct/array type or with any computed initialiser do not.

### B08 — string `==` compares pointers — FIXED (c9750ca)
- repro: `hunt/B08_string_eq.pie` (hunt battery h30)
- `"abc" == "abc"` is FALSE: the emitted C is `(a == b)` on two distinct
  literal pointers. Byte comparison or a type error is expected.

### B09 — `alloc [T; expr]` with a field access in expr is unlowered — FIXED (0b47374)
- repro: `hunt/B09_alloc_dyn_size.pie` (corpus 32)
- `alloc [i64; v.cap * 2i64]` (v a pointer parameter) → air-low
  "not lowered yet (this access path): field-access". Literal and plain-local
  size expressions work.

### B10 — `let mut (a, b) = t` does not propagate mutability — FIXED (67ef5a9)
- repro: `hunt/B10_letmut_destructure.pie` (corpus 26)
- The destructuring let compiles; a later `m = m + n` fails with the
  misleading "assignment target that is not a mutable place: ident".
  Mutability should propagate through tuple patterns (or the pattern should
  be rejected at the let).

### B11 — constant division by zero is not diagnosed — FIXED (c9750ca; repro stays FRONT — the fixed compiler rejects the program)
- repro: `hunt/B11_const_divzero.pie` (hunt battery h36)
- `1i64 / 0i64` compiles silently and traps SIGFPE (exit 136) at runtime.
  Const-eval already counts overflow/div-zero elsewhere; this fold reaches
  codegen undiagnosed.

### B13 — enum == is payload-blind — FIXED (c9750ca)
- repro: `hunt/B13_enum_payload_eq.pie` (hunt battery k03)
- `A(1) == A(2)` evaluates TRUE: the tag-comparison lowering introduced as the
  enum-`==` workaround (§4) compares only the tag field. Enums with payloads
  need deep equality, or `==` must be rejected for them.

### B12 — NONDETERMINISTIC resolver failure — repro green, NOT CLOSED (watch)
- repro: `hunt/B12_nondet_resolve.pie`
- The same input + same binary succeeds ~5/6 runs and fails ~1/6 with
  `name does not resolve to a local, function or global: i64` aimed at a
  lambda parameter annotation. Observed also as intermittent
  "cannot find module for this import" on identical builds (session 1).
  Suspected hash/rehash UB in the resolver; every "unbound name" that comes
  and goes across identical runs is probably this bug, and it poisoned two
  earlier triage sessions.

## 2. Open front-end / syntax gaps (diagnosed, not crashes)

- **Layout-form struct literal does not parse**: `F\n  field: v` (newline
  layout) → "expected an expression". Brace form `F { a: v, ... }` works.
  (corpus 20 was written this way originally).
- **Labeled loops do not parse** (`outer: while ...`); avoid labels.
- **Statement-position `if` requires both branches to have the same type**;
  `if c then 5 else ()` (i64 vs unit) → air-low "if branches have different
  types". Use a `let mut res` accumulator.
- **Expression-position helpers used as statements must be unit-typed**;
  `let c = advance(st)` in statement context breaks lowering — split into
  peek + advance.
- **Syscall-style wrappers**: if/else arms must unify; assign into a
  `let mut res` instead of returning different types per arm.
- **Exit codes are masked**: `exit = main() & 0xFF`. Both "silent corruption"
  false alarms in this ledger's history were correct values ≥ 256.

## 3. Environment / toolchain notes (env)

- **c3c 0.6.2 (npm) quirks** (all worked around in-tree; keep for history):
  - decimal literals ≥ 2^63 are folded as SIGNED i64 by constant propagation
    (i64-min bit pattern, limit 0) — the ternary `neg ? 9223372036854775808UL
    : maxUL` computed lim == i64::MIN bit pattern;
  - `u % 10` / `u / 10` on ulong compiles to SIGNED division (garbage digits
    in any int-to-decimal printer for values ≥ 2^63); `UL` suffixes fix it;
  - `\xNN` escapes with NN ≥ 0x80 are codepoint escapes (shim step 13 fixes);
  - the shim `scripts/c3c-062-shim.py` is still required for 0.6.2 builds.
- **c3c 0.8.6 (from the user's Google Drive,
  `google_drive/c3-linux-static.tar.gz`)** builds pfront from PRISTINE source:
  needs `--max-stack-object-size 262144` (defaults 64 KB; pfront has 73–239 KB
  locals) and rejects `obj.method(explicit_receiver, ...)` double-receiver
  calls (fixed in-tree). pfrontc is built with 0.8.6 since 2026-11-27.
  Restore either toolchain with `bash tests/grown/setup_toolchain.sh` after a
  sandbox reset; the Drive tarball is the master copy (gitignored by repo
  convention `google_drive/`).
- **Freshly linked executables inside the workspace cannot be executed**
  under the sandbox (exit 127 "not found") — all runners build into /tmp.
- **GitHub release-asset hosts are blocked** by the sandbox proxy; npm/pypi
  are reachable. No local LLVM → c3c 0.8.x cannot be built from source.
- **`/tmp` and `~/.cache` do not survive sandbox resets**; the workspace does,
  except that `google_drive/` is gitignored (so the tarball must be re-fetched
  from Drive if the workspace itself is ever re-cloned).

## 4. Fixed this session (kept for regression context)

- **PE cast truncation** (the real root cause of wrong constant narrow casts):
  `theory_stage.c3` PartialEvaluator returned the child's value UNTRUNCATED
  for `as` casts — `(-1) as u8 == 255u8` folded to false and baked a wrong
  branch into the AIR. Now truncates to the target width (signed/unsigned).
- **ConstEval + SCCP cast guards**: `pfront_sema.c3` ConstEval cast fold
  refuses unrecognised targets instead of folding through; `pfront_sccp.c3`
  treats width-less cast nodes as overdefined (cast nodes never carry
  `p.width`, so the old code propagated the untruncated value).
- **air_read i64 literal guard** rewritten on quotient/remainder (all
  constants < 2^63) — the old `9223372036854775808UL` limit was poisoned by
  the 0.6.2 signed-fold above; any negative literal containing a `0` digit
  failed with "integer literal out of range".
- **`Sb.int_` UL divisors** (0.6.2 signed-div codegen) — air-write printed
  garbage for i64-min.
- **Array-return ABI**: functions returning `[T; N]` lower to wrapper structs
  (`struct __ret_<elem>_<N> { T v[N]; }`); `ret`/call sites memcpy through
  `.v`; definitions emitted via tuple_defs. `int64_t[8] make(...)` signatures
  are not C.
- **Decayed array params**: `memcpy(&xs, &a2, ...)` on an array-typed
  parameter copied the POINTER bytes (params decay); `let`/`store`/cut/jump
  aggregate copies now use the pointer itself as the source.
- **Jump parallel copies of array-typed label args** go through memcpy.
- **Enum variant cap 32 → 96, match-arm cap 64 → 128** (air_low arrays).
- **Enum `==`/`!=` lowers as tag-field comparison** (air-c rejected struct
  `==` with "comparison of a type with no order").
- **Module-qualified variant decl path** (`Low.enum_of_variant_decl` +
  N_EXPR_FIELD) — unverified; bare constructors are the verified form.
- **air_c call forms** use `Ctx.f(c, ...)` for the new helpers (0.8.6 rejects
  `c.f(c, ...)`).
- Earlier session fixes referenced in commit b171bbe: escape handling, air_c
  paren bug, Low.push zero-init.

## 5. Harness bugs (not compiler bugs, fixed in gen_corpus.py)

- corpus 04: i32 oracle wrong (70000 truncates to itself, not 4464).
- corpus 06: main returned the (correct) sum instead of a fails counter.
- corpus 20: layout-form struct literal (see §2).
- corpus 33: returned acc = 360 → exit mask made it look like exit 104.
- corpus 39: expected RPN result 24; the program's own semantics give 30
  (both the asserts and the expectation were mine).

## 5b. Verified correct in round 6 (no bug — record so we do not re-litigate)

- enum with 90 payload variants works; 96-variant fieldless enum at-cap works;
  >96 variants gives a CLEAN diagnostic when a constructor is used
  ("enum with more than 96 variants"); unused enums/constructors DCE away
  silently (which can mask the diagnostic — not a bug).
- match with 130 arms → clean diagnostic ("more than 128 arms").
- 30-field structs: layout, init, field access all correct (an apparent
  -1 was the probe's own arithmetic: f0 stores 0).
- struct literals require every field ("field is not initialised: f1") —
  strict-init behaviour, seemingly intentional.
- string indexing `s[0]`, char escapes (`'\n'`, `'\\'`, `'\''`),
  8-element tuples + `.N`, bool→i64 cast, arrays of tuples, float edges
  (-0.0 ==, inf == inf), string syscalls: all correct.

## 5c. Cross-branch validation vs `arena/ab4be01a-pridec` (2026-11-28)

The 2nd most active branch (`origin/arena/ab4be01a-pridec`, tip `e747d8c`,
git-disjoint from this line, own root) was built with c3c 0.8.6 (same Drive
toolchain) and cross-checked against this ledger. Build note: their tip does
NOT compile under 0.8.6 as committed — 3 braceless `else if` sites need
mechanical braces (patched worktree-only, uncommitted).

**What their branch fixed and documented (real work):**
- `e215ebe` (Nov 28): resolver fix — inline `mod` checked before `load()` in
  `use` resolution; import alias bound in NS_VALUE. Fixes conformance
  58_use_alias + 59_cross_module_collision (their runner's IMPROVED hint
  confirms both). Claimed 196→197 on their line.
- `e747d8c` (Nov 28): `docs/status/RELEASE_001_PLAN.md` (deleted) — measured release
  path: 65 remaining failures grouped into clusters A (missing type-check
  diagnostics ~29), B (spurious warnings ~16 + irdl gaps ~4), C (resolution/
  parse cascades ~12), D (known limits ~4), E (opt-in lint ~4); documents
  that `--strict-types` is inert (`Inferencer.strict` never read) — matches
  our advisory design.
- `docs/status/BUGFIX_ROUND.md` (Aug, deleted): 7 documented parse-layer defects
  (e.g. the `let x = if…` virtual-block DEDENT-theft — 3 failed attempts
  before the `prev_line` invariant fix; stale `implicit_block`; soft keyword
  `then` misreads).

**Cross-measured numbers:** their own conformance suite (262 cases) on a
clean rebuild of their committed tip measures **168/94 here**, not the 197/65
claimed in their release plan — a 29-case gap with the same claimed toolchain;
their committed baselines are also stale (gate still 162/100). Caveat: their
binary's prelude resolution is CWD/argv-relative; measured from their worktree
root, twice, consistent.

**Bug-by-bug status on their tip (`--emit-air-low`):**
| bug | their tip |
|---|---|
| B01 method call | still rejected — "not lowered yet (method)" |
| B02 closure capture | still rejected — "ty-fn" |
| B03 `f<T>(x)` | still rejected — "i64" (their `>>` splitting covers types, not call instantiation) |
| B04 recursive enum | still broken, different mode: ctor calls rejected ("callee that is not a function") |
| B05 2D for-in | LOWERS on their line (runtime correctness untestable — no `--emit-c` there) |
| B06/B06b/B06c == family | LOWERS at AIR level (mine emits `/*undef*/`); runtime untestable |
| B07/B07b aggregate globals | LOWERS at AIR level; runtime untestable |
| B07c/B07d enum-ctor/global-ref globals | still rejected — "ident"/"binary" |
| B08 string ==, B11 const div0 | lower on both; runtime semantics untestable on their tip |
| B09 alloc field-access size | still rejected — "field-access" |
| B10 let-mut destructure | still rejected — "ident" |
| B13 enum == payload-blind | still broken, different mode: ctor-call rejection |
| B12 nondeterminism | not tested (would need repeated suite runs on their line) |

Net: **no bug in this ledger is fixed on their branch**; their line instead
diverged architecturally (removed `--emit-c`, separate pear2/ backend) and
their fixes target the resolver/parse layer (conformance contracts), a
disjoint bug surface. The two lines' remaining work is complementary, not
overlapping.

## 6. Current status (post-fix sweep, 2026-11-27)

- corpus: `bash tests/grown/regress/run.sh` → pass=40 fail=0 (every previously
  open case is fixed).
- plexer (Project 1): green, exit 0, "plexer: OK" (17 selftests + self-host).
- B14 (2026-11-27): a `let mut` whose value is never read loses its binding
  between the resolve/check phases and air-low -- the plain-ident reassignment
  that remains then dies as "not lowered yet (assignment target that is not a
  mutable place): ident" (repro `hunt/B14_dead_store_slot.pie`, FRONT,
  deterministic; confirmed present at the pre-crdt-scheduler tip, so it is not
  caused by the NF_INDEPENDENT reordering). Suspect: a pass between the AST
  dump (which still shows the let) and air_low rewrites blocks without let
  statements whose locals are never read, leaving orphan assigns.
- baselines: `tests/pfront/run.sh` 181/0; hunt battery 21/22 OK (B11_const_divzero
  intentionally FRONT: the fix makes the compiler diagnose the constant
  division by zero). B12's repro has been green since c9750ca but the failure
  was nondeterministic (~1/6 of runs), so keep an eye on any intermittent
  unbound-name error before declaring it dead.
- conformance 162/100 (pre-existing, untouched by the fix chain).
- pfrontc: built with c3c 0.8.6, `--max-stack-object-size 262144`.
