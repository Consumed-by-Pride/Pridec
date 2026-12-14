# Negation types: the refusal is layering, not a missing erasure pass

Measured 2026-12-14 on `1a8be90` (post-#51) with the 0.8.7 toolchain. This corrects
`FINDINGS_ROUND_02.md` §1 and `IDENTITY.md` §2.3, both of which said "there is no type-erasure
pass." That is too strong, and the advisor was right to object to it.

## The claim being corrected

`IDENTITY.md` §2.3 said the `¬bool` refusal and the `--no-theory` trap were "the same
deliverable seen from two directions" because both are erasure. **Wrong.** The advisor's
objection stands, and it is measurable.

Check elimination asks: *does this operation need a dynamic check?* Erasure asks: *what
concrete representation remains when an abstract distinction disappears?* Those are different
questions with different answers, and the corpus shows both behaviours side by side.

## What the lowerer already does correctly

`pfront/pear_ir/air_low.c3` already implements the advisor's principle **for intersections**:

```c3
case Nk.N_TY_INTERSECT:
{
    AirTyp*[8] ms; usz nm = 0;
    lw.flatten_union(t, &ms[0], &nm, true);
    if (nm == 1) { return ms[0]; }                    // one member left: that IS the representation
    lw.unsup(t, "intersection of distinct types"); return null;
}
```

And for newtypes (merged in #46):

```c3
if (r != null && (r.kind == Nk.N_DECL_TYPE || r.kind == Nk.N_DECL_NEWTYPE)
    && r.type_ann != null && r.type_ann != t) { return lw.ty(r.type_ann); }
```

Both are *representation inference*, and both work. Measured:

| program | source | result |
|---|---|---|
| `tests/lowering/alias_value.pie` | `newtype UserId = i64` | **emits**, 0 errors |
| `/tmp/inter.pie` | `type Both = A ∩ A` | **emits**, collapses to one member |
| `/tmp/nt2.pie` | `newtype Wrap = ¬bool` | refuses: `ty-negation` |

So erasure is not missing from the compiler. It exists, it is correct, and it is already
applied to two of the three type-forming operators.

## The layering, measured in three places

This is the part that makes answer 5 concrete. Negation is **fully understood at the checker
level** and fails at two distinct layers beneath it, neither of which is "erasure is missing."

| layer | negation support | evidence |
|---|---|---|
| front-end set algebra, *simple* complements | **works, correctly** | `tests/pfront/102_semantic_types.pie`: `15 assignability checks (12 accepted, 3 rejected)`, `errors: 0` |
| front-end set algebra, *negation inside an intersection* | **was failing, now works** | was `1 check (0 rejected)` because `null` was an unknown; now `4 checks (3 accepted, 1 rejected)` |
| `TypeTable.disjoint` (the disjointness proof) | **deliberately excluded** | `pfront/pfront_types.c3:639` returns `false` for `TY_NEGATION` / `TY_TOP` / `TY_VAR` |
| AIR `Low.ty` (representation) | **absent** | no `N_TY_NEGATION` arm; falls to `default` |

> **UPDATE (same day): the `null` half of this is FIXED, and it was a different bug.**
> `T ∩ ¬null` failed because `null` — though registered as a builtin type name — was never mapped
> to a type, so it became an unconstrained variable. See `FINDINGS_NULL_TYPE.md`. With that fixed,
> `i32 -> i32 ∩ ¬null` is **accepted** and `*i32 -> i32 ∩ ¬null` is still **rejected**. The
> negation-in-intersection machinery was correct all along; it was being handed an unknown.
> What remains below is the *lowering* problem, which is real and separate.

**The second row was the important one, and it was not what I expected.** `¬bool` alone works
(`let accepts_complement: NotBool = 7` is accepted, `= true` is rejected). But the moment a
negation appears **inside an intersection**, the checker refuses a value that is obviously
valid:

```pride
type NonNull = i32 ∩ ¬null
fn f : i32 -> NonNull
  | x -> x                      -- i32 has no null, so this is trivially safe
```

→ `set algebra: 1 assignability check (0 accepted, 1 rejected)`, reported as `type mismatches: 1`.
Because permissive mode does not turn a mismatch into a hard error, `errors` stays 0 — the
program *looks* clean and only the counter shows the rejection. That is why this went unnoticed:
**the checker's disagreement is counted, not diagnosed.**

And `--strict-types` does not help. Measured:

| mode | `type mismatches` | `errors` | exit |
|---|---:|---:|---:|
| default (permissive) | 1 | **0** | **0** |
| `--strict-types` | 1 | **0** | **0** |

So there is **no invocation** of `pfrontc` that reports this as an error. The program the
reference document says is valid is rejected at a counter nobody is required to read, and the
only signal is a number in a stats block. This is the same disease `audit_instrument.sh` was
written to catch — *a failure that produces a successful-looking result* — and it is the second
confirmed instance in the front end, after a refusal that could publish AIR. It is worth asking
whether the pattern should be a gate: **any counter that can record a rejection must be able to
become an error.**

So `docs/reference/v.md:714`'s headline example failed **twice**, at two independent layers: the
checker could not prove `i32` satisfies `i32 ∩ ¬null`, and the lowerer cannot represent it. Both
were real. **The checker layer is now fixed** (`FINDINGS_NULL_TYPE.md`); the lowerer layer is the
subject of the rest of this file. The ordering claim that follows still holds — it just turns out
the checker fix was smaller than I thought, because the bug was not in the set algebra at all.

The first row deserves emphasis, because it means the *language* is not the problem. In
`102_semantic_types.pie`, `let accepts_complement: NotBool = 7` is **accepted** and
`let rejects_complement: NotBool = true` is **rejected** — `¬bool` behaves exactly as
`docs/reference/v.md:709` says it should, including through bidirectional inference. The
checker knows what `¬bool` means.

The second row is the interesting one. `disjoint()` opens with this comment:

> A deliberately bounded disjointness proof. Unknown/variable/function cases stay overlapping;
> only constructor and nominal contradictions are used to reject set membership or prove an
> intersection empty.

Returning `false` for `TY_NEGATION` is therefore **not a bug — it is a stated design choice**,
made to keep the relation sound and terminating. That is a defensible choice, and it means
extending it is a *decision about how much the compiler promises to prove*, which is answer 1's
subject (per-analysis policy), not a missing arm to paste in.

## What is actually missing

`Nk.N_TY_NEGATION` has **no arm in `Low.ty`**. It falls to `default: lw.unsup(t, "type")` and
the diagnostic reports the negation inside whatever type it was part of. The `¬` is never
individually considered and never discharged.

The consequence is worse than one example. Measured:

| program | source | result |
|---|---|---|
| `/tmp/inter2.pie` | `type NonNullInt = i32 ∩ ¬null` | refuses: `ty-negation` |

`i32 ∩ ¬null` is **the reference document's own headline example** (`docs/reference/v.md:714`),
and it does not lower. Because the negation arm is missing, it takes the whole intersection
down with it — the intersection lowering above can never see a single collapsed member,
because evaluating the member fails first.

## Why "just make `¬A` the representation of `A`" is wrong

`docs/reference/v.md:709` defines `¬A` as *all values NOT in A* — a set complement, not a
refinement of `A`. `i32 <: ¬bool` holds. So `¬bool` is **not** "an `i32` with a constraint
attached"; it is a type whose members include `i32`, `Str`, structs, `f64`, anything not
`bool`. There is no single runtime representation for it in general.

That is exactly the advisor's point, and it means the correct `¬` arm is a **three-way**
decision, not one line:

1. **Disjoint from the rest of the type** → it contributes nothing; return the other side.
   This is the `i32 ∩ ¬null` case, and it needs `disjoint(i32, null) = true` — which the
   existing relation already proves, since it handles nominal and constructor contradictions.
2. **Not disjoint** → `lw.unsup` naming *which* values obstruct it. `bool ∩ ¬bool` is `⊥`
   (empty, not bottom-of-everything — see the note below).
3. **Unresolved disjointness** → per answer 4, this is *information*: apply the fallback and
   preserve the uncertainty. It must not silently become either of the above.

**Case 1 is one query, not a new relation — and it must be fixed in the checker first.**

`i32 ∩ ¬null` only needs `disjoint(i32, null)`, and `disjoint` already answers that
(`na.kind != nb.kind` → `true` for nominal-vs-nullary). The smallest honest fix therefore does
not start in `Low.ty` at all; it starts where the intersection is flattened in the *checker*,
because a value of `i32` should satisfy `i32 ∩ ¬null` before any AIR question is asked.

Order matters. If the lowerer is fixed first, the spec example still fails at the checker and
the fix looks ineffective. If the checker is fixed first, `generics_demo.pie` still refuses to
emit but the failure moves to the lowerer, which is then a clean, single-layer problem.

The `Low.ty` catch — the reason this is not a three-line patch — is that `Low.ty` is called on
one type node at a time and **does not know the sibling members of the enclosing intersection**.
So the `¬` arm has to be written where the intersection is flattened, with the checker's
`disjoint` relation in hand rather than reinventing one.

Cases 2 and 3 are the policy question, and answer 4 settles the default: unresolved is not a
refusal. Answer 1 says the *strength* of the disjointness proof is itself per-analysis policy,
so the `depth > 64` budget and the `TY_NEGATION → false` exclusion are things a programmer
should eventually be able to raise — not constants they are stuck with.

## Note on `⊥`

`docs/reference/v.md:710` says `⊥` is "the empty set (no values)". So `bool ∩ ¬bool = ⊥` is a
type with **no** members, not a bottom type inhabiting everything. Any lowering of it must
reject programs that try to produce a value of it, which is a different check from "has no
representation."

## What this changes for the plan

- `FINDINGS_ROUND_02.md` §1's claim "no pass in the pipeline erases type annotations" is **too
  strong**. The correct statement: *the pipeline has representation inference and applies it to
  newtypes and collapsing intersections; it has no arm for `Nk.N_TY_NEGATION`, and no notion
  of unresolved disjointness.*
- The work is bounded but **two layers deep**, and the checker layer comes first:
  1. **Checker:** prove `i32 <: i32 ∩ ¬null` using `disjoint`. Acceptance test is the counter
     moving from `1 rejected` to `1 accepted` in `set algebra`, plus a hard diagnostic when a
     mismatch *is* a real error rather than a silent count.
  2. **Lowerer:** add the `¬` arm where intersections are flattened, using the same `disjoint`
     relation. Acceptance test is `generics_demo.pie` and `v.md:714` emitting.
  3. Cases 2/3 respect answer 4: unresolved disjointness is information, not refusal.
- **The silent-count problem is its own finding.** A rejected assignability check leaves
  `errors: 0` in permissive mode. That is the same class of defect as a lowerer that emits a
  successful-looking artifact on error: the program looks clean and only a counter disagrees.
- It stays separate from `--no-theory` check elimination. Two investigations, per answer 5.

## Reproduce

```
./pfrontc examples/generics_demo.pie -I stdlib -I . --plain --emit-air-low   # ty-negation
./pfrontc tests/lowering/alias_value.pie -I stdlib -I . --plain --emit-air-low  # emits
./pfrontc /tmp/inter.pie  -I stdlib -I . --plain --emit-air-low   # emits (collapses)
./pfrontc /tmp/inter2.pie -I stdlib -I . --plain --emit-air-low   # ty-negation, spec example
```
