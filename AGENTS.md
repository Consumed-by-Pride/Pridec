# AGENTS.md — read this first

**AIR 4 is the only IR.** Its grammar and the rules for changing it are in
[`AIR/specs/air.md`](AIR/specs/air.md), with `lowering.md`, `optimization.md` and
`text.md` beside it; the AIR 3.1 pipeline and its fixtures are retired under
`legacy/`. Read the contract before changing AIR, then run
`make test-pfront-air4` (and the 497-source coverage bar,
`make test-pfront-air4-coverage`). Keep improving lowering within that grammar.

You are working on **Pridec**, the Pride compiler. Before you touch anything, read
[`VISION.md`](VISION.md). It contains the owner's own definition of the goal, and
it is short.

The goal, verbatim:

> **"The genuinely most complex language of all time which works better than any
> other language if you could use it"**

---

## The four things that will save you a week each

1. **The front end is not broken.** 117k lines, gated, multi-file, effect-typed.
   111/111 corpus programs emit verified AIR; 260/261 stdlib modules compile
   clean. Do not "clean it up". Do not rewrite a module because it looks old.

2. **Nothing runs, and that is the whole problem.** There is no backend and no
   runtime (see `docs/dev/WHERE_PRIDE_IS.md`, measured). Every gate stops at "the
   AIR is valid". This is why progress feels invisible — to the owner and to you.
   Any work that gets a program to print a number is worth more than any work
   that adds a theory.

3. **Line count is not progress.** A previous directive ("push the type layer to
   +thousands of lines") produced real work, but the repo rule stands: *no
   padding, no stubs*. A committed line needs a gate, a number, or a caller.
   Prefer a 300-line module with a fixture that fails without it over 3,000 lines
   with comments that assert a fix.

4. **Never let a document speak for the compiler.** The two worst traps in this
   repo's history were (a) a test whose PASS text claimed more than the numbers
   next to it, and (b) a comment asserting a fix that was never made. If you
   write "now handles X", there must be a command in the same commit that shows
   it. `git log` is full of removals of exactly this slop (`docs: delete 55 slop
   files; make every surviving pointer true`). Do not add more.

## Build and gate (this sandbox)

There is no network to `release-assets.githubusercontent.com`, so the download
branch of `make c3c` dies with a TLS error. The *tarball* branch does work:
put the 0.8.7 bootstrap at `google_drive/c3-binaries.tar.gz` (it comes from the
owner's Google Drive, file id `1gwbUXPW2Ez58SGp2HST3z9hcIhUkdPeW`, and that
directory is gitignored). That file is the v0.8.7 `c3-linux.tar.gz` release
asset, **49,083,643 bytes** — exactly the size `curl` reports for it — and
`make c3c` refuses anything under 1 MB instead of failing inside `tar`, which
is what a blocked download leaves behind. Then:

```bash
make c3c        # installs ~/.cache/c3tool/c3c087 + ~/c3lib087 from the tarball, no network
make            # ./pfrontc
make air4-checker   # ./AIR/build/air4 — test-grown and test-opt-gate need it
make test
bash tests/pfront/roundtrip.sh
bash tests/pfront/hardening.sh
```

Measured 2026-12-25 from a clean checkout: `make test` **rc=0**; pfront
**260/0**, conformance **262/0** (29 advisory skips), fmt **652/0**, stdlib
self-clean **261/261**, abi-gate PASS, opt-gate PASS; roundtrip **761 pass /
35 fail** (floor 709), hardening **3/0**. `tests/pfront/audit.sh` now lives at
`legacy/tests/pfront/audit.sh` (retired with the AIR 3.1 path). Treat those as
the minimum, never lower a floor to make a gate green.

Two gates need no toolchain, so they run even here and in a fresh clone:
`make test-syntax-doc` (the syntax book against the front end's own tables) and
`make test-exec-table` (`tests/exec/values.tsv` against the corpus' declared
signatures). The AIR suite builds with `g++` alone: `make -C AIR build/aireval`
then `make -C AIR test` is green in this sandbox (measured 2026-12-25: every
step PASS, including the `aireval` sweep/`--at` contract).

`gcc 12`, `ld`, and `python3` **are** available in this sandbox. `clang` and LLVM
are **not**. That matters: a C backend is buildable and testable here today; an
LLVM backend is not.

## Where the gap is

| layer | state |
|---|---|
| front end, type layer, 46k lines of theory | works, gated |
| AIR 3.1 low emission + verify | works, gated (111/111) |
| AIR optimiser | **543 lines, 2 passes** (`nop`, `fold`) |
| AIR → executable | **absent** |
| runtime / libc | **absent** |
| stdlib (33k lines) | parses, has never executed |

The single highest-value task in the repository is **AIR → C11 → gcc**, about
2,000 mechanical lines, because it converts every existing green gate into
something a human can watch run. `pfront_main.c3:58` still documents `--emit-c`
and `tools/air/airc.c3` still imports the deleted `air_c` module: the callers
survive, the implementation does not.

## Conventions that are actually enforced

- Every diagnostic code is stable and part of the contract. `36xx` type errors,
  `37xx` obligations, `40xx` symbolic execution, `41xx` ownership, `42xx`
  strata/μ-types. Do not renumber.
- A finding is promoted to an error only if it is a **proof** about the executed
  program (`theory_gate.c3`). Certificates and possibilities stay warnings.
  `errors` in the summary must always equal the number of `error[` lines.
- `static` locals are illegal in C3. `str.replace` on indented C3 silently
  no-ops — verify every scripted edit with `grep -n` afterwards.
- Write commit messages to a file and use `git commit -F`. Backticks in `-m` are
  eaten by the shell.
