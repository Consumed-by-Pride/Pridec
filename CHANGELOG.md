# Changelog

Versions are the git tags. `VERSION` at the repository root is the canonical
number; every tool prints it (`pfrontc --version`, `air4 --version`,
`aireval --version`, `pieparser --version`, `pride-run --version`), and
`make test-version` fails when the copies disagree.

The nightly series (`0.1.0`, `0.1.1`, …) is machine-cut by `ci/nightly.sh` from
a green `main`; hand-cut releases are tagged explicitly and must match
`VERSION`.

## Unreleased — alpha.2, "the surfaces do not lie" (and the alpha.3 doc gate)

Work in progress; `VERSION` stays `0.0.1-alpha.1` until the series is cut. The
roadmap this follows is `docs/dev/ALPHA_ROADMAP.md`. One alpha.3 item landed
early — the syntax book's reconciliation — because it needs no compiler and
the rest of alpha.2 item 5 does.

### AIR 4 to C

- `AIR/build/air4c` translates a module's scalar-integer subset to one C file:
  `add sub mul and or xor shl shr sar slt ult eq`, `trunc zext sext`, `select`,
  direct calls, the four transfers with block arguments, and traps (a
  `setjmp`/`longjmp` pair, so a trap crosses the C frames of the calls in
  between). Everything else is refused by name — memory operations, inline
  assembly, indirect calls, floats and pointers, globals, variadics — with the
  reason, because the interpreter's cell map is not a target memory model.
  `examples/sum.air` compiles and answers `@sum(92682) = 55607`.
- `AIR/tests/cbackend.sh` is the gate: it compiles the generated C with
  `-Wall -Wextra -Wpedantic -Werror` and compares 1227 calls over 11 modules
  with `aireval`, requiring the two printed lines to be identical: the three AIR
  examples, the same three as LAIR (the path with no lowering), the backend's
  fixtures, and the arity fixture, including both exhaustive `i8` sweeps (256
  inputs each for `@tick` and `@checked_square`). Literals beside the
  differential rows are hand arithmetic, including the values
  `examples/README.md` publishes; `@digits(999999) = 54` is a literal because the
  interpreter's step budget cannot reach it. The census requires every AIR 4 and
  LAIR module in `AIR/` to translate except four negative controls — memory,
  float, pointer and an `extern` callee — each refused by name with no output
  written. `--self-check` runs the gate against two deliberately wrong backends
  and fails if either is accepted; a floor (`800`, ratcheting) catches silent
  loss of coverage; `build/cbackend-refusal` pins 22 refusal classifications,
  including the constructs a `.air` file cannot easily spell (`asm`, `calli`, a
  multi-result binding, an unlowered transfer).

### Gates

- `make all` builds the whole toolchain (all five tools, each printing its
  version) and both workflows build with plain `make`.
- `make test-codes` regenerates `docs/reference/ERRORS.md` (151 codes) from the
  sources and fails when the doc drifts.
- `make test-stdlib` compiles every stdlib module and holds the warning count
  at a recorded floor (524 today, from 261 modules, 0 errors).
- `make test-roundtrip` is now a merge gate, not a CI-only step.
- `make test-exec` evaluates `tests/exec` against hand-written value tables
  (`tests/exec/values.tsv`): 70 values over 16 rows in 12 programs, checked
  through `pfrontc` → `air4 lower` → `aireval`. The oracle is written from the
  programs' semantics, not recorded from a run.
- `make test-exec-table` (`tools/exec_table.py`) checks that oracle without a
  compiler: every row must name a program that exists, a function that program
  declares with that arity, and the number of values the row shape implies. A
  rename in the corpus now fails here, naming the row, instead of surfacing
  later as an evaluator error. It also prints the census the roadmap quotes:
  17 of the 64 programs expose an effect-free `i64 -> i64` function, 12 of them
  have a row. `tests/exec/run.sh --list` prints the table and needs none of the
  three tools, so the oracle is readable in a sandbox that cannot compile.
- The same gate holds the corpus' other oracle: every program that can reach a
  file descriptor (`print`, `sys_write`, a raw `syscall(1, ...)`) must declare
  the bytes it writes in a `-- EXPECT:` line, the escapes in that line must be
  `\n`, `\t` or `\\`, and `-- EXIT:` must be a status. 60 of 60 printing
  programs declare their output today; the check is what keeps that true while
  the evaluator cannot see stdout.

### The evaluator

- `aireval FILE FN --at A,B,...` evaluates once with the arguments written out,
  checked against the function's arity; `--at ""` calls a `() -> T` function.
  The sweep form (`LO HI`) is unchanged, checksum included. This is what lets a
  value table reach the two- and three-parameter functions in `tests/exec`, not
  just the unary ones.
- `AIR/tests/aireval.sh` pins the command contract (0/1/2/3 arguments, arity and
  unknown-name refusals, the sweep's checksum) and runs in `make -C AIR test`.

### The printer

`--print-src` re-emits the tree as `.pie`. It was emitting source that meant
something else, so the round-trip gate stood at 765 pass / 35 fail. Fourteen
defects were fixed — dropped operators (`and`, `or`, `∈`, `..`, …), struct
patterns and struct literals printed without their name or with their type name
as a field, generic types printed as `_G<Name, args>`, structural record types
printed as their resolver signature, effect rows losing their `..` tail,
`extern fn` colon signatures printed twice, `then` bodies printed as blocks (one
call became three statements), and a match arm separator the brace form
refuses. The gate is now 800 pass / 0 fail (floor 806 including the refused
cases). Nothing in the language changed: every fix is the printer agreeing with
what the parser accepts.

### Bootstrap

`make c3c` now says what to do when it cannot get a toolchain. The download
redirects `github.com` to `release-assets.githubusercontent.com`, which some
sandboxes block while allowing `github.com`, so the failure is common and the
old message was one line (`failed to download/extract c3c v0.8.7`) — it now
names the URL, the two ways to fix it, and the shape of the tarball to stage. A
workspace tarball under 1 MB is refused by name instead of failing later inside
`tar`; a blocked `curl -L` writes exactly that kind of empty file.

### The diagnostic index is exact about where a message comes from

`tools/error_index.py` read the first string literal within 600 characters of a
code, so any diagnostic whose text is composed at run time was documented with
its neighbour's literal — 13 of 183 sites had the wrong message (`/prelude.pie`,
a statistics `printf` template), and eleven `add(...)` sites printed `add` in
the severity column. The generator now reads the call's own argument list,
takes the severity from `Severity.SEV_*` when the call is the generic `add`,
and refuses to write the file when it cannot see a message argument at all.

The index also gained what the call sites actually carry: a `help` column (34
codes attach a suggestion) and, for the 41 codes that build their text into a
buffer, the name of that buffer (`_(built at run time: &inf.composed_buf[0])_`)
instead of a borrowed sentence. Those 41 codes are the worklist for the
alpha.3 message-quality pass.

`tests/tools/test_error_index.py` (run by `make test-codes`) feeds the extractor
synthetic call sites — a composed message followed by a literal on the next
line, a message containing parentheses and commas, a generic `add(...)` whose
severity is an argument — so the defect above fails a test instead of silently
rewriting rows.

### Documentation links

`make test-docs` (`tools/doc_links.py`) resolves every relative link in the
tree's Markdown and fails on a dead one. Thirteen were dead: `README.md` pointed
at a `pfront/pear_ir/README.md` that does not exist, `docs/README.md` and
`AGENTS.md` at `docs/specs/AIR.md` and `docs/specs/AIR3.md`, the AIR 1.0 vision
doc at `docs/specs/AIR.md`, and `PRIDE_DIRECTION.md` at the seven
`pear_ir/air_*.c3` files and `tools/air/airtool.c3` that went with the AIR 3.1
backend. Those four now point at `AIR/specs/air.md` and its neighbours;
`PRIDE_DIRECTION.md` carries the repo's `> **Historical` banner instead, and the
gate reports which files it skipped for that reason, so a banner is a statement
rather than a hiding place. `AGENTS.md`'s opening line said AIR 3.1 was frozen
in both profiles; AIR 3.1 is retired under `legacy/` and AIR 4 is the only IR.

### The syntax book

`docs/pride/SYNTAX.md` says its §6 table is "the implementation's table,
`infix_prec`", which was a claim nobody checked. `make test-syntax-doc`
(`tests/pfront/test_syntax_doc.py`) now reads the parser's precedence table, the
printer's precedence table, the printer's operator spellings, the lexer's
keyword table and the parser's prefix set out of the sources, and fails on any
disagreement with the doc. Seven claims had drifted: §6 was missing `≤` and `≥`,
the prefix list was missing `¬` and `&mut`, "113 keywords" counted three
literal words as keywords, §1.6 listed six of the lexer's nine escapes
(`\'` and `\u{HHHH}` were undocumented), §2.1 said "there is no separate
`char` type" while the front end resolves `char` to a 32-bit unsigned value and
also resolves `unit`, `never`, `i128` and `u128`, `quote` and `with` were
listed as never parsing when both have `parse_*` cases, and the lexer's
diagnostic name for `TOKEN_NEGATION`
was `~not` where the surface spelling is `¬`; that one grew into a fifteenth:
`token_type_name` named fifteen unicode tokens with prose instead of the
character that lexes (`&cap;`, `&cup;`, `_|_`, `in-set`, `forall`, `exists`,
`empty`, `sigma`, `phi`, and `>=`/`<=`/`!=` for `≥`/`≤`/`≠`), so every
diagnostic that named one showed text the user cannot type. All fifteen now
answer their surface character, held by the same gate against the lexer's own
`unicode_operator_at` table. This is the alpha.3 doc item, landing as a gate
because proofreading is what let it drift.

### Docs

- `docs/dev/ALPHA_ROADMAP.md` records the plan and its measured state.
- `docs/dev/WHERE_PRIDE_IS.md` and `docs/ROADMAP.md` carry historical banners;
  they described the tree as it was before alpha.1.

## 0.0.1-alpha.1 — first front-end alpha

The first tag that is a *release* rather than a night's build. What it is: a
front end that takes `.pie` source to verified AIR 4, a middle end that lowers
and optimizes it, and an interpreter that evaluates a value from the result. It
is not a native compiler — there is no backend in this tree yet, and nothing
here pretends otherwise.

### Runs

- `pride-run FILE.pie FN [LO HI]` walks the whole pipeline in one command:
  `pfrontc` → `air4 lower` → `aireval`. The value comes from the AIR 4
  interpreter.
- `aireval` now ships in the release archive (it did not before), so the
  downloaded tarball can compute something instead of only checking.

### Identity

- One version number, `VERSION`, printed by all five tools and gated by
  `make test-version`; `air4` and `aireval` are stamped from it at build time,
  so there is no second copy to drift.
- `air4 --version`, `aireval --version`, `pieparser --version` and
  `pride-run --version` exist now (`pfrontc --version` printed a description
  with no number).

### Packaging

- The release archive carries `aireval`, `pride-run`, `VERSION`, `LICENSE`,
  `README.md`, this changelog, `docs/pride/*.md` and `examples/*.pie` beside
  the three binaries it already had.
- The release workflow runs the full `make test` gate set (conformance,
  optimizer gate, formatter, grown corpus, tokei, ABI gate, vision, hardening)
  instead of five gates, and then unpacks its own archive and runs
  `pride-run` from inside it — a release that cannot compute a Fibonacci
  number fails before it is published.

### Compiler

- C17: reduction loops are split over two accumulators (dual-accumulate),
  halving the loop-carried recurrence. On by default under a size budget: the
  split may spend only rows the module's own passes saved, so no source
  outgrows its lowering; `split_growth` is the latency-bound profile that
  takes the size cost on purpose.
- C9: dense-match dispatch as a search; C16 rotated do-while loops.

### Known gaps in this alpha

- No native backend: `pride-run` evaluates, it does not execute `main`.
- The CI gate set is complete, but the source printer round-trips 95% of the
  corpus (35 files), and 71 of 261 stdlib modules emit warnings.
- `docs/dev/` still carries pre-alpha measurements; where a number there
  disagrees with a gate, the gate is right.
