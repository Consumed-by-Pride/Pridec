# 90_interpreter.pie — what Pride accepted, and what it refused

A 1562-line tree-walking interpreter for **Pielet** (a small expression
language: `let`, assignment, `print`, `if/then/else/end`, `while/do/end`,
arithmetic, comparison, `and`/`or`, top-level `fn f(a) = expr` with recursion),
written in the executable subset, with no stdlib, no libc and no string type at
runtime. Every table is a fixed-size `alloc [T; n]` taken in `world_new` and
freed in `world_free`; every index is an `i64`; `MISSING` (`0 - 1`) is the "no
node" sentinel.

Status of the file itself, in this tree:

| check | result |
| --- | --- |
| `./pfrontc tests/exec/90_interpreter.pie -I stdlib -I . --plain --quiet` | `errors=0 warnings=32 modules=5` |
| `./pfrontc … --emit-air-low --plain` | `air-low: 120 function(s) lowered -> tests/exec/90_interpreter.low.air`, `errors=0` |
| `./tmp/airtool verify-low tests/exec/90_interpreter.low.air` | `verify-low: 0 error(s)` |
| `./tmp/airtool verify` / `lint` (via `tests/air3/low_corpus.sh`) | PASS |
| `bash tests/pfront/audit.sh` | `examined=… unlowered=43 lowered=1`, audit PASS |
| `make test-pfront` | `pass=191 fail=0`, stdlib self-clean 261/261 |
| `wc -l` | 1562, no filler, and `--air-audit` reports **no** unlowered `fn` |

The 43 "unlowered" nodes the audit reports are the 42 top-level `let`
constants plus `type Str` — constants are folded at their use sites, so no
runtime storage is emitted for them (the same pattern as
`tests/exec/55_type_capacity.pie`). No *function* is unlowered: everything is
reachable from `main`. Getting there took three small repairs, visible in the
code: a hand-written `p_take_comma` was exactly the existing `p_match(kind)`;
`byte_at` now does the bounds check the numeric scanner had inlined; and the
token-name table `tok_name` is used by the driver, which names the token that
ended an unsuccessful parse (`w.errtok`, set in `p_expect`).

**Nothing in this file has been executed.** Execution moved out of this tree
with the backend layer: `tests/exec` programs stop at `.air`, so the 14
self-tests inside the interpreter and the `-- EXPECT:` transcript have only
ever been read by the front end. That is the one claim in this file that cannot
be checked here, and it is stated as such in the file header.

## Constructs — attempted, and what happened

One line per construct. "worked" means `--emit-air-low` produced a `.air` and
`airtool verify-low` accepted it; refusals quote the diagnostic verbatim.

### Data modelling

| construct | result |
| --- | --- |
| `struct` of scalars, passed by value, nested field reads | worked |
| array of structs as a struct field (`syms : [Sym; 64]`), `t.syms[n] = s` | worked |
| `enum` with `i64` payload, `match` with payload binding | worked |
| `enum` variant with **two** payloads, e.g. `| TPair(Tag, Tag)` | worked |
| self-referential data through a box (`| CCons(*Node)`) | worked |
| struct declared inline inside an enum tag (`| NBin(BinOp)`) | worked |
| enum value stored in a struct field, matched out of it | worked |
| generic struct: `type Box<T> = struct` / `Box<i64> { … }` | worked (the program does not need it — every table is `i64`-shaped) |
| `enum` variant carrying a struct **unboxed**: `| Pt(Pt)` | **refused** — `enum payload field must be a single word: enum payloads are i64-valued (a scalar, a pointer, or the enum itself) -- box an array, tuple or struct behind *T` |
| a single `enum Op` with 16 variants, used from a 1.5k-line file | **refused, silently** — the declaration was parsed with **15** children (`--dump-ast` shows `OAdd … ONot`, `ONone` gone; an instrumented `air_low.c3` printed `child_count=15`), so `Op.ONone` lowered to `7xx:16: in 'op_at': not lowered yet (this access path): field-access`. The identical 16-variant enum in a small file keeps all 16; re-ordering the variants inside the big file also brings the 16th back. Workaround used: **split into `BinOp` (15, incl. the `BNone` sentinel) + `UnOp` (2)**, and keep every enum ≤ 15 variants. |

### Expressions and control flow

| construct | result |
| --- | --- |
| `if/else` used as an expression (`let x = if c then a else b`) | worked |
| long `else if` ladders (opcode and token dispatch, ~15 deep) | worked |
| `while` with a flag (`go`) as the only exit | worked |
| `break` inside `while` | worked |
| `continue` inside `while` | worked |
| `return` from inside a `while` inside a function | worked |
| `for i in 0..4` | worked |
| mutual recursion (`eval_expr → eval_call → eval_fn → eval_expr`) | worked |
| function value passed by name into a `fn(*World, *Parser) -> i64` parameter | worked |
| shadowing: `let x = …` then `let x = x + …` | worked |
| tuple return `(i64, i64)` + `.0` / `.1` | worked |
| `match` with literal arms and `_` | worked |
| integer sentinel `let MISSING : i64 = 0i64 - 1i64` | worked |
| closures: `let f = |x| x + 1i64` | **refused** — `3:15: expected an expression` |
| multi-parameter `fn` without a tuple type: `| a, b -> …` | **refused** — `2:8: undefined name` |
| generic function: `fn id[T] : T -> T` | **refused** — `1:10: expected an expression` |
| string concatenation `a ++ b` | **refused** — `6:17: in 'main': not lowered yet (binary operator): binary` |
| range pattern `| 0..=9 ->` | **refused** — `5:11: in 'main': not lowered yet (expression): pat-literal` |
| empty struct literal `Vec { }` | **refused** — `7:15: in 'main': field is not initialised: n` |
| assigning to a parameter (`n = n + 1i64` where `n : i64` is a param) | **refused** — `3:7: in 'bump': not lowered yet (assignment target that is not a mutable place): ident` (use `let mut k = n`) |
| a function named `poison` (also `use`) | **refused** — `5:17: in 'main': not lowered yet (call through a callee that is not a function or a function value): call` (the name collides with a compiler builtin; `taint` is fine) |
| `if cond / <call returning i64>` with `else / <assignment>` | **refused** — `in 'parse_params': if branches have different types: i64 vs unit`. Both arms must have the same type even when the `if` is only a statement; fixed by giving each arm a value (`p_match(w, p, TK_COMMA)` returns `i64`) — see `parse_args`/`parse_params` |

### Strings, memory, syscalls

| construct | result |
| --- | --- |
| `type Str = str`, literal passed straight to a `*u8` parameter | worked |
| `s.ptr as *u8` and `s.len` as a call argument | worked |
| `s as *u8` **straight into a call argument** | **refused by the verifier, not the front end** — the front end is clean and `airtool verify-low` says `in 'through': coerce between these types is not defined(null)` (binding it first, `let p = s as *u8`, is fine; `.ptr` is the shape that works everywhere) |
| `"abcd".len` (field on a literal) | **refused** — `2:17: in 'main': field is not declared: len` |
| indexing a `Str` value: `s[1] as i64` | worked |
| runtime-sized `alloc [i64; 8]`, indexed writes, `free` | worked |
| `alloc T` for a struct, field writes through the pointer, `free` | worked |
| `defer free buf` | worked |
| `syscall(1, 1, buf as i64, len)` for output | worked (all output in this file goes through it) |

## Notes on the toolchain used here

The sandbox had no `~/.cache/c3tool`, so `pfrontc` and `airtool` were built
from the npm `@c3-lang/c3c` 0.6.2 binary through `scripts/c3c-062-shim.py`
(`make pfrontc C3C=… C3C_LIB=…` / `make airtool …`). Two shim-level
incompatibilities had to be worked around in the build tree only — `*::size` →
`*.sizeof`, and a `default: break;` in `pfront_obligation.c3 solve_one` — no
compiler source in the repository was touched, and none of the interpreter's
verification above depends on them.

The one place where the interpreter had to be rewritten around a *debugging*
obstacle: instrumenting `air_low.c3` from another module needs the module
prefix (`libc::fprintf`, not `fprintf`), otherwise the build fails with
`Functions from other modules must be prefixed with the module name.`
