# Delegate work package — Round 15: C-emitter round-out (work queue item 9)

You are working on **Pridec** — a Pride-language frontend campaign. Read this
whole file before touching anything. Your round runs **in parallel with
another agent** who is working rounds 14+ on the same repo. Every rule below
exists to keep the two work streams mergeable.

---

## 1. Repository & branch mechanics

- Repo: `Consumed-by-Pride/Pridec`, branch `arena/587b0851-pridec`.
- Fork this branch (it may already have moved past `057b833` — always build on
  the current `origin/arena/587b0851-pridec` HEAD, fetched fresh).
- Work on ONE branch in your fork (suggest: `arena/delegate-round15`).
- When done: push your branch to your fork and open a PR whose base is
  `arena/587b0851-pridec` in `Consumed-by-Pride/Pridec`. Title:
  `Round 15 (delegate): C-emitter round-out — <one-line summary>`.
- The other agent merges it. **Never force-push the base branch, never commit
  to `arena/587b0851-pridec` directly.**
- Commit message convention: first line `Round 15: <summary>`, body bullets
  per deliverable. Commit + push promptly when gates are green.

## 2. Scope — the merge contract

You OWN exactly these files:

- `pfront/pear_ir/air_c.c3` (the C emitter)
- `pfront/pear_ir/air_c3.c3` (the C3 emitter — mirror anything you do there
  ONLY if it is mechanical; otherwise skip it and say so in the ledger row)
- NEW test files (paths given below)
- `docs/design/FRONTEND_150K.md` — ONE appended ledger row (see §8)
- `tests/baselines.tsv` — ONLY if your work raises a pass count (see §6)

You MUST NOT touch: `pfront/pfront_lex.c3`, `pfront/pfront_parse.c3`,
`pfront/pfront_core.c3`, `pfront/pfront_check.c3`, `pfront/pfront_fmt.c3`,
any `pfront/theory_*.c3`, `pfront/pfront_main.c3`,
`pfront/pear_ir/air_low.c3`, `pfront/pear_ir/air_lower.c3`, `Makefile`,
`tests/pfront/run.sh`, or any existing test file. The other agent owns all of
those this session. If you believe one of them must change to do your work,
STOP and record the need in the ledger row instead of editing it.

## 3. Task — work queue item 9, "Round out the C emitter"

The C emitter (`air_c.c3`) turns the AIR 3.0 LOW profile into C. Your job is
to close its remaining conveniences. **Probe first, implement only what you
can prove is broken or refused — never ship a speculative rewrite.** Three
probes, then deliver what fails:

1. **Nested aggregate initializers.** Probe: a struct literal containing a
   struct literal containing an array literal (and the array-literal-inside-
   record direction), emitted through `--emit-c`, compiled with
   `gcc -O2 -msse4.1 -fno-strict-aliasing -w` (plus `-fPIC -pthread` if the
   runtime is linked) and executed. If nesting fails, is refused, or misfires,
   implement nested C99 initializers in `air_c.c3`'s aggregate path (look at
   the `APRD_TUPLE / APRD_RECORD / APRD_ARRAY` handling around the
   `aggregate` / init emission functions). Depth ≥ 3 must survive.
2. **`switch` on a string on the C line.** The LLVM line has a string-switch
   length jump table (air_low). Probe whether `match x | "a" -> … | "bb" -> …`
   over a `str`/`*u8` lowers through `--emit-c` and produces correct results.
   If air_c refuses or miscompiles, give air_c the same two-level dispatch
   (compare length, then bytes) or an honest refusal — your call, but it must
   never silently mis-compile.
3. **Structured loop emission in air_c.** Probe how `while`/`for`/`loop`
   bodies with `break`/`continue` render. If the current goto shape is correct
   leave it alone — this bullet is verify-and-document: record the finding in
   the ledger row. Only restructure if you find an actual wrong-answer case.

For every probe result (works / broken / refused), keep the probe file and
quote the exact failure text. **An honest refusal beats a broken emission; a
verified no-change finding is a valid deliverable.**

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
# c3c compiler + stdlib — google_drive connector, file
# c3-linux-static.tar.gz, id 1bQYniHyrAtdGHwslsOv4WcST7YAN4Qod,
# download_file(acknowledge_abuse=true) → lands in google_drive/ in the repo cwd.
mkdir -p ~/.cache/c3tool /tmp/c3x
tar -xzf google_drive/c3-linux-static.tar.gz -C /tmp/c3x
cp /tmp/c3x/c3/c3c ~/.cache/c3tool/c3c086 && chmod +x ~/.cache/c3tool/c3c086
rm -rf ~/c3lib086 && cp -r /tmp/c3x/c3/lib ~/c3lib086
# LLVM 23 for the ll-exe driver:
cd ~/.cache/llvm23 2>/dev/null || { mkdir -p ~/.cache/llvm23 && cd ~/.cache/llvm23; }
npm i --no-audit --no-fund llvm-runtime-clang-linux-x64@23.1.5 llvm-runtime-lld-linux-x64@23.1.5
ln -sf libLLVM.so.23.1 ~/.cache/llvm23/node_modules/llvm-runtime-clang-linux-x64/lib/libLLVM-23.so
# rebuild the two compilers:
cd /home/user/Pridec
export C3C=$HOME/.cache/c3tool/c3c086 C3C_LIB=$HOME/c3lib086
export LD_LIBRARY_PATH=$HOME/.cache/llvm23/node_modules/llvm-runtime-clang-linux-x64/lib:/usr/lib/x86_64-linux-gnu
make pfrontc && make airtool
mkdir -p tmp/tv
gcc -O2 -pthread -msse4.1 -fPIC -fno-strict-aliasing -w -c runtime/compiler_rt.c -o tmp/tv/rt_a.o
gcc -O2 -pthread -msse4.1 -fPIC -w -c runtime/compiler_rt_arch.c -o tmp/tv/rt_b.o
```

Build a source change without Makefile targets:
`~/.cache/c3tool/c3c086 compile --max-stack-object-size 262144 --stdlib ~/c3lib086 pfront/*.c3 pfront/pear_ir/*.c3 -o pfrontc`
— NEVER pipe the compile through `head`; grep errors instead
(`2>&1 | grep "error:"`). `make test` needs the three exports above.

## 5. Verification battery (all must be green before you commit)

```bash
# C differential over tests/exec (ASan+UBSan; your pins land here):
bash tests/air3/c/cdiff.sh ./pfrontc          # want WRONG=0 BUILD=0, PASS >= current
# pfront regression battery:
export C3C=... C3C_LIB=... LD_LIBRARY_PATH=...   # (§4 exports)
make test > tmp/mt.log 2>&1; echo rc=$?        # MUST be rc=0
grep -E "pfront:|hardening|differential" tmp/mt.log
```

Corpus sweep (crash check; current baseline round 13: 1291 sources →
rc0=736 / rc1=279 / rc2-3=276 / **crashes=0** — a crash regression blocks the
PR):

```bash
find . -path ./.git -prune -o -path ./tmp -prune -o -name "*.pie" -print | sort > tmp/tv/sweep.lst
rc0=0; rc1=0; rc2=0; crashes=0
while IFS= read -r f; do
  timeout 20 ./pfrontc "$f" --emit-c >/dev/null 2>&1; rc=$?
  case $rc in 0) rc0=$((rc0+1));; 1) rc1=$((rc1+1));; 2|3) rc2=$((rc2+1));;
              *) crashes=$((crashes+1)); echo "RC$rc $f";; esac
done < tmp/tv/sweep.lst
echo "rc0=$rc0 rc1=$rc1 rc2-3=$rc2 crashes=$crashes"
# sweep writes .c files next to tracked .pie sources — clean up EVERY time:
git diff --name-only | grep '\.c$' | xargs -r git checkout --
git ls-files --others --exclude-standard | grep '\.c$' | xargs -r rm
```

Test pin conventions:
- exec-corpus pins: `tests/exec/NN_name.pie` with headers
  `-- EXPECT: line1\nline2\n` (printf `%b` expands `\n`; the final line ends
  with a newline) and `-- EXIT: <code>` (**exit codes wrap at 256 — keep
  expectations ≤ 255**; 284 came out as 28 once). cdiff runs the corpus
  binary under ASan; leaks must not appear (it sets detect_leaks=0, but don't
  leak gratuitously).
- Use the existing `print_i64_nl` helper (copy it from
  `tests/exec/38_array_lit_ptr.pie`) for output, `syscall(231, 0)` for exit 0.
- No `make test` need for probes; the battery at the end covers all.

## 6. Baselines & ledger (append-only discipline)

- `tests/baselines.tsv`: the `pfront` row (suite `pfront`) locks the run.sh
  pass count (currently 186/0). Raise it ONLY if your changes genuinely
  improve a count, and never lower one. If you don't touch run.sh-measured
  behavior, leave the file alone.
- `docs/design/FRONTEND_150K.md` ledger: the round table is newest-first.
  Find the line `| Frontend bug hunt, round 13` and insert your row
  IMMEDIATELY ABOVE it — one single table row, same column layout
  `| Round 15 (delegate): <long, dense, evidence-carrying summary> | <LoC> | this commit |`.
  LoC metric: `wc -l pfront/*.c3 pfront/pear_ir/*.c3 | tail -1` (round 13 =
  113,272). Quote real numbers (probe failures, cdiff deltas, sweep counts)
  in the row — the owner audits rows against reality.
- If your probes conclude "already works", the ledger row documents that with
  the evidence, item 9's queue text in the same file gets the same
  strikethrough/DELIVERED treatment previous entries got, and you still ship
  whatever pin you wrote (a pin that locks in verified behavior is always
  welcome).

## 7. Known hazards (all learned the hard way — trust this list)

- `python3 - <<'PYEOF'` file-edit blocks: assert every anchor's match count
  is exactly 1 before replacing; a failed heredoc must abort the whole bash
  block (check `echo $?` / `&&`-chain carefully).
- Never chain `make test` (or any long gate) with `&&` after anything that can
  fail-and-still-print-success; run it alone and echo `$?`.
- pfrontc exits 1 on warnings-only — `--emit-c` rc1 is normal for many corpus
  files; rc ≥ 2 is a refusal, and every refusal must carry a real diagnostic.
- Run.sh arg1 is the airtool binary; `--lint` turns on advisories and never
  invokes air_c; `--no-opt`/`-O0` disables the optimizer.
- ll-exe (scripts/ll-exe.py) needs `libLLVM-23.so` (the symlink in §4) and the
  two runtime objects: `python3 scripts/ll-exe.py X.ll -o X.exe --link
  tmp/tv/rt_a.o --link tmp/tv/rt_b.o --link -pthread --link -lm`. You will
  rarely need it (you're on the C line) but it's the cross-check when a C
  result surprises you.
- The formatter gate (`tests/fmt/run.sh`, run inside `make test`) requires
  every parseable node to survive `--fmt` idempotently — you don't own the
  formatter, so don't add new node kinds; if your emitter work needs a node
  kind that exists, fine; if it would need a NEW one, stop (§2).
- Stale binaries: after any .c3 edit, rebuild pfrontc before every gate run.
- Sandbox recycles wipe untracked files (tmp/, toolchain, probes NOT copied
  into tests/) — keep probe files you care about under `tests/` or re-create
  them; re-run §4 at every session start.

## 8. What done looks like

- All three probes executed with recorded outcomes; every broken/refused
  probe either fixed in `air_c.c3` or documented as an honest refusal.
- At least one exec-corpus pin added per delivered fix (or per verified
  no-change finding), all passing under ASan with `WRONG=0`.
- `make test` rc=0; sweep crashes=0; pfront baseline not lowered.
- Ledger row inserted (§6) with real numbers; commit pushed to your fork;
  PR opened against `arena/587b0851-pridec`.
- Total expectation: roughly 300–800 new lines (emitter + pins). Do not pad:
  the owner's metric is "more lines = more cases handled, matured", and the
  reality audit shamed stub work once already.
