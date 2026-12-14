# Agent 001 — `alloc` of a builtin scalar

Round 01 · unit A1 · lane A (type materialisation) · **may run in parallel with 002–005**

---

## Context

`pridec` is a compiler front end for a language called Pride. It parses, type-checks
and lowers source to a textual IR called **`.air`**. Nothing consumes `.air` yet —
that is deliberate. The owner's rule: *the emitter gets perfected before anything
reads it.*

Where you are working: `pfront/pear_ir/air_low.c3` — the *lowerer*. It walks the
annotated AST and emits AIR. When it cannot handle a construct it calls
`lw.unsup(node, "...")`, which prints `not lowered yet (...)`, counts an error, and
causes the whole file to produce **no `.air` at all**.

The emitter currently lowers 223 of 229 corpus programs. This unit is one of the six
refusals, and it is the cleanest one in the tree.

### The bug, exactly

```sh
$ cat /tmp/al.pie
fn make : () -> *i32 ! [Alloc]
  | () -> alloc i32

$ ./pfrontc /tmp/al.pie -I stdlib -I . --emit-air-low --plain
air-low: error: 2:11: in `make`: not lowered yet (alloc of this type): alloc
air-low: 2 error(s) in 1 function(s); no .air written
```

`alloc Cell` for a **struct** works fine. `alloc i32` for a **builtin scalar** does not.

### Root cause (I traced it; you should confirm it before editing)

`Low.alloc_elem` (`air_low.c3:2201–2213`) is what decides the element type of an
allocation. Its full logic:

```c3
Node* t = n.type_ann != null ? n.type_ann : (n.child_count > 0 ? n.children[0] : null);
if (t == null) { return null; }
if (t.kind == Nk.N_TY_ARRAY && t.child_count >= 2) { ... return lw.ty(t.children[0]); }
if (pfront_core::is_type(t.kind)) { return lw.ty(t); }
if (t.kind == Nk.N_EXPR_IDENT && t.resolved != null && t.resolved.kind == Nk.N_DECL_STRUCT)
    { return lw.struct_ty(t.resolved); }   // `alloc Grid`
return null;                                // <-- `alloc i32` lands here
```

`alloc i32` parses to `Nk.N_EXPR_ALLOC` whose single child is `ident 'i32' SYN`
(confirmed with `./pfrontc --emit-ast`). That is an `N_EXPR_IDENT` — not an
`N_TY_*` — and the final `if` only accepts an ident that resolves to a **struct**,
so a resolved **builtin scalar** falls through to `return null`.

The fix is the missing sibling of that last `if`: when the ident resolves to a
builtin scalar type, return it. `Low.ty` (`air_low.c3:492`) already handles scalar
names through `air_types::air_prim_ty`, so the cheapest correct route is to hand the
node to `lw.ty` and let one code path own type-naming — but **do not** blindly pass
every ident to `lw.ty`: `lw.ty` calls `lw.unsup("type")` on failure, so a wrong
guess converts one error into a different error. Check first, convert second.

## Your goal

`alloc` of a **builtin scalar** lowers to a correct AIR allocation, and the corpus
shows no regression.

### Paths you own

- `pfront/pear_ir/air_low.c3` — **only** the function `Low.alloc_elem`
  (lines 2201–2213). Adding one `if` before `return null;` is the expected shape of
  the change. If you believe you must touch `Low.ty` or `Low.alloc`, STOP and say so
  in the PR: those are owned by other agents this round and your PR will be rejected
  for scope.
- `tests/lowering/alloc_scalar.pie` — one new fixture, modelled on the `/tmp/al.pie`
  above, with a `main` so it is a real program.

### Acceptance

```sh
# 1. the refusal is gone
./pfrontc tests/lowering/alloc_scalar.pie -I stdlib -I . --emit-air-low --plain
# must print: air-low: N function(s) lowered -> ...   (and no "not lowered yet")

# 2. the AIR is structurally valid
./tmp/airtool verify-low tests/lowering/alloc_scalar.low.air
# must print 0 errors

# 3. no regression, in both directions
make test-pfront   # pass>=191 fail=0
bash tests/pfront/audit.sh                                              # "no file got worse"
```

Paste all three transcripts. Transcript 1 must show the **failure** on your base
commit first.

### Definition of done

- [ ] `./pfrontc` on the new fixture emits `.air` (no `not lowered yet (alloc ...)`)
- [ ] `./tmp/airtool verify-low` reports 0 errors on it
- [ ] the allocated size in the AIR is the **computed** size of the element
      (`sizeof_(el)` in `Low.alloc`), not a literal constant — say in the PR where
      the size comes from
- [ ] `make test-pfront` ≥ 191/0, `tests/pfront/audit.sh` says no file got worse
- [ ] no edit to any `*.tsv` (see below)

### Environment (do this first)

See **Getting the compiler** at the end of this file. One command, no network,
no build arguments.

### Do not

- **Do not edit any `.tsv`** — `tests/baselines.tsv`, `tests/pfront/LOWERING_BASELINE.tsv`,
  `tests/lowering/KNOWN.tsv`, `tests/air/VERIFY_KNOWN.tsv`,
  `conformance/KNOWN_FAILURES.tsv` are generated. Five agents regenerating them
  collide on every merge. If your fix legitimately changes one, say so in the PR body
  and leave the file alone.
- Do not make `alloc` of an unknown type emit a fixed 8 or 16 bytes. That passes
  `verify-low` and is wrong.
- Do not touch `Low.ty`, `Low.alloc`, or `Low.expr`.
- Do not add a test that passes on input it did not examine. That failure mode is
  called **HOLLOW** in review and it is the most common reason a PR is rejected here.

### If you conclude this should not be done

Close the PR with one sentence saying why. If the size genuinely cannot be computed,
say which information is missing — that is a real finding, not a failure.

### PR

Branch from the repo's current session branch. Title: `unit/A1: alloc of a builtin scalar`.
Body: the three transcripts (red, green, gates), one paragraph on the rule you added,
and the list of files touched. Nothing else.

---

## You are good to open a PR once your explicitly stated task is complete

Nothing else matters. Do not expand scope to prove diligence.

If you could solve other things, know more than the task asked, or have suggestions,
put them **in the PR description** under this exact heading:

```
## agent X's words:
```

with `X` your task file's number (this file is `agent-001.md`, so `## agent 001's words:`).
The reviewer attributes feedback by that number, so your ideas are kept and credited
without being merged as unrequested code.

Always include there: anything the task file got wrong (a moved line number, a fixture
that did not reproduce, a card claim that was false), and the next step you would take.

---

## Getting the compiler (do not spend effort here)

The toolchain tarball is committed in the repo at `google_drive/c3-binaries.tar.gz`
(c3c **0.8.7**). One command restores it, no network:

```sh
bash tests/grown/setup_toolchain.sh
```

After that, **no build arguments are needed**:

```sh
make pfrontc          # -> ./pfrontc
make airtool          # -> ./tmp/airtool   (NOTE: tmp/airtool, not ./airtool)
```

If a build ever tries to fetch from `github.com`, the toolchain is missing — run the
setup script again rather than waiting on a download. This sandbox **cannot** reach
GitHub release assets; that failure has cost agents half their time before.

