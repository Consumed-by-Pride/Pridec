// ============================================================================
// pfront_typequery.c3 — the query layer: make checking incremental
// ----------------------------------------------------------------------------
// pfront_obligation.c3 answers ONE question at a time and forgets why. This
// module sits above it and remembers the SHAPE of the checking work, so that a
// question asked twice costs an integer compare and a question whose inputs
// have not changed is never re-run.
//
// The distinction matters because the two caches answer different things. The
// obligation cache is keyed on (kind, type, type) and answers "is this pair
// acceptable"; it knows nothing about WHERE the pair came from. The query cache
// is keyed on (query kind, subject node) and answers "what is the type of this
// node" or "what does this declaration's signature look like". Those are the
// two questions a checker re-asks constantly:
//
//   * The type of an expression node. Walking a tree bottom-up, a
//     field-access chain `a.b.c.d` re-derives the type of `a` four times.
//   * The signature of a declaration. A function called from forty sites has
//     its parameter list rebuilt forty times.
//
// ── Why a dependency edge and not just a key ───────────────────────────────
//
// A plain memo table is wrong for a mutable-substitution type system, and wrong
// in the worst possible way: silently. If `T` is unbound when the type of `x` is
// computed and bound later, a memo keyed only on the node returns a stale
// answer and the program is accepted when it should be rejected. That is a
// soundness failure produced entirely by an optimisation, which is the worst
// category of bug to ship.
//
// So every entry records the EPOCH it was computed in (the same counter the
// obligation layer bumps on every bind) plus the set of type variables that were
// still UNBOUND when the answer was produced. An entry is reusable only if the
// epoch matches OR none of the variables it depended on has since been bound.
// The second clause is what makes the cache useful at all: a binding to a
// variable the answer never touched does not invalidate it.
//
// ── What is deliberately NOT here ──────────────────────────────────────────
//
// No parallelism, no incrementality across FILES, and no dependency graph
// between queries beyond the flat span of watched variables. A real query system
// (rustc_query_system) has all three, and each is only worth building once the
// layer below is known to be correct. The roadmap's exit criterion for Phase 1
// is "an obligation can be created, deferred and solved, with pfront_check and
// pfront_infer as its only clients" -- that is obligations, not a scheduler.
// Building the scheduler first would be guessing at the shape of a workload
// nobody has measured.
// ============================================================================

module pfront_typequery;

import pfront_core;
import pfront_types;
import pfront_obligation;

const usz TQ_MAX        = 8192;
const usz TQ_HASH_SIZE  = 4096;
const usz TQ_MAX_WATCH  = 8;      // variables watched per entry
const int TQ_NO_SLOT    = -1;

// What is being asked. Each kind has a client; a kind with no client would be
// padding and does not belong here.
enum QueryKind : int
{
    // The type of an expression node. Client: the inferencer's node walk.
    QK_EXPR_TYPE,

    // The mapped type of a type-annotation NODE (an N_TY_* subtree). Client: the
    // checker when it re-reads a declaration's written type at every use site.
    QK_MAPPED_TYPE,

    // The resolved signature of a function declaration. Client: every call site,
    // which currently rebuilds the parameter list to compare argument counts.
    QK_FN_SIG,

    // Whether a declaration's body has any effect at all, as a bit row. Client:
    // effect propagation, which re-walks a callee's body per caller.
    QK_EFFECT_ROW,

    // Whether a type is inhabited (can a value of this type exist). Client:
    // reachability, which asks it per match arm.
    QK_INHABITED
}

// How an entry's answer was produced. Kept so the report can distinguish "we
// answered this" from "we answered this by guessing", which is the difference
// between a cache that helps and one that hides errors.
enum QueryOrigin : int
{
    QO_COMPUTED,
    QO_CACHED,      // served from this table
    QO_DEFERRED,    // could not be answered; the entry is a placeholder
    QO_INVALIDATED  // was cached, then a watched variable got bound
}

struct QueryEntry
{
    QueryKind    kind;
    Node*        subject;
    uint         epoch;
    QueryOrigin  origin;
    bool         valid;

    // The answer. `answer_ty` for the type-returning kinds; `answer_row` for the
    // effect row; `answer_bool` for inhabitedness. Both are kept so one entry
    // layout serves every kind and no union is needed.
    int          answer_ty;
    ulong        answer_row;
    bool         answer_bool;

    // Variables the answer depended on while they were unbound. If any of them
    // has since been bound, the answer may have changed.
    int[TQ_MAX_WATCH] watched;
    usz               watched_count;

    // Diagnostics that would have to be re-emitted if this were recomputed.
    // A cache hit on an ERRORING query must not silently drop the error, so the
    // count is carried and re-reported by the caller.
    usz  diagnostics;
}

struct QueryTable
{
    QueryEntry[TQ_MAX] entries;
    usz                count;

    int[TQ_HASH_SIZE]  buckets;
    int[TQ_MAX]        next_in_bucket;

    pfront_types::TypeTable* tt;

    // Telemetry. A query layer whose hit rate is near zero has the wrong keys;
    // without the counters that is invisible.
    usz hits;
    usz misses;
    usz invalidated;
    usz stored;
    usz deferred;
    usz overflow;

    bool full;
}

fn void QueryTable.init(QueryTable* q, pfront_types::TypeTable* tt)
{
    q.count = 0;
    q.tt = tt;
    q.hits = 0;
    q.misses = 0;
    q.invalidated = 0;
    q.stored = 0;
    q.deferred = 0;
    q.overflow = 0;
    q.full = false;
    for (usz i = 0; i < TQ_HASH_SIZE; i++) { q.buckets[i] = TQ_NO_SLOT; }
}

// Keyed on (kind, subject). Two different questions about the same node are
// different entries -- asking for `x`'s type must not answer `x`'s effect row.
fn usz tq_hash(QueryKind kind, Node* subject)
{
    ulong h = 1469598103934665603;
    h = (h ^ (ulong)(usz)subject) * 1099511628211;
    h = (h ^ (ulong)kind) * 1099511628211;
    return (usz)(h >> 11) % TQ_HASH_SIZE;
}

fn int QueryTable.find(QueryTable* q, QueryKind kind, Node* subject)
{
    usz b = tq_hash(kind, subject);
    int slot = q.buckets[b];
    int guard = 0;
    while (slot != TQ_NO_SLOT && guard < 4096)
    {
        QueryEntry* e = &q.entries[(usz)slot];
        if (e.valid && e.kind == kind && e.subject == subject) { return slot; }
        slot = q.next_in_bucket[(usz)slot];
        guard = guard + 1;
    }
    return TQ_NO_SLOT;
}

fn void QueryTable.insert(QueryTable* q, int slot)
{
    QueryEntry* e = &q.entries[(usz)slot];
    usz b = tq_hash(e.kind, e.subject);
    q.next_in_bucket[(usz)slot] = q.buckets[b];
    q.buckets[b] = slot;
}

// Has anything the answer depended on changed?
//
// Two conditions make an entry stale:
//   * a watched variable is NOW BOUND, where it was unbound before; or
//   * the epoch moved AND the entry watched no variables at all, which happens
//     for answers that depend on global state (a signature, a row). Those cannot
//     be watched finely, so they take the epoch as a blunt instrument.
//
// An entry with watches whose epoch moved but whose watched variables are still
// unbound is STILL VALID. That is the point of watching: an unrelated binding
// must not throw the work away.
fn bool QueryTable.is_stale(QueryTable* q, QueryEntry* e, uint current_epoch)
{
    if (!e.valid) { return true; }
    if (e.origin == QueryOrigin.QO_DEFERRED) { return true; }
    for (usz i = 0; i < e.watched_count; i++)
    {
        int v = e.watched[i];
        if (q.tt.is_var(v)) { continue; }        // still unbound: answer holds
        return true;                              // bound since: recompute
    }
    if (e.watched_count == 0 && e.epoch != current_epoch) { return true; }
    return false;
}

// ── Recording a computed answer ─────────────────────────────────────────────
//
// The caller computes the answer and hands it here together with the variables
// it depended on. This is deliberately computation-then-store rather than a
// callback: the caller already has the value in hand, and a callback would force
// the query layer to know how to invoke every kind of computation.

fn int QueryTable.reserve(QueryTable* q, QueryKind kind, Node* subject)
{
    int existing = q.find(kind, subject);
    if (existing != TQ_NO_SLOT) { return existing; }
    if (q.count >= TQ_MAX) { q.overflow = q.overflow + 1; q.full = true; return TQ_NO_SLOT; }
    int slot = (int)q.count;
    q.count = q.count + 1;
    QueryEntry* e = &q.entries[(usz)slot];
    e.kind = kind;
    e.subject = subject;
    e.epoch = 0;
    e.origin = QueryOrigin.QO_COMPUTED;
    e.valid = false;
    e.answer_ty = pfront_types::NO_TYPE;
    e.answer_row = 0;
    e.answer_bool = false;
    e.watched_count = 0;
    e.diagnostics = 0;
    q.insert(slot);
    return slot;
}

fn void QueryTable.store_ty(QueryTable* q, QueryKind kind, Node* subject, int ty,
                            uint epoch, usz diags)
{
    int slot = q.reserve(kind, subject);
    if (slot == TQ_NO_SLOT) { return; }
    QueryEntry* e = &q.entries[(usz)slot];
    e.answer_ty = ty;
    e.epoch = epoch;
    e.origin = QueryOrigin.QO_COMPUTED;
    e.valid = true;
    e.diagnostics = diags;
    q.stored = q.stored + 1;
}

fn void QueryTable.store_row(QueryTable* q, Node* subject, ulong row, uint epoch)
{
    int slot = q.reserve(QueryKind.QK_EFFECT_ROW, subject);
    if (slot == TQ_NO_SLOT) { return; }
    QueryEntry* e = &q.entries[(usz)slot];
    e.answer_row = row;
    e.epoch = epoch;
    e.origin = QueryOrigin.QO_COMPUTED;
    e.valid = true;
    q.stored = q.stored + 1;
}

fn void QueryTable.store_bool(QueryTable* q, QueryKind kind, Node* subject, bool v, uint epoch)
{
    int slot = q.reserve(kind, subject);
    if (slot == TQ_NO_SLOT) { return; }
    QueryEntry* e = &q.entries[(usz)slot];
    e.answer_bool = v;
    e.epoch = epoch;
    e.origin = QueryOrigin.QO_COMPUTED;
    e.valid = true;
    q.stored = q.stored + 1;
}

// Record that the answer depended on a variable that was unbound at the time.
// Capped at TQ_MAX_WATCH: an answer depending on more than eight unbound
// variables is one where watching has stopped paying and the epoch should take
// over, so the cap is a correctness-preserving degradation, not a limit workaround.
fn void QueryTable.watch(QueryTable* q, QueryKind kind, Node* subject, int var_id)
{
    int slot = q.find(kind, subject);
    if (slot == TQ_NO_SLOT) { return; }
    QueryEntry* e = &q.entries[(usz)slot];
    if (e.watched_count >= TQ_MAX_WATCH)
    {
        // Beyond the cap: stop watching and let the epoch handle it.
        e.watched_count = 0;
        e.epoch = 0;
        return;
    }
    // Deduplicate: walking a type may visit the same variable many times, and a
    // list of duplicates would exhaust the cap for no extra information.
    for (usz i = 0; i < e.watched_count; i++)
    {
        if (e.watched[i] == var_id) { return; }
    }
    e.watched[e.watched_count] = var_id;
    e.watched_count = e.watched_count + 1;
}

// ── Reads ───────────────────────────────────────────────────────────────────
//
// `try_ty` returns the cached type, or NO_TYPE when the caller must compute. The
// caller cannot distinguish "not cached" from "the answer is NO_TYPE" by design:
// NO_TYPE is not a legal type of an expression, so overloading it as the miss
// sentinel costs nothing and saves an out-parameter.
fn int QueryTable.try_ty(QueryTable* q, QueryKind kind, Node* subject, uint epoch)
{
    int slot = q.find(kind, subject);
    if (slot == TQ_NO_SLOT) { q.misses = q.misses + 1; return pfront_types::NO_TYPE; }
    QueryEntry* e = &q.entries[(usz)slot];
    if (q.is_stale(e, epoch))
    {
        q.invalidated = q.invalidated + 1;
        q.misses = q.misses + 1;
        e.origin = QueryOrigin.QO_INVALIDATED;
        return pfront_types::NO_TYPE;
    }
    q.hits = q.hits + 1;
    e.origin = QueryOrigin.QO_CACHED;
    return e.answer_ty;
}

fn bool QueryTable.try_row(QueryTable* q, Node* subject, uint epoch, ulong* out)
{
    int slot = q.find(QueryKind.QK_EFFECT_ROW, subject);
    if (slot == TQ_NO_SLOT) { q.misses = q.misses + 1; return false; }
    QueryEntry* e = &q.entries[(usz)slot];
    if (q.is_stale(e, epoch))
    {
        q.invalidated = q.invalidated + 1;
        q.misses = q.misses + 1;
        return false;
    }
    q.hits = q.hits + 1;
    *out = e.answer_row;
    return true;
}

fn bool tq_try_bool(QueryTable* q, QueryKind kind, Node* subject, uint epoch, bool* out)
{
    int slot = q.find(kind, subject);
    if (slot == TQ_NO_SLOT) { q.misses = q.misses + 1; return false; }
    QueryEntry* e = &q.entries[(usz)slot];
    if (q.is_stale(e, epoch))
    {
        q.invalidated = q.invalidated + 1;
        q.misses = q.misses + 1;
        return false;
    }
    q.hits = q.hits + 1;
    *out = e.answer_bool;
    return true;
}

// How many diagnostics a cached answer stands for. A caller that skips the
// computation must still emit them, or a cached error disappears -- which is
// exactly the class of bug a cache introduces into a compiler.
fn usz QueryTable.diagnostics_of(QueryTable* q, QueryKind kind, Node* subject)
{
    int slot = q.find(kind, subject);
    if (slot == TQ_NO_SLOT) { return 0; }
    return q.entries[(usz)slot].diagnostics;
}

// ── Reporting ───────────────────────────────────────────────────────────────

fn char* tq_kind_name(QueryKind k)
{
    switch (k)
    {
        case QueryKind.QK_EXPR_TYPE:   return "expr-type";
        case QueryKind.QK_MAPPED_TYPE: return "mapped-type";
        case QueryKind.QK_FN_SIG:      return "fn-sig";
        case QueryKind.QK_EFFECT_ROW:  return "effect-row";
        case QueryKind.QK_INHABITED:   return "inhabited";
        default:                       return "?";
    }
}

fn void QueryTable.report(QueryTable* q)
{
    usz total = q.hits + q.misses;
    usz pct = total > 0 ? (q.hits * 100 / total) : 0;
    printf("  type queries     : %d entries, %d hits, %d misses, %d invalidated (%d%% hit)\n",
           (int)q.stored, (int)q.hits, (int)q.misses, (int)q.invalidated, (int)pct);
    if (q.full)
    {
        printf("  type queries FULL: %d entries refused; checks were recomputed\n",
               (int)q.overflow);
    }

    // Per-kind counts. A kind that is never stored is a kind with no client --
    // either it was added before its caller or the caller was never wired, and
    // the distinction is invisible without this breakdown.
    for (int k = 0; k < 5; k++)
    {
        usz n = 0;
        usz watched = 0;
        for (usz i = 0; i < q.count; i++)
        {
            QueryEntry* e = &q.entries[i];
            if (!e.valid || (int)e.kind != k) { continue; }
            n = n + 1;
            if (e.watched_count > 0) { watched = watched + 1; }
        }
        if (n == 0) { continue; }
        printf("    %-12s : %d entries (%d depend on unbound vars)\n",
               tq_kind_name((QueryKind)k), (int)n, (int)watched);
    }
}

extern fn int printf(char* fmt, ...);
