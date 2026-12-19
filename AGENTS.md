# AGENTS.md — read this first

**AIR 3.1 syntax is frozen in both profiles.** Read [the compatibility rules](docs/specs/AIR.md#syntax-freeze-air-31)
before changing AIR. Run `make test-pfront-air4` (and the 497-source coverage
bar, `make test-pfront-air4-coverage`). Keep improving lowering within that grammar.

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

`make c3c` tries to fetch from GitHub and **fails here** (no network to
release-assets). Use the cached toolchain:

```bash
make pfrontc C3C=$HOME/.cache/c3tool/c3c086 C3C_LIB=$HOME/c3lib086
make test-pfront C3C=$HOME/.cache/c3tool/c3c086 C3C_LIB=$HOME/c3lib086
bash tests/pfront/roundtrip.sh
bash tests/pfront/hardening.sh
bash tests/pfront/audit.sh
```

Current floor: pfront **190/0**, stdlib self-clean **261/261**, roundtrip
**705 + 5 gate-refused / 32**, hardening 5/0, audit PASS. Treat those as the
minimum, never lower a floor to make a gate green.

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
