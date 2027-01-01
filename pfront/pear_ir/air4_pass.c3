// ============================================================================
// air4_pass.c3 — the first transformation pass over in-memory AIR 4.
// ----------------------------------------------------------------------------
// Slice B of Phase 5: AIR is now a site the compiler can not only read and
// verify but REWRITE. This pass is deliberately small and safe — it works
// only where the model makes rewriting mechanical:
//
//   1. int constant folding. A pure binding whose operands are all literals
//      becomes the literal its operation denotes; every use of the binding
//      is rewritten to that literal (uses always follow definitions in AIR's
//      tree, and names are function-unique, so one in-order walk reaches the
//      fixpoint for fold chains). Only the integer surface folds: add/sub/mul
//      wrap and mask to the width, and/or/xor are bitwise, shifts follow the
//      C++ checker's own singleton semantics (facts.cpp): the amount
//      saturates at the width — shl/shr give 0 past it, sar gives the sign
//      fill — comparisons yield 0/1:i1, and trunc/zext/sext/bitcast are
//      pattern arithmetic. Floats stay untouched: the model keeps their
//      exact spelling, not a bit pattern, so folding them here could not
//      preserve it.
//   2. copy propagation through select. A select with a literal condition
//      binds the chosen arm's value; its uses become that value.
//   3. dead binding elimination. A pure binding whose result is never used
//      disappears. Ordered operations (call, the memory family, fnptr/gptr,
//      calli, asm) are never dropped — their position is their meaning.
//      asm operands are also never rewritten: an input constraint's spelling
//      selects register vs immediate, so substituting a literal into one
//      could change the generated machine code. asm stays byte-for-byte.
//
// Safety posture: the pass runs only on a module the verifier accepted, and
// its output is re-read and re-verified before anything is published (the
// --air-opt driver does this itself). Nothing here fails a build — it is a
// tool and a gate, exactly like every other analysis site in the front end.
//
// What it is NOT: a dataflow framework, an egraph, a join optimiser. Those
// are later slices; this one exists to prove the loop (read → rewrite →
// write → verify) end to end with a pass whose correctness is checkable by
// inspection.
// ============================================================================

module air4_pass;

import air4_read;

extern fn void* memcpy(void* dst, void* src, usz n);
extern fn void* malloc(usz size_);
extern fn void  free(void* ptr);

const usz A4P_MAX_NAMES = 4096;

struct A4PStats
{
    usz fns;
    usz folded;
    usz dropped;
    usz instrs_before;
    usz instrs_after;
    bool full;   // a function exceeded the name table; skipped untouched
}

struct A4PTab
{
    char** names;
    A4Val* vals;   // substitution value for folded bindings
    bool*  dead;
    usz*   uses;
    bool*  is_param;
    bool*  sticky;   // referenced by an asm operand: never folded, never
                     // dropped, never substituted (the constraint spelling
                     // is machine-code semantics)
    usz    n;
    bool   changed;
    usz    folded;
    usz    dropped;
}

A4PTab* a4p_tab = null;   // single-threaded compile: one function at a time

fn int a4p_find(char* name)
{
    for (usz k = 0; k < a4p_tab.n; k++)
    {
        if (air4_read::a4_streq(a4p_tab.names[k], name)) { return (int)k; }
    }
    return -1;
}

fn bool a4p_add_name(char* name, bool is_param)
{
    if (a4p_find(name) >= 0) { return true; }   // no shadowing: unique already
    if (a4p_tab.n >= A4P_MAX_NAMES) { return false; }
    A4Val zv;
    zv.kind = A4ValKind.A4V_LOCAL;
    zv.name = null;
    zv.bits = 0;
    zv.fdec = 0.0;
    zv.is_dec = false;
    zv.dec_text = null;
    zv.ty = A4Ty.A4T_NONE;
    a4p_tab.names[a4p_tab.n] = name;
    a4p_tab.vals[a4p_tab.n] = zv;
    a4p_tab.dead[a4p_tab.n] = false;
    a4p_tab.uses[a4p_tab.n] = 0;
    a4p_tab.is_param[a4p_tab.n] = is_param;
    a4p_tab.sticky[a4p_tab.n] = false;
    a4p_tab.n = a4p_tab.n + 1;
    return true;
}

// ── the integer fold ────────────────────────────────────────────────────────

fn ulong a4p_mask(int w)
{
    if (w >= 64) { return ~0UL; }
    return (1UL << w) - 1;
}

// Sign-extend a width-w bit pattern to a signed 64-bit view (facts.cpp's sv).
fn long a4p_signed(ulong p, int w)
{
    if (w >= 64) { return (long)p; }
    ulong sign = 1UL << (w - 1);
    if ((p & sign) != 0) { return (long)(p - (1UL << w)); }
    return (long)p;
}

// The literal a pure integer operation denotes, or NONE (unfoldable).
fn bool a4p_fold(A4Instr* in, A4Val* out)
{
    A4Op op = in.op;
    // binary integer family
    if (air4_read::a4op_binary_int(op))
    {
        if (in.nargs != 2) { return false; }
        A4Val a = in.args[0];
        A4Val b = in.args[1];
        if (a.kind != A4ValKind.A4V_LIT || b.kind != A4ValKind.A4V_LIT) { return false; }
        if (a.ty != b.ty || !air4_read::a4_ty_is_int(a.ty)) { return false; }
        int w = air4_read::a4_ty_width(a.ty);
        ulong m = a4p_mask(w);
        ulong pa = a.bits & m;
        ulong pb = b.bits & m;
        ulong v;
        if (op == A4Op.A4O_ADD) { v = (pa + pb) & m; }
        else if (op == A4Op.A4O_SUB) { v = (pa - pb) & m; }
        else if (op == A4Op.A4O_MUL) { v = (pa * pb) & m; }
        else if (op == A4Op.A4O_AND) { v = pa & pb; }
        else if (op == A4Op.A4O_OR) { v = pa | pb; }
        else if (op == A4Op.A4O_XOR) { v = pa ^ pb; }
        else if (op == A4Op.A4O_SHL) { v = pb >= (ulong)w ? 0 : (pa << pb) & m; }
        else if (op == A4Op.A4O_SHR) { v = pb >= (ulong)w ? 0 : pa >> pb; }
        else   // sar
        {
            if (pb >= (ulong)w) { v = a4p_signed(pa, w) < 0 ? m : 0; }
            else { v = ((ulong)(a4p_signed(pa, w) >> pb)) & m; }
        }
        out.kind = A4ValKind.A4V_LIT;
        out.bits = v;
        out.fdec = 0.0;
        out.is_dec = false;
        out.dec_text = null;
        out.name = null;
        out.ty = a.ty;
        return true;
    }
    // comparisons
    if (air4_read::a4op_compare(op))
    {
        if (in.nargs != 2) { return false; }
        A4Val a = in.args[0];
        A4Val b = in.args[1];
        if (a.kind != A4ValKind.A4V_LIT || b.kind != A4ValKind.A4V_LIT) { return false; }
        if (a.ty != b.ty || !air4_read::a4_ty_is_int(a.ty)) { return false; }
        int w = air4_read::a4_ty_width(a.ty);
        ulong m = a4p_mask(w);
        ulong pa = a.bits & m;
        ulong pb = b.bits & m;
        bool r;
        if (op == A4Op.A4O_EQ) { r = pa == pb; }
        else if (op == A4Op.A4O_ULT) { r = pa < pb; }
        else { r = a4p_signed(pa, w) < a4p_signed(pb, w); }
        out.kind = A4ValKind.A4V_LIT;
        out.bits = r ? 1 : 0;
        out.fdec = 0.0;
        out.is_dec = false;
        out.dec_text = null;
        out.name = null;
        out.ty = A4Ty.A4T_I1;
        return true;
    }
    // integer conversions
    if (air4_read::a4op_cvt(op))
    {
        if (in.nargs != 1) { return false; }
        A4Val a = in.args[0];
        if (a.kind != A4ValKind.A4V_LIT) { return false; }
        A4Ty rty = in.ann;
        if (!air4_read::a4_ty_is_int(a.ty) || !air4_read::a4_ty_is_int(rty)) { return false; }
        int wa = air4_read::a4_ty_width(a.ty);
        int wr = air4_read::a4_ty_width(rty);
        ulong m = a4p_mask(wa);
        ulong pa = a.bits & m;
        ulong v;
        if (op == A4Op.A4O_TRUNC) { v = pa & a4p_mask(wr); }
        else if (op == A4Op.A4O_ZEXT) { v = pa; }
        else if (op == A4Op.A4O_SEXT)
        {
            // sign-extend the wA-bit pattern, then take the wR-bit two's
            // complement pattern of that value (all-ones truncated to wR
            // would be wrong for a widening result)
            v = ((ulong)a4p_signed(pa, wa)) & a4p_mask(wr);
        }
        else { v = pa; }   // bitcast: same bits, retagged
        out.kind = A4ValKind.A4V_LIT;
        out.bits = v;
        out.fdec = 0.0;
        out.is_dec = false;
        out.dec_text = null;
        out.name = null;
        out.ty = rty;
        return true;
    }
    return false;   // floats, select, everything else: not folded here
}

// ── the walk ────────────────────────────────────────────────────────────────

fn void a4p_resolve(A4Val* v)
{
    int hops = 0;
    while (v.kind == A4ValKind.A4V_LOCAL && hops < 8)
    {
        int idx = a4p_find(v.name);
        if (idx < 0 || !a4p_tab.dead[idx] || a4p_tab.is_param[idx]) { break; }
        A4Val sv = a4p_tab.vals[idx];
        bool is_lit = sv.kind == A4ValKind.A4V_LIT;
        *v = sv;
        if (is_lit) { break; }   // a LOCAL target may itself resolve; stop at literals
        hops = hops + 1;
    }
}

fn void a4p_end(A4End* e)
{
    if (e.tag == A4EndTag.A4E_CUT)
    {
        a4p_resolve(&e.cutval);
        return;
    }
    if (e.tag == A4EndTag.A4E_JUMP)
    {
        for (usz k = 0; k < e.nargs; k++) { a4p_resolve(&e.args[k]); }
        return;
    }
    if (e.tag == A4EndTag.A4E_IF)
    {
        a4p_resolve(&e.cutval);
        a4p_body(e.first);
        a4p_body(e.second);
        return;
    }
    if (e.tag == A4EndTag.A4E_JOIN)
    {
        a4p_body(e.second);   // C
        a4p_body(e.first);    // K
        return;
    }
    // trap: nothing
}

fn void a4p_body(A4Body* b)
{
    for (usz k = 0; k < b.nb; k++)
    {
        A4Instr* in = b.b[k];
        if (in.op == A4Op.A4O_ASM) { continue; }   // asm is untouched, byte for byte
        for (usz a = 0; a < in.nargs; a++) { a4p_resolve(&in.args[a]); }
        if (in.nres != 1) { continue; }
        int idx = a4p_find(in.res[0]);
        if (idx < 0 || a4p_tab.dead[idx] || a4p_tab.is_param[idx]) { continue; }
        if (a4p_tab.sticky[idx]) { continue; }   // pinned by an asm operand
        bool pure = air4_read::a4op_binary_int(in.op) || air4_read::a4op_compare(in.op) ||
                    air4_read::a4op_cvt(in.op) || in.op == A4Op.A4O_FDIV ||
                    in.op == A4Op.A4O_SELECT;
        if (!pure) { continue; }   // ordered operations keep their place
        // select with a literal condition resolves to the chosen arm, which
        // may itself be a local (copy propagation); the arithmetic fold does
        // not cover select, so this runs first
        if (in.op == A4Op.A4O_SELECT && in.nargs == 3 &&
            in.args[0].kind == A4ValKind.A4V_LIT && in.args[0].ty == A4Ty.A4T_I1)
        {
            A4Val chosen = in.args[in.args[0].bits != 0 ? 1 : 2];
            if (chosen.kind == A4ValKind.A4V_LOCAL)
            {
                int t = a4p_find(chosen.name);
                if (t >= 0 && a4p_tab.dead[t] && !a4p_tab.is_param[t])
                {
                    chosen = a4p_tab.vals[t];   // transitively resolved
                }
            }
            a4p_tab.vals[idx] = chosen;
            a4p_tab.dead[idx] = true;
            a4p_tab.changed = true;
            a4p_tab.folded = a4p_tab.folded + 1;
            continue;
        }
        A4Val lit;
        if (a4p_fold(in, &lit))
        {
            a4p_tab.vals[idx] = lit;
            a4p_tab.dead[idx] = true;
            a4p_tab.changed = true;
            a4p_tab.folded = a4p_tab.folded + 1;
            continue;
        }
        if (a4p_tab.uses[idx] == 0)
        {
            a4p_tab.dead[idx] = true;
            a4p_tab.changed = true;
            a4p_tab.dropped = a4p_tab.dropped + 1;
        }
    }
    a4p_end(b.end);
}

// ── per-round bookkeeping ───────────────────────────────────────────────────

fn void a4p_build_table(A4Def* d)
{
    a4p_tab.n = 0;
    for (usz k = 0; k < d.np; k++)
    {
        if (!a4p_add_name(d.params[k].name, true)) { a4p_tab.n = A4P_MAX_NAMES; }
    }
    a4p_collect_names(d.body);
}

fn void a4p_collect_names(A4Body* b)
{
    for (usz k = 0; k < b.nb; k++)
    {
        A4Instr* in = b.b[k];
        for (usz r = 0; r < in.nres; r++)
        {
            if (!a4p_add_name(in.res[r], false)) { a4p_tab.n = A4P_MAX_NAMES; }
        }
    }
    A4End* e = b.end;
    if (e.tag == A4EndTag.A4E_IF)
    {
        a4p_collect_names(e.first);
        a4p_collect_names(e.second);
    }
    else if (e.tag == A4EndTag.A4E_JOIN)
    {
        for (usz k = 0; k < e.jn; k++)
        {
            if (!a4p_add_name(e.jparams[k].name, true)) { a4p_tab.n = A4P_MAX_NAMES; }
        }
        a4p_collect_names(e.first);
        a4p_collect_names(e.second);
    }
}

fn void a4p_count_uses(A4Body* b)
{
    for (usz k = 0; k < b.nb; k++)
    {
        A4Instr* in = b.b[k];
        for (usz a = 0; a < in.nargs; a++)
        {
            if (in.args[a].kind == A4ValKind.A4V_LOCAL)
            {
                int idx = a4p_find(in.args[a].name);
                if (idx >= 0)
                {
                    a4p_tab.uses[idx] = a4p_tab.uses[idx] + 1;
                    // an asm operand pins its value: substitution cannot
                    // reach it (the spelling picks register vs immediate)
                    if (in.op == A4Op.A4O_ASM) { a4p_tab.sticky[idx] = true; }
                }
            }
        }
    }
    A4End* e = b.end;
    if (e.tag == A4EndTag.A4E_CUT)
    {
        if (e.cutval.kind == A4ValKind.A4V_LOCAL)
        {
            int idx = a4p_find(e.cutval.name);
            if (idx >= 0) { a4p_tab.uses[idx] = a4p_tab.uses[idx] + 1; }
        }
    }
    else if (e.tag == A4EndTag.A4E_JUMP)
    {
        for (usz k = 0; k < e.nargs; k++)
        {
            if (e.args[k].kind == A4ValKind.A4V_LOCAL)
            {
                int idx = a4p_find(e.args[k].name);
                if (idx >= 0) { a4p_tab.uses[idx] = a4p_tab.uses[idx] + 1; }
            }
        }
    }
    else if (e.tag == A4EndTag.A4E_IF)
    {
        if (e.cutval.kind == A4ValKind.A4V_LOCAL)
        {
            int idx = a4p_find(e.cutval.name);
            if (idx >= 0) { a4p_tab.uses[idx] = a4p_tab.uses[idx] + 1; }
        }
        a4p_count_uses(e.first);
        a4p_count_uses(e.second);
    }
    else if (e.tag == A4EndTag.A4E_JOIN)
    {
        a4p_count_uses(e.first);
        a4p_count_uses(e.second);
    }
}

fn void a4p_compact_end(A4End* e)
{
    if (e.tag == A4EndTag.A4E_IF)
    {
        a4p_compact(e.first);
        a4p_compact(e.second);
    }
    else if (e.tag == A4EndTag.A4E_JOIN)
    {
        a4p_compact(e.first);
        a4p_compact(e.second);
    }
}

fn void a4p_compact(A4Body* b)
{
    usz alive = 0;
    for (usz k = 0; k < b.nb; k++)
    {
        A4Instr* in = b.b[k];
        bool drop = false;
        if (in.op != A4Op.A4O_ASM && in.nres == 1)
        {
            int idx = a4p_find(in.res[0]);
            if (idx >= 0 && a4p_tab.dead[idx] && !a4p_tab.is_param[idx]) { drop = true; }
        }
        if (!drop) { b.b[alive] = in; alive = alive + 1; }
    }
    b.nb = alive;
    a4p_compact_end(b.end);
}

// ── the entry ───────────────────────────────────────────────────────────────

const int A4P_MAX_ROUNDS = 32;

fn bool air4_simplify(A4Module* m, A4PStats* st)
{
    st.fns = 0;
    st.folded = 0;
    st.dropped = 0;
    st.instrs_before = 0;
    st.instrs_after = 0;
    st.full = false;
    A4PTab tab;
    tab.names = (char**)malloc(A4P_MAX_NAMES * usz::size);
    tab.vals = (A4Val*)malloc(A4P_MAX_NAMES * A4Val::size);
    tab.dead = (bool*)malloc(A4P_MAX_NAMES);
    tab.uses = (usz*)malloc(A4P_MAX_NAMES * usz::size);
    tab.is_param = (bool*)malloc(A4P_MAX_NAMES);
    tab.sticky = (bool*)malloc(A4P_MAX_NAMES);
    if (tab.names == null || tab.vals == null || tab.dead == null ||
        tab.uses == null || tab.is_param == null || tab.sticky == null)
    {
        st.full = true;
        return false;
    }
    a4p_tab = &tab;
    for (usz k = 0; k < m.ndef; k++)
    {
        st.instrs_before = st.instrs_before + a4p_count_instrs(m.defs[k].body);
    }
    for (usz k = 0; k < m.ndef; k++)
    {
        A4Def* d = m.defs[k];
        st.fns = st.fns + 1;
        a4p_build_table(d);
        if (a4p_tab.n >= A4P_MAX_NAMES)
        {
            st.full = true;   // too many names for the table: leave untouched
            continue;
        }
        int rounds = 0;
        while (rounds < A4P_MAX_ROUNDS)
        {
            tab.changed = false;
            tab.folded = 0;
            tab.dropped = 0;
            for (usz u = 0; u < tab.n; u++) { tab.uses[u] = 0; }
            a4p_count_uses(d.body);
            a4p_body(d.body);
            a4p_compact(d.body);
            st.folded = st.folded + tab.folded;
            st.dropped = st.dropped + tab.dropped;
            rounds = rounds + 1;
            if (!tab.changed) { break; }
        }
    }
    a4p_tab = null;
    free(tab.names);
    free(tab.vals);
    free(tab.dead);
    free(tab.uses);
    free(tab.is_param);
    free(tab.sticky);
    // honest totals: count what the model holds now
    for (usz k = 0; k < m.ndef; k++)
    {
        st.instrs_after = st.instrs_after + a4p_count_instrs(m.defs[k].body);
    }
    return true;
}

fn usz a4p_count_instrs(A4Body* b)
{
    usz n = b.nb;
    A4End* e = b.end;
    if (e.tag == A4EndTag.A4E_IF)
    {
        n = n + a4p_count_instrs(e.first) + a4p_count_instrs(e.second);
    }
    else if (e.tag == A4EndTag.A4E_JOIN)
    {
        n = n + a4p_count_instrs(e.first) + a4p_count_instrs(e.second);
    }
    return n;
}
