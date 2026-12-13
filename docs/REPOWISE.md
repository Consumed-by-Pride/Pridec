# Repowise on Pridec — what it produced, and where it lies

_Measured 2026-12-13 against `93f0234`. repowise 0.64.1, `--no-prose`
(no model, no API key, $0). Everything below is reproducible with the
commands in **Reproducing this**._

repowise is a codebase-intelligence index: dependency graph, git analytics,
health scores, dead-code detection, MCP tools. It is C-first and expects
tree-sitter grammars. **C3 has no grammar in repowise**, which is the single
fact that determines everything below.

## The one-line verdict

repowise's *file-level* output is usable if you know exactly which parts rest
on missing data. Its *symbol-level* output is not trustworthy on this repo.
Do not let it delete anything.

## What it sees

| Stage | Result |
|---|---:|
| Files scanned | 2,198 |
| Files included | 287 |
| Excluded as "unknown type" | 1,433 |
| Languages detected | c 170, markdown 45, shell 35, python 27, json 8 |
| Symbols extracted (from `.c3`) | 5,327 |
| Graph nodes / edges | 6,131 / 9,236 |
| **`.c3` files that parsed with an error** | **158 of 158** |
| **import edges between `.c3` files** | **39** |

The 158-for-158 parse-error rate is the whole story. `.c3` is parsed by
repowise's **C grammar**, so `module foo;`, `import bar;`, `fn void f(...)`,
`usz`, `AirDecl*` and method-call syntax `lr.decl_fn(n)` are all syntax
errors. repowise reports each file's `has_error = 1` and still emits a
partial symbol list, which is what makes the damage quiet rather than loud.

To get even this far, `.c3` has to be aliased onto the C spec — by default
repowise routes `.c3` to `unknown` and drops it (`skipped_unknown_language`).
The alias was applied to the installed package, not to this repo:

```python
# specs/c.py:  extensions=frozenset({".c", ".c3"})
```

## What is correct

**1. Function extraction and complexity ranking.** Spot-checked:
`decl_fn` really is at `air_lower.c3:4656`, and it is the biggest function in
the tree. The ranking is sound even though the counts are degraded by the
broken parse:

| File | max CCN (repowise) | nloc |
|---|---:|---:|
| `legacy/pride1/codegen.c3` | 1,949 | 7,860 |
| `legacy/pride1/ssi_ir.c3` | 383 | 5,453 |
| **`pfront/pfront_fmt.c3`** | **283** | 2,390 |
| `pfront/pear_ir/air_lower.c3` | 214 | 4,040 |
| `pfront/pear_ir/air_low.c3` | 201 | 6,720 |

**This is the one thing repowise found that `docs/CODEMAP.md` did not.**
`pfront_fmt.c3` is the third-most-complex file in the repository and the most
complex in `pfront/` by this measure — a 2,390-line formatter with a 283
cyclomatic maximum. Nothing in the existing map flags it.

**2. Git history.** Churn, hotspots, ownership and co-change come from git,
not the AST, so the missing parse edges do not touch them. `air_low.c3`
changed in 5 commits and is the top hotspot; that is consistent with
`git log`.

**3. It knows what it does not know.** Every finding carries a confidence and
`hint_source`; the report labels each claim `measured` or `inferred`. The
architecture view returned `"edges": []` rather than inventing community
links. That honesty is real — the problem is that the *confidence scale* is
calibrated for repositories where the parse succeeded.

## What is wrong, with numbers

**`unreachable_file` — 108 findings, 107 of them in `pfront/`, 64 provably
false.** The claim is "File has no importers (in_degree=0)". Checked against
a plain `import` scan of the tree:

| File | repowise | real importers |
|---|---|---|
| `pfront_cfg.c3` | unreachable | **39** |
| `pfront_constfold.c3` | unreachable | 2 |
| `pfront_fmt.c3` | unreachable | 1 |

64 of the 107 flagged files have real importers. The rest (`pfront_adce`,
`pfront_alias`, …) have none — they are registered in a dispatch table
rather than imported, so repowise is right that nothing imports them and
wrong that they are dead.

**Duplication percentages are inflated 5–9x.** repowise reports 31.2% for
`pfront_parse.c3`. Independent measurement: 0.5% of lines sit in repeated
12-line blocks, and 3.7% of 40-token windows repeat. The inflated figure is
a classic broken-parse artifact — with function boundaries misdetected, the
"previously seen chunk" heuristics fire on unrelated code.

**`unused_export` — 276 findings, and the mechanism was never exercised.**
The reason is always "has no importers", and with 39 import edges across 158
files that reason is vacuous. The 276 worth looking at are those with **zero
references anywhere in the tree**, which is a much weaker claim than
repowise makes.

**Health 3.7/10 ("At risk") is not a measurement of this codebase.** It is
the score you get when every file has a parse error and 22% of them look
unreachable. `nloc` is also undercounted because declarations the C grammar
rejects are dropped — `air_lower.c3` is 5,572 lines, repowise reports 4,040.

**`nloc` for `.c3` files is systematically low.** Do not use repowise's
`nloc` alongside the figures in `docs/CODEMAP.md`; use `wc -l`.

## The missing ingredient

Repowise needs a language spec, not a patch: a tree-sitter grammar for C3,
a `queries/c3.scm` capturing `module` / `import` / `fn` / `struct` / `enum` /
`def` / method declarations, and an import extractor for `import foo;`
(the generic extractor matches stems, which is close but not equivalent).
That is a real project — a new grammar, not a config change — and it is out
of scope for reading this codebase. Its value would be high: 158 files and
111k lines currently sit behind a parse that fails on line 1.

## Reproducing this

```bash
python3 -m venv /tmp/rwvenv && /tmp/rwvenv/bin/pip install repowise
# alias .c3 onto the C spec (edit specs/c.py: extensions={".c",".c3"})
/tmp/rwvenv/bin/repowise init --no-prose -y     # ~2 min, no key, no spend
/tmp/rwvenv/bin/repowise serve --no-ui          # API only (see note)
```

**The web dashboard cannot run in this sandbox.** `repowise serve` downloads a
~50 MB UI tarball from `release-assets.githubusercontent.com`, which redirects
outside the allowed host list, so it fails and falls back to the API server
(234 endpoints on :8911). The JSON endpoints work; the UI does not. Nothing
here depends on the UI except the screenshots nobody can take.

`.repowise/` is gitignored — 78 MB of caches, regenerable in ~2 minutes.
