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
// unit, fixed-width ints and floats), and closed structural rows. This module
// decides exactly that fragment. Any other kind is an UNKNOWN atom: it can make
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
const int CK_UNKNOWN = 7;   // anything else: not decided here
const int CK_SHAPE   = 8;   // a shaped atom: tuple, array, slice, fn, ref, ptr, or a nominal non-record
const int CK_OPTION  = 9;   // a nullable atom t? = t ∪ {none} (decision A)
const int CK_MU      = 10;  // a recursive type μx.body: unfolded, never an atom

// Coinductive assumptions: pairs (A, B) already assumed A ≤ B while deciding one of
// them. Re-entering a pair answers yes, the greatest fixed point; the stack is
// reset per top-level query.
const usz TT_ASSUME = 64;
int[TT_ASSUME] tt_assume_a;
int[TT_ASSUME] tt_assume_b;
usz tt_assume_n;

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
        case pfront_types::TyKind.TY_OPTION:
        {
            if (n.arg_count != 1) { return CK_UNKNOWN; }
            return CK_OPTION;
        }
        case pfront_types::TyKind.TY_MU:
        {
            if (n.arg_count != 1) { return CK_UNKNOWN; }
            return CK_MU;
        }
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
        case CK_MU:
        {
            // Unfold one level. Options and tuples stop the unfolding, so a
            // contractive μ terminates; a non-contractive one hits the depth bound.
            int u = tt.unfold(root);
            if (u == root) { TtClause a; tt_clause_init(&a); tt_clause_push(&a, root, neg); tt_set_add(out, &a); return; }
            tt_clauses_of(tt, u, neg, out, depth + 1);
            return;
        }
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
        case CK_OPTION:
        {
            // option(∪ parts) = ∪ option(part) under nullable semantics (t? = t ∪
            // {none}, and none is shared). Normalising here keeps every option literal
            // payload free of unions, so the clause rewrite in tt_clause_sat never
            // sees a negated union.
            int pr = tt.find(n.args[0]);
            if (pr > 0 && (usz)pr < tt.count && tt.nodes[(usz)pr].kind == pfront_types::TyKind.TY_UNION && tt.nodes[(usz)pr].arg_count > 0)
            {
                int[TT_MAX_LITS] opts;
                usz no = 0;
                for (usz i = 0; i < tt.nodes[(usz)pr].arg_count && i < TT_MAX_LITS; i++)
                {
                    opts[no] = tt.mk_option(tt.nodes[(usz)pr].args[i]);
                    no = no + 1;
                }
                int u = tt.mk_union(&opts[0], no);
                tt_clauses_of(tt, u, neg, out, depth + 1);
                return;
            }
            TtClause a;
            tt_clause_init(&a);
            tt_clause_push(&a, root, neg);
            tt_set_add(out, &a);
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

// A clause whose literals are all tuples: `P₁ ∧ … ∧ Pₚ ∧ ¬N₁ ∧ … ∧ ¬N_q`, where
// every Pᵢ and Nⱼ is a tuple. A tuple is inhabited iff each component is, so the
// positive tuples intersect componentwise: component k of the intersection is
// `P₁k ∧ … ∧ Pₚk`. Then, for each negative tuple N:
//   - N is disjoint from the positives when some component of N meets the
//     positive intersection in nothing; N then excludes nothing and is dropped;
//   - N covers the positives when every component of the positives is inside
//     the matching component of N; the clause is then empty;
//   - otherwise the clause is not decided here (unknown).
// With no live negative left, the clause is inhabited when every component
// intersection has a witness. Returns TRI_TRUE (inhabited), TRI_FALSE (empty),
// or TRI_UNKNOWN.
const usz TT_TUP_LANES = 32;

fn int tt_tuple_clause(pfront_types::TypeTable* tt, int* pos, usz np, int* neg, usz nn, int depth)
{
    if (np == 0 || np >= TT_TUP_LANES) { return theory_subtype_engine::TRI_UNKNOWN; }
    usz arity = tt.nodes[(usz)pos[0]].arg_count;
    for (usz i = 1; i < np; i++)
    {
        // Tuples of different arity are disjoint.
        if (tt.nodes[(usz)pos[i]].arg_count != arity) { return theory_subtype_engine::TRI_FALSE; }
    }
    if (arity == 0 || arity > TT_TUP_LANES) { return theory_subtype_engine::TRI_UNKNOWN; }

    // comp[k * L + i] = component k of positive tuple i.
    int[TT_TUP_LANES * TT_TUP_LANES] comp;
    for (usz k = 0; k < arity; k++)
    {
        for (usz i = 0; i < np; i++)
        {
            comp[k * TT_TUP_LANES + i] = tt.nodes[(usz)pos[i]].args[k];
        }
    }

    bool any_unknown = false;
    for (usz k = 0; k < arity; k++)
    {
        // The intersection of component k is empty: the whole clause is empty.
        int r = tt_conj_le(tt, &comp[k * TT_TUP_LANES], np, -1, depth + 1);
        if (r == theory_subtype_engine::TRI_TRUE) { return theory_subtype_engine::TRI_FALSE; }
        if (r == theory_subtype_engine::TRI_UNKNOWN) { any_unknown = true; }
    }

    bool live = false;
    for (usz j = 0; j < nn; j++)
    {
        pfront_types::TyNode* nt = &tt.nodes[(usz)neg[j]];
        if (nt.arg_count != arity) { continue; }   // a tuple of another arity excludes nothing here

        // Disjoint: some component of N meets the positive intersection in nothing.
        bool disjoint = false;
        for (usz k = 0; k < arity && !disjoint; k++)
        {
            int[TT_TUP_LANES] lst;
            for (usz i = 0; i < np; i++) { lst[i] = comp[k * TT_TUP_LANES + i]; }
            lst[np] = nt.args[k];
            int r = tt_conj_le(tt, &lst[0], np + 1, -1, depth + 1);
            if (r == theory_subtype_engine::TRI_TRUE) { disjoint = true; }
        }
        if (disjoint) { continue; }

        // Covered: every component of the positives lies inside N's component.
        bool covered = true;
        for (usz k = 0; k < arity && covered; k++)
        {
            int r = tt_conj_le(tt, &comp[k * TT_TUP_LANES], np, nt.args[k], depth + 1);
            if (r != theory_subtype_engine::TRI_TRUE) { covered = false; }
        }
        if (covered) { return theory_subtype_engine::TRI_FALSE; }
        live = true;
    }

    if (live || any_unknown) { return theory_subtype_engine::TRI_UNKNOWN; }
    return theory_subtype_engine::TRI_TRUE;
}

// Is the conjunction of the given types empty? Clause by clause, as the engine's
// clause_sat, over the families this module decides (primitives, rows). An
// undecided atom makes the clause unknown unless another literal already empties it.
fn int tt_clause_sat(pfront_types::TypeTable* tt, TtClause* c, int depth)
{
    if (depth > TT_MAX_DEPTH) { return theory_subtype_engine::TRI_UNKNOWN; }
    if (c.overflowed) { return theory_subtype_engine::TRI_UNKNOWN; }

    // ── options under nullable semantics: t? = t ∪ {none}, and `none` is a value
    //    of option types only. A positive primitive, row, or shape literal already
    //    excludes `none`, so in such a clause t? ∩ P = t ∩ P and ¬s? ∩ P = ¬s ∩ P.
    //    Rewrite the option literals to their payloads and decide the clause again.
    //    (The rewritten clause has no option literal, so this recurses once.) ──
    {
        bool has_opt = false;
        bool has_base_pos = false;
        for (usz i = 0; i < c.count; i++)
        {
            int kk = tt_classify(tt, c.lits[i].ty);
            if (kk == CK_OPTION) { has_opt = true; }
            if (!c.lits[i].neg && (kk == CK_PRIM || kk == CK_RECORD || kk == CK_SHAPE)) { has_base_pos = true; }
        }
        if (has_opt && has_base_pos)
        {
            TtClause m2;
            tt_clause_init(&m2);
            for (usz i = 0; i < c.count; i++)
            {
                int ty2 = c.lits[i].ty;
                if (tt_classify(tt, ty2) == CK_OPTION) { ty2 = tt.nodes[(usz)ty2].args[0]; }
                tt_clause_push(&m2, ty2, c.lits[i].neg);
            }
            if (m2.overflowed) { return theory_subtype_engine::TRI_UNKNOWN; }
            return tt_clause_sat(tt, &m2, depth + 1);
        }
    }

    int[TT_MAX_LITS] prims_pos;  usz np = 0;
    int[TT_MAX_LITS] prims_neg;  usz nnp = 0;
    int[TT_MAX_LITS] rec_pos;    usz nr = 0;
    int[TT_MAX_LITS] rec_neg;    usz nnr = 0;
    int[TT_MAX_LITS] shp_pos;    usz nsp = 0;
    int[TT_MAX_LITS] shp_neg;    usz nsn = 0;
    int[TT_MAX_LITS] opt_pos;    usz nop = 0;
    int[TT_MAX_LITS] opt_neg;    usz nnop = 0;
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
            case CK_SHAPE:
                if (neg) { shp_neg[nsn] = ty; nsn = nsn + 1; }
                else     { shp_pos[nsp] = ty; nsp = nsp + 1; }
                break;
            case CK_OPTION:
                if (neg) { opt_neg[nnop] = ty; nnop = nnop + 1; }
                else     { opt_pos[nop] = ty;  nop = nop + 1; }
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
        usz fcount = r0.arg_count;
        for (usz i = 1; i < nr && !empty; i++)
        {
            pfront_types::TyNode* ri = &tt.nodes[(usz)rec_pos[i]];
            if (ri.arg_count != fcount) { empty = true; break; }
            for (usz f = 0; f < fcount; f++)
            {
                if (tt_row_label(ri, f) != tt_row_label(r0, f)) { empty = true; break; }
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
                    fts[i] = tt.nodes[(usz)rec_pos[i]].args[f];
                }
                if (tt_conj_le(tt, &fts[0], nr, -1, depth + 1) == theory_subtype_engine::TRI_TRUE) { empty = true; }
            }
        }
        for (usz j = 0; j < nnr && !empty; j++)
        {
            pfront_types::TyNode* rn = &tt.nodes[(usz)rec_neg[j]];
            if (rn.arg_count != fcount) { continue; }   // different shape: the negative holds
            bool same_labels = true;
            for (usz f = 0; f < fcount; f++)
            {
                if (tt_row_label(rn, f) != tt_row_label(r0, f)) { same_labels = false; break; }
            }
            if (!same_labels) { continue; }
            bool contained = true;
            bool partial = false;
            for (usz f = 0; f < fcount; f++)
            {
                int[TT_MAX_LITS] lhs_parts;
                for (usz i = 0; i < nr && i < TT_MAX_LITS; i++)
                {
                    lhs_parts[i] = tt.nodes[(usz)rec_pos[i]].args[f];
                }
                int r = tt_conj_le(tt, &lhs_parts[0], nr, rn.args[f], depth + 1);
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
        // A clause made only of tuples (and nothing else) gets the componentwise rule.
        bool all_tuples = true;
        for (usz i = 0; i < nsp; i++) { if (tt.nodes[(usz)shp_pos[i]].kind != pfront_types::TyKind.TY_TUPLE) { all_tuples = false; } }
        for (usz j = 0; j < nsn; j++) { if (tt.nodes[(usz)shp_neg[j]].kind != pfront_types::TyKind.TY_TUPLE) { all_tuples = false; } }
        bool only_shapes = np == 0 && nnp == 0 && nr == 0 && nnr == 0 && !unknown;
        if (covered) { empty = true; }
        else if (all_tuples && only_shapes && nsp > 0)
        {
            int tr = tt_tuple_clause(tt, &shp_pos[0], nsp, &shp_neg[0], nsn, depth);
            if (tr == theory_subtype_engine::TRI_FALSE) { empty = true; }
            else if (tr == theory_subtype_engine::TRI_UNKNOWN) { unknown = true; }
        }
        else { unknown = true; }
    }

    // ── options: t? = t ∪ {none}. Every option holds `none`, so positives alone
    //    are never empty. A negative s? removes `none` and s: t? ∩ ¬s? is empty
    //    exactly when t ≤ s. Only clauses made of options are decided here.
    if (nop > 0 || nnop > 0)
    {
        bool only_opts = np == 0 && nnp == 0 && nr == 0 && nnr == 0 && nsp == 0 && nsn == 0 && !unknown;
        if (!only_opts || nop == 0) { unknown = true; }
        else
        {
            // Element of the positive intersection: t = ∧ tᵢ, as a conjunction list.
            int[TT_MAX_LITS] elems;
            for (usz i = 0; i < nop; i++) { elems[i] = tt.nodes[(usz)opt_pos[i]].args[0]; }
            bool covered = false;
            bool any_unknown = false;
            for (usz j = 0; j < nnop && !covered; j++)
            {
                int want = tt.nodes[(usz)opt_neg[j]].args[0];
                int r = tt_conj_le(tt, &elems[0], nop, want, depth + 1);
                if (r == theory_subtype_engine::TRI_TRUE) { covered = true; }
                else if (r == theory_subtype_engine::TRI_UNKNOWN) { any_unknown = true; }
            }
            if (covered) { empty = true; }
            else if (nnop == 0) { /* inhabited by `none` */ }
            else if (nnop == 1 && !any_unknown) { /* t ⊄ s: a witness of t ∖ s exists */ }
            else { unknown = true; }
        }
    }

    // Two families at once (a primitive and a row, say) is not decided here: the
    // engine calls that unknown too, since disjointness across families is not
    // syntactic.
    usz families = 0;
    if (np > 0 || nnp > 0) { families = families + 1; }
    if (nr > 0 || nnr > 0) { families = families + 1; }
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
    if (n == 1 && b >= 0)
    {
        int ra = tt.find(as[0]);
        int rb = tt.find(b);
        if (ra == rb) { return theory_subtype_engine::TRI_TRUE; }
        // Any pair may be assumed: cycles only come through μ unfolding, so a
        // repeated pair is a fixed-point hypothesis (Amadio–Cardelli).
        if (ra > 0 && rb > 0 && (usz)ra < tt.count && (usz)rb < tt.count)
        {
            for (usz i = 0; i < tt_assume_n; i++)
            {
                if (tt_assume_a[i] == ra && tt_assume_b[i] == rb) { return theory_subtype_engine::TRI_TRUE; }
            }
            if (tt_assume_n >= TT_ASSUME) { return theory_subtype_engine::TRI_UNKNOWN; }
            tt_assume_a[tt_assume_n] = ra;
            tt_assume_b[tt_assume_n] = rb;
            tt_assume_n = tt_assume_n + 1;
            int r = tt_conj_le_body(tt, as, n, b, depth);
            tt_assume_n = tt_assume_n - 1;
            return r;
        }
    }
    return tt_conj_le_body(tt, as, n, b, depth);
}

fn int tt_conj_le_body(pfront_types::TypeTable* tt, int* as, usz n, int b, int depth)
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
    tt_assume_n = 0;
    return tt_conj_le(tt, &a, 1, b, 0);
}
