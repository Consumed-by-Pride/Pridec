// ============================================================================
// pfront_cp.c3 — Copy propagation, migrated onto the shared dataflow engine
// ----------------------------------------------------------------------------
// Copy propagation is the simplest useful dataflow analysis: if x = y reaches
// a use of x (unconditionally), replace x with y. This pass ORIGINALLY
// hand-rolled a per-block name map (Map x -> node, killed on redefinition)
// and could therefore only ever see same-block copies; it also never ran
// (nothing imported it).
//
// Phase 4 migrated it onto theory_dataflow's Kildall engine: the engine now
// solves `copies` (a fifth analysis next to reaching/avail/vbusy/live --
// forward may over copy facts x = y with KILL on any redefinition of the
// target OR the source), and the pass reads its counters from the bundle's
// solved IN facts. The engine's certificate (df-cert: monotone + equation
// violations) covers this analysis exactly like the other five; the pass's
// own loop is gone. Constants are NOT copies here: `x = 5` is constfold/SCCP
// territory; a copy has an identifier source resolved to a binder. A
// redefinition of the source kills the copy, so "bit set" reads directly as
// "target still names source's value" -- forwarding a counted use cannot
// change the program's meaning. The pass stays analysis-only: it counts the
// forwardable uses; the rewrite belongs to the AIR-stage optimizer.
// ============================================================================

module pfront_cp;

import pfront_core;
import pfront_cfg;
import theory_dataflow;

alias Node  = pfront_core::PNode;
alias Nk    = pfront_core::NodeKind;
alias Arena = pfront_core::Arena;
alias Cfg   = pfront_cfg::Cfg;
alias DfBundle = theory_dataflow::DfBundle;

extern fn int printf(char* fmt, ...);

struct CopyProp
{
    Arena* arena;

    usz copies;        // copy facts the engine discovered (x = y)
    usz uses_fwd;      // uses a single reaching copy carries (forwardable)
    usz uses_own_blk;  // ... where the copy was made in the use's own block
    usz uses_cross;    // ... where the copy was made in an earlier block
    usz blocks_run;
    bool ran;          // take_bundle succeeded (the engine's copies run is ready)
}

fn void CopyProp.init(CopyProp* cp, Arena* a)
{
    cp.arena = a;
    cp.copies = 0;
    cp.uses_fwd = 0;
    cp.uses_own_blk = 0;
    cp.uses_cross = 0;
    cp.blocks_run = 0;
    cp.ran = false;
}

// Read the consumer's counters out of the solved bundle. The engine did the
// work: this is the whole migration -- no per-block map, no hand-rolled
// walk, and the reach is cross-block by construction.
fn void CopyProp.take_bundle(CopyProp* cp, DfBundle* b)
{
    if (cp == null || b == null) return;
    cp.copies = b.n_copies;
    cp.uses_fwd = b.n_cp_forwardable;
    cp.uses_own_blk = b.n_cp_local;
    cp.uses_cross = b.n_cp_cross;
    cp.blocks_run = b.n_cfg_blocks;
    cp.ran = true;
}

fn void CopyProp.report(CopyProp* cp)
{
    if (!cp.ran)
    {
        printf("  copy-prop        : not run (no dataflow bundle)\\n");
        return;
    }
    printf("  copy-prop        : %d available copies, %d forwardable uses (%d in the copy's own block, %d in a later block) -- certified by df-cert\n",
           (int)cp.copies, (int)cp.uses_fwd, (int)cp.uses_own_blk, (int)cp.uses_cross);
}
