# Pride's identity: the discussion the owner asked for

> **SUPERSEDED IN PART — read `OWNER_ANSWERS.md` first.** The owner answered all five
> questions on 2026-12-14. §4 below is now closed; the answers live in `OWNER_ANSWERS.md` and
> they govern. Two claims in this file are **wrong** and corrected: §2.3's "there is no
> type-erasure pass" (see `FINDINGS_NEGATION.md` — representation inference exists and works
> for newtypes and collapsing intersections; only the `¬` arm is missing), and the identity
> formulation, which the owner's advisor sharpened to *"the compiler must not impose an
> unchosen programming discipline; it must be honest about what it understands, what it
> assumes, and what it can represent."*
>
> This file is kept because the *reasoning* is still useful. It is not the current policy.

Written 2026-12-14, after `PRIDE_DIRECTION.md` merged (#47). This is an agenda, not a
decision record. It puts the identity question first and keeps the engineering second,
because that is the order the owner asked for: *"we gotta have a discussion about pride's
identity first."*

Everything labelled **measured** below was run on `ac9356a` with the 0.8.7 toolchain in
this workspace. Where I decided something without the owner, it says so.

---

## 1. The identity, in one sentence, and why it is not a slogan

> "i want the programmer to follow no discipline. he will create his own."
> — the owner, quoted in `PRIDE_DIRECTION.md` §1

The easy reading is "Pride has no rules." That is not it, and taking it that way has
already caused one wrong review in this project.

The real claim is about **who holds authority over a program's discipline**. Not the
compiler team. A language that ships defaults the author cannot override is a language
whose authors kept authority, no matter how permissive the defaults are. So the identity
has a sharp edge that is easy to miss:

> The compiler may have opinions. It may not have **vetoes**.

A veto is any construct where the language says *you may not write this* when the
programmer can state what they mean and someone else could accept it. An opinion is a
default rule you can replace, extend, or ignore.

That edge is what makes the identity testable. It is not a mood; it is a property of the
front end, and I can measure it.

---

## 2. Where the compiler currently contradicts its own identity

Three measurements, all from the current tree. I am listing these first because they
convert an abstract discussion into a list of specific things to fix or to bless.

### 2.1 A flag rewrites the program's safety strategy; no `.pie` construct can

**Measured, in the emitted artifact — not in log output.** `tests/lowering/bounds_proven.pie`
under `--emit-air-low`:

| | `trap` in AIR | artifact size | bound-access form |
|---|---:|---:|---|
| default | **0** | 697 B | `gep bounds_proven[...]` — unchecked |
| `--no-theory` | **1** | 956 B | `bnd.ok5` / `bnd.fail6` block with `trap` |

The source file is byte-identical in both runs. What changes is not a certificate count but
**the safety strategy for an array access**: with theory, the index is proven in bounds and
the check is erased; without it, the compiler emits a branch, a success label, a failure
label and a real `trap`.

This correction matters twice over. My earlier phrasing of this finding — "2 certificates
drop to 1" — was wrong, and it was wrong because I counted occurrences in *stdout* rather
than in the artifact. The artifact is the only place the claim can be checked
(`alloc_scalar.pie` is unchanged 1051→1051, so this is specific to a file with a provable
bound, not a global effect).

There is no construct in `.pie` with the power of that flag. The programmer cannot write
"prove this, or trap, and I accept the trap" inside their own source — they must know about a
command-line flag and hope the build system passes it. So the control exists, and it is
owned by whoever types the command line, not by whoever writes the program.

**This is a genuinely good identity question, because the fix is not obvious.** Three options,
and they are different claims about Pride:

1. **A declaration** — `prove bounds or trap` / `@policy{bounds: checked}` in the source. The
   program states its own strategy; the flag becomes a default for programs that say nothing.
   Most faithful to the identity; costs a language feature.
2. **A stage** — the strategy is chosen by a programmable front-end stage, not by syntax. This
   is `PRIDE_DIRECTION.md` §2's real promise, and it means `bounds_proven.pie` is already
   writing something the stage cannot read.
3. **Keep the flag, document it.** Cheapest; concedes that analysis policy is compiler-team
   property, which is the one thing the identity says it must not be.

My recommendation is **2, with 1 as the first user of it**, because 2 is the same machinery
that makes the front end replaceable at all. But 1 alone would already satisfy the letter of
§4.1, so if the owner wants the cheap version first, that is a legitimate different answer.

### 2.2 The default policy for an unresolved proof is unwritten, and it is load-bearing

**Measured.** Of the **240** corpus programs that emit AIR here, **162** carry at least one
unresolved proof site — **3,726** unresolved sites in total. The largest single case is
`examples/tokei/stress.pie` with **2,449**.

So this is not an edge case. More than two thirds of the working corpus programs contain a
site where the compiler could not prove a property, and **every one of them still emitted.**

That is a de-facto answer to §9 question 5 — unresolved proofs are *warnings*, not errors,
and an ordinary program lowers anyway. It is a good default. It is also currently
*undocumented and accidental*, which means it cannot be leaned on. Nobody decided it; it
fell out.

**Identity question:** is that the policy you want, stated on purpose? My recommendation is
yes, and state it as the general form: **an unresolved proof is information, and only a
declared discipline turns it into a refusal.** That sentence is the whole "programmer owns
the discipline" position, applied to proofs.

### 2.3 One blocked program is blocked by the *absence* of a mechanism, not by a rule

**Measured.** Two of the 243 corpus programs in the wide sweep still refuse to emit. They are
not the same kind of failure, and the difference matters.

| program | refusal | kind |
|---|---|---|
| `examples/generics_demo.pie` | `air-low: error: 25:16: in as_notbool: not lowered yet (type): ty-negation` | **missing mechanism** |
| `examples/sigils.pie` | `air-low: error: 31:22: in main: cannot determine the type of the quoted code` | **missing mechanism** |

`generics_demo.pie:25–27` is:

```
type NotBool = ¬bool
fn as_notbool : i32 -> NotBool
  | n -> n
```

The front end accepts this. `¬bool` is a real Pride type. **CORRECTED:** the AIR emitter
cannot represent it *not* because erasure is absent from the pipeline — representation
inference exists and works, handling `newtype` and collapsing intersections — but because
`Nk.N_TY_NEGATION` has no arm in `Low.ty` and there is no notion of unresolved disjointness.
`¬A` is a set complement (`docs/reference/v.md:709`), not a refinement of `A`, so it has no
single representation in general. See `FINDINGS_NEGATION.md` for the measured layering.

So this program is refused not because Pride has a rule against it, which would be a
legitimate opinion, but because a pass that should exist does not exist yet. That is not a
veto; it is a hole. Holes get filled.

**And this is where I was wrong and the advisor was right.** I previously argued that §2.1
(proof-driven check elimination) and this section (semantic erasure) were "the same deliverable
seen from two directions." They are not. §2.1 answers *does this operation need a dynamic
check?* This section answers *what representation remains when a type distinction disappears?*
The corpus proves they are separate: `newtype UserId = i64` and `type Both = A ∩ A` both
**emit today**, so representation inference exists; only the `¬` arm is missing. Answer 5
splits them into two investigations. `FINDINGS_NEGATION.md` has the measurements.

Note the totals moved the right way this round: refusals went **4 → 2** across the four
merged round-02 PRs, and the corpus grew **229 → 235** (audit count) at the same time.

---

## 3. The test I am proposing to use from now on

One question, asked of every new construct, default, and diagnostic:

> **Does this refuse a program the programmer can state and justify?**

If yes, it is a veto and needs to be replaceable or removed. If no — if the programmer can
write around it, if it is a default they can select away from, if it is a diagnostic they
can promote or demote — it is an opinion and it is fine.

I used this test on PR #49 last round, and it changed the review. #49 made multi-parameter
signatures parse, but its rule was: *in a clause with two parameters, a comma is never a
guard.* That deletes `| (a, b), a > b ->`, which `docs/reference/v.md:434` defines and which
the base tree accepts. Under the test, that is a veto: the programmer can state the guard,
another version of the compiler accepts it, and #49 says no.

The identity answer and the engineering answer agreed, which is why I wrote it down
(`docs/dev/DECISION_0049.md`). The better argument for the comma form turned out to be an
identity argument rather than a convenience one:

> `fn f : (i64, i64)` and `fn f : i64, i64` should not differ in meaning, because the
> second is a **weaker declaration** of the same discipline.

Under that reading the comma is not brevity, it is the language *declining to require* a
discipline that adds nothing. Making it mandatory is compulsory ceremony wearing syntax
clothes. The owner should sanity-check that reading, because it generalises: **a weaker
declaration of the same discipline is always legal.** If you accept that, a fair number of
future grammar questions answer themselves.

---

## 4. The questions I genuinely need you for

`PRIDE_DIRECTION.md` §9 has six. I have opinions on all six; these are the ones where my
opinion should not be the last word, stated with what each one is currently costing.

**A. Does "the programmer owns the discipline" extend to *number formats and resource
policy* in the default semantics, or only to checks?** This is §9.5 sharpened with the
overwrite/leak finding (#47 §5 item D). `theory_gate.c3` promotes the 4166 overwrite
diagnostic unconditionally when it is a warning, while leak promotion depends on
`--deny-leaks`. So the compiler holds an opinion about overwriting that the programmer
cannot select away from. Is an overwrite a leak, an error, or a diagnostic the programmer
ranks? **This is blocking a corpus program, not a design debate** — it is the same pass
that would let `¬bool` lower.

**B. When two imported extensions disagree about policy, who wins?** §9.2. The identity
implies the *importing module* wins, because otherwise a library holds authority over code
that did not write it. But that may make the common case painful. I want your answer, not
mine, because "the library can be overridden" is exactly the kind of rule that quietly
becomes a veto in practice.

**C. Does a custom front end owe one AIR profile, both, or a conversion?** §9.6. This is the
one that decides whether "replace the front end" is a real promise or a slogan. If a
replacement must produce byte-identical AIR to the stock front end, the identity is
decorative. If any well-formed AIR is acceptable, the identity is real — and the verifier
becomes the only gate, which changes what `verify-low` is for.

The other three (§9.1 first demonstration of takeover, §9.3 PGN, §9.4 staging) are real but
less urgent: none of them is currently blocking anything, and all three are better answered
once A and C are settled, because both touch what AIR is allowed to mean.

---

## 5. What I am not asking, and what I decided without you

Not asking: whether to start a backend. `PRIDE_DIRECTION.md` settles it, the owner has
said it repeatedly, and nothing here reopens it. The front end that emits `.air` gets
perfected first.

Decided without you, and correctable:

- **#49 → keep both forms, arity decides.** Reasoning above; details and the six
  requirements for the resumed PR are in `docs/dev/DECISION_0049.md`.
- **Section 3's test** is my proposed standing rule for reviews. It is a proposal, not a
  fait accompli; if you reject "weaker declaration is always legal," say so and I will
  re-derive the #49 call.
- **The unresolved-proof default** (§2.2) is treated as a warning for now, because that is
  what the code does. I have not written it into the spec, because writing down an accident
  makes it a decision, and that one is yours.

---

## 6. The honest state of the number

Nine measurements in, the trend table is the most useful thing this project has:

| | round 01 | round 02 |
|---|---:|---:|
| programs that emit | 170 | **175** |
| refusals | 4 | **2** |
| corpus programs | 229 | **235** |
| AIR constructs examined | 15,777 | **20,629** |
| clean audit files | 138 | **139** |

Gates held at every merge: pfront **191/0**, stdlib **261/261**, audit PASS, no baseline
edits.

**One correction to my own bookkeeping, because it changes the target.** The 175 is the
*audit's* count of lowered programs, not a re-runnable "how many emit" figure. Re-measured
directly on `ac9356a` over `tests/exec tests/lowering examples tests/air3/prog`:

| measure | value |
|---|---:|
| `.pie` files in those four trees | **237** |
| emit cleanly (`errors=0`, AIR written) | **234** |
| refuse (no AIR written) | **2** — `generics_demo`, `sigils` |
| fail with errors>0 but *still* try to emit | **1** — `examples/tokei/fixtures/pride.pie`, 28 errors |

That last row is **my own measurement bug, not a compiler defect**, and I am recording it
because it nearly went into this document as a finding. Front-end errors stop compilation
before the `air-low` stage runs, so the `no .air written` marker is never printed — but the
file still reports `errors : 28` and exits **2**. My first classifier treated "does not print
`no .air written`" as "emitted", which inflated the count. The corrected classifier keys on
`errors=0`, which is the authoritative signal.

So the target is not "241 of 241". It is:

> **237 of 237 in the four executable trees, and 243 of 243 including `stdlib/pride`, emitting
> with `errors=0`, every refusal naming a missing mechanism, and a programmer-writable way to
> select the analyses.**

Two engineering deliverables stand between here and that: the type-erasure pass (§2.3) and the
verifier/front-end coercion disagreement (`FINDINGS_ROUND_02` §2). Only §4 A–C needs you.
