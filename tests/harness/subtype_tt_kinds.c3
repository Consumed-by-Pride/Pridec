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
