// ============================================================================
// theory_subtype_tt.c3 — the subtype decision procedure over TypeTable nodes
// ----------------------------------------------------------------------------
// Phase 2 item 3. The set-theoretic engine this module once supplemented
// decided `A ≤ B` on its own store, TypeStore, reached through a bridge; as
// of Stage 5 of the TypeTable plan that engine, the bridge, and the store are
// deleted, and this module IS the production decision procedure: the DNF of
// `A ∧ ¬B`, then one satisfiability test per clause, directly on TypeTable
// nodes.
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

// ── The three-valued verdict ────────────────────────────────────────────
// The procedure's answer vocabulary, formerly re-exported from the engine
// module: TRUE = proved, FALSE = refuted, UNKNOWN = not decided. Consumers
// honour TRUE, record FALSE as a refusal reason, and treat UNKNOWN as "not
// entitled to an opinion".
const int TRI_FALSE   = 0;
const int TRI_TRUE    = 1;
const int TRI_UNKNOWN = 2;

import pfront_core;
import pfront_types;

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
// Public prim test for the μ-algebra's constructor classification: the same
// primitive families the procedure decides, keyed on the node itself.
fn bool tt_is_prim_node(pfront_types::TyNode* n)
{
    return tt_prim_key(n) >= 0;
}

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
    if (depth > TT_MAX_DEPTH) { return TRI_UNKNOWN; }
    if (c.overflowed) { return TRI_UNKNOWN; }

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

    if (empty) { return TRI_FALSE; }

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
            // An undecided field conjunction must propagate UNKNOWN -- treating
            // it as satisfiable would let the clause answer "inhabited" while
            // the flat relation knows the payloads are disjoint (e.g. two
            // distinct nominal types), and the decisive not-empty would mask
            // the flat fallback in tt_is_empty.
            for (usz f = 0; f < fcount && !empty; f++)
            {
                int[TT_MAX_LITS] fts;
                for (usz i = 0; i < nr && i < TT_MAX_LITS; i++)
                {
                    fts[i] = tt_record_field(&tt.nodes[(usz)rec_pos[i]], f);
                }
                int r = tt_conj_le(tt, &fts[0], nr, -1, depth + 1);
                if (r == TRI_TRUE) { empty = true; }
                if (r == TRI_UNKNOWN) { unknown = true; }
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
                if (r == TRI_FALSE) { contained = false; break; }
                if (r == TRI_UNKNOWN) { partial = true; }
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
            if (r == TRI_TRUE) { empty = true; break; }
            if (r == TRI_UNKNOWN) { unknown = true; }
        }
        if (!empty)
        {
            int r = tt_conj_le(tt, &pls[0], nop, -1, depth + 1);
            if (r == TRI_TRUE) { empty = true; }
            if (r == TRI_UNKNOWN) { unknown = true; }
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

    if (empty) { return TRI_FALSE; }
    if (unknown) { return TRI_UNKNOWN; }
    return TRI_TRUE;
}

// Is `A₁ ∧ … ∧ Aₙ ≤ b`? The DNF of the conjunction against the DNF of ¬b; the
// answer is no at the first clause pair with a witness.
// `b` < 0 stands for ⊥. Its complement ¬⊥ is the single true clause, so the
// containment test against ⊥ is the emptiness test of the conjunction.
fn int tt_conj_le(pfront_types::TypeTable* tt, int* as, usz n, int b, int depth)
{
    if (depth > TT_MAX_DEPTH) { return TRI_UNKNOWN; }
    TtClauseSet* sa = (TtClauseSet*)malloc(TtClauseSet::size);
    TtClauseSet* sb = (TtClauseSet*)malloc(TtClauseSet::size);
    if (sa == null || sb == null)
    {
        if (sa != null) { free((void*)sa); }
        if (sb != null) { free((void*)sb); }
        return TRI_UNKNOWN;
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
            return TRI_UNKNOWN;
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
    if (sa.overflowed || sb.overflowed) { return TRI_UNKNOWN; }

    // ¬b empty: b is ⊤, so everything is included. A is empty: ⊥ ≤ b.
    if (sb.count == 0) { return TRI_TRUE; }
    if (sa.count == 0) { return TRI_TRUE; }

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
            if (sat == TRI_TRUE) { return TRI_FALSE; }
            if (sat == TRI_UNKNOWN) { any_unknown = true; }
        }
    }
    if (any_unknown) { return TRI_UNKNOWN; }
    return TRI_TRUE;
}

// Public entry point: is `a ≤ b` decided by this procedure?
fn int tt_subtype(pfront_types::TypeTable* tt, int a, int b)
{
    // Invalid references must be inconclusive, never a proof (and never a
    // crash: the clause walk indexes nodes by id unchecked).
    if (a < 0 || b < 0 || (usz)a >= tt.count || (usz)b >= tt.count)
    {
        return TRI_UNKNOWN;
    }
    return tt_conj_le(tt, &a, 1, b, 0);
}

// ----------------------------------------------------------------------------
// Client-facing helpers: the TypeTable-backed replacements for
// theory_subtype_full's `is_empty` and `semantic_subtype`.
//
// The deleted full relation (theory_subtype_full) decided both over
// TypeStore: `semantic_subtype(a, b)` is `is_empty(a ∩ ¬b)` after a DNF
// normalisation, and `is_empty` is the emptiness decision. These helpers
// implement exactly that semantics over TypeTable nodes -- `tt_subtype(a, b)`
// asks whether `a ∩ ¬b` is empty -- and compose it with the flat structural
// relation (tuples, arrays, functions, nominal shapes) and the record width
// overlay wherever the raw verdict is unknown. Every TRUE is a proof the
// engine, the full relation, or the flat relation also made.
// ----------------------------------------------------------------------------

// Is `ty` uninhabited? The procedure decides the set fragment; the flat
// relation covers the shaped fragment. Between the two sits the shape
// emptiness law the engine's DNF decided structurally: a product or sequence
// is inhabited exactly when every component is (a pair of inhabitants is an
// inhabitant, and no component without inhabitants can supply one), so the
// shape is empty iff ANY component is. Arrows are deliberately excluded: a
// function space is empty only when its codomain is empty AND its domain is
// not (the empty domain still has the empty function), which the flat
// relation's own emptiness walk already decides conservatively.
fn bool tt_is_empty(pfront_types::TypeTable* tt, int ty)
{
    if (ty < 0 || (usz)ty >= tt.count) { return false; }
    int r = tt_subtype(tt, ty, tt.t_never);
    if (r == TRI_TRUE) { return true; }
    if (r == TRI_FALSE) { return false; }
    int root = tt.find(ty);
    if (root > 0 && (usz)root < tt.count)
    {
        pfront_types::TyNode* n = &tt.nodes[(usz)root];
        if (n.kind == pfront_types::TyKind.TY_TUPLE
            || n.kind == pfront_types::TyKind.TY_ARRAY
            || n.kind == pfront_types::TyKind.TY_SLICE
            || n.kind == pfront_types::TyKind.TY_INTERSECT)
        {
            // Shapes by the component law; an intersection is empty when
            // either conjunct is (T ∩ S ⊆ T), which lets a proof found
            // inside one conjunct survive the clause walk treating shapes
            // as atoms.
            for (usz i = 0; i < n.arg_count; i++)
            {
                if (tt_is_empty(tt, n.args[i])) { return true; }
            }
        }
    }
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
    if (a < 0 || b < 0 || (usz)a >= tt.count || (usz)b >= tt.count) { return false; }
    int r = tt_subtype(tt, a, b);
    if (r == TRI_TRUE) { return true; }
    if (r == TRI_UNKNOWN && tt.subtype(a, b, 0))
    {
        return true;
    }
    // The engine's own definition of the semantic relation: a <= b iff the
    // intersection `a ∩ ¬b` is empty. The clause walk plus the shape
    // emptiness law decide intersections the raw verdict and the flat
    // relation both leave open (e.g. int×(int∧bool) <= bot). Node budget
    // guarded: a full table just skips the attempt, it never invents a proof.
    if (tt.count + 2 < pfront_types::MAX_TYPES)
    {
        int nb = tt.mk_negation(b);
        if (nb >= 0)
        {
            int[2] inter;
            inter[0] = a;
            inter[1] = nb;
            int ia = tt.mk_intersect(&inter[0], 2);
            if (ia >= 0 && tt_is_empty(tt, ia)) { return true; }
        }
    }
    if (tt.nodes[tt.find(a)].kind == pfront_types::TyKind.TY_RECORD)
    {
        if (tt_record_width_le(tt, a, b, 0)) { return true; }
        pfront_types::TyNode* nb2 = &tt.nodes[tt.find(b)];
        if (nb2.kind == pfront_types::TyKind.TY_UNION)
        {
            for (usz i = 0; i < nb2.arg_count; i++)
            {
                if (tt_record_width_le(tt, a, nb2.args[i], 0)) { return true; }
            }
        }
    }
    return false;
}

// ----------------------------------------------------------------------------
// The algebra-law audit, ported from theory_subtype_full's verify_semantic_laws
// suite onto the TypeTable-backed relation. The law CONTENT is the audit's:
// boolean identities, the primitive lattice, constructor variance, the
// distribution matrix, nominal identity, products, sequences + optionals,
// arrows, and record width/depth. Where the TypeStore original's record
// expectations follow the tail-row (width) record semantics, the expectations
// here follow TypeTable's exact record semantics -- the same flip the
// differential gate already accepts as coverage gains.
// ----------------------------------------------------------------------------
struct TtAudit
{
    usz  checks;
    usz  failures;
    usz  subtype_checks;
    usz  emptiness_checks;
    usz  algebra_checks;
    usz  skipped_checks;
    bool invalid_table;
}

fn void TtAudit.init(TtAudit* audit)
{
    audit.checks = 0;
    audit.failures = 0;
    audit.subtype_checks = 0;
    audit.emptiness_checks = 0;
    audit.algebra_checks = 0;
    audit.skipped_checks = 0;
    audit.invalid_table = false;
}

fn void TtAudit.expect(TtAudit* audit, bool actual, bool expected)
{
    audit.checks++;
    if (actual != expected) audit.failures++;
}

fn void tt_audit_expect_subtype(pfront_types::TypeTable* tt, TtAudit* audit,
                                int source, int target, bool expected)
{
    audit.subtype_checks++;
    audit.expect(tt_semantic_subtype(tt, source, target), expected);
}

fn void tt_audit_expect_empty(pfront_types::TypeTable* tt, TtAudit* audit,
                              int ty, bool expected)
{
    audit.emptiness_checks++;
    audit.expect(tt_is_empty(tt, ty), expected);
}

fn void tt_audit_expect_equivalent(pfront_types::TypeTable* tt, TtAudit* audit,
                                   int left, int right)
{
    audit.algebra_checks++;
    tt_audit_expect_subtype(tt, audit, left, right, true);
    tt_audit_expect_subtype(tt, audit, right, left, true);
}

fn int tt_audit_inter(pfront_types::TypeTable* tt, int a, int b)
{
    int[2] kids;
    kids[0] = a < b ? a : b;
    kids[1] = a < b ? b : a;
    return tt.mk_intersect(&kids[0], 2);
}

fn int tt_audit_union(pfront_types::TypeTable* tt, int a, int b)
{
    int[2] kids;
    kids[0] = a < b ? a : b;
    kids[1] = a < b ? b : a;
    return tt.mk_union(&kids[0], 2);
}

fn int tt_audit_tuple2(pfront_types::TypeTable* tt, int a, int b)
{
    int[2] kids;
    kids[0] = a;
    kids[1] = b;
    return tt.mk_tuple(&kids[0], 2);
}

fn int tt_audit_arrow(pfront_types::TypeTable* tt, int domain, int ret)
{
    int[1] params;
    params[0] = domain;
    return tt.mk_fn(&params[0], 1, ret);
}

fn void tt_audit_record_width_depth(pfront_types::TypeTable* tt, TtAudit* audit)
{
    if (tt.count + 24 >= pfront_types::MAX_TYPES)
    {
        audit.skipped_checks++;
        return;
    }
    int[1] narrow_labels;
    int[1] narrow_types;
    narrow_labels[0] = 0x6a01;
    narrow_types[0] = tt.t_i32;
    int[2] wide_labels;
    int[2] wide_types;
    wide_labels[0] = 0x6a01;
    wide_types[0] = tt.t_i32;
    wide_labels[1] = 0x6a02;
    wide_types[1] = tt.t_bool;
    int[1] wrong_labels;
    int[1] wrong_types;
    wrong_labels[0] = 0x6a01;
    wrong_types[0] = tt.t_bool;
    int narrow = tt.mk_record(&narrow_labels[0], &narrow_types[0], 1);
    int wide = tt.mk_record(&wide_labels[0], &wide_types[0], 2);
    int wrong = tt.mk_record(&wrong_labels[0], &wrong_types[0], 1);
    if (narrow < 0 || wide < 0 || wrong < 0)
    {
        audit.skipped_checks++;
        return;
    }
    tt_audit_expect_subtype(tt, audit, wide, narrow, true);
    tt_audit_expect_subtype(tt, audit, narrow, wide, false);
    tt_audit_expect_subtype(tt, audit, wrong, narrow, false);
    // Exact semantics: wrong shares only label 0x6a01 with wide, so their
    // field sets differ and the shapes are disjoint.
    tt_audit_expect_empty(tt, audit, tt_audit_inter(tt, wide, wrong), true);
    tt_audit_expect_empty(tt, audit, tt_audit_inter(tt, wide, narrow), true);
}

fn void tt_audit_product_laws(pfront_types::TypeTable* tt, TtAudit* audit,
                              int int_ty, int bool_ty, int wide_ty)
{
    int left_pair = tt_audit_tuple2(tt, int_ty, bool_ty);
    int left_pair_copy = tt_audit_tuple2(tt, int_ty, bool_ty);
    int bad_target = tt_audit_tuple2(tt, int_ty, int_ty);
    int wide_target = tt_audit_tuple2(tt, wide_ty, wide_ty);
    tt_audit_expect_subtype(tt, audit, left_pair, left_pair_copy, true);
    tt_audit_expect_subtype(tt, audit, left_pair, bad_target, false);
    tt_audit_expect_subtype(tt, audit, left_pair, wide_target, true);
    tt_audit_expect_empty(tt, audit, tt_audit_inter(tt, left_pair, tt.mk_negation(left_pair_copy)), true);
    tt_audit_expect_empty(tt, audit, tt_audit_inter(tt, left_pair, tt.mk_negation(bad_target)), false);
}

fn void tt_audit_array_option_laws(pfront_types::TypeTable* tt, TtAudit* audit,
                                   int int_ty, int bool_ty, int wide_ty)
{
    int int_array = tt.mk_array(int_ty, 0);
    int int_array_copy = tt.mk_array(int_ty, 0);
    int wide_array = tt.mk_array(wide_ty, 0);
    int bool_array = tt.mk_array(bool_ty, 0);
    tt_audit_expect_subtype(tt, audit, int_array, int_array_copy, true);
    // Invariant: array(i32) and array(i32 ∪ bool) share no direction of
    // inclusion (union <= i32 is false), so the inclusion is refused.
    tt_audit_expect_subtype(tt, audit, int_array, wide_array, false);
    tt_audit_expect_subtype(tt, audit, int_array, bool_array, false);
    tt_audit_expect_empty(tt, audit, tt_audit_inter(tt, int_array, tt.mk_negation(int_array_copy)), true);
    tt_audit_expect_empty(tt, audit, tt_audit_inter(tt, int_array, tt.mk_negation(bool_array)), false);

    int int_option = tt.mk_option(int_ty);
    int int_option_copy = tt.mk_option(int_ty);
    int wide_option = tt.mk_option(wide_ty);
    int bool_option = tt.mk_option(bool_ty);
    tt_audit_expect_subtype(tt, audit, int_option, int_option_copy, true);
    tt_audit_expect_subtype(tt, audit, int_option, wide_option, true);
    tt_audit_expect_subtype(tt, audit, int_option, bool_option, false);
    tt_audit_expect_empty(tt, audit, tt_audit_inter(tt, int_option, tt.mk_negation(int_option_copy)), true);
    tt_audit_expect_empty(tt, audit, tt_audit_inter(tt, int_option, tt.mk_negation(bool_option)), false);
}

fn void tt_audit_arrow_laws(pfront_types::TypeTable* tt, TtAudit* audit,
                            int int_ty, int wide_ty)
{
    int int_arrow = tt_audit_arrow(tt, int_ty, int_ty);
    int wide_domain = tt_audit_arrow(tt, wide_ty, int_ty);
    int wider_codomain = tt_audit_arrow(tt, int_ty, wide_ty);
    tt_audit_expect_subtype(tt, audit, wide_domain, int_arrow, true);
    tt_audit_expect_subtype(tt, audit, int_arrow, wide_domain, false);
    tt_audit_expect_subtype(tt, audit, int_arrow, wider_codomain, true);
    tt_audit_expect_subtype(tt, audit, wider_codomain, int_arrow, false);
    tt_audit_expect_empty(tt, audit, tt_audit_inter(tt, int_arrow, tt.mk_negation(wide_domain)), false);
    tt_audit_expect_empty(tt, audit, tt_audit_inter(tt, int_arrow, tt.mk_negation(int_arrow)), true);
}

fn void tt_audit_boolean_laws(pfront_types::TypeTable* tt, TtAudit* audit,
                              int int_ty, int bool_ty, int float_ty)
{
    int[3] prims;
    prims[0] = int_ty;
    prims[1] = bool_ty;
    prims[2] = float_ty;
    for (usz i = 0; i < 3; i++)
    {
        tt_audit_expect_subtype(tt, audit, prims[i], prims[i], true);
        tt_audit_expect_subtype(tt, audit, tt.t_never, prims[i], true);
        tt_audit_expect_subtype(tt, audit, prims[i], tt.t_top, true);
        tt_audit_expect_empty(tt, audit, tt_audit_inter(tt, prims[i], tt.mk_negation(prims[i])), true);
        int double_negation = tt.mk_negation(tt.mk_negation(prims[i]));
        tt_audit_expect_equivalent(tt, audit, prims[i], double_negation);
        for (usz j = 0; j < 3; j++)
        {
            int joined = tt_audit_union(tt, prims[i], prims[j]);
            tt_audit_expect_subtype(tt, audit, prims[i], joined, true);
            tt_audit_expect_empty(tt, audit, tt_audit_inter(tt, prims[i], prims[j]), i != j);
            tt_audit_expect_empty(tt, audit, tt_audit_inter(tt, prims[i], tt.mk_negation(prims[j])), i == j);
        }
    }
    int left = tt_audit_inter(tt, tt_audit_union(tt, int_ty, bool_ty), float_ty);
    int right = tt_audit_union(tt, tt_audit_inter(tt, int_ty, float_ty), tt_audit_inter(tt, bool_ty, float_ty));
    tt_audit_expect_equivalent(tt, audit, left, right);
    int neg_union = tt.mk_negation(tt_audit_union(tt, int_ty, bool_ty));
    int union_neg = tt_audit_inter(tt, tt.mk_negation(int_ty), tt.mk_negation(bool_ty));
    tt_audit_expect_equivalent(tt, audit, neg_union, union_neg);
    // An unexpanded union inside a conjunction must be distributed before
    // atom collection; this catches the nested-DNF false-empty regression.
    int nested = tt_audit_inter(tt, tt_audit_union(tt, int_ty, bool_ty), int_ty);
    tt_audit_expect_empty(tt, audit, nested, false);
    tt_audit_expect_subtype(tt, audit, nested, int_ty, true);
}

fn void tt_audit_nominal_laws(pfront_types::TypeTable* tt, TtAudit* audit,
                              pfront_core::PNode* nom_a, pfront_core::PNode* nom_b)
{
    // TypeTable nominal atoms carry a declaration; the audit needs two real,
    // distinct ones (the certificate passes the first two struct decls it
    // saw). Without them the laws are skipped, never failed.
    if (nom_a == null || nom_b == null || nom_a == nom_b)
    {
        audit.skipped_checks++;
        return;
    }
    int same_a = tt.mk_named(nom_a, 0x6b01u);
    int same_b = tt.mk_named(nom_a, 0x6b01u);
    int other = tt.mk_named(nom_b, 0x6b02u);
    tt_audit_expect_subtype(tt, audit, same_a, same_b, true);
    tt_audit_expect_subtype(tt, audit, same_b, same_a, true);
    tt_audit_expect_subtype(tt, audit, same_a, other, false);
    tt_audit_expect_empty(tt, audit, tt_audit_inter(tt, same_a, other), true);
    tt_audit_expect_empty(tt, audit, tt_audit_inter(tt, same_a, tt.mk_negation(same_b)), true);
}

fn void tt_audit_primitive_lattice(pfront_types::TypeTable* tt, TtAudit* audit)
{
    int[7] atoms;
    atoms[0] = tt.t_i32;
    atoms[1] = tt.t_f64;
    atoms[2] = tt.t_bool;
    atoms[3] = tt.t_char;
    atoms[4] = tt.t_string;
    atoms[5] = tt.t_unit;
    atoms[6] = tt.t_never;
    for (usz i = 0; i < 7; i++)
    {
        bool source_empty = i == 6;
        tt_audit_expect_empty(tt, audit, atoms[i], source_empty);
        for (usz j = 0; j < 7; j++)
        {
            bool expected_subtype = i == 6 || i == j;
            bool expected_empty = i == 6 || j == 6 || i != j;
            tt_audit_expect_subtype(tt, audit, atoms[i], atoms[j], expected_subtype);
            tt_audit_expect_empty(tt, audit, tt_audit_inter(tt, atoms[i], atoms[j]), expected_empty);
        }
    }
    int never_complement = tt.mk_negation(atoms[6]);
    tt_audit_expect_equivalent(tt, audit, tt.t_top, never_complement);
}

fn bool tt_audit_basis_subtype(usz source, usz target)
{
    if (source == 0) return target == 0 || target == 3;
    if (source == 1) return target == 1 || target == 3;
    if (source == 2) return target == 2;
    if (source == 3) return target == 3;
    return false;
}

fn void tt_audit_constructor_variance(pfront_types::TypeTable* tt, TtAudit* audit,
                                      int int_ty, int bool_ty, int float_ty)
{
    int[4] basis;
    basis[0] = int_ty;
    basis[1] = bool_ty;
    basis[2] = float_ty;
    basis[3] = tt_audit_union(tt, int_ty, bool_ty);
    for (usz source = 0; source < 4; source++)
    {
        for (usz target = 0; target < 4; target++)
        {
            bool expected = tt_audit_basis_subtype(source, target);
            // Flat's arrays are INVARIANT (they are mutable in place, like
            // the ptr/ref shapes), unlike the TypeStore audit's covariant
            // idealization: array(X) <= array(Y) iff the payloads match in
            // both directions. Slices, tuples and options stay covariant.
            bool expected_array = source == target;
            int source_array = tt.mk_array(basis[source], 0);
            int target_array = tt.mk_array(basis[target], 0);
            int source_option = tt.mk_option(basis[source]);
            int target_option = tt.mk_option(basis[target]);
            int source_tuple = tt_audit_tuple2(tt, basis[source], int_ty);
            int target_tuple = tt_audit_tuple2(tt, basis[target], int_ty);
            tt_audit_expect_subtype(tt, audit, source_array, target_array, expected_array);
            tt_audit_expect_subtype(tt, audit, source_option, target_option, expected);
            tt_audit_expect_subtype(tt, audit, source_tuple, target_tuple, expected);

            // Function domains are contravariant, while codomains are
            // covariant. Each expected answer is computed from the already
            // tested primitive/union basis relation, not from arrow nodes.
            int source_domain_arrow = tt_audit_arrow(tt, basis[target], int_ty);
            int target_domain_arrow = tt_audit_arrow(tt, basis[source], int_ty);
            int source_codomain_arrow = tt_audit_arrow(tt, int_ty, basis[source]);
            int target_codomain_arrow = tt_audit_arrow(tt, int_ty, basis[target]);
            tt_audit_expect_subtype(tt, audit, source_domain_arrow, target_domain_arrow,
                                    tt_audit_basis_subtype(source, target));
            tt_audit_expect_subtype(tt, audit, source_codomain_arrow, target_codomain_arrow, expected);
        }
    }
}

fn void tt_audit_distribution_matrix(pfront_types::TypeTable* tt, TtAudit* audit,
                                     int int_ty, int bool_ty, int float_ty)
{
    int[3] atoms;
    atoms[0] = int_ty;
    atoms[1] = bool_ty;
    atoms[2] = float_ty;
    for (usz left = 0; left < 3; left++)
    {
        for (usz right = 0; right < 3; right++)
        {
            for (usz factor = 0; factor < 3; factor++)
            {
                int distributed_left = tt_audit_inter(tt, tt_audit_union(tt, atoms[left], atoms[right]), atoms[factor]);
                int distributed_right = tt_audit_union(tt, tt_audit_inter(tt, atoms[left], atoms[factor]),
                                                       tt_audit_inter(tt, atoms[right], atoms[factor]));
                tt_audit_expect_equivalent(tt, audit, distributed_left, distributed_right);
                int demorgan_left = tt.mk_negation(tt_audit_union(tt, atoms[left], atoms[right]));
                int demorgan_right = tt_audit_inter(tt, tt.mk_negation(atoms[left]), tt.mk_negation(atoms[right]));
                tt_audit_expect_equivalent(tt, audit, demorgan_left, demorgan_right);
            }
        }
    }
}

// The public entry the record certificate (theory_records) calls. `nom_a` and
// `nom_b` are the two distinct declarations the nominal laws exercise; null
// skips those laws as untestable rather than failing them.
fn bool tt_verify_semantic_laws(pfront_types::TypeTable* tt, TtAudit* audit,
                                pfront_core::PNode* nom_a, pfront_core::PNode* nom_b)
{
    audit.init();
    if (tt == null)
    {
        audit.invalid_table = true;
        audit.failures = 1;
        return false;
    }
    if ((usz)tt.count + 512 >= pfront_types::MAX_TYPES)
    {
        audit.skipped_checks++;
        return true;
    }
    int int_ty = tt.t_i32;
    int bool_ty = tt.t_bool;
    int float_ty = tt.t_f64;
    int wide_ty = tt_audit_union(tt, int_ty, bool_ty);
    tt_audit_boolean_laws(tt, audit, int_ty, bool_ty, float_ty);
    tt_audit_primitive_lattice(tt, audit);
    tt_audit_constructor_variance(tt, audit, int_ty, bool_ty, float_ty);
    tt_audit_distribution_matrix(tt, audit, int_ty, bool_ty, float_ty);
    tt_audit_nominal_laws(tt, audit, nom_a, nom_b);
    tt_audit_product_laws(tt, audit, int_ty, bool_ty, wide_ty);
    tt_audit_array_option_laws(tt, audit, int_ty, bool_ty, wide_ty);
    tt_audit_arrow_laws(tt, audit, int_ty, wide_ty);
    tt_audit_record_width_depth(tt, audit);
    // Invalid references must be inconclusive, never a proof of emptiness.
    audit.expect(tt_is_empty(tt, -1), false);
    audit.expect(tt_is_empty(tt, (int)pfront_types::MAX_TYPES + 10), false);
    // (The recursion-budget check of the TypeStore original is structural
    // here: TT_MAX_DEPTH is internal to the procedure and its exhaustion
    // yields TRI_UNKNOWN, which tt_is_empty reports as not-proven-empty.)
    return audit.failures == 0 && !audit.invalid_table;
}

// ----------------------------------------------------------------------------
// The production self-test (`--subtype-selftest`), ported from the deleted
// engine's se_selftest onto the TypeTable-backed relation. Same case table,
// same kinds (0 = subtype yes, 1 = not proved, 2 = equivalent, 4 = must stay
// unknown), three deliberate expectation changes documented in the ROADMAP:
// records subtype by width while intersecting exactly (so {a:int,b:bool} <=
// {a:int} is now a YES and its intersection is empty), and arrays are
// invariant like every mutable shape (so [int] <= [int|bool] is now a NO).
// ----------------------------------------------------------------------------
struct TtTest
{
    char* name;
    int   kind;
    int   a;
    int   b;
}

extern fn void* malloc(usz size);
extern fn void  free(void* ptr);

fn int tt_test_check(pfront_types::TypeTable* tt, TtTest* t)
{
    if (t.kind == 4)
    {
        // Asserting incompleteness: the raw procedure must say UNKNOWN here.
        int r = tt_subtype(tt, t.a, t.b);
        if (r == TRI_UNKNOWN) { return 0; }
        pfront_core::printf("  FAIL  %-46s expected unknown, got %d\n", t.name, r);
        return 1;
    }
    bool got;
    bool expect = t.kind == 0;
    if (t.kind == 2)
    {
        got = tt_semantic_subtype(tt, t.a, t.b) && tt_semantic_subtype(tt, t.b, t.a);
        expect = true;
    }
    else
    {
        got = tt_semantic_subtype(tt, t.a, t.b);
    }
    if (got != expect)
    {
        pfront_core::printf("  FAIL  %-46s got %s\n", t.name, got ? "yes" : "no");
        return 1;
    }
    return 0;
}

fn int tt_tuple2(pfront_types::TypeTable* tt, int a, int b)
{
    int[2] k;
    k[0] = a;
    k[1] = b;
    return tt.mk_tuple(&k[0], 2);
}

fn int tt_pair_inter(pfront_types::TypeTable* tt, int a, int b)
{
    int[2] k;
    k[0] = a < b ? a : b;
    k[1] = a < b ? b : a;
    return tt.mk_intersect(&k[0], 2);
}

fn int tt_pair_union(pfront_types::TypeTable* tt, int a, int b)
{
    int[2] k;
    k[0] = a < b ? a : b;
    k[1] = a < b ? b : a;
    return tt.mk_union(&k[0], 2);
}

fn int tt_arrow1(pfront_types::TypeTable* tt, int d, int r)
{
    int[1] p;
    p[0] = d;
    return tt.mk_fn(&p[0], 1, r);
}

fn int tt_rec1(pfront_types::TypeTable* tt, uint label, int ty)
{
    int[1] l;
    int[1] t;
    l[0] = (int)label;
    t[0] = ty;
    return tt.mk_record(&l[0], &t[0], 1);
}

fn int tt_rec2(pfront_types::TypeTable* tt, uint l1, int t1, uint l2, int t2)
{
    int[2] l;
    int[2] t;
    l[0] = (int)l1;
    l[1] = (int)l2;
    t[0] = t1;
    t[1] = t2;
    return tt.mk_record(&l[0], &t[0], 2);
}

fn int tt_selftest()
{
    pfront_core::printf("=== subtype self-test ===\n");
    pfront_types::TypeTable* tt =
        (pfront_types::TypeTable*)malloc(pfront_types::TypeTable::size);
    tt.init();

    int t_int   = tt.t_i32;
    int t_bool  = tt.t_bool;
    int t_str   = tt.t_string;
    int t_char  = tt.t_char;
    int t_never = tt.t_never;
    int t_top   = tt.t_top;
    int t_bot   = tt.t_never;

    int t_iu  = tt_pair_union(tt, t_int, t_bool);
    int t_ib  = tt_pair_inter(tt, t_int, t_bool);
    int t_niu = tt.mk_negation(t_iu);
    int t_ni  = tt.mk_negation(t_int);
    int t_nbc = tt.mk_negation(t_bool);

    // products and arrows
    int p_ii  = tt_tuple2(tt, t_int, t_int);
    int p_ib  = tt_tuple2(tt, t_int, t_bool);
    int p_iii = tt_tuple2(tt, t_int, p_ii);
    int p_iiu = tt_tuple2(tt, t_int, t_iu);
    int p_iib = tt_tuple2(tt, t_int, t_ib);
    int f_ii = tt_arrow1(tt, t_int, t_int);
    int f_ti = tt_arrow1(tt, t_top, t_int);
    int f_iu = tt_arrow1(tt, t_int, t_iu);
    int f_bi = tt_arrow1(tt, t_bool, t_int);

    // nominals: two distinct fabricated declarations
    pfront_core::Arena* ar = (pfront_core::Arena*)malloc(pfront_core::Arena::size);
    ar.init();
    pfront_core::PNode* d1 = (pfront_core::PNode*)ar.alloc(pfront_core::PNode::size, 1);
    pfront_core::PNode* d2 = (pfront_core::PNode*)ar.alloc(pfront_core::PNode::size, 1);
    d1.kind = pfront_core::NodeKind.N_DECL_STRUCT; d1.name_id = 1; d1.child_count = 0;
    d2.kind = pfront_core::NodeKind.N_DECL_STRUCT; d2.name_id = 2; d2.child_count = 0;
    int n_1  = tt.mk_named(d1, 1);
    int n_2  = tt.mk_named(d2, 2);
    int n_1u = tt_pair_union(tt, n_1, t_int);

    // arrays / options: positive-length sequences, as the engine's lengthless arrays
    int a_i = tt.mk_array(t_int, 1);
    int a_u = tt.mk_array(t_iu, 1);
    int a_b = tt.mk_array(t_bool, 1);
    int o_i = tt.mk_option(t_int);
    int o_u = tt.mk_option(t_iu);

    // records {a:int}, {a:int,b:bool}, {a:int|bool}
    int r_a  = tt_rec1(tt, 10, t_int);
    int r_ab = tt_rec2(tt, 10, t_int, 11, t_bool);
    int r_au = tt_rec1(tt, 10, t_iu);

    TtTest[96] cases;
    usz n = 0;

    // ── lattice basics ──────────────────────────────────────────────────────
    cases[n].name = "int <= int";                    cases[n].kind = 0; cases[n].a = t_int;   cases[n].b = t_int;   n++;
    cases[n].name = "⊥ <= int";                      cases[n].kind = 0; cases[n].a = t_bot;   cases[n].b = t_int;   n++;
    cases[n].name = "int <= ⊤";                      cases[n].kind = 0; cases[n].a = t_int;   cases[n].b = t_top;   n++;
    cases[n].name = "never <= int";                  cases[n].kind = 0; cases[n].a = t_never; cases[n].b = t_int;   n++;
    cases[n].name = "int <= bool  (must be no)";     cases[n].kind = 1; cases[n].a = t_int;   cases[n].b = t_bool;  n++;
    cases[n].name = "int <= int|bool";               cases[n].kind = 0; cases[n].a = t_int;   cases[n].b = t_iu;    n++;
    cases[n].name = "int|bool <= int  (must be no)"; cases[n].kind = 1; cases[n].a = t_iu;    cases[n].b = t_int;   n++;
    cases[n].name = "int ∧ bool ≃ ⊥";                cases[n].kind = 2; cases[n].a = t_ib;    cases[n].b = t_bot;   n++;
    cases[n].name = "int ∧ bool <= int";             cases[n].kind = 0; cases[n].a = t_ib;    cases[n].b = t_int;   n++;
    cases[n].name = "A ∧ ¬A ≃ ⊥  (contradiction)";   cases[n].kind = 2; cases[n].a = tt_pair_inter(tt, t_int, t_ni); cases[n].b = t_bot; n++;
    cases[n].name = "A ∨ ¬A ≃ ⊤  (excluded middle)"; cases[n].kind = 2; cases[n].a = tt_pair_union(tt, t_int, t_ni); cases[n].b = t_top; n++;
    cases[n].name = "¬(A|bool) ≃ ¬A ∧ ¬bool";        cases[n].kind = 2; cases[n].a = t_niu; cases[n].b = tt_pair_inter(tt, t_ni, t_nbc); n++;
    cases[n].name = "¬(A ∧ bool) ≃ ¬A ∨ ¬bool";      cases[n].kind = 2; cases[n].a = tt.mk_negation(t_ib); cases[n].b = tt_pair_union(tt, t_ni, t_nbc); n++;
    cases[n].name = "¬¬A ≃ A";                       cases[n].kind = 2; cases[n].a = tt.mk_negation(t_ni); cases[n].b = t_int; n++;
    cases[n].name = "(A|bool) ∧ char ≃ (A∧char) | (bool∧char)";
    cases[n].kind = 2;
    cases[n].a = tt_pair_inter(tt, tt_pair_union(tt, t_int, t_bool), t_char);
    cases[n].b = tt_pair_union(tt, tt_pair_inter(tt, t_int, t_char), tt_pair_inter(tt, t_bool, t_char));
    n++;

    // ── products ────────────────────────────────────────────────────────────
    cases[n].name = "int×int <= int×int";                  cases[n].kind = 0; cases[n].a = p_ii;  cases[n].b = p_ii;   n++;
    cases[n].name = "int×int <= int×(int|bool)";           cases[n].kind = 0; cases[n].a = p_ii;  cases[n].b = p_iiu;  n++;
    cases[n].name = "int×int <= int×bool  (must be no)";   cases[n].kind = 1; cases[n].a = p_ii;  cases[n].b = p_ib;   n++;
    cases[n].name = "int×(int∧bool) ≃ ⊥";                  cases[n].kind = 2; cases[n].a = p_iib; cases[n].b = t_bot;  n++;
    cases[n].name = "int×int ≰ int×int×int (arity)";       cases[n].kind = 1; cases[n].a = p_ii;  cases[n].b = p_iii;  n++;
    cases[n].name = "int×bool <= int×int  (must be no)";   cases[n].kind = 1; cases[n].a = p_ib;  cases[n].b = p_ii;   n++;

    // ── arrows: contravariant domain, covariant codomain ────────────────────
    cases[n].name = "(int→int) <= (int→int|bool)";         cases[n].kind = 0; cases[n].a = f_ii; cases[n].b = f_iu; n++;
    cases[n].name = "(⊤→int) <= (int→int)  [contra]";      cases[n].kind = 0; cases[n].a = f_ti; cases[n].b = f_ii; n++;
    cases[n].name = "(int→int) <= (⊤→int)  (must be no)";  cases[n].kind = 1; cases[n].a = f_ii; cases[n].b = f_ti; n++;
    cases[n].name = "(int→int) <= (bool→int) (must be no)"; cases[n].kind = 1; cases[n].a = f_ii; cases[n].b = f_bi; n++;

    // ── arrays: invariant, like every mutable shape ─────────────────────────
    cases[n].name = "[int] <= [int|bool]  (must be no: arrays are invariant)";
    cases[n].kind = 1; cases[n].a = a_i; cases[n].b = a_u; n++;
    cases[n].name = "[int] <= [bool]  (must be no)";       cases[n].kind = 1; cases[n].a = a_i;  cases[n].b = a_b;  n++;

    // ── options: covariant in the payload ───────────────────────────────────
    cases[n].name = "int? <= (int|bool)?";                 cases[n].kind = 0; cases[n].a = o_i;  cases[n].b = o_u;  n++;

    // ── records: width subtyping, exact intersection ────────────────────────
    cases[n].name = "{a:int} <= {a:int}";                  cases[n].kind = 0; cases[n].a = r_a;   cases[n].b = r_a;  n++;
    cases[n].name = "{a:int,b:bool} <= {a:int} (width)";
    cases[n].kind = 0; cases[n].a = r_ab; cases[n].b = r_a; n++;
    cases[n].name = "{a:int} ∧ {a:int,b:bool} ≃ ⊥ (exact)";
    cases[n].kind = 2; cases[n].a = tt_pair_inter(tt, r_a, r_ab); cases[n].b = t_bot; n++;
    cases[n].name = "{a:int} <= {a:int|bool}";             cases[n].kind = 0; cases[n].a = r_a;   cases[n].b = r_au; n++;

    // ── nominals ────────────────────────────────────────────────────────────
    cases[n].name = "n_1 <= n_1";                          cases[n].kind = 0; cases[n].a = n_1;  cases[n].b = n_1;  n++;
    cases[n].name = "n_1 <= n_2  (must be no)";            cases[n].kind = 1; cases[n].a = n_1;  cases[n].b = n_2;  n++;
    cases[n].name = "n_1 <= int|n_1";                      cases[n].kind = 0; cases[n].a = n_1;  cases[n].b = n_1u; n++;

    // ── transitivity, by hand: three links of a chain ───────────────────────
    cases[n].name = "int <= int|bool <= ⊤ (link 1)";       cases[n].kind = 0; cases[n].a = t_int; cases[n].b = t_iu;  n++;
    cases[n].name = "int <= int|bool <= ⊤ (link 2)";       cases[n].kind = 0; cases[n].a = t_iu;  cases[n].b = t_top; n++;

    // ── negative facts that must NOT be proved ──────────────────────────────
    cases[n].name = "⊤ <= int  (must be no)";              cases[n].kind = 1; cases[n].a = t_top;  cases[n].b = t_int;   n++;
    cases[n].name = "int <= ⊥  (must be no)";              cases[n].kind = 1; cases[n].a = t_int;  cases[n].b = t_bot;   n++;
    cases[n].name = "char <= int  (must be no)";           cases[n].kind = 1; cases[n].a = t_char; cases[n].b = t_int;   n++;

    // ── more shapes: nesting, arity, labels ─────────────────────────────────
    cases[n].name = "int×(int×int) <= int×(int×(int|bool))";
    cases[n].kind = 0; cases[n].a = tt_tuple2(tt, t_int, p_ii); cases[n].b = tt_tuple2(tt, t_int, p_iiu); n++;
    cases[n].name = "[int×(int∧bool)] ≃ ⊥";
    cases[n].kind = 2; cases[n].a = tt.mk_array(p_iib, 1); cases[n].b = t_bot; n++;
    cases[n].name = "{a:int} <= {b:int}  (labels differ, must be no)";
    cases[n].kind = 1; cases[n].a = r_a; cases[n].b = tt_rec1(tt, 11, t_int); n++;
    cases[n].name = "(int→int)×int <= (int→int)×(int|bool)";
    cases[n].kind = 0; cases[n].a = tt_tuple2(tt, f_ii, t_int); cases[n].b = tt_tuple2(tt, f_ii, t_iu); n++;
    cases[n].name = "never? <= int?";
    cases[n].kind = 0; cases[n].a = tt.mk_option(t_never); cases[n].b = tt.mk_option(t_int); n++;
    cases[n].name = "⊤? <= int?  (must be no)";
    cases[n].kind = 1; cases[n].a = tt.mk_option(t_top); cases[n].b = tt.mk_option(t_int); n++;

    // μ: honestly undecided by the set procedure until a dedicated layer lands
    int mu = tt.mk_mu(t_int, 0);
    cases[n].name = "μX.int <= int  (needs unfolding: expect unknown)";
    cases[n].kind = 4; cases[n].a = mu; cases[n].b = t_int; n++;

    // ── malformed references are inconclusive, never proofs ─────────────────
    cases[n].name = "is_empty(-1) is false";
    cases[n].kind = 5; n++;
    cases[n].name = "is_empty(MAX+10) is false";
    cases[n].kind = 5; n++;

    int fails = 0;
    usz scored = 0;
    for (usz i = 0; i < n; i++)
    {
        if (cases[i].kind == 5)
        {
            // the malformed-input probes assert tt_is_empty's total function
            scored++;
            bool e1 = tt_is_empty(tt, -1);
            bool e2 = tt_is_empty(tt, (int)pfront_types::MAX_TYPES + 10);
            if (e1 || e2)
            {
                pfront_core::printf("  FAIL  %-46s malformed input proved empty\n", cases[i].name);
                fails++;
            }
            continue;
        }
        scored++;
        fails = fails + tt_test_check(tt, &cases[i]);
    }

    pfront_core::printf("  --------------------------------------------------\n");
    pfront_core::printf("  self-test: %d/%d passed, %d failed\n", (int)(scored - (usz)fails), (int)(scored), fails);
    free((void*)tt);
    free((void*)ar);
    return fails;
}
