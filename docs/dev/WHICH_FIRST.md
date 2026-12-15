# Rungs first, or a perfect type layer?

Asked 2026-12-13. Measured, not argued. The answer is *neither*, and the
measurement below is why.

---

## What I measured

Two grep-able questions over the tree at `1d45214`:

1. Which `NF_*` facts does `theory_*` compute?
2. Which of those does `air_low.c3` (the emitter) read?

| | count |
|---|---:|
| facts computed by the theory layer **and** read by the emitter | **16** |
| facts computed by the theory layer and **never** read by the emitter | **13** |

And a third question, which decides the architecture:

> Are any of those 16 facts **written into the `.air` text**?

**No. None.** `air_write.c3` serialises source-*written* attributes
(`#section`, `#align`, `#callconv`, `#packed`, …) and `eval`-level structure.
The computed facts live in `PNode.flags`, are consumed inside `air_low.c3` to
*choose a shape*, and then evaporate. A consumer reading `.air` cannot tell that
`NF_BOUNDS_PROVEN` was set, that a call is a tail call, or that a function is
pure.

## Why that makes the question moot

The two options were:

- **A. Rungs first** — perfect the `.air` contract (emit, verify, define
  semantics, round-trip), then build a consumer.
- **B. Perfect type layer first** — finish the theory, then follow the roadmap.

They are not rivals, and the measurement shows why. The `.air` contract's
*meaning* is exactly the 16 structural facts that survive into the emitter. So
"perfecting the emitter" **is** hardening the type layer's output path — the
same work, named from the other end. Meanwhile B by itself cannot produce a
better `.air`, because a theory result that no emitter consult changes nothing
observable, and the 13 discarded flags are the proof: they were computed and
then dropped.

The real answer is a third option the question did not contain:

> **C. Finish the facts→`.air` seam. Then the rungs. Then another type-layer
> slice, chosen by whether the emitter reads it.**

Order inside C:

1. **Serialise the 16 structural facts into `.air`.** Until they are in the text
   they are not part of the contract, they are an implementation detail that a
   consumer must re-derive. This is the single highest-value change in the
   direction the owner chose, because it is what makes `.air` self-describing.
2. **Rungs 1–4** of `PEAK_EMITTER_LADDER.md` (emit every program, verify,
   no silent drops, define every construct's evaluation).
3. **Then** another theory slice — and the selection rule is now mechanical:
   a theory addition counts only if a fact it produces reaches `.air` text or an
   emitter decision. `docs/dev/WHERE_PRIDE_IS.md` §6 proposed exactly this; the
   flag table is the evidence that the rule is needed.

## What this rules out

- **Do not keep perfecting the type layer on its own.** 13 of 29 facts already
  stop at the seam. Adding a 14th changes no `.air`, and so cannot be validated
  by any consumer ever.
- **Do not build a consumer against today's `.air` and "add facts later".** The
  16 structural decisions are already baked into shapes: a `while` becomes a
  `posttest` loop or not, a switch becomes dense or not, a call is tail or not.
  A consumer built now would hardcode today's choices and break when the facts
  are serialised properly. This is the strongest argument *for* the owner's
  position, and it is worth stating plainly: **the consumer must not be written
  before the contract is, and the contract is not written yet.**

## The one-line answer

> Rungs first — but rung 0.5 comes before rung 1: **put the facts in the text.**
> Neither a perfect type layer nor a perfect emitter; a `.air` that says what the
> front end actually knows. Then the rungs are measurable, the type layer has a
> place to deliver to, and the consumer has something worth reading.
