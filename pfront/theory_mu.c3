// ============================================================================
// theory_mu.c3 — Iso-recursive μ-types with contractivity + proper unfolding
// ----------------------------------------------------------------------------
// FCB §5.3 treats μ-types via the UNFOLDING equivalence  μα.t ≃ t[μα.t/α]. Two
// ingredients are needed for the subtyping algorithm to stay terminating:
//
//   (1) CONTRACTIVITY: every recursive occurrence must be guarded by a type
//       constructor (tuple, record, arrow, nominal, prim, array). A type like
//       μα.α or μα.μβ.α is NOT contractive — it would unfold to itself forever.
//
//   (2) A MEMO TABLE (the "already seen" set, sometimes written A) so that
//       when we encounter (μα.t) ≤ s while already assuming it, we answer
//       true coinductively (Park's principle). CDuce represents A as a set
//       of pairs (L, R) currently on the stack; we use a bounded hash of the
//       pair plus a depth cap.
//
// This file provides:
//
//   * μ-type construction with De Bruijn indices (ST_VAR / ST_MU),
//   * contractivity check (recursively; a μ-body is contractive iff every
//     free ST_VAR path to the variable crosses a constructor),
//   * one-step unfolding: unfold(μα.t) = t[μα.t/0] with De Bruijn shift,
//   * the subtyping algorithm over μ-types using the FCB coinductive rule
//       (μα.t ≤ s) ⇔ (t[μα.t/0] ≤ s)   (unfold left)
//       (t ≤ μβ.s) ⇔ (t ≤ s[μβ.s/0])   (unfold right)
//     guarded by the A set (memo) and a global step budget to avoid divergence
//     if a non-contractive μ slips through.
//
// Reference: Frisch/Castagna/Benzaken 2008 §5.3; Brandt/Henglein 1998
// "Coinductive axiomatization of recursive type equality and subtyping".
// ============================================================================

module theory_mu;

import pfront_lex;
import pfront_core;
import pfront_types;
import theory_term;
import theory_subtype;
import theory_subtype_tt;

alias Tk    = pfront_lex::TokenType;
alias Node  = pfront_core::PNode;
alias Nk    = pfront_core::NodeKind;
alias Arena = pfront_core::Arena;
alias TypeTable = pfront_types::TypeTable;
alias TyKind = pfront_types::TyKind;
alias TyNode = pfront_types::TyNode;

extern fn void* malloc(usz size);
extern fn void* calloc(usz nmemb, usz size);
extern fn void  free(void* ptr);
extern fn int   printf(char* fmt, ...);
extern fn int   snprintf(char* buf, usz n, char* fmt, ...);

const int MU_MAX_DEPTH  = 120;
const int MU_MAX_UNFOLD = 64;
const int MU_MAX_MEMO   = 4096;

// Memo pair (lhs, rhs) for coinductive circularity detection
struct MemoPair { int l; int r; }

struct MuState
{
    TypeTable* tt;
    Arena*     arena;

    // statistics
    usz n_mu;
    usz n_contractive;
    usz n_non_contractive;
    usz n_unfold_left;
    usz n_unfold_right;
    usz n_memo_hit;
    usz n_subtype_calls;
    usz n_shift_steps;

    // memo table (simple linear probe array)
    MemoPair* memo;
    usz       memo_count;

    // budget (per-query) so we don't loop forever
    int budget;

    // declarations
    MuDecl* mdecls;
    usz     n_decls;
    usz     n_uninhabited, n_compared, n_equal_pairs, n_subtype_pairs;
    usz     n_w4250, n_n4251;
    pfront_core::DiagBag*  diags;
    pfront_core::Interner* interner;
    char*   file;
}

fn void MuState.attach(MuState* ms, pfront_core::DiagBag* d, pfront_core::Interner* it, char* file)
{
    ms.diags = d; ms.interner = it; ms.file = file;
}

fn void MuState.init(MuState* ms, Arena* a, TypeTable* tt)
{
    ms.arena = a; ms.tt = tt;
    ms.n_mu = 0; ms.n_contractive = 0; ms.n_non_contractive = 0;
    ms.n_unfold_left = 0; ms.n_unfold_right = 0; ms.n_memo_hit = 0;
    ms.n_subtype_calls = 0; ms.n_shift_steps = 0;
    ms.memo = (MemoPair*)calloc(MU_MAX_MEMO, 16);
    ms.memo_count = 0;
    ms.budget = MU_MAX_UNFOLD;
    ms.mdecls = (MuDecl*)calloc(MU_MAX_DECLS, MuDecl::size);
    ms.n_decls = 0; ms.n_uninhabited = 0; ms.n_compared = 0; ms.n_equal_pairs = 0; ms.n_subtype_pairs = 0;
    ms.n_w4250 = 0; ms.n_n4251 = 0; ms.diags = null; ms.interner = null; ms.file = null;
}

fn void memo_clear(MuState* ms)
{
    ms.memo_count = 0; ms.budget = MU_MAX_UNFOLD;
}

fn bool memo_seen(MuState* ms, int l, int r)
{
    for (usz i = 0; i < ms.memo_count; i++)
    {
        if (ms.memo[i].l == l && ms.memo[i].r == r) { ms.n_memo_hit = ms.n_memo_hit + 1; return true; }
    }
    if (ms.memo_count < MU_MAX_MEMO)
    {
        ms.memo[ms.memo_count].l = l;
        ms.memo[ms.memo_count].r = r;
        ms.memo_count = ms.memo_count + 1;
    }
    return false;
}

// ── μ-terms over TypeTable ──────────────────────────────────────────────
// The μ-algebra's working syntax is TypeTable itself: TY_MU is the binder
// (body in args[0]; the stored bind depth is unused -- the algebra counts
// binders syntactically), TY_MUVAR is the de Bruijn variable (index in
// length, interned by index alone, which is sound for de Bruijn templates:
// a node's indices are relative to its own binders, so syntactically equal
// fragments are the same template wherever they are shared), and the
// constructors map to their TypeTable kinds. TypeStore allocated a fresh
// node per construction; TypeTable hash-conses, which only ever strengthens
// the a == b identities the coinductive memo relies on. The algebra decides
// contractivity, shift, substitution and unfolding over these nodes, and
// hands μ-free, nominal-free terms to the TypeTable-backed set relation.
// Arrays in μ-terms are built with length 1: the TypeStore array carried no
// length and its emptiness treated array(⊥) as empty, which is what flags
// [S; n] recursion cycles as uninhabited (W4250) -- a length-0 TypeTable
// array would be provably inhabited ([⊥; 0] is the empty array) and would
// silently disable that detection. Slices map to the same positive-length
// atom, as the old translation did.
fn int mu_tuple2(TypeTable* tt, int a, int b)
{
    int[2] k;
    k[0] = a;
    k[1] = b;
    return tt.mk_tuple(&k[0], 2);
}

fn int mu_union2(TypeTable* tt, int a, int b)
{
    int[2] k;
    k[0] = a < b ? a : b;
    k[1] = a < b ? b : a;
    return tt.mk_union(&k[0], 2);
}

fn int mu_inter2(TypeTable* tt, int a, int b)
{
    int[2] k;
    k[0] = a < b ? a : b;
    k[1] = a < b ? b : a;
    return tt.mk_intersect(&k[0], 2);
}

fn int mu_arrow(TypeTable* tt, int domain, int ret)
{
    int[1] p;
    p[0] = domain;
    return tt.mk_fn(&p[0], 1, ret);
}

// The old fallback was theory_subtype_full::translate_type, which mapped a
// non-recursive nominal name to an opaque atom keyed by name id. The
// TypeTable atom is keyed by the resolved declaration instead -- same
// distinctness, stronger identity. Unknown shapes widen to ⊤, never fail.
fn int mu_translate_type(TypeTable* tt, Node* t, int depth)
{
    if (t == null || depth > 64) { return tt.t_top; }
    int set_ty = theory_subtype::ast_type_to_tt_type(tt, t, depth);
    if (set_ty >= 0) { return set_ty; }
    if ((t.kind == Nk.N_TY_NAME || t.kind == Nk.N_TY_PATH) && t.resolved != null)
    {
        return tt.mk_named(t.resolved, t.name_id);
    }
    return tt.t_top;
}

// ── Contractivity check ──────────────────────────────────────────────────
// A body is contractive iff every ST_VAR matching `bind_idx` appears under at
// least one CONSTRUCTOR (prim/nominal/tuple/arrow/array/record).
//
// In De Bruijn terms for a single μ-binder the "bound variable" is index 0
// (the innermost binder), which is what we are checking for.
fn bool contractive_walk(TypeTable* tt, int ty, int depth, bool under_ctor, int bind_idx)
{
    if (ty < 0 || depth > MU_MAX_DEPTH) { return true; }
    int root = tt.find(ty);
    TyNode* n = &tt.nodes[root];
    bool is_ctor = theory_subtype_tt::tt_is_prim_node(n)
        || n.kind == TyKind.TY_NAMED
        || n.kind == TyKind.TY_TUPLE || n.kind == TyKind.TY_FN
        || n.kind == TyKind.TY_ARRAY || n.kind == TyKind.TY_RECORD;
    bool now_under = under_ctor || is_ctor;
    switch (n.kind)
    {
        case TyKind.TY_NEVER:
        case TyKind.TY_TOP:    return true;
        case TyKind.TY_MUVAR:
            // If this var is the bound one, we must be under a constructor.
            if ((int)n.length == bind_idx) { return now_under; }
            return true;
        case TyKind.TY_NAMED: return true;
        case TyKind.TY_NEGATION:
            if (n.arg_count >= 1) { return contractive_walk(tt, n.args[0], depth+1, now_under, bind_idx); }
            return true;
        case TyKind.TY_MU:
            // Nested μ: its body binds a new variable (index 0 shifts to 1).
            // Its body is under its own binder but our question is about
            // the OUTER binder (bind_idx+1 under the nested μ).
            if (n.arg_count >= 1)
            {
                return contractive_walk(tt, n.args[0], depth+1, now_under, bind_idx + 1);
            }
            return true;
        case TyKind.TY_OPTION:
            if (n.arg_count >= 1) { return contractive_walk(tt, n.args[0], depth+1, true, bind_idx); }
            return true;
        case TyKind.TY_RECORD:
        {
            // args alternate (label, type): descend payloads only. (The μ-term
            // syntax never builds records, but the guard keeps the walk total.)
            for (usz i = 0; i + 1 < n.arg_count; i += 2)
            {
                if (!contractive_walk(tt, n.args[i + 1], depth+1, true, bind_idx)) { return false; }
            }
            return true;
        }
        default: break;
    }
    // UNION / INTERSECT / TUPLE / FN / ARRAY: check children under the current
    // context (TUPLE/FN/ARRAY are themselves ctors, so children are under one;
    // UNION/INTERSECT are propositional connectives, not type formers).
    for (usz i = 0; i < n.arg_count; i++)
    {
        bool child_under = now_under;
        if (n.kind == TyKind.TY_TUPLE || n.kind == TyKind.TY_FN
            || n.kind == TyKind.TY_ARRAY) { child_under = true; }
        if (!contractive_walk(tt, n.args[i], depth+1, child_under, bind_idx)) { return false; }
    }
    return true;
}


fn bool MuState.check_contractive(MuState* ms, int body)
{
    bool ok = contractive_walk(ms.tt, body, 0, false, 0);
    if (ok) { ms.n_contractive = ms.n_contractive + 1; }
    else    { ms.n_non_contractive = ms.n_non_contractive + 1; }
    return ok;
}

// ── De Bruijn shifting ──────────────────────────────────────────────────
// When substituting under a binder we must shift free variables by 1.
// shift(ty, cutoff, d) adds d to every ST_VAR with index >= cutoff.
fn int shift(TypeTable* tt, int ty, int cutoff, int d, int depth)
{
    if (ty < 0 || depth > MU_MAX_DEPTH) { return ty; }
    int root = tt.find(ty);
    TyNode* n = &tt.nodes[root];
    switch (n.kind)
    {
        case TyKind.TY_MUVAR:
        {
            int idx = (int)n.length;
            if (idx >= cutoff) { return tt.mk_muv(idx + d); }
            return ty;
        }
        case TyKind.TY_NEVER:
        case TyKind.TY_TOP:    return ty;
        case TyKind.TY_NEGATION:
            if (n.arg_count >= 1)
            {
                int inner = shift(tt, n.args[0], cutoff, d, depth+1);
                return tt.mk_negation(inner);
            }
            return ty;
        case TyKind.TY_MU:
            // body is under a new binder: variables below cutoff stay the
            // same; the bound var is cutoff+1 inside.
            if (n.arg_count >= 1)
            {
                int body = shift(tt, n.args[0], cutoff + 1, d, depth+1);
                return tt.mk_mu(body, 0);
            }
            return ty;
        case TyKind.TY_UNION:
            if (n.arg_count >= 1)
            {
                int acc = shift(tt, n.args[0], cutoff, d, depth+1);
                for (usz i = 1; i < n.arg_count; i++) { acc = mu_union2(tt, acc, shift(tt, n.args[i], cutoff, d, depth+1)); }
                return acc;
            }
            return ty;
        case TyKind.TY_INTERSECT:
            if (n.arg_count >= 1)
            {
                int acc = shift(tt, n.args[0], cutoff, d, depth+1);
                for (usz i = 1; i < n.arg_count; i++) { acc = mu_inter2(tt, acc, shift(tt, n.args[i], cutoff, d, depth+1)); }
                return acc;
            }
            return ty;
        case TyKind.TY_TUPLE:
        {
            if (n.arg_count < 1) { return ty; }
            int[32] kids;
            usz m = n.arg_count < 32 ? n.arg_count : 32;
            for (usz i = 0; i < m; i++) { kids[i] = shift(tt, n.args[i], cutoff, d, depth+1); }
            return tt.mk_tuple(&kids[0], m);
        }
        case TyKind.TY_FN:
        {
            if (n.arg_count == 2)
            {
                int l = shift(tt, n.args[0], cutoff, d, depth+1);
                int r = shift(tt, n.args[1], cutoff, d, depth+1);
                return mu_arrow(tt, l, r);
            }
            return ty;
        }
        case TyKind.TY_ARRAY:
            if (n.arg_count >= 1) { return tt.mk_array(shift(tt, n.args[0], cutoff, d, depth+1), 1); }
            return ty;
        case TyKind.TY_OPTION:
            if (n.arg_count >= 1) { return tt.mk_option(shift(tt, n.args[0], cutoff, d, depth+1)); }
            return ty;
        default: return ty;
    }
}


// ── Substitution: subst(ty, j, s) replaces ST_VAR(j) in ty with s, and
// decreases higher variables by 1 (closing the binder). We assume s has
// been lifted already if substituting under a binder.
fn int subst(TypeTable* tt, int ty, int j, int s, int depth)
{
    if (ty < 0 || depth > MU_MAX_DEPTH) { return ty; }
    int root = tt.find(ty);
    TyNode* n = &tt.nodes[root];
    switch (n.kind)
    {
        case TyKind.TY_MUVAR:
        {
            int idx = (int)n.length;
            if (idx == j) { return s; }
            if (idx > j) { return tt.mk_muv(idx - 1); }
            return ty;
        }
        case TyKind.TY_NEVER:
        case TyKind.TY_TOP:    return ty;
        case TyKind.TY_NEGATION:
            if (n.arg_count >= 1)
            {
                int inner = subst(tt, n.args[0], j, s, depth+1);
                return tt.mk_negation(inner);
            }
            return ty;
        case TyKind.TY_MU:
            if (n.arg_count >= 1)
            {
                // under a binder: shift s up by 1, substitute body with j+1
                int s_shifted = shift(tt, s, 0, 1, 0);
                int body = subst(tt, n.args[0], j + 1, s_shifted, depth+1);
                return tt.mk_mu(body, 0);
            }
            return ty;
        case TyKind.TY_UNION:
            if (n.arg_count >= 1)
            {
                int acc = subst(tt, n.args[0], j, s, depth+1);
                for (usz i = 1; i < n.arg_count; i++) { acc = mu_union2(tt, acc, subst(tt, n.args[i], j, s, depth+1)); }
                return acc;
            }
            return ty;
        case TyKind.TY_INTERSECT:
            if (n.arg_count >= 1)
            {
                int acc = subst(tt, n.args[0], j, s, depth+1);
                for (usz i = 1; i < n.arg_count; i++) { acc = mu_inter2(tt, acc, subst(tt, n.args[i], j, s, depth+1)); }
                return acc;
            }
            return ty;
        case TyKind.TY_TUPLE:
        {
            if (n.arg_count < 1) { return ty; }
            int[32] kids;
            usz m = n.arg_count < 32 ? n.arg_count : 32;
            for (usz i = 0; i < m; i++) { kids[i] = subst(tt, n.args[i], j, s, depth+1); }
            return tt.mk_tuple(&kids[0], m);
        }
        case TyKind.TY_FN:
        {
            if (n.arg_count == 2)
            {
                int l = subst(tt, n.args[0], j, s, depth+1);
                int r = subst(tt, n.args[1], j, s, depth+1);
                return mu_arrow(tt, l, r);
            }
            return ty;
        }
        case TyKind.TY_ARRAY:
            if (n.arg_count >= 1) { return tt.mk_array(subst(tt, n.args[0], j, s, depth+1), 1); }
            return ty;
        case TyKind.TY_OPTION:
            // `*T` / `&T` translate to an option: the recursion of every
            // pointer-linked structure lives under it, so it must be substituted
            if (n.arg_count >= 1) { return tt.mk_option(subst(tt, n.args[0], j, s, depth+1)); }
            return ty;
        default: return ty;
    }
}


// One-step unfold: μα.t → t[μα.t/0]
fn int MuState.unfold_once(MuState* ms, int mu_idx)
{
    if (mu_idx < 0) { return mu_idx; }
    int root = ms.tt.find(mu_idx);
    TyNode* n = &ms.tt.nodes[root];
    if (n.kind != TyKind.TY_MU || n.arg_count < 1) { return mu_idx; }
    int body = n.args[0];
    int r = subst(ms.tt, body, 0, mu_idx, 0);
    ms.n_unfold_left = ms.n_unfold_left + 1;
    return r;
}


// ── Coinductive subtyping with μ ────────────────────────────────────────
// Brandt–Henglein style: the pair (a, b) is ASSUMED while its unfolding is
// examined (the assumption is never popped inside the subtree — that is
// Park's principle), μ is unfolded on whichever side shows one, and the
// type constructors are compared structurally:
//     union on the left   : every summand ≤ b
//     union on the right  : a ≤ some summand      (sound; complete for the
//                           tagged sums this module builds)
//     tuple/tuple, option/option, array/array : componentwise
//     arrow/arrow         : contravariant domain, covariant codomain
//     nominal/nominal     : same name (variant tags, opaque nominals)
//     prim/prim           : same tag
//     var/var             : same index (only reachable under open binders)
// Anything without a μ inside on either side is handed to the FCB
// set-theoretic decision procedure (theory_subtype_full), which is exact
// for finite types.
fn bool has_mu(TypeTable* tt, int ty, int depth)
{
    if (ty < 0 || depth > MU_MAX_DEPTH) { return false; }
    int root = tt.find(ty);
    TyNode* n = &tt.nodes[root];
    // nominal atoms too: the set-theoretic layer compares them by declaration,
    // so they must be handled by the structural algebra
    if (n.kind == TyKind.TY_MU || n.kind == TyKind.TY_MUVAR || n.kind == TyKind.TY_NAMED) { return true; }
    for (usz i = 0; i < n.arg_count; i++) { if (has_mu(tt, n.args[i], depth + 1)) { return true; } }
    return false;
}


fn bool mu_subtype(MuState* ms, int a, int b, int depth)
{
    ms.n_subtype_calls = ms.n_subtype_calls + 1;
    if (ms.budget <= 0) { return true; }   // fail-open: untyped Pride
    if (depth > MU_MAX_DEPTH) { return true; }
    TypeTable* tt = ms.tt;
    if (a == b) { return true; }
    if (a == tt.t_never || b == tt.t_top) { return true; }
    if (a == tt.t_top || b == tt.t_never) { return false; }
    int ra = tt.find(a);
    int rb = tt.find(b);
    TyNode* na = &tt.nodes[ra];
    TyNode* nb = &tt.nodes[rb];
    if (na.kind == TyKind.TY_NEVER) { return true; }
    if (nb.kind == TyKind.TY_TOP) { return true; }
    // Coinduction: if we are already assuming a ≤ b, answer yes.
    if (memo_seen(ms, a, b)) { return true; }
    if (na.kind == TyKind.TY_MU)
    {
        int ua = ms.unfold_once(a);
        ms.budget = ms.budget - 1;
        return mu_subtype(ms, ua, b, depth + 1);
    }
    if (nb.kind == TyKind.TY_MU)
    {
        int ub = ms.unfold_once(b);
        ms.n_unfold_right = ms.n_unfold_right + 1;
        ms.budget = ms.budget - 1;
        return mu_subtype(ms, a, ub, depth + 1);
    }
    if (na.kind == TyKind.TY_UNION)
    {
        for (usz i = 0; i < na.arg_count; i++) { if (na.args[i] >= 0 && !mu_subtype(ms, na.args[i], b, depth + 1)) { return false; } }
        return true;
    }
    if (nb.kind == TyKind.TY_UNION)
    {
        for (usz i = 0; i < nb.arg_count; i++) { if (nb.args[i] >= 0 && mu_subtype(ms, a, nb.args[i], depth + 1)) { return true; } }
        return false;
    }
    if (na.kind == TyKind.TY_NAMED && nb.kind == TyKind.TY_NAMED) { return na.name_id == nb.name_id; }
    if (theory_subtype_tt::tt_is_prim_node(na) && theory_subtype_tt::tt_is_prim_node(nb))
    {
        // Same primitive = same interned node (caught by a == b above), so two
        // distinct primitive nodes differ in kind, width, or signedness. The
        // TypeStore original compared a width-free prim tag and called two
        // different int widths equal; the TypeTable atoms are width-exact.
        return na.kind == nb.kind && na.bits == nb.bits && na.is_signed == nb.is_signed;
    }
    if (!has_mu(tt, a, 0) && !has_mu(tt, b, 0)) { return theory_subtype_tt::tt_semantic_subtype(tt, a, b); }
    if (na.kind != nb.kind) { return false; }
    switch (na.kind)
    {
        case TyKind.TY_MUVAR:   return (int)na.length == (int)nb.length;
        case TyKind.TY_TUPLE:
        case TyKind.TY_OPTION:
        case TyKind.TY_ARRAY:
        case TyKind.TY_INTERSECT:
            if (na.arg_count != nb.arg_count) { return false; }
            for (usz i = 0; i < na.arg_count; i++) { if (!mu_subtype(ms, na.args[i], nb.args[i], depth + 1)) { return false; } }
            return true;
        case TyKind.TY_FN:
            if (na.arg_count != nb.arg_count || na.arg_count < 2) { return false; }
            if (!mu_subtype(ms, nb.args[0], na.args[0], depth + 1)) { return false; }
            for (usz i = 1; i < na.arg_count; i++) { if (!mu_subtype(ms, na.args[i], nb.args[i], depth + 1)) { return false; } }
            return true;
        case TyKind.TY_NEGATION:
            if (na.arg_count < 1 || nb.arg_count < 1) { return false; }
            return mu_subtype(ms, nb.args[0], na.args[0], depth + 1);
        default:
            return false;
    }
}


// ═══════════════════════════════════════════════════════════════════════
// From Pride's nominal declarations to μ-types
// ───────────────────────────────────────────────────────────────────────
// Every recursive type declaration (struct / union / enum / newtype, found
// by a bounded cycle search over resolved type names) is translated to a
// closed μ-type in the TypeTable:
//
//     struct S { f1 : T1; …; fn : Tn }   ⟼  μS. (⟦T1⟧ × … × ⟦Tn⟧)
//     enum   E | V1(P…) | V2 …           ⟼  μE. (V1 × ⟦P⟧…) ∨ (V2 …) ∨ …
//     newtype N = T                       ⟼  μN. ⟦T⟧
//     *T, &T                              ⟼  ⟦T⟧ ?          (nullable: the
//                                             option gives the base case)
//     [T; n], [T]                         ⟼  [⟦T⟧]
//     (T1, …)                             ⟼  ⟦T1⟧ × …
//     fn(A…) -> R                         ⟼  ⟦A⟧… → ⟦R⟧
//     a name already on the binder stack  ⟼  the de Bruijn variable
//     a non-recursive nominal             ⟼  its translation, inlined
//     everything else                     ⟼  theory_subtype_full.translate_type
//
// Variant tags are kept as nominal atoms (the variant's name), so two enums
// are equal only when shapes AND constructor names agree.
//
// What is then decided, per recursive type
//   • contractivity of the body (an alias cycle is the only way to fail it —
//     theory_stratified rejects those; here they are counted)
//   • INHABITATION in the inductive (least fixpoint) reading: μX.B has a
//     finite value iff B[X := ∅] is non-empty. `enum S | Next(i64, S)` has
//     none: every constructor embeds another S. W4250.
//   • STRUCTURAL EQUALITY / SUBTYPING between distinct recursive nominal
//     types by the coinductive algorithm (mu_subtype both ways): two enums
//     with the same constructors and payload shapes are one type with two
//     names (N4251, --lint); a one-way inclusion is counted.
// ═══════════════════════════════════════════════════════════════════════

const usz MU_MAX_DECLS = 1024;
const int MU_MAX_STACK = 32;

struct MuDecl
{
    Node* decl;
    int   ty;          // closed μ-type index, -1 until translated
    bool  recursive;
    bool  contractive;
    bool  inhabited;
}

fn bool mu_is_type_decl(Node* d)
{
    if (d == null) { return false; }
    return d.kind == Nk.N_DECL_STRUCT || d.kind == Nk.N_DECL_UNION || d.kind == Nk.N_DECL_ENUM || d.kind == Nk.N_DECL_NEWTYPE;
}

fn Node* mu_target(Node* ty)
{
    if (ty == null) { return null; }
    Node* r = null;
    if (ty.kind == Nk.N_TY_NAME || ty.kind == Nk.N_TY_PATH) { r = ty.resolved; }
    else if (ty.kind == Nk.N_TY_GENERIC)
    {
        Node* head = ty.child_count > 0 ? ty.children[0] : null;
        r = head != null && head.resolved != null ? head.resolved : ty.resolved;
    }
    // aliases are transparent
    int guard = 0;
    while (r != null && r.kind == Nk.N_DECL_TYPE && guard < 16)
    {
        guard = guard + 1;
        r = mu_target(r.type_ann);
    }
    return r;
}

// does the body of `d` reach `root` again (through any constructor)?
fn bool reaches(Node* d, Node* root, Node** stack, int sp, int depth)
{
    if (d == null || depth > 64 || sp >= MU_MAX_STACK) { return false; }
    for (int i = 0; i < sp; i++) { if (stack[i] == d) { return false; } }
    stack[sp] = d;
    for (usz i = 0; i < d.child_count; i++)
    {
        Node* c = d.children[i];
        if (c == null) { continue; }
        if (c.kind == Nk.N_DECL_FIELD && c.type_ann != null) { if (reaches_ty(c.type_ann, root, stack, sp + 1, depth + 1)) { return true; } }
        else if (c.kind == Nk.N_DECL_VARIANT)
        {
            for (usz j = 0; j < c.child_count; j++) { if (c.children[j] != null && pfront_core::is_type(c.children[j].kind) && reaches_ty(c.children[j], root, stack, sp + 1, depth + 1)) { return true; } }
        }
    }
    if (d.kind == Nk.N_DECL_NEWTYPE && d.type_ann != null) { if (reaches_ty(d.type_ann, root, stack, sp + 1, depth + 1)) { return true; } }
    return false;
}

fn bool reaches_ty(Node* ty, Node* root, Node** stack, int sp, int depth)
{
    if (ty == null || depth > 64) { return false; }
    Node* t = mu_target(ty);
    if (t != null)
    {
        if (t == root) { return true; }
        if (mu_is_type_decl(t) && reaches(t, root, stack, sp, depth + 1)) { return true; }
    }
    for (usz i = 0; i < ty.child_count; i++) { if (reaches_ty(ty.children[i], root, stack, sp, depth + 1)) { return true; } }
    return false;
}

// translate a type expression; `stack` holds the decls whose μ-binders are open
fn int MuState.tr(MuState* ms, Node* ty, Node** stack, int sp, int depth)
{
    TypeTable* tt = ms.tt;
    if (ty == null || depth > MU_MAX_DEPTH) { return tt.t_top; }
    switch (ty.kind)
    {
        case Nk.N_TY_PTR:
        case Nk.N_TY_REF:
        {
            int inner = ty.child_count > 0 ? ms.tr(ty.children[0], stack, sp, depth + 1) : tt.t_top;
            return tt.mk_option(inner);
        }
        case Nk.N_TY_ARRAY:
        case Nk.N_TY_SLICE:
            // Positive-length sequence: see the length note below.
            return tt.mk_array(ty.child_count > 0 ? ms.tr(ty.children[0], stack, sp, depth + 1) : tt.t_top, 1);
        case Nk.N_TY_TUPLE:
        {
            int[32] kids;
            usz n = 0;
            for (usz i = 0; i < ty.child_count && n < 32; i++)
            {
                kids[n] = ms.tr(ty.children[i], stack, sp, depth + 1);
                n = n + 1;
            }
            if (n == 0) { return tt.t_unit; }
            if (n == 1) { return kids[0]; }
            return tt.mk_tuple(&kids[0], n);
        }
        case Nk.N_TY_FN:
        {
            usz last = ty.child_count > 0 ? ty.child_count - 1 : 0;
            int[16] params;
            usz seen = 0;
            for (usz i = 0; i < last && seen < 16; i++)
            {
                if (ty.children[i] == null || ty.children[i].kind == Nk.N_TY_EFFECT_ROW) { continue; }
                params[seen] = ms.tr(ty.children[i], stack, sp, depth + 1);
                seen = seen + 1;
            }
            int ret = ty.child_count > 0 ? ms.tr(ty.children[last], stack, sp, depth + 1) : tt.t_top;
            if (seen == 0) { return mu_arrow(tt, tt.t_top, ret); }
            return tt.mk_fn(&params[0], seen, ret);
        }
        case Nk.N_TY_NAME:
        case Nk.N_TY_PATH:
        case Nk.N_TY_GENERIC:
        {
            Node* t = mu_target(ty);
            if (t != null && mu_is_type_decl(t))
            {
                for (int i = sp - 1; i >= 0; i = i - 1)
                {
                    if (stack[i] == t) { return tt.mk_muv(sp - 1 - i); }
                }
                return ms.tr_decl(t, stack, sp, depth + 1);
            }
            if (t != null && t.kind == Nk.N_DECL_TYPEPARAM) { return tt.t_top; }
            return mu_translate_type(tt, ty, depth + 1);
        }
        default:
            return mu_translate_type(tt, ty, depth + 1);
    }
}


// body of a declaration under a fresh μ-binder for it
fn int MuState.tr_decl(MuState* ms, Node* d, Node** stack, int sp, int depth)
{
    TypeTable* tt = ms.tt;
    if (sp >= MU_MAX_STACK || depth > MU_MAX_DEPTH) { return tt.t_top; }
    stack[sp] = d;
    int nsp = sp + 1;
    int body = tt.t_top;
    if (d.kind == Nk.N_DECL_ENUM)
    {
        body = tt.t_never;
        for (usz i = 0; i < d.child_count; i++)
        {
            Node* v = d.children[i];
            if (v == null || v.kind != Nk.N_DECL_VARIANT) { continue; }
            // Variant tags stay nominal atoms keyed by the variant's
            // declaration, so two enums are equal only when shapes AND
            // constructor names agree.
            int vt = tt.mk_named(v, v.name_id);
            for (usz j = 0; j < v.child_count; j++)
            {
                Node* pay = v.children[j];
                if (pay == null) { continue; }
                int pt = -1;
                if (pfront_core::is_type(pay.kind)) { pt = ms.tr(pay, stack, nsp, depth + 1); }
                else if (pay.kind == Nk.N_DECL_FIELD && pay.type_ann != null) { pt = ms.tr(pay.type_ann, stack, nsp, depth + 1); }
                if (pt >= 0) { vt = mu_tuple2(tt, vt, pt); }
            }
            body = mu_union2(tt, body, vt);
        }
    }
    else if (d.kind == Nk.N_DECL_NEWTYPE)
    {
        body = d.type_ann != null ? ms.tr(d.type_ann, stack, nsp, depth + 1) : tt.t_top;
    }
    else
    {
        // struct / union: product of the fields (a union is a sum, but for
        // inhabitation and shape comparison the field list is what matters;
        // we take the union of its fields' types)
        bool is_union = d.kind == Nk.N_DECL_UNION;
        body = is_union ? tt.t_never : tt.t_unit;
        usz seen = 0;
        for (usz i = 0; i < d.child_count; i++)
        {
            Node* f = d.children[i];
            if (f == null || f.kind != Nk.N_DECL_FIELD || f.type_ann == null) { continue; }
            int ft = ms.tr(f.type_ann, stack, nsp, depth + 1);
            if (is_union) { body = mu_union2(tt, body, ft); }
            else { body = seen == 0 ? ft : mu_tuple2(tt, body, ft); }
            seen = seen + 1;
        }
    }
    // only wrap in μ when the body actually uses the binder
    if (uses_var(tt, body, 0, 0)) { return tt.mk_mu(body, 0); }
    return body;
}


fn bool uses_var(TypeTable* tt, int ty, int idx, int depth)
{
    if (ty < 0 || depth > MU_MAX_DEPTH) { return false; }
    int root = tt.find(ty);
    TyNode* n = &tt.nodes[root];
    if (n.kind == TyKind.TY_MUVAR) { return (int)n.length == idx; }
    int inner = n.kind == TyKind.TY_MU ? idx + 1 : idx;
    for (usz i = 0; i < n.arg_count; i++) { if (uses_var(tt, n.args[i], inner, depth + 1)) { return true; } }
    return false;
}


// ── Inhabitation: least fixpoint reading ────────────────────────────────
// μX.B is inhabited by a finite value iff B[X := ∅] is non-empty (one
// unfolding with the empty type for the recursive occurrences: some
// constructor must bottom out). Nested μ's inside B are handled by the
// same substitution (their own variables are shifted by subst).
// a function value can always be written down (a closure), whatever its
// domain says: for the inhabitation question arrows are just "some value"
fn int erase_arrows(TypeTable* tt, int ty, int depth)
{
    if (ty < 0 || depth > MU_MAX_DEPTH) { return ty; }
    int root = tt.find(ty);
    TyNode* n = &tt.nodes[root];
    switch (n.kind)
    {
        case TyKind.TY_FN: return tt.t_unit;
        case TyKind.TY_TUPLE:
        case TyKind.TY_UNION:
        case TyKind.TY_INTERSECT:
        {
            if (n.arg_count < 2 || n.arg_count > 32) { return ty; }
            int[32] kids;
            for (usz i = 0; i < n.arg_count; i++) { kids[i] = erase_arrows(tt, n.args[i], depth + 1); }
            if (n.kind == TyKind.TY_TUPLE) { return tt.mk_tuple(&kids[0], n.arg_count); }
            if (n.kind == TyKind.TY_UNION) { return tt.mk_union(&kids[0], n.arg_count); }
            return tt.mk_intersect(&kids[0], n.arg_count);
        }
        case TyKind.TY_OPTION:
            if (n.arg_count >= 1) { return tt.mk_option(erase_arrows(tt, n.args[0], depth + 1)); }
            return ty;
        case TyKind.TY_ARRAY:
            if (n.arg_count >= 1) { return tt.mk_array(erase_arrows(tt, n.args[0], depth + 1), 1); }
            return ty;
        case TyKind.TY_MU:
            if (n.arg_count >= 1) { return tt.mk_mu(erase_arrows(tt, n.args[0], depth + 1), 0); }
            return ty;
        case TyKind.TY_NEGATION:
            if (n.arg_count >= 1) { return tt.mk_negation(erase_arrows(tt, n.args[0], depth + 1)); }
            return ty;
        default: return ty;
    }
}


fn bool MuState.inhabited(MuState* ms, int mu_ty)
{
    TypeTable* tt = ms.tt;
    int root = tt.find(mu_ty);
    TyNode* n = &tt.nodes[root];
    if (n.kind != TyKind.TY_MU || n.arg_count < 1) { return true; }
    int base = subst(tt, erase_arrows(tt, n.args[0], 0), 0, tt.t_never, 0);
    // The TypeStore original normalised base to DNF first (st_dnf); the
    // TypeTable-backed emptiness decision walks unions/intersections directly.
    return !theory_subtype_tt::tt_is_empty(tt, base);
}


// ── Driver over the AST ─────────────────────────────────────────────────
fn void MuState.collect(MuState* ms, Node* n, int depth)
{
    if (n == null || depth > 200) { return; }
    if (mu_is_type_decl(n) && ms.n_decls < MU_MAX_DECLS)
    {
        MuDecl* md = &ms.mdecls[ms.n_decls];
        ms.n_decls = ms.n_decls + 1;
        md.decl = n; md.ty = -1; md.recursive = false; md.contractive = true; md.inhabited = true;
    }
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* c = n.children[i];
        if (c == null || pfront_core::is_type(c.kind) || pfront_core::is_pattern(c.kind)) { continue; }
        ms.collect(c, depth + 1);
    }
}

fn char* MuState.name(MuState* ms, uint id)
{
    if (ms.interner == null || id == 0) { return "_"; }
    char* s = ms.interner.text(id);
    return s == null ? "_" : s;
}

fn void MuState.scan_ast(MuState* ms, Node* root, int depth)
{
    (void)depth;
    if (root == null || ms.tt == null) { return; }
    ms.collect(root, 0);
    Node*[MU_MAX_STACK] stack;
    // 1. which declarations are recursive?
    for (usz i = 0; i < ms.n_decls; i++)
    {
        MuDecl* md = &ms.mdecls[i];
        md.recursive = reaches(md.decl, md.decl, &stack[0], 0, 0);
        if (!md.recursive) { continue; }
        ms.n_mu = ms.n_mu + 1;
        md.ty = ms.tr_decl(md.decl, &stack[0], 0, 0);
        TyNode* tn = &ms.tt.nodes[ms.tt.find(md.ty)];
        if (tn.kind == TyKind.TY_MU)
        {
            md.contractive = ms.check_contractive(tn.args[0]);
            md.inhabited = ms.inhabited(md.ty);
        }
        else
        {
            // recursion only through a path the translation dropped (e.g. a
            // type parameter): nothing to unfold
            ms.n_contractive = ms.n_contractive + 1;
        }
        if (!md.inhabited)
        {
            ms.n_uninhabited = ms.n_uninhabited + 1;
            // structs/unions/newtypes embedding themselves by value are already
            // E3020 (infinite size) in the resolver; the enum case is the gap
            if (ms.diags != null && md.decl.kind == Nk.N_DECL_ENUM)
            {
                char* m = (char*)ms.arena.alloc(512, 1);
                snprintf(m, 512, "recursive %s `%s` has no finite value: every constructor embeds another `%s` by value, so nothing can ever be built (add a base case or an indirection)",
                         md.decl.kind == Nk.N_DECL_ENUM ? "enum" : (md.decl.kind == Nk.N_DECL_NEWTYPE ? "newtype" : "struct"),
                         ms.name(md.decl.name_id), ms.name(md.decl.name_id));
                ms.diags.warn(pfront_core::Phase.PH_RESOLVE, 4250, md.decl.line, md.decl.col, m, ms.file);
                ms.n_w4250 = ms.n_w4250 + 1;
            }
        }
    }
    // 2. pairwise shape comparison of recursive types of the same kind
    usz compared = 0;
    for (usz i = 0; i < ms.n_decls && compared < 4096; i++)
    {
        MuDecl* a = &ms.mdecls[i];
        if (!a.recursive || a.ty < 0 || !a.contractive) { continue; }
        for (usz j = i + 1; j < ms.n_decls && compared < 4096; j++)
        {
            MuDecl* b = &ms.mdecls[j];
            if (!b.recursive || b.ty < 0 || !b.contractive || b.decl.kind != a.decl.kind) { continue; }
            compared = compared + 1;
            memo_clear(ms);
            bool ab = mu_subtype(ms, a.ty, b.ty, 0);
            memo_clear(ms);
            bool ba = mu_subtype(ms, b.ty, a.ty, 0);
            if (ab && ba)
            {
                ms.n_equal_pairs = ms.n_equal_pairs + 1;
                if (ms.diags != null && ms.diags.advisories)
                {
                    char* m = (char*)ms.arena.alloc(512, 1);
                    snprintf(m, 512, "`%s` is structurally identical to `%s` (same constructors, same payload shapes, same recursion): one definition with two names — they can share a layout",
                             ms.name(b.decl.name_id), ms.name(a.decl.name_id));
                    ms.diags.note(pfront_core::Phase.PH_RESOLVE, 4251, b.decl.line, b.decl.col, m, ms.file);
                    ms.n_n4251 = ms.n_n4251 + 1;
                }
            }
            else if (ab || ba) { ms.n_subtype_pairs = ms.n_subtype_pairs + 1; }
        }
    }
    ms.n_compared = compared;
}

fn void MuState.report(MuState* ms)
{
    printf("  mu-types         : %d type decls, %d recursive → μ-types: %d contractive, %d non-contractive, %d uninhabited; %d pairs compared: %d structurally equal, %d one-way subtypes\n",
           (int)ms.n_decls, (int)ms.n_mu, (int)ms.n_contractive, (int)ms.n_non_contractive, (int)ms.n_uninhabited,
           (int)ms.n_compared, (int)ms.n_equal_pairs, (int)ms.n_subtype_pairs);
    printf("  mu-unfold        : L=%d R=%d unfold steps, %d subtype calls, %d memo hits\n",
           (int)ms.n_unfold_left, (int)ms.n_unfold_right,
           (int)ms.n_subtype_calls, (int)ms.n_memo_hit);
}

fn void MuState.destroy(MuState* ms)
{
    if (ms.memo != null) { free((void*)ms.memo); ms.memo = null; }
    if (ms.mdecls != null) { free((void*)ms.mdecls); ms.mdecls = null; }
    ms.tt = null; ms.arena = null;
}
