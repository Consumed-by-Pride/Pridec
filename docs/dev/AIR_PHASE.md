# AIR phase coordination

## Current direction

The owner has directed a gradual migration from Pfront's AIR 3.0/3.1 output paths to the upgraded AIR 4.0. The phase is no longer pause-only. Follow [`AIR4_MIGRATION.md`](AIR4_MIGRATION.md) for the incremental plan and acceptance rules.

- Keep AIR 3.1 frozen and operational as the comparison and rollback baseline while AIR 4 support grows.
- Add AIR 4 output as a separate opt-in path. Do not change the meaning of existing `.air` artifacts or merely bump a version header.
- AIR 4.0 remains a draft: support only syntax whose meaning is specified and verified; refuse unsupported source constructs explicitly without publishing partial or stale output.
- Pfront → AIR 4, AIR optimization/DCE, and AIR 4 → LAIR remain separate stages.
- Retire AIR 3.0/3.1 only after corpus and behavior checks pass, the support matrix is explicit, and the owner approves the switch.

## Historical note

On 2026-12-14 the active direction was to pause AIR work while the owner designed AIR 4, and to focus on Pfront's type/theory layer. That phase produced the checker/theory improvements merged from `arena/ed258308-pridec`. The later migration instruction changes the phase direction; it does not invalidate those improvements or the requirement to keep the legacy path honest during migration.
