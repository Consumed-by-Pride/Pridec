# COORDINATION WITH AIR 4

Written 2026-12-14, at the owner's direction.

> "now we should stop the work on AIR temporarily and only work in the top layer and theories
> stuff. because currently i am secretly designing AIR 4 a much stronger and better one of
> AIR 3.1"

## The phase rule

**AIR 3.1 is frozen and now also parked.** Do not extend AIR, do not add AIR constructs, do not
design AIR-facing features, and **do not let AIR 4 shape decisions in the front end.** Work
continues in the layer above: source language, types, theories, inference, proofs and
diagnostics.

This does not reopen `PRIDE_DIRECTION.md` §1 ("Pfront and AIR first"). It reassigns *which part
of the front end* counts as "first" while the owner redesigns the handoff format. The front end
still comes before any `.air` consumer. There is simply no reason to invest in AIR 3.1 detail
that will be replaced.

## Consequence: what "correct" means for this phase

A change in this phase must be justified **without reference to AIR**. The test is not "does
it emit better AIR" but:

> Does the front end understand the program correctly, and does it tell the truth about what it
> understands, assumes, and cannot represent?

That makes the checker and theory layer the primary surface, which is fortunate: the largest
open defect found so far is a *checker* defect, not a lowering defect (see
`FINDINGS_NEGATION.md`).

## Hard rules while AIR 4 is in progress

1. **Do not infer AIR 4 details.** The owner is designing it. Any front-end choice that only
   makes sense under an assumed AIR shape is speculative and must be deferred.
2. **Do not break the AIR 3.1 freeze contract.** `make test-air-syntax` and the round-trip
   gates must keep passing. The existing emitter stays working; it just stops being extended.
3. **Keep AIR-facing code honest but frozen.** If a checker/theory fix changes what reaches the
   emitter, that is fine — the emitter follows the program. If a fix *requires* a new AIR
   construct, stop and record it as "needs AIR 4" rather than inventing 3.1 syntax.
4. **Record AIR 4 dependencies in one place.** A list, not a redesign:
   `docs/dev/AIR4_NEEDS.md`. Every item must state what the front end knows that AIR 3.1 cannot
   express. That list is useful to the owner and costs nothing if AIR 4 answers it already.
5. **Nothing here asks the owner to answer AIR questions.** The five answers in
   `OWNER_ANSWERS.md` are standing policy; the AIR-shaped parts of them are read as *properties
   AIR must eventually have*, not as requests for 3.1 work.

## What this phase is for

The owner's goal phrase in `VISION.md` is unchanged, and so is the layer promise: *"its just a
layer which makes it easier."* In this phase that means the diagnostics and the theory layer get
better, measured by constructs the front end can *understand* rather than by constructs it can
emit. The numbers to move are therefore:

- unresolved-proof sites that carry no explanation,
- rejected assignability checks that never become diagnostics,
- `ty-*` constructs refused for want of an AIR representation (recorded, not fixed),
- theory verdicts that are undecided when they could be decided.

Emission counts are **not** the headline number for this phase. They were the right number while
AIR 3.1 was the target; they are the wrong number now.
