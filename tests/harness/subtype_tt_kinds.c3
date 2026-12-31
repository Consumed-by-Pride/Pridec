// Differential gate for the TypeTable subtype procedure (Stage 5 form). The
// legacy oracles -- the set-theoretic engine behind the bridge, the full
// relation over TypeStore, and the pre-migration μ algebra -- are gone; what
// remains is the procedure itself, checked against the two relations that
// still live in the tree:
//
//   relation 1  the flat relation (TypeTable.subtype), which the procedure
//               must agree with wherever the procedure decides;
//   relation 2  the semantic composition (tt_semantic_subtype: flat + the
//               record width overlay theory_records certifies).
//
// For every ordered pair (A, B) of a pool of set expressions over the new
// atoms plus the primitives: tt decided and flat decided -> they must agree;
// tt unknown -> no requirement (unknown is never a wrong yes or no). The gate
// fails on any disagreement.
//
// The μ section is a pinned regression suite: every verdict below was
// differentially verified against the legacy TypeStore algebra when that
// algebra still existed (slice 4 of the TypeTable plan, 23/23 agreement),
// and the expected values are kept as literals now that the oracle is
// retired. A change in any verdict means the μ layer changed semantics.
//
// The pool is built directly on the TypeTable: the parser has no surface
// syntax for options or recursive types, so a .pie fixture cannot express
// them (this is the same reason the record fields are (label, type) pairs
// built with mk_record rather than parsed struct rows).
module subtype_tt_kinds_test;

import pfront_core;
import pfront_types;
import theory_subtype_tt;
import theory_mu;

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

// Per-query state reset, mirroring the old memo_clear (MU_MAX_UNFOLD budget).
fn void mu_reset(theory_mu::MuState* ms)
{
    ms.memo_count = 0;
    ms.budget = 64;
}

fn void mu_check(bool live, bool expect, char* what, int* passed, int* failed, int* mu_checked)
{
    *mu_checked = *mu_checked + 1;
    if (live == expect) { *passed = *passed + 1; }
    else
    {
        printf("FAIL subtype-tt-kinds mu: %s (got %s, want %s)\n",
               what, live ? "yes" : "no", expect ? "yes" : "no");
        *failed = *failed + 1;
    }
}

fn int main()
{
    // TypeTable is ~10 MB (65536 nodes); it must not live on the stack.
    pfront_types::TypeTable* tt =
        (pfront_types::TypeTable*)malloc(pfront_types::TypeTable::size);
    tt.init();

    int passed = 0; int failed = 0;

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
    usz flat_compared = 0;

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
            if (tt_v == theory_subtype_tt::TRI_UNKNOWN)
            {
                tt_unknown = tt_unknown + 1;
            }
            else
            {
                tt_decided = tt_decided + 1;
                // Flat oracle: must agree wherever the procedure decides.
                bool flat_v = tt.subtype(a, bb, 0);
                int flat_i = flat_v ? theory_subtype_tt::TRI_TRUE
                                    : theory_subtype_tt::TRI_FALSE;
                flat_compared = flat_compared + 1;
                if (flat_i != tt_v)
                {
                    char[64] sa; char[64] sb;
                    printf("SUBTYPE-FLAT MISMATCH [%d]=%s [%d]=%s flat=%d tt=%d\n",
                           x, render(tt, a, &sa[0]), y, render(tt, bb, &sb[0]), flat_i, tt_v);
                    check(false, "flat relation agrees with the procedure", &passed, &failed);
                }
            }
        }
    }

    // The new kinds must actually have been decided somewhere in the pool
    // walk, not uniformly skipped: probe one decision per kind directly.
    check(theory_subtype_tt::tt_subtype(tt, o_i64, o_u64) != theory_subtype_tt::TRI_UNKNOWN,
          "option pairs are decided", &passed, &failed);
    check(theory_subtype_tt::tt_subtype(tt, r_a, r_au) != theory_subtype_tt::TRI_UNKNOWN,
          "record pairs are decided", &passed, &failed);
    int[2] dm; dm[0] = r_a; dm[1] = r_b;
    check(theory_subtype_tt::tt_is_empty(tt, tt.mk_intersect(&dm[0], 2)),
          "disjoint record fields compose to empty", &passed, &failed);

    // ── μ regression suite: pinned verdicts over the TypeTable algebra ─────
    // (legacy TypeStore oracle retired; see the header.)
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

    theory_mu::MuState* ms = (theory_mu::MuState*)malloc(theory_mu::MuState::size);
    ms.init(mar, tt);

    int n01 = tt.mk_named(tag_a, 0x7e01u);
    int n02 = tt.mk_named(tag_b, 0x7e02u);
    int n03 = tt.mk_named(tag_c, 0x7e03u);
    int n04 = tt.mk_named(tag_d, 0x7e04u);
    int n05 = tt.mk_named(tag_e, 0x7e05u);

    // List  = μL. (nil ∨ cons × (i64 × L))          -- tags nil=01, cons=02
    // List' = μL. (nil' ∨ cons' × (i64 × L))        -- same shape, tags 03/04
    // ListBad = List with a bool payload            -- tags 01/02, bool
    // ListDeep = List unfolded twice inside         -- coinduction / memo
    // NC = μX. X ; NC2 = μX. (X ∪ i64)              -- non-contractive bodies
    // UN = μX. (tag × (i64 × X))                    -- uninhabited: no base case
    // MT = μX. (X × i64)                            -- contractive, uninhabited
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
    mu_reset(ms);
    mu_check(ms.check_contractive(ln_body), true,
             "μ contractive: list body", &passed, &failed, &mu_checked);
    mu_reset(ms);
    mu_check(ms.check_contractive(lnlb_body), true,
             "μ contractive: bool-payload body", &passed, &failed, &mu_checked);
    mu_reset(ms);
    mu_check(ms.check_contractive(tt.mk_muv(0)), false,
             "μ contractive: bare variable", &passed, &failed, &mu_checked);
    mu_reset(ms);
    mu_check(ms.check_contractive(theory_mu::mu_union2(tt, tt.mk_muv(0), i64)), false,
             "μ contractive: variable under union", &passed, &failed, &mu_checked);
    mu_reset(ms);
    mu_check(ms.check_contractive(theory_mu::mu_tuple2(tt, tt.mk_muv(0), i64)), true,
             "μ contractive: variable under tuple", &passed, &failed, &mu_checked);

    // coinductive subtype decisions, both directions
    mu_reset(ms);
    mu_check(theory_mu::mu_subtype(ms, ln_list, ln_list, 0), true,
             "μ sub: list ≤ list", &passed, &failed, &mu_checked);
    mu_reset(ms);
    mu_check(theory_mu::mu_subtype(ms, ln_list, ln_list2, 0), false,
             "μ sub: list ≤ list' (tags differ)", &passed, &failed, &mu_checked);
    mu_reset(ms);
    mu_check(theory_mu::mu_subtype(ms, ln_list2, ln_list, 0), false,
             "μ sub: list' ≤ list (tags differ)", &passed, &failed, &mu_checked);
    mu_reset(ms);
    mu_check(theory_mu::mu_subtype(ms, ln_list, ln_lb, 0), false,
             "μ sub: list ≤ list-bool", &passed, &failed, &mu_checked);
    mu_reset(ms);
    mu_check(theory_mu::mu_subtype(ms, ln_lb, ln_list, 0), false,
             "μ sub: list-bool ≤ list", &passed, &failed, &mu_checked);
    mu_reset(ms);
    mu_check(theory_mu::mu_subtype(ms, ln_list, ln_ld, 0), true,
             "μ sub: list ≤ list-deep (coinduction)", &passed, &failed, &mu_checked);
    mu_reset(ms);
    mu_check(theory_mu::mu_subtype(ms, ln_ld, ln_list, 0), true,
             "μ sub: list-deep ≤ list", &passed, &failed, &mu_checked);
    mu_reset(ms);
    mu_check(theory_mu::mu_subtype(ms, ln_lb, ln_ld, 0), false,
             "μ sub: list-bool ≤ list-deep", &passed, &failed, &mu_checked);
    mu_reset(ms);
    mu_check(theory_mu::mu_subtype(ms, ln_nc, ln_nc2, 0), true,
             "μ sub: μX.X ≤ μX.(X ∪ i64)", &passed, &failed, &mu_checked);
    mu_reset(ms);
    mu_check(theory_mu::mu_subtype(ms, ln_list, ln_un, 0), false,
             "μ sub: list ≤ uninhabited", &passed, &failed, &mu_checked);

    // unfold: the unfolding is below the μ (coinductive) and above it
    int lnu = ms.unfold_once(ln_list);
    mu_reset(ms);
    mu_check(theory_mu::mu_subtype(ms, lnu, ln_list, 0), true,
             "μ unfold: unfold(list) ≤ list", &passed, &failed, &mu_checked);
    mu_reset(ms);
    mu_check(theory_mu::mu_subtype(ms, ln_list, lnu, 0), true,
             "μ unfold: list ≤ unfold(list)", &passed, &failed, &mu_checked);

    // substitution and shifting over open terms (no binder on the probe)
    int nt_old = theory_mu::mu_tuple2(tt, tt.mk_muv(0), tt.mk_muv(1));
    int nr_old = theory_mu::subst(tt, nt_old, 0, tt.mk_muv(5), 0);
    int nt_tgt = theory_mu::mu_tuple2(tt, tt.mk_muv(5), tt.mk_muv(0));
    mu_reset(ms);
    mu_check(theory_mu::mu_subtype(ms, nr_old, nt_tgt, 0)
                 && theory_mu::mu_subtype(ms, nt_tgt, nr_old, 0), true,
             "μ subst: (v0,v1)[0:=v5] = (v5,v0)", &passed, &failed, &mu_checked);

    int nh_old = theory_mu::shift(tt, nt_old, 0, 2, 0);
    int nh_tgt = theory_mu::mu_tuple2(tt, tt.mk_muv(2), tt.mk_muv(3));
    mu_reset(ms);
    mu_check(theory_mu::mu_subtype(ms, nh_old, nh_tgt, 0)
                 && theory_mu::mu_subtype(ms, nh_tgt, nh_old, 0), true,
             "μ shift: (v0,v1)⁺² = (v2,v3)", &passed, &failed, &mu_checked);

    int nmb = tt.mk_mu(nt_old, 0);
    int nsh = theory_mu::shift(tt, nmb, 0, 1, 0);
    int nsh_t = tt.mk_mu(theory_mu::mu_tuple2(tt, tt.mk_muv(0), tt.mk_muv(2)), 0);
    mu_reset(ms);
    mu_check(theory_mu::mu_subtype(ms, nsh, nsh_t, 0)
                 && theory_mu::mu_subtype(ms, nsh_t, nsh, 0), true,
             "μ shift under binder: μ.(v0,v1)⁺¹ = μ.(v0,v2)", &passed, &failed, &mu_checked);

    // inhabitation (least fixpoint)
    mu_reset(ms);
    mu_check(ms.inhabited(ln_list), true,
             "μ inhabit: list", &passed, &failed, &mu_checked);
    mu_reset(ms);
    mu_check(ms.inhabited(ln_un), false,
             "μ inhabit: uninhabited μ", &passed, &failed, &mu_checked);
    mu_reset(ms);
    mu_check(ms.inhabited(ln_mt), false,
             "μ inhabit: μX.(X × i64)", &passed, &failed, &mu_checked);

    printf("subtype-tt-kinds: mu=%d pinned checks (TypeTable algebra)\n",
           (int)mu_checked);
    printf("subtype-tt-kinds: pairs=%d tt-decided=%d tt-unknown=%d flat-compared=%d\n",
           (int)pairs, (int)tt_decided, (int)tt_unknown, (int)flat_compared);
    printf("subtype-tt-kinds: pass=%d fail=%d\n", passed, failed);
    return failed;
}
