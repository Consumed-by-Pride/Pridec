# Findings from round 02

Twelve findings that came out of round 02, none of which had a home before. Each is
a fact measured against the tree at `601600f`, not an impression. Three are already
filed as work; the rest are recorded so they are not rediscovered.

---

## 1. There is no type-erasure pass (blocking, architectural)

> **CORRECTED 2026-12-14 — this finding is too strong; see `FINDINGS_NEGATION.md`.** There *is*
> representation inference in `Low.ty`, and it works: `newtype UserId = i64` emits, and so does
> `type Both = A ∩ A`. What is missing is specifically an arm for `Nk.N_TY_NEGATION` plus a
> notion of unresolved disjointness. The correct statement is one paragraph long in the new
> file, with the measured table. Keep reading the rest of this entry only for the framing of
> *why* it is architectural; ignore the claim that no pass exists.

Found by agent 008. `examples/generics_demo.pie` refuses at
`not lowered yet (type): ty-negation`. The reason is not a missing arm in `Low.ty`:

> `¬bool` is a compile-time set constraint, the theory layer reasons about it for
> proofs, and **no pass in the pipeline erases type annotations or selects a
> representation.**

That is a statement about the shape of the compiler, not about one construct. Every
compile-time-only type (`!T`, intersection types, refinements) will hit it. It needs
a pass, and that pass is a design decision: *where* annotations stop existing.

**Status:** filed. This is the largest open item in the emitter.

## 2. The verifier rejects a coercion the front end accepts (blocking)

Found by agent 009, independently reproduced:

```sh
$ ./pfrontc ... --plain --quiet      # clean
$ ./tmp/airtool verify-low x.low.air
verify-low: in `through`: coerce between these types is not defined(null)
```

for `s as *u8` passed **straight into a call argument**. Binding it first
(`let p = s as *u8`) is fine. So the front end and the verifier disagree about what
it emitted — the worst class of disagreement, because the emitter believes it is
correct.

**Status:** filed.

## 3. A function named after a compiler builtin is refused, with a misleading message

```sh
$ # fn poison : i64 -> i64
not lowered yet (call through a callee that is not a function or a function value): call
```

`poison` and `use` collide with builtins. The diagnostic says the *call* is bad; the
actual problem is the *name*. Renaming fixes it. Worth a name-collision diagnostic.

**Status:** recorded.

## 4. Assigning to a parameter is refused

```c3
fn bump : i64 -> i64
  | n ->
      n = n + 1i64     -- "not lowered yet (assignment target that is not a mutable place): ident"
```
Requires `let mut k = n`. Defensible, but nothing says so anywhere.

**Status:** recorded.

## 5. An `if` used as a statement still requires both arms to have one type

```c3
if cond
  call_returning_i64()
else
  assignment            -- "if branches have different types: i64 vs unit"
```
Found by agent 009 building a real parser. This is a genuine ergonomic defect: an
`if` whose value is discarded should not need type agreement between arms.

**Status:** recorded; candidate unit.

## 6. `match` on a range pattern is refused

`| 0..=9 ->` → `not lowered yet (expression): pat-literal`.

**Status:** recorded.

## 7. `match` must begin on the line after `->` when it is the whole body

```c3
fn f : E -> i64
  | e -> match e        -- parses, but see below
    | A(x) -> x
```
Hoisting `match` onto the `->` line works only with the inline `| arm ->` form on one
line. With arms on following lines it mis-parses. Found while writing the round-02
skeleton; cost an hour before it was isolated.

**Status:** recorded; the diagnostic should name it.

## 8. The `google_drive/` tarball does not travel with the repo

`.gitignore:66` excludes `google_drive/`. Agent 009 therefore had no toolchain and
built the entire 1,562-line interpreter against **npm c3c 0.6.2 through a shim**,
working around two syntax differences in the build tree. That is a heroic recovery
from an environment defect, and it must not be required of the next agent.

`tests/grown/setup_toolchain.sh` now searches the workspace, `~`, `/tmp` and sibling
checkouts, then falls back to npm, and says which one it used.

**Status:** fixed.

## 9. Agent 009's "15-variant enum limit" does not reproduce

The notes claim a 16-variant enum is parsed with 15 children in a large file. Measured:
15, 16, 17, 24 and 32 variants all parse and emit, in files of 20 and 640 lines. The
workaround (splitting the enum) is harmless; the *explanation* would send the next
agent after a cap that is not there.

**Status:** recorded, with the claim qualified rather than repeated.

## 10. `(a, b), guard` is spec syntax that PR #49 would have deleted

`docs/reference/v.md:434` defines `| pattern, guard → body`. A tuple is a pattern, so
`| (a, b), a > b ->` is legal — and it parses on `fd54b77` (`errors=0`) while PR #49
made it an error. No corpus fixture uses it, which is exactly why it needed a
decision rather than a silent deletion. The PR is rejected pending one.

**Status:** open decision, owner-facing.

## 11. Multi-parameter functions: two independent causes, both fixed elsewhere

`parse_type` had no comma production **and** `| a, b ->` was already valid grammar as
pattern-then-guard. Fixing either alone moved the error instead of removing it. This
is in PR #49, which is correct work withheld for finding 10.

**Status:** correct, blocked on 10.

## 12. The skeleton laws

Four rules every large program must obey, measured while building
`docs/agents/round-02/skeleton.pie`:

1. multi-parameter functions need **both** a tuple type and a tuple pattern
2. enum payloads are **i64-valued** — box a struct behind `*T` (E3353)
3. higher-order code passes functions **by name**; `|x| expr` in a `let` does not parse
4. `.len` needs `type Name = str`; it is refused on a raw `str` local

**Status:** documented; encoded in the round-02 cards.
