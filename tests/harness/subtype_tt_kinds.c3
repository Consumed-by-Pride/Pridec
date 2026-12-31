// Stage-2 differential for the TypeTable subtype plan: the decision procedure
// in theory_subtype_tt.c3 over the kinds added in this stage — optionals
// (TY_OPTION), structural record atoms (TY_RECORD), and recursive types
// (TY_MU) — checked against the two oracles the stage-1 gate uses.
//
//   oracle 1  the set-theoretic engine (theory_subtype_engine) reached through
//              the bridge (pfront_subtypebridge), which translates the new
//              kinds into TypeStore nodes;
//   oracle 2  the flat relation (TypeTable.subtype), extended with the
//              option and record cases.
//
// For every ordered pair (A, B) of a pool of set expressions over the new
// atoms plus the primitives, the three verdicts are compared:
//   * tt decided and the engine decided  -> they must agree;
//   * tt decided and the flat relation decided -> they must agree;
//   * tt unknown -> no requirement (unknown is never a wrong yes or no).
// The gate fails on any disagreement. μ is an opaque atom in both the engine
// and the procedure, so μ pairs exercise the unknown path, not the oracles.
//
// The pool is built directly on the TypeTable: the parser has no surface
// syntax for options or recursive types, so a .pie fixture cannot express
// them (this is the same reason the record fields are (label, type) pairs
// built with mk_record rather than parsed struct rows).
module subtype_tt_kinds_test;

import pfront_core;
import pfront_types;
import pfront_subtypebridge;
import theory_subtype_tt;
import theory_subtype_engine;
import theory_subtype_full;
import theory_setops;
import theory_mu;

alias TypeStore = theory_setops::TypeStore;
alias St = theory_setops::StKind;
alias PrimTag = theory_setops::PrimTag;




extern fn int printf(char* fmt, ...);

fn void check(bool ok, char* what, int* passed, int* failed)
{
    if (ok) { *passed = *passed + 1; }
    else
    {
        printf("FAIL subtype-tt-kinds: %s\n", what);
        *failed = *failed + 1;
    }
}

fn char* render(pfront_types::TypeTable* tt, int id, char* buf)
{
    usz pos = 0;
    tt.write(id, buf, 64, &pos, 0);
    return buf;
}

const usz POOL_CAP  = 512;
const usz STRIDE    = 11;


// ── legacy μ-oracle state (the pre-TypeTable algebra over TypeStore) ─────
struct HmuState
{
    TypeStore* ts;
    int* memo;
    usz  memo_count;
    int  budget;
    usz  n_memo_hit;
}

fn void hmu_memo_clear(HmuState* hs)
{
    hs.memo_count = 0;
    hs.budget = 64;   // the old MU_MAX_UNFOLD
}

fn bool hmu_memo_seen(HmuState* hs, int l, int r)
{
    for (usz i = 0; i < hs.memo_count; i++)
    {
        if (hs.memo[i * 2] == l && hs.memo[i * 2 + 1] == r) { hs.n_memo_hit++; return true; }
    }
    if (hs.memo_count < 4096)
    {
        hs.memo[hs.memo_count * 2] = l;
        hs.memo[hs.memo_count * 2 + 1] = r;
        hs.memo_count++;
    }
    return false;
}

// One-step unfold: μα.t → t[μα.t/0]
fn int hmu_unfold_once(HmuState* hs, int mu_idx)
{
    if (mu_idx < 0) { return mu_idx; }
    theory_setops::StNode* n = &hs.ts.nodes[mu_idx];
    if (n.kind != St.ST_MU || n.child_count < 1) { return mu_idx; }
    int body = n.children[0];
    int r = hmu_subst(hs.ts, body, 0, mu_idx, 0);
    return r;
}
fn bool hmu_contractive_walk(TypeStore* ts, int ty, int depth, bool under_ctor, int bind_idx)
{
    if (ty < 0 || depth > theory_mu::MU_MAX_DEPTH) { return true; }
    theory_setops::StNode* n = &ts.nodes[ty];
    bool is_ctor = (n.kind == St.ST_PRIM || n.kind == St.ST_NOMINAL
                    || n.kind == St.ST_TUPLE || n.kind == St.ST_ARROW
                    || n.kind == St.ST_ARRAY || n.kind == St.ST_RECORD);
    bool now_under = under_ctor || is_ctor;
    switch (n.kind)
    {
        case St.ST_BOTTOM:
        case St.ST_TOP:    return true;
        case St.ST_VAR:
            // If this var is the bound one, we must be under a constructor.
            if (n.mu_var == bind_idx) { return now_under; }
            return true;
        case St.ST_PRIM:
        case St.ST_NOMINAL: return true;
        case St.ST_NEG:
            if (n.child_count >= 1) { return hmu_contractive_walk(ts, n.children[0], depth+1, now_under, bind_idx); }
            return true;
        case St.ST_MU:
            // Nested μ: its body binds a new variable (index 0 shifts to 1).
            // Its body is under its own binder but our question is about
            // the OUTER binder (bind_idx+1 under the nested μ).
            if (n.child_count >= 1)
            {
                return hmu_contractive_walk(ts, n.children[0], depth+1, now_under, bind_idx + 1);
            }
            return true;
        case St.ST_RECORD:
        case St.ST_OPTION:
            if (n.child_count >= 1) { return hmu_contractive_walk(ts, n.children[0], depth+1, true, bind_idx); }
            return true;
        default: break;
    }
    // UNION / INTER / TUPLE / ARROW / ARRAY: check children under current context
    // (TUPLE/ARROW/ARRAY are themselves ctors, so children are now_under).
    for (usz i = 0; i < n.child_count; i++)
    {
        bool ctor_here = is_ctor || now_under;
        // For UNION/INTER the children are NOT under a ctor (the connective
        // isn't a type former — it's a propositional connective).
        bool child_under = ctor_here;
        if (n.kind == St.ST_UNION || n.kind == St.ST_INTER || n.kind == St.ST_NEG)
        {
            child_under = now_under;
        }
        if (n.kind == St.ST_TUPLE || n.kind == St.ST_ARROW || n.kind == St.ST_ARRAY
            || n.kind == St.ST_RECORD) { child_under = true; }
        if (!hmu_contractive_walk(ts, n.children[i], depth+1, child_under, bind_idx)) { return false; }
    }
    return true;
}
fn int hmu_shift(TypeStore* ts, int ty, int cutoff, int d, int depth)
{
    if (ty < 0 || depth > theory_mu::MU_MAX_DEPTH) { return ty; }
    theory_setops::StNode* n = &ts.nodes[ty];
    switch (n.kind)
    {
        case St.ST_VAR:
        {
            int idx = n.mu_var;
            if (idx >= cutoff) { return ts.mk_var(idx + d); }
            return ty;
        }
        case St.ST_BOTTOM:
        case St.ST_TOP:
        case St.ST_PRIM:
        case St.ST_NOMINAL: return ty;
        case St.ST_NEG:
            if (n.child_count >= 1)
            {
                int inner = hmu_shift(ts, n.children[0], cutoff, d, depth+1);
                return ts.neg(inner);
            }
            return ty;
        case St.ST_MU:
            // body is under a new binder: variables below cutoff stay the
            // same; the bound var is cutoff+1 inside.
            if (n.child_count >= 1)
            {
                int body = hmu_shift(ts, n.children[0], cutoff + 1, d, depth+1);
                return ts.mk_mu(body);
            }
            return ty;
        default: break;
    }
    // Compound: shift children then rebuild smartly
    if (n.kind == St.ST_UNION && n.child_count >= 2)
    {
        int l = hmu_shift(ts, n.children[0], cutoff, d, depth+1);
        int r = hmu_shift(ts, n.children[1], cutoff, d, depth+1);
        return ts.my_union(l, r);
    }
    if (n.kind == St.ST_INTER && n.child_count >= 2)
    {
        int l = hmu_shift(ts, n.children[0], cutoff, d, depth+1);
        int r = hmu_shift(ts, n.children[1], cutoff, d, depth+1);
        return ts.my_inter(l, r);
    }
    if (n.kind == St.ST_TUPLE && n.child_count >= 2)
    {
        int l = hmu_shift(ts, n.children[0], cutoff, d, depth+1);
        int r = hmu_shift(ts, n.children[1], cutoff, d, depth+1);
        return ts.mk_binary(St.ST_TUPLE, l, r);
    }
    if (n.kind == St.ST_ARROW && n.child_count >= 2)
    {
        int l = hmu_shift(ts, n.children[0], cutoff, d, depth+1);
        int r = hmu_shift(ts, n.children[1], cutoff, d, depth+1);
        return ts.mk_arrow(l, r);
    }
    if (n.kind == St.ST_ARRAY && n.child_count >= 1)
    {
        int e = hmu_shift(ts, n.children[0], cutoff, d, depth+1);
        return ts.mk_array(e);
    }
    if (n.kind == St.ST_OPTION && n.child_count >= 1)
    {
        int e = hmu_shift(ts, n.children[0], cutoff, d, depth+1);
        return ts.mk_option(e);
    }
    if (n.kind == St.ST_RECORD && n.child_count >= 1)
    {
        int e = hmu_shift(ts, n.children[0], cutoff, d, depth+1);
        return ts.mk_unary(St.ST_RECORD, e);
    }
    return ty;
}
fn int hmu_subst(TypeStore* ts, int ty, int j, int s, int depth)
{
    if (ty < 0 || depth > theory_mu::MU_MAX_DEPTH) { return ty; }
    theory_setops::StNode* n = &ts.nodes[ty];
    switch (n.kind)
    {
        case St.ST_VAR:
            if (n.mu_var == j) { return s; }
            if (n.mu_var > j) { return ts.mk_var(n.mu_var - 1); }
            return ty;
        case St.ST_BOTTOM:
        case St.ST_TOP:
        case St.ST_PRIM:
        case St.ST_NOMINAL: return ty;
        case St.ST_NEG:
            if (n.child_count >= 1)
            {
                int inner = hmu_subst(ts, n.children[0], j, s, depth+1);
                return ts.neg(inner);
            }
            return ty;
        case St.ST_MU:
            if (n.child_count >= 1)
            {
                // under a binder: shift s up by 1, substitute body with j+1
                int s_shifted = hmu_shift(ts, s, 0, 1, 0);
                int body = hmu_subst(ts, n.children[0], j + 1, s_shifted, depth+1);
                return ts.mk_mu(body);
            }
            return ty;
        default: break;
    }
    if (n.kind == St.ST_UNION && n.child_count >= 2)
    {
        int l = hmu_subst(ts, n.children[0], j, s, depth+1);
        int r = hmu_subst(ts, n.children[1], j, s, depth+1);
        return ts.my_union(l, r);
    }
    if (n.kind == St.ST_INTER && n.child_count >= 2)
    {
        int l = hmu_subst(ts, n.children[0], j, s, depth+1);
        int r = hmu_subst(ts, n.children[1], j, s, depth+1);
        return ts.my_inter(l, r);
    }
    if (n.kind == St.ST_TUPLE && n.child_count >= 2)
    {
        int l = hmu_subst(ts, n.children[0], j, s, depth+1);
        int r = hmu_subst(ts, n.children[1], j, s, depth+1);
        return ts.mk_binary(St.ST_TUPLE, l, r);
    }
    if (n.kind == St.ST_ARROW && n.child_count >= 2)
    {
        int l = hmu_subst(ts, n.children[0], j, s, depth+1);
        int r = hmu_subst(ts, n.children[1], j, s, depth+1);
        return ts.mk_arrow(l, r);
    }
    if (n.kind == St.ST_ARRAY && n.child_count >= 1)
    {
        int e = hmu_subst(ts, n.children[0], j, s, depth+1);
        return ts.mk_array(e);
    }
    if (n.kind == St.ST_OPTION && n.child_count >= 1)
    {
        // `*T` / `&T` translate to an option: the recursion of every
        // pointer-linked structure lives under it, so it must be substituted
        int e = hmu_subst(ts, n.children[0], j, s, depth+1);
        return ts.mk_option(e);
    }
    if (n.kind == St.ST_RECORD && n.child_count >= 1)
    {
        int e = hmu_subst(ts, n.children[0], j, s, depth+1);
        return ts.mk_unary(St.ST_RECORD, e);
    }
    return ty;
}
fn bool hmu_has_mu(TypeStore* ts, int ty, int depth)
{
    if (ty < 0 || depth > theory_mu::MU_MAX_DEPTH) { return false; }
    theory_setops::StNode* n = &ts.nodes[ty];
    // nominal atoms too: the set-theoretic layer compares them by node id,
    // not by name, so they must be handled here
    if (n.kind == St.ST_MU || n.kind == St.ST_VAR || n.kind == St.ST_NOMINAL) { return true; }
    for (usz i = 0; i < n.child_count; i++) { if (hmu_has_mu(ts, n.children[i], depth + 1)) { return true; } }
    return false;
}
fn bool hmu_mu_subtype(HmuState* hs, int a, int b, int depth)
{
    if (hs.budget <= 0) { return true; }   // fail-open: untyped Pride
    if (depth > theory_mu::MU_MAX_DEPTH) { return true; }
    TypeStore* ts = hs.ts;
    if (a == b) { return true; }
    if (a == ts.bot_idx || b == ts.top_idx) { return true; }
    if (a == ts.top_idx || b == ts.bot_idx) { return false; }
    theory_setops::StNode* na = &ts.nodes[a];
    theory_setops::StNode* nb = &ts.nodes[b];
    if (na.kind == St.ST_BOTTOM) { return true; }
    if (nb.kind == St.ST_TOP) { return true; }
    // Coinduction: if we are already assuming a ≤ b, answer yes.
    if (hmu_memo_seen(hs, a, b)) { return true; }
    if (na.kind == St.ST_MU)
    {
        int ua = hmu_unfold_once(hs, a);
        hs.budget = hs.budget - 1;
        return hmu_mu_subtype(hs, ua, b, depth + 1);
    }
    if (nb.kind == St.ST_MU)
    {
        int ub = hmu_unfold_once(hs, b);
        hs.budget = hs.budget - 1;
        return hmu_mu_subtype(hs, a, ub, depth + 1);
    }
    if (na.kind == St.ST_UNION)
    {
        for (usz i = 0; i < na.child_count; i++) { if (na.children[i] >= 0 && !hmu_mu_subtype(hs, na.children[i], b, depth + 1)) { return false; } }
        return true;
    }
    if (nb.kind == St.ST_UNION)
    {
        for (usz i = 0; i < nb.child_count; i++) { if (nb.children[i] >= 0 && hmu_mu_subtype(hs, a, nb.children[i], depth + 1)) { return true; } }
        return false;
    }
    if (na.kind == St.ST_NOMINAL && nb.kind == St.ST_NOMINAL) { return na.name_id == nb.name_id; }
    if (na.kind == St.ST_PRIM && nb.kind == St.ST_PRIM) { return na.prim == nb.prim; }
    if (!hmu_has_mu(ts, a, 0) && !hmu_has_mu(ts, b, 0)) { return theory_subtype_full::semantic_subtype(ts, a, b); }
    if (na.kind != nb.kind) { return false; }
    switch (na.kind)
    {
        case St.ST_PRIM:    return na.prim == nb.prim;
        case St.ST_NOMINAL: return na.name_id == nb.name_id;
        case St.ST_VAR:     return na.mu_var == nb.mu_var;
        case St.ST_TUPLE:
        case St.ST_OPTION:
        case St.ST_ARRAY:
        case St.ST_INTER:
            if (na.child_count != nb.child_count) { return false; }
            for (usz i = 0; i < na.child_count; i++) { if (!hmu_mu_subtype(hs, na.children[i], nb.children[i], depth + 1)) { return false; } }
            return true;
        case St.ST_ARROW:
            if (na.child_count < 2 || nb.child_count < 2) { return false; }
            return hmu_mu_subtype(hs, nb.children[0], na.children[0], depth + 1) && hmu_mu_subtype(hs, na.children[1], nb.children[1], depth + 1);
        case St.ST_NEG:
            if (na.child_count < 1 || nb.child_count < 1) { return false; }
            return hmu_mu_subtype(hs, nb.children[0], na.children[0], depth + 1);
        default:
            return false;
    }
}
fn bool hmu_uses_var(TypeStore* ts, int ty, int idx, int depth)
{
    if (ty < 0 || depth > theory_mu::MU_MAX_DEPTH) { return false; }
    theory_setops::StNode* n = &ts.nodes[ty];
    if (n.kind == St.ST_VAR) { return n.mu_var == idx; }
    int inner = n.kind == St.ST_MU ? idx + 1 : idx;
    for (usz i = 0; i < n.child_count; i++) { if (hmu_uses_var(ts, n.children[i], inner, depth + 1)) { return true; } }
    return false;
}
fn int hmu_erase_arrows(TypeStore* ts, int ty, int depth)
{
    if (ty < 0 || depth > theory_mu::MU_MAX_DEPTH) { return ty; }
    theory_setops::StNode* n = &ts.nodes[ty];
    switch (n.kind)
    {
        case St.ST_ARROW: return ts.mk_prim(theory_setops::PrimTag.PRIM_UNIT);
        case St.ST_TUPLE: case St.ST_UNION: case St.ST_INTER:
            if (n.child_count >= 2) { return ts.mk_binary(n.kind, hmu_erase_arrows(ts, n.children[0], depth + 1), hmu_erase_arrows(ts, n.children[1], depth + 1)); }
            return ty;
        case St.ST_OPTION: case St.ST_ARRAY: case St.ST_MU: case St.ST_NEG:
            if (n.child_count >= 1) { return ts.mk_unary(n.kind, hmu_erase_arrows(ts, n.children[0], depth + 1)); }
            return ty;
        default: return ty;
    }
}
// A decision matches only when both oracles answer the same; a mismatch is
// printed with both values before it is counted as a failure.
fn void mu_check2(bool legacy, bool live, char* what, int* passed, int* failed, int* mu_checked)
{
    *mu_checked = *mu_checked + 1;
    if (legacy != live)
    {
        printf("MU-ORACLE MISMATCH: %s legacy=%d live=%d\n", what, (int)legacy, (int)live);
    }
    check(legacy == live, what, passed, failed);
}

// Per-query state reset, mirroring the old memo_clear (MU_MAX_UNFOLD budget).
fn void mu_reset(HmuState* hs, theory_mu::MuState* ms)
{
    hs.memo_count = 0;
    hs.budget = 64;
    ms.memo_count = 0;
    ms.budget = 64;
}

fn int main()
{
    // TypeTable is ~10 MB (65536 nodes); it must not live on the stack.
    pfront_types::TypeTable* tt =
        (pfront_types::TypeTable*)malloc(pfront_types::TypeTable::size);
    tt.init();

    pfront_subtypebridge::SubtypeBridge b;
    b.init(tt);
    bool attached = b.attach();
    int passed = 0; int failed = 0;
    check(attached, "bridge attaches (store + engine)", &passed, &failed);
    if (!attached)
    {
        printf("subtype-tt-kinds: FAIL — bridge unavailable\n");
        return 1;
    }

    // ── atoms ────────────────────────────────────────────────────────────────
    int i64  = tt.mk_int(64, true);
    int u64  = tt.mk_int(64, false);
    int i32  = tt.mk_int(32, true);
    int bool_ = tt.mk_simple(pfront_types::TyKind.TY_BOOL);
    int chr  = tt.mk_simple(pfront_types::TyKind.TY_CHAR);
    int str_ = tt.mk_simple(pfront_types::TyKind.TY_STRING);
    int unit = tt.mk_simple(pfront_types::TyKind.TY_UNIT);
    int f64  = tt.mk_float(64);

    // ── options: `t?` carries the payload in args[0] ────────────────────────
    int o_i64   = tt.mk_option(i64);
    int o_u64   = tt.mk_option(u64);
    int o_bool  = tt.mk_option(bool_);
    int o_nest  = tt.mk_option(o_i64);      // a nested optional
    check(o_i64 == tt.mk_option(i64), "option hash-cons", &passed, &failed);
    check(o_i64 != o_u64, "distinct payloads are distinct options", &passed, &failed);

    // ── structural records: fields are (label, type) pairs ─────────────────
    int lab_a = 10; int lab_b = 11;
    int[2] la; la[0] = lab_a;
    int[2] lt; lt[0] = i64;
    int r_a  = tt.mk_record(&la[0], &lt[0], 1);

    int[2] la2; la2[0] = lab_a; la2[1] = lab_b;
    int[2] lt2; lt2[0] = i64;  lt2[1] = bool_;
    int r_ab = tt.mk_record(&la2[0], &lt2[0], 2);

    int[2] lt3; lt3[0] = u64;
    int r_au = tt.mk_record(&la[0], &lt3[0], 1);

    int[2] lb; lb[0] = lab_b;
    int[2] ltb; ltb[0] = bool_;
    int r_b  = tt.mk_record(&lb[0], &ltb[0], 1);

    // The same fields written in the other order hash-cons to one node.
    int[2] la3; la3[0] = lab_b; la3[1] = lab_a;
    int[2] lt4; lt4[0] = bool_; lt4[1] = i64;
    int r_ba = tt.mk_record(&la3[0], &lt4[0], 2);
    check(r_ba == r_ab, "record field order is canonical", &passed, &failed);

    // ── recursive types: μx.t carries the body in args[0] ───────────────────
    int mu_i64 = tt.mk_mu(i64, 1);
    int mu_bln = tt.mk_mu(bool_, 1);
    check(mu_i64 == tt.mk_mu(i64, 1), "mu hash-cons at the same bind depth", &passed, &failed);
    check(mu_i64 != tt.mk_mu(i64, 2), "mu bind depth distinguishes nodes", &passed, &failed);

    // ── the expression pool ─────────────────────────────────────────────────
    int[POOL_CAP] pool;
    usz pn = 0;
    int[17] atoms;
    atoms[0] = i64;  atoms[1] = u64;  atoms[2] = i32;  atoms[3] = bool_;
    atoms[4] = chr;  atoms[5] = str_; atoms[6] = unit; atoms[7] = f64;
    atoms[8] = o_i64; atoms[9] = o_u64; atoms[10] = o_bool; atoms[11] = o_nest;
    atoms[12] = r_a;  atoms[13] = r_ab; atoms[14] = r_au;  atoms[15] = r_b;
    atoms[16] = mu_i64;
    // μ_bool is held back from the pair pool: it would only add unknown pairs.

    for (usz i = 0; i < 17 && pn < POOL_CAP; i++)
    {
        pool[pn] = atoms[i]; pn = pn + 1;
        int neg = tt.mk_negation(atoms[i]);
        pool[pn] = neg; pn = pn + 1;
    }
    for (usz i = 0; i < 17 && pn < POOL_CAP; i++)
    {
        for (usz j = i + 1; j < 17 && pn + 1 < POOL_CAP; j++)
        {
            int[2] m; m[0] = atoms[i]; m[1] = atoms[j];
            pool[pn] = tt.mk_union(&m[0], 2); pn = pn + 1;
            pool[pn] = tt.mk_intersect(&m[0], 2); pn = pn + 1;
        }
    }
    check(pn == POOL_CAP || pn > 300, "pool built", &passed, &failed);

    // ── the differential ───────────────────────────────────────────────────
    usz pairs = 0;
    usz tt_decided = 0;
    usz tt_unknown = 0;
    usz engine_decided = 0;
    usz engine_skip = 0;
    usz flat_compared = 0;
    usz full_empty_compared = 0;
    usz full_empty_skip = 0;
    usz full_empty_gain = 0;
    usz full_pair_compared = 0;
    usz full_pair_skip = 0;
    usz full_pair_gain = 0;

    // ── the full-relation differential, single-type leg ───────────────────
    // theory_subtype_full::is_empty decides emptiness over TypeStore; the
    // TypeTable replacement (tt_is_empty) must not lose a proof: wherever the
    // full relation proves a type empty, the replacement must agree. A
    // replacement-only proof is a coverage gain (the procedure or the flat
    // relation proved something the full relation could not), logged and
    // counted, never a failure -- both sides only say TRUE on a proof.
    for (usz x = 0; x < pn; x++)
    {
        int ts_id = b.translate(pool[x], 0);
        if (ts_id < 0) { full_empty_skip = full_empty_skip + 1; continue; }
        full_empty_compared = full_empty_compared + 1;
        bool full_v = theory_subtype_full::is_empty(b.ts, ts_id, 0);
        bool tt_v = theory_subtype_tt::tt_is_empty(tt, pool[x]);
        if (full_v && !tt_v)
        {
            char[64] sx;
            printf("EMPTY-FULL MISMATCH [%d]=%s full=true tt=false\n",
                   x, render(tt, pool[x], &sx[0]));
            check(false, "replacement keeps every full-relation emptiness proof",
                  &passed, &failed);
        }
        if (!full_v && tt_v) { full_empty_gain = full_empty_gain + 1; }
    }

    for (usz x = 0; x < pn; x++)
    {
        for (usz y = 0; y < pn; y++)
        {
            usz k = x * pn + y;
            if (k % STRIDE != 0) { continue; }
            pairs = pairs + 1;
            int a = pool[x];
            int bb = pool[y];

            int tt_v = theory_subtype_tt::tt_subtype(tt, a, bb);
            if (tt_v == theory_subtype_engine::TRI_UNKNOWN)
            {
                tt_unknown = tt_unknown + 1;
            }
            else
            {
                tt_decided = tt_decided + 1;
                // Flat oracle: must agree wherever the procedure decides.
                bool flat_v = tt.subtype(a, bb, 0);
                int flat_i = flat_v ? theory_subtype_engine::TRI_TRUE
                                    : theory_subtype_engine::TRI_FALSE;
                flat_compared = flat_compared + 1;
                if (flat_i != tt_v)
                {
                    char[64] sa; char[64] sb;
                    printf("SUBTYPE-FLAT MISMATCH [%d]=%s [%d]=%s flat=%d tt=%d\n",
                           x, render(tt, a, &sa[0]), y, render(tt, bb, &sb[0]), flat_i, tt_v);
                    check(false, "flat relation agrees with the procedure", &passed, &failed);
                }
            }

            pfront_subtypebridge::BridgeResult res = b.ask(a, bb);
            if (res == pfront_subtypebridge::BridgeResult.BR_SKIP)
            {
                engine_skip = engine_skip + 1;
                continue;
            }
            int eng_v = (res == pfront_subtypebridge::BridgeResult.BR_YES)
                      ? theory_subtype_engine::TRI_TRUE
                      : (res == pfront_subtypebridge::BridgeResult.BR_NO)
                      ? theory_subtype_engine::TRI_FALSE
                      : theory_subtype_engine::TRI_UNKNOWN;
            if (eng_v != theory_subtype_engine::TRI_UNKNOWN) { engine_decided = engine_decided + 1; }
            if (tt_v != theory_subtype_engine::TRI_UNKNOWN && eng_v != theory_subtype_engine::TRI_UNKNOWN
                && tt_v != eng_v)
            {
                char[64] sa; char[64] sb;
                printf("SUBTYPE-TT MISMATCH [%d]=%s [%d]=%s engine=%d tt=%d\n",
                       x, render(tt, a, &sa[0]), y, render(tt, bb, &sb[0]), eng_v, tt_v);
                check(false, "engine agrees with the procedure", &passed, &failed);
            }

            // theory_subtype_full::semantic_subtype over the same pair: the
            // TypeTable replacement (tt_semantic_subtype) must keep every
            // proof the full relation makes.
            int ta = b.translate(a, 0);
            int tb = b.translate(bb, 0);
            if (ta < 0 || tb < 0)
            {
                full_pair_skip = full_pair_skip + 1;
            }
            else
            {
                full_pair_compared = full_pair_compared + 1;
                bool full_v = theory_subtype_full::semantic_subtype(b.ts, ta, tb);
                bool tt_v2 = theory_subtype_tt::tt_semantic_subtype(tt, a, bb);
                if (full_v && !tt_v2)
                {
                    char[64] sa; char[64] sb;
                    printf("SEMANTIC-FULL MISMATCH [%d]=%s [%d]=%s full=true tt=false\n",
                           x, render(tt, a, &sa[0]), y, render(tt, bb, &sb[0]));
                    check(false, "replacement keeps every full-relation subtype proof",
                          &passed, &failed);
                }
                if (!full_v && tt_v2) { full_pair_gain = full_pair_gain + 1; }
            }
        }
    }

    // The bridge's own internal tt-vs-engine leg must be clean as well.
    check(b.stats.tt_mismatch == 0, "bridge internal tt-vs-engine leg clean", &passed, &failed);
    check(b.stats.flat_mismatch == 0, "bridge internal flat leg clean", &passed, &failed);

    // The new kinds must actually have been translated, not skipped. The
    // numeric gate legitimately refuses bare ints/floats in set-free queries,
    // so check the new-kind atoms directly instead of the aggregate counter.
    check(b.translate(o_i64, 0) >= 0, "option translates", &passed, &failed);
    check(b.translate(o_nest, 0) >= 0, "nested option translates", &passed, &failed);
    check(b.translate(r_a, 0) >= 0, "record translates", &passed, &failed);
    check(b.translate(r_ab, 0) >= 0, "two-field record translates", &passed, &failed);
    check(b.translate(mu_i64, 0) >= 0, "mu translates", &passed, &failed);

    // ── μ differential: the legacy TypeStore algebra vs the TypeTable one ──
    // The pre-migration μ-algebra (theory_mu over TypeStore) is the hmu_*
    // oracle above; the live one is theory_mu's algebra over tt. Mirrored
    // μ-term families are built over both stores -- the TypeStore oracle keys
    // nominal tags by name id, the live atoms by fabricated declaration
    // nodes -- and every decision must agree: contractivity, coinductive
    // subtype pairs, unfold, substitution, shifting, inhabitation.
    int mu_checked = 0;

    pfront_core::Arena* mar = (pfront_core::Arena*)malloc(pfront_core::Arena::size);
    check(mar.init(), "μ arena allocates", &passed, &failed);
    pfront_core::PNode* tag_a = (pfront_core::PNode*)mar.alloc(pfront_core::PNode::size, 1);
    pfront_core::PNode* tag_b = (pfront_core::PNode*)mar.alloc(pfront_core::PNode::size, 1);
    pfront_core::PNode* tag_c = (pfront_core::PNode*)mar.alloc(pfront_core::PNode::size, 1);
    pfront_core::PNode* tag_d = (pfront_core::PNode*)mar.alloc(pfront_core::PNode::size, 1);
    pfront_core::PNode* tag_e = (pfront_core::PNode*)mar.alloc(pfront_core::PNode::size, 1);
    tag_a.kind = pfront_core::NodeKind.N_DECL_STRUCT; tag_a.name_id = 0x7e01u; tag_a.child_count = 0;
    tag_b.kind = pfront_core::NodeKind.N_DECL_STRUCT; tag_b.name_id = 0x7e02u; tag_b.child_count = 0;
    tag_c.kind = pfront_core::NodeKind.N_DECL_STRUCT; tag_c.name_id = 0x7e03u; tag_c.child_count = 0;
    tag_d.kind = pfront_core::NodeKind.N_DECL_STRUCT; tag_d.name_id = 0x7e04u; tag_d.child_count = 0;
    tag_e.kind = pfront_core::NodeKind.N_DECL_STRUCT; tag_e.name_id = 0x7e05u; tag_e.child_count = 0;

    // The bridge's store is already nearly full from the pool legs -- a full
    // TypeStore's mk_* return bot_idx, which would make every legacy probe
    // degenerate to "bot <= x = true". The oracle gets a fresh store.
    TypeStore* lts = (TypeStore*)malloc(TypeStore::size);
    lts.init();
    check(lts.node_count < lts.node_cap, "μ oracle store allocates", &passed, &failed);
    HmuState* hs = (HmuState*)malloc(HmuState::size);
    hs.ts = lts;
    hs.memo = (int*)malloc((long)(8192 * int::size));
    hs.memo_count = 0;
    hs.budget = 64;
    theory_mu::MuState* ms = (theory_mu::MuState*)malloc(theory_mu::MuState::size);
    ms.init(mar, tt);

    // List  = μL. (nil ∨ cons × (i64 × L))          -- tags nil=01, cons=02
    // List' = μL. (nil' ∨ cons' × (i64 × L))        -- same shape, tags 03/04
    // ListBad = List with a bool payload            -- tags 01/02, bool
    // ListDeep = List unfolded twice inside         -- coinduction / memo
    // NC = μX. X ; NC2 = μX. (X ∪ i64)              -- non-contractive bodies
    // UN = μX. (tag × (i64 × X))                    -- uninhabited: no base case
    // MT = μX. (X × i64)                            -- contractive, uninhabited
    int lpi = lts.mk_prim(PrimTag.PRIM_INT);
    int lpb = lts.mk_prim(PrimTag.PRIM_BOOL);
    int lo_body   = lts.my_union(lts.mk_nominal(0x7e01u), lts.mk_binary(St.ST_TUPLE, lts.mk_nominal(0x7e02u), lts.mk_binary(St.ST_TUPLE, lpi, lts.mk_var(0))));
    int lo_list   = lts.mk_mu(lo_body);
    int lo2_body  = lts.my_union(lts.mk_nominal(0x7e03u), lts.mk_binary(St.ST_TUPLE, lts.mk_nominal(0x7e04u), lts.mk_binary(St.ST_TUPLE, lpi, lts.mk_var(0))));
    int lo_list2  = lts.mk_mu(lo2_body);
    int lolb_body = lts.my_union(lts.mk_nominal(0x7e01u), lts.mk_binary(St.ST_TUPLE, lts.mk_nominal(0x7e02u), lts.mk_binary(St.ST_TUPLE, lpb, lts.mk_var(0))));
    int lo_lb     = lts.mk_mu(lolb_body);
    int linner     = lts.my_union(lts.mk_nominal(0x7e01u), lts.mk_binary(St.ST_TUPLE, lts.mk_nominal(0x7e02u), lts.mk_binary(St.ST_TUPLE, lpi, lts.mk_var(0))));
    int lold_body = lts.my_union(lts.mk_nominal(0x7e01u), lts.mk_binary(St.ST_TUPLE, lts.mk_nominal(0x7e02u), lts.mk_binary(St.ST_TUPLE, lpi, linner)));
    int lo_ld     = lts.mk_mu(lold_body);
    int lo_nc     = lts.mk_mu(lts.mk_var(0));
    int lo_nc2    = lts.mk_mu(lts.my_union(lts.mk_var(0), lpi));
    int lo_un_body = lts.mk_binary(St.ST_TUPLE, lts.mk_nominal(0x7e05u), lts.mk_binary(St.ST_TUPLE, lpi, lts.mk_var(0)));
    int lo_un     = lts.mk_mu(lo_un_body);
    int lo_mt_body = lts.mk_binary(St.ST_TUPLE, lts.mk_var(0), lpi);
    int lo_mt     = lts.mk_mu(lo_mt_body);

    int n01 = tt.mk_named(tag_a, 0x7e01u);
    int n02 = tt.mk_named(tag_b, 0x7e02u);
    int n03 = tt.mk_named(tag_c, 0x7e03u);
    int n04 = tt.mk_named(tag_d, 0x7e04u);
    int n05 = tt.mk_named(tag_e, 0x7e05u);
    int ln_body  = theory_mu::mu_union2(tt, n01, theory_mu::mu_tuple2(tt, n02, theory_mu::mu_tuple2(tt, i64, tt.mk_muv(0))));
    int ln_list  = tt.mk_mu(ln_body, 0);
    int ln2_body = theory_mu::mu_union2(tt, n03, theory_mu::mu_tuple2(tt, n04, theory_mu::mu_tuple2(tt, i64, tt.mk_muv(0))));
    int ln_list2 = tt.mk_mu(ln2_body, 0);
    int lnlb_body = theory_mu::mu_union2(tt, n01, theory_mu::mu_tuple2(tt, n02, theory_mu::mu_tuple2(tt, bool_, tt.mk_muv(0))));
    int ln_lb    = tt.mk_mu(lnlb_body, 0);
    int ninner   = theory_mu::mu_union2(tt, n01, theory_mu::mu_tuple2(tt, n02, theory_mu::mu_tuple2(tt, i64, tt.mk_muv(0))));
    int lnld_body = theory_mu::mu_union2(tt, n01, theory_mu::mu_tuple2(tt, n02, theory_mu::mu_tuple2(tt, i64, ninner)));
    int ln_ld    = tt.mk_mu(lnld_body, 0);
    int ln_nc    = tt.mk_mu(tt.mk_muv(0), 0);
    int ln_nc2   = tt.mk_mu(theory_mu::mu_union2(tt, tt.mk_muv(0), i64), 0);
    int ln_un    = tt.mk_mu(theory_mu::mu_tuple2(tt, n05, theory_mu::mu_tuple2(tt, i64, tt.mk_muv(0))), 0);
    int ln_mt    = tt.mk_mu(theory_mu::mu_tuple2(tt, tt.mk_muv(0), i64), 0);

    // contractivity of the bodies
    mu_reset(hs, ms);
    mu_check2(hmu_contractive_walk(lts, lo_body, 0, false, 0), ms.check_contractive(ln_body),
              "μ contractive: list body", &passed, &failed, &mu_checked);
    mu_check2(hmu_contractive_walk(lts, lolb_body, 0, false, 0), ms.check_contractive(lnlb_body),
              "μ contractive: bool-payload body", &passed, &failed, &mu_checked);
    mu_check2(hmu_contractive_walk(lts, lts.mk_var(0), 0, false, 0), ms.check_contractive(tt.mk_muv(0)),
              "μ contractive: bare variable", &passed, &failed, &mu_checked);
    mu_check2(hmu_contractive_walk(lts, lts.my_union(lts.mk_var(0), lpi), 0, false, 0),
              ms.check_contractive(theory_mu::mu_union2(tt, tt.mk_muv(0), i64)),
              "μ contractive: variable under union", &passed, &failed, &mu_checked);
    mu_check2(hmu_contractive_walk(lts, lts.mk_binary(St.ST_TUPLE, lts.mk_var(0), lpi), 0, false, 0),
              ms.check_contractive(theory_mu::mu_tuple2(tt, tt.mk_muv(0), i64)),
              "μ contractive: variable under tuple", &passed, &failed, &mu_checked);

    // coinductive subtype decisions, both directions
    mu_reset(hs, ms);
    mu_check2(hmu_mu_subtype(hs, lo_list, lo_list, 0), theory_mu::mu_subtype(ms, ln_list, ln_list, 0),
              "μ sub: list ≤ list", &passed, &failed, &mu_checked);
    mu_reset(hs, ms);
    mu_check2(hmu_mu_subtype(hs, lo_list, lo_list2, 0), theory_mu::mu_subtype(ms, ln_list, ln_list2, 0),
              "μ sub: list ≤ list' (same shape, new tags)", &passed, &failed, &mu_checked);
    mu_reset(hs, ms);
    mu_check2(hmu_mu_subtype(hs, lo_list2, lo_list, 0), theory_mu::mu_subtype(ms, ln_list2, ln_list, 0),
              "μ sub: list' ≤ list", &passed, &failed, &mu_checked);
    mu_reset(hs, ms);
    mu_check2(hmu_mu_subtype(hs, lo_list, lo_lb, 0), theory_mu::mu_subtype(ms, ln_list, ln_lb, 0),
              "μ sub: list ≤ list-bool", &passed, &failed, &mu_checked);
    mu_reset(hs, ms);
    mu_check2(hmu_mu_subtype(hs, lo_lb, lo_list, 0), theory_mu::mu_subtype(ms, ln_lb, ln_list, 0),
              "μ sub: list-bool ≤ list", &passed, &failed, &mu_checked);
    mu_reset(hs, ms);
    mu_check2(hmu_mu_subtype(hs, lo_list, lo_ld, 0), theory_mu::mu_subtype(ms, ln_list, ln_ld, 0),
              "μ sub: list ≤ list-deep (coinduction)", &passed, &failed, &mu_checked);
    mu_reset(hs, ms);
    mu_check2(hmu_mu_subtype(hs, lo_ld, lo_list, 0), theory_mu::mu_subtype(ms, ln_ld, ln_list, 0),
              "μ sub: list-deep ≤ list", &passed, &failed, &mu_checked);
    mu_reset(hs, ms);
    mu_check2(hmu_mu_subtype(hs, lo_lb, lo_ld, 0), theory_mu::mu_subtype(ms, ln_lb, ln_ld, 0),
              "μ sub: list-bool ≤ list-deep", &passed, &failed, &mu_checked);
    mu_reset(hs, ms);
    mu_check2(hmu_mu_subtype(hs, lo_nc, lo_nc2, 0), theory_mu::mu_subtype(ms, ln_nc, ln_nc2, 0),
              "μ sub: μX.X ≤ μX.(X ∪ i64)", &passed, &failed, &mu_checked);
    mu_reset(hs, ms);
    mu_check2(hmu_mu_subtype(hs, lo_list, lo_un, 0), theory_mu::mu_subtype(ms, ln_list, ln_un, 0),
              "μ sub: list ≤ uninhabited", &passed, &failed, &mu_checked);

    // unfold: the unfolding is below the μ (coinductive) and above it
    mu_reset(hs, ms);
    int lou = hmu_unfold_once(hs, lo_list);
    int lnu = ms.unfold_once(ln_list);
    mu_check2(hmu_mu_subtype(hs, lou, lo_list, 0), theory_mu::mu_subtype(ms, lnu, ln_list, 0),
              "μ unfold: unfold(list) ≤ list", &passed, &failed, &mu_checked);
    mu_reset(hs, ms);
    mu_check2(hmu_mu_subtype(hs, lo_list, lou, 0), theory_mu::mu_subtype(ms, ln_list, lnu, 0),
              "μ unfold: list ≤ unfold(list)", &passed, &failed, &mu_checked);

    // substitution and shifting over open terms (no binder on the probe)
    mu_reset(hs, ms);
    int lt_old = lts.mk_binary(St.ST_TUPLE, lts.mk_var(0), lts.mk_var(1));
    int lr_old = hmu_subst(lts, lt_old, 0, lts.mk_var(5), 0);
    int lt_tgt = lts.mk_binary(St.ST_TUPLE, lts.mk_var(5), lts.mk_var(0));
    int nt_old = theory_mu::mu_tuple2(tt, tt.mk_muv(0), tt.mk_muv(1));
    int nr_old = theory_mu::subst(tt, nt_old, 0, tt.mk_muv(5), 0);
    int nt_tgt = theory_mu::mu_tuple2(tt, tt.mk_muv(5), tt.mk_muv(0));
    mu_check2(hmu_mu_subtype(hs, lr_old, lt_tgt, 0) && hmu_mu_subtype(hs, lt_tgt, lr_old, 0),
              theory_mu::mu_subtype(ms, nr_old, nt_tgt, 0) && theory_mu::mu_subtype(ms, nt_tgt, nr_old, 0),
              "μ subst: (v0,v1)[0:=v5] = (v5,v0)", &passed, &failed, &mu_checked);

    mu_reset(hs, ms);
    int sh_old = hmu_shift(lts, lt_old, 0, 2, 0);
    int sh_tgt = lts.mk_binary(St.ST_TUPLE, lts.mk_var(2), lts.mk_var(3));
    int nh_old = theory_mu::shift(tt, nt_old, 0, 2, 0);
    int nh_tgt = theory_mu::mu_tuple2(tt, tt.mk_muv(2), tt.mk_muv(3));
    mu_check2(hmu_mu_subtype(hs, sh_old, sh_tgt, 0) && hmu_mu_subtype(hs, sh_tgt, sh_old, 0),
              theory_mu::mu_subtype(ms, nh_old, nh_tgt, 0) && theory_mu::mu_subtype(ms, nh_tgt, nh_old, 0),
              "μ shift: (v0,v1)⁺² = (v2,v3)", &passed, &failed, &mu_checked);

    mu_reset(hs, ms);
    int lmb = lts.mk_mu(lt_old);
    int lsh = hmu_shift(lts, lmb, 0, 1, 0);
    int lsh_t = lts.mk_mu(lts.mk_binary(St.ST_TUPLE, lts.mk_var(1), lts.mk_var(2)));
    int nmb = tt.mk_mu(nt_old, 0);
    int nsh = theory_mu::shift(tt, nmb, 0, 1, 0);
    int nsh_t = tt.mk_mu(theory_mu::mu_tuple2(tt, tt.mk_muv(1), tt.mk_muv(2)), 0);
    mu_check2(hmu_mu_subtype(hs, lsh, lsh_t, 0) && hmu_mu_subtype(hs, lsh_t, lsh, 0),
              theory_mu::mu_subtype(ms, nsh, nsh_t, 0) && theory_mu::mu_subtype(ms, nsh_t, nsh, 0),
              "μ shift under binder: μ.(v0,v1)⁺¹ = μ.(v1,v2)", &passed, &failed, &mu_checked);

    // inhabitation (least fixpoint): base = subst(erase_arrows(body), 0, ⊥)
    mu_reset(hs, ms);
    int lbase_list = hmu_subst(lts, hmu_erase_arrows(lts, lo_body, 0), 0, lts.bot_idx, 0);
    int ldnf_list = theory_setops::st_dnf(lts, lbase_list);
    bool l_inh_list = !theory_subtype_full::is_empty(lts, ldnf_list, 0);
    mu_check2(l_inh_list, ms.inhabited(ln_list), "μ inhabit: list", &passed, &failed, &mu_checked);
    mu_reset(hs, ms);
    int lbase_un = hmu_subst(lts, hmu_erase_arrows(lts, lo_un_body, 0), 0, lts.bot_idx, 0);
    mu_check2(!theory_subtype_full::is_empty(lts, theory_setops::st_dnf(lts, lbase_un), 0),
              ms.inhabited(ln_un), "μ inhabit: uninhabited μ", &passed, &failed, &mu_checked);
    mu_reset(hs, ms);
    int lbase_mt = hmu_subst(lts, hmu_erase_arrows(lts, lo_mt_body, 0), 0, lts.bot_idx, 0);
    mu_check2(!theory_subtype_full::is_empty(lts, theory_setops::st_dnf(lts, lbase_mt), 0),
              ms.inhabited(ln_mt), "μ inhabit: μX.(X × i64)", &passed, &failed, &mu_checked);

    printf("subtype-tt-kinds: mu-diff=%d checks (legacy TypeStore algebra vs TypeTable algebra)\n",
           (int)mu_checked);
    printf("subtype-tt-kinds: pairs=%d tt-decided=%d tt-unknown=%d "
           "engine-decided=%d engine-skip=%d flat-compared=%d\n",
           (int)pairs, (int)tt_decided, (int)tt_unknown,
           (int)engine_decided, (int)engine_skip, (int)flat_compared);
    printf("subtype-tt-kinds: full-empty=%d/%d (skip=%d gain=%d) "
           "full-pair=%d/%d (skip=%d gain=%d)\n",
           (int)full_empty_compared, (int)pn, (int)full_empty_skip,
           (int)full_empty_gain, (int)full_pair_compared, (int)pairs,
           (int)full_pair_skip, (int)full_pair_gain);
    printf("subtype-tt-kinds: pass=%d fail=%d\n", passed, failed);
    return failed;
}
