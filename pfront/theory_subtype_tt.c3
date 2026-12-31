// ============================================================================
// theory_subtype_tt.c3 — the subtype decision procedure over TypeTable nodes
// ----------------------------------------------------------------------------
// Phase 2 item 3, stage 1. The set-theoretic engine (theory_subtype_engine.c3)
// decides `A ≤ B` on its own store, TypeStore, and the bridge translates every
// TypeTable query into that store first. This module decides the same question
// directly on TypeTable nodes, with the same algorithm: the DNF of `A ∧ ¬B`,
// then one satisfiability test per clause.
//
// Scope. The bridge only ever hands the engine these kinds (everything else is
// "untranslatable" and never reaches the engine): ⊥ (TY_NEVER, empty union),
// ⊤ (TY_TOP, empty intersection), ∪, ∩, ¬, the primitives (bool, char, string,
// unit, fixed-width ints and floats), closed structural rows (TY_NAMED rows and
// TY_RECORD atoms), and optionals (TY_OPTION, the `t?` atoms). This module
// decides exactly that fragment. Any other kind — in particular TY_MU, which
// the engine also treats as an opaque atom — is an UNKNOWN atom: it can make
// a clause unknown, never empty, so the answer is never a wrong yes or no.
//
// Stage 1 does not feed the result anywhere. The bridge runs this module next to
// the engine and counts agreement; a disagreement is a bug in one of them.
// ============================================================================
module theory_subtype_tt;

import pfront_core;
import pfront_types;
import theory_subtype_engine;

const usz TT_MAX_LITS    = 32;
const usz TT_MAX_CLAUSES = 256;
const int TT_MAX_DEPTH   = 40;

// Classification of a TypeTable node, as this procedure sees it.
const int CK_BOT     = 0;   // ⊥
const int CK_TOP     = 1;   // ⊤
const int CK_UNION   = 2;   // ∪ with arguments (0 args is ⊥; see tt_classify)
const int CK_INTER   = 3;   // ∩ with arguments (0 args is ⊤)
const int CK_NEG     = 4;   // ¬ with one argument
const int CK_PRIM    = 5;   // a primitive atom
const int CK_RECORD  = 6;   // a closed structural row atom
const int CK_OPTION  = 7;   // an optional atom `t?`
const int CK_UNKNOWN = 8;   // anything else: not decided here
const int CK_SHAPE   = 9;   // a shaped atom: tuple, array, slice, fn, ref, ptr, or a nominal non-record

struct TtLit
{
    int  ty;     // TypeTable node (a root)
    bool neg;
}

struct TtClause
{
    TtLit[TT_MAX_LITS] lits;
    usz  count;
    bool overflowed;
}

struct TtClauseSet
{
    TtClause[TT_MAX_CLAUSES] cs;
    usz  count;
    bool overflowed;
}

fn void tt_clause_init(TtClause* c)
{
    c.count = 0;
    c.overflowed = false;
}

fn void tt_clause_push(TtClause* c, int ty, bool neg)
{
    if (c.count >= TT_MAX_LITS) { c.overflowed = true; return; }
    c.lits[c.count].ty = ty;
    c.lits[c.count].neg = neg;
    c.count = c.count + 1;
}

fn void tt_set_init(TtClauseSet* s)
{
    s.count = 0;
    s.overflowed = false;
}

fn void tt_set_add(TtClauseSet* s, TtClause* c)
{
    if (s.count >= TT_MAX_CLAUSES) { s.overflowed = true; return; }
    s.cs[s.count] = *c;
    s.count = s.count + 1;
}

fn void tt_set_add_true(TtClauseSet* s)
{
    TtClause c;
    tt_clause_init(&c);
    tt_set_add(s, &c);
}

// Conjunction of two clause sets: every pair of clauses, literals concatenated.
fn void tt_cross(TtClauseSet* a, TtClauseSet* b, TtClauseSet* out)
{
    tt_set_init(out);
    if (a.overflowed || b.overflowed) { out.overflowed = true; return; }
    for (usz i = 0; i < a.count; i++)
    {
        for (usz j = 0; j < b.count; j++)
        {
            TtClause m;
            tt_clause_init(&m);
            for (usz x = 0; x < a.cs[i].count; x++) { tt_clause_push(&m, a.cs[i].lits[x].ty, a.cs[i].lits[x].neg); }
            for (usz y = 0; y < b.cs[j].count; y++) { tt_clause_push(&m, b.cs[j].lits[y].ty, b.cs[j].lits[y].neg); }
            if (m.overflowed) { out.overflowed = true; return; }
            tt_set_add(out, &m);
            if (out.overflowed) { return; }
        }
    }
}

// The primitive identity of a node, or -1 when it is not a primitive this
// procedure decides. Two primitives are disjoint exactly when their keys differ.
fn int tt_prim_key(pfront_types::TyNode* n)
{
    switch (n.kind)
    {
        case pfront_types::TyKind.TY_BOOL:   return 1;
        case pfront_types::TyKind.TY_CHAR:   return 2;
        case pfront_types::TyKind.TY_STRING: return 3;
        case pfront_types::TyKind.TY_UNIT:   return 4;
        case pfront_types::TyKind.TY_INT:
        {
            int w = n.bits;
            if (w != 8 && w != 16 && w != 32 && w != 64 && w != 128) { return -1; }
            return 100 + w * 2 + (n.is_signed ? 1 : 0);
        }
        case pfront_types::TyKind.TY_FLOAT:
        {
            if (n.bits == 32) { return 500; }
            if (n.bits == 64) { return 501; }
            return -1;
        }
        default: return -1;
    }
}

// A closed structural row: a struct declared structural, without an open tail,
// whose field count matches the stored field types. Same conditions as the
// bridge's translate_row, so the two agree on what a record is.
fn bool tt_is_closed_row(pfront_types::TyNode* n)
{
    pfront_core::PNode* d = n.decl;
    if (d == null || d.kind != pfront_core::NodeKind.N_DECL_STRUCT) { return false; }
    if ((d.flags & pfront_core::NF_STRUCTURAL) == 0) { return false; }
    if ((d.flags & pfront_core::NF_OPENROW) != 0) { return false; }
    usz nf = 0;
    for (usz i = 0; i < d.child_count; i++)
    {
        pfront_core::PNode* f = d.children[i];
        if (f != null && f.kind == pfront_core::NodeKind.N_DECL_FIELD) { nf = nf + 1; }
    }
    if (nf != n.arg_count || nf > 64) { return false; }
    return true;
}

// Field label of the k-th field of a closed row, and its type node.
fn uint tt_row_label(pfront_types::TyNode* n, usz k)
{
    pfront_core::PNode* d = n.decl;
    usz seen = 0;
    for (usz i = 0; i < d.child_count; i++)
    {
        pfront_core::PNode* f = d.children[i];
        if (f == null || f.kind != pfront_core::NodeKind.N_DECL_FIELD) { continue; }
        if (seen == k) { return f.name_id; }
        seen = seen + 1;
    }
    return 0;
}

// Field access for a CK_RECORD atom, which is either a TY_NAMED closed row
// (labels from the declaration, types from args) or a TY_RECORD structural
// atom (labels and types interleaved in args as (label, type) pairs).
fn uint tt_record_label(pfront_types::TyNode* n, usz k)
{
    if (n.kind == pfront_types::TyKind.TY_RECORD) { return (uint)n.args[k * 2]; }
    return tt_row_label(n, k);
}

fn int tt_record_field(pfront_types::TyNode* n, usz k)
{
    if (n.kind == pfront_types::TyKind.TY_RECORD) { return n.args[k * 2 + 1]; }
    return n.args[k];
}

// Number of fields of a CK_RECORD atom.
fn usz tt_record_fields(pfront_types::TyNode* n)
{
    if (n.kind == pfront_types::TyKind.TY_RECORD) { return n.arg_count / 2; }
    return n.arg_count;
}

// Classify a root node. Bridge-equivalent: a union with no arguments is ⊥ and
// an intersection with none is ⊤; a negation with no argument is not decided.
fn int tt_classify(pfront_types::TypeTable* tt, int root)
{
    pfront_types::TyNode* n = &tt.nodes[(usz)root];
    switch (n.kind)
    {
        case pfront_types::TyKind.TY_NEVER: return CK_BOT;
        case pfront_types::TyKind.TY_TOP:   return CK_TOP;
        case pfront_types::TyKind.TY_UNION:
        {
            if (n.arg_count == 0) { return CK_BOT; }
            return CK_UNION;
        }
        case pfront_types::TyKind.TY_INTERSECT:
        {
            if (n.arg_count == 0) { return CK_TOP; }
            return CK_INTER;
        }
        case pfront_types::TyKind.TY_NEGATION:
        {
            if (n.arg_count != 1) { return CK_UNKNOWN; }
            return CK_NEG;
        }
        case pfront_types::TyKind.TY_NAMED:
        {
            if (tt_is_closed_row(n)) { return CK_RECORD; }
            return CK_SHAPE;
        }
        case pfront_types::TyKind.TY_RECORD:
            // A structural record atom: fields are (label, type) pairs in args.
            return CK_RECORD;
        case pfront_types::TyKind.TY_OPTION:
            // `t?`: an optional atom, decided by the option rules below.
            return CK_OPTION;
        case pfront_types::TyKind.TY_TUPLE:
        case pfront_types::TyKind.TY_ARRAY:
        case pfront_types::TyKind.TY_SLICE:
        case pfront_types::TyKind.TY_FN:
        case pfront_types::TyKind.TY_REF:
        case pfront_types::TyKind.TY_PTR:
            return CK_SHAPE;
        default:
        {
            if (tt_prim_key(n) >= 0) { return CK_PRIM; }
            return CK_UNKNOWN;
        }
    }
}

// The DNF of `ty` (negated when `neg`) into `out`, as the engine's clauses_of.
fn void tt_clauses_of(pfront_types::TypeTable* tt, int ty, bool neg, TtClauseSet* out, int depth)
{
    if (depth > TT_MAX_DEPTH || out.overflowed) { out.overflowed = true; return; }
    int root = tt.find(ty);
    if (root <= 0 || (usz)root >= tt.count)
    {
        // Not a node: an atom nothing can decide.
        TtClause u;
        tt_clause_init(&u);
        tt_clause_push(&u, root, neg);
        tt_set_add(out, &u);
        return;
    }
    int k = tt_classify(tt, root);
    pfront_types::TyNode* n = &tt.nodes[(usz)root];
    switch (k)
    {
        case CK_BOT:
            if (neg) { tt_set_add_true(out); }
            return;
        case CK_TOP:
            if (!neg) { tt_set_add_true(out); }
            return;
        case CK_NEG:
            tt_clauses_of(tt, n.args[0], !neg, out, depth + 1);
            return;
        case CK_UNION:
        {
            if (!neg)
            {
                for (usz i = 0; i < n.arg_count; i++) { tt_clauses_of(tt, n.args[i], false, out, depth + 1); }
                return;
            }
            // ¬(A ∨ B) = ¬A ∧ ¬B: conjunction of the negated arguments.
            TtClauseSet* acc = (TtClauseSet*)malloc(TtClauseSet::size);
            if (acc == null) { out.overflowed = true; return; }
            tt_set_init(acc);
            tt_set_add_true(acc);
            for (usz i = 0; i < n.arg_count; i++)
            {
                TtClauseSet* one = (TtClauseSet*)malloc(TtClauseSet::size);
                TtClauseSet* next = (TtClauseSet*)malloc(TtClauseSet::size);
                if (one == null || next == null)
                {
                    out.overflowed = true;
                    if (one != null) { free((void*)one); }
                    if (next != null) { free((void*)next); }
                    free((void*)acc);
                    return;
                }
                tt_set_init(one);
                tt_clauses_of(tt, n.args[i], true, one, depth + 1);
                tt_cross(acc, one, next);
                *acc = *next;
                free((void*)one);
                free((void*)next);
                if (acc.overflowed) { out.overflowed = true; free((void*)acc); return; }
            }
            for (usz i = 0; i < acc.count; i++) { tt_set_add(out, &acc.cs[i]); }
            free((void*)acc);
            return;
        }
        case CK_INTER:
        {
            if (neg)
            {
                // ¬(A ∧ B) = ¬A ∨ ¬B.
                for (usz i = 0; i < n.arg_count; i++) { tt_clauses_of(tt, n.args[i], true, out, depth + 1); }
                return;
            }
            TtClauseSet* acc = (TtClauseSet*)malloc(TtClauseSet::size);
            if (acc == null) { out.overflowed = true; return; }
            tt_set_init(acc);
            tt_set_add_true(acc);
            for (usz i = 0; i < n.arg_count; i++)
            {
                TtClauseSet* one = (TtClauseSet*)malloc(TtClauseSet::size);
                TtClauseSet* next = (TtClauseSet*)malloc(TtClauseSet::size);
                if (one == null || next == null)
                {
                    out.overflowed = true;
                    if (one != null) { free((void*)one); }
                    if (next != null) { free((void*)next); }
                    free((void*)acc);
                    return;
                }
                tt_set_init(one);
                tt_clauses_of(tt, n.args[i], false, one, depth + 1);
                tt_cross(acc, one, next);
                *acc = *next;
                free((void*)one);
                free((void*)next);
                if (acc.overflowed) { out.overflowed = true; free((void*)acc); return; }
            }
            for (usz i = 0; i < acc.count; i++) { tt_set_add(out, &acc.cs[i]); }
            free((void*)acc);
            return;
        }
        default:
        {
            // An atom (primitive, row, or something undecided), possibly negated.
            TtClause c;
            tt_clause_init(&c);
            tt_clause_push(&c, root, neg);
            tt_set_add(out, &c);
            return;
        }
    }
}

// Is the conjunction of the given types empty? Clause by clause, as the engine's
// clause_sat, over the families this module decides (primitives, rows). An
// undecided atom makes the clause unknown unless another literal already empties it.
fn int tt_clause_sat(pfront_types::TypeTable* tt, TtClause* c, int depth)
{
    if (depth > TT_MAX_DEPTH) { return theory_subtype_engine::TRI_UNKNOWN; }
    if (c.overflowed) { return theory_subtype_engine::TRI_UNKNOWN; }

    int[TT_MAX_LITS] prims_pos;  usz np = 0;
    int[TT_MAX_LITS] prims_neg;  usz nnp = 0;
    int[TT_MAX_LITS] rec_pos;    usz nr = 0;
    int[TT_MAX_LITS] rec_neg;    usz nnr = 0;
    int[TT_MAX_LITS] opt_pos;    usz nop = 0;
    int[TT_MAX_LITS] opt_neg;    usz nnop = 0;
    int[TT_MAX_LITS] shp_pos;    usz nsp = 0;
    int[TT_MAX_LITS] shp_neg;    usz nsn = 0;
    bool unknown = false;
    bool empty = false;

    for (usz i = 0; i < c.count; i++)
    {
        int ty = c.lits[i].ty;
        bool neg = c.lits[i].neg;
        int k = tt_classify(tt, ty);
        switch (k)
        {
            case CK_BOT:
                if (!neg) { empty = true; }
                break;
            case CK_TOP:
                if (neg) { empty = true; }
                break;
            case CK_PRIM:
                if (neg) { prims_neg[nnp] = ty; nnp = nnp + 1; }
                else     { prims_pos[np] = ty;  np = np + 1; }
                break;
            case CK_RECORD:
                if (neg) { rec_neg[nnr] = ty; nnr = nnr + 1; }
                else     { rec_pos[nr] = ty;  nr = nr + 1; }
                break;
            case CK_OPTION:
                if (neg) { opt_neg[nnop] = ty; nnop = nnop + 1; }
                else     { opt_pos[nop] = ty;  nop = nop + 1; }
                break;
            case CK_SHAPE:
                if (neg) { shp_neg[nsn] = ty; nsn = nsn + 1; }
                else     { shp_pos[nsp] = ty; nsp = nsp + 1; }
                break;
            default:
                unknown = true;
                break;
        }
    }

    if (empty) { return theory_subtype_engine::TRI_FALSE; }

    // ── primitives: two different positive primitives are disjoint, and a
    //    positive primitive excluded by a negative one is empty ──
    for (usz i = 0; i < np && !empty; i++)
    {
        int ki = tt_prim_key(&tt.nodes[(usz)prims_pos[i]]);
        for (usz j = i + 1; j < np; j++)
        {
            if (ki != tt_prim_key(&tt.nodes[(usz)prims_pos[j]])) { empty = true; break; }
        }
        for (usz j = 0; j < nnp && !empty; j++)
        {
            if (ki == tt_prim_key(&tt.nodes[(usz)prims_neg[j]])) { empty = true; break; }
        }
    }

    // ── rows: closed rows are exact, so labels must agree ──
    if (nr > 0 && !empty)
    {
        pfront_types::TyNode* r0 = &tt.nodes[(usz)rec_pos[0]];
        usz fcount = tt_record_fields(r0);
        for (usz i = 1; i < nr && !empty; i++)
        {
            pfront_types::TyNode* ri = &tt.nodes[(usz)rec_pos[i]];
            if (tt_record_fields(ri) != fcount) { empty = true; break; }
            for (usz f = 0; f < fcount; f++)
            {
                if (tt_record_label(ri, f) != tt_record_label(r0, f)) { empty = true; break; }
            }
        }
        if (!empty)
        {
            // Each field: the intersection of the positive rows' field types is
            // empty (the engine's decide_le(sum, ⊥) == TRUE; UNKNOWN is not a proof).
            for (usz f = 0; f < fcount && !empty; f++)
            {
                int[TT_MAX_LITS] fts;
                for (usz i = 0; i < nr && i < TT_MAX_LITS; i++)
                {
                    fts[i] = tt_record_field(&tt.nodes[(usz)rec_pos[i]], f);
                }
                if (tt_conj_le(tt, &fts[0], nr, -1, depth + 1) == theory_subtype_engine::TRI_TRUE) { empty = true; }
            }
        }
        for (usz j = 0; j < nnr && !empty; j++)
        {
            pfront_types::TyNode* rn = &tt.nodes[(usz)rec_neg[j]];
            if (tt_record_fields(rn) != fcount) { continue; }   // different shape: the negative holds
            bool same_labels = true;
            for (usz f = 0; f < fcount; f++)
            {
                if (tt_record_label(rn, f) != tt_record_label(r0, f)) { same_labels = false; break; }
            }
            if (!same_labels) { continue; }
            bool contained = true;
            bool partial = false;
            for (usz f = 0; f < fcount; f++)
            {
                int[TT_MAX_LITS] lhs_parts;
                for (usz i = 0; i < nr && i < TT_MAX_LITS; i++)
                {
                    lhs_parts[i] = tt_record_field(&tt.nodes[(usz)rec_pos[i]], f);
                }
                int r = tt_conj_le(tt, &lhs_parts[0], nr, tt_record_field(rn, f), depth + 1);
                if (r == theory_subtype_engine::TRI_FALSE) { contained = false; break; }
                if (r == theory_subtype_engine::TRI_UNKNOWN) { partial = true; }
            }
            if (contained && !partial) { empty = true; }
            if (contained && partial) { unknown = true; }
        }
    }

    // ── shapes: a positive shape inside a negative one makes the clause empty
    //    (P ∧ ¬N = ∅ when P ≤ N, by the flat relation). That proof holds whatever
    //    the other literals are. Any other shape literal leaves the clause unknown:
    //    no witness is built for shapes, so the procedure never answers "no" here. ──
    if (nsp > 0 || nsn > 0)
    {
        bool covered = false;
        for (usz i = 0; i < nsp && !covered; i++)
        {
            for (usz j = 0; j < nsn && !covered; j++)
            {
                if (tt.subtype(shp_pos[i], shp_neg[j], 0)) { covered = true; }
            }
        }
        if (covered) { empty = true; }
        else { unknown = true; }
    }

    // ── options: the engine's rule is `t? ∧ s? ≃ (t∧s)?`, so a clause with
    //    positive options is empty exactly when the payload intersection is ≤ ⊥,
    //    or ≤ a negative option's payload. The engine ignores an UNKNOWN payload
    //    test; this procedure marks the clause unknown instead — never a wrong
    //    yes or no. A lone negative option cannot empty anything by itself. ──
    if (nop > 0 && !empty)
    {
        int[TT_MAX_LITS] pls;
        for (usz i = 0; i < nop && i < TT_MAX_LITS; i++)
        {
            pls[i] = tt.nodes[(usz)opt_pos[i]].args[0];
        }
        for (usz j = 0; j < nnop && !empty; j++)
        {
            int r = tt_conj_le(tt, &pls[0], nop, tt.nodes[(usz)opt_neg[j]].args[0], depth + 1);
            if (r == theory_subtype_engine::TRI_TRUE) { empty = true; break; }
            if (r == theory_subtype_engine::TRI_UNKNOWN) { unknown = true; }
        }
        if (!empty)
        {
            int r = tt_conj_le(tt, &pls[0], nop, -1, depth + 1);
            if (r == theory_subtype_engine::TRI_TRUE) { empty = true; }
            if (r == theory_subtype_engine::TRI_UNKNOWN) { unknown = true; }
        }
    }

    // Two families at once (a primitive and a row, say) is not decided here: the
    // engine calls that unknown too, since disjointness across families is not
    // syntactic. The engine counts a family by its positive literals only; a
    // lone negative option is not a family.
    usz families = 0;
    if (np > 0 || nnp > 0) { families = families + 1; }
    if (nr > 0 || nnr > 0) { families = families + 1; }
    if (nop > 0) { families = families + 1; }
    if (families > 1) { unknown = true; }

    if (empty) { return theory_subtype_engine::TRI_FALSE; }
    if (unknown) { return theory_subtype_engine::TRI_UNKNOWN; }
    return theory_subtype_engine::TRI_TRUE;
}

// Is `A₁ ∧ … ∧ Aₙ ≤ b`? The DNF of the conjunction against the DNF of ¬b; the
// answer is no at the first clause pair with a witness.
// `b` < 0 stands for ⊥. Its complement ¬⊥ is the single true clause, so the
// containment test against ⊥ is the emptiness test of the conjunction.
fn int tt_conj_le(pfront_types::TypeTable* tt, int* as, usz n, int b, int depth)
{
    if (depth > TT_MAX_DEPTH) { return theory_subtype_engine::TRI_UNKNOWN; }
    TtClauseSet* sa = (TtClauseSet*)malloc(TtClauseSet::size);
    TtClauseSet* sb = (TtClauseSet*)malloc(TtClauseSet::size);
    if (sa == null || sb == null)
    {
        if (sa != null) { free((void*)sa); }
        if (sb != null) { free((void*)sb); }
        return theory_subtype_engine::TRI_UNKNOWN;
    }
    int r = tt_conj_le_into(tt, as, n, b, depth, sa, sb);
    free((void*)sa);
    free((void*)sb);
    return r;
}

fn int tt_conj_le_into(pfront_types::TypeTable* tt, int* as, usz n, int b, int depth, TtClauseSet* sa, TtClauseSet* sb)
{
    tt_set_init(sa);
    tt_set_add_true(sa);
    for (usz i = 0; i < n; i++)
    {
        TtClauseSet* one = (TtClauseSet*)malloc(TtClauseSet::size);
        TtClauseSet* next = (TtClauseSet*)malloc(TtClauseSet::size);
        if (one == null || next == null)
        {
            if (one != null) { free((void*)one); }
            if (next != null) { free((void*)next); }
            return theory_subtype_engine::TRI_UNKNOWN;
        }
        tt_set_init(one);
        tt_clauses_of(tt, as[i], false, one, depth + 1);
        tt_cross(sa, one, next);
        *sa = *next;
        free((void*)one);
        free((void*)next);
    }
    tt_set_init(sb);
    if (b < 0) { tt_set_add_true(sb); }
    else { tt_clauses_of(tt, b, true, sb, depth + 1); }
    if (sa.overflowed || sb.overflowed) { return theory_subtype_engine::TRI_UNKNOWN; }

    // ¬b empty: b is ⊤, so everything is included. A is empty: ⊥ ≤ b.
    if (sb.count == 0) { return theory_subtype_engine::TRI_TRUE; }
    if (sa.count == 0) { return theory_subtype_engine::TRI_TRUE; }

    bool any_unknown = false;
    for (usz i = 0; i < sa.count; i++)
    {
        for (usz j = 0; j < sb.count; j++)
        {
            TtClause m;
            tt_clause_init(&m);
            for (usz x = 0; x < sa.cs[i].count; x++) { tt_clause_push(&m, sa.cs[i].lits[x].ty, sa.cs[i].lits[x].neg); }
            for (usz y = 0; y < sb.cs[j].count; y++) { tt_clause_push(&m, sb.cs[j].lits[y].ty, sb.cs[j].lits[y].neg); }
            if (m.overflowed) { any_unknown = true; continue; }
            int sat = tt_clause_sat(tt, &m, depth + 1);
            if (sat == theory_subtype_engine::TRI_TRUE) { return theory_subtype_engine::TRI_FALSE; }
            if (sat == theory_subtype_engine::TRI_UNKNOWN) { any_unknown = true; }
        }
    }
    if (any_unknown) { return theory_subtype_engine::TRI_UNKNOWN; }
    return theory_subtype_engine::TRI_TRUE;
}

// Public entry point: is `a ≤ b` decided by this procedure?
fn int tt_subtype(pfront_types::TypeTable* tt, int a, int b)
{
    return tt_conj_le(tt, &a, 1, b, 0);
}

// ----------------------------------------------------------------------------
// Client-facing helpers: the TypeTable-backed replacements for
// theory_subtype_full's `is_empty` and `semantic_subtype`.
//
// theory_subtype_full decides both over TypeStore: `semantic_subtype(a, b)`
// is `is_empty(a ∩ ¬b)` after a DNF normalisation, and `is_empty` is the
// emptiness decision. This procedure implements exactly that semantics over
// TypeTable nodes -- `tt_subtype(a, b)` asks whether `a ∩ ¬b` is empty -- so
// the replacements ask the procedure first and fall back to the flat
// structural relation (tuples, arrays, functions, nominal shapes) only where
// the procedure answers unknown. A procedure bug can never change an answer
// the flat relation proves; the engine remains the differential oracle until
// TypeStore is deleted.
// ----------------------------------------------------------------------------

// Is `ty` uninhabited? The procedure decides the set fragment; the flat
// relation covers the shaped fragment.
fn bool tt_is_empty(pfront_types::TypeTable* tt, int ty)
{
    int r = tt_subtype(tt, ty, tt.t_never);
    if (r == theory_subtype_engine::TRI_TRUE) { return true; }
    if (r == theory_subtype_engine::TRI_FALSE) { return false; }
    return tt.is_empty(ty, 0);
}

// Is `a` a width subtype of the record `b`? Every label `b` requires must be
// present in `a` with a payload that is itself a subtype; extra labels in `a`
// are ignored. This is the record semantics theory_subtype_full implements
// ("a positive row intersected with the complement of a negative row is empty
// when the positive row is a width subtype of that row"), and the procedure
// and the flat relation deliberately do NOT implement it: both are pinned to
// the engine's exact record semantics by the differential gate. The
// full-replacement composition therefore carries it as an overlay.
fn bool tt_record_width_le(pfront_types::TypeTable* tt, int a, int b, int depth)
{
    if (depth > TT_MAX_DEPTH) { return false; }
    int ra = tt.find(a);
    int rb = tt.find(b);
    pfront_types::TyNode* na = &tt.nodes[ra];
    pfront_types::TyNode* nb = &tt.nodes[rb];
    if (na.kind != pfront_types::TyKind.TY_RECORD
        || nb.kind != pfront_types::TyKind.TY_RECORD)
    {
        return false;
    }
    for (usz i = 0; i + 1 < nb.arg_count; i += 2)
    {
        int want_label = nb.args[i];
        int want_ty = nb.args[i + 1];
        int have_ty = -1;
        for (usz j = 0; j + 1 < na.arg_count; j += 2)
        {
            if (na.args[j] == want_label) { have_ty = na.args[j + 1]; break; }
        }
        if (have_ty < 0) { return false; }
        if (!tt_semantic_subtype(tt, have_ty, want_ty)) { return false; }
    }
    return true;
}

// Is `a` a subtype of `b`? The composition the full-relation consumers
// (theory_mu, theory_records) get after the TypeTable migration:
//   1. the procedure's three-valued verdict, which is exact on records and
//      engine-aligned everywhere else;
//   2. the flat structural relation where the procedure is unknown;
//   3. the record width overlay, which reproduces theory_subtype_full's
//      width-subtyped record semantics -- the one place the full relation
//      proves more than the procedure and the flat relation.
// Every TRUE is a proof; the overlay only adds proofs the full relation
// already makes, so the migration cannot lose a decision the consumers had.
fn bool tt_semantic_subtype(pfront_types::TypeTable* tt, int a, int b)
{
    int r = tt_subtype(tt, a, b);
    if (r == theory_subtype_engine::TRI_TRUE) { return true; }
    if (r == theory_subtype_engine::TRI_UNKNOWN && tt.subtype(a, b, 0))
    {
        return true;
    }
    if (tt.nodes[tt.find(a)].kind == pfront_types::TyKind.TY_RECORD)
    {
        if (tt_record_width_le(tt, a, b, 0)) { return true; }
        pfront_types::TyNode* nb = &tt.nodes[tt.find(b)];
        if (nb.kind == pfront_types::TyKind.TY_UNION)
        {
            for (usz i = 0; i < nb.arg_count; i++)
            {
                if (tt_record_width_le(tt, a, nb.args[i], 0)) { return true; }
            }
        }
    }
    return false;
}
