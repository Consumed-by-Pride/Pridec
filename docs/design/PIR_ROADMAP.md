# PIR roadmap — the backend pipeline after AIR

Status: **noted for future work, not started.** The frontend campaign
(frontend .air emission quality) is the active workstream; everything below
is decided-but-deferred so the .air the frontend emits today stays a good
input for it.

## The planned pipeline

    Pride (.pie)
      │  pfrontc (this repo's frontend)
      ▼
    AIR  (high-level / abstract — what --emit-air writes today)
      │  agent TBD: AIR → PIR lowering
      ▼
    PIR  (Pride IR — the level of an LLVM .ll file, but a better fit for
          Pride: explicit effects, scoped handlers, richer pattern/match
          shapes carried rather than branched away)
      │  agent TBD: PIR → F-IR lowering
      ▼
    F-IR (the IR of our own LLVM fork — the fork is a separate effort)

## What each stage owns

- **AIR → PIR** (future agent's job): semantic lowering. The frontend stays
  clean: it emits whole-program, verify-checked AIR and stops at that
  boundary. Everything about codegen strategy (phis, blocks, calling
  convention detail) happens PIR-side.
- **PIR**: a textual .ll-analogue designed for Pride instead of C-family
  IRs. Should keep AIR's type and effect vocabulary where useful so the
  lowering is mostly structural, not interpretive.
- **LLVM fork**: another team's work entirely; the interface to it is
  whatever F-IR says.

## Constraints this imposes on the frontend today

1. The .air must stay **complete**: every construct the frontend accepts
   has to reach the .air (the corpus in tests/air measures exactly this —
   254 of 306 sources emit; the rest are intentional error fixtures,
   non-compiling examples, or the three rewrite-rule files whose TRS rules
   still have no AIR representation).
2. The .air must stay **lossless and verify-clean**: air_read/air_write
   round-trips byte-identically (fmt idempotence) and the V1–V5 violation
   ledger stays at the recorded values.
3. New constructs land in **air_ir + air_write + air_read + air_verify +
   air_lower** together — a tag that only one of them knows about is a
   format bug, not a feature.
