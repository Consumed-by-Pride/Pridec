// ============================================================================
// air4_llvm.c3 — the first AIR 4 → LLVM IR (.ll) emitter.
// ----------------------------------------------------------------------------
// The long-term plan this starts: emit rich, highly advanced LLVM IR in
// which EVERY fact the compiler actually knows is written down, so LLVM
// optimises from knowledge instead of guessing. The discipline of this
// first slice is the inverse — never write a fact AIR does not carry:
//
//   * add/sub/mul are PLAIN `add/sub/mul` (AIR semantics wrap and mask;
//     inventing `nsw` would be a guess). The future flags slice carries the
//     front end's overflow proofs as `nsw`/`nuw`/`exact`.
//   * shifts follow AIR's saturation exactly: a literal amount below the
//     width lowers bare; a literal at or past the width becomes its value
//     (0, or the sign fill for sar — the sign fill of a non-literal x is
//     `ashr x, w-1`, which needs no guard); a NON-literal amount lowers
//     guarded — `icmp ult` against the width plus a `select` — because
//     LLVM's unguarded shift past the width is poison and AIR says 0/fill.
//   * comparisons are `icmp eq/ult/slt`; the float family is `fcmp
//     oeq/olt/ole`; fdiv is plain `fdiv` (no fast-math flags — none are
//     proven yet).
//   * memory: load/store at the ABI-default alignment (no invented `align`;
//     the alignment-facts slice writes what the front end knows), vload/
//     vstore as `volatile` (spec: observable, no forwarding), addr as an
//     i8 `getelementptr` WITHOUT `inbounds` (AIR has no proof), stack as
//     `alloca i8` with the byte count zero-extended to i64.
//   * fnptr/gptr are substituted at their use sites (`@f` IS the pointer in
//     opaque-pointer LLVM); a store's result binding substitutes to the
//     stored operand (LLVM's store is void; AIR's returns the value).
//   * joins become labeled basic blocks with `phi` nodes for their
//     parameters: AIR 4 is already SSA (one binding per name, no shadowing),
//     so the mapping is direct — every `jump ^k(a, b)` is a `br` and one
//     phi entry per predecessor. Blocks are buffered and assembled at
//     function end so the phi lists are complete. A destination nobody
//     jumps to lowers as `unreachable` (a phi needs an entry).
//   * module shape: `internal` linkage on every non-`pub` def and global
//     (real information — it licenses LLVM to delete and devirtualise),
//     default linkage on `pub`; externs are `declare`s (variadic ones with
//     `...`); byte blobs are `[N x i8] c"..."` with every byte hex-escaped.
//
// asm is REFUSED with a named diagnostic: AIR's constraint model
// (`outputs : inputs`) is not LLVM's (`outputs`, `inputs`) and a mechanical
// rewrite would guess. Refusing is honest; a constraint-translating slice
// lands later. Narrow vararg call arguments are zero-extended to i32 (C
// ABI promotion without a signedness fact — the signedness slice fixes the
// sign when the front end carries one).
//
// The output is verified by real LLVM (llvmlite parse + module verify) in
// the gate — tests/pfront/air4/llvm.py — over the whole corpus plus probes.
// ============================================================================

module air4_llvm;

import air4_read;
import air4_write;

extern fn void* malloc(usz size_);
extern fn void  free(void* ptr);
extern fn usz   strlen(char* s);
extern fn void* memcpy(void* dst, void* src, usz n);
extern fn int   snprintf(char* buf, usz cap, char* fmt, ...);

// ── per-function emission state ─────────────────────────────────────────────

const usz A4L_MAX_BLOCKS = 4096;
const usz A4L_MAX_SUBST = 8192;
const usz A4L_MAX_PREDS = 4096;
const usz A4L_MAX_TYPES = 8192;
const usz A4L_VAL_CAP = 192;
const usz A4L_LIST_CAP = 1024;

struct A4LBlock
{
    char*    label;
    WBuf     buf;
    bool     is_dest;
    A4Param* params;
    usz      jn;
}

const usz A4L_PHI_ARGS = 16;

struct A4LPred
{
    usz  dest;
    usz  srcblk;   // the block this edge leaves; dead blocks' edges are
                   // excluded from phi entry lists by the liveness sweep
    // one value per join parameter (the k-th arg feeds the k-th phi); a
    // join with more parameters than A4L_PHI_ARGS refuses honestly.
    // C3 reads char[A][B] as B rows of A bytes, so the capacity is the
    // FIRST dimension: vals[k] is one A4L_VAL_CAP string.
    char[A4L_VAL_CAP][A4L_PHI_ARGS] vals;
    usz                             nargs;
    char[A4L_VAL_CAP] pred;
}

struct A4LSubst
{
    // the name is COPIED: sources live in a4l_instr's stack frame, and a
    // stored pointer would dangle the moment that frame returns
    char[128] name;
    char[A4L_VAL_CAP] text;
}

struct A4LTyEnt { char* name; A4Ty ty; }

struct A4LScope
{
    A4LTyEnt* ent;
    usz*      marks;
    usz       nmarks;
    usz       n;
    bool      full;
}

struct A4LFn
{
    A4LBlock* blocks;
    usz       nblocks;
    usz       cur;
    A4LSubst* subst;
    usz       nsubst;
    usz       ntemp;    // name nonce ONLY: increments without subst writes
                        // must never open uninitialized subst slots to scan
    A4LPred*  preds;
    usz       npreds;
    A4LScope  sc;
    bool      full;
    char[192] err;
    bool      failed;
}

struct A4LSig
{
    char* name;
    A4Ty* params;
    usz   np;
    A4Ty  ret;
}

const usz A4L_MAX_SIGS = 4096;

// ── small helpers ───────────────────────────────────────────────────────────

fn ulong a4l_mask(int w)
{
    if (w >= 64) { return ~0UL; }
    return (1UL << w) - 1;
}

fn bool a4l_sign_bit(ulong bits, int w)
{
    if (w >= 64) { return (bits >> 63) != 0; }
    return ((bits >> (w - 1)) & 1) != 0;
}

fn char* a4l_llvm_ty(A4Ty t)
{
    if (t == A4Ty.A4T_I1) { return (char*)"i1"; }
    if (t == A4Ty.A4T_I8) { return (char*)"i8"; }
    if (t == A4Ty.A4T_I16) { return (char*)"i16"; }
    if (t == A4Ty.A4T_I32) { return (char*)"i32"; }
    if (t == A4Ty.A4T_I64) { return (char*)"i64"; }
    if (t == A4Ty.A4T_PTR) { return (char*)"ptr"; }
    if (t == A4Ty.A4T_F32) { return (char*)"float"; }
    if (t == A4Ty.A4T_F64) { return (char*)"double"; }
    return (char*)"?";
}

fn void a4l_fail(A4LFn* f, char* msg)
{
    if (!f.failed)
    {
        f.failed = true;
        snprintf(&f.err[0], 192, "%s", msg);
    }
}

// ── the scope stack (types of locals; the verifier's rules re-derived) ──────

fn bool a4l_scope_init(A4LFn* f)
{
    f.sc.ent = (A4LTyEnt*)malloc(A4L_MAX_TYPES * A4LTyEnt::size);
    f.sc.marks = (usz*)malloc(1024 * usz::size);
    if (f.sc.ent == null || f.sc.marks == null) { return false; }
    f.sc.n = 0;
    f.sc.nmarks = 0;
    f.sc.full = false;
    return true;
}

fn void a4l_scope_free(A4LFn* f)
{
    if (f.sc.ent != null) { free(f.sc.ent); f.sc.ent = null; }
    if (f.sc.marks != null) { free(f.sc.marks); f.sc.marks = null; }
}

fn void a4l_push(A4LFn* f)
{
    if (f.sc.nmarks >= 1024) { f.sc.full = true; return; }
    f.sc.marks[f.sc.nmarks] = f.sc.n;
    f.sc.nmarks = f.sc.nmarks + 1;
}

fn void a4l_pop(A4LFn* f)
{
    if (f.sc.nmarks > 0)
    {
        f.sc.nmarks = f.sc.nmarks - 1;
        f.sc.n = f.sc.marks[f.sc.nmarks];
    }
}

fn bool a4l_bind(A4LFn* f, char* name, A4Ty ty)
{
    if (f.sc.n >= A4L_MAX_TYPES) { f.sc.full = true; return false; }
    f.sc.ent[f.sc.n].name = name;
    f.sc.ent[f.sc.n].ty = ty;
    f.sc.n = f.sc.n + 1;
    return true;
}

fn A4Ty a4l_local_ty(A4LFn* f, char* name)
{
    for (usz k = f.sc.n; k > 0; k--)
    {
        if (air4_read::a4_streq(f.sc.ent[k - 1].name, name)) { return f.sc.ent[k - 1].ty; }
    }
    return A4Ty.A4T_NONE;
}

fn A4Ty a4l_val_ty(A4LFn* f, A4Val v)
{
    if (v.kind == A4ValKind.A4V_LIT) { return v.ty; }
    return a4l_local_ty(f, v.name);
}

// A pointer-typed value that arrived as an integer literal is rendered as
// the pointer LLVM means: 0 is `null`, any other bit pattern is an
// inttoptr of the exact bits (LLVM 20 has no int-typed pointer constants
// and no ptr casts to smuggle them through).  A float-typed operand that
// arrived as an integer literal is rendered with a `.0` so LLVM sees the
// floating constant the AIR value means.
fn void a4l_operand_val(A4Ty t, char* raw, char* out, usz cap)
{
    bool digits = raw[0] != 0;
    for (usz k = 0; k < strlen(raw); k++)
    {
        if (raw[k] < '0' || raw[k] > '9') { digits = false; }
    }
    if (t == A4Ty.A4T_PTR)
    {
        if (!digits) { snprintf(out, cap, "%s", raw); return; }
        if (raw[0] == '0' && raw[1] == 0) { snprintf(out, cap, "null"); return; }
        snprintf(out, cap, "inttoptr (i64 %s to ptr)", raw);
        return;
    }
    if ((t == A4Ty.A4T_F32 || t == A4Ty.A4T_F64) && digits)
    {
        snprintf(out, cap, "%s.0", raw);
        return;
    }
    snprintf(out, cap, "%s", raw);
}

// ── signatures ──────────────────────────────────────────────────────────────

fn A4LSig* a4l_find_sig(A4LSig* sigs, usz nsig, char* name)
{
    for (usz k = 0; k < nsig; k++)
    {
        if (air4_read::a4_streq(sigs[k].name, name)) { return &sigs[k]; }
    }
    return null;
}

// ── names and operand text ──────────────────────────────────────────────────

fn void a4l_local_name(char* out, usz cap, char* name)
{
    snprintf(out, cap, "%%\"%s\"", name);
}

fn void a4l_block_label(char* out, usz cap, usz idx)
{
    // BARE text: a label DEFINITION is `air4.blk0:` (no sigil) while a
    // REFERENCE is `%air4.blk0` — callers add the spelling they need.
    // Unquoted: LLVM accepts [a-zA-Z$._0-9]* labels, and `.` keeps these
    // unreachable from any AIR binding spelling the front end produces.
    snprintf(out, cap, "air4.blk%llu", (ulong)idx);
}

fn void a4l_temp_name(char* out, usz cap, char* kind, usz n)
{
    snprintf(out, cap, "%%\"air4.ll.%s%llu\"", kind, (ulong)n);
}

fn void a4l_val(A4LFn* f, A4Val v, char* out, usz cap)
{
    if (v.kind == A4ValKind.A4V_LIT)
    {
        if (v.is_dec) { snprintf(out, cap, "%s", v.dec_text != null ? v.dec_text : "0.0"); }
        else { snprintf(out, cap, "%llu", v.bits); }
        return;
    }
    for (usz k = 0; k < f.nsubst; k++)
    {
        if (air4_read::a4_streq(&f.subst[k].name[0], v.name))
        {
            snprintf(out, cap, "%s", &f.subst[k].text[0]);
            return;
        }
    }
    a4l_local_name(out, cap, v.name);
}

fn void a4l_subst_add(A4LFn* f, char* name, char* text)
{
    if (f.nsubst >= A4L_MAX_SUBST) { f.full = true; return; }
    snprintf(&f.subst[f.nsubst].name[0], 128, "%s", name);
    snprintf(&f.subst[f.nsubst].text[0], A4L_VAL_CAP, "%s", text);
    f.nsubst = f.nsubst + 1;
}

// Append `<type> <value>` (or `<sep><type> <value>` when the list is not
// empty) — the shape of every LLVM call argument list.
fn void a4l_typed_arg(A4LFn* f, A4Val v, char* list, usz cap, bool first)
{
    char[A4L_VAL_CAP] vt;
    a4l_val(f, v, &vt[0], A4L_VAL_CAP);
    char[A4L_VAL_CAP] pv;
    a4l_operand_val(a4l_val_ty(f, v), &vt[0], &pv[0], A4L_VAL_CAP);
    char[64] tname;
    snprintf(&tname[0], 64, "%s", a4l_llvm_ty(a4l_val_ty(f, v)));
    usz pos = strlen(&list[0]);
    if (!first && pos + 2 < cap) { list[pos] = ','; list[pos + 1] = ' '; pos = pos + 2; }
    for (usz k = 0; k < strlen(&tname[0]) && pos + 1 < cap; k++) { list[pos] = tname[k]; pos = pos + 1; }
    if (pos < cap) { list[pos] = ' '; pos = pos + 1; }
    for (usz k = 0; k < strlen(&pv[0]) && pos + 1 < cap; k++) { list[pos] = pv[k]; pos = pos + 1; }
    if (pos < cap) { list[pos] = 0; }
}

// ── block management ────────────────────────────────────────────────────────

fn usz a4l_new_block(A4LFn* f, char* label)
{
    if (f.nblocks >= A4L_MAX_BLOCKS)
    {
        // refusing beats emitting: an OOB block index would corrupt the walk
        a4l_fail(f, (char*)"too many basic blocks in one function for the LLVM emitter");
        return 0;
    }
    usz idx = f.nblocks;
    f.blocks[idx].label = label;
    f.blocks[idx].buf.data = null;
    f.blocks[idx].buf.len = 0;
    f.blocks[idx].buf.cap = 0;
    f.blocks[idx].buf.oom = false;
    f.blocks[idx].is_dest = false;
    f.blocks[idx].params = null;
    f.blocks[idx].jn = 0;
    f.nblocks = f.nblocks + 1;
    return idx;
}

fn usz a4l_dest_block(A4LFn* f, char* dest)
{
    for (usz k = 0; k < f.nblocks; k++)
    {
        if (f.blocks[k].is_dest && air4_read::a4_streq(f.blocks[k].label, dest)) { return k; }
    }
    return ~0UL;
}

// ── result types (the verifier's rules, without diagnostics) ────────────────

fn A4Ty a4l_instr_ty(A4LFn* f, A4Instr* in, A4LSig* sigs, usz nsig)
{
    A4Op op = in.op;
    if (air4_read::a4op_binary_int(op) || op == A4Op.A4O_FDIV)
    {
        if (in.nargs != 2) { return A4Ty.A4T_NONE; }
        return a4l_val_ty(f, in.args[0]);
    }
    if (air4_read::a4op_compare(op))
    {
        return A4Ty.A4T_I1;
    }
    if (air4_read::a4op_cvt(op) || op == A4Op.A4O_CALLI ||
        op == A4Op.A4O_LOAD || op == A4Op.A4O_VLOAD)
    {
        return in.ann;
    }
    if (op == A4Op.A4O_STACK || op == A4Op.A4O_ADDR ||
        op == A4Op.A4O_FNPTR || op == A4Op.A4O_GPTR)
    {
        return A4Ty.A4T_PTR;
    }
    if (op == A4Op.A4O_STORE || op == A4Op.A4O_VSTORE)
    {
        if (in.nargs != 2) { return A4Ty.A4T_NONE; }
        return a4l_val_ty(f, in.args[1]);
    }
    if (op == A4Op.A4O_CALL)
    {
        A4LSig* s = a4l_find_sig(sigs, nsig, in.callee);
        if (s == null) { return A4Ty.A4T_NONE; }
        return s.ret;
    }
    if (op == A4Op.A4O_SELECT)
    {
        if (in.nargs != 3) { return A4Ty.A4T_NONE; }
        return a4l_val_ty(f, in.args[1]);
    }
    return A4Ty.A4T_NONE;   // asm is refused before this runs
}

// ── the per-instruction lowering ────────────────────────────────────────────

fn void a4l_widen_to_i64(A4LFn* f, A4Val v, char* vtext, char* wtext, usz cap)
{
    if (v.kind == A4ValKind.A4V_LIT) { snprintf(wtext, cap, "%llu", v.bits); return; }
    A4Ty t = a4l_val_ty(f, v);
    int w = air4_read::a4_ty_width(t);
    if (w == 64) { snprintf(wtext, cap, "%s", vtext); return; }
    char[192] wq;
    a4l_temp_name(&wq[0], 192, "w", f.ntemp);
    char[64] wname;
    snprintf(&wname[0], 64, "air4.ll.w%llu", (ulong)f.ntemp);
    f.ntemp = f.ntemp + 1;
    WBuf* b = &f.blocks[f.cur].buf;
    air4_write::wbuf_add(b, "  ");
    air4_write::wbuf_add(b, &wq[0]);
    air4_write::wbuf_add(b, " = zext ");
    air4_write::wbuf_add(b, a4l_llvm_ty(t));
    air4_write::wbuf_ch(b, ' ');
    air4_write::wbuf_add(b, vtext);
    air4_write::wbuf_add(b, " to i64\n");
    snprintf(wtext, cap, "%s", &wq[0]);
    (void)wname;
}

fn void a4l_instr(A4LFn* f, A4Instr* in, A4LSig* sigs, usz nsig)
{
    if (f.failed || f.full) { return; }
    WBuf* b = &f.blocks[f.cur].buf;
    char[A4L_VAL_CAP] t0;
    char[A4L_VAL_CAP] t1;
    char[A4L_VAL_CAP] t2;
    t0[0] = 0;
    t1[0] = 0;
    t2[0] = 0;
    // fnptr/gptr carry no operands; call may carry none
    if (in.nargs > 0 && in.args != null)
    {
        a4l_val(f, in.args[0], &t0[0], A4L_VAL_CAP);
        if (in.nargs > 1) { a4l_val(f, in.args[1], &t1[0], A4L_VAL_CAP); }
        if (in.nargs > 2) { a4l_val(f, in.args[2], &t2[0], A4L_VAL_CAP); }
    }
    A4Op op = in.op;
    if (op == A4Op.A4O_ASM)
    {
        a4l_fail(f, (char*)"asm is not lowered to LLVM IR yet (AIR's 'outputs : inputs' constraint model is not LLVM's 'outputs', 'inputs'; a constraint-translating slice lands later)");
        return;
    }
    char[128] rname;
    char[192] rquoted;
    bool has_res = in.nres == 1 && in.res[0] != null && in.op != A4Op.A4O_ASM;
    if (has_res)
    {
        snprintf(&rname[0], 128, "%s", in.res[0]);
        a4l_local_name(&rquoted[0], 192, &rname[0]);
    }
    // shifts: the saturation guards come after the plain families
    if (op == A4Op.A4O_SHL || op == A4Op.A4O_SHR || op == A4Op.A4O_SAR)
    {
        a4l_shift(f, in, &t0[0], &t1[0], has_res ? &rquoted[0] : null, has_res ? &rname[0] : null);
        return;
    }
    if (air4_read::a4op_binary_int(op))
    {
        A4Ty t = a4l_val_ty(f, in.args[0]);
        bool fl = t == A4Ty.A4T_F32 || t == A4Ty.A4T_F64;
        // LLVM names float arithmetic fadd/fsub/fmul; AIR's add/sub/mul
        // cover both families by operand type
        char* m = fl ? (char*)"fadd" : (char*)"add";
        if (op == A4Op.A4O_SUB) { m = fl ? (char*)"fsub" : (char*)"sub"; }
        else if (op == A4Op.A4O_MUL) { m = fl ? (char*)"fmul" : (char*)"mul"; }
        else if (op == A4Op.A4O_AND) { m = (char*)"and"; }
        else if (op == A4Op.A4O_OR) { m = (char*)"or"; }
        else if (op == A4Op.A4O_XOR) { m = (char*)"xor"; }
        air4_write::wbuf_add(b, "  ");
        air4_write::wbuf_add(b, &rquoted[0]);
        air4_write::wbuf_add(b, " = ");
        air4_write::wbuf_add(b, m);
        air4_write::wbuf_ch(b, ' ');
        air4_write::wbuf_add(b, a4l_llvm_ty(t));
        air4_write::wbuf_ch(b, ' ');
        char[A4L_VAL_CAP] p0;
        char[A4L_VAL_CAP] p1;
        a4l_operand_val(t, &t0[0], &p0[0], A4L_VAL_CAP);
        a4l_operand_val(t, &t1[0], &p1[0], A4L_VAL_CAP);
        air4_write::wbuf_add(b, &p0[0]);
        air4_write::wbuf_add(b, ", ");
        air4_write::wbuf_add(b, &p1[0]);
        air4_write::wbuf_add(b, "\n");
        return;
    }
    if (air4_read::a4op_compare(op))
    {
        A4Ty t = a4l_val_ty(f, in.args[0]);
        bool fl = op == A4Op.A4O_FEQ || op == A4Op.A4O_FLT || op == A4Op.A4O_FLE ||
                  (op == A4Op.A4O_EQ && (t == A4Ty.A4T_F32 || t == A4Ty.A4T_F64));
        char* m = (char*)"eq";
        if (op == A4Op.A4O_ULT) { m = (char*)"ult"; }
        else if (op == A4Op.A4O_SLT) { m = (char*)"slt"; }
        else if (fl) { m = (char*)"oeq"; }
        else if (op == A4Op.A4O_FLT) { m = (char*)"olt"; }
        else if (op == A4Op.A4O_FLE) { m = (char*)"ole"; }
        air4_write::wbuf_add(b, "  ");
        air4_write::wbuf_add(b, &rquoted[0]);
        air4_write::wbuf_add(b, fl ? " = fcmp " : " = icmp ");
        air4_write::wbuf_add(b, m);
        air4_write::wbuf_ch(b, ' ');
        air4_write::wbuf_add(b, a4l_llvm_ty(t));
        air4_write::wbuf_ch(b, ' ');
        char[A4L_VAL_CAP] p0;
        char[A4L_VAL_CAP] p1;
        a4l_operand_val(t, &t0[0], &p0[0], A4L_VAL_CAP);
        a4l_operand_val(t, &t1[0], &p1[0], A4L_VAL_CAP);
        air4_write::wbuf_add(b, &p0[0]);
        air4_write::wbuf_add(b, ", ");
        air4_write::wbuf_add(b, &p1[0]);
        air4_write::wbuf_add(b, "\n");
        return;
    }
    if (op == A4Op.A4O_FDIV)
    {
        A4Ty t = a4l_val_ty(f, in.args[0]);
        air4_write::wbuf_add(b, "  ");
        air4_write::wbuf_add(b, &rquoted[0]);
        air4_write::wbuf_add(b, " = fdiv ");
        air4_write::wbuf_add(b, a4l_llvm_ty(t));
        air4_write::wbuf_ch(b, ' ');
        char[A4L_VAL_CAP] p0;
        char[A4L_VAL_CAP] p1;
        a4l_operand_val(t, &t0[0], &p0[0], A4L_VAL_CAP);
        a4l_operand_val(t, &t1[0], &p1[0], A4L_VAL_CAP);
        air4_write::wbuf_add(b, &p0[0]);
        air4_write::wbuf_add(b, ", ");
        air4_write::wbuf_add(b, &p1[0]);
        air4_write::wbuf_add(b, "\n");
        return;
    }
    if (air4_read::a4op_cvt(op))
    {
        A4Ty t = a4l_val_ty(f, in.args[0]);
        char* m = (char*)"trunc";
        if (op == A4Op.A4O_ZEXT) { m = (char*)"zext"; }
        else if (op == A4Op.A4O_SEXT) { m = (char*)"sext"; }
        else if (op == A4Op.A4O_FPEXT) { m = (char*)"fpext"; }
        else if (op == A4Op.A4O_FPTRUNC) { m = (char*)"fptrunc"; }
        else if (op == A4Op.A4O_SITOFP) { m = (char*)"sitofp"; }
        else if (op == A4Op.A4O_UITOFP) { m = (char*)"uitofp"; }
        else if (op == A4Op.A4O_FPTOSI) { m = (char*)"fptosi"; }
        else if (op == A4Op.A4O_FPTOUI) { m = (char*)"fptoui"; }
        else if (op == A4Op.A4O_BITCAST && t == A4Ty.A4T_PTR && in.ann != A4Ty.A4T_PTR)
        {
            // LLVM 20 has no ptr bitcasts: ptr→int is ptrtoint
            m = (char*)"ptrtoint";
        }
        else if (op == A4Op.A4O_BITCAST && t != A4Ty.A4T_PTR && in.ann == A4Ty.A4T_PTR)
        {
            // int→ptr is inttoptr
            m = (char*)"inttoptr";
        }
        else if (op == A4Op.A4O_BITCAST && t == A4Ty.A4T_PTR)
        {
            // ptr→ptr under opaque pointers is the identity: substitute
            if (has_res) { a4l_subst_add(f, &rname[0], &t0[0]); }
            return;
        }
        else if (op == A4Op.A4O_BITCAST) { m = (char*)"bitcast"; }
        air4_write::wbuf_add(b, "  ");
        air4_write::wbuf_add(b, &rquoted[0]);
        air4_write::wbuf_add(b, " = ");
        air4_write::wbuf_add(b, m);
        air4_write::wbuf_ch(b, ' ');
        air4_write::wbuf_add(b, a4l_llvm_ty(t));
        air4_write::wbuf_ch(b, ' ');
        air4_write::wbuf_add(b, &t0[0]);
        air4_write::wbuf_add(b, " to ");
        air4_write::wbuf_add(b, a4l_llvm_ty(in.ann));
        air4_write::wbuf_add(b, "\n");
        return;
    }
    if (op == A4Op.A4O_LOAD || op == A4Op.A4O_VLOAD)
    {
        air4_write::wbuf_add(b, "  ");
        air4_write::wbuf_add(b, &rquoted[0]);
        air4_write::wbuf_add(b, " = load");
        if (op == A4Op.A4O_VLOAD) { air4_write::wbuf_add(b, " volatile"); }
        air4_write::wbuf_ch(b, ' ');
        air4_write::wbuf_add(b, a4l_llvm_ty(in.ann));
        air4_write::wbuf_add(b, ", ptr ");
        char[A4L_VAL_CAP] p0;
        a4l_operand_val(a4l_val_ty(f, in.args[0]), &t0[0], &p0[0], A4L_VAL_CAP);
        air4_write::wbuf_add(b, &p0[0]);
        air4_write::wbuf_add(b, "\n");
        return;
    }
    if (op == A4Op.A4O_STACK)
    {
        char[A4L_VAL_CAP] wtext;
        a4l_widen_to_i64(f, in.args[0], &t0[0], &wtext[0], A4L_VAL_CAP);
        air4_write::wbuf_add(b, "  ");
        air4_write::wbuf_add(b, &rquoted[0]);
        air4_write::wbuf_add(b, " = alloca i8, i64 ");
        air4_write::wbuf_add(b, &wtext[0]);
        air4_write::wbuf_add(b, "\n");
        return;
    }
    if (op == A4Op.A4O_ADDR)
    {
        char[A4L_VAL_CAP] wtext;
        a4l_widen_to_i64(f, in.args[1], &t1[0], &wtext[0], A4L_VAL_CAP);
        air4_write::wbuf_add(b, "  ");
        air4_write::wbuf_add(b, &rquoted[0]);
        air4_write::wbuf_add(b, " = getelementptr i8, ptr ");
        char[A4L_VAL_CAP] p0;
        a4l_operand_val(a4l_val_ty(f, in.args[0]), &t0[0], &p0[0], A4L_VAL_CAP);
        air4_write::wbuf_add(b, &p0[0]);
        air4_write::wbuf_add(b, ", i64 ");
        air4_write::wbuf_add(b, &wtext[0]);
        air4_write::wbuf_add(b, "\n");
        return;
    }
    if (op == A4Op.A4O_STORE || op == A4Op.A4O_VSTORE)
    {
        air4_write::wbuf_add(b, "  store");
        if (op == A4Op.A4O_VSTORE) { air4_write::wbuf_add(b, " volatile"); }
        air4_write::wbuf_ch(b, ' ');
        char[A4L_VAL_CAP] p0;
        char[A4L_VAL_CAP] p1;
        a4l_operand_val(a4l_val_ty(f, in.args[0]), &t0[0], &p0[0], A4L_VAL_CAP);
        a4l_operand_val(a4l_val_ty(f, in.args[1]), &t1[0], &p1[0], A4L_VAL_CAP);
        air4_write::wbuf_add(b, a4l_llvm_ty(a4l_val_ty(f, in.args[1])));
        air4_write::wbuf_ch(b, ' ');
        air4_write::wbuf_add(b, &p1[0]);
        air4_write::wbuf_add(b, ", ptr ");
        air4_write::wbuf_add(b, &p0[0]);
        air4_write::wbuf_add(b, "\n");
        if (has_res) { a4l_subst_add(f, &rname[0], &t1[0]); }
        return;
    }
    if (op == A4Op.A4O_CALL)
    {
        A4LSig* s = a4l_find_sig(sigs, nsig, in.callee);
        if (s == null) { a4l_fail(f, (char*)"call target is not declared in this module"); return; }
        char[A4L_LIST_CAP] list;
        list[0] = 0;
        for (usz k = 0; k < in.nargs; k++)
        {
            // fixed prefix: the declared types; a variadic tail: the values'
            // own types, narrowed ones promoted to i32 (C ABI, unsigned
            // until the signedness slice carries the sign)
            if (k < s.np)
            {
                char[A4L_VAL_CAP] vt;
                a4l_val(f, in.args[k], &vt[0], A4L_VAL_CAP);
                char[A4L_VAL_CAP] pv;
                a4l_operand_val(s.params[k], &vt[0], &pv[0], A4L_VAL_CAP);
                usz pos = strlen(&list[0]);
                if (k > 0 && pos + 2 < A4L_LIST_CAP) { list[pos] = ','; list[pos + 1] = ' '; pos = pos + 2; }
                for (usz j = 0; j < strlen(a4l_llvm_ty(s.params[k])) && pos + 1 < A4L_LIST_CAP; j++)
                {
                    list[pos] = a4l_llvm_ty(s.params[k])[j];
                    pos = pos + 1;
                }
                if (pos < A4L_LIST_CAP) { list[pos] = ' '; pos = pos + 1; }
                for (usz j = 0; j < strlen(&pv[0]) && pos + 1 < A4L_LIST_CAP; j++) { list[pos] = pv[j]; pos = pos + 1; }
                if (pos < A4L_LIST_CAP) { list[pos] = 0; }
            }
            else
            {
                A4Ty at = a4l_val_ty(f, in.args[k]);
                if (air4_read::a4_ty_is_int(at) && air4_read::a4_ty_width(at) < 32)
                {
                    // promote to i32: zero-extend (bit pattern), then the arg
                    char[A4L_VAL_CAP] vk;
                    a4l_val(f, in.args[k], &vk[0], A4L_VAL_CAP);
                    char[192] wq;
                    a4l_temp_name(&wq[0], 192, "va", f.ntemp);
                    f.ntemp = f.ntemp + 1;
                    WBuf* bb = &f.blocks[f.cur].buf;
                    air4_write::wbuf_add(bb, "  ");
                    air4_write::wbuf_add(bb, &wq[0]);
                    air4_write::wbuf_add(bb, " = zext ");
                    air4_write::wbuf_add(bb, a4l_llvm_ty(at));
                    air4_write::wbuf_ch(bb, ' ');
                    air4_write::wbuf_add(bb, &vk[0]);
                    air4_write::wbuf_add(bb, " to i32\n");
                    // the promoted temp rides the list in place of the value
                    char[A4L_VAL_CAP] vt;
                    snprintf(&vt[0], A4L_VAL_CAP, "%s", &wq[0]);
                    usz pos = strlen(&list[0]);
                    if (k > 0 && pos + 2 < A4L_LIST_CAP) { list[pos] = ','; list[pos + 1] = ' '; pos = pos + 2; }
                    for (usz j = 0; j < 4 && pos + 1 < A4L_LIST_CAP; j++) { list[pos] = "i32 "[j]; pos = pos + 1; }
                    for (usz j = 0; j < strlen(&vt[0]) && pos + 1 < A4L_LIST_CAP; j++) { list[pos] = vt[j]; pos = pos + 1; }
                    if (pos < A4L_LIST_CAP) { list[pos] = 0; }
                }
                else
                {
                    a4l_typed_arg(f, in.args[k], &list[0], A4L_LIST_CAP, k == 0);
                }
            }
        }
        air4_write::wbuf_add(b, "  ");
        air4_write::wbuf_add(b, &rquoted[0]);
        air4_write::wbuf_add(b, " = call ");
        air4_write::wbuf_add(b, a4l_llvm_ty(s.ret));
        air4_write::wbuf_add(b, " @");
        air4_write::wbuf_add(b, in.callee);
        air4_write::wbuf_ch(b, '(');
        air4_write::wbuf_add(b, &list[0]);
        air4_write::wbuf_add(b, ")\n");
        return;
    }
    if (op == A4Op.A4O_CALLI)
    {
        char[A4L_LIST_CAP] list;
        list[0] = 0;
        for (usz k = 1; k < in.nargs; k++)
        {
            a4l_typed_arg(f, in.args[k], &list[0], A4L_LIST_CAP, k == 1);
        }
        air4_write::wbuf_add(b, "  ");
        air4_write::wbuf_add(b, &rquoted[0]);
        air4_write::wbuf_add(b, " = call ");
        air4_write::wbuf_add(b, a4l_llvm_ty(in.ann));
        air4_write::wbuf_ch(b, ' ');   // LLVM 20 opaque pointers: the callee
        // value rides bare (`call i64 %fp(...)`); fnptr/gptr substitutions
        // turned some of these into direct `@name` calls
        air4_write::wbuf_add(b, &t0[0]);
        air4_write::wbuf_ch(b, '(');
        air4_write::wbuf_add(b, &list[0]);
        air4_write::wbuf_add(b, ")\n");
        return;
    }
    if (op == A4Op.A4O_FNPTR || op == A4Op.A4O_GPTR)
    {
        char[160] at;
        snprintf(&at[0], 160, "@%s", in.callee);
        a4l_subst_add(f, &rname[0], &at[0]);
        return;
    }
    if (op == A4Op.A4O_SELECT)
    {
        A4Ty t = a4l_val_ty(f, in.args[1]);
        air4_write::wbuf_add(b, "  ");
        air4_write::wbuf_add(b, &rquoted[0]);
        air4_write::wbuf_add(b, " = select i1 ");
        air4_write::wbuf_add(b, &t0[0]);
        air4_write::wbuf_add(b, ", ");
        air4_write::wbuf_add(b, a4l_llvm_ty(t));
        air4_write::wbuf_ch(b, ' ');
        char[A4L_VAL_CAP] p1;
        char[A4L_VAL_CAP] p2;
        a4l_operand_val(t, &t1[0], &p1[0], A4L_VAL_CAP);
        a4l_operand_val(t, &t2[0], &p2[0], A4L_VAL_CAP);
        air4_write::wbuf_add(b, &p1[0]);
        air4_write::wbuf_add(b, ", ");
        air4_write::wbuf_add(b, a4l_llvm_ty(t));
        air4_write::wbuf_ch(b, ' ');
        air4_write::wbuf_add(b, &p2[0]);
        air4_write::wbuf_add(b, "\n");
        return;
    }
    a4l_fail(f, (char*)"unhandled operation class in the LLVM emitter");
}

// ── shifts (saturation is AIR semantics; LLVM's unguarded shift is poison) ──

fn void a4l_shift(A4LFn* f, A4Instr* in, char* xtext, char* amtext, char* rquoted, char* rname)
{
    WBuf* b = &f.blocks[f.cur].buf;
    A4Ty xt = a4l_val_ty(f, in.args[0]);
    int w = air4_read::a4_ty_width(xt);
    char* m = (char*)"shl";
    if (in.op == A4Op.A4O_SHR) { m = (char*)"lshr"; }
    else if (in.op == A4Op.A4O_SAR) { m = (char*)"ashr"; }
    A4Val amt = in.args[1];
    if (amt.kind == A4ValKind.A4V_LIT && amt.bits < (ulong)w)
    {
        air4_write::wbuf_add(b, "  ");
        air4_write::wbuf_add(b, rquoted);
        air4_write::wbuf_add(b, " = ");
        air4_write::wbuf_add(b, m);
        air4_write::wbuf_ch(b, ' ');
        air4_write::wbuf_add(b, a4l_llvm_ty(xt));
        air4_write::wbuf_ch(b, ' ');
        air4_write::wbuf_add(b, xtext);
        air4_write::wbuf_add(b, ", ");
        air4_write::wbuf_add(b, amtext);
        air4_write::wbuf_add(b, "\n");
        return;
    }
    if (amt.kind == A4ValKind.A4V_LIT)
    {
        // the value AIR denotes: 0, or the sign fill for sar
        if (in.op == A4Op.A4O_SAR)
        {
            A4Val xv = in.args[0];
            if (xv.kind == A4ValKind.A4V_LIT)
            {
                char[32] subst;
                snprintf(&subst[0], 32, "%llu",
                         a4l_sign_bit(xv.bits, w) ? a4l_mask(w) : 0UL);
                a4l_subst_add(f, rname, &subst[0]);
                return;
            }
            // sign fill of a non-literal x: ashr(x, w-1) — no guard needed
            char[32] wn2;
            snprintf(&wn2[0], 32, "%d", w - 1);
            air4_write::wbuf_add(b, "  ");
            air4_write::wbuf_add(b, rquoted);
            air4_write::wbuf_add(b, " = ashr ");
            air4_write::wbuf_add(b, a4l_llvm_ty(xt));
            air4_write::wbuf_ch(b, ' ');
            air4_write::wbuf_add(b, xtext);
            air4_write::wbuf_add(b, ", ");
            air4_write::wbuf_add(b, &wn2[0]);
            air4_write::wbuf_add(b, "\n");
            return;
        }
        a4l_subst_add(f, rname, (char*)"0");
        return;
    }
    // non-literal amount: guard with icmp ult + select
    char[192] gq;
    a4l_temp_name(&gq[0], 192, "g", f.ntemp);
    f.ntemp = f.ntemp + 1;
    char[192] rawq;
    a4l_temp_name(&rawq[0], 192, "s", f.ntemp);
    f.ntemp = f.ntemp + 1;
    air4_write::wbuf_add(b, "  ");
    air4_write::wbuf_add(b, &gq[0]);
    air4_write::wbuf_add(b, " = icmp ult ");
    air4_write::wbuf_add(b, a4l_llvm_ty(a4l_val_ty(f, amt)));
    air4_write::wbuf_ch(b, ' ');
    air4_write::wbuf_add(b, amtext);
    char[32] wn;
    snprintf(&wn[0], 32, ", %d", w);
    air4_write::wbuf_add(b, &wn[0]);
    air4_write::wbuf_add(b, "\n  ");
    air4_write::wbuf_add(b, &rawq[0]);
    air4_write::wbuf_add(b, " = ");
    air4_write::wbuf_add(b, m);
    air4_write::wbuf_ch(b, ' ');
    air4_write::wbuf_add(b, a4l_llvm_ty(xt));
    air4_write::wbuf_ch(b, ' ');
    air4_write::wbuf_add(b, xtext);
    air4_write::wbuf_add(b, ", ");
    air4_write::wbuf_add(b, amtext);
    air4_write::wbuf_add(b, "\n  ");
    air4_write::wbuf_add(b, rquoted);
    air4_write::wbuf_add(b, " = select i1 ");
    air4_write::wbuf_add(b, &gq[0]);
    air4_write::wbuf_add(b, ", ");
    air4_write::wbuf_add(b, a4l_llvm_ty(xt));
    air4_write::wbuf_ch(b, ' ');
    air4_write::wbuf_add(b, &rawq[0]);
    air4_write::wbuf_add(b, ", ");
    air4_write::wbuf_add(b, a4l_llvm_ty(xt));
    air4_write::wbuf_ch(b, ' ');
    if (in.op == A4Op.A4O_SAR)
    {
        char[32] wn2;
        snprintf(&wn2[0], 32, "%d", w - 1);
        air4_write::wbuf_add(b, &wn2[0]);   // the sign fill: ashr(x, w-1)
    }
    else
    {
        air4_write::wbuf_add(b, "0");
    }
    air4_write::wbuf_add(b, "\n");
}

// ── the body walk ───────────────────────────────────────────────────────────

// Emit the branch to a join block and record this block as its predecessor
// with the values the join's phis receive.
fn void a4l_transfer(A4LFn* f, usz dest, A4Val* args, usz nargs, WBuf* b)
{
    if (nargs > A4L_PHI_ARGS) { f.full = true; return; }
    air4_write::wbuf_add(b, "  br label %");
    char[192] dl;
    a4l_block_label(&dl[0], 192, dest);
    air4_write::wbuf_add(b, &dl[0]);
    air4_write::wbuf_add(b, "\n");
    if (f.npreds < A4L_MAX_PREDS)
    {
        f.preds[f.npreds].dest = dest;
        f.preds[f.npreds].srcblk = f.cur;
        f.preds[f.npreds].nargs = nargs;
        for (usz k = 0; k < nargs; k++)
        {
            // phi entries carry bare values (typed by the phi itself)
            char[A4L_VAL_CAP] vt;
            a4l_val(f, args[k], &vt[0], A4L_VAL_CAP);
            A4Ty pty = k < f.blocks[dest].jn ? f.blocks[dest].params[k].ty : A4Ty.A4T_NONE;
            char[A4L_VAL_CAP] pv;
            a4l_operand_val(pty, &vt[0], &pv[0], A4L_VAL_CAP);
            snprintf(&f.preds[f.npreds].vals[k][0], A4L_VAL_CAP, "%s", &pv[0]);
        }
        char[192] cl;
        a4l_block_label(&cl[0], 192, f.cur);
        snprintf(&f.preds[f.npreds].pred[0], A4L_VAL_CAP, "%%%s", &cl[0]);
        f.npreds = f.npreds + 1;
    }
    else { f.full = true; }
}

fn void a4l_end(A4LFn* f, A4End* e, A4LSig* sigs, usz nsig)
{
    if (f.failed || f.full) { return; }
    WBuf* b = &f.blocks[f.cur].buf;
    if (e.tag == A4EndTag.A4E_CUT)
    {
        // a cut targets EITHER the function's epilogue name (ret) or an
        // opened join (a transfer: br + the phi argument it carries)
        usz dest = a4l_dest_block(f, e.dest);
        if (dest != ~0UL)
        {
            a4l_transfer(f, dest, &e.cutval, 1, b);
            return;
        }
        char[A4L_VAL_CAP] vt;
        a4l_val(f, e.cutval, &vt[0], A4L_VAL_CAP);
        char[A4L_VAL_CAP] pv;
        a4l_operand_val(a4l_val_ty(f, e.cutval), &vt[0], &pv[0], A4L_VAL_CAP);
        air4_write::wbuf_add(b, "  ret ");
        air4_write::wbuf_add(b, a4l_llvm_ty(a4l_val_ty(f, e.cutval)));
        air4_write::wbuf_ch(b, ' ');
        air4_write::wbuf_add(b, &pv[0]);
        air4_write::wbuf_add(b, "\n");
        return;
    }
    if (e.tag == A4EndTag.A4E_TRAP)
    {
        air4_write::wbuf_add(b, "  unreachable\n");
        return;
    }
    if (e.tag == A4EndTag.A4E_JUMP)
    {
        usz dest = a4l_dest_block(f, e.dest);
        if (dest == ~0UL) { a4l_fail(f, (char*)"jump to a join this walk has not opened"); return; }
        a4l_transfer(f, dest, e.args, e.nargs, b);
        return;
    }
    if (e.tag == A4EndTag.A4E_IF)
    {
        char[A4L_VAL_CAP] vt;
        a4l_val(f, e.cutval, &vt[0], A4L_VAL_CAP);
        usz t1 = a4l_new_block(f, (char*)"then");
        usz t2 = a4l_new_block(f, (char*)"else");
        char[192] l1;
        char[192] l2;
        a4l_block_label(&l1[0], 192, t1);
        a4l_block_label(&l2[0], 192, t2);
        air4_write::wbuf_add(b, "  br i1 ");
        air4_write::wbuf_add(b, &vt[0]);
        air4_write::wbuf_add(b, ", label %");
        air4_write::wbuf_add(b, &l1[0]);
        air4_write::wbuf_add(b, ", label %");
        air4_write::wbuf_add(b, &l2[0]);
        air4_write::wbuf_add(b, "\n");
        // the branch itself is two valueless edges; they keep the arms
        // alive in the liveness sweep and never contribute phi entries
        if (f.npreds + 1 < A4L_MAX_PREDS)
        {
            f.preds[f.npreds].dest = t1;
            f.preds[f.npreds].srcblk = f.cur;
            f.preds[f.npreds].nargs = 0;
            f.preds[f.npreds].pred[0] = 0;
            f.npreds = f.npreds + 1;
            f.preds[f.npreds].dest = t2;
            f.preds[f.npreds].srcblk = f.cur;
            f.preds[f.npreds].nargs = 0;
            f.preds[f.npreds].pred[0] = 0;
            f.npreds = f.npreds + 1;
        }
        else { f.full = true; }
        usz save = f.cur;
        f.cur = t1;
        a4l_body(f, e.first, sigs, nsig);
        f.cur = t2;
        a4l_body(f, e.second, sigs, nsig);
        f.cur = save;
        return;
    }
    if (e.tag == A4EndTag.A4E_JOIN)
    {
        usz d = a4l_new_block(f, e.dest);
        f.blocks[d].is_dest = true;
        f.blocks[d].params = e.jparams;
        f.blocks[d].jn = e.jn;
        // K: the continuation the jumps enter
        usz save = f.cur;
        f.cur = d;
        a4l_push(f);
        for (usz k = 0; k < e.jn; k++) { a4l_bind(f, e.jparams[k].name, e.jparams[k].ty); }
        a4l_body(f, e.first, sigs, nsig);
        a4l_pop(f);
        // C: execution continues here, in the PARENT's block
        f.cur = save;
        a4l_push(f);
        a4l_body(f, e.second, sigs, nsig);
        a4l_pop(f);
        f.cur = save;
        return;
    }
    a4l_fail(f, (char*)"unhandled end command in the LLVM emitter");
}

fn void a4l_body(A4LFn* f, A4Body* body, A4LSig* sigs, usz nsig)
{
    if (f.failed || f.full) { return; }
    for (usz k = 0; k < body.nb; k++)
    {
        A4Instr* in = body.b[k];
        // the scope learns the binding's type BEFORE the emission walks
        // nested joins (their params shadow nothing; no shadowing anywhere)
        A4Ty rt = a4l_instr_ty(f, in, sigs, nsig);
        if (rt == A4Ty.A4T_NONE && in.op != A4Op.A4O_ASM)
        {
            a4l_fail(f, (char*)"could not type a binding for LLVM lowering");
            return;
        }
        if (in.nres == 1 && in.res[0] != null) { a4l_bind(f, in.res[0], rt); }
        a4l_instr(f, in, sigs, nsig);
        if (f.failed) { return; }
    }
    a4l_end(f, body.end, sigs, nsig);
}

// ── one function ────────────────────────────────────────────────────────────

fn void a4l_function(A4Module* m, A4Def* d, A4LSig* sigs, usz nsig, WBuf* out, A4LFn* f)
{
    (void)m;
    f.blocks = (A4LBlock*)malloc(A4L_MAX_BLOCKS * A4LBlock::size);
    f.subst = (A4LSubst*)malloc(A4L_MAX_SUBST * A4LSubst::size);
    f.preds = (A4LPred*)malloc(A4L_MAX_PREDS * A4LPred::size);
    f.nblocks = 0;
    f.nsubst = 0;
    f.ntemp = 0;
    f.npreds = 0;
    f.full = false;
    f.failed = false;
    f.err[0] = 0;
    if (f.blocks == null || f.subst == null || f.preds == null || !a4l_scope_init(f))
    {
        a4l_fail(f, (char*)"out of memory in the LLVM emitter");
        return;
    }
    usz entry = a4l_new_block(f, (char*)"entry");
    f.cur = entry;
    a4l_push(f);
    for (usz k = 0; k < d.np; k++) { a4l_bind(f, d.params[k].name, d.params[k].ty); }
    a4l_body(f, d.body, sigs, nsig);
    a4l_pop(f);
    if (f.failed) { return; }
    // signature
    air4_write::wbuf_add(out, "define ");
    if (!d.pub) { air4_write::wbuf_add(out, "internal "); }
    air4_write::wbuf_add(out, a4l_llvm_ty(d.ret));
    air4_write::wbuf_add(out, " @");
    air4_write::wbuf_add(out, d.name);
    air4_write::wbuf_ch(out, '(');
    for (usz k = 0; k < d.np; k++)
    {
        if (k > 0) { air4_write::wbuf_add(out, ", "); }
        air4_write::wbuf_add(out, a4l_llvm_ty(d.params[k].ty));
        air4_write::wbuf_ch(out, ' ');
        char[192] pn;
        a4l_local_name(&pn[0], 192, d.params[k].name);
        air4_write::wbuf_add(out, &pn[0]);
    }
    air4_write::wbuf_add(out, ") {\n");
    // liveness sweep: the entry (block 0) seeds a fixpoint over the edge
    // table; a block nothing reaches is dead code — its contents (and any
    // phi edges leaving it) are suppressed, honestly and transitively
    bool* live = (bool*)malloc(f.nblocks > 0 ? f.nblocks * (usz)1 : (usz)1);
    if (live == null)
    {
        f.full = true;
        a4l_scope_free(f);
        air4_write::wbuf_add(out, "}\n\n");
        return;
    }
    for (usz k = 0; k < f.nblocks; k++) { live[k] = false; }
    if (f.nblocks > 0) { live[0] = true; }
    bool grown = true;
    while (grown)
    {
        grown = false;
        for (usz p = 0; p < f.npreds; p++)
        {
            if (live[f.preds[p].srcblk] && !live[f.preds[p].dest])
            {
                live[f.preds[p].dest] = true;
                grown = true;
            }
        }
    }
    // blocks: label, phis for join destinations, contents
    for (usz k = 0; k < f.nblocks; k++)
    {
        A4LBlock* blk = &f.blocks[k];
        char[192] bl;
        a4l_block_label(&bl[0], 192, k);
        air4_write::wbuf_add(out, &bl[0]);
        air4_write::wbuf_add(out, ":\n");
        if (!live[k] || (blk.is_dest && blk.jn > 0))
        {
            // phi entries: one per LIVE registered predecessor; a join
            // nothing jumps to, or a block nothing reaches, is dead code
            usz count = 0;
            for (usz p = 0; p < f.npreds; p++)
            {
                if (f.preds[p].dest == k && live[f.preds[p].srcblk]) { count = count + 1; }
            }
            if (!live[k] || count == 0)
            {
                air4_write::wbuf_add(out, "  unreachable\n");
                air4_write::wbuf_ch(out, '\n');
                continue;
            }
            else
            {
                for (usz j = 0; j < blk.jn; j++)
                {
                    char[192] pn;
                    a4l_local_name(&pn[0], 192, blk.params[j].name);
                    air4_write::wbuf_add(out, "  ");
                    air4_write::wbuf_add(out, &pn[0]);
                    air4_write::wbuf_add(out, " = phi ");
                    air4_write::wbuf_add(out, a4l_llvm_ty(blk.params[j].ty));
                    air4_write::wbuf_ch(out, ' ');
                    bool first = true;
                    for (usz p = 0; p < f.npreds; p++)
                    {
                        if (f.preds[p].dest != k) { continue; }
                        if (!live[f.preds[p].srcblk]) { continue; }
                        if (j >= f.preds[p].nargs) { continue; }
                        if (!first) { air4_write::wbuf_add(out, ", "); }
                        air4_write::wbuf_add(out, "[ ");
                        air4_write::wbuf_add(out, &f.preds[p].vals[j][0]);
                        air4_write::wbuf_add(out, ", ");
                        air4_write::wbuf_add(out, &f.preds[p].pred[0]);
                        air4_write::wbuf_add(out, " ]");
                        first = false;
                    }
                    air4_write::wbuf_add(out, "\n");
                }
            }
        }
        // exact-length copy: WBuf data is not null-terminated at len, so a
        // strlen-based add would walk into uninitialized heap bytes
        air4_write::wbuf_addn(out, blk.buf.data != null ? blk.buf.data : (char*)"", blk.buf.len);
        if (blk.buf.oom) { f.full = true; }
        air4_write::wbuf_ch(out, '\n');
    }
    air4_write::wbuf_add(out, "}\n\n");
    free(live);
    a4l_scope_free(f);
    for (usz k = 0; k < f.nblocks; k++) { air4_write::air4_write_free(&f.blocks[k].buf); }
    free(f.blocks);
    free(f.subst);
    free(f.preds);
    f.blocks = null;
    f.subst = null;
    f.preds = null;
}

// ── the module ──────────────────────────────────────────────────────────────

fn void a4l_blob_bytes(WBuf* out, char* s, usz n)
{
    for (usz k = 0; k < n; k++)
    {
        char[8] hex;
        snprintf(&hex[0], 8, "\\%02X", (int)s[k] & 0xFF);
        air4_write::wbuf_add(out, &hex[0]);
    }
}

// The one entry: emit `m` as LLVM IR text onto `out`. On refusal the first
// diagnostic is copied into `err` (never null-terminated past cap) and false
// comes back; nothing was written that should be published.
fn bool air4_llvm_module(A4Module* m, WBuf* out, char* err, usz errcap)
{
    out.data = null;
    out.len = 0;
    out.cap = 0;
    out.oom = false;
    // signatures once for the whole module
    A4LSig* sigs = null;
    usz nsig = m.ndef + m.next_;
    if (nsig > 0)
    {
        sigs = (A4LSig*)malloc(nsig * A4LSig::size);
        if (sigs == null) { snprintf(err, errcap, "out of memory"); return false; }
        usz at = 0;
        for (usz k = 0; k < m.ndef; k++)
        {
            A4Def* d = m.defs[k];
            sigs[at].name = d.name;
            sigs[at].np = d.np;
            sigs[at].ret = d.ret;
            sigs[at].params = (A4Ty*)malloc((d.np > 0 ? d.np : 1) * A4Ty::size);
            if (sigs[at].params == null) { snprintf(err, errcap, "out of memory"); return false; }
            for (usz j = 0; j < d.np; j++) { sigs[at].params[j] = d.params[j].ty; }
            at = at + 1;
        }
        for (usz k = 0; k < m.next_; k++)
        {
            A4Extern* x = m.exts[k];
            sigs[at].name = x.name;
            sigs[at].np = x.np;
            sigs[at].ret = x.ret;
            sigs[at].params = (A4Ty*)malloc((x.np > 0 ? x.np : 1) * A4Ty::size);
            if (sigs[at].params == null) { snprintf(err, errcap, "out of memory"); return false; }
            for (usz j = 0; j < x.np; j++) { sigs[at].params[j] = x.params[j].ty; }
            at = at + 1;
        }
    }
    air4_write::wbuf_add(out, "; ModuleID = '");
    air4_write::wbuf_add(out, m.name);
    air4_write::wbuf_add(out, "'\nsource_filename = \"");
    air4_write::wbuf_add(out, m.name);
    air4_write::wbuf_add(out, "\"\n\n");
    // globals: byte blobs as [N x i8] c"...", scalars bare
    for (usz k = 0; k < m.ngext; k++)
    {
        A4GExtern* gx = m.gext[k];
        air4_write::wbuf_add(out, "@");
        air4_write::wbuf_add(out, gx.name);
        air4_write::wbuf_add(out, " = external global ");
        air4_write::wbuf_add(out, a4l_llvm_ty(gx.ty));
        air4_write::wbuf_add(out, "\n");
    }
    for (usz k = 0; k < m.ngdef; k++)
    {
        A4GDef* g = m.gdefs[k];
        air4_write::wbuf_add(out, "@");
        air4_write::wbuf_add(out, g.name);
        air4_write::wbuf_add(out, " = ");
        if (!g.pub) { air4_write::wbuf_add(out, "internal "); }
        air4_write::wbuf_add(out, "global ");
        if (g.is_str)
        {
            char[32] nbuf;
            snprintf(&nbuf[0], 32, "[%llu x i8]", (ulong)g.slen);
            air4_write::wbuf_add(out, &nbuf[0]);
            air4_write::wbuf_add(out, " c\"");
            a4l_blob_bytes(out, g.sdata, g.slen);
            air4_write::wbuf_add(out, "\"");
        }
        else
        {
            air4_write::wbuf_add(out, a4l_llvm_ty(g.ty));
            air4_write::wbuf_ch(out, ' ');
            if (g.is_dec) { air4_write::wbuf_add(out, g.dec_text != null ? g.dec_text : "0.0"); }
            else
            {
                char[32] nb;
                snprintf(&nb[0], 32, "%llu", g.bits);
                air4_write::wbuf_add(out, &nb[0]);
            }
        }
        air4_write::wbuf_add(out, "\n");
    }
    if (m.ngdef > 0 || m.ngext > 0) { air4_write::wbuf_add(out, "\n"); }
    for (usz k = 0; k < m.next_; k++)
    {
        A4Extern* x = m.exts[k];
        air4_write::wbuf_add(out, "declare ");
        air4_write::wbuf_add(out, a4l_llvm_ty(x.ret));
        air4_write::wbuf_add(out, " @");
        air4_write::wbuf_add(out, x.name);
        air4_write::wbuf_ch(out, '(');
        for (usz j = 0; j < x.np; j++)
        {
            if (j > 0) { air4_write::wbuf_add(out, ", "); }
            air4_write::wbuf_add(out, a4l_llvm_ty(x.params[j].ty));
        }
        if (x.variadic)
        {
            if (x.np > 0) { air4_write::wbuf_add(out, ", "); }
            air4_write::wbuf_add(out, "...");
        }
        air4_write::wbuf_add(out, ")\n");
    }
    if (m.next_ > 0) { air4_write::wbuf_add(out, "\n"); }
    bool ok = true;
    A4LFn f;
    for (usz k = 0; k < m.ndef; k++)
    {
        a4l_function(m, m.defs[k], sigs, nsig, out, &f);
        if (f.failed)
        {
            snprintf(err, errcap, "%s", &f.err[0]);
            ok = false;
        }
        if (f.full)
        {
            snprintf(err, errcap, "an emission table ran out of capacity");
            ok = false;
        }
    }
    for (usz k = 0; k < nsig && sigs != null; k++) { free(sigs[k].params); }
    if (sigs != null) { free(sigs); }
    if (out.oom) { snprintf(err, errcap, "out of memory writing LLVM IR"); ok = false; }
    if (!ok) { air4_write::air4_write_free(out); }
    return ok;
}
