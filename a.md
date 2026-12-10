# Delegate work package — Round 16: method-call lowering (frontend feature)

You are working on **Pridec** — a Pride-language frontend campaign. Read this
whole file before touching anything. Your round runs **in parallel with
another agent** who works the harness/campaign side of the same repo. Every
rule below exists to keep the two work streams mergeable.

---

## 1. Repository & branch mechanics

- Repo: `Consumed-by-Pride/Pridec`, branch `arena/587b0851-pridec`.
- Fork this branch (it may have moved past the commit you saw earlier — always
  build on the current `origin/arena/587b0851-pridec` HEAD, fetched fresh).
- Work on ONE branch in your fork (suggest: `arena/delegate-round16`).
- When done: push your branch to your fork and open a PR whose base is
  `arena/587b0851-pridec` in `Consumed-by-Pride/Pridec`. Title:
  `Round 16 (delegate): method-call lowering — <one-line summary>`.
- The other agent merges it. **Never force-push the base branch, never commit
  to `arena/587b0851-pridec` directly.**
- Commit message convention: first line `Round 16: <summary>`, body bullets
  per deliverable. Commit + push promptly when gates are green.

## 2. Scope — the merge contract

**The campaign boundary is the `.air` emission**: the compiler is `pfrontc`
(source → checked AIR → low AIR `.low.air`), verified by `tmp/airtool`
(verify-low / verify / lint, `pfront/pear_ir/air_vlow.c3`). Everything BELOW
the boundary (C/C3/LLVM translators, executors, `runtime/`) was deleted in
round 15 and is rebuilt LATER — do not rebuild any of it, do not reference it.

You OWN the frontend files needed for the feature:

- `pfront/pear_ir/air_low.c3` (the low-AIR producer — the fix lives here)
- `pfront/pfront_check.c3` / resolver files **only if** the probe proves the
  resolver is at fault (probe first; say so explicitly in the ledger row)
- NEW test files (paths given below)
- `docs/design/FRONTEND_150K.md` — ONE appended ledger row (see §6)

You MUST NOT touch: `pfront/pear_ir/air_vlow.c3` and `pfront/pear_ir/air_verify.c3`
(the verifier is the CONTRACT you code against — if your emission fails verify,
your emission is wrong, not the verifier), `pfront/pear_ir/air_lower.c3`
(high-profile), `pfront/pfront_lex.c3`, `pfront/pfront_parse.c3`,
`pfront/pfront_fmt.c3`, `pfront/pfront_main.c3`, `tools/air/*`, `Makefile`,
`tests/exec/*` existing files (you ADD new ones), `tests/air3/*`, `tests/grown/*`
existing files, any `docs/` file other than the ledger row. The other agent owns
all of those this session. If you believe one of them must change to do your
work, STOP and record the need in the ledger row instead of editing it.

## 3. Task — implement method-call lowering (`air_low.c3`)

Confirmed bug repro (kept as a pinned hunt case):
`tests/grown/hunt/B01_method_call.pie` — `recv.method(args)` today dies with
`air-low: error: not lowered yet (method call): method`. Plain functions and
UFCS (`method(recv)` / `fn f : Sq -> …` called as `f(q)`) WORK and pass; only
the method-call SYNTAX is unimplemented. The same refusal blocks corpus cases
28_fn_struct_field and 30_interface_impl (see the repro header).

**Probe first, implement only what you can prove is refused — never ship a
speculative rewrite.** Three probes, then deliver what fails:

1. **`recv.method(args)` on a nominal struct.** Probe: `let q : Sq = …;
   q.area()` where `fn area : Sq -> i64`. If the resolver already desugars the
   name to a resolved plain call, the fix is in `air_low.c3`'s method-call case
   (grep `not lowered yet (method call)`): lower it as the plain call `area(q)`
   plus the argument list. If the resolver does NOT resolve it, record exactly
   what the resolver produces (dump the node kind + fields) and decide: the
   minimal desugar inside air_low, or a resolver fix (say which in the ledger).
2. **`Type.method(inst)` associated form.** Probe `Sq.area(q)` — the same
   lowering through the type-qualified spelling. Also probe zero-arg methods
   and methods whose receiver is an expression (`build().area()` — evaluate
   the receiver ONCE, into a temporary slot).
3. **Interaction with what already works.** Probe a method call on a §11.9
   structural (open-record `{ x : i64, .. }`) parameter and on a `dyn`
   interface value — expect honest refusals today; implement ONLY the nominal
   case, and make the structural/`dyn` cases refuse with a clear "not lowered
   yet (method call on <shape>)" diagnostic. Never silently mis-lower.

For every probe (works / broken / refused) keep the probe file under
`tests/grown/regress/` (naming: `m<NN>_<what>.pie`, header `-- EXIT: <code>`,
the program's main returns 0 exactly when the pinned behaviour held) and quote
the exact refusal text. **An honest refusal beats a broken emission; a verified
no-change finding is a valid deliverable.**

**What the verifier demands of your emission** (it will check; do not fight it):
every `let`, parameter and block parameter has a concrete low type; jump
arguments match their block parameters; `ret` in a unit function may carry any
value (it is evaluated and dropped); equality on records is value equality; a
`coerce` between nominal records is legal only when the target's fields are a
leading prefix of the source's (§11.9). Run `tmp/airtool verify-low` on every
emission you produce during probing — see §5.

## 4. Environment restore (the sandbox resets — do this first, every session)

The git repo may be at a base commit with your files snapshot-preserved on top
as uncommitted changes. ALWAYS start with:

```bash
cd /home/user/Pridec
git fetch origin arena/587b0851-pridec && git reset --hard origin/arena/587b0851-pridec
git log --oneline -2 && git status --porcelain | wc -l   # must print a clean tree
```

Toolchain (untracked, wiped on every reset):

```bash
# c3c compiler + stdlib — google_drive connector, file c3-linux-static.tar.gz,
# id 1bQYniHyrAtdGHwslsOv4WcST7YAN4Qod, download_file(acknowledge_abuse=true)
# → lands in google_drive/ in the repo cwd.
mkdir -p ~/.cache/c3tool /tmp/c3x
tar -xzf google_drive/c3-linux-static.tar.gz -C /tmp/c3x
cp /tmp/c3x/c3/c3c ~/.cache/c3tool/c3c086 && chmod +x ~/.cache/c3tool/c3c086
rm -rf ~/c3lib086 && cp -r /tmp/c3x/c3/lib ~/c3lib086
# rebuild the two compilers (NO LLVM is needed any more — the boundary is .air):
cd /home/user/Pridec
export C3C=$HOME/.cache/c3tool/c3c086 C3C_LIB=$HOME/c3lib086
make pfrontc && make airtool
```

Build a source change without Makefile targets:
`~/.cache/c3tool/c3c086 compile --max-stack-object-size 262144 --stdlib ~/c3lib086 pfront/*.c3 pfront/pear_ir/*.c3 -o pfrontc`
— NEVER pipe the compile through `head`; grep errors instead
(`2>&1 | grep "error:"`). `make test` needs the C3C/C3C_LIB exports above.

## 5. Verification battery (all must be green before you commit)

```bash
export C3C=$HOME/.cache/c3tool/c3c086 C3C_LIB=$HOME/c3lib086
make test > tmp/mt.log 2>&1; echo rc=$?        # MUST be rc=0 (runs every suite)
# the AIR-side batteries, individually readable:
bash tests/air3/low_corpus.sh                  # PASS=107 FRONT=0 NOLOWER=0 VERIFY=0 CRASH=0
bash tests/air3/gate.sh                        # "air3 lowering gate: PASS"
bash tests/grown/regress/run.sh                # pass=55, nothing else
bash tests/grown/hunt/run.sh                   # your B01 row flips FRONT → EMITTED
bash tests/modules/run.sh                      # pass=4
# census sweep (no NEW VERIFY rows; the 8 KNOWN rifts are baked into the script):
bash scripts/sweep-air.sh                      # unrecognised VERIFY rows: 0
```

Your new pins: `tests/grown/regress/mNN_*.pie` files are picked up by
`tests/grown/regress/run.sh` automatically (every case must EMIT+VERIFY; its
`-- EXIT:` header is recorded for the rebuilt backend but not executed). The
floor counts above (55, 107, 4) must only ever go UP.

## 6. Baselines & ledger (append-only discipline)

- `tests/baselines.tsv`: the `pfront` row locks the run.sh pass count
  (currently 186/0). Raise it ONLY if your changes genuinely improve a count,
  and never lower one. If you don't touch run.sh-measured behavior, leave the
  file alone.
- `docs/design/FRONTEND_150K.md` ledger: the round table is newest-first.
  Find the line for `Round 15` (boundary deletion) and insert your row
  IMMEDIATELY ABOVE it — one single table row, same column layout
  `| Round 16 (delegate): <long, dense, evidence-carrying summary> | <LoC> | this commit |`.
  LoC metric: `wc -l pfront/*.c3 pfront/pear_ir/*.c3 | tail -1` (round 15 =
  113,000-ish; quote your real number). Quote real numbers (exact refusal
  texts, corpus case names flipped, battery counts) in the row — the owner
  audits rows against reality.
- If your probes conclude "already works", the ledger row documents that with
  the evidence, the method-call queue text in the same file gets the
  strikethrough/DELIVERED treatment previous entries got, and you still ship
  whatever pin you wrote (a pin that locks in verified behavior is always
  welcome).

## 7. Known hazards (all learned the hard way — trust this list)

- `python3 - <<'PYEOF'` file-edit blocks: assert every anchor's match count
  is exactly 1 before replacing; a failed heredoc must abort the whole bash
  block (check `echo $?` / `&&`-chain carefully).
- Never chain `make test` (or any long gate) with `&&` after anything that can
  fail-and-still-print-success; run it alone and echo `$?`.
- `pfrontc --emit-air-low` exits 0 with `function(s) lowered` on success, 2 on
  a refusal (with a diagnostic) — **rc=2 is a normal refusal, NOT a crash**;
  anything ≥ 3 is a crash and must be zero.
- `PFRONT_LOW_OUT=path ./pfrontc F.pie --emit-air-low` writes the low `.air`
  to an exact path (default: next to the source, `.low.air`).
- The formatter gate (`tests/fmt/run.sh`, inside `make test`) requires every
  parseable node to survive `--fmt` idempotently — you don't own the
  formatter, so don't add new node kinds; if your work needs a node kind that
  exists, fine; if it would need a NEW one, stop (§2).
- New `Lexer` fields must be zeroed in `Lexer.init` (three rounds lost to
  this); string-interp chunks are verbatim slices — never strip quotes from
  them.
- C3 gotcha: `acc + total` is illegal on a pointer — write `&acc[total]`.
- Stale binaries: after any .c3 edit, rebuild pfrontc before every gate run.
- Sandbox recycles wipe untracked files (tmp/, toolchain, probes NOT copied
  into tests/) — keep probe files you care about under `tests/` or re-create
  them; re-run §4 at every session start.
- The conformance suite has PRE-EXISTING known-fails inside its ≤97 budget
  (diagnostic-text mismatches) — never chase those as regressions; `make test`
  rc=0 already accounts for them.

## 8. What done looks like

- All three probes executed with recorded outcomes; the nominal method call
  lowers (or every blocker documented with exact refusal text).
- `tests/grown/hunt/B01_method_call.pie` EMITTED (was FRONT) — or, if the
  resolver is the blocker and it is out of your hands, the ledger row says
  exactly where it stops.
- At least three new `mNN_*.pie` pins in `tests/grown/regress/`, all
  EMIT+VERIFY green.
- `make test` rc=0; sweep shows no unrecognised VERIFY rows and no crashes;
  the pfront baseline (186/0) is not lowered.
- Ledger row inserted (§6) with real numbers; commit pushed to your fork;
  PR opened against `arena/587b0851-pridec`.
- Total expectation: roughly 200–600 new lines (lowering + pins). Do not pad:
  the owner's metric is "more lines = more cases handled, matured", and the
  reality audit shamed stub work once already.
