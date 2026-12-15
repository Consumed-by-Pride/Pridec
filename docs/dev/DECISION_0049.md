# Decision on PR #49: keep the comma, keep the guard

Answered 2026-12-14 for the owner, in the terms of `PRIDE_DIRECTION.md` §1–§3.
PR #49 is rejected as submitted; the work resumes under option (a) below.

## The question, restated

PR #49 makes multi-parameter signatures parse. To do that it must decide what a
comma means in a clause. It chose: **in a clause whose signature has ≥ 2
parameters, every comma is a binder separator.** That is internally consistent and
it deletes exactly one cell of the syntax table:

| arity | clause | before | with #49 |
|---|---|---|---|
| 1 | `\| n, n < 0 ->` | guard | guard (kept) |
| ≥2 | `\| (a, b) if c ->` | guard | guard (kept) |
| ≥2 | `\| (a, b), a > b ->` | **guard** | **error (lost)** |

Measured on both trees, same file: base `fd54b77` → `errors=0`; #49 → `errors=1`.
`docs/reference/v.md:434` defines `\| pattern, guard → body`, and a tuple is a
pattern, so the lost cell is spec syntax.

## The decision

**Keep both.** Comma lists become valid; `pattern, guard` keeps working at every
arity. Where they collide, **the signature's arity decides**: a clause needs one
binder per parameter, and any further comma opens a guard.

That rule already exists in this compiler. `| (a, b) if c ->` is parsed as a guard
today, and `guard_if` in `tests/pfront/108_sig_param_list.pie` pins it. The change
is to apply the same test to the comma.

## Why this is the answer for *Pride's identity*, not just for this PR

`PRIDE_DIRECTION.md` §1 has the owner saying:

> "i want the programmer to follow no discipline. he will create his own."

and §3 separates three things that must not be confused:

1. **Meaning** — what the operation does.
2. **Policy** — what a programmer chooses to prohibit or warn about.
3. **Evidence** — what is proven about this exact program.

PR #49's rule is a **policy** decision disguised as a **syntax** decision. "In a
clause with two parameters, a comma is never a guard" forbids a way of writing a
program. Pride's identity is that discipline is the programmer's choice, and a
compiler that refuses `| (a, b), a > b -> a` has enforced one spelling over another
for no reason a programmer can see.

The better argument for the comma list is also an identity argument, and it is not
about brevity:

> `fn f : (i64, i64)` and `fn f : i64, i64` should not differ in meaning, because the
> second is a **weaker declaration** of the first — the same discipline, written
> without ceremony.

Under that reading the comma list is not a convenience. It is the language
**declining to require a discipline** where the discipline adds nothing. Refusing
to parse it is exactly the compulsory ceremony Pride's identity rejects. That is a
stronger justification than "newcomers find it natural", and it is the one to keep.

So the identity answer and the engineering answer agree here — which is why this one
is worth writing down rather than deciding case by case.

## What the resumed PR must show

1. All four signature/spelling combinations still parse **and emit identical AIR**
   (the existing `sig_param_list` assertion already checks this — keep it).
2. `| (a, b), a > b ->` parses and behaves as a guard, with an **emitted-AIR
   difference** proving the guard is real rather than ignored.
3. `| n, n < 0 ->` still a guard (arity 1, unchanged).
4. `| a, b if c ->` still a guard.
5. The E1104-style diagnostic still fires when the arity genuinely does not match
   the pattern, and points at the comma.
6. **No edit to `tests/baselines.tsv`.** State "pfront 191 → 193" in the body; the
   reviewer applies it centrally after merge.

## What this decision does *not* settle

The deeper question underneath #49 is the one `PRIDE_DIRECTION.md` §8 item 5 raises:
*which default decisions should be replaceable by a user module?* Clause syntax is
currently fixed in C3. Whether a user can define their own clause notation is a
**stage** question, not a grammar question, and it belongs to the phase after the
emitter stops refusing programs. Recorded so it is not lost: the comma decision is
about not forcing one spelling, not yet about letting programmers invent spellings.
