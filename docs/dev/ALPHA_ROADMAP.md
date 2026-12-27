# Roadmap to the alphas — rough, measured, and kept true

Written 2026-12-26 against `c809ae7` (tag-in-waiting `0.0.1-alpha.1`). Every
number below is a command this session ran. When a number here disagrees with a
gate, the gate is right and this file gets fixed in the same commit.

The shape of the thing: the front end emits verified AIR 4 and there is an
interpreter that computes values from it. There is no backend. So the alpha
series is about making what exists *trustworthy and usable*, not about adding
language surface — the surface already holds (506/506 coverage, 262/262
conformance, 261/261 stdlib, 666 sources through the optimizer gate).

---

## alpha.1 — "it is a thing you can download and run"  (**done**, `c809ae7`)

| item | state |
|---|---|
| one version number, printed by all five tools | **done** — `VERSION`, `make test-version` |
| one command from source to a number | **done** — `pride-run`, `make test-run` pins `fib(10)` |
| an archive that works outside the checkout | **done** — ships `stdlib/`, `aireval`, `pride-run`, docs, examples; smoke-tested before publish |
| gates a release must pass = gates a merge must pass | **done** — `make test` + AIR suite + fixtures + roundtrip in both workflows |

## alpha.2 — "the surfaces do not lie"  (in progress: 5, the rest landed)

| # | item | why it matters | gate that lands with it | state |
|---|---|---|---|---|
| 5 | exec-corpus value tables | the only values ever checked were 8 match-dispatch tables; `tests/exec` (64 `.pie` programs) had no expectations at all | `make test-exec`, `make test-exec-table` (table shape + the corpus' own `-- EXPECT:` contracts) | **started** — 70 values over 16 rows in 12 programs; `make test-exec-table` keeps the oracle honest without a compiler and prints the census (17 of 64 programs expose an effect-free `i64 -> i64` function, 12 of those have a row) |
| 6 | printer round-trip | `--print-src` is the "nothing is hidden" promise; printed source that no longer lowers makes it a lie | `make test-roundtrip` (floor 709 → **806**) | **done** — 800 pass / 0 fail / 146 skipped |
| 7 | stdlib warning hygiene | "compiles clean" should mean 0 errors *and* 0 warnings | `make test-stdlib` | **done** — 261/261 compile, 0 errors, 524 warnings (floor 524); the codes are indexed, the count is not yet zero |
| 8 | error-code index | 142 codes existed and none were documented in `docs/reference/` | `make test-codes` | **done** — 151 codes in `docs/reference/ERRORS.md`, gate fails on drift |
| 9 | doc truth sweep | `docs/dev/*` carried pre-alpha measurements that read as current | review | **done** — historical banners on `WHERE_PRIDE_IS.md` and `ROADMAP.md`, both pointing here |
| 10 | `make all` builds the toolchain | a fresh clone should get the five tools, not one | `make` in CI | **done** — `all: toolchain`; both workflows build with plain `make` |

Order: 10 (minutes), 9 (hours), 8, 7, 6, 5 (days). Each item lands with its
gate; no item lands that trades another gate.

### What item 6 actually was

Round-trip was reported as a type-annotation problem. It was not: the printer
was emitting source that meant something else. Fourteen defects, each found by
printing a file, compiling the print, and reading the first diagnostic:

| printed | should have been | cause |
|---|---|---|
| `¬p ? ¬q` | `¬ p and ¬ q` | seven infix tokens (`and`, `or`, `as`, `∈`, `@`, `..`, `..=`) had a precedence and no spelling, and `op_text` answers `?` for anything it does not know |
| `impl AreaArea {` | `impl Area for Pt` | the impl header printed the interface name twice and never the `for` target |
| `P { P, x: x }` | `P { x }` | a struct pattern's type-path child was printed as a FIELD |
| `_S { A: a }` | `{ A: a }` | an ANONYMOUS struct pattern has no name; the fallback was printed as one |
| `fn scale : (Self, i64) -> Self { }` | `fn scale : (Self, i64) -> Self` | every bodyless fn (interface member, `extern`, prelude decl) gained an empty body, and a body kills the signature |
| `_G<Vec, i64>` | `Vec<i64>` | a generic type's base name was printed as its first ARGUMENT |
| `type NonNull<T> = (typaram ...)` | `type NonNull<T> = T ∩ ¬null` | the `N_DECL_TYPEPARAM` child was taken for the aliased type |
| `(fn(A, A) -> A ! [r], A)` | `(A -> A ! [..r], A)` | a fn type with an effect row cannot be written `fn(...)` inside parentheses, and the row's `..` tail was dropped |
| `..x:(t);y:(t);` | `({ x : i64, y : i64, .. })` | a structural record type printed its resolver signature STRING |
| `extern fn sink() -> i64 -> ()` | `extern fn sink : i64 -> () ! [IO]` | the colon spelling of an extern signature printed its parameters twice |
| `if c {} .m()` | `(if c {}).m()` | block-shaped expressions and struct literals needed parentheses as postfix receivers |
| `while c then f(a, b)` | same | a `then` body is an expression, but was printed as a block, turning one call into three statements |
| `os.linux;` + args | `os.linux.memmove(...)` | same defect, in `stdlib/fmt.pie` |
| `}; \| 2 -> ...` | `} \| 2 -> ...` | the brace form refuses a `;` after a block-bodied match arm |

Two guards came out of it that outlive the fixes: `make test-roundtrip` is now
part of `make test` (it was a CI-only gate), and
`tests/pfront/test_printer_operators.py` holds `sp_prec` and `op_text` together,
so an operator added to one and not the other fails in the harness rather than
in a printed file.

### What item 5 still needs

`aireval` evaluated a ONE-parameter function over an integer range. That was the
whole reason the tables covered 12 of 64 programs: the other 52 write `main`, a
`() -> () ! [IO]` entry point that does syscalls, and a value table cannot pin
what nothing can produce.

**Landed since:** `aireval FILE FN --at A,B,...` — one evaluation with the
arguments written out, arity checked against the function, `--at ""` for a
`() -> T`. The sweep keeps its exact output, checksum included, because
`make test-run` pins it. `AIR/tests/aireval.sh` holds the command contract
(0/1/2/3 arguments, arity and unknown-name refusals) and runs inside
`make -C AIR test`; `AIR/tests/fixtures/arity.air` is its input. `tests/exec/run.sh`
accepts both row shapes now (`LO HI` sweep, `at A,B` or `at -` single call).

**Still open:** the table itself has not grown past those 12 programs, because
growing it means running the gate, and the C3 toolchain (`c3c`, 49 MB, normally
staged at `google_drive/c3-binaries.tar.gz`) is not present in the sandbox this
work was written in — `pfrontc` cannot be rebuilt, so no `.pie` can be compiled
to `.air`. `make test-exec-table` still runs in that sandbox — it needs no
compiler — but it checks the oracle's shape, not its values.

Two facts to carry into the session that has a toolchain:

* five programs have a table-able unary function and no row yet —
  `03_primes_sieve.pie:count_primes`, `14_effects.pie:safe_square`,
  `25_effect_resume_value.pie:worker`, `27_effect_poly_forward.pie:inc_log`,
  `47_algebraic_identities.pie:side`. Three of those are effect-handler
  programs, so the open question is whether `aireval` evaluates a function
  whose body performs an effect, not whether the signature is reachable.
* every other program's functions take zero or k arguments, which `--at` now
  reaches; the ones with `! [IO]` bodies are the ones that cannot be pinned,
  because the value of `main` is not a number.

## alpha.3 — "the language, documented like a language"  (in progress: the doc gate)

- Error-message quality pass: every code reachable from a corpus case, with the
  case named in the index. (Follows 8.) — **the worklist half is done**: the
  index now separates the 110 codes whose message is a literal at the call site
  from the 41 that compose it at run time (naming the buffer) and the 34 that
  carry a help note, so "which messages are worth rewriting" no longer needs a
  run. Naming a *case* per code still needs the compiler: nothing in the tree
  says which source reaches which code.
- `docs/pride/SYNTAX.md` reconciled with what the front end actually accepts —
  **done**, as a gate: `make test-syntax-doc`
  (`tests/pfront/test_syntax_doc.py`) reads `infix_prec`, `sp_prec`, `op_text`,
  `keyword_type`, `parse_unary`, `valid_escape_head`, `unicode_operator_at` and
  `ty_from_node` out of the front end and fails when the book disagrees. It
  found seven claims that had drifted; the table below is what they were. Reconcile-by-reading is what let them drift, so the item lands as a
  check, not as a proofread. It needs no compiler, which is why it is the one
  alpha.3 item that can land in a tree with no `pfrontc`.
- Conformance growth: 262 cases is what the corpus holds, not what the language
  is; grow toward the effect/row/modal corners the theory passes were built for.
- Compile-speed budget: `--time-passes` exists, nothing asserts a number.

### What the syntax gate found

| claim in the book | what the front end has |
|---|---|
| §6 level 6 is `<` `<=` `>` `>=` `∈` | also `≤` and `≥` — `TOKEN_LEQ_UNI`/`TOKEN_GEQ_UNI` bind at that level, `op_text` spells them, and they were documented nowhere |
| prefix operators are `-` `!` `not` `~` `&` `*` | also `¬` (its own token, not a `not` alias) and `&mut` (`parse_unary` accepts `mut` after `&`) |
| "the lexer recognises 113 keywords" | 113 words in the `span_eq` table, of which 110 are keyword tokens and three (`true`, `false`, `null`) are literal words |
| `quote` and `with` are out-of-subset keywords | both have `parse_*` cases, so they parse; the book lists them twice, in both the "matters" block and the "never parsed" list |
| §1.6 lists six string escapes | the lexer accepts nine: `\'` and `\u{HHHH}` were missing, and `\u{...}` is the only way to write a code point |
| §2.1 lists twelve primitive types and says "there is no separate `char` type" | `ty_from_node` resolves `char` (as a 32-bit unsigned value), plus `unit`, `never`, `i128` and `u128` — seventeen names |
| the lexer's diagnostic names for the unicode tokens were `&cap;`, `&cup;`, `_|_`, `in-set`, `~not`, `forall`, `exists`, `empty`, `sigma`, `phi`, and the ASCII pairings `>=`/`<=`/`!=` for `≥`/`≤`/`≠` | every one of the 15 rows now answers the character that `unicode_operator_at` lexes, so a message that names an operator shows what the user types (`pfront_lex.c3`, `token_type_name`) |

## Housekeeping that landed on the way

* `make test-docs` — every relative Markdown link resolves, with historical
  documents allowed to keep theirs behind the repo's banner (13 dead links
  fixed, `tools/doc_links.py`).

## beta gate — "a program is a process"

- A backend that consumes AIR 4/LAIR (the retired AIR 3.1 chain is history).
- `tests/exec` value tables become native-execution tests: same expectations,
  real processes, `aireval` demoted to the reference implementation.
- Then, and only then, the README's "FASTER THAN RUST" clause has something to
  measure.
