# The owner's answers (via technical advisor, 2026-12-14)

These are governing decisions, not proposals. They supersede the open questions in
`docs/dev/IDENTITY.md` §4. Where an earlier document assumed something else, this file wins.

## The freeze

> **AIR 3.1 syntax is frozen through PR #51. Both general and low profiles. You may improve
> lowering, optimization, verification and representation decisions, but no new syntax without
> discussing it with the owner first.**

This is now enforced in `AGENTS.md:3` and `docs/specs/AIR.md#syntax-freeze-air-31`, plus
`make test-air-syntax`. Do not add syntax. Do not infer "AIR is frozen, so my lowering must
match stock output" — that inference is explicitly forbidden (see answer 3).

## The five answers

**1. Analysis policy is programmable, ultimately through front-end stages.**
CLI options and source declarations are *convenient interfaces to* those mechanisms, not the
limits of their expressiveness. **Individual analyses must be controllable independently** —
disabling a whole theory layer because you disagree with one bounds rule is a failure of the
design. Eliminating a proven check and erasing a semantic type are *related but not the same
machinery* (see `FINDINGS_NEGATION.md`). Investigation must cover representation inference,
specialisation and semantic erasure separately from proof-driven check elimination.

**2. The importing module owns the policies applied to its own code.**
Importing an extension does not grant it authority over unrelated code. Libraries keep their
internal semantics and declared interface requirements. Distinguish *importing a capability*
from *activating a policy*. **Conflicts must never be silently resolved** — not by import
order, not by strictness, not by registration order. Expose the ambiguity; eventually make the
resolution programmable. Qualification: a consumer cannot change an already-compiled library's
representation or calling convention and expect the original implementation to agree —
interoperability, not discipline.

**3. A replacement front end does not owe stock Pfront identical output.**
It owes the selected AIR profile a *valid, self-contained representation*. It may implement
entirely different source-language semantics. Obligations are: valid AIR syntax, valid
semantics for the chosen profile, honest representation of assumptions and guarantees,
compliance with declared external interfaces, and — *only when claiming compatibility with
stock Pride* — preservation of source semantics. **Verification must be independent of the
producer.** The producer may be stock Pfront, a custom front end, another compiler, or a human
writing AIR by hand.

**4. An unresolved proof is information by default.**
Not an automatic refusal, and **never** an automatic proof. Four outcomes:
proven valid → exploit the fact; proven invalid → diagnose under the selected semantics;
unresolved → preserve the uncertainty, apply the fallback; explicit programmer assumption →
respect it, never misrepresent it as a proof.

**5. Semantic type erasure and check elimination are separate investigations.**
See `FINDINGS_NEGATION.md` for the measured layering.

## The standing prohibition

> Do not introduce mandatory borrowing disciplines, arbitrary restrictions or new language
> syntax merely to implement these principles. Discuss the architecture with the owner first.

## Sharpened statement of the identity

The owner's advisor refined the formulation in `IDENTITY.md`. Use this one:

> **The compiler must not impose an unchosen programming discipline. It must be honest about
> what it understands, what it assumes, and what it can represent.**

The second sentence is the addition that matters: authority includes the authority to supply
missing meaning (IRDL, PGN, MSP, custom lowering). It does not include the right to produce an
AIR instruction with no defined meaning and promise correct downstream processing.
