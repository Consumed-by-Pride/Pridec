// ============================================================================
// pfront_subtypebridge.c3 — make theory_subtype_engine decide pfront_types
// ----------------------------------------------------------------------------
// 47,000 lines of theory sit in this repository and, until this file, none of it
// could reject or accept a program. `theory_subtype_engine.c3` is a genuine
// three-valued containment decision procedure over a set-algebra type store
// (`theory_setops.c3`): it eliminates unions, intersections and negations into
// DNF clauses, cross-multiplies them, and decides pairwise satisfiability with
// prim-disjointness rules. It is the right tool for set-kind subtyping.
//
// It has also never been called by the compiler. `TypeTable.subtype` is a
// separate, simpler implementation that does not model complement at all.
//
// This file is the seam. It gives the theory engine a translation from
// `TypeTable` ids into `TypeStore` ids, asks it, and -- crucially -- decides when
// NOT to trust the answer.
//
// ── Why a translation and not a merge ──────────────────────────────────────
//
// The two stores are genuinely different and merging them would be a rewrite of
// the front end:
//
//   TypeTable   flat array, hash-consed, ids stable, primitives cached, vars
//               carry union-find links. Its lattice is: top, bottom, union,
//               intersect, negation, named, tuple, array, ptr, slice, fn, var.
//   TypeStore   hash-consed nodes with n-ary unions/intersections, plus records,
//               arrows, μ-recursion and a `Field` map that TypeTable has none of.
//
// TypeStore is strictly richer in the set-algebra direction and strictly poorer
// in the one place it matters here: it has NO unification variables. A `TY_VAR`
// cannot be represented as a StNode, because a variable is not a set -- it is a
// hole that gets filled later.
//
// That single absence determines the whole design below.
//
// ── The three answers, and what UNKNOWN means ──────────────────────────────
//
// The engine returns TRI_TRUE, TRI_FALSE or TRI_UNKNOWN, and UNKNOWN arrives
// from four distinct causes: a cap was hit (SE_MAX_CLAUSE, SE_MAX_DEPTH), a
// negation could not be eliminated, a variable was involved, or the clause set
// overflowed. Collapsing those into "false" would make the compiler reject valid
// programs whenever a heuristic cap fired, so this bridge maps:
//
//   TRI_TRUE   -> yes
//   TRI_FALSE  -> no, WITH a reason from the engine
//   TRI_UNKNOWN -> defer: fall back to TypeTable.subtype, and if THAT also cannot
//                  decide (a variable is involved), leave the obligation deferred
//                  so a later binding can settle it.
//
// ── Why the variables force a fallback rather than a translation ────────────
//
// A type containing an unbound variable is not a set: it denotes "some set". The
// sound answer for `T ≤ i64` with T free is UNKNOWN, not TRUE and not FALSE.
// `translate` therefore returns NOT_TRANSLATABLE when it meets a variable, and
// the caller defers. Translating it to TY_BOTTOM would be worse than useless --
// bottom ≤ everything is TRUE, so every obligation involving a fresh variable
// would silently pass.
//
// ── Where the answer is used ───────────────────────────────────────────────
//
// `ObligationSet.solve_subtype` already tries unify, then `tt.subtype`. This
// bridge becomes the third attempt: after subtyping fails, ask the theory
// engine, because it models complement and the flat relation does not. In
// practice that means `A ≤ B` where A is an intersection: `(i64 ∩ u64) ≤ u64`
// is true by clause reasoning and false by the flat relation, and the flat
// relation is what has been answering.
// ============================================================================

module pfront_subtypebridge;

import pfront_core;
import pfront_types;
import theory_setops;
import theory_subtype_engine;
import theory_subtype_tt;

const int TSB_NOT_TRANSLATABLE = -1;
const int TSB_ERROR            = -2;

const usz TSB_MAP_CAP = 32768;

// Result of one bridged query, with enough detail to explain a rejection.
enum BridgeResult : int
{
    BR_YES,       // the engine proved containment
    BR_NO,        // the engine proved non-containment
    BR_DEFER,     // no proof either way: the caller keeps its own answer
    BR_SKIP       // one side was not representable in the set store
}

struct BridgeStats
{
    usz asked;
    usz yes;
    usz no;
    usz deferred;
    usz skipped;
    usz engine_unknown;
    usz untranslatable_var;
    usz untranslatable_kind;
    usz tt_agree;
    usz tt_mismatch;
    usz tt_unknown;
    usz flat_agree;
    usz flat_mismatch;
    usz mu_eq_ok;
    usz mu_eq_fail;
    usz flat_unknown;
}

struct SubtypeBridge
{
    pfront_types::TypeTable* tt;
    theory_setops::TypeStore* ts;
    theory_subtype_engine::Engine* eng;

    // TypeTable id -> TypeStore id. -1 means "not translated yet", -2 means
    // "known not translatable". A SEPARATE cache from the query layer's, because
    // this one may legitimately cache failures (a `TY_FN` will never become
    // representable) while the query layer must not.
    int[TSB_MAP_CAP] map;

    BridgeStats stats;
    bool failed;   // the store or engine could not be allocated
    // True only while asking about a query that contains a set type (`∩`/`¬`).
    // Integer and float widths are translated to their own tags only then, so
    // ordinary numeric mismatches keep their precise structural reasons.
    bool numeric_ok;
}

fn void SubtypeBridge.init(SubtypeBridge* b, pfront_types::TypeTable* tt)
{
    b.tt = tt;
    b.ts = null;
    b.eng = null;
    b.failed = false;
    b.numeric_ok = false;
    b.stats.asked = 0;
    b.stats.yes = 0;
    b.stats.no = 0;
    b.stats.deferred = 0;
    b.stats.skipped = 0;
    b.stats.engine_unknown = 0;
    b.stats.untranslatable_var = 0;
    b.stats.untranslatable_kind = 0;
    b.stats.tt_agree = 0;
    b.stats.tt_mismatch = 0;
    b.stats.tt_unknown = 0;
    b.stats.flat_agree = 0;
    b.stats.flat_mismatch = 0;
    b.stats.mu_eq_ok = 0;
    b.stats.mu_eq_fail = 0;
    b.stats.flat_unknown = 0;
    for (usz i = 0; i < TSB_MAP_CAP; i++) { b.map[i] = -1; }
}

// Allocate the store and engine. Separate from init because both are large
// (TypeStore alone is ST_CAP nodes) and the caller may want to skip them.
fn bool SubtypeBridge.attach(SubtypeBridge* b)
{
    b.ts = (theory_setops::TypeStore*)malloc(theory_setops::TypeStore::size);
    if (b.ts == null) { b.failed = true; return false; }
    b.ts.init();
    b.eng = (theory_subtype_engine::Engine*)malloc(theory_subtype_engine::Engine::size);
    if (b.eng == null) { b.failed = true; return false; }
    b.eng.init(b.ts);
    return true;
}

// ── Primitive mapping ───────────────────────────────────────────────────────
//
// Only the primitives the set store actually distinguishes. Everything else --
// sized integers, floats of both widths -- is deliberately NOT mapped onto
// ST_PRIM, because ST_PRIM has one `int` tag and collapsing i32 and i64 onto it
// would make the engine answer yes for a pair the compiler must reject.
//
// That is a real limitation and it is stated rather than papered over: the
// bridge decides the SET-KIND questions (unions, intersections, complement,
// bottom, top, unit) and defers the rest to the flat relation, which is where
// width and signedness live.
// One tag per fixed integer or float width and signedness (see PrimTag). A
// width with no tag returns -1, and the bridge skips it rather than guess.
fn int tsb_numeric_tag(pfront_types::TyNode* n)
{
    if (n.kind == pfront_types::TyKind.TY_FLOAT)
    {
        if (n.bits == 32) { return theory_setops::PrimTag.PRIM_F32.ordinal; }
        if (n.bits == 64) { return theory_setops::PrimTag.PRIM_F64.ordinal; }
        return -1;
    }
    if (n.kind != pfront_types::TyKind.TY_INT) { return -1; }
    if (n.is_signed)
    {
        if (n.bits == 8)   { return theory_setops::PrimTag.PRIM_I8.ordinal; }
        if (n.bits == 16)  { return theory_setops::PrimTag.PRIM_I16.ordinal; }
        if (n.bits == 32)  { return theory_setops::PrimTag.PRIM_I32.ordinal; }
        if (n.bits == 64)  { return theory_setops::PrimTag.PRIM_I64.ordinal; }
        if (n.bits == 128) { return theory_setops::PrimTag.PRIM_I128.ordinal; }
        return -1;
    }
    if (n.bits == 8)   { return theory_setops::PrimTag.PRIM_U8.ordinal; }
    if (n.bits == 16)  { return theory_setops::PrimTag.PRIM_U16.ordinal; }
    if (n.bits == 32)  { return theory_setops::PrimTag.PRIM_U32.ordinal; }
    if (n.bits == 64)  { return theory_setops::PrimTag.PRIM_U64.ordinal; }
    if (n.bits == 128) { return theory_setops::PrimTag.PRIM_U128.ordinal; }
    return -1;
}

fn int tsb_prim_of(pfront_types::TyNode* n)
{
    switch (n.kind)
    {
        case pfront_types::TyKind.TY_BOOL:   return theory_setops::PrimTag.PRIM_BOOL.ordinal;
        case pfront_types::TyKind.TY_CHAR:   return theory_setops::PrimTag.PRIM_CHAR.ordinal;
        case pfront_types::TyKind.TY_STRING: return theory_setops::PrimTag.PRIM_STRING.ordinal;
        case pfront_types::TyKind.TY_UNIT:   return theory_setops::PrimTag.PRIM_UNIT.ordinal;
        // Callers only reach here for the four kinds above; PRIM_INT is the
        // zero value and is never returned for a pfront kind.
        default:                             return theory_setops::PrimTag.PRIM_INT.ordinal;
    }
}

// ── Translation ─────────────────────────────────────────────────────────────
//
// Depth-capped and cycle-safe. A TY_VAR anywhere in the tree makes the whole
// type untranslatable -- see the header for why bottom would be a disaster here.
// Does the type tree under `id` contain an intersection or a negation?
fn bool tsb_has_set(SubtypeBridge* b, int id, int depth)
{
    if (id <= 0) { return false; }
    int r = b.tt.find(id);
    if (r <= 0 || (usz)r >= b.tt.count) { return false; }
    if (depth > 24) { return false; }
    pfront_types::TyNode* n = &b.tt.nodes[(usz)r];
    if (n.kind == pfront_types::TyKind.TY_INTERSECT || n.kind == pfront_types::TyKind.TY_NEGATION
        || n.kind == pfront_types::TyKind.TY_OPTION || n.kind == pfront_types::TyKind.TY_MU)
    {
        return true;
    }
    for (usz i = 0; i < n.arg_count; i++)
    {
        if (tsb_has_set(b, n.args[i], depth + 1)) { return true; }
    }
    return false;
}

fn int SubtypeBridge.translate(SubtypeBridge* b, int id, int depth)
{
    if (id <= 0) { return TSB_NOT_TRANSLATABLE; }
    int r = b.tt.find(id);
    if (r <= 0 || (usz)r >= b.tt.count) { return TSB_NOT_TRANSLATABLE; }
    if (depth > 24) { return TSB_NOT_TRANSLATABLE; }

    // Numeric kinds are gated before the cache: a tag cached during a set query
    // must not leak into a later query that has no set type.
    pfront_types::TyKind gk = b.tt.nodes[(usz)r].kind;
    if (!b.numeric_ok && (gk == pfront_types::TyKind.TY_INT || gk == pfront_types::TyKind.TY_FLOAT))
    {
        b.stats.untranslatable_kind = b.stats.untranslatable_kind + 1;
        return TSB_NOT_TRANSLATABLE;
    }

    // A named row is not cached: its translation depends on the numeric gate
    // through its field types, and a cached record would leak a numeric answer
    // into a later query that the gate had excluded.
    bool named = b.tt.nodes[(usz)r].kind == pfront_types::TyKind.TY_NAMED;
    if (!named && (usz)r < TSB_MAP_CAP && b.map[r] != -1)
    {
        return b.map[r];
    }

    int result = TSB_NOT_TRANSLATABLE;
    pfront_types::TyNode* n = &b.tt.nodes[(usz)r];

    switch (n.kind)
    {
        // A code type is not a set: the engine has no model of □τ, so it is
        // untranslatable here (the flat relation decides it).
        case pfront_types::TyKind.TY_CODE:
        case pfront_types::TyKind.TY_ERROR:
            // Recovery type: reflects "already reported". Not a set.
            b.stats.untranslatable_kind = b.stats.untranslatable_kind + 1;
            result = TSB_NOT_TRANSLATABLE;
            break;

        case pfront_types::TyKind.TY_NEVER:
            result = b.ts.mk_simple(theory_setops::StKind.ST_BOTTOM);
            break;

        case pfront_types::TyKind.TY_TOP:
            result = b.ts.mk_simple(theory_setops::StKind.ST_TOP);
            break;

        case pfront_types::TyKind.TY_BOOL:
        case pfront_types::TyKind.TY_CHAR:
        case pfront_types::TyKind.TY_STRING:
        case pfront_types::TyKind.TY_UNIT:
        {
            result = b.ts.mk_prim((theory_setops::PrimTag)tsb_prim_of(n));
            break;
        }

        case pfront_types::TyKind.TY_INT:
        case pfront_types::TyKind.TY_FLOAT:
        {
            // Fixed widths get their own tag, so the engine can refute an
            // intersection of two integer types (`i64 ∩ u64`). Other widths
            // stay skipped.
            int tag = tsb_numeric_tag(n);
            if (tag < 0)
            {
                b.stats.untranslatable_kind = b.stats.untranslatable_kind + 1;
                result = TSB_NOT_TRANSLATABLE;
            }
            else
            {
                result = b.ts.mk_prim((theory_setops::PrimTag)tag);
            }
            break;
        }

        case pfront_types::TyKind.TY_NAMED:
        {
            result = b.translate_row(n, depth + 1);
            break;
        }

        case pfront_types::TyKind.TY_PTR:
        case pfront_types::TyKind.TY_REF:
        case pfront_types::TyKind.TY_SLICE:
        case pfront_types::TyKind.TY_ARRAY:
        case pfront_types::TyKind.TY_TUPLE:
        case pfront_types::TyKind.TY_FN:
        {
            /*
             Representable in principle, but NOT onto a primitive: ST_PRIM has a
             single `int` tag, so mapping i32 and i64 onto it would let the
             engine answer yes for a pair the checker rejects. These kinds are
             handled by the flat relation, which knows about width, signedness,
             element types and head-normal forms. Reporting them as skipped (not
             as deferred) keeps the statistics honest about WHY the bridge
             contributed nothing.
            */
            b.stats.untranslatable_kind = b.stats.untranslatable_kind + 1;
            result = TSB_NOT_TRANSLATABLE;
            break;
        }

        case pfront_types::TyKind.TY_VAR:
            // The important one. See the header.
            b.stats.untranslatable_var = b.stats.untranslatable_var + 1;
            result = TSB_NOT_TRANSLATABLE;
            break;

        case pfront_types::TyKind.TY_UNION:
        {
            if (n.arg_count == 0) { result = b.ts.mk_simple(theory_setops::StKind.ST_BOTTOM); break; }
            if (n.arg_count == 1) { result = b.translate(n.args[0], depth + 1); break; }
            int acc = b.translate(n.args[0], depth + 1);
            if (acc < 0) { result = acc; break; }
            bool bad = false;
            for (usz i = 1; i < n.arg_count; i++)
            {
                int c = b.translate(n.args[i], depth + 1);
                if (c < 0) { result = c; bad = true; break; }
                acc = b.ts.my_union(acc, c);
            }
            if (!bad) { result = acc; }
            break;
        }

        case pfront_types::TyKind.TY_INTERSECT:
        {
            if (n.arg_count == 0) { result = b.ts.mk_simple(theory_setops::StKind.ST_TOP); break; }
            if (n.arg_count == 1) { result = b.translate(n.args[0], depth + 1); break; }
            int acc = b.translate(n.args[0], depth + 1);
            if (acc < 0) { result = acc; break; }
            bool bad = false;
            for (usz i = 1; i < n.arg_count; i++)
            {
                int c = b.translate(n.args[i], depth + 1);
                if (c < 0) { result = c; bad = true; break; }
                acc = b.ts.my_inter(acc, c);
            }
            if (!bad) { result = acc; }
            break;
        }

        case pfront_types::TyKind.TY_NEGATION:
        {
            if (n.arg_count == 0) { result = TSB_NOT_TRANSLATABLE; break; }
            int inner = b.translate(n.args[0], depth + 1);
            if (inner < 0) { result = inner; break; }
            result = b.ts.neg(inner);
            break;
        }

        case pfront_types::TyKind.TY_MU:
        {
            // μx.body: the engine's ST_MU over the translated body, whose binder
            // reads as ST_VAR index 0 (see TY_BOUND).
            if (n.arg_count != 1) { result = TSB_NOT_TRANSLATABLE; break; }
            int body = b.translate(n.args[0], depth + 1);
            if (body < 0) { result = body; break; }
            result = b.ts.mk_mu(body);
            break;
        }

        case pfront_types::TyKind.TY_BOUND:
        {
            result = b.ts.mk_var((int)n.bits);
            break;
        }

        case pfront_types::TyKind.TY_OPTION:
        {
            // Nullable (decision A): the engine's option atom, with its shared `none`.
            if (n.arg_count != 1) { result = TSB_NOT_TRANSLATABLE; break; }
            int inner = b.translate(n.args[0], depth + 1);
            if (inner < 0) { result = inner; break; }
            result = b.ts.mk_option(inner);
            break;
        }
    }

    if (!named && (usz)r < TSB_MAP_CAP) { b.map[r] = result; }
    return result;
}

// A closed structural row becomes an ST_RECORD over its field types, in the
// declaration's field names. The engine treats closed records as exact (equal
// label sets, fieldwise containment), which is the flat relation's rule for two
// structural rows, so the two agree on the shape. Anything else is not
// translated: a nominal struct, an open row (`..`), a row with more fields than
// the buffer holds, or a field the bridge cannot represent. A failed record
// build returns bottom from the store, so that case is rejected here rather
// than read as an empty row.
const usz TSB_ROW_FIELDS = 64;

fn int SubtypeBridge.translate_row(SubtypeBridge* b, pfront_types::TyNode* n, int depth)
{
    pfront_core::PNode* d = n.decl;
    if (d == null || d.kind != pfront_core::NodeKind.N_DECL_STRUCT
        || (d.flags & pfront_core::NF_STRUCTURAL) == 0 || (d.flags & pfront_core::NF_OPENROW) != 0)
    {
        b.stats.untranslatable_kind = b.stats.untranslatable_kind + 1;
        return TSB_NOT_TRANSLATABLE;
    }
    usz nf = 0;
    for (usz i = 0; i < d.child_count; i++)
    {
        pfront_core::PNode* f = d.children[i];
        if (f != null && f.kind == pfront_core::NodeKind.N_DECL_FIELD) { nf = nf + 1; }
    }
    if (nf != (usz)n.arg_count || nf > TSB_ROW_FIELDS)
    {
        b.stats.untranslatable_kind = b.stats.untranslatable_kind + 1;
        return TSB_NOT_TRANSLATABLE;
    }
    theory_setops::Field[TSB_ROW_FIELDS] fs;
    usz k = 0;
    for (usz i = 0; i < d.child_count; i++)
    {
        pfront_core::PNode* f = d.children[i];
        if (f == null || f.kind != pfront_core::NodeKind.N_DECL_FIELD) { continue; }
        int c = b.translate(n.args[k], depth + 1);
        if (c < 0) { return c; }
        fs[k].name_id = f.name_id;
        fs[k].child = c;
        k = k + 1;
    }
    int rec = b.ts.mk_record(&fs[0], nf, -1);
    if (rec == b.ts.bot_idx && nf > 0)
    {
        b.stats.untranslatable_kind = b.stats.untranslatable_kind + 1;
        return TSB_NOT_TRANSLATABLE;
    }
    return rec;
}

// ── The query ───────────────────────────────────────────────────────────────

// Stage-1 differential against the flat relation (TypeTable.subtype), which the
// solver consults for every shaped type. It runs on every query, including the
// ones the translation skips, so it covers tuples, functions, and arrays too.
// Counted and printed only; the answer used is still the engine's.
// Does a type contain an option anywhere? The flat relation does not reason
// about option under the set operators, so it abstains on such queries; the
// engine is the oracle there.
fn bool tsb_has_option(SubtypeBridge* b, int id, int depth)
{
    if (id <= 0 || depth > 24) { return false; }
    int r = b.tt.find(id);
    if (r <= 0 || (usz)r >= b.tt.count) { return false; }
    pfront_types::TyNode* n = &b.tt.nodes[(usz)r];
    if (n.kind == pfront_types::TyKind.TY_OPTION || n.kind == pfront_types::TyKind.TY_MU) { return true; }
    for (usz i = 0; i < n.arg_count; i++)
    {
        if (tsb_has_option(b, n.args[i], depth + 1)) { return true; }
    }
    return false;
}

fn void SubtypeBridge.flat_diff(SubtypeBridge* b, int a, int bb)
{
    if (tsb_has_option(b, a, 0) || tsb_has_option(b, bb, 0))
    {
        b.stats.flat_unknown = b.stats.flat_unknown + 1;
        if (pfront_core::g_subtype_tt_diff) { printf("SUBTYPE-FLAT CMP unknown\n"); }
        return;
    }
    int tt_verdict = theory_subtype_tt::tt_subtype(b.tt, a, bb);
    if (tt_verdict == theory_subtype_engine::TRI_UNKNOWN)
    {
        b.stats.flat_unknown = b.stats.flat_unknown + 1;
        if (pfront_core::g_subtype_tt_diff) { printf("SUBTYPE-FLAT CMP unknown\n"); }
        return;
    }
    int flat = b.tt.subtype(a, bb, 0) ? theory_subtype_engine::TRI_TRUE : theory_subtype_engine::TRI_FALSE;
    if (flat == tt_verdict)
    {
        b.stats.flat_agree = b.stats.flat_agree + 1;
        if (pfront_core::g_subtype_tt_diff) { printf("SUBTYPE-FLAT CMP agree tt=%d\n", tt_verdict); }
    }
    else
    {
        b.stats.flat_mismatch = b.stats.flat_mismatch + 1;
        printf("SUBTYPE-FLAT MISMATCH a=%d b=%d flat=%d tt=%d\n", a, bb, flat, tt_verdict);
    }
}

fn BridgeResult SubtypeBridge.ask(SubtypeBridge* b, int a, int bb)
{
    if (b.failed || b.ts == null || b.eng == null) { return BridgeResult.BR_SKIP; }
    b.stats.asked = b.stats.asked + 1;
    b.flat_diff(a, bb);

    b.numeric_ok = tsb_has_set(b, a, 0) || tsb_has_set(b, bb, 0);
    int ta = b.translate(a, 0);
    int tb = b.translate(bb, 0);
    if (ta < 0 || tb < 0)
    {
        b.stats.skipped = b.stats.skipped + 1;
        return BridgeResult.BR_SKIP;
    }

    int verdict = b.eng.decide_le(ta, tb, 0);

    // Stage 1 differential (theory_subtype_tt): the same question decided on the
    // TypeTable nodes directly. Both translations succeeded, so the atoms are the
    // same. The new answer is counted and never used; a mismatch is a bug.
    int tt_verdict = theory_subtype_tt::tt_subtype(b.tt, a, bb);
    if (tt_verdict == theory_subtype_engine::TRI_UNKNOWN || verdict == theory_subtype_engine::TRI_UNKNOWN)
    {
        b.stats.tt_unknown = b.stats.tt_unknown + 1;
        if (pfront_core::g_subtype_tt_diff) { printf("SUBTYPE-TT CMP unknown engine=%d tt=%d\n", verdict, tt_verdict); }
    }
    else if (tt_verdict == verdict)
    {
        b.stats.tt_agree = b.stats.tt_agree + 1;
        if (pfront_core::g_subtype_tt_diff) { printf("SUBTYPE-TT CMP agree engine=%d tt=%d\n", verdict, tt_verdict); }
    }
    else
    {
        b.stats.tt_mismatch = b.stats.tt_mismatch + 1;
        printf("SUBTYPE-TT MISMATCH a=%d b=%d engine=%d tt=%d\n", a, bb, verdict, tt_verdict);
    }
    if (verdict == theory_subtype_engine::TRI_TRUE)
    {
        b.stats.yes = b.stats.yes + 1;
        return BridgeResult.BR_YES;
    }
    if (verdict == theory_subtype_engine::TRI_FALSE)
    {
        b.stats.no = b.stats.no + 1;
        return BridgeResult.BR_NO;
    }
    // UNKNOWN: a cap fired or a negation could not be eliminated. The caller
    // keeps its own answer; turning this into "no" is how a compiler starts
    // rejecting valid programs when a heuristic runs out of budget.
    b.stats.engine_unknown = b.stats.engine_unknown + 1;
    b.stats.deferred = b.stats.deferred + 1;
    return BridgeResult.BR_DEFER;
}

// Option queries cannot come from source (no option syntax yet), so the
// differential builds them here: option atoms over a base pool, their
// intersections, and their differences, and asks every ordered pair. The bridge
// reports any disagreement between the engine and the TypeTable procedure.
// Run only under --subtype-tt-diff; it adds nodes to the table.
fn void SubtypeBridge.option_selfcheck(SubtypeBridge* b)
{
    if (b.failed || b.ts == null || b.eng == null) { return; }
    pfront_types::TypeTable* tt = b.tt;
    int[6] base;
    base[0] = tt.mk_simple(pfront_types::TyKind.TY_NEVER);
    base[1] = tt.mk_simple(pfront_types::TyKind.TY_TOP);
    base[2] = tt.mk_simple(pfront_types::TyKind.TY_BOOL);
    base[3] = tt.mk_simple(pfront_types::TyKind.TY_CHAR);
    base[4] = tt.mk_int(64, true);
    base[5] = tt.mk_int(64, false);
    int[2] bc;
    bc[0] = base[2];
    bc[1] = base[3];
    int[8] inner;
    for (usz i = 0; i < 6; i++) { inner[i] = base[i]; }
    inner[6] = tt.mk_union(&bc[0], 2);
    inner[7] = tt.mk_negation(base[2]);
    int[8] opts;
    for (usz i = 0; i < 8; i++) { opts[i] = tt.mk_option(inner[i]); }

    int[256] e;
    usz ne = 0;
    for (usz i = 0; i < 6; i++) { e[ne] = base[i]; ne = ne + 1; }
    for (usz i = 0; i < 8; i++) { e[ne] = opts[i]; ne = ne + 1; }
    for (usz i = 0; i < 8; i++)
    {
        for (usz j = i + 1; j < 8; j++)
        {
            int[2] pr;
            pr[0] = opts[i];
            pr[1] = opts[j];
            e[ne] = tt.mk_intersect(&pr[0], 2);
            ne = ne + 1;
        }
    }
    for (usz i = 0; i < 8; i++)
    {
        for (usz j = 0; j < 8; j++)
        {
            if (i == j) { continue; }
            int[2] pr;
            pr[0] = opts[i];
            pr[1] = tt.mk_negation(opts[j]);
            e[ne] = tt.mk_intersect(&pr[0], 2);
            ne = ne + 1;
        }
    }
    for (usz i = 0; i < ne; i++)
    {
        for (usz j = 0; j < ne; j++)
        {
            b.ask((int)e[i], (int)e[j]);
        }
    }
}

// Recursive types cannot come from source yet either, so the differential builds
// μx.(A ∪ x?) over the base atoms, with their pairwise intersections and
// differences against negated recursions. The flat leg abstains on them.
fn void SubtypeBridge.mu_selfcheck(SubtypeBridge* b)
{
    if (b.failed || b.ts == null || b.eng == null) { return; }
    pfront_types::TypeTable* tt = b.tt;
    int[5] atoms;
    atoms[0] = tt.mk_simple(pfront_types::TyKind.TY_NEVER);
    atoms[1] = tt.mk_simple(pfront_types::TyKind.TY_BOOL);
    atoms[2] = tt.mk_simple(pfront_types::TyKind.TY_CHAR);
    atoms[3] = tt.mk_int(64, true);
    atoms[4] = tt.mk_simple(pfront_types::TyKind.TY_TOP);
    // Family 1: μx.(A ∪ x?). Family 2: μx.(A ∪ x)?, whose clauses are options
    // only, so the coinductive path is exercised (family 1 has a primitive literal).
    int[10] mus;
    for (usz i = 0; i < 5; i++)
    {
        int bound = tt.mk_bound(0);
        int opt = tt.mk_option(bound);
        int[2] ps;
        ps[0] = atoms[i];
        ps[1] = opt;
        int body = tt.mk_union(&ps[0], 2);
        mus[i] = tt.mk_mu(body);

        int bound2 = tt.mk_bound(0);
        int[2] qs;
        qs[0] = atoms[i];
        qs[1] = bound2;
        int inner = tt.mk_union(&qs[0], 2);
        mus[5 + i] = tt.mk_mu(tt.mk_option(inner));
    }
    int[256] e;
    usz ne = 0;
    for (usz i = 0; i < 5; i++) { e[ne] = atoms[i]; ne = ne + 1; }
    for (usz i = 0; i < 10; i++) { e[ne] = mus[i]; ne = ne + 1; }
    for (usz i = 0; i < 10; i++)
    {
        for (usz j = 0; j < 10; j++)
        {
            if (i == j) { continue; }
            int[2] pr;
            pr[0] = mus[i];
            pr[1] = tt.mk_negation(mus[j]);
            e[ne] = tt.mk_intersect(&pr[0], 2);
            ne = ne + 1;
        }
    }
    for (usz i = 0; i < ne; i++)
    {
        for (usz j = 0; j < ne; j++)
        {
            b.ask((int)e[i], (int)e[j]);
        }
    }
    // Known-answer oracle: family 1 and family 2 denote the same type for each
    // atom (a ∪ option(x) = option(a ∪ x) once option absorbs none), so the
    // TypeTable procedure must say yes both ways. Equality needs the coinductive
    // answer, and the engine often answers unknown on these pairs, so the
    // differential above cannot catch a wrong revisit answer here.
    for (usz i = 0; i < 5; i++)
    {
        int f1 = mus[i];
        int f2 = mus[5 + i];
        if (theory_subtype_tt::tt_subtype(tt, f1, f2) != theory_subtype_engine::TRI_TRUE ||
            theory_subtype_tt::tt_subtype(tt, f2, f1) != theory_subtype_engine::TRI_TRUE)
        {
            b.stats.mu_eq_fail = b.stats.mu_eq_fail + 1;
            printf("MU-EQ FAIL atom=%d f1=%d f2=%d\n", (int)i, f1, f2);
        }
        else
        {
            b.stats.mu_eq_ok = b.stats.mu_eq_ok + 1;
        }
    }
}

fn void SubtypeBridge.report(SubtypeBridge* b)
{
    if (b.failed)
    {
        printf("  subtype bridge   : unavailable (allocation failed)\n");
        return;
    }
    printf("  subtype bridge   : %d asked, %d proved, %d refuted, %d deferred, %d unrepresentable\n",
           (int)b.stats.asked, (int)b.stats.yes, (int)b.stats.no,
           (int)b.stats.deferred, (int)b.stats.skipped);
    if (b.stats.engine_unknown > 0)
    {
        printf("    engine UNKNOWN : %d queries hit a cap or an uneliminable negation\n",
               (int)b.stats.engine_unknown);
    }
    if (b.stats.untranslatable_var > 0 || b.stats.untranslatable_kind > 0)
    {
        printf("    not translatable: %d involved a variable, %d outside the set store\n",
               (int)b.stats.untranslatable_var, (int)b.stats.untranslatable_kind);
    }
    // Stage-1 differential oracles (TypeTable procedure vs engine, flat relation).
    // Mismatches are printed as they occur; these lines give the totals.
    if (b.stats.tt_agree + b.stats.tt_mismatch + b.stats.tt_unknown > 0)
    {
        printf("    tt procedure   : %d agree, %d mismatch, %d unknown (vs engine)\n",
               (int)b.stats.tt_agree, (int)b.stats.tt_mismatch, (int)b.stats.tt_unknown);
    }
    if (b.stats.mu_eq_ok + b.stats.mu_eq_fail > 0)
    {
        printf("    mu equivalence : %d ok, %d fail (known-answer oracle)\n", (int)b.stats.mu_eq_ok, (int)b.stats.mu_eq_fail);
    }
    if (b.stats.flat_agree + b.stats.flat_mismatch + b.stats.flat_unknown > 0)
    {
        printf("    flat relation  : %d agree, %d mismatch, %d unknown (second oracle)\n",
               (int)b.stats.flat_agree, (int)b.stats.flat_mismatch, (int)b.stats.flat_unknown);
    }
}

extern fn void* malloc(usz size);
extern fn int   printf(char* fmt, ...);
