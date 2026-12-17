# VISION.md — the definition the owner gave

This file exists for one reason: the goal of this project has been stated
exactly once, in the owner's own words, and every agent that has worked on this
repository has had to guess at it. Nobody guesses at it now.

---

## The line

> **"The genuinely most complex language of all time which works better than any
> other language if you could use it"**
>
> — the owner, 2026-12-13

That is the definition. It is the only definition the owner could give, and it is
sufficient. Everything below is *interpretation of that sentence*, clearly
labelled as interpretation, so that a future agent can tell the owner's words
from mine.

---

## What the sentence actually says

Three clauses, and they are conjunctive — a language that satisfies two of them
has not met the goal.

1. **"the genuinely most complex language of all time"**
   Complexity here is not accidental difficulty. It is *expressive reach*: more
   things expressible statically, with more of their meaning checked, than any
   other language offers. The se congruent calculus core (λ̄μμ̃), algebraic
   effects with handlers, multi-stage metaprogramming, semantic subtyping, row
   types, μ-types, IRDL dialects, decision-tree matching. Not features bolted on
   — one theory underneath all of them.

2. **"which works better than any other language"**
   *Better*, measured, on something. Not "elegant", not "more theory". Better at
   expressing the program and better at running it. A language that is more
   expressive but slower, or safer but unusable, has failed this clause. This is
   the clause that makes the optimiser and the backend load-bearing rather than
   optional.

3. **"if you could use it"**
   The guard, and the honest part. The owner knows the language is not yet
   usable. This clause says: judge the design on what it *would* be, but never
   claim it *is* that. It forbids the two failure modes that have cost this
   project the most time — claiming a capability that cannot be demonstrated,
   and mistaking internal correctness for usefulness.

**Read together:** the target is not "beat Rust". Rust is an existence proof that
hard static guarantees can be adopted. The target is a language whose ceiling is
higher than any existing language's, and which can actually be picked up and
used. The three clauses are a *ceiling*, a *comparison*, and a *precondition* —
and only the third one is currently unmet.

## The layer, in the owner's framing

> "my real goal isnt just the theories. its just a layer which makes it easier"

The theory layer is not the product. It is a **layer that makes the product
easier** — the machinery that lets a programmer write the expressive thing
without paying for it by hand. When a theory exists but no program gets easier,
that theory has not yet become the layer. The test of any addition is therefore:

> *Does this make the expressive thing easier to use, or harder to justify?*

A pass, a decision procedure, a gate: each is worth its lines only if a
programmer (or the compiler, on their behalf) gets something simpler, safer, or
faster out of it. "It is more correct" is not enough on its own; correctness that
nobody can exercise has no user.

## How to use this file

- **When choosing what to work on:** the three clauses are the scoreboard. Clause
  3 is presently the binding constraint (see `docs/dev/WHERE_PRIDE_IS.md`), which
  is why "make one program run" outranks "add another theory".
- **When writing a commit message or a doc:** quote this file instead of
  restating the goal. Paraphrases drift; this one is the owner's.
- **When an agent is about to claim something:** check it against clause 3.
  "Works better than any other language if you could use it" does not permit the
  claim that it already does.

The owner's words are the artefact. Do not edit the quote.
