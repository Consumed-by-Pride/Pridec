# Pride source, counted by Pride

Every number below was produced by `tokei`, the multi-module Pride workload in
`examples/tokei/` — compiled by this repository's own C backend. The provenance
matters: `main.pie` → AIR 3.0 low (1.8 MB) → `main.c` (852 KB) → `gcc -O1` →
a binary that walks a directory and classifies each line.

    $ bash scripts/pfrontc-build.sh          # c3c 0.8.6
    $ ./pfrontc examples/tokei/main.pie -I examples -I stdlib --emit-c
    $ gcc -std=c11 -O2 -w examples/tokei/main.c -o tokei
    $ ./tokei .

## Totals

| Language | Files | Lines | Code | Comments | Blanks | Bytes | TODO |
|---|---:|---:|---:|---:|---:|---:|---:|
| **Pride** (`.pie`) | 1,182 | 76,304 | 63,795 | 4,975 | 7,534 | 2,518,317 | 5 |

Pride is the largest language in the repository by line count. For scale, the
same run counted:

| Language | Files | Lines |
|---|---:|---:|
| Pride | 1,182 | 76,304 |
| C (generated + vendored) | 29 | 52,743 |
| Markdown | 102 | 22,936 |
| Shell | 50 | 7,473 |
| Python | 36 | 5,592 |

## Where the Pride is

| Directory | Files | Lines | Code | Comments | Blanks | TODO |
|---|---:|---:|---:|---:|---:|---:|
| `stdlib/` | 260 | 33,224 | 26,544 | 2,254 | 4,426 | 3 |
| `tests/` | 573 | 28,368 | 25,469 | 1,457 | 1,442 | 0 |
| `examples/` | 47 | 7,875 | 6,650 | 322 | 903 | 2 |
| `docs/` | 16 | 284 | 246 | 24 | 14 | 0 |
| `pfront/`, `tools/` | 131 `.c3` | 104,769 | — | — | — | — |

The compiler itself is written in **C3**, so tokei does not count it as Pride
(`.c3` is not in its 189-extension table) — that last row is `find | wc -l`,
not tokei. Pride proper is the 1,182 `.pie` files; 28,368 lines of it are
tests and 33,224 are the standard library.

## The count checks out

tokei counts a file's final newline-terminated line; `wc -l` counts newlines.
The difference is bounded by the file count, per directory:

| Directory | tokei | `cat \| wc -l` | Δ |
|---|---:|---:|---:|
| `stdlib/` | 33,224 | 33,192 | 32 |
| `tests/` | 28,368 | 28,366 | 2 |
| `examples/` | 7,875 | 7,874 | 1 |
| `docs/` | 284 | 284 | 0 |

Whole repository: tokei 76,304, `find … -exec cat | wc -l` 76,269, Δ 35 over
1,182 files.

## What this run also proves

Getting a number out of tokei required the C backend to work end to end, and
each stage was checked rather than assumed:

* `pfrontc --emit-c` writes AIR 3.0 low, reads it back through `air_read`, and
  hands it to `air_c` — the same contract the standalone `airc` obeys, so a
  program that compiles here also compiles from the `.air` alone.
* gcc accepts the 852 KB translation unit with **0 errors**.
* The binary executes and produces the table above.

Two defects were found this way and fixed in `air_c`, not worked around:

* `gep[array#128(i64)](base, 0, i)` indexed the *pointer* (`(base+0)[i]`,
  stepping 128 elements per increment) instead of the array
  (`(*(base+0))[i]`). ASan reported it as a stack-buffer-overflow in
  `totals_new`; every loop in the program was writing past its object.
* arrays and tuples: C has no aggregate assignment, tuple types synthesized by
  `air_low` were never defined, and declarators were written in Pride order
  (`T[N] x`) rather than C's (`T x[N]`).

Reproduce with `bash scripts/pfrontc-build.sh` then the four commands at the top.
(No `-o`: the emitter writes `examples/tokei/main.c`, which is gitignored along
with `*.low.air`. The build is 3.1 s and needs `-msse4.1` for
`runtime/compiler_rt.c`.)

## Executed coverage after this round

`bash scripts/exec-c-check.sh` compiles every `tests/exec/*.pie` and
`tests/bounty/b*.pie` through `--emit-c`, links `runtime/compiler_rt.c` and
`runtime/compiler_rt_arch.c`, runs the binary and checks the test's own
`-- EXPECT:` / `-- EXIT:` / `-- BOUNTY:` header:

| | before | after |
|---|---:|---:|
| pass | 72 | **78** |
| fail | 9 | **3** |

The last three are `b09_cmp`, `b17_call_cond`, `b18_chain_eq`, and they never
reach the C emitter: `air_low` refuses them upstream (`bool given, i64 wanted`;
`if condition is not a bool`; `operands have different types: bool vs i64`).
That is one `air_low` defect, not a C-target one.

The round's real defect was aggregate parts of array type. C decays an array to
a pointer inside an initializer, so `(Grid){.cells = arr}` stored a *pointer*
where the elements belonged and every struct-with-array-field program printed
garbage -- five tests plus the 46th were wrong for that reason alone. AIR means
a byte copy and a compound literal has nowhere to put a statement, so `air_c`
now emits a static builder per shape that takes the parts as arguments and
`memcpy`s the array ones. Nested array aggregates need an out-parameter (C
cannot return an array), so their builder fills a slot and returns it, and the
value is the dereference of that pointer -- a comma expression and a call are
both unaddressable, and callers take the producer's address.

---

# `pfront/` — the compiler itself

Measured separately because it is **C3, not Pride**: 129 `.c3` files, and `.c3`
is not in tokei's 189-extension table, so tokei reports only the Markdown files
under that directory. These are the counts a classifier over `//` and `/* */`
gives; `wc -l` agrees to within the final-line convention. Refreshed
2026-11-27, after the theory layer was folded into the core sources.

| | Files | Lines | Code | Comments | Blanks |
|---|---:|---:|---:|---:|---:|
| `pfront/` total | 129 | 104,486 | 85,169 | 13,437 | 5,880 |

| Directory | Files | Code | Comments | Blanks | Total |
|---|---:|---:|---:|---:|---:|
| `pfront/` (front end + theory layer, flat) | 108 | 65,054 | 10,530 | 5,237 | 80,821 |
| `pfront/pear_ir/` (AIR) | 21 | 20,115 | 2,907 | 643 | 23,665 |

The theory layer is no longer a subfolder: the former `pfront/theory/`
subfolders (types, meta, effects, rewrite, lower, analysis — 47 files,
44,051 lines at the last count) are `pfront/theory_*.c3` core sources now.
The thematic module map lives in `pfront/README.md`; the pipeline is wired in
`pfront/theory_check.c3` and constructed per file by
`pfront_main.c3:compile_one()` like any other front-end stage.

13% of it is commentary, which is the number that matters for a compiler that
has to be read before it can be changed.

## Largest single files, by code (not by raw lines)

| File | Code | Comments |
|---|---:|---:|
| `pear_ir/air_low.c3` | 5,475 | 345 |
| `pfront_parse.c3` | 4,201 | 1,491 |
| `pear_ir/air_lower.c3` | 3,528 | 1,154 |
| `pfront_resolve.c3` | 1,918 | 418 |
| `pfront_lex.c3` | 1,890 | 190 |
| `theory/effects/theory_cps.c3` | 1,651 | 147 |
| `pear_ir/air_c.c3` | 1,602 | 291 |

`air_low.c3` is the outlier: 5,475 code lines against 345 of commentary. It is
also where 14 of the compiler's 103 refusal sites live.

## Where "better" has room

The 103 sites that refuse (`not implemented`, `not yet`, `unsupported`,
`refus(e|ing)`) are the ceiling on what the compiler accepts:

| File | Refusal sites |
|---|---:|
| `pear_ir/air_lower.c3` | 22 |
| `pear_ir/air_low.c3` | 14 |
| `pear_ir/air_c.c3` | 10 |
| `theory/meta/theory_nbe.c3` | 9 |
| `pfront_main.c3` | 8 |

Measured against `tests/exec` (48 programs, compile to C, gcc, run): **41 now
compile**, up from 32 before this round. The 5 that `air_c` refuses and the 2
that fail to link are named in the commit; the 2 link failures want runtime
support (`__pride_fiber_yield`, `__pride_local_get`) that the C prelude does
not have.
