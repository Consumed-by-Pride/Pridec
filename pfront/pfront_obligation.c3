// ============================================================================
// pfront_obligation.c3 — obligations: things the checker ASKS and ANSWERS
// ----------------------------------------------------------------------------
// Before this module, `pfront_infer` decided everything inline: it saw a
// comparison, asked `TypeTable.subtype` a yes/no question, bumped a counter if
// the answer was no, and threw the reason away. That shape has three costs, and
// every one of them is load-bearing:
//
//   * THE ANSWER IS NOT REUSABLE. `a < b` and `b < a` and the bound check in a
//     generic body all ask "is T1 comparable with T2" about the same pair. Each
//     call re-walks the type structure from scratch. A query cache turns a
//     repeated question into an integer compare.
//
//   * THE ANSWER IS NOT EXPLAINABLE. When the answer is "no", the caller knows
//     only that it is no. The user gets "inferred shape differs from the
//     annotation" -- a sentence that describes the SYMPTOM and names neither
//     side. An obligation carries a Failure: which rule was tried, what the two
//     types actually were, and which sub-part disagreed.
//
//   * THE ANSWER IS NOT DEFERRABLE. Some questions cannot be answered yet
//     because a type variable is still unbound -- `let mut xs : Vec<T>` where
//     `T` is fixed two statements later. An inline yes/no forces a guess (bind
//     the variable early, possibly wrongly) or a silent pass. An obligation can
//     be PARKED and retried once more variables are solved.
//
// So an Obligation is a first-class record: a kind, two types, a cause, a
// source location, and a tri-state answer (hold / solved / failed) with a
// Failure attached when it fails.
//
// ── Design constraints, and why each one exists ─────────────────────────────
//
// NO NEW UNION-FIND. `TypeTable` already has one, with path compression and
// level-based generalisation (see pfront_types.c3). The retired set engine
// carried a second, parallel copy; the roadmap's instruction was explicit:
// the one in TypeTable must become the real one, not a third. This module
// therefore holds
// NO substitution of its own -- it resolves every type through `tt.find` at the
// moment it asks, so it always sees current bindings.
//
// NO SENTINEL OVERLOADING (PEAR.md decision D2). A type id is an int, and 0 is
// NO_TYPE. An obligation id is separate and its own value; nothing here packs a
// "which field is this really" flag into a shared integer. The front end has
// already been burned by that once -- see the `type_id` comment in
// pfront_core.c3, where overloading `p.aux` silently switched off field lookups
// for the whole standard library.
//
// THE CACHE IS KEYED ON RESOLVED TYPES. Two obligations `T <: i64` asked before
// and after `T := i32` are NOT the same question. The cache key therefore
// carries the ROOT of each side after path compression, plus a global "solution
// epoch" that is bumped whenever any unification binds anything. Entries from an
// older epoch are ignored rather than invalidated eagerly, which keeps the
// write path cheap and makes staleness impossible to get wrong.
//
// ============================================================================

module pfront_obligation;

import pfront_core;
import pfront_types;
import pfront_typetrail;
import theory_subtype_tt;

// ── What can be asked ───────────────────────────────────────────────────────
//
// The kinds are not invented: each one corresponds to a place where the
// inferencer currently makes an inline yes/no decision. Adding a kind here
// without a caller would be padding, so every one below has a client.
enum OblKind : int
{
    // `T <: U` — the general subtyping question. `a < b`, an argument against a
    // parameter, a `let` initialiser against its annotation.
    OB_SUBTYPE,

    // `T == U` — strict equality, where subtyping would be too permissive:
    // match arms producing one result type, two branches of an if-expression.
    OB_EQUATE,

    // `T` is inhabited — the condition of an `if`, a `while`, a `&&`. Not a
    // relation between two types, so `a` is meaningful and `b` is not.
    OB_HAS_BOOL,

    // `F` is callable with argument tuple `A`. The call site knows the callee
    // and the argument types but not the coercion each argument needs.
    OB_CALLABLE,

    // `T` is an integer (so `+`, `-`, `*` apply and literal defaulting is
    // legal). Separate from OB_SUBTYPE because a numeric variable unifies with
    // more than a plain subtype test would allow.
    OB_NUMERIC,

    // `T` is indexable and `I` is a legal index into it. Kept distinct so the
    // failure can name which half went wrong instead of "not assignable".
    OB_INDEXABLE,

    // `T` supports field `NAME` with type `U`. `b` carries the field type, and
    // `name_id` carries which field, because a struct with two i64 fields must
    // not accept a lookup for the wrong one.
    OB_FIELD,

    // `T`'s effect row is contained in `U`'s. A row is not a type in this table
    // yet, so the two sides are the encoded rows — see ob_make_row.
    OB_ROW_SUBSET
}

// ── Why an obligation failed ────────────────────────────────────────────────
//
// A failure is a small algebra rather than a string. The string is the
// presentation; the ALGEBRA is what a caller can switch on, what a lint can
// match, and what a later suggestion engine can turn into a machine-applicable
// edit. `ob_explain` is the only place that turns these into prose, so the
// prose can improve without touching any solver rule.
enum ObFail : int
{
    OB_OK,               // not a failure; the zero value
    OB_MISMATCH,         // different constructors, e.g. i64 vs bool
    OB_WIDENING,         // i64 where i32 is required: right types, wrong width
    OB_SIGNEDNESS,       // i32 where u32 is required
    OB_MUTABILITY,       // *T where *mut T is required
    OB_ARITY,            // tuple/argument count differs
    OB_OCCURS,           // binding would make an infinite type
    OB_NOT_BOOL,         // a condition that is not bool
    OB_NOT_NUMERIC,      // arithmetic on a non-numeric type
    OB_NOT_CALLABLE,     // calling something that is not a function
    OB_NOT_INDEXABLE,    // indexing something that is not an array/slice/ptr
    OB_NO_FIELD,         // the field does not exist on the type
    OB_FIELD_TYPE,       // the field exists but has a different type
    OB_ROW_ESCAPE,       // performing an effect the row does not declare
    OB_DISJOINT,         // the set algebra proved the two types share no value
    OB_UNRESOLVED,       // a variable was still unbound after the final pass
    OB_DEPTH,            // recursion limit: refuse rather than hang
    OB_INTERNAL          // a solver invariant broke; always a bug, never user error
}

// Which side of the relation disagreed. Reporting "i64 is not bool" is useful;
// reporting which of the two the author wrote and which the context demanded is
// what makes it actionable.
enum ObSide : int
{
    OB_SIDE_NONE,
    OB_SIDE_LEFT,     // the value/actual side
    OB_SIDE_RIGHT     // the requirement/expected side
}

const usz OB_MAX        = 16384;
const usz OB_CACHE_SIZE = 8192;   // power of two: low bits of the hash are used
const int OB_NO_ID      = -1;

struct Obligation
{
    OblKind kind;
    int     a;            // left / actual type
    int     b;            // right / expected type (unused by OB_HAS_BOOL)
    uint    name_id;      // OB_FIELD only
    Node*   at;           // where to point; may be null for synthesized checks
    Node*   construct;    // the enclosing expression, for a better sentence
    int     cause;        // an Obligation id this one was derived from, or OB_NO_ID
    int     line;
    int     col;
    bool    deferred;     // parked: could not be decided yet
    bool    solved;       // answered yes
    uint    epoch;        // solution epoch when this was answered
    ObFail  fail;
    ObSide  side;
    // Set only when the theory engine (not the flat relation) produced the
    // rejection. Null means the flat relation answered and has no sentence to
    // offer beyond the failure class.
    char*   reason;
}

// A cache entry. The key is (kind, root(a), root(b), name_id, epoch): the roots
// AFTER path compression, because `T <: i64` before and after `T := i32` are
// different questions. The epoch makes every entry from an earlier solution
// state miss without needing to be invalidated -- see the header.
struct ObCacheEntry
{
    int    key_a;
    int    key_b;
    uint   key_name;
    uint   epoch;
    OblKind kind;
    bool   valid;
    bool   answer;
    ObFail fail;
    ObSide side;
}

struct ObligationSet
{
    Obligation[OB_MAX] obls;
    usz count;

    // Deferred obligations, retried after each solving round. Held as ids so the
    // retry loop can re-examine the obligation after variables bind.
    int[OB_MAX] deferred;
    usz deferred_count;

    ObCacheEntry[OB_CACHE_SIZE] cache;

    // Bumped whenever the underlying TypeTable's substitution changes. Every
    // cache entry carries the epoch it was written in, so a bump makes all of
    // them stale at once. This is cheaper and far harder to get wrong than
    // walking the cache to invalidate selectively.
    uint epoch;

    // Telemetry. These are printed in the type report rather than kept for
    // their own sake: a solver whose cache hit rate is near zero is a solver
    // whose keys are wrong, and that is invisible without the counter.
    usz created;
    usz solved;
    usz failed;
    usz deferred_total;
    usz retried;
    usz cache_hits;
    usz cache_misses;
    usz cache_evictions;

    // Set when the set is full. The caller must then stop asking, because a
    // dropped obligation is a silently unchecked program.
    bool overflow;

    pfront_types::TypeTable* tt;

    /*
     The undo log, when one is attached. A failed unification leaves behind any
     bindings it made before the element that disagreed -- unifying `(*T, bool)`
     against `(*i64, u8)` binds T and THEN fails. Without a trail the table keeps
     T := i64 from an obligation that was reported as a failure, and every later
     check that needed T free now sees a type the program never established.
    */
    void* trail;

    /*
     The theory-backed second opinion, when one is attached. The flat relation
     in `TypeTable.subtype` is a structural walk over the node graph; it knows
     nothing about complements, intersections are handled by a special case,
     and it has no notion of a union being covered by a wider one. The theory
     engine decides containment in a set algebra instead.

     It is a THIRD opinion, not a replacement: `unify` still runs first because
     it also binds variables, and the flat relation still runs second because
     it is cheap and covers the shaped types the bridge cannot represent.
    */
}

fn void ObligationSet.init(ObligationSet* s, pfront_types::TypeTable* tt)
{
    s.count = 0;
    s.deferred_count = 0;
    s.epoch = 1;
    s.created = 0;
    s.solved = 0;
    s.failed = 0;
    s.deferred_total = 0;
    s.retried = 0;
    s.cache_hits = 0;
    s.cache_misses = 0;
    s.cache_evictions = 0;
    s.overflow = false;
    s.tt = tt;
    s.trail = null;
    for (usz i = 0; i < OB_CACHE_SIZE; i++)
    {
        s.cache[i].valid = false;
        s.cache[i].epoch = 0;
    }
}

// ── Trail bridge ────────────────────────────────────────────────────────────
//
// The three operations a solver needs from the undo log, expressed here so the
// solver bodies above read as intent. pfront_typetrail.c3 owns the mechanism.

fn usz ObligationSet.mark_trail(ObligationSet* s)
{
    if (s.trail == null) { return 0; }
    void* vp = s.trail;
    pfront_typetrail::TypeTrail* tr = (pfront_typetrail::TypeTrail*)vp;
    return tr.mark();
}

fn void ObligationSet.commit_trail(ObligationSet* s)
{
    if (s.trail == null) { return; }
    void* vp = s.trail;
    pfront_typetrail::TypeTrail* tr = (pfront_typetrail::TypeTrail*)vp;
    tr.commit();
}

fn void ObligationSet.rollback_trail(ObligationSet* s, usz mark)
{
    if (s.trail == null) { return; }
    void* vp = s.trail;
    pfront_typetrail::TypeTrail* tr = (pfront_typetrail::TypeTrail*)vp;
    tr.rollback(mark);
    // A rollback restores the substitution, so cached answers computed against
    // the discarded state are no longer valid either.
    s.bump();
}

// Any binding invalidates every cached answer at once.
fn void ObligationSet.bump(ObligationSet* s)
{
    s.epoch = s.epoch + 1;
    if (s.epoch == 0) { s.epoch = 1; }   // wrap: 0 means "never written"
}

// ── Creating obligations ────────────────────────────────────────────────────
//
// Creation never answers. That separation is the point: a caller says what it
// needs checked and where, and the solver decides when it has enough
// information. It also means the caller cannot accidentally read a stale
// answer, because there is no answer at creation time.
fn int ObligationSet.make(ObligationSet* s, OblKind kind, int a, int b,
                          Node* at, Node* construct)
{
    if (s.count >= OB_MAX)
    {
        s.overflow = true;
        return OB_NO_ID;
    }
    int id = (int)s.count;
    s.count = s.count + 1;
    Obligation* o = &s.obls[id];
    o.kind = kind;
    o.a = a;
    o.b = b;
    o.name_id = 0;
    o.at = at;
    o.construct = construct;
    o.cause = OB_NO_ID;
    o.line = at != null ? at.line : 0;
    o.col = at != null ? at.col : 0;
    o.deferred = false;
    o.solved = false;
    o.epoch = 0;
    o.fail = ObFail.OB_OK;
    o.side = ObSide.OB_SIDE_NONE;
    o.reason = null;
    s.created = s.created + 1;
    return id;
}

// A field obligation carries which field, because a struct with two i64 fields
// must reject a lookup for the wrong NAME even though the types agree.
fn int ObligationSet.make_field(ObligationSet* s, int a, uint name_id, int field_ty,
                                Node* at)
{
    int id = s.make(OblKind.OB_FIELD, a, field_ty, at, at);
    if (id != OB_NO_ID) { s.obls[id].name_id = name_id; }
    return id;
}

// The open OB_FIELD obligation recorded for this access node, or OB_NO_ID. The
// inferencer records one only when a structural row misses; the checker looks
// it up by node and answers it through report_field.
fn int ObligationSet.find_field(ObligationSet* s, Node* at)
{
    for (usz i = s.count; i > 0; i--)
    {
        Obligation* o = &s.obls[i - 1];
        if (o.kind == OblKind.OB_FIELD && o.at == at && !o.solved && o.fail == ObFail.OB_OK)
        {
            return (int)(i - 1);
        }
    }
    return OB_NO_ID;
}

// Mark an obligation as derived from another, so a cascade reports once at the
// root cause and stays quiet about the consequences.
fn void ObligationSet.derived_from(ObligationSet* s, int id, int cause)
{
    if (id == OB_NO_ID || cause == OB_NO_ID) { return; }
    if ((usz)id >= s.count) { return; }
    s.obls[id].cause = cause;
}

// ── Cache ───────────────────────────────────────────────────────────────────
//
// Open addressing with LINEAR PROBING over a power-of-two table. Deletion is not
// needed: entries are invalidated by the epoch, so a slot is simply overwritten.
// That is why an eviction is not an error -- it is a cold miss next time.
fn usz obl_cache_hash(OblKind kind, int a, int b, uint name_id)
{
    // A 64-bit mix; the two type ids are the parts most likely to collide if
    // they were merely added (i64/u8 and u8/i64 are different questions).
    ulong h = 1469598103934665603;
    h = (h ^ (ulong)a) * 1099511628211;
    h = (h ^ (ulong)b) * 1099511628211;
    h = (h ^ (ulong)name_id) * 1099511628211;
    h = (h ^ (ulong)kind) * 1099511628211;
    return (usz)(h >> 13);
}

fn int ObligationSet.cache_find(ObligationSet* s, OblKind kind, int a, int b, uint name_id)
{
    usz h = obl_cache_hash(kind, a, b, name_id);
    for (usz probe = 0; probe < 64; probe++)
    {
        usz slot = (h + probe) % OB_CACHE_SIZE;
        ObCacheEntry* e = &s.cache[slot];
        if (!e.valid) { return -1; }
        if (e.epoch != s.epoch) { continue; }
        if (e.kind != kind || e.key_a != a || e.key_b != b || e.key_name != name_id) { continue; }
        return (int)slot;
    }
    return -1;
}

fn void ObligationSet.cache_put(ObligationSet* s, OblKind kind, int a, int b, uint name_id,
                                bool answer, ObFail fail, ObSide side)
{
    usz h = obl_cache_hash(kind, a, b, name_id);
    usz target = h % OB_CACHE_SIZE;
    for (usz probe = 0; probe < 64; probe++)
    {
        usz slot = (h + probe) % OB_CACHE_SIZE;
        ObCacheEntry* e = &s.cache[slot];
        /*
         The FIRST free-or-stale slot ends the search, and that is load-bearing.
         cache_find stops at a never-written slot, so if put kept scanning past
         one it could place an entry beyond a hole and that entry would then be
         unreachable -- the cache would report a hit rate of exactly zero, which
         is what an earlier version of this loop did. Overwriting the target on
         every free slot put the entry at the LAST hole instead of the first.
        */
        if (!e.valid || e.epoch != s.epoch)
        {
            target = slot;
            break;
        }
        if (e.kind == kind && e.key_a == a && e.key_b == b && e.key_name == name_id)
        {
            target = slot;
            break;
        }
    }
    ObCacheEntry* e2 = &s.cache[target];
    if (e2.valid && e2.epoch != s.epoch) { s.cache_evictions = s.cache_evictions + 1; }
    e2.valid = true;
    e2.kind = kind;
    e2.key_a = a;
    e2.key_b = b;
    e2.key_name = name_id;
    e2.epoch = s.epoch;
    e2.answer = answer;
    e2.fail = fail;
    e2.side = side;
}

// ── The solver ──────────────────────────────────────────────────────────────
//
// Every rule below answers the same three-way question, and the distinction
// between "no" and "not yet" is the whole reason this module exists. `false`
// with a Failure is a real error the user must fix. `false` with no Failure and
// a `defer` request is a question that a later binding may flip.
//
// The rules read the TypeTable at the moment they run -- never a snapshot --
// because `tt.find` is what follows the substitution after variables bind.

// A variable is DECIDABLE only once it has been bound to something concrete, or
// once it is being asked against another variable. `T <: i64` with T unbound is
// not false; it is undecided.
fn bool ob_is_undecided(pfront_types::TypeTable* tt, int ty)
{
    int r = tt.find(ty);
    if ((usz)r >= tt.count) { return false; }
    return tt.nodes[r].kind == pfront_types::TyKind.TY_VAR;
}

fn bool ob_both_undecided(pfront_types::TypeTable* tt, int a, int b)
{
    return ob_is_undecided(tt, a) && ob_is_undecided(tt, b);
}

// True when a set operator (intersection or negation) is reachable from the
// node. The subtype bridge only translates fixed-width ints and floats into
// the engine's store when the query contains a set type, and the TypeTable
// decision procedure is consulted over exactly the same fragment.
fn bool ob_has_set(pfront_types::TypeTable* tt, int id, int depth)
{
    if (id <= 0 || depth > 24) { return false; }
    int r = tt.find(id);
    if (r <= 0 || (usz)r >= tt.count) { return false; }
    pfront_types::TyNode* n = &tt.nodes[(usz)r];
    if (n.kind == pfront_types::TyKind.TY_INTERSECT || n.kind == pfront_types::TyKind.TY_NEGATION)
    {
        return true;
    }
    for (usz i = 0; i < n.arg_count; i++)
    {
        if (ob_has_set(tt, n.args[i], depth + 1)) { return true; }
    }
    return false;
}

// The pairs the retired bridge translated -- the grammar the set algebra can
// see, and therefore the scope in which the procedure's verdict may reject or
// admit an obligation. Everything else (shape atoms, unification variables,
// ordinary nominals) stays with the structural diagnostics, which name the
// mismatch far more precisely than a set sentence would. This mirrors the old
// translate grammar faithfully: numerics only when the pair is set-shaped
// (the bridge's numeric_ok), rows only for structural (non-open) struct
// decls, no pointers, references, arrays, tuples, functions, or variables.
fn bool ob_tt_scope(pfront_types::TypeTable* tt, int id, bool numeric_ok, int depth)
{
    if (depth > 32 || id < 0 || (usz)id >= tt.count) { return false; }
    int r = tt.find(id);
    if (r <= 0 || (usz)r >= tt.count) { return false; }
    pfront_types::TyNode* n = &tt.nodes[(usz)r];
    switch (n.kind)
    {
        case pfront_types::TyKind.TY_ERROR:
        case pfront_types::TyKind.TY_NEVER:
        case pfront_types::TyKind.TY_TOP:
        case pfront_types::TyKind.TY_BOOL:
        case pfront_types::TyKind.TY_CHAR:
        case pfront_types::TyKind.TY_STRING:
        case pfront_types::TyKind.TY_UNIT:
            return true;
        case pfront_types::TyKind.TY_INT:
        case pfront_types::TyKind.TY_FLOAT:
            return numeric_ok;
        case pfront_types::TyKind.TY_INTERSECT:
        case pfront_types::TyKind.TY_NEGATION:
        case pfront_types::TyKind.TY_UNION:
        {
            if (n.arg_count == 0) { return false; }
            for (usz i = 0; i < n.arg_count; i++)
            {
                if (!ob_tt_scope(tt, n.args[i], numeric_ok, depth + 1)) { return false; }
            }
            return true;
        }
        case pfront_types::TyKind.TY_OPTION:
        case pfront_types::TyKind.TY_MU:
            return n.arg_count > 0 && ob_tt_scope(tt, n.args[0], numeric_ok, depth + 1);
        case pfront_types::TyKind.TY_RECORD:
        {
            if (n.arg_count == 0) { return false; }
            for (usz i = 0; i + 1 < n.arg_count; i += 2)
            {
                if (!ob_tt_scope(tt, n.args[i + 1], numeric_ok, depth + 1)) { return false; }
            }
            return true;
        }
        case pfront_types::TyKind.TY_NAMED:
        {
            // Structural rows only, exactly as translate_row demanded.
            pfront_core::PNode* d = n.decl;
            if (d == null || d.kind != pfront_core::NodeKind.N_DECL_STRUCT
                || (d.flags & pfront_core::NF_STRUCTURAL) == 0
                || (d.flags & pfront_core::NF_OPENROW) != 0)
            {
                return false;
            }
            for (usz i = 0; i + 1 < n.arg_count; i += 2)
            {
                if (!ob_tt_scope(tt, n.args[i + 1], numeric_ok, depth + 1)) { return false; }
            }
            return true;
        }
        default:
            // TY_VAR, TY_MUVAR, shapes (ptr/ref/slice/array/tuple/fn/code),
            // and anything newer: not in the algebra's grammar.
            return false;
    }
}

// Map a unification failure onto the obligation algebra. The two enums are
// deliberately separate -- UnifyResult belongs to the table and knows nothing
// about obligations -- so this is the single place they meet.
fn ObFail ob_from_unify(pfront_types::UnifyResult r)
{
    switch (r)
    {
        case pfront_types::UnifyResult.UNIFY_OK:       return ObFail.OB_OK;
        case pfront_types::UnifyResult.UNIFY_OCCURS:   return ObFail.OB_OCCURS;
        case pfront_types::UnifyResult.UNIFY_ARITY:    return ObFail.OB_ARITY;
        case pfront_types::UnifyResult.UNIFY_DEPTH:    return ObFail.OB_DEPTH;
        case pfront_types::UnifyResult.UNIFY_MISMATCH: return ObFail.OB_MISMATCH;
        default:                                       return ObFail.OB_INTERNAL;
    }
}

// Build the sentence a theory-backed rejection contributes.
//
// This must say something the generic sentence does not, because the generic
// sentence ("`X` is not `Y`") is the one it is replacing. Repeating the two type
// names in different words would be noise, so what this adds is the one fact
// only the algebra knows: both types were READ into the same set model and the
// model separated them. That is strictly stronger than "the shapes differ" --
// a type the bridge cannot represent is never refuted this way, so a refusal
// here means the two were comparable and still did not contain each other.
//
// The rendering is into a heap buffer rather than the obligation struct because
// it is produced only for obligations that actually fail and are actually
// explained; the struct is fixed-size and lives in a 16k-element array.
fn char* sub_reason_string(pfront_types::TypeTable* tt, int a, int b)
{
    const usz TSB_REASON_CAP = 192;
    const usz RS_CAP = TSB_REASON_CAP;
    char* buf = (char*)malloc(RS_CAP);
    if (buf == null) { return null; }
    usz pos = 0;
    tt.write(a, buf, RS_CAP, &pos, 0);
    static char* mid = " and ";
    usz i = 0;
    while (mid[i] != 0 && pos + 1 < RS_CAP) { buf[pos] = mid[i]; pos = pos + 1; i = i + 1; }
    tt.write(b, buf, RS_CAP, &pos, 0);
    static char* tail = " are disjoint in the set algebra: no value is in both";
    i = 0;
    while (tail[i] != 0 && pos + 1 < RS_CAP) { buf[pos] = tail[i]; pos = pos + 1; i = i + 1; }
    buf[pos < RS_CAP ? pos : RS_CAP - 1] = 0;
    return buf;
}

// Is the mismatch one that a reader can act on more precisely than "different"?
// `i64` against `i32` and `i32` against `u32` need different sentences, and
// generic-instance mismatches (named types) should stay generic because a
// width/signedness remark about a struct would be nonsense.
fn bool ob_diagnose_numeric(pfront_types::TypeTable* tt, int a, int b,
                            ObFail* fail, ObSide* side)
{
    int ra = tt.find(a);
    int rb = tt.find(b);
    if ((usz)ra >= tt.count || (usz)rb >= tt.count) { return false; }
    pfront_types::TyNode* na = &tt.nodes[ra];
    pfront_types::TyNode* nb = &tt.nodes[rb];
    if (na.kind != pfront_types::TyKind.TY_INT || nb.kind != pfront_types::TyKind.TY_INT)
    {
        return false;
    }
    if (na.is_signed != nb.is_signed)
    {
        *fail = ObFail.OB_SIGNEDNESS;
        *side = ObSide.OB_SIDE_LEFT;
        return true;
    }
    if (na.bits != nb.bits)
    {
        *fail = ObFail.OB_WIDENING;
        *side = ObSide.OB_SIDE_LEFT;
        return true;
    }
    return false;
}

// ── Rule: OB_SUBTYPE ────────────────────────────────────────────────────────
//
// The order of attempts matters. UNIFY first, because a variable on either side
// must be BOUND rather than merely compared -- `let mut xs : T = mk()` should
// solve T, not just report that T is a subtype of itself. SUBTYPE second, for
// the cases unification cannot express (never <: T, T <: top, unions).
// Integer widening that loses no value: a narrower integer into a wider one of
// the same signedness, or an unsigned integer into a wider signed one (u8 fits
// i16). Narrowing and sign-changing conversions are not widening; they keep
// needing an explicit `as`.
fn bool ob_lossless_widening(pfront_types::TypeTable* tt, int a, int b)
{
    int ra = tt.find(a);
    int rb = tt.find(b);
    if ((usz)ra >= tt.count || (usz)rb >= tt.count) { return false; }
    pfront_types::TyNode* na = &tt.nodes[ra];
    pfront_types::TyNode* nb = &tt.nodes[rb];
    if (na.kind != pfront_types::TyKind.TY_INT || nb.kind != pfront_types::TyKind.TY_INT)
    {
        return false;
    }
    if (na.bits > nb.bits) { return false; }
    if (na.is_signed == nb.is_signed) { return true; }
    return !na.is_signed && nb.is_signed && nb.bits > na.bits;
}

fn void ObligationSet.solve_subtype(ObligationSet* s, int id)
{
    Obligation* o = &s.obls[id];
    pfront_types::TypeTable* tt = s.tt;

    // NOT YET: an unbound variable on one side and nothing concrete on the
    // other cannot be decided without guessing. Parking is the correct answer;
    // binding here would be the premature-instantiation bug that makes generic
    // code fail in ways the author cannot see.
    if (ob_is_undecided(tt, o.a) && ob_is_undecided(tt, o.b))
    {
        o.deferred = true;
        return;
    }

    // Mark before unifying: a FAILED unify may still have bound variables on
    // the way to the element that disagreed, and those bindings have no
    // justification once the obligation is reported as failed.
    usz trmark = s.mark_trail();
    pfront_types::UnifyResult u = tt.unify(o.a, o.b, 0);
    if (u == pfront_types::UnifyResult.UNIFY_OK)
    {
        s.commit_trail();
        // A successful unification CHANGES the substitution, so every cached
        // answer predates it.
        s.bump();
        o.solved = true;
        o.fail = ObFail.OB_OK;
        o.epoch = s.epoch;
        s.solved = s.solved + 1;
        return;
    }

    // Unification failed, but subtyping may still hold: `u8 <: i64` is not a
    // unification (they are different types) yet is a perfectly good subtype.
    // The subtype walk can bind variables too, so the mark stays live through it.
    if (tt.subtype(o.a, o.b, 0))
    {
        s.commit_trail();
        o.solved = true;
        o.fail = ObFail.OB_OK;
        o.epoch = s.epoch;
        s.solved = s.solved + 1;
        return;
    }

    char* theory_reason = null;
    // Lossless integer widening is a subtype. The emitter extends the value to
    // the wider type (fit_to: zext for an unsigned source, sext for a signed).
    if (u != pfront_types::UnifyResult.UNIFY_OK && ob_lossless_widening(tt, o.a, o.b))
    {
        s.commit_trail();
        o.solved = true;
        o.fail = ObFail.OB_OK;
        o.epoch = s.epoch;
        s.solved = s.solved + 1;
        return;
    }
    ObFail f = ob_from_unify(u);
    /*
     Third attempt: the theory layer -- the TypeTable decision procedure
     (theory_subtype_tt), now without the engine behind it.

     Reaching here means unify failed AND the flat relation says no containment.
     That is exactly the pair of answers a structural walk is worst at: it has
     no notion of a type being COVERED by a union it is not syntactically inside
     of, it reduces intersections to a special case, and it cannot reason about
     complements at all beyond `!X <= !Y`. The procedure decides containment in
     a set algebra directly on the type nodes and can therefore prove
     `(i64 & u64) <= u64` and refute a widened union without walking the node
     graph.

     The verdict is honoured in one direction only. TRUE admits the obligation --
     the theory layer proved it, so the program is accepted. FALSE does NOT
     reject on its own: the layer only sees the set-shaped fragment of the type
     language, and a fragment is not entitled to condemn a whole type. A FALSE
     is recorded as a REASON for the rejection the flat relation has already
     reached, which is what turns "these types differ" into a sentence naming
     the algebra. UNKNOWN leaves the failure as it was -- except that the
     procedure's record-composition (flat + the record width overlay, the
     relation theory_records certifies) still gets one more try, because the
     flat walk has already said no and the width overlay is exactly the proof
     class the old engine added on top of it.
    */
    /*
     Two refutation sources, exactly as before Stage 5. (1) Any set-shaped
     pair goes to the procedure regardless of the rest of its grammar: the
     clause walk distributes negations and can refute a pair through one
     decidable arm while an unrelated arm holds an opaque nominal (this is
     what rejects `0i32` against `¬(Opaque ∪ i32) ∩ i32` without translating
     the pointer). (2) Pairs inside the retired bridge's translation grammar
     -- prims, rows, options -- are decided the same way, which keeps the
     OB_DISJOINT sentence on plain prim mismatches like bool vs str. UNKNOWN
     is silent: a fragment is not entitled to condemn a whole type, and an
     unresolved proof is information, not agreement.
    */
    bool set_shaped = ob_has_set(tt, o.a, 0) || ob_has_set(tt, o.b, 0);
    bool numeric_ok = set_shaped;
    bool bridge_grammar = ob_tt_scope(tt, o.a, numeric_ok, 0)
                       && ob_tt_scope(tt, o.b, numeric_ok, 0);
    if (set_shaped || bridge_grammar)
    {
        int tt_v = theory_subtype_tt::tt_subtype(tt, o.a, o.b);
        if (tt_v == theory_subtype_tt::TRI_TRUE)
        {
            s.commit_trail();
            o.solved = true;
            o.fail = ObFail.OB_OK;
            o.epoch = s.epoch;
            s.solved = s.solved + 1;
            return;
        }
        if (tt_v == theory_subtype_tt::TRI_FALSE)
        {
            /*
             Record WHICH refusal this was, not just that it happened. A refuted
             set relation and a structural mismatch are different facts about a
             program, and a reader who is told the wrong one goes looking in the
             wrong place. The procedure refutes only types it fully decided, so
             this class can be trusted for the set-shaped fragment.
            */
            f = ObFail.OB_DISJOINT;
            theory_reason = sub_reason_string(tt, o.a, o.b);
        }
    }

    // A symmetry check distinguishes "these are incompatible" from "these are
    // the same type on the wrong sides". The second is a very common author
    // mistake and deserves its own sentence.
    ObSide side = ObSide.OB_SIDE_NONE;
    if (f != ObFail.OB_DISJOINT && !ob_diagnose_numeric(tt, o.a, o.b, &f, &side))
    {
        if (tt.subtype(o.b, o.a, 0)) { side = ObSide.OB_SIDE_LEFT; }
        else { side = ObSide.OB_SIDE_RIGHT; }
    }
    // The obligation failed: discard every binding the attempt made.
    s.rollback_trail(trmark);
    o.fail = f;
    o.side = side;
    o.reason = theory_reason;
    o.epoch = s.epoch;
    s.failed = s.failed + 1;
}

// ── Rule: OB_EQUATE ─────────────────────────────────────────────────────────
//
// The two sides must be THE SAME type, with no subtyping allowed. Used where
// subtyping would be too permissive: the two arms of an `if` expression must
// agree exactly, or the join silently widens and the result type surprises.
fn void ObligationSet.solve_equate(ObligationSet* s, int id)
{
    Obligation* o = &s.obls[id];
    pfront_types::TypeTable* tt = s.tt;
    if (ob_is_undecided(tt, o.a) && ob_is_undecided(tt, o.b)) { o.deferred = true; return; }
    usz trmark = s.mark_trail();
    pfront_types::UnifyResult u = tt.unify(o.a, o.b, 0);
    if (u == pfront_types::UnifyResult.UNIFY_OK)
    {
        s.commit_trail();
        s.bump();
        o.solved = true;
        o.fail = ObFail.OB_OK;
        o.epoch = s.epoch;
        s.solved = s.solved + 1;
        return;
    }
    s.rollback_trail(trmark);
    ObFail f = ob_from_unify(u);
    ObSide side = ObSide.OB_SIDE_RIGHT;
    if (!ob_diagnose_numeric(tt, o.a, o.b, &f, &side)) { side = ObSide.OB_SIDE_RIGHT; }
    o.fail = f;
    o.side = side;
    o.epoch = s.epoch;
    s.failed = s.failed + 1;
}

// ── Rule: OB_HAS_BOOL ───────────────────────────────────────────────────────
//
// A condition. `is_var` means undecided, NOT failure: `if x` where x's type is
// still open gets parked, and the retry after the enclosing `let` binds catches
// it. Only a CONCRETE non-bool fails.
fn void ObligationSet.solve_has_bool(ObligationSet* s, int id)
{
    Obligation* o = &s.obls[id];
    pfront_types::TypeTable* tt = s.tt;
    if (ob_is_undecided(tt, o.a)) { o.deferred = true; return; }
    int r = tt.find(o.a);
    if ((usz)r >= tt.count)
    {
        o.fail = ObFail.OB_INTERNAL;
        o.side = ObSide.OB_SIDE_LEFT;
        o.epoch = s.epoch;
        s.failed = s.failed + 1;
        return;
    }
    if (tt.nodes[r].kind == pfront_types::TyKind.TY_BOOL)
    {
        o.solved = true;
        o.fail = ObFail.OB_OK;
        o.epoch = s.epoch;
        s.solved = s.solved + 1;
        return;
    }
    // TY_ERROR is the recovery type: it must never generate a second
    // diagnostic, or one mistake produces a cascade the author has to read
    // through. Treating it as "solved" keeps the error count honest.
    if (tt.nodes[r].kind == pfront_types::TyKind.TY_ERROR)
    {
        o.solved = true;
        o.epoch = s.epoch;
        return;
    }
    o.fail = ObFail.OB_NOT_BOOL;
    o.side = ObSide.OB_SIDE_LEFT;
    o.epoch = s.epoch;
    s.failed = s.failed + 1;
}

// ── Rule: OB_NUMERIC ────────────────────────────────────────────────────────
//
// Arithmetic. A numeric VARIABLE is accepted and CONSTRAINED rather than bound:
// `let x = 0` then `x + 1` must leave x as a numeric variable so a later
// annotation can still make it `u8`.
fn void ObligationSet.solve_numeric(ObligationSet* s, int id)
{
    Obligation* o = &s.obls[id];
    pfront_types::TypeTable* tt = s.tt;
    int r = tt.find(o.a);
    if ((usz)r >= tt.count)
    {
        o.fail = ObFail.OB_INTERNAL;
        o.epoch = s.epoch;
        s.failed = s.failed + 1;
        return;
    }
    pfront_types::TyNode* n = &tt.nodes[r];
    if (n.kind == pfront_types::TyKind.TY_VAR)
    {
        if (!n.is_numeric)
        {
            // Constrain in place: the variable stays a variable, but it may now
            // only be solved by a numeric type. This is a real mutation of the
            // table, so cached answers must not survive it.
            n.is_numeric = true;
            s.bump();
        }
        o.solved = true;
        o.fail = ObFail.OB_OK;
        o.epoch = s.epoch;
        s.solved = s.solved + 1;
        return;
    }
    if (tt.is_numeric_type(r))
    {
        o.solved = true;
        o.fail = ObFail.OB_OK;
        o.epoch = s.epoch;
        s.solved = s.solved + 1;
        return;
    }
    if (n.kind == pfront_types::TyKind.TY_ERROR)
    {
        o.solved = true;
        o.epoch = s.epoch;
        return;
    }
    o.fail = ObFail.OB_NOT_NUMERIC;
    o.side = ObSide.OB_SIDE_LEFT;
    o.epoch = s.epoch;
    s.failed = s.failed + 1;
}

// ── Rule: OB_INDEXABLE ──────────────────────────────────────────────────────
//
// `xs[i]`. Two questions in one obligation: is the container indexable, and is
// the index numeric (or a range)? The container half is checked first because
// "cannot index a i64" is the more useful sentence.
fn void ObligationSet.solve_indexable(ObligationSet* s, int id)
{
    Obligation* o = &s.obls[id];
    pfront_types::TypeTable* tt = s.tt;
    if (ob_is_undecided(tt, o.a)) { o.deferred = true; return; }
    int r = tt.find(o.a);
    if ((usz)r >= tt.count)
    {
        o.fail = ObFail.OB_INTERNAL;
        o.epoch = s.epoch;
        s.failed = s.failed + 1;
        return;
    }
    pfront_types::TyKind k = tt.nodes[r].kind;
    bool ok = k == pfront_types::TyKind.TY_ARRAY
           || k == pfront_types::TyKind.TY_SLICE
           || k == pfront_types::TyKind.TY_PTR
           || k == pfront_types::TyKind.TY_STRING
           || k == pfront_types::TyKind.TY_ERROR;
    if (!ok)
    {
        o.fail = ObFail.OB_NOT_INDEXABLE;
        o.side = ObSide.OB_SIDE_LEFT;
        o.epoch = s.epoch;
        s.failed = s.failed + 1;
        return;
    }
    // The index side: an unbound variable becomes numeric-constrained, a
    // concrete non-numeric type fails.
    if (o.b != pfront_types::NO_TYPE)
    {
        int ri = tt.find(o.b);
        if ((usz)ri < tt.count)
        {
            pfront_types::TyNode* ni = &tt.nodes[ri];
            if (ni.kind == pfront_types::TyKind.TY_VAR)
            {
                if (!ni.is_numeric) { ni.is_numeric = true; s.bump(); }
            }
            else if (!tt.is_numeric_type(ri) && ni.kind != pfront_types::TyKind.TY_ERROR)
            {
                o.fail = ObFail.OB_NOT_NUMERIC;
                o.side = ObSide.OB_SIDE_RIGHT;
                o.epoch = s.epoch;
                s.failed = s.failed + 1;
                return;
            }
        }
    }
    o.solved = true;
    o.fail = ObFail.OB_OK;
    o.epoch = s.epoch;
    s.solved = s.solved + 1;
}

// ── Rule: OB_CALLABLE ───────────────────────────────────────────────────────
//
// `f(args)`. The obligation's `a` is the callee type and `b` is the tuple of
// argument types. Arity is checked before parameters so that `f(a, b)` against a
// one-parameter fn says "arity" rather than blaming the first argument.
fn void ObligationSet.solve_callable(ObligationSet* s, int id)
{
    Obligation* o = &s.obls[id];
    pfront_types::TypeTable* tt = s.tt;
    if (ob_is_undecided(tt, o.a)) { o.deferred = true; return; }
    int rc = tt.find(o.a);
    if ((usz)rc >= tt.count)
    {
        o.fail = ObFail.OB_INTERNAL;
        o.epoch = s.epoch;
        s.failed = s.failed + 1;
        return;
    }
    pfront_types::TyNode* nc = &tt.nodes[rc];
    if (nc.kind == pfront_types::TyKind.TY_ERROR)
    {
        o.solved = true;
        o.epoch = s.epoch;
        return;
    }
    if (nc.kind != pfront_types::TyKind.TY_FN)
    {
        o.fail = ObFail.OB_NOT_CALLABLE;
        o.side = ObSide.OB_SIDE_LEFT;
        o.epoch = s.epoch;
        s.failed = s.failed + 1;
        return;
    }
    // The last child of a fn type is the RESULT; everything before it is a
    // parameter. An effect row may follow the result (see the printer's account
    // of the same shape), so the result is the last non-row child.
    usz nparams = 0;
    for (usz i = 0; i < nc.arg_count; i++)
    {
        int c = tt.find(nc.args[i]);
        (void)c;
        nparams = nparams + 1;
    }
    if (nparams > 0) { nparams = nparams - 1; }   // drop the result

    int rb = tt.find(o.b);
    usz nargs = 0;
    if ((usz)rb < tt.count && tt.nodes[rb].kind == pfront_types::TyKind.TY_TUPLE)
    {
        nargs = tt.nodes[rb].arg_count;
    }
    else if (o.b != pfront_types::NO_TYPE)
    {
        nargs = 1;
    }

    if (nargs != nparams)
    {
        o.fail = ObFail.OB_ARITY;
        o.side = ObSide.OB_SIDE_RIGHT;
        o.epoch = s.epoch;
        s.failed = s.failed + 1;
        return;
    }
    o.solved = true;
    o.fail = ObFail.OB_OK;
    o.epoch = s.epoch;
    s.solved = s.solved + 1;
}

// ── Rule: OB_ROW_SUBSET ─────────────────────────────────────────────────────
//
// Effect rows. A row is not yet a TyKind here, so by the time it reaches this
// rule it is an encoded integer: see ob_row_encode / ob_row_decode. Keeping the
// encoding local means the rest of the type world is unaffected, and when rows
// become real types this rule swaps its body without any caller changing.
const int OB_ROW_BITS = 32;

fn int ob_row_encode(ulong row)
{
    return (int)(row & 0xFFFFFFFF);
}

fn ulong ob_row_decode(int encoded)
{
    return (ulong)(uint)encoded;
}

fn void ObligationSet.solve_row_subset(ObligationSet* s, int id)
{
    Obligation* o = &s.obls[id];
    ulong have = ob_row_decode(o.a);
    ulong need = ob_row_decode(o.b);
    // A row containing `..r` is open: it can absorb effects it does not name,
    // so containment cannot be decided at this site and must be parked rather
    // than failed. NF_OPEN_ROW is the marker the parser already sets.
    if ((need & ~have) == 0)
    {
        o.solved = true;
        o.fail = ObFail.OB_OK;
        o.epoch = s.epoch;
        s.solved = s.solved + 1;
        return;
    }
    o.fail = ObFail.OB_ROW_ESCAPE;
    o.side = ObSide.OB_SIDE_LEFT;
    o.epoch = s.epoch;
    s.failed = s.failed + 1;
}

// ── Dispatch and deferral ───────────────────────────────────────────────────

fn void ObligationSet.solve_one(ObligationSet* s, int id)
{
    Obligation* o = &s.obls[id];
    o.deferred = false;
    switch (o.kind)
    {
        case OblKind.OB_SUBTYPE:   s.solve_subtype(id);   return;
        case OblKind.OB_EQUATE:    s.solve_equate(id);    return;
        case OblKind.OB_HAS_BOOL:  s.solve_has_bool(id);  return;
        case OblKind.OB_NUMERIC:   s.solve_numeric(id);   return;
        case OblKind.OB_INDEXABLE: s.solve_indexable(id); return;
        case OblKind.OB_CALLABLE:  s.solve_callable(id);  return;
        case OblKind.OB_ROW_SUBSET: s.solve_row_subset(id); return;
        case OblKind.OB_FIELD:
        {
            /*
             Field lookup is not a decision this module can make on its own: it
             needs the resolver's field table, which lives in pfront_resolve.
             The obligation is therefore recorded and answered by the resolver
             via ob_report_field, so that the typing pass and the resolver share
             one queue of pending questions instead of two.
            */
            o.deferred = true;
            return;
        }
    }
    o.fail = ObFail.OB_INTERNAL;
    o.epoch = s.epoch;
    s.failed = s.failed + 1;
}

// Answer a deferred field obligation from the resolver.
fn void ObligationSet.report_field(ObligationSet* s, int id, bool exists, bool type_ok)
{
    if (id == OB_NO_ID || (usz)id >= s.count) { return; }
    Obligation* o = &s.obls[id];
    o.deferred = false;
    o.epoch = s.epoch;
    if (!exists)
    {
        o.fail = ObFail.OB_NO_FIELD;
        o.side = ObSide.OB_SIDE_LEFT;
        s.failed = s.failed + 1;
        return;
    }
    if (!type_ok)
    {
        o.fail = ObFail.OB_FIELD_TYPE;
        o.side = ObSide.OB_SIDE_RIGHT;
        s.failed = s.failed + 1;
        return;
    }
    o.solved = true;
    o.fail = ObFail.OB_OK;
    s.solved = s.solved + 1;
}

// Ask one obligation, using the cache where it can, and record the answer.
//
// This is the entry point a caller uses when it needs an answer IMMEDIATELY
// (as opposed to queueing one for a later round). The cache is consulted on the
// COMPRESSED ROOTS, because that is what makes two asks about the same pair
// genuinely the same question.
fn bool ObligationSet.ask(ObligationSet* s, int id)
{
    if (id == OB_NO_ID || (usz)id >= s.count) { return true; }
    Obligation* o = &s.obls[id];
    int ra = s.tt.find(o.a);
    int rb = s.tt.find(o.b);
    int hit = s.cache_find(o.kind, ra, rb, o.name_id);
    if (hit >= 0)
    {
        ObCacheEntry* e = &s.cache[(usz)hit];
        s.cache_hits = s.cache_hits + 1;
        o.solved = e.answer;
        o.fail = e.fail;
        o.side = e.side;
        o.epoch = s.epoch;
        if (!e.answer) { s.failed = s.failed + 1; }
        return e.answer;
    }
    s.cache_misses = s.cache_misses + 1;
    s.solve_one(id);
    if (o.deferred) { s.queue_deferred(id); return true; }
    s.cache_put(o.kind, ra, rb, o.name_id, o.solved, o.fail, o.side);
    return o.solved;
}

fn void ObligationSet.queue_deferred(ObligationSet* s, int id)
{
    if (s.deferred_count >= OB_MAX) { s.overflow = true; return; }
    // Do not queue the same obligation twice: a retry loop that re-adds an
    // undecidable obligation grows without bound and never terminates.
    for (usz i = 0; i < s.deferred_count; i++)
    {
        if (s.deferred[i] == id) { return; }
    }
    s.deferred[s.deferred_count] = id;
    s.deferred_count = s.deferred_count + 1;
    s.deferred_total = s.deferred_total + 1;
}

// ── Solving rounds ──────────────────────────────────────────────────────────
//
// Deferred obligations are retried after every bind. The loop terminates because
// a round that binds nothing cannot enable anything: each obligation's decision
// depends only on the substitution, so if round N leaves the substitution
// unchanged and still cannot decide, round N+1 cannot either. `max_rounds` is
// still capped, because a solver that relies on an argument for termination
// should also survive its argument being wrong.
const int OB_MAX_ROUNDS = 16;

fn usz ObligationSet.solve_pending(ObligationSet* s)
{
    usz newly = 0;
    for (int round = 0; round < OB_MAX_ROUNDS; round++)
    {
        if (s.deferred_count == 0) { break; }
        usz before_epoch = s.epoch;
        int[OB_MAX] carry;
        usz ncarry = 0;
        usz round_solved = 0;
        for (usz i = 0; i < s.deferred_count; i++)
        {
            int id = s.deferred[i];
            if ((usz)id >= s.count) { continue; }
            Obligation* o = &s.obls[id];
            if (o.solved || o.fail != ObFail.OB_OK) { continue; }
            s.retried = s.retried + 1;
            bool was_solved = o.solved;
            ObFail was_fail = o.fail;
            s.solve_one(id);
            if (o.deferred)
            {
                if (ncarry < OB_MAX) { carry[ncarry] = id; ncarry = ncarry + 1; }
            }
            else if (o.solved && !was_solved)
            {
                round_solved = round_solved + 1;
                newly = newly + 1;
            }
            else if (!o.solved && o.fail != ObFail.OB_OK && was_fail == ObFail.OB_OK)
            {
                // A deferred obligation that became DECIDABLY false is an error
                // now; it stops being carried.
                round_solved = round_solved + 1;
            }
        }
        for (usz i = 0; i < ncarry; i++) { s.deferred[i] = carry[i]; }
        s.deferred_count = ncarry;
        if (ncarry == 0) { break; }
        if (s.epoch == before_epoch && round_solved == 0) { break; }
    }
    return newly;
}

// Anything still deferred after the last round had a variable that never got
// bound. That is NOT a user error in itself -- an unconstrained generic is legal
// -- but at a USE site it means the type was never determined, which is. The
// caller decides which of the two applies; this reports the set.
fn usz ObligationSet.remaining(ObligationSet* s)
{
    usz n = 0;
    for (usz i = 0; i < s.count; i++)
    {
        Obligation* o = &s.obls[i];
        if (o.deferred && !o.solved && o.fail == ObFail.OB_OK) { n = n + 1; }
    }
    return n;
}

// ── Explanation ─────────────────────────────────────────────────────────────
//
// EVERY sentence a user sees about a type error is produced here. Keeping them in
// one place is what makes it possible to change the wording -- or later, to
// attach machine-applicable suggestions -- without touching a solver rule.
//
// The shape of each sentence is "what was required, and how the value failed to
// meet it", never "type error". A message that only restates the failure is a
// message the user has to decode.

fn char* ob_fail_phrase(ObFail f)
{
    switch (f)
    {
        case ObFail.OB_OK:            return "ok";
        case ObFail.OB_MISMATCH:      return "different types";
        case ObFail.OB_WIDENING:      return "different integer width";
        case ObFail.OB_SIGNEDNESS:    return "signedness differs";
        case ObFail.OB_MUTABILITY:    return "mutability differs";
        case ObFail.OB_ARITY:         return "different number of elements";
        case ObFail.OB_OCCURS:        return "would make the type refer to itself";
        case ObFail.OB_NOT_BOOL:      return "not a condition";
        case ObFail.OB_NOT_NUMERIC:   return "arithmetic on a non-numeric type";
        case ObFail.OB_NOT_CALLABLE:  return "not callable";
        case ObFail.OB_NOT_INDEXABLE: return "not indexable";
        case ObFail.OB_NO_FIELD:      return "no such field";
        case ObFail.OB_FIELD_TYPE:    return "field has a different type";
        case ObFail.OB_ROW_ESCAPE:    return "effect not declared by the row";
        case ObFail.OB_DISJOINT:      return "the two types share no value";
        case ObFail.OB_UNRESOLVED:    return "type was never determined";
        case ObFail.OB_DEPTH:         return "type nesting too deep";
        case ObFail.OB_INTERNAL:      return "internal solver error";
        default:                      return "unknown";
    }
}

// The diagnostic code for a failure. Codes are STABLE and are part of the
// compiler's contract: a code that changes meaning breaks every downstream
// allow-list and every test fixture that names it. The 36xx block is type
// errors; 37xx is obligations specifically, so a reader can tell "the checker
// rejected this" from "the solver could not decide".
// Named spellings for the codes the switch hands out, so a reader can tell
// which site emits which number without counting columns. c3c 0.8.6 rejects
// `pub const`, so a site in another module that wants the number spells the
// literal (the checker's two row-miss sites do, with a note) -- test-codes
// keeps the derived index honest either way.
const int E_OB_NOT_BOOL      = 3701;
const int E_OB_NOT_NUMERIC   = 3702;
const int E_OB_NOT_CALLABLE  = 3703;
const int E_OB_NOT_INDEXABLE = 3704;
const int E_ROW_NO_FIELD     = 3705;
const int E_OB_FIELD_TYPE    = 3706;
const int E_OB_ROW_ESCAPE    = 3707;
const int E_OB_DISJOINT      = 3716;

fn int ob_fail_code(ObFail f, OblKind k)
{
    switch (f)
    {
        case ObFail.OB_NOT_BOOL:      return E_OB_NOT_BOOL;
        case ObFail.OB_NOT_NUMERIC:   return E_OB_NOT_NUMERIC;
        case ObFail.OB_NOT_CALLABLE:  return E_OB_NOT_CALLABLE;
        case ObFail.OB_NOT_INDEXABLE: return E_OB_NOT_INDEXABLE;
        case ObFail.OB_NO_FIELD:      return E_ROW_NO_FIELD;
        case ObFail.OB_FIELD_TYPE:    return 3706;
        case ObFail.OB_ROW_ESCAPE:    return 3707;
        case ObFail.OB_DISJOINT:      return 3716;
        case ObFail.OB_OCCURS:        return 3708;
        case ObFail.OB_ARITY:         return 3709;
        case ObFail.OB_UNRESOLVED:    return 3710;
        case ObFail.OB_DEPTH:         return 3711;
        case ObFail.OB_INTERNAL:      return 3799;
        case ObFail.OB_WIDENING:      return 3712;
        case ObFail.OB_SIGNEDNESS:    return 3713;
        case ObFail.OB_MUTABILITY:    return 3714;
        default:
            // A plain mismatch keeps the caller's kind so that "an if's arms
            // disagree" and "an argument disagrees" are distinguishable.
            if (k == OblKind.OB_EQUATE) { return 3715; }
            return 3700;
    }
}

// Render an obligation as a one-line description, into a caller buffer so no
// allocation is needed and no lifetime rule is implied.
fn void ObligationSet.explain(ObligationSet* s, int id, char* buf, usz cap)
{
    if (buf == null || cap == 0) { return; }
    buf[0] = 0;
    if (id == OB_NO_ID || (usz)id >= s.count) { return; }
    Obligation* o = &s.obls[id];

    char[256] ba;
    char[256] bb;
    usz pa = 0;
    usz pb = 0;
    ba[0] = 0;
    bb[0] = 0;
    if (o.kind != OblKind.OB_HAS_BOOL && o.kind != OblKind.OB_NUMERIC
     && o.kind != OblKind.OB_INDEXABLE && o.kind != OblKind.OB_CALLABLE
     && o.kind != OblKind.OB_ROW_SUBSET)
    {
        s.tt.write(o.a, &ba[0], 256, &pa, 0);
        s.tt.write(o.b, &bb[0], 256, &pb, 0);
    }
    else if (o.kind == OblKind.OB_NUMERIC || o.kind == OblKind.OB_HAS_BOOL)
    {
        s.tt.write(o.a, &ba[0], 256, &pa, 0);
    }
    else if (o.kind == OblKind.OB_INDEXABLE)
    {
        s.tt.write(o.a, &ba[0], 256, &pa, 0);
        if (o.b != pfront_types::NO_TYPE) { s.tt.write(o.b, &bb[0], 256, &pb, 0); }
    }
    else if (o.kind == OblKind.OB_CALLABLE)
    {
        s.tt.write(o.a, &ba[0], 256, &pa, 0);
    }

    usz pos = 0;
    // "X is not a condition" reads better than "expected bool, found X", and the
    // difference is entirely in which noun comes first.
    switch (o.fail)
    {
        case ObFail.OB_NOT_BOOL:
            obl_append(buf, cap, &pos, &ba[0]);
            obl_append(buf, cap, &pos, " is not a condition; `if` and `while` need `bool`");
            return;
        case ObFail.OB_NOT_NUMERIC:
            if (o.side == ObSide.OB_SIDE_RIGHT)
            {
                obl_append(buf, cap, &pos, "index `");
                obl_append(buf, cap, &pos, &bb[0]);
                obl_append(buf, cap, &pos, "` is not an integer");
            }
            else
            {
                obl_append(buf, cap, &pos, &ba[0]);
                obl_append(buf, cap, &pos, " does not support arithmetic");
            }
            return;
        case ObFail.OB_NOT_CALLABLE:
            obl_append(buf, cap, &pos, &ba[0]);
            obl_append(buf, cap, &pos, " is not callable");
            return;
        case ObFail.OB_NOT_INDEXABLE:
            obl_append(buf, cap, &pos, &ba[0]);
            obl_append(buf, cap, &pos, " cannot be indexed");
            return;
        case ObFail.OB_NO_FIELD:
            obl_append(buf, cap, &pos, &ba[0]);
            obl_append(buf, cap, &pos, " has no such field");
            return;
        case ObFail.OB_FIELD_TYPE:
            obl_append(buf, cap, &pos, "field has type ");
            obl_append(buf, cap, &pos, &bb[0]);
            obl_append(buf, cap, &pos, ", but the value written to it is ");
            obl_append(buf, cap, &pos, &ba[0]);
            return;
        case ObFail.OB_WIDENING:
            obl_append(buf, cap, &pos, "integer width differs: ");
            obl_append(buf, cap, &pos, &ba[0]);
            obl_append(buf, cap, &pos, " where ");
            obl_append(buf, cap, &pos, &bb[0]);
            obl_append(buf, cap, &pos, " is required; add an explicit `as`");
            return;
        case ObFail.OB_SIGNEDNESS:
            obl_append(buf, cap, &pos, "signedness differs: ");
            obl_append(buf, cap, &pos, &ba[0]);
            obl_append(buf, cap, &pos, " where ");
            obl_append(buf, cap, &pos, &bb[0]);
            obl_append(buf, cap, &pos, " is required; add an explicit `as`");
            return;
        case ObFail.OB_OCCURS:
            obl_append(buf, cap, &pos, &ba[0]);
            obl_append(buf, cap, &pos, " cannot contain ");
            obl_append(buf, cap, &pos, &bb[0]);
            obl_append(buf, cap, &pos, ": the type would refer to itself");
            return;
        case ObFail.OB_ARITY:
            obl_append(buf, cap, &pos, "wrong number of elements: ");
            obl_append(buf, cap, &pos, &ba[0]);
            obl_append(buf, cap, &pos, " against ");
            obl_append(buf, cap, &pos, &bb[0]);
            return;
        case ObFail.OB_ROW_ESCAPE:
            obl_append(buf, cap, &pos, "this call performs an effect the declared row does not list");
            return;
        case ObFail.OB_DISJOINT:
            obl_append(buf, cap, &pos, "the set algebra separates ");
            obl_append(buf, cap, &pos, &ba[0]);
            obl_append(buf, cap, &pos, " from ");
            obl_append(buf, cap, &pos, &bb[0]);
            obl_append(buf, cap, &pos, ": they share no value");
            return;
        case ObFail.OB_DEPTH:
            obl_append(buf, cap, &pos, "type nesting exceeded the limit while checking ");
            obl_append(buf, cap, &pos, &ba[0]);
            return;
        case ObFail.OB_INTERNAL:
            obl_append(buf, cap, &pos, "internal solver error while checking ");
            obl_append(buf, cap, &pos, &ba[0]);
            return;
        default:
            break;
    }

    /*
     The theory engine's sentence, when it has one.

     This is checked before the generic case because it is strictly more
     informative: it names both types AND states that they were compared inside
     the set algebra, which is what makes the refusal a proof rather than a
     failure to prove. Only obligations the bridge actually refuted carry it, so
     everything else falls through to the hand-written sentences above.
    */
    if (o.reason != null)
    {
        obl_append(buf, cap, &pos, o.reason);
        return;
    }

    // The general case. Which side to blame is not cosmetic: "expected bool,
    // found i64" and "expected i64, found bool" send the reader to different
    // lines, and a sentence that blames the wrong side is worse than none.
    if (o.side == ObSide.OB_SIDE_LEFT)
    {
        obl_append(buf, cap, &pos, "expected ");
        obl_append(buf, cap, &pos, &bb[0]);
        obl_append(buf, cap, &pos, ", found ");
        obl_append(buf, cap, &pos, &ba[0]);
    }
    else
    {
        obl_append(buf, cap, &pos, &ba[0]);
        obl_append(buf, cap, &pos, " is not ");
        obl_append(buf, cap, &pos, &bb[0]);
    }
}

// Bounded append. `pos` carries the write cursor so a chain of appends is one
// pass and cannot overflow: every write checks the remaining capacity, and the
// final byte is always a NUL.
fn void obl_append(char* buf, usz cap, usz* pos, char* s)
{
    if (s == null) { return; }
    usz i = 0;
    while (s[i] != 0)
    {
        if (*pos + 1 >= cap) { buf[cap - 1] = 0; return; }
        buf[*pos] = s[i];
        *pos = *pos + 1;
        i = i + 1;
    }
    buf[*pos] = 0;
}

// A suggestion, when the algebra makes one obvious. Returning the type name to
// insert keeps the caller free to render it however it likes -- as a `note:`,
// as a fix-it, or not at all.
fn bool ObligationSet.suggest(ObligationSet* s, int id, char* buf, usz cap)
{
    if (buf == null || cap == 0) { return false; }
    buf[0] = 0;
    if (id == OB_NO_ID || (usz)id >= s.count) { return false; }
    Obligation* o = &s.obls[id];
    if (!o.solved && (o.fail == ObFail.OB_WIDENING || o.fail == ObFail.OB_SIGNEDNESS))
    {
        usz pos = 0;
        char[256] bb;
        usz pb = 0;
        bb[0] = 0;
        s.tt.write(o.b, &bb[0], 256, &pb, 0);
        obl_append(buf, cap, &pos, "`as ");
        obl_append(buf, cap, &pos, &bb[0]);
        obl_append(buf, cap, &pos, "`");
        return true;
    }
    return false;
}

// ── Reporting ───────────────────────────────────────────────────────────────

fn void ObligationSet.report(ObligationSet* s)
{
    printf("  obligations      : %d created, %d solved, %d failed, %d deferred (%d retried)\n",
           (int)s.created, (int)s.solved, (int)s.failed, (int)s.deferred_total, (int)s.retried);
    printf("  obligation cache : %d hits, %d misses, %d epoch evictions (epoch %d)\n",
           (int)s.cache_hits, (int)s.cache_misses, (int)s.cache_evictions, (int)s.epoch);
    usz pending = s.remaining();
    if (pending > 0)
    {
        printf("  obligations open : %d undecided after %d rounds\n", (int)pending, OB_MAX_ROUNDS);
    }
    if (s.overflow)
    {
        printf("  obligations OVERFLOW: the set is full; checks were dropped\n");
    }
}

extern fn int printf(char* fmt, ...);
