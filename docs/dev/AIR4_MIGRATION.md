# Incremental Pfront → AIR 4.0 migration

**Owner direction (2026-12-15):** gradually replace the AIR 3.0/3.1 Pfront output paths with the upgraded AIR 4.0. This is a migration plan, not a claim that AIR 4.0 is frozen or that the migration is complete.

## Invariants

- Keep the current AIR 3.1 and 3.0 paths working as the comparison and rollback baseline while AIR 4 support grows.
- Add AIR 4 as a separately named, opt-in output first. Do not write AIR 4 text to a `.air` path that existing AIR 3 tools interpret.
- Lower only the supported Pfront fragment according to AIR 4 semantics. Pride is untyped by design; the initial opt-in slice uses explicit source annotations and recognized AST/resolution shapes as a conservative boundary, not as a claim that the whole language is statically typed. Never convert old AIR text by changing its version header.
- Unsupported Pfront constructs must report a source-located refusal and produce no partial or stale output.
- Validate every emitted file with the AIR 4 parser/verifier. Use independent behavior checks where executable semantics exist; textual similarity is not a correctness criterion.
- Pfront → AIR 4, AIR optimization/DCE, and AIR 4 → LAIR are separate milestones. Do not hide LAIR lowering inside the initial emitter.

## Stages

1. **Baseline and boundary.** Build the merged Pfront branch; keep `make test-pfront` passing. Record the current AIR 3.0/3.1 corpus and exactly which source constructs each path accepts or refuses.
2. **Opt-in vertical slice.** Add a distinct Pfront AIR 4 output mode for a deliberately small subset with explicit annotations. Check its output using the AIR 4 executable. Add positive, negative, stale-output, and source-location regressions. The legacy output remains unchanged.
3. **Semantic expansion.** Add one AIR 4 feature family at a time, with Pfront-to-AIR tests and AIR verification for each. Track missing AIR representation questions in `AIR4_NEEDS.md` rather than guessing around them.
4. **Corpus comparison.** Run the same `.pie` corpus through Pfront's old output and the new path. Classify each case as behaviorally equivalent, intentionally unsupported, or a diagnosed semantic mismatch; fix mismatches before expanding.
5. **Promotion.** Only after the supported corpus and downstream consumers pass, make AIR 4 the default output. Keep the old paths available for rollback while downstream migration finishes.
6. **Retirement.** Remove the AIR 3.0/3.1 paths only after the owner approves the support matrix and all required consumers have migrated.
7. **Later work.** Add AIR optimization/DCE after the direct Pfront → AIR 4 route is good. Implement AIR 4 → LAIR separately after that; it is not part of this migration's emitter.

## Current checkpoint

The source branch `arena/ed258308-pridec` was fast-forward merged into `arena/db27cafd-pridec` at `d8c21b0`. The updated Pfront compiler rebuilt with C3 0.8.7 and `make test-pfront` passed (261 cases, zero failures). The lowering audit covered 231 files / 21,033 constructs and reported 368 constructs never lowered, so the current emitter's accepted subset must not be mistaken for full source coverage. AIR 4 remains a draft; its repository README and roadmap do not declare a freeze gate complete.

Pride remains untyped by design; Pfront's AST is not a typed AST, and its type-related analysis is gradual/advisory under the default policy. The current opt-in command is `./pieparser FILE.pie` (equivalent to `pfrontc --emit-air4 FILE.pie`): it uses Pfront's real lexer, parser, resolver, and diagnostics, then routes the resulting AST through the dedicated AIR 4 emitter. Functions with explicit `u32`/`i32` input/output annotations and a recognized body using `+%`, `-%`, `*%`, `==`, or `<` are accepted and lowered to a distinct `.air4` file. The emitter uses these annotations plus AST shape/resolution checks as a narrow gate; this is not evidence that arbitrary Pride expressions have static types. Operations map to AIR 4 `add`, `sub`, `mul`, `eq`, and `ult`; `u32` less-than maps directly to `ult`, while `i32` less-than uses the modulo-bias transform. It supports a bounded `if` expression with comparison condition and single-value branches, and direct calls between functions in the same source module after collecting all signatures. Tests run each output through `air4 check`, including signed less-than lowered through a sign-bias transform, and verify the legacy `.air` path still emits. A separate `make test-pfront-air4-coverage` gate discovers clean Pfront and conformance sources, requires AIR 4 emission plus independent checking, and currently fails on uncovered valid inputs. This remains far from complete: the latest corpus run lowered and verified only 9 of 494 clean Pfront/conformance sources (485 gaps). Valid-source refusals are tracked as lowering gaps, not accepted end state; do not promote or describe this path as complete until the coverage gate reaches 494/494.
