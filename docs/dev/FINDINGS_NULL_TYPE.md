# `null` was declared a type and never was one

Fixed 2026-12-14. Found while chasing the negation refusal; turned out to be a separate and
simpler defect, and it is the reference document's own canonical example that was broken.

## The defect

`pfront/pfront_resolve.c3:678` registers `null` as a builtin **type** name, with a comment
saying exactly why:

> `null` is a TYPE as well as a literal: the singleton set holding only the null pointer.
> Semantic subtyping needs it by name — spec §13.1's canonical example is `T ∩ ¬null`.

`pfront/pfront_types.c3` agrees it is a type — `primitive_of` maps `i128`, `any`, `never`,
`byte`, … but it has **no arm for `null`**. So resolving the name counted as a builtin hit,
then `TypeMapper.map` fell through to `m.unknown_names` and returned a **fresh unification
variable**.

The result is the worst of both: no diagnostic, because the name resolved. Measured before the
fix:

| source | `types mapped` |
|---|---|
| `type X = any` | 1 (**0** unknown) |
| `type X = null` | 1 (**1** unknown) |
| `type X = ¬any` | 2 (**0** unknown) |
| `type X = ¬null` | 2 (**1** unknown) |

So `T ∩ ¬null` was `T ∩ ¬?t`. `disjoint(ra, ?t)` and `subtype(ra, ?t)` both return `false` for
an unbound variable — correctly, since an unknown type could be anything — so **no** value could
ever satisfy `T ∩ ¬null`, and `docs/reference/v.md:714`'s headline example
`type NonNull<T> = T ∩ ¬null` was silently unsatisfiable.

This is the fourth instance in two rounds of the same pattern: **a failure that produces a
successful-looking result.** The name resolved; nothing was reported; the program was simply
rejected at a counter.

## The fix

`null` is `ptr(never)` — a pointer that contains no addressable value. That is what the spec
means by "the singleton set holding only the null pointer", and it needs **no new `TyKind`**,
which matters because `TyKind` is switched over 60 times across `pfront/`.

Four small changes in `pfront/pfront_types.c3`:

1. `int t_null` on `TypeTable`, initialised to `mk_ptr(t_never, false)`.
2. `primitive_of` maps `null` and `nullptr` (the C23 spelling, which the parser already
   accepted) to it.
3. `disjoint` gains a `TY_PTR` case: `ptr(never)` shares no value with a pointer into a real
   type, because one of them has no members. This is what makes `i32 <: ¬null` provable.
   Every other pointer pair is *not* disjoint — a `*i32` could be null.
4. `write` prints it as `null` rather than `*never`, so diagnostics read in the language the
   programmer wrote.

## Measured after

`tests/pfront/109_null_singleton.pie`, added as a fixture with a matching gate:

```
set algebra      : 4 assignability checks (3 accepted, 1 rejected)
types mapped     : 51 (0 unknown names)
errors           : 0
```

| case | expected | got |
|---|---|---|
| `i32 -> i32 ∩ ¬null` | accept — an i32 has no null | **accepted** |
| `*i32 -> i32 ∩ ¬null` | reject — a pointer could be null | **rejected** |
| `*i32 -> *i32 ∩ ¬null` | accept | **accepted** |
| `i32 -> ¬bool`, `bool -> ¬bool` | 1 accept, 1 reject | unchanged |

The negative direction is the important half. It would have been easy to "fix" this by making
`¬null` mean nothing, which would accept every program and prove nothing.

## Gates

| gate | before | after |
|---|---|---|
| `tests/pfront/run.sh` | 191 pass | **193 pass, 0 fail** |
| stdlib self-clean | 261/261 | **261/261** |
| `audit.sh` | 204 / 20629 / 305 / 139 | **unchanged**, PASS |
| `test-air-syntax` | PASS | **PASS** |
| `generics_demo.pie` / `sigils.pie` | refuse | still refuse (not this bug) |

`tests/baselines.tsv` raised 191 → 193 with the reason recorded, because the suite genuinely
gained two passing cases. No floor was lowered.

## What this does *not* fix

`examples/generics_demo.pie` still refuses. `type NotBool = ¬bool` never involved `null`; that
one is the *lowering* problem in `FINDINGS_NEGATION.md`. But the two are now cleanly separated,
which they were not before: the checker defect was masking the lowerer's, because a program has
to typecheck before anyone asks whether it can be lowered.

## The lesson worth keeping

> A name that resolves is not a name that has a type.

`install_builtins` and `primitive_of` are two lists that have to agree, and nothing checks that
they do. That is a gate worth having: every `SYM_BUILTIN_TYPE` the resolver declares must map
to something in `primitive_of` or a real declaration. This one is worth a follow-up, and it is a
theory-layer check, not an AIR one.
