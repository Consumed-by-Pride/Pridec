// ============================================================================
// theory_crdt.c3 — commutativity analysis: statement independence, loop
//                  reductions and the CALM/CRDT classification of accumulators
// ----------------------------------------------------------------------------
// The question this module answers is the CALM question (Hellerstein &
// Alvaro 2010): which parts of a program are *order-insensitive*? Two
// operations commute when running them in either order yields the same
// state; a loop whose iterations pairwise commute is a monotone
// accumulation — its accumulator is a CRDT (Shapiro et al. 2011) and the
// loop may be split, reordered, vectorised or run in parallel with no
// coordination. Anything that does not commute needs its program order kept.
//
// What is computed
//
//   1. EFFECT SUMMARIES. Every statement gets a set of *locations* it reads
//      and a set it writes. A location is
//          VAR(b)    a named binder (local, parameter, global, static)
//          HEAP(b)   memory reachable through binder `b` (p.x, a[i], *p, &p)
//          WORLD     everything else: the heap through a computed pointer,
//                    an impure callee, an extern, an effect operation
//      Calls consult the purity verdict written back by theory_quals
//      (NF_PURE_FN): a call to a proven-pure function only reads its
//      arguments; any other call reads and writes WORLD. `return`,
//      `break`, `continue`, `perform` are *barriers*: order is part of their
//      meaning, they conflict with every neighbour.
//
//   2. STATEMENT DEPENDENCE. Within each block, statements i < j conflict
//      when i writes something j touches (RAW), j writes something i reads
//      (WAR) or both write the same location (WAW). The transitive skeleton
//      of that relation is the block's dependence DAG; its longest chain is
//      the *critical path*, and (statements − critical path) is the slack a
//      scheduler may exploit. Adjacent statements that do not conflict may
//      be swapped: the second one is flagged NF_INDEPENDENT so a later
//      scheduler / lowering can hoist or sink it without re-deriving alias
//      facts.
//
//   3. LOOP REDUCTIONS. For every loop body, each local variable written in
//      it is classified by *how* it is written, using the CRDT lattice:
//          COUNTER    b = b ± e, b += e            (PN-counter: assoc+comm)
//          PRODUCT    b = b * e                    (assoc+comm)
//          JOIN       b = b | e, b = b & e, b ^= e (∨/∧-semilattice: ACI; ^ is
//                     assoc+comm but not idempotent — tracked as PRODUCT-like)
//          MAXMIN     if e > b then b = e          (max/min register: ACI)
//          REGISTER   b = e   (plain overwrite: last-writer-wins, order matters)
//          MIXED      several incompatible update shapes
//      and by whether it is read anywhere in the body other than in its own
//      updates (an *induction variable* is a COUNTER that is: it feeds the
//      condition or an index). The body's other effects are checked too: a
//      barrier, a WORLD write or a HEAP write make the iterations
//      non-commuting regardless of the accumulators.
//      A loop whose every written local is an ACI accumulator (or an
//      induction variable stepping by a constant) and whose body has no
//      other write is a *commutative reduction*: it is flagged NF_REDUCTION
//      and, under --lint, reported (N4230) with the accumulator list.
//
// Diagnostics
//     N4230 (--lint) loop is a commutative reduction over the listed
//                    accumulators; iterations may run in any order
//     N4231 (--lint) accumulator updated by plain assignment inside a loop
//                    whose other updates are commutative (the one thing that
//                    pins the iteration order — often `last = x`)
//
// Report line (see tests/pfront/run.sh `crdt` block)
//     crdt-commute     : %d blocks, %d stmts, %d dependences (%d raw, %d war, %d waw),
//                        %d adjacent pairs commute, critical path %d / %d
//     crdt-loops       : %d loops: %d commutative reductions, %d counting, %d ordered;
//                        accumulators %d counter, %d product, %d join, %d maxmin,
//                        %d register, %d mixed, %d induction
//
// Runs AFTER theory_quals (needs NF_PURE_FN).
// ============================================================================

module theory_crdt;

import pfront_lex;
import pfront_core;
import theory_term;
import theory_subtype;

alias Tk    = pfront_lex::TokenType;
alias Node  = pfront_core::PNode;
alias Nk    = pfront_core::NodeKind;
alias Arena = pfront_core::Arena;

extern fn void* malloc(usz size);
extern fn void* calloc(usz nmemb, usz size);
extern fn void  free(void* ptr);
extern fn int   printf(char* fmt, ...);
extern fn int   snprintf(char* buf, usz n, char* fmt, ...);

const usz CR_MAX_LOCS   = 48;     // per effect set; overflow collapses to WORLD
const usz CR_MAX_STMTS  = 512;    // per block; longer blocks are analysed in windows
const usz CR_MAX_ACCS   = 64;     // accumulators tracked per loop
const int CR_MAX_DEPTH  = 200;

// ── Locations ───────────────────────────────────────────────────────────
enum LocKind : char { L_VAR, L_HEAP, L_WORLD }

struct Loc
{
    LocKind kind;
    Node*   key;      // binder for VAR / HEAP; null for WORLD (or HEAP via unknown base)
}

struct Eff
{
    Loc[CR_MAX_LOCS] reads;
    Loc[CR_MAX_LOCS] writes;
    usz  n_reads;
    usz  n_writes;
    bool barrier;      // return/break/continue/perform/asm: fixes order
    bool overflow;     // too many locations: treated as WORLD read+write
}

// CRDT classes of an accumulator (a join-semilattice: merge is `max`)
enum Crdt : char
{
    C_NONE,       // never updated (not an accumulator)
    C_COUNTER,    // + -          associative, commutative
    C_PRODUCT,    // * ^          associative, commutative, not idempotent
    C_JOIN,       // | &          associative, commutative, idempotent
    C_MAXMIN,     // guarded copy associative, commutative, idempotent
    C_MIXED,      // several commutative shapes on one variable (still commutes only if they are the same monoid — they are not)
    C_REGISTER    // plain assignment: last writer wins, order-sensitive
}

struct Acc
{
    Node* binder;
    Crdt  cls;
    int   n_updates;
    int   n_other_reads;   // reads outside its own update statements
    bool  induction;       // COUNTER stepped by a literal and read elsewhere
    Node* first_update;
    Tk    op;              // normalised operator of the updates (+/- → PLUS, * → STAR, ^, |, &, > → GT, < → LT); MIXED if they differ
    bool  self_ref;        // some update reads the variable itself in a non-fold shape (x = f(x))
    Node* guard_if;        // MAXMIN: the `if` whose condition is part of the update
}

struct CrdtAnalysis
{
    Arena* arena;
    pfront_core::DiagBag*  diags;
    pfront_core::Interner* interner;
    char*  file;

    Eff*   effs;             // CR_MAX_STMTS scratch summaries for the current block
    int*   cp;               // critical-path dp per statement
    Acc*   accs;             // per-loop accumulator table
    usz    n_accs;
    Node*  cur_loop_body;
    Node*  cur_update;       // statement whose rhs is being scanned (self-reads are not "other" reads)

    // census
    usz n_blocks, n_stmts, n_edges, n_raw, n_war, n_waw, n_adjacent, n_commute;
    usz sum_cp, sum_len;
    usz n_loops, n_reductions, n_ordered, n_counting;
    usz n_c_counter, n_c_product, n_c_join, n_c_maxmin, n_c_register, n_c_mixed, n_induction;
    usz n_flag_indep, n_flag_red;
    usz n_n4230, n_n4231;
    usz n_calls_pure, n_calls_world;
    usz n_sched_moved, n_sched_saved, n_sched_blocked;
    usz n_red_split;

    // the NF_REDUCTION consumer (unroll-by-2 + accumulator split): off unless
    // the pipeline runs optimizing — the census pins the ANALYSIS view, the
    // transform belongs to -O builds.
    bool split_enabled;

    // ident-relink scratch for the transform's clones: idents whose `resolved`
    // is rel_from[r] are re-spelled to rel_to_name[r] / rel_to[r] / sym=null.
    Node*[16] rel_from;
    Node*[16] rel_to;
    uint[16]  rel_to_name;
    usz      rel_n;
}

fn void CrdtAnalysis.init(CrdtAnalysis* c, Arena* a)
{
    c.arena = a; c.diags = null; c.interner = null; c.file = null;
    c.effs = (Eff*)calloc(CR_MAX_STMTS, Eff::size);
    c.cp   = (int*)calloc(CR_MAX_STMTS, int::size);
    c.accs = (Acc*)calloc(CR_MAX_ACCS, Acc::size);
    c.n_accs = 0; c.cur_loop_body = null; c.cur_update = null;
    c.n_blocks = 0; c.n_stmts = 0; c.n_edges = 0; c.n_raw = 0; c.n_war = 0; c.n_waw = 0;
    c.n_adjacent = 0; c.n_commute = 0; c.sum_cp = 0; c.sum_len = 0;
    c.n_loops = 0; c.n_reductions = 0; c.n_ordered = 0; c.n_counting = 0;
    c.n_c_counter = 0; c.n_c_product = 0; c.n_c_join = 0; c.n_c_maxmin = 0; c.n_c_register = 0; c.n_c_mixed = 0; c.n_induction = 0;
    c.n_flag_indep = 0; c.n_flag_red = 0; c.n_n4230 = 0; c.n_n4231 = 0;
    c.n_calls_pure = 0; c.n_calls_world = 0;
    c.n_sched_moved = 0; c.n_sched_saved = 0; c.n_sched_blocked = 0;
    c.n_red_split = 0; c.split_enabled = false; c.rel_n = 0;
}

fn void CrdtAnalysis.attach(CrdtAnalysis* c, pfront_core::DiagBag* d, pfront_core::Interner* it, char* file)
{
    c.diags = d; c.interner = it; c.file = file;
}

fn void CrdtAnalysis.destroy(CrdtAnalysis* c)
{
    if (c.effs != null) { free((void*)c.effs); c.effs = null; }
    if (c.cp != null) { free((void*)c.cp); c.cp = null; }
    if (c.accs != null) { free((void*)c.accs); c.accs = null; }
}

fn char* CrdtAnalysis.name(CrdtAnalysis* c, Node* binder)
{
    if (binder == null || c.interner == null) { return "_"; }
    uint id = binder.name_id != 0 ? binder.name_id : (binder.child_count > 0 && binder.children[0] != null ? binder.children[0].name_id : 0);
    if (id == 0) { return "_"; }
    char* s = c.interner.text(id);
    return s == null ? "_" : s;
}

fn char* CrdtAnalysis.msgbuf(CrdtAnalysis* c)
{
    return (char*)c.arena.alloc(512, 1);
}

// ── Effect sets ─────────────────────────────────────────────────────────
fn void eff_clear(Eff* e)
{
    e.n_reads = 0; e.n_writes = 0; e.barrier = false; e.overflow = false;
}

fn bool loc_eq(Loc a, Loc b)
{
    return a.kind == b.kind && a.key == b.key;
}

fn void eff_read(Eff* e, LocKind k, Node* key)
{
    if (e.overflow) { return; }
    Loc l; l.kind = k; l.key = key;
    if (k == LocKind.L_HEAP && key == null) { l.kind = LocKind.L_WORLD; }
    for (usz i = 0; i < e.n_reads; i++) { if (loc_eq(e.reads[i], l)) { return; } }
    if (e.n_reads >= CR_MAX_LOCS) { e.overflow = true; return; }
    e.reads[e.n_reads] = l; e.n_reads = e.n_reads + 1;
}

fn void eff_write(Eff* e, LocKind k, Node* key)
{
    if (e.overflow) { return; }
    Loc l; l.kind = k; l.key = key;
    if (k == LocKind.L_HEAP && key == null) { l.kind = LocKind.L_WORLD; }
    for (usz i = 0; i < e.n_writes; i++) { if (loc_eq(e.writes[i], l)) { return; } }
    if (e.n_writes >= CR_MAX_LOCS) { e.overflow = true; return; }
    e.writes[e.n_writes] = l; e.n_writes = e.n_writes + 1;
}

fn void eff_union(Eff* into, Eff* from)
{
    if (from.barrier) { into.barrier = true; }
    if (from.overflow) { into.overflow = true; return; }
    for (usz i = 0; i < from.n_reads; i++)  { eff_read(into, from.reads[i].kind, from.reads[i].key); }
    for (usz i = 0; i < from.n_writes; i++) { eff_write(into, from.writes[i].kind, from.writes[i].key); }
}

fn bool is_global_binder(Node* b)
{
    if (b == null) { return false; }
    if (b.kind == Nk.N_DECL_STATIC) { return true; }
    Node* p = b.parent;
    if (p != null && p.kind == Nk.N_DECL_STATIC) { return true; }
    if (b.kind == Nk.N_DECL_LET || b.kind == Nk.N_PAT_IDENT)
    {
        while (p != null)
        {
            if (p.kind == Nk.N_DECL_FN || p.kind == Nk.N_EXPR_LAMBDA) { return false; }
            p = p.parent;
        }
        return true;
    }
    return false;
}

// Do two locations possibly denote overlapping memory?
//   WORLD   ~ WORLD, every HEAP, every global VAR, every address-taken VAR
//   HEAP(b) ~ HEAP(b), WORLD, and HEAP(b') when either binder may hold an alias
//             — without points-to we say two different named pointer bases
//             may alias unless both are locals whose address is never taken
//             AND neither is a pointer initialised from the other. We keep it
//             simple and sound: distinct binders are treated as *may alias*
//             only if at least one is a parameter or global (the usual
//             sources of aliasing); two distinct locals do not alias.
//   VAR(b)  ~ VAR(b); VAR(b) with NF_ADDR_TAKEN ~ HEAP(b) and WORLD
fn bool var_is_local(Node* b)
{
    if (b == null) { return false; }
    if (b.kind == Nk.N_DECL_PARAM) { return false; }
    Node* p = b.parent;
    if (p != null && p.kind == Nk.N_DECL_PARAM) { return false; }
    return !is_global_binder(b);
}

fn bool loc_overlap(Loc a, Loc b)
{
    if (a.kind == LocKind.L_WORLD || b.kind == LocKind.L_WORLD)
    {
        Loc o = a.kind == LocKind.L_WORLD ? b : a;
        if (o.kind == LocKind.L_WORLD) { return true; }
        if (o.kind == LocKind.L_HEAP) { return true; }
        // VAR: globals live in the world; address-taken locals too
        if (is_global_binder(o.key)) { return true; }
        return o.key != null && (o.key.flags & pfront_core::NF_ADDR_TAKEN) != 0;
    }
    if (a.kind == LocKind.L_HEAP && b.kind == LocKind.L_HEAP)
    {
        if (a.key == b.key) { return true; }
        // distinct bases: may alias unless both are plain locals
        return !(var_is_local(a.key) && var_is_local(b.key));
    }
    if (a.kind == LocKind.L_VAR && b.kind == LocKind.L_VAR) { return a.key == b.key; }
    // VAR vs HEAP
    Loc v = a.kind == LocKind.L_VAR ? a : b;
    Loc h = a.kind == LocKind.L_VAR ? b : a;
    if (v.key == null) { return true; }
    if ((v.key.flags & pfront_core::NF_ADDR_TAKEN) != 0) { return true; }
    // a global variable may be reached through any pointer
    if (is_global_binder(v.key) && !var_is_local(h.key)) { return true; }
    return false;
}

// kinds of conflict between an earlier statement a and a later statement b
const int DEP_RAW = 1;
const int DEP_WAR = 2;
const int DEP_WAW = 4;

fn int eff_conflict(Eff* a, Eff* b)
{
    if (a.barrier || b.barrier) { return DEP_RAW | DEP_WAR | DEP_WAW; }
    if (a.overflow || b.overflow)
    {
        // overflow = reads+writes WORLD
        Eff* other = a.overflow ? b : a;
        if (other.overflow) { return DEP_RAW | DEP_WAR | DEP_WAW; }
        Loc w; w.kind = LocKind.L_WORLD; w.key = null;
        int d = 0;
        for (usz i = 0; i < other.n_reads; i++)  { if (loc_overlap(w, other.reads[i]))  { d = d | DEP_RAW; } }
        for (usz i = 0; i < other.n_writes; i++) { if (loc_overlap(w, other.writes[i])) { d = d | DEP_WAW | DEP_WAR; } }
        return d;
    }
    int dep = 0;
    for (usz i = 0; i < a.n_writes; i++)
    {
        for (usz j = 0; j < b.n_reads; j++)  { if (loc_overlap(a.writes[i], b.reads[j]))  { dep = dep | DEP_RAW; break; } }
        for (usz j = 0; j < b.n_writes; j++) { if (loc_overlap(a.writes[i], b.writes[j])) { dep = dep | DEP_WAW; break; } }
    }
    for (usz i = 0; i < b.n_writes; i++)
    {
        for (usz j = 0; j < a.n_reads; j++) { if (loc_overlap(b.writes[i], a.reads[j])) { dep = dep | DEP_WAR; break; } }
    }
    return dep;
}

// ── Effect collection ───────────────────────────────────────────────────
// base identifier of an lvalue chain: p.x[i].y → p ; *p → p (through=true)
fn Node* lvalue_base(Node* e, bool* through)
{
    *through = false;
    int guard = 0;
    while (e != null && guard < 64)
    {
        guard = guard + 1;
        switch (e.kind)
        {
            case Nk.N_EXPR_FIELD:
            case Nk.N_EXPR_INDEX:
            case Nk.N_EXPR_SLICE:
            case Nk.N_EXPR_DEREF:
                *through = true;
                e = e.child_count > 0 ? e.children[0] : null; break;
            case Nk.N_EXPR_CAST:
            case Nk.N_EXPR_UNSAFE:
                e = e.child_count > 0 ? e.children[0] : null; break;
            default:
                return e;
        }
    }
    return e;
}

fn Node* base_binder(Node* base)
{
    if (base == null) { return null; }
    if (base.kind == Nk.N_EXPR_IDENT || base.kind == Nk.N_EXPR_PATH) { return base.resolved; }
    if (base.kind == Nk.N_EXPR_SELF) { return base.resolved; }
    return null;
}

fn void CrdtAnalysis.note_write_lhs(CrdtAnalysis* c, Eff* e, Node* lhs, int depth)
{
    bool through = false;
    Node* base = lvalue_base(lhs, &through);
    Node* b = base_binder(base);
    if (base == null) { eff_write(e, LocKind.L_WORLD, null); return; }
    if (b == null)
    {
        // write through a computed pointer: the world
        eff_write(e, LocKind.L_WORLD, null);
        c.collect(e, base, depth + 1);
    }
    else if (through)
    {
        eff_read(e, LocKind.L_VAR, b);
        eff_write(e, LocKind.L_HEAP, b);
    }
    else
    {
        eff_write(e, LocKind.L_VAR, b);
    }
    // index / field-chain sub-expressions are reads
    Node* w = lhs;
    int guard = 0;
    while (w != null && w != base && guard < 64)
    {
        guard = guard + 1;
        for (usz i = 1; i < w.child_count; i++) { c.collect(e, w.children[i], depth + 1); }
        w = w.child_count > 0 ? w.children[0] : null;
    }
}

fn bool callee_is_pure(Node* callee_decl)
{
    if (callee_decl == null) { return false; }
    if ((callee_decl.flags & pfront_core::NF_PURE_FN) != 0) { return true; }
    // constructors are pure
    return callee_decl.kind == Nk.N_DECL_VARIANT || callee_decl.kind == Nk.N_DECL_STRUCT
        || callee_decl.kind == Nk.N_DECL_ENUM || callee_decl.kind == Nk.N_DECL_NEWTYPE;
}

fn void CrdtAnalysis.note_call(CrdtAnalysis* c, Eff* e, Node* call, int depth)
{
    Node* callee_decl = null;
    usz first_arg = 0;
    if (call.kind == Nk.N_EXPR_CALL)
    {
        Node* f = call.child_count > 0 ? call.children[0] : null;
        if (f != null && (f.kind == Nk.N_EXPR_IDENT || f.kind == Nk.N_EXPR_PATH)) { callee_decl = f.resolved; }
        else if (f != null) { c.collect(e, f, depth + 1); }   // computed callee: also an unknown call
        first_arg = 1;
    }
    else
    {
        callee_decl = call.resolved;
        first_arg = 0;
    }
    bool pure = callee_is_pure(callee_decl);
    if (pure) { c.n_calls_pure = c.n_calls_pure + 1; }
    else
    {
        c.n_calls_world = c.n_calls_world + 1;
        eff_read(e, LocKind.L_WORLD, null);
        eff_write(e, LocKind.L_WORLD, null);
    }
    for (usz i = first_arg; i < call.child_count; i++)
    {
        Node* a = call.children[i];
        if (a == null) { continue; }
        if (a.kind == Nk.N_EXPR_REF && !pure)
        {
            // `&x` / `&mut x` handed to an impure callee: x may be written
            bool through = false;
            Node* base = lvalue_base(a.child_count > 0 ? a.children[0] : null, &through);
            Node* b = base_binder(base);
            if (b != null) { eff_read(e, LocKind.L_VAR, b); eff_write(e, LocKind.L_HEAP, b); if (!through) { eff_write(e, LocKind.L_VAR, b); } }
            else { eff_write(e, LocKind.L_WORLD, null); }
            continue;
        }
        c.collect(e, a, depth + 1);
    }
}

fn void CrdtAnalysis.bind_pattern(CrdtAnalysis* c, Eff* e, Node* pat, int depth)
{
    if (pat == null || depth > CR_MAX_DEPTH) { return; }
    if (pat.kind == Nk.N_PAT_IDENT) { eff_write(e, LocKind.L_VAR, pat); return; }
    for (usz i = 0; i < pat.child_count; i++) { c.bind_pattern(e, pat.children[i], depth + 1); }
}

// reads + writes of an arbitrary node (statement or expression)
fn void CrdtAnalysis.collect(CrdtAnalysis* c, Eff* e, Node* n, int depth)
{
    if (n == null || depth > CR_MAX_DEPTH) { return; }
    if (e.overflow) { return; }
    switch (n.kind)
    {
        case Nk.N_EXPR_IDENT:
        case Nk.N_EXPR_PATH:
        case Nk.N_EXPR_SELF:
        {
            Node* b = n.resolved;
            if (b == null) { return; }
            if (b.kind == Nk.N_DECL_FN || b.kind == Nk.N_DECL_VARIANT || b.kind == Nk.N_DECL_STRUCT
                || b.kind == Nk.N_DECL_ENUM || b.kind == Nk.N_DECL_EXTERN_FN || b.kind == Nk.N_DECL_NEWTYPE) { return; }
            eff_read(e, LocKind.L_VAR, b);
            if (c.cur_loop_body != null) { c.note_acc_read(b, n); }
            return;
        }
        case Nk.N_EXPR_FIELD:
        case Nk.N_EXPR_INDEX:
        case Nk.N_EXPR_SLICE:
        case Nk.N_EXPR_DEREF:
        {
            bool through = false;
            Node* base = lvalue_base(n, &through);
            Node* b = base_binder(base);
            if (b == null) { eff_read(e, LocKind.L_WORLD, null); c.collect(e, base, depth + 1); }
            else { eff_read(e, LocKind.L_VAR, b); eff_read(e, LocKind.L_HEAP, b); if (c.cur_loop_body != null) { c.note_acc_read(b, base); } }
            Node* w = n;
            int guard = 0;
            while (w != null && w != base && guard < 64)
            {
                guard = guard + 1;
                for (usz i = 1; i < w.child_count; i++) { c.collect(e, w.children[i], depth + 1); }
                w = w.child_count > 0 ? w.children[0] : null;
            }
            return;
        }
        case Nk.N_EXPR_REF:
        {
            // taking an address: the object is read now, and may be reached later
            Node* in = n.child_count > 0 ? n.children[0] : null;
            bool through = false;
            Node* base = lvalue_base(in, &through);
            Node* b = base_binder(base);
            if (b != null)
            {
                eff_read(e, LocKind.L_VAR, b); eff_read(e, LocKind.L_HEAP, b);
                if ((n.flags & pfront_core::NF_MUT) != 0) { eff_write(e, LocKind.L_HEAP, b); }
            }
            else { eff_read(e, LocKind.L_WORLD, null); }
            for (usz i = 0; in != null && i < in.child_count; i++) { if (i > 0 || in.kind == Nk.N_EXPR_CALL) { c.collect(e, in.children[i], depth + 1); } }
            return;
        }
        case Nk.N_STMT_ASSIGN:
        case Nk.N_STMT_COMPOUND_ASSIGN:
        case Nk.N_EXPR_ASSIGN:
        {
            Node* lhs = n.child_count > 0 ? n.children[0] : null;
            if (lhs != null) { c.note_write_lhs(e, lhs, depth); }
            if (n.kind == Nk.N_STMT_COMPOUND_ASSIGN && lhs != null)
            {
                // `x += e` reads x too
                bool through = false;
                Node* base = lvalue_base(lhs, &through);
                Node* b = base_binder(base);
                if (b != null) { eff_read(e, LocKind.L_VAR, b); if (through) { eff_read(e, LocKind.L_HEAP, b); } }
            }
            for (usz i = 1; i < n.child_count; i++) { c.collect(e, n.children[i], depth + 1); }
            return;
        }
        case Nk.N_DECL_LET:
        {
            for (usz i = 0; i < n.child_count; i++)
            {
                Node* ch = n.children[i];
                if (ch == null) { continue; }
                if (pfront_core::is_pattern(ch.kind)) { c.bind_pattern(e, ch, depth + 1); }
                else if (!pfront_core::is_type(ch.kind)) { c.collect(e, ch, depth + 1); }
            }
            return;
        }
        case Nk.N_EXPR_CALL:
        case Nk.N_EXPR_METHOD:
            c.note_call(e, n, depth);
            return;
        case Nk.N_STMT_RETURN:
        case Nk.N_STMT_BREAK:
        case Nk.N_STMT_CONTINUE:
        case Nk.N_EXPR_PERFORM:
        case Nk.N_EXPR_ASM:
            e.barrier = true;
            for (usz i = 0; i < n.child_count; i++) { c.collect(e, n.children[i], depth + 1); }
            return;
        case Nk.N_EXPR_ALLOC:
            // allocation reads the allocator state; two allocations commute
            eff_read(e, LocKind.L_WORLD, null);
            for (usz i = 0; i < n.child_count; i++) { c.collect(e, n.children[i], depth + 1); }
            return;
        case Nk.N_EXPR_LAMBDA:
            // creating a closure reads its captures; calling it is a call
            for (usz i = 0; i < n.child_count; i++) { c.collect(e, n.children[i], depth + 1); }
            return;
        case Nk.N_EXPR_HANDLE:
            // installing a handler is control: keep its order
            e.barrier = true;
            for (usz i = 0; i < n.child_count; i++) { c.collect(e, n.children[i], depth + 1); }
            return;
        case Nk.N_EXPR_FOR:
        {
            // `for pat in it body`: the pattern binds fresh names
            for (usz i = 0; i < n.child_count; i++)
            {
                Node* ch = n.children[i];
                if (ch == null) { continue; }
                if (pfront_core::is_pattern(ch.kind)) { c.bind_pattern(e, ch, depth + 1); }
                else { c.collect(e, ch, depth + 1); }
            }
            return;
        }
        default:
            break;
    }
    if (pfront_core::is_type(n.kind)) { return; }
    for (usz i = 0; i < n.child_count; i++) { c.collect(e, n.children[i], depth + 1); }
}

// ── Block dependence ────────────────────────────────────────────────────
fn void CrdtAnalysis.analyse_block(CrdtAnalysis* c, Node* blk)
{
    // statements are the block's direct children that are not types/patterns
    usz n = blk.child_count;
    if (n < 2) { return; }
    usz start = 0;
    while (start < n)
    {
        usz len = n - start;
        if (len > CR_MAX_STMTS) { len = CR_MAX_STMTS; }
        c.analyse_window(blk, start, len);
        start = start + len;
    }
}

// ── Dependence-driven sinking (the NF_INDEPENDENT consumer) ─────────────
// A statement the window proved to commute with its predecessor is a HINT;
// this pass turns the hint into reordering: a plain assignment to a local
// whose value is not read until several statements later sinks toward its
// first use, one conflict-checked swap at a time. Each swap shortens the
// defined local's live range by one statement, which is fewer overlapping
// temporaries for lowering and register allocation.
//
// What may move: `x = e` where x is a local variable (not a parameter, not
// through a pointer), e is free of world effects (no impure calls, no alloc,
// no perform/asm/handle), and the statement raised no barrier. Deliberately
// NOT movable: `let` declarations. Sound they would be (the declaration
// travels with its slot and any read between old and new position is a RAW
// conflict), but statement order is observable in the AST dump, and the TRS
// structural tests grep declaration ranges in source order — reordering
// declarations would rewrite three green tests for one saved live-range
// statement. Assigns are invisible to those tests and carry the same win.
// What a moved statement may pass: any statement whose effect set does not
// conflict with its own -- control flow included, because a body containing
// return/break/continue/handle already sets the barrier bit on its
// container's effect set, and a conditional write of the same location is a
// WAW. A defer never moves and nothing moves past one: scope-exit hooks pin
// order.
//
// Soundness: every swap is of ADJACENT statements with eff_conflict == 0,
// which is symmetric (RAW/WAR/WAW both directions), and the moved statement
// has no world effects of its own, so the two orders are indistinguishable.
fn bool eff_has_world(Eff* e)
{
    for (usz i = 0; i < e.n_reads; i++)  { if (e.reads[i].kind  == LocKind.L_WORLD) { return true; } }
    for (usz i = 0; i < e.n_writes; i++) { if (e.writes[i].kind == LocKind.L_WORLD) { return true; } }
    return false;
}

// Does this subtree READ the binder (any occurrence; an intervening write of
// the same binder is a WAW conflict anyway, so over-counting writes as reads
// only loses scheduling opportunities, never soundness)?
fn bool CrdtAnalysis.sched_reads_binder(CrdtAnalysis* c, Node* n, Node* binder, int depth)
{
    if (n == null || binder == null || depth > CR_MAX_DEPTH) { return false; }
    if (n.kind == Nk.N_EXPR_IDENT || n.kind == Nk.N_EXPR_PATH || n.kind == Nk.N_EXPR_SELF)
    {
        return n.resolved == binder;
    }
    for (usz i = 0; i < n.child_count; i++)
    {
        if (c.sched_reads_binder(n.children[i], binder, depth + 1)) { return true; }
    }
    return false;
}

fn usz CrdtAnalysis.first_read_of(CrdtAnalysis* c, Node* binder, Node* blk, usz start, usz from, usz len)
{
    for (usz k = from; k < len; k++)
    {
        Node* st = blk.children[start + k];
        if (st != null && c.sched_reads_binder(st, binder, 0)) { return k; }
    }
    return len;   // never read inside the window
}

fn void CrdtAnalysis.schedule_window(CrdtAnalysis* c, Node* blk, usz start, usz len)
{
    for (usz i = 0; i + 1 < len; i++)
    {
        Node* s = blk.children[start + i];
        if (s == null) { continue; }
        // Candidate shape: a plain local assign only (see the note above for
        // why `let` declarations stay put).
        Node* b = null;                          // the defined binder
        if (s.kind == Nk.N_STMT_ASSIGN)
        {
            Node* lhs = s.child_count > 0 ? s.children[0] : null;
            if (lhs == null || lhs.kind != Nk.N_EXPR_IDENT) { continue; }   // plain local target only
            b = lhs.resolved;
        }
        else { continue; }
        if (b == null || !var_is_local(b)) { continue; }
        // Entry ticket: the statement commutes with its PREDECESSOR -- the same
        // predicate the DAG pass below encodes as NF_INDEPENDENT (flags are
        // cleared during collection and recomputed on the scheduled order, so
        // the scheduler derives it here from the effect sets directly).
        Eff* es = &c.effs[i];
        if (i > 0 && eff_conflict(&c.effs[i - 1], es) != 0) { continue; }
        if (es.barrier || es.overflow || eff_has_world(es)) { continue; }   // s's own effect set (slot i before any swap)
        usz dest = c.first_read_of(b, blk, start, i + 1, len);
        if (dest >= len) { continue; }            // never read in-window: dead-store territory, not reordering
        if (dest <= i + 2) { continue; }          // need at least two stmts between def and use for a win
        // Bubble-sink toward the first use. `cur` is s's CURRENT slot; each
        // accepted swap exchanges s with the statement at cur+1 and moves the
        // effect sets with the statements, so children and effs stay in sync.
        // The reader's index does not move (the shuffled range is [i..dest]),
        // so `dest` stays the stop line throughout.
        usz cur = i;
        for (usz j = i + 1; j < dest; j++)
        {
            Node* nx = blk.children[start + j];
            if (nx == null || nx.kind == Nk.N_STMT_DEFER) { break; }
            if (eff_conflict(&c.effs[cur], &c.effs[j]) != 0) { c.n_sched_blocked = c.n_sched_blocked + 1; break; }
            Node* tmp = blk.children[start + cur];
            blk.set_child(start + cur, blk.children[start + j]);
            blk.set_child(start + j, tmp);
            Eff te = c.effs[cur];
            c.effs[cur] = c.effs[j];
            c.effs[j] = te;
            cur = j;
            c.n_sched_moved = c.n_sched_moved + 1;
        }
        c.n_sched_saved = c.n_sched_saved + (cur - i);
    }
}

fn void CrdtAnalysis.analyse_window(CrdtAnalysis* c, Node* blk, usz start, usz len)
{
    for (usz i = 0; i < len; i++)
    {
        Eff* e = &c.effs[i];
        eff_clear(e);
        Node* s = blk.children[start + i];
        if (s == null) { continue; }
        s.flags = s.flags & ~pfront_core::NF_INDEPENDENT;
        c.collect(e, s, 0);
    }
    // Reorder FIRST: the DAG, the adjacent-pair flags and the critical path
    // below are computed on the SCHEDULED order, so NF_INDEPENDENT describes
    // the program the consumer actually sees.
    c.schedule_window(blk, start, len);
    c.n_blocks = c.n_blocks + 1;
    c.n_stmts = c.n_stmts + len;
    // dependence DAG + critical path (longest chain, in statements)
    int best = 0;
    for (usz j = 0; j < len; j++)
    {
        int longest = 0;
        bool any_dep = false;
        for (usz i = 0; i < j; i++)
        {
            int d = eff_conflict(&c.effs[i], &c.effs[j]);
            if (d == 0) { continue; }
            any_dep = true;
            c.n_edges = c.n_edges + 1;
            if ((d & DEP_RAW) != 0) { c.n_raw = c.n_raw + 1; }
            if ((d & DEP_WAR) != 0) { c.n_war = c.n_war + 1; }
            if ((d & DEP_WAW) != 0) { c.n_waw = c.n_waw + 1; }
            if (c.cp[i] > longest) { longest = c.cp[i]; }
        }
        c.cp[j] = longest + 1;
        if (c.cp[j] > best) { best = c.cp[j]; }
        if (j > 0)
        {
            c.n_adjacent = c.n_adjacent + 1;
            int adj = eff_conflict(&c.effs[j - 1], &c.effs[j]);
            if (adj == 0)
            {
                c.n_commute = c.n_commute + 1;
                Node* s = blk.children[start + j];
                if (s != null) { s.flags = s.flags | pfront_core::NF_INDEPENDENT; c.n_flag_indep = c.n_flag_indep + 1; }
            }
        }
        (void)any_dep;
    }
    c.sum_cp = c.sum_cp + (usz)best;
    c.sum_len = c.sum_len + len;
}

// ── Loop reductions ─────────────────────────────────────────────────────
// True when the accumulator binder's declared type is a float (f32/f64).
// Float reassociation changes results, so such accumulators are excluded.
fn bool acc_is_float(Node* binder)
{
    if (binder == null) { return false; }
    // the declared type rides on the binder (`type_ann`) or on its let
    if (is_float_ty_name(binder.type_ann)) { return true; }
    Node* p = binder.parent;
    if (p != null && p.kind == Nk.N_DECL_LET && is_float_ty_name(p.type_ann)) { return true; }
    // fall back to the `: type` child form
    for (usz i = 0; i < binder.child_count; i++)
    {
        Node* ch = binder.children[i];
        if (ch != null && is_float_ty_name(ch)) { return true; }
        if (ch != null && ch.kind != Nk.N_EXPR_INT) { for (usz j = 0; j < ch.child_count; j++) { if (is_float_ty_name(ch.children[j])) { return true; } } }
    }
    return false;
}

fn bool is_float_ty_name(Node* t)
{
    if (t == null || t.kind != Nk.N_TY_NAME) { return false; }
    return theory_subtype::ast_type_name_is(t, "f64", 3) || theory_subtype::ast_type_name_is(t, "f32", 3)
        || theory_subtype::ast_type_name_is(t, "float", 5);
}

fn Acc* CrdtAnalysis.acc_for(CrdtAnalysis* c, Node* b, bool create)
{
    for (usz i = 0; i < c.n_accs; i++) { if (c.accs[i].binder == b) { return &c.accs[i]; } }
    if (!create || c.n_accs >= CR_MAX_ACCS) { return null; }
    Acc* a = &c.accs[c.n_accs];
    c.n_accs = c.n_accs + 1;
    a.binder = b; a.cls = Crdt.C_NONE; a.n_updates = 0; a.n_other_reads = 0; a.induction = false; a.first_update = null; a.guard_if = null; a.self_ref = false; a.op = Tk.TOKEN_EOF;
    return a;
}

// a read of binder b while scanning a loop body; reads inside b's own update
// statement (`b = b + e`) are not "other" reads
fn void CrdtAnalysis.note_acc_read(CrdtAnalysis* c, Node* b, Node* at)
{
    if (b == null || !var_is_local(b)) { return; }
    Acc* a = c.acc_for(b, false);
    if (a == null) { return; }
    if (c.cur_update != null)
    {
        Node* p = at;
        int guard = 0;
        while (p != null && guard < 64) { if (p == c.cur_update) { return; } p = p.parent; guard = guard + 1; }
    }
    a.n_other_reads = a.n_other_reads + 1;
}

fn Crdt op_class(Tk op)
{
    switch (op)
    {
        case Tk.TOKEN_PLUS: case Tk.TOKEN_MINUS: case Tk.TOKEN_PLUSEQ: case Tk.TOKEN_MINUSEQ: return Crdt.C_COUNTER;
        case Tk.TOKEN_STAR: case Tk.TOKEN_STAREQ: case Tk.TOKEN_XOR: case Tk.TOKEN_XOREQ:       return Crdt.C_PRODUCT;
        case Tk.TOKEN_PIPE: case Tk.TOKEN_AMP: case Tk.TOKEN_PIPEEQ: case Tk.TOKEN_AMPEQ:       return Crdt.C_JOIN;
        default: return Crdt.C_REGISTER;
    }
}

// the monoid an update belongs to; two updates of one variable only commute
// with each other when they are in the SAME monoid (`h ^= b; h *= P` is FNV,
// not a fold; `x |= a; x &= b` is not either)
fn Tk norm_op(Tk op)
{
    switch (op)
    {
        case Tk.TOKEN_PLUS: case Tk.TOKEN_MINUS: case Tk.TOKEN_PLUSEQ: case Tk.TOKEN_MINUSEQ: return Tk.TOKEN_PLUS;
        case Tk.TOKEN_STAR: case Tk.TOKEN_STAREQ: return Tk.TOKEN_STAR;
        case Tk.TOKEN_XOR: case Tk.TOKEN_XOREQ:   return Tk.TOKEN_XOR;
        case Tk.TOKEN_PIPE: case Tk.TOKEN_PIPEEQ: return Tk.TOKEN_PIPE;
        case Tk.TOKEN_AMP: case Tk.TOKEN_AMPEQ:   return Tk.TOKEN_AMP;
        case Tk.TOKEN_GT: case Tk.TOKEN_GTEQ:     return Tk.TOKEN_GT;
        case Tk.TOKEN_LT: case Tk.TOKEN_LTEQ:     return Tk.TOKEN_LT;
        default: return op;
    }
}

fn Crdt crdt_join(Crdt a, Crdt b)
{
    if (a == Crdt.C_NONE) { return b; }
    if (b == Crdt.C_NONE) { return a; }
    if (a == b) { return a; }
    if (a == Crdt.C_REGISTER || b == Crdt.C_REGISTER) { return Crdt.C_REGISTER; }
    return Crdt.C_MIXED;
}

fn char* crdt_name(Crdt k)
{
    switch (k)
    {
        case Crdt.C_COUNTER:  return "counter (+/-)";
        case Crdt.C_PRODUCT:  return "product (*/^)";
        case Crdt.C_JOIN:     return "join (|/&)";
        case Crdt.C_MAXMIN:   return "max/min register";
        case Crdt.C_MIXED:    return "mixed operators (not one monoid)";
        case Crdt.C_REGISTER: return "last-writer-wins register";
        default:              return "none";
    }
}

fn bool is_literal(Node* e)
{
    if (e == null) { return false; }
    switch (e.kind)
    {
        case Nk.N_EXPR_INT: case Nk.N_EXPR_FLOAT: case Nk.N_EXPR_BOOL: case Nk.N_EXPR_CHAR: return true;
        case Nk.N_EXPR_CAST: return e.child_count > 0 && is_literal(e.children[0]);
        default: return false;
    }
}

// structural equality of two side-effect-free expressions
fn bool expr_equal(Node* a, Node* b, int depth)
{
    if (a == null || b == null) { return a == b; }
    if (depth > 32 || a.kind != b.kind || a.child_count != b.child_count) { return false; }
    switch (a.kind)
    {
        case Nk.N_EXPR_IDENT: case Nk.N_EXPR_PATH: return a.resolved != null && a.resolved == b.resolved;
        case Nk.N_EXPR_INT: case Nk.N_EXPR_CHAR: case Nk.N_EXPR_BOOL: return a.p.ival == b.p.ival;
        case Nk.N_EXPR_BINARY: case Nk.N_EXPR_UNARY: if (a.p.op != b.p.op) { return false; } break;
        case Nk.N_EXPR_FIELD: if (a.name_id != b.name_id) { return false; } break;
        case Nk.N_EXPR_CALL: case Nk.N_EXPR_METHOD: case Nk.N_EXPR_ALLOC: case Nk.N_EXPR_LAMBDA: return false;
        default: break;
    }
    for (usz i = 0; i < a.child_count; i++) { if (!expr_equal(a.children[i], b.children[i], depth + 1)) { return false; } }
    return true;
}

// does expression `e` mention binder b?
fn bool mentions(Node* e, Node* b, int depth)
{
    if (e == null || depth > CR_MAX_DEPTH) { return false; }
    if ((e.kind == Nk.N_EXPR_IDENT || e.kind == Nk.N_EXPR_PATH) && e.resolved == b) { return true; }
    for (usz i = 0; i < e.child_count; i++) { if (mentions(e.children[i], b, depth + 1)) { return true; } }
    return false;
}

// classify one update statement of a local variable
fn void CrdtAnalysis.classify_update(CrdtAnalysis* c, Node* stmt, Node* lhs_binder, Node* rhs, Tk compound_op, bool guarded_copy, Node* guard_if, Tk guard_op)
{
    Acc* a = c.acc_for(lhs_binder, true);
    if (a == null) { return; }
    if (guarded_copy) { a.guard_if = guard_if; }
    a.n_updates = a.n_updates + 1;
    if (a.first_update == null) { a.first_update = stmt; }
    Crdt k = Crdt.C_REGISTER;
    Node* step = null;
    Tk used = Tk.TOKEN_EOF;
    if (guarded_copy) { k = Crdt.C_MAXMIN; used = guard_op; }
    else if (compound_op != Tk.TOKEN_EOF)
    {
        k = op_class(compound_op);
        used = compound_op;
        step = rhs;
        if (k != Crdt.C_REGISTER && mentions(rhs, lhs_binder, 0)) { k = Crdt.C_REGISTER; }   // x += f(x): not a fold
    }
    else if (rhs != null && rhs.kind == Nk.N_EXPR_BINARY && rhs.child_count == 2)
    {
        Tk op = (Tk)rhs.p.op;
        Node* l = rhs.children[0];
        Node* r = rhs.children[1];
        bool l_self = l != null && (l.kind == Nk.N_EXPR_IDENT) && l.resolved == lhs_binder;
        bool r_self = r != null && (r.kind == Nk.N_EXPR_IDENT) && r.resolved == lhs_binder;
        Crdt ok = op_class(op);
        if (ok != Crdt.C_REGISTER && (l_self != r_self))
        {
            Node* other = l_self ? r : l;
            // `x = e - x` is not a fold; `x = x - e` is (counter)
            bool minus_reversed = op == Tk.TOKEN_MINUS && r_self;
            if (!minus_reversed && !mentions(other, lhs_binder, 0)) { k = ok; step = other; used = op; }
        }
    }
    if (k == Crdt.C_COUNTER && step != null && is_literal(step)) { a.induction = true; }
    if (k == Crdt.C_REGISTER && rhs != null && mentions(rhs, lhs_binder, 0)) { a.self_ref = true; }
    a.cls = crdt_join(a.cls, k);
    if (k != Crdt.C_REGISTER)
    {
        Tk nop = norm_op(used);
        if (a.op == Tk.TOKEN_EOF) { a.op = nop; }
        else if (a.op != nop && a.cls != Crdt.C_REGISTER) { a.cls = Crdt.C_MIXED; }
    }
}

// find every update of a local in a loop body (recursively), classify it
fn void CrdtAnalysis.scan_updates(CrdtAnalysis* c, Node* n, int depth)
{
    if (n == null || depth > CR_MAX_DEPTH) { return; }
    switch (n.kind)
    {
        case Nk.N_STMT_ASSIGN:
        case Nk.N_EXPR_ASSIGN:
        case Nk.N_STMT_COMPOUND_ASSIGN:
        {
            Node* lhs = n.child_count > 0 ? n.children[0] : null;
            Node* rhs = n.child_count > 1 ? n.children[1] : null;
            if (lhs != null && lhs.kind == Nk.N_EXPR_IDENT && var_is_local(lhs.resolved))
            {
                Tk cop = n.kind == Nk.N_STMT_COMPOUND_ASSIGN ? (Tk)n.p.op : Tk.TOKEN_EOF;
                // guarded copy: `if e > x then x = e` (max) / `if e < x then x = e` (min)
                bool guarded = false;
                Tk guard_op = Tk.TOKEN_EOF;
                Node* p = n.parent;
                if (p != null && p.kind == Nk.N_BLOCK && p.child_count == 1) { p = p.parent; }
                if (p != null && p.kind == Nk.N_EXPR_IF && p.child_count == 2 && cop == Tk.TOKEN_EOF && rhs != null)
                {
                    Node* cond = p.children[0];
                    if (cond != null && cond.kind == Nk.N_EXPR_BINARY && cond.child_count == 2)
                    {
                        Tk cmp = (Tk)cond.p.op;
                        bool is_cmp = cmp == Tk.TOKEN_LT || cmp == Tk.TOKEN_GT || cmp == Tk.TOKEN_LTEQ || cmp == Tk.TOKEN_GTEQ;
                        Node* cl = cond.children[0];
                        Node* cr = cond.children[1];
                        bool l_self = cl != null && cl.kind == Nk.N_EXPR_IDENT && cl.resolved == lhs.resolved;
                        bool r_self = cr != null && cr.kind == Nk.N_EXPR_IDENT && cr.resolved == lhs.resolved;
                        Node* other = l_self ? cr : (r_self ? cl : null);
                        // `if e > x then x = e`: the compared value and the stored value are the same expression
                        if (is_cmp && other != null && (l_self != r_self) && expr_equal(other, rhs, 0) && !mentions(rhs, lhs.resolved, 0))
                        {
                            guarded = true;
                            // orient the comparison as `e ? x`: `x < e` is the same max as `e > x`
                            Tk gn = norm_op(cmp);
                            if (l_self) { gn = gn == Tk.TOKEN_GT ? Tk.TOKEN_LT : Tk.TOKEN_GT; }
                            guard_op = gn;
                        }
                    }
                }
                c.classify_update(n, lhs.resolved, rhs, cop, guarded, guarded ? p : null, guard_op);
            }
            break;
        }
        default: break;
    }
    if (pfront_core::is_type(n.kind)) { return; }
    for (usz i = 0; i < n.child_count; i++) { c.scan_updates(n.children[i], depth + 1); }
}

// reads of accumulators: a second pass so every accumulator is registered first
fn void CrdtAnalysis.scan_reads(CrdtAnalysis* c, Node* n, int depth)
{
    if (n == null || depth > CR_MAX_DEPTH) { return; }
    if (n.kind == Nk.N_STMT_ASSIGN || n.kind == Nk.N_EXPR_ASSIGN || n.kind == Nk.N_STMT_COMPOUND_ASSIGN)
    {
        Node* lhs = n.child_count > 0 ? n.children[0] : null;
        Node* saved = c.cur_update;
        if (lhs != null && lhs.kind == Nk.N_EXPR_IDENT && c.acc_for(lhs.resolved, false) != null) { c.cur_update = n; }
        // the rhs of an update may read OTHER accumulators: those count
        for (usz i = 1; i < n.child_count; i++) { c.scan_reads_expr(n.children[i], lhs.resolved, depth + 1); }
        c.cur_update = saved;
        return;
    }
    if ((n.kind == Nk.N_EXPR_IDENT || n.kind == Nk.N_EXPR_PATH || n.kind == Nk.N_EXPR_SELF) && n.resolved != null)
    {
        Acc* a = c.acc_for(n.resolved, false);
        if (a != null) { a.n_other_reads = a.n_other_reads + 1; }
        return;
    }
    if (n.kind == Nk.N_EXPR_IF && n.child_count == 2)
    {
        // a max/min guard: `if e > x then x = e` — the read of x in the
        // condition belongs to the update itself
        for (usz i = 0; i < c.n_accs; i++)
        {
            if (c.accs[i].guard_if == n)
            {
                c.scan_reads_expr(n.children[0], c.accs[i].binder, depth + 1);
                c.scan_reads(n.children[1], depth + 1);
                return;
            }
        }
    }
    if (pfront_core::is_type(n.kind)) { return; }
    for (usz i = 0; i < n.child_count; i++) { c.scan_reads(n.children[i], depth + 1); }
}

fn void CrdtAnalysis.scan_reads_expr(CrdtAnalysis* c, Node* n, Node* self, int depth)
{
    if (n == null || depth > CR_MAX_DEPTH) { return; }
    if ((n.kind == Nk.N_EXPR_IDENT || n.kind == Nk.N_EXPR_PATH) && n.resolved != null)
    {
        if (n.resolved == self) { return; }
        Acc* a = c.acc_for(n.resolved, false);
        if (a != null) { a.n_other_reads = a.n_other_reads + 1; }
        return;
    }
    // nested statements inside the rhs (blocks) go back to the general scan
    if (n.kind == Nk.N_STMT_ASSIGN || n.kind == Nk.N_EXPR_ASSIGN || n.kind == Nk.N_STMT_COMPOUND_ASSIGN) { c.scan_reads(n, depth); return; }
    for (usz i = 0; i < n.child_count; i++) { c.scan_reads_expr(n.children[i], self, depth + 1); }
}

fn void CrdtAnalysis.analyse_loop(CrdtAnalysis* c, Node* loop)
{
    Node* body = loop.child_count > 0 ? loop.children[loop.child_count - 1] : null;
    if (body == null) { return; }
    c.n_loops = c.n_loops + 1;
    c.n_accs = 0;
    c.cur_loop_body = null;
    c.scan_updates(body, 0);
    // reads anywhere in the loop — the condition included: an accumulator that
    // steers the trip count is a loop-carried dependence through control
    for (usz i = 0; i < loop.child_count; i++) { if (loop.children[i] != null && !pfront_core::is_pattern(loop.children[i].kind)) { c.scan_reads(loop.children[i], 0); } }
    // other effects of the body: any write besides the accumulators?
    Eff* e = &c.effs[0];
    eff_clear(e);
    c.collect(e, body, 0);
    bool heap_or_world_write = e.overflow || e.barrier;
    for (usz i = 0; !heap_or_world_write && i < e.n_writes; i++)
    {
        Loc w = e.writes[i];
        if (w.kind != LocKind.L_VAR) { heap_or_world_write = true; break; }
        if (!var_is_local(w.key)) { heap_or_world_write = true; break; }
        if ((w.key.flags & pfront_core::NF_ADDR_TAKEN) != 0) { heap_or_world_write = true; break; }
    }
    // classify accumulators
    bool all_commute = !heap_or_world_write;
    usz n_named = 0;
    Acc* register_acc = null;
    usz n_registers = 0;
    for (usz i = 0; i < c.n_accs; i++)
    {
        Acc* a = &c.accs[i];
        switch (a.cls)
        {
            case Crdt.C_COUNTER:  c.n_c_counter = c.n_c_counter + 1; break;
            case Crdt.C_PRODUCT:  c.n_c_product = c.n_c_product + 1; break;
            case Crdt.C_JOIN:     c.n_c_join = c.n_c_join + 1; break;
            case Crdt.C_MAXMIN:   c.n_c_maxmin = c.n_c_maxmin + 1; break;
            case Crdt.C_REGISTER: c.n_c_register = c.n_c_register + 1; n_registers = n_registers + 1; register_acc = a; break;
            case Crdt.C_MIXED:    c.n_c_mixed = c.n_c_mixed + 1; break;
            default: break;
        }
        // IEEE float + and * are not associative: a float accumulator never
        // commutes, so its loop is never stamped NF_REDUCTION.
        bool float_acc = acc_is_float(a.binder);
        bool commutes = !float_acc && (a.cls == Crdt.C_COUNTER || a.cls == Crdt.C_PRODUCT || a.cls == Crdt.C_JOIN || a.cls == Crdt.C_MAXMIN);
        if (a.induction && a.n_other_reads > 0)
        {
            // induction variable: iterations read a different value each —
            // the loop as a whole still commutes iff its only use is as an
            // index/condition (we cannot tell without dataflow); we accept it
            // when it is the *only* non-accumulator dependence
            c.n_induction = c.n_induction + 1;
        }
        else if (commutes && a.n_other_reads > 0)
        {
            // an accumulator whose intermediate value is observed elsewhere in
            // the body: `s = s + x; if s > 10 …` — iterations no longer commute
            commutes = false;
        }
        if (!commutes && !(a.induction && a.n_other_reads > 0)) { all_commute = false; }
        if (commutes || a.induction) { n_named = n_named + 1; }
    }
    // nothing accumulated (or only the induction variable stepping): a
    // counting loop, not a reduction — nothing to reorder
    bool has_real_acc = false;
    for (usz i = 0; i < c.n_accs; i++) { if (!(c.accs[i].induction && c.accs[i].n_other_reads > 0) && !(c.accs[i].induction && c.n_accs == 1)) { has_real_acc = true; } }
    bool counting = false;
    if (c.n_accs == 0 || !has_real_acc) { if (all_commute) { c.n_counting = c.n_counting + 1; counting = true; } all_commute = false; }
    if (all_commute)
    {
        c.n_reductions = c.n_reductions + 1;
        loop.flags = loop.flags | pfront_core::NF_REDUCTION;
        c.n_flag_red = c.n_flag_red + 1;
        if (c.diags != null && c.diags.advisories)
        {
            char* m = c.msgbuf();
            int off = snprintf(m, 512, "loop is a commutative reduction: ");
            usz shown = 0;
            for (usz i = 0; i < c.n_accs && off < 400; i++)
            {
                Acc* a = &c.accs[i];
                if (a.induction && a.n_other_reads > 0)
                {
                    off = off + snprintf(m + off, (usz)(512 - off), "%s`%s` steps by a constant (induction)", shown > 0 ? ", " : "", c.name(a.binder));
                }
                else
                {
                    off = off + snprintf(m + off, (usz)(512 - off), "%s`%s` is a %s", shown > 0 ? ", " : "", c.name(a.binder), crdt_name(a.cls));
                }
                shown = shown + 1;
            }
            snprintf(m + off, (usz)(512 - off), "; iterations may run in any order (splittable, vectorisable)");
            c.diags.note(pfront_core::Phase.PH_RESOLVE, 4230, loop.line, loop.col, m, c.file);
            c.n_n4230 = c.n_n4230 + 1;
        }
        // The consumer: a proven-commutative reduction may run its iterations
        // in any order, which is exactly the licence unroll-by-2 with an
        // accumulator split needs. Runs only under -O (split_enabled).
        c.try_reduction_split(loop);
    }
    else
    {
        if (!counting) { c.n_ordered = c.n_ordered + 1; }
        // the single thing that pins the order: one plain assignment among commutative updates
        if (n_registers == 1 && !heap_or_world_write && c.n_accs >= 2 && register_acc != null && c.diags != null && c.diags.advisories)
        {
            bool others_commute = !register_acc.self_ref;
            bool any_real_acc = false;   // an accumulator that is not merely the induction variable
            for (usz i = 0; i < c.n_accs; i++)
            {
                Acc* a = &c.accs[i];
                if (a == register_acc) { continue; }
                bool ok = a.cls == Crdt.C_COUNTER || a.cls == Crdt.C_PRODUCT || a.cls == Crdt.C_JOIN || a.cls == Crdt.C_MAXMIN;
                if (!ok || (a.n_other_reads > 0 && !a.induction)) { others_commute = false; break; }
                if (!(a.induction && a.n_other_reads > 0)) { any_real_acc = true; }
            }
            if (others_commute && any_real_acc && register_acc.first_update != null)
            {
                char* m = c.msgbuf();
                snprintf(m, 512, "`%s` is overwritten here (last writer wins) while every other update in this loop commutes: this assignment alone pins the iteration order", c.name(register_acc.binder));
                c.diags.note(pfront_core::Phase.PH_RESOLVE, 4231, register_acc.first_update.line, register_acc.first_update.col, m, c.file);
                c.n_n4231 = c.n_n4231 + 1;
            }
        }
    }
    (void)n_named;
}


// ── NF_REDUCTION consumer: unroll-by-2 with an accumulator split ────────────
// A loop stamped NF_REDUCTION (every written local is an ACI accumulator or a
// constant-step induction variable, no other writes) may run its iterations in
// any order. This transform spends that licence: the loop runs TWO body copies
// per pass — the second with the induction variable and every SPLIT accumulator
// re-spelled to a fresh twin — so the accumulator dependence chain (s = s + e)
// breaks into two independent chains (s += e_i; s2 += e_{i+1}) and the final
// value is one combine (s = s + s2). Both chains hold the same op, which the
// CRDT classification proved associative and commutative; the original value
// of s is folded in by construction (s keeps accumulating copy 1 from its own
// identity initializer, s2 starts at the identity too, combine s = s op s2).
//
// Soundness rests on exactly what the flag proves:
//   - iteration ORDER is preserved (copy 1 = iteration i, copy 2 = i+1, step
//     statements advance both twins; the condition reads the twin, so a pair
//     is executed only when BOTH iterations are in range);
//   - the trip-count leftover (odd count) falls to an UNCHANGED copy of the
//     original loop appended after the unrolled one — it runs zero or one
//     iterations, decided by its own condition;
//   - only split-eligible accumulators (op + * | ^, other-reads == 0, not
//     self-reading, literal identity initializer) are re-spelled; everything
//     else (max/min via if, LWW registers, mixed, minus-counters) stays on
//     the original binder in BOTH copies, so their serialization order is
//     byte-for-byte the original one;
//   - no heap/world writes and no barriers (the flag's own premise).
//
// Everything is built by cloning: fresh binders are clones of the original
// let-declarations with a re-interned name, fresh idents are clones of the
// original ident nodes re-spelled the same way — no new node kinds, no
// literal synthesis, and every type_id/payload travels with the clone. All
// synthesized nodes carry NF_SYNTHETIC so the walk (and every dump) can tell
// compiler-generated code from source.
//
// Deliberately NOT split: minus-counters (`s = s - e` is assoc+comm as a
// multiset of signed steps, but `s op s2` is then NOT the combine), AND-joins
// (identity is the all-ones word and the width lives in the type, not in a
// literal the transform can copy), MAXMIN (combine is max/min, and the guard
// shape makes the clone surgery not worth it).

const usz CR_RED_MAX = 8;   // split accumulators per loop

fn Node* CrdtAnalysis.red_decl_of(CrdtAnalysis* c, Node* b)
{
    Node* n = b;
    while (n != null && n.kind != Nk.N_DECL_LET && n.kind != Nk.N_DECL_PARAM && n.kind != Nk.N_DECL_STATIC) { n = n.parent; }
    if (n == null || n.kind != Nk.N_DECL_LET) { return null; }
    return n;
}

// The init expression of a let declaration: its last expression child.
fn Node* CrdtAnalysis.red_decl_init(CrdtAnalysis* c, Node* decl)
{
    for (usz i = decl.child_count; i > 0; i--)
    {
        Node* ch = decl.children[i - 1];
        if (ch != null && pfront_core::is_expr(ch.kind)) { return ch; }
    }
    return null;
}

fn bool CrdtAnalysis.red_static_bound(CrdtAnalysis* c, Node* n, long* out)
{
    if (n == null) { return false; }
    if (n.kind == Nk.N_EXPR_INT) { *out = (long)n.p.ival; return true; }
    if (n.kind == Nk.N_EXPR_IDENT && n.resolved != null)
    {
        Node* d = c.red_decl_of(n.resolved);
        if (d != null)
        {
            Node* ini = c.red_decl_init(d);
            if (ini != null && ini.kind == Nk.N_EXPR_INT) { *out = (long)ini.p.ival; return true; }
        }
    }
    return false;
}

// The node inside a cloned declaration that idents of this variable resolve
// to — the same kind the ORIGINAL resolver anchored (decl or pattern ident).
// Rename a cloned `let`'s pattern binder to match the decl's new name —
// the emitter registers the binding under pat.name_id.
fn void crdt_rename_pattern(Node* decl, uint nid)
{
    if (decl == null) { return; }
    for (usz i = 0; i < decl.child_count; i++)
    {
        Node* ch = decl.children[i];
        if (ch != null && ch.kind == Nk.N_PAT_IDENT)
        {
            ch.name_id = nid;
            ch.sym = null;
            return;
        }
    }
}

fn Node* CrdtAnalysis.red_anchor(CrdtAnalysis* c, Node* declclone, NodeKind kind)
{
    if (declclone.kind == kind) { return declclone; }
    for (usz i = 0; i < declclone.child_count; i++)
    {
        Node* ch = declclone.children[i];
        if (ch != null && ch.kind == kind) { return ch; }
    }
    return declclone;   // fall back to the decl itself
}

fn void CrdtAnalysis.red_relink_walk(CrdtAnalysis* c, Node* n, int depth)
{
    if (n == null || depth > CR_MAX_DEPTH) { return; }
    if (n.kind == Nk.N_EXPR_IDENT || n.kind == Nk.N_PAT_IDENT)
    {
        for (usz r = 0; r < c.rel_n; r++)
        {
            if (n.resolved == c.rel_from[r])
            {
                n.name_id = c.rel_to_name[r];
                n.resolved = c.rel_to[r];
                n.sym = null;
                break;
            }
        }
    }
    for (usz i = 0; i < n.child_count; i++) { c.red_relink_walk(n.children[i], depth + 1); }
}

// clone + relink in one step (the rel scratch is set by the caller)
fn Node* CrdtAnalysis.red_clone(CrdtAnalysis* c, Node* n)
{
    Node* cl = theory_term::clone_term(c.arena, n, 0);
    if (cl == null) { return null; }
    c.red_relink_walk(cl, 0);
    return cl;
}

// Statements the transform's copies may contain. CRDT already proved there
// are no writes beyond the accumulators and no barriers; this keeps the clone
// surgery inside shapes the relink fully covers.
fn bool CrdtAnalysis.red_body_ok(CrdtAnalysis* c, Node* n, int depth)
{
    if (n == null || depth > CR_MAX_DEPTH) { return false; }
    if (n.kind == Nk.N_STMT_ASSIGN || n.kind == Nk.N_STMT_COMPOUND_ASSIGN || n.kind == Nk.N_STMT_EXPR) { return true; }
    if (n.kind == Nk.N_EXPR_IF)
    {
        for (usz i = 0; i < n.child_count; i++)
        {
            Node* ch = n.children[i];
            if (ch == null) { continue; }
            if (pfront_core::is_expr(ch.kind) && ch.kind != Nk.N_BLOCK && !c.red_body_ok(ch, depth + 1)) { return false; }
            if (ch.kind == Nk.N_BLOCK && !c.red_body_ok(ch, depth + 1)) { return false; }
        }
        return true;
    }
    if (n.kind == Nk.N_BLOCK)
    {
        for (usz i = 0; i < n.child_count; i++) { if (!c.red_body_ok(n.children[i], depth + 1)) { return false; } }
        return true;
    }
    return false;
}

fn void CrdtAnalysis.try_reduction_split(CrdtAnalysis* c, Node* loop)
{
    if (!c.split_enabled) { return; }
    if (loop == null || loop.kind != Nk.N_EXPR_WHILE || loop.child_count < 2) { return; }
    Node* cond = loop.children[0];
    Node* body = loop.children[1];
    if (cond == null || body == null || body.kind != Nk.N_BLOCK || body.child_count == 0) { return; }
    if (cond.kind != Nk.N_EXPR_BINARY || cond.child_count != 2 || (Tk)cond.p.op != Tk.TOKEN_LT) { return; }
    Node* iv = cond.children[0];
    Node* bound = cond.children[1];
    if (iv == null || iv.kind != Nk.N_EXPR_IDENT || iv.resolved == null) { return; }

    // exactly one induction accumulator, and it is the condition's variable,
    // stepping +1 (`i = i + 1`)
    Acc* ia = null;
    for (usz i = 0; i < c.n_accs; i++)
    {
        Acc* a = &c.accs[i];
        if (!a.induction) { continue; }
        if (ia != null) { return; }
        if (a.binder != iv.resolved) { return; }
        ia = a;
    }
    if (ia == null || ia.op != Tk.TOKEN_PLUS || ia.first_update == null) { return; }
    Node* step = ia.first_update;
    if (step.kind != Nk.N_STMT_ASSIGN || step.child_count < 2) { return; }
    // the step must be the body's LAST top-level statement: every read of the
    // induction variable inside a copy then precedes the step, so rewriting the
    // step cannot change what any read in that copy observes
    if (body.children[body.child_count - 1] != step) { return; }
    Node* step_lhs = step.children[0];
    Node* step_rhs = step.children[1];
    if (step_lhs == null || step_lhs.kind != Nk.N_EXPR_IDENT || step_lhs.resolved != iv.resolved) { return; }
    if (step_rhs == null || step_rhs.kind != Nk.N_EXPR_BINARY || step_rhs.child_count != 2
     || (Tk)step_rhs.p.op != Tk.TOKEN_PLUS) { return; }
    Node* one = step_rhs.children[1];
    if (one == null || one.kind != Nk.N_EXPR_INT || (long)one.p.ival != 1) { return; }

    // static trip count: the bound and i's initializer are both literals,
    // and the loop runs at least four iterations before the split pays
    long bnd = 0;
    if (!c.red_static_bound(bound, &bnd)) { return; }
    Node* idecl = c.red_decl_of(iv.resolved);
    if (idecl == null) { return; }
    Node* iinit = c.red_decl_init(idecl);
    if (iinit == null || iinit.kind != Nk.N_EXPR_INT) { return; }
    long trip = bnd - (long)iinit.p.ival;
    if (trip < 4) { return; }
    if (!c.red_body_ok(body, 0)) { return; }

    // split-eligible accumulators: + * | ^ with a literal identity initializer,
    // no reads outside their own updates, not self-reading
    Node*[CR_RED_MAX] s_from; Node*[CR_RED_MAX] s2_pat; uint[CR_RED_MAX] s2_name; long[CR_RED_MAX] s_ident;
    Node*[CR_RED_MAX] s2_decl;
    usz ns = 0;
    for (usz i = 0; i < c.n_accs && ns < CR_RED_MAX; i++)
    {
        Acc* a = &c.accs[i];
        if (a.induction || a.binder == null) { continue; }
        if (a.n_other_reads != 0 || a.self_ref) { continue; }
        long idy = -1;
        if (a.op == Tk.TOKEN_PLUS || a.op == Tk.TOKEN_PIPE || a.op == Tk.TOKEN_XOR) { idy = 0; }
        else if (a.op == Tk.TOKEN_STAR) { idy = 1; }
        else { continue; }
        Node* d = c.red_decl_of(a.binder);
        if (d == null) { continue; }
        Node* ini = c.red_decl_init(d);
        if (ini == null || ini.kind != Nk.N_EXPR_INT || (long)ini.p.ival != idy) { continue; }
        s_from[ns] = a.binder; s_ident[ns] = idy; ns++;
    }
    if (ns == 0) { return; }   // nothing to split: the unroll has no consumer

    // fresh names: <name>_u2_<k> with the transform counter, unique per split
    char[96] nb;
    usz tag = c.n_red_split;
    uint i2_id = 0;
    {
        char* orig = c.name(iv.resolved);
        if (orig == null) { return; }
        int ln = snprintf(&nb[0], 96, (char*)"%s_u2_%d", orig, (int)tag);
        if (ln <= 0) { return; }
        i2_id = c.interner.intern(&nb[0], (usz)ln);
    }

    // i2's declaration: a clone of i's, renamed, initialized to `i + 1`
    Node* i2d = theory_term::clone_term(c.arena, idecl, 0);
    if (i2d == null) { return; }
    i2d.name_id = i2_id;
    i2d.flags = i2d.flags | pfront_core::NF_SYNTHETIC;
    Node* i2_anchor = c.red_anchor(i2d, iv.resolved.kind);
    // The AIR emitter keys a `let` binding by its PATTERN's name_id, not the
    // decl node's — rename the pattern too or the twin binds under the
    // original name while its uses read the fresh one (reduction-split
    // refusals like `i_u2_0 is not a local binding`).
    crdt_rename_pattern(i2d, i2_id);
    Node* i2_init = theory_term::clone_term(c.arena, step_rhs, 0);   // `i + 1`, reads the original i
    if (i2_init == null) { return; }
    i2_init.flags = i2_init.flags | pfront_core::NF_SYNTHETIC;
    for (usz i = i2d.child_count; i > 0; i--)
    {
        Node* ch = i2d.children[i - 1];
        if (ch != null && pfront_core::is_expr(ch.kind)) { i2d.set_child(i - 1, i2_init); break; }
    }

    // per split accumulator: a twin declaration initialized to the identity;
    // the relink targets are these exact (emitted) clone nodes
    for (usz k = 0; k < ns; k++)
    {
        Node* d = c.red_decl_of(s_from[k]);
        char* orig = c.name(s_from[k]);
        if (d == null || orig == null) { return; }
        int ln = snprintf(&nb[0], 96, (char*)"%s_u2_%d", orig, (int)tag);
        if (ln <= 0) { return; }
        uint nid = c.interner.intern(&nb[0], (usz)ln);
        Node* d2 = theory_term::clone_term(c.arena, d, 0);
        if (d2 == null) { return; }
        d2.name_id = nid;
        d2.flags = d2.flags | pfront_core::NF_SYNTHETIC;
        crdt_rename_pattern(d2, nid);
        bool patched = false;
        for (usz i = d2.child_count; i > 0; i--)
        {
            Node* ch = d2.children[i - 1];
            if (ch != null && pfront_core::is_expr(ch.kind) && ch.kind == Nk.N_EXPR_INT) { ch.p.ival = (ulong)s_ident[k]; patched = true; break; }
        }
        if (!patched) { return; }
        Node* anchor = c.red_anchor(d2, s_from[k].kind);
        s2_decl[k] = d2; s2_pat[k] = anchor; s2_name[k] = nid;
    }

    // the full relink map: i -> i2 and every split accumulator -> its twin
    c.rel_n = 0;
    c.rel_from[c.rel_n] = iv.resolved; c.rel_to[c.rel_n] = i2_anchor; c.rel_to_name[c.rel_n] = i2_id; c.rel_n++;
    for (usz k = 0; k < ns; k++)
    {
        c.rel_from[c.rel_n] = s_from[k]; c.rel_to[c.rel_n] = s2_pat[k]; c.rel_to_name[c.rel_n] = s2_name[k]; c.rel_n++;
    }

    // the unrolled loop's condition reads the TWIN: a pair runs only when
    // both of its iterations (i and i2 = i+1) are in range
    Node* cond2 = c.red_clone(cond);
    if (cond2 == null) { return; }
    cond2.flags = cond2.flags | pfront_core::NF_SYNTHETIC;

    // copy 1: the original body verbatim, EXCEPT its step becomes `i = i2 + 1`
    // (the step is last, so nothing inside copy 1 observes the difference —
    // the reads still see the even iteration's value)
    Node* copy1 = theory_term::clone_term(c.arena, body, 0);
    if (copy1 == null) { return; }
    copy1.flags = copy1.flags | pfront_core::NF_SYNTHETIC;
    {
        Node* rhs12 = c.red_clone(step_rhs);   // relink map currently full: i -> i2 inside the rhs
        if (rhs12 == null) { return; }
        Node* lhs1 = theory_term::clone_term(c.arena, step_lhs, 0);
        if (lhs1 == null) { return; }
        Node* step1 = c.arena.node2(Nk.N_STMT_ASSIGN, lhs1, rhs12, step.line, step.col);
        if (step1 == null) { return; }
        step1.flags = step1.flags | pfront_core::NF_SYNTHETIC;
        step1.type_id = step_lhs.type_id;
        copy1.set_child(copy1.child_count - 1, step1);
    }

    // copy 2: every i re-spelled to i2 and every split accumulator to its twin,
    // EXCEPT its step, which becomes `i2 = i + 1` — the two steps leapfrog:
    // copy 1 advances i to the odd value, copy 2 advances i2 past it
    Node* copy2 = c.red_clone(body);
    if (copy2 == null) { return; }
    copy2.flags = copy2.flags | pfront_core::NF_SYNTHETIC;
    {
        Node* lhs2 = theory_term::clone_term(c.arena, step_lhs, 0);
        if (lhs2 == null) { return; }
        lhs2.name_id = i2_id; lhs2.resolved = i2_anchor; lhs2.sym = null;
        Node* rhs2 = theory_term::clone_term(c.arena, step_rhs, 0);   // `i + 1`, reads the ALREADY-advanced i
        if (rhs2 == null) { return; }
        rhs2.flags = rhs2.flags | pfront_core::NF_SYNTHETIC;
        Node* step2 = c.arena.node2(Nk.N_STMT_ASSIGN, lhs2, rhs2, step.line, step.col);
        if (step2 == null) { return; }
        step2.flags = step2.flags | pfront_core::NF_SYNTHETIC;
        step2.type_id = step_lhs.type_id;
        copy2.set_child(copy2.child_count - 1, step2);
    }

    Node* body2 = c.arena.node(Nk.N_BLOCK, body.line, body.col);
    if (body2 == null) { return; }
    body2.flags = body2.flags | pfront_core::NF_SYNTHETIC;
    c.arena.add_child(body2, copy1);
    c.arena.add_child(body2, copy2);
    Node* w2 = c.arena.node2(Nk.N_EXPR_WHILE, cond2, body2, loop.line, loop.col);
    if (w2 == null) { return; }
    w2.flags = w2.flags | pfront_core::NF_SYNTHETIC;

    // epilogue: the ORIGINAL loop, unchanged — its condition reads i, the first
    // NOT-yet-consumed iteration, so it runs zero times (even trip) or once
    // (odd trip) with the original serialization
    Node* ep = theory_term::clone_term(c.arena, loop, 0);
    if (ep == null) { return; }
    ep.flags = ep.flags | pfront_core::NF_SYNTHETIC;

    // the wrapper replaces the loop in place; twin declarations come first
    // (i2 reads i, which is declared earlier in the enclosing block)
    Node* wrapper = c.arena.node(Nk.N_BLOCK, loop.line, loop.col);
    if (wrapper == null) { return; }
    wrapper.flags = wrapper.flags | pfront_core::NF_SYNTHETIC;
    c.arena.add_child(wrapper, i2d);
    for (usz k = 0; k < ns; k++) { c.arena.add_child(wrapper, s2_decl[k]); }
    c.arena.add_child(wrapper, w2);
    c.arena.add_child(wrapper, ep);

    // combines: s = s op s2 — s holds the even iterations' chain, s2 the odd
    // ones; op is associative and commutative (the flag's premise), so the
    // sum of the two chains is the original reduction's value
    for (usz k = 0; k < ns; k++)
    {
        Acc* a = null;
        for (usz i = 0; i < c.n_accs; i++) { if (c.accs[i].binder == s_from[k]) { a = &c.accs[i]; break; } }
        if (a == null || a.first_update == null) { return; }
        Node* up = a.first_update;
        if (up.child_count < 1 || up.children[0] == null) { return; }
        Node* lhs = theory_term::clone_term(c.arena, up.children[0], 0);
        if (lhs == null) { return; }
        Node* is2 = theory_term::clone_term(c.arena, up.children[0], 0);
        if (is2 == null) { return; }
        is2.name_id = s2_name[k]; is2.resolved = s2_pat[k]; is2.sym = null;
        Node* rhs = c.arena.node2(Nk.N_EXPR_BINARY, lhs, is2, loop.line, loop.col);
        if (rhs == null) { return; }
        Payload zp;
        zp.ival = 0; zp.op = (int)a.op; zp.aux = 0; zp.width = lhs.p.width; zp.is_signed = lhs.p.is_signed;
        rhs.p = zp;
        rhs.type_id = lhs.type_id;
        rhs.flags = rhs.flags | pfront_core::NF_SYNTHETIC;
        Node* comb = c.arena.node2(Nk.N_STMT_ASSIGN, lhs, rhs, loop.line, loop.col);
        if (comb == null) { return; }
        comb.flags = comb.flags | pfront_core::NF_SYNTHETIC;
        comb.type_id = lhs.type_id;
        c.arena.add_child(wrapper, comb);
    }

    // splice: the loop's slot in its parent becomes the wrapper
    Node* parent = loop.parent;
    if (parent == null) { return; }
    for (usz i = 0; i < parent.child_count; i++)
    {
        if (parent.children[i] == loop) { parent.set_child(i, wrapper); c.n_red_split = c.n_red_split + 1; return; }
    }
}

// ── Driver ──────────────────────────────────────────────────────────────
fn void CrdtAnalysis.walk(CrdtAnalysis* c, Node* n, int depth)
{
    if (n == null || depth > CR_MAX_DEPTH) { return; }
    if ((n.flags & pfront_core::NF_SYNTHETIC) != 0) { return; }   // the transform's output is not re-analysed
    if (n.kind == Nk.N_BLOCK) { c.analyse_block(n); }
    if (n.kind == Nk.N_EXPR_WHILE || n.kind == Nk.N_EXPR_FOR || n.kind == Nk.N_EXPR_LOOP) { c.analyse_loop(n); }
    for (usz i = 0; i < n.child_count; i++) { c.walk(n.children[i], depth + 1); }
}

fn void CrdtAnalysis.report(CrdtAnalysis* c)
{
    printf("  crdt-commute     : %d blocks, %d stmts, %d dependences (%d raw, %d war, %d waw), %d/%d adjacent pairs commute, critical path %d / %d\n",
           (int)c.n_blocks, (int)c.n_stmts, (int)c.n_edges, (int)c.n_raw, (int)c.n_war, (int)c.n_waw,
           (int)c.n_commute, (int)c.n_adjacent, (int)c.sum_cp, (int)c.sum_len);
    printf("  crdt-loops       : %d loops: %d commutative reductions, %d counting, %d ordered; accumulators %d counter, %d product, %d join, %d maxmin, %d register, %d mixed, %d induction; calls %d pure, %d world\n",
           (int)c.n_loops, (int)c.n_reductions, (int)c.n_counting, (int)c.n_ordered,
           (int)c.n_c_counter, (int)c.n_c_product, (int)c.n_c_join, (int)c.n_c_maxmin, (int)c.n_c_register, (int)c.n_c_mixed, (int)c.n_induction,
           (int)c.n_calls_pure, (int)c.n_calls_world);
    printf("  crdt-schedule    : %d swap(s) of pure local assigns past conflict-free neighbours, %d live-range statement(s) saved, %d sink(s) stopped by a dependence\n",
           (int)c.n_sched_moved, (int)c.n_sched_saved, (int)c.n_sched_blocked);
    printf("  crdt-split       : %d reduction loop(s) unrolled-by-2 with an accumulator split\n",
           (int)c.n_red_split);
}
