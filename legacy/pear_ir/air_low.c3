// ============================================================================
// air_low.c3 -- typed lowering: resolved PNode AST -> AIR 3.0 low profile.
//
// This is the "everything is lowered" half of the .air contract (docs/pear2/AIR3_PLAN.md).
// It sits BESIDE air_lower.c3 (the untyped AIR-H lowering that PEAR 1 still consumes) and
// never touches it. Its output is read by air_ll.c3 (the reference consumer), airtool
// verify-low and, later, PEAR 2: every value has a concrete type, every local is either an
// SSA name or an `alloca`, every loop is a label/jump, every call names a function.
//
// What it accepts is the subset listed in docs/pear2/AIR3_PLAN.md ("lowered today"). A
// construct outside it is a DIAGNOSTIC naming the construct and the function; no .air is
// written. There is no silent approximation: that is the point of the low profile.
//
// Shape of the work:
//   * a function body becomes basic blocks (instructions + one terminator);
//   * the blocks are assembled into the nested AIR: seq { label B1. ..; seq { label B2. ..; entry } };
//   * only functions reachable from `main` are lowered.
// ============================================================================
module air_low;
import pfront_core;
import pfront_lex;
import air_ir;
import air_util;
import air_text;
import air_audit;
import air_lower;
import air_types;
import air_write;

alias Node = pfront_core::PNode;
alias Nk   = pfront_core::NodeKind;
alias Tk   = pfront_lex::TokenType;

extern fn void* calloc(usz count_, usz size_);
extern fn void* realloc(void* p, usz size_);
extern fn int   snprintf(char* buf, usz cap_, char* fmt, ...);
extern fn int   printf(char* fmt, ...);
extern fn int   fflush(void* f);
extern fn int   remove(char* path);
extern fn char* getenv(char* name);

const usz MAXFN  = 4096;
const usz MAXST  = 1024;
const usz MAXGL  = 1024;
const usz MAXBLK = 8192;
const usz MAXVAR = 8192;
const usz MAXNM  = 32768;
const usz NOBLK  = 0xFFFFFFFF;

enum InsK : int { I_LET, I_STORE, I_CALL, I_FIELD, I_PROJ, I_SYS, I_ATOMIC, I_FENCE, I_ASM }
struct Ins
{
    InsK k; char* name; AirPrd* a; AirPrd* b; AirPrd*[MAXA] args; usz nargs; char* fld; long idx;
    int aop; int aord; bool vol; AirTyp* rty; char* text; char* cons; int dialect;   // atomic / fence / asm / volatile store
}
enum TermK : int { T_NONE, T_RET, T_JUMP, T_COND, T_TRAP, T_UNREACH, T_SWITCH }
struct Blk
{
    char* name; char*[8] pnames; AirTyp*[8] ptys; usz np;
    Ins* ins; usz ni; usz cap;
    TermK tk; AirPrd* tp; char*[8] jargs; usz nj; usz t1; usz t2; usz npred;
    // T_SWITCH: a certified scalar dispatch. Values/targets are the case
    // arms in declaration order; swdef is the default block (a trap block
    // when the front end proved exhaustiveness). swdense mirrors the
    // match-analysis hint (NF_DENSE_SWITCH).
    long* swvals; usz* swto; usz swdef; usz nsw; bool swdense;   // grown by t_switch (no 32-case ceiling)
}
struct Vx { AirPrd* p; AirTyp* t; }
struct Pl { AirPrd* ptr; AirTyp* t; }
struct VarB { Node* decl; AirPrd* p; AirTyp* t; bool slot; bool lit; }
struct LoopF { usz brk; usz cont; }
struct Cap { Node* decl; AirTyp* t; bool by_ref; AirPrd* sp; }
// a `defer`: function-scoped, registered by setting its flag, replayed (in reverse order) before every return
struct DeferR { Node* node; AirPrd* flag; Cap[MAXC] snap; usz nsnap; }
struct FnInfo
{
    Node* decl; char* name; AirTyp* ret; AirTyp*[MAXA] pty; usz np; AirTyp* fnty; bool ext; bool queued; bool seen; bool variadic;
    bool is_arm; long hnd; usz arm_j; bool is_thk; bool is_yld; bool is_drv; bool is_ret; bool is_lam; bool is_ind; bool is_adapt; bool is_dyn; AirTyp* dself; FnInfo* adapt; Cap[MAXC] caps; usz ncaps; AirTyp* envty;
    bool is_const;          // `fn K : T = v`: a named constant, not a function
    Node* const_value;      // the value expression of such a constant
    bool lowering_const;    // set while a const's own value is being lowered
    TSub[MAXTP] ts; usz nts;
}
// a function VALUE is the record { fn: ptr, env: ptr(u8) }; `fn` takes the environment as its first argument
struct CloI { AirTyp* ty; AirTyp* fnty; AirTyp*[MAXA] ps; usz np; AirTyp* ret; }
// generics are monomorphised: an instance is keyed by its declaration and the concrete type arguments
struct TSub { Node* tp; AirTyp* t; }
struct StInfo { Node* decl; char* name; AirTyp* ty; AirTyp*[MAXTP] targs; usz nt; }
// an untagged `union` is a block of words; every field is a typed view of offset 0
struct UniI { Node* decl; AirTyp* ty; char*[12] fnames; AirTyp*[12] ft; usz nf; usz words; }
struct Fat { AirTyp* elem; AirTyp* ty; bool is_str; }
// `dyn I`: a trait object {data: ptr(u8), vt: ptr(u8)}; the vtable is a constant array of thunk addresses, one per interface method
struct DynI { Node* iface; AirTyp* ty; }
// an enum is the explicit record { tag: i64, payload: [words x i64] }; every payload field sits at its own
// 8-byte word offset and is stored/loaded through a typed pointer (the layout is decided HERE, not by the consumer)
struct VarI { char* name; Node* decl; AirTyp*[12] ft; usz nf; usz[12] off; bool[12] box; }   // box[i]: a payload field whose type is the enum itself -- stored as a heap pointer word, not by value (B04)
struct Enm { Node* decl; char* name; AirTyp* ty; VarI[96] v; usz nv; usz words; AirTyp*[8] um; usz nm; }   // nm > 0: a set-theoretic union `A ∪ B` (variants are its members)
// effect handlers: a handler arm is a closure installed in the per-operation global `hop.E.op` for the dynamic
// extent of the `handle` body.  A `perform` calls the installed closure.  An arm that resumes in tail position
// returns the resumption value to the perform site; an arm that does not resume ABORTS: it stores its value into
// the handler's result slot and raises the unwinding flag `__unw` (= the handler id), and every call site checks
// the flag and unwinds (jump to the enclosing handler exit, or return).  Non-tail / multi-shot resumption needs
// continuations and is reported as unsupported.
struct HndI { usz id; AirTyp* frame; AirTyp* th; usz nops; char*[16] g; AirTyp*[16] hty; AirTyp*[16] cty;
    // fiber mode (an arm resumes in non-tail position): the handled computation runs on its own fiber, the arms on the handler's stack
    bool fib; AirTyp* bt; usz f_bres; usz f_fib; usz f_st; usz f_live; usz f_gen; usz f_op; usz[20] f_env; usz[16] f_arg; usz[16] f_rv; usz[16] np; AirTyp*[16] rty;
    usz f_site; usz f_rp; usz f_rsite;   // §11.7 multi-shot replay: `site` counts perform entries in the current run; `rp`/`rsite` carry a pending replay (which site gets the stored answer)
    Node* retarm; FnInfo*[16] fy; FnInfo*[16] farm; FnInfo* fret; FnInfo* fdrv; FnInfo* fthk; }
struct ArmCx { Node* kdecl; AirPrd* flag; AirPrd* rv; AirTyp* opret; AirTyp* th; bool on; bool fib; AirPrd* frame; AirPrd* kgen; AirPrd* ksite; usz hix; usz j; }
const usz MAXTP = 16;  // type parameters of one generic function / data type
const usz MAXA = 64;    // parameters / arguments / tuple elements of one function, call or tuple
const usz MAXA1 = 65;
const usz MAXC = 64;    // variables one closure captures
struct GlInfo { Node* decl; char* name; AirTyp* ty; bool is_ext; AirDecl* ad; }

// compile-time handler stack entry (file scope: C3 inner structs need lowercase names)
struct LexH { HndI* h; Node*[16] ops; char*[16] fnm; Vx[16] env; usz nops; }

// one materialised value receiver: its SOURCE node, the stack slot that holds
// the lowered value, and the slot's type
struct TmpB { Node* src; char* name; AirTyp* t; }
struct Low
{
    AirArena* a; AirModule* m; pfront_core::Interner* it;
    Node* lib_root;   // library mode: the entry module; its top-level items are the API (Pride has no private marker for them)
    FnInfo* fns; usz nfn; usz done_fn;
    StInfo* sts; usz nst;
    GlInfo* gls; usz ngl;
    Blk* blks; usz nb; usz cur;
    VarB* vars; usz nvars;
    LoopF[64] loops; usz nloops;
    char** names; usz nnames; usz tmpn; usz lbln;
    AirTyp* ret_ty; char* cur_fn; Node* cur_node;
    usz posttest_count; // post-test loops seen in the function currently being lowered
    TmpB[256] tmps; usz ntmps;   // value receivers materialised into an addressable stack slot (see recv_slot)
    int errors; int fn_errors; int fns_ok; int fail_fn; Node* entry_decl;
    bool audit;   // --air-audit: mark source nodes as the live lowerer consumes them
    bool uses_alloc;
    bool pat_mut;   // B10: a `let mut <pattern>` is destructuring: every ident the pattern binds becomes a mutable slot
    Fat[128] fats; usz nfat;
    DynI[24] dyns; usz ndyn;
    Enm* ens; usz nen;
    CloI* clos; usz nclo; usz nlam;
    usz unroll_trip;   // §semantic: iterations inlined by static-range `for` unrolling
    DeferR[32] defers; usz ndefer; bool in_replay;
    TSub[64] tsub; usz ntsub;
    Node** roots; usz nroots;
    UniI[64] unis; usz nuni;
    HndI[256] hnds; usz nhnd; ArmCx arm; usz[32] hx; AirTyp*[32] hxt; usz nhx; bool eff_on; bool unw_made; char*[256] hopn; AirTyp*[256] hopt; usz nhop;
    // compile-time handler stack (§11.7 handler stacks, lexical half): while a
    // cells-mode handle body is being lowered in THIS function, its arm entry
    // points and environments are stack-resolvable, so a perform inside the
    // body calls the arm directly instead of loading the per-operation global
    // cell. Entries exist only for handlers whose body is being walked inline
    // (fiber bodies lower later, in their own thunk, with an empty stack), so
    // an entry's env alloca is always in the current frame.
    LexH[16] lexh; usz nlexh;
    usz n_hnd_sites, n_hnd_inert, n_hnd_direct, n_hnd_cell, n_hnd_fiber, n_hnd_agree, n_hnd_disagree;
    Node* ty_root;
    Node*[64] litd; AirTyp*[64] litt; usz nlit; bool lit_retry; bool lit_final;   // variables initialised with an unsuffixed literal: their type is decided by their first typed use (a function is lowered again)
    int unchecked; bool discard; bool if_discard; bool blk_discard;
    int sm_depth;   // §11.9 structural-match recursion guard
}

// ── small utilities ────────────────────────────────────────────────────────
fn bool seq(char* a, char* b)
{
    if (a == null || b == null) { return a == b; }
    usz i = 0; while (a[i] != 0 && b[i] != 0) { if (a[i] != b[i]) { return false; } i++; }
    return a[i] == b[i];
}
fn char* Low.dup(Low* lw, char* s)
{
    if (s == null) { return null; }
    usz n = 0; while (s[n] != 0) { n++; }
    return lw.a.dup(s, n);
}
fn char* Low.text(Low* lw, Node* n) { return air_lower::node_text(n, lw.it); }

fn void Low.err(Low* lw, Node* n, char* what, char* who)
{
    lw.errors++; lw.fn_errors++;
    if (lw.fn_errors > 1) { return; }      // first error per function only: later ones are cascades
    Node* at = n != null ? n : lw.cur_node;
    printf("air-low: error: %d:%d: in `%s`: %s%s%s\n", at != null ? at.line : 0, at != null ? at.col : 0,
           lw.cur_fn != null ? lw.cur_fn : "?", what, who != null ? ": " : "", who != null ? who : "");
}
// ── untyped literal variables ──
// `let mut total = 0` has no type of its own: the first use that fixes it (`total + i` with an i32, `return total` from an i32
// function, `total = x`) decides.  The function is lowered once with the default (i64 / f64); a mismatch at such a variable is
// recorded (silently) and the function is lowered again with the recorded type.
fn AirTyp* Low.lit_lookup(Low* lw, Node* decl)
{
    for (usz i = 0; i < lw.nlit; i++) { if (lw.litd[i] == decl) { return lw.litt[i]; } }
    return null;
}
fn bool Low.lit_note(Low* lw, Node* operand, AirTyp* t)
{
    if (lw.lit_final || lw.fn_errors > 0 || operand == null || operand.kind != Nk.N_EXPR_IDENT || operand.resolved == null || t == null) { return false; }
    VarB* v = lw.find_var(operand.resolved);
    if (v == null || !v.lit || v.t == null || air_util::ty_eq(v.t, t)) { return false; }
    bool same_class = (air_util::ty_is_int(v.t) && air_util::ty_is_int(t)) || (air_util::ty_is_float(v.t) && air_util::ty_is_float(t));
    if (!same_class || lw.lit_lookup(operand.resolved) != null || lw.nlit >= 64) { return false; }
    lw.litd[lw.nlit] = operand.resolved; lw.litt[lw.nlit] = t; lw.nlit++;
    lw.lit_retry = true; lw.fn_errors++;
    return true;
}
fn void Low.unsup(Low* lw, Node* n, char* what)
{
    char[128] b;
    snprintf(&b[0], 128, "not lowered yet (%s)", what);
    lw.err(n, &b[0], n != null ? pfront_core::kind_name(n.kind) : null);
}

fn char* Low.fresh(Low* lw, char* stem)
{
    char[64] b; lw.tmpn++;
    snprintf(&b[0], 64, "%s%d", stem, (int)lw.tmpn);
    char* r = lw.dup(&b[0]);
    if (lw.nnames < MAXNM) { lw.names[lw.nnames] = r; lw.nnames++; }
    return r;
}
// a user name, made unique within the function (low profile is single assignment)
fn char* Low.uname(Low* lw, char* base)
{
    if (base == null || base[0] == 0) { base = "_"; }
    bool used = false;
    for (usz i = 0; i < lw.nnames; i++) { if (seq(lw.names[i], base)) { used = true; break; } }
    if (!used) { char* r = lw.dup(base); if (lw.nnames < MAXNM) { lw.names[lw.nnames] = r; lw.nnames++; } return r; }
    char[160] b; lw.tmpn++;
    snprintf(&b[0], 160, "%s.%d", base, (int)lw.tmpn);
    char* r = lw.dup(&b[0]);
    if (lw.nnames < MAXNM) { lw.names[lw.nnames] = r; lw.nnames++; }
    return r;
}

// ── types ──────────────────────────────────────────────────────────────────
fn AirTyp* Low.nominal(Low* lw, char* nm) { AirTyp* t = air_ir::air_mk_typ(lw.a, ATYP_NOMINAL); t.name = nm; return t; }
fn AirTyp* Low.ptr(Low* lw, AirTyp* t) { return air_ir::air_mk_typ_ptr(lw.a, t); }

fn AirDecl* Low.data_of(Low* lw, AirTyp* t)
{
    if (t == null || t.tag != ATYP_NOMINAL) { return null; }
    for (usz i = 0; i < lw.m.decl_count; i++)
    {
        AirDecl* d = lw.m.decls[i];
        if (d != null && d.tag == ADECL_DATA && seq(d.name, t.name)) { return d; }
    }
    return null;
}

fn usz Low.typarams(Low* lw, Node* d, Node** out)
{
    usz n = 0;
    for (usz i = 0; i < d.child_count; i++)
    {
        Node* c = d.children[i];
        if (c == null || c.kind != Nk.N_DECL_TYPEPARAM) { continue; }
        if (n >= MAXTP) { lw.unsup(d, "more than 16 type parameters"); break; }
        out[n] = c; n++;
    }
    return n;
}
fn AirTyp* Low.tsub_get(Low* lw, Node* tp)
{
    for (usz i = lw.ntsub; i > 0; i--) { if (lw.tsub[i - 1].tp == tp) { return lw.tsub[i - 1].t; } }
    return null;
}
fn void Low.tsub_push(Low* lw, Node* tp, AirTyp* t)
{
    if (lw.ntsub < 64) { lw.tsub[lw.ntsub].tp = tp; lw.tsub[lw.ntsub].t = t; lw.ntsub++; }
    else { lw.unsup(tp, "generic instantiations nested more than 64 type arguments deep"); }
}
fn StInfo* Low.st_of(Low* lw, AirTyp* t)
{
    if (t == null || t.tag != ATYP_NOMINAL) { return null; }
    for (usz i = 0; i < lw.nst; i++) { if (lw.sts[i].ty == t || seq(lw.sts[i].name, t.name)) { return &lw.sts[i]; } }
    return null;
}
fn AirTyp* Low.struct_ty(Low* lw, Node* decl)
{
    Node*[MAXTP] tps;
    if (lw.typarams(decl, &tps[0]) > 0) { lw.unsup(decl, "generic struct used without type arguments"); return null; }
    return lw.struct_inst(decl, null, 0);
}
// §11.9 structural polymorphism ────────────────────────────────────────────
// The declaration an AIR nominal type was materialized from, via the
// struct-instance table. Null for prims, pointers, slices — anything that
// never went through struct_inst.
fn Node* Low.sts_decl(Low* lw, AirTyp* t)
{
    if (t == null || t.tag != ATYP_NOMINAL || t.name == null) { return null; }
    for (usz i = 0; i < lw.nst; i++)
    {
        if (seq(lw.sts[i].name, t.name)) { return lw.sts[i].decl; }
    }
    return null;
}

/*
 Shape equality for §11.9: a NAMED struct flows into a STRUCTURAL parameter
 when field names and field types agree pairwise — the memory layout is the
 same, so passing it needs no conversion and costs nothing. Only the
 parameter side must be structural (declared with the `{ ... }` record
 syntax); a named parameter keeps nominal identity. Both types must already
 be materialized (struct_inst ran), because the comparison reads the
 declarations through the instance table.

 OPEN rows (`{ x : i64, .. }`): the required fields must be exactly the
 given struct's LEADING fields — same names, same types, same order. That
 constraint is what makes the pass zero-cost AND sound: the callee's C type
 is the prefix struct, and the address pun then reads the required fields at
 the offsets the written declaration implies. A subset that is not a prefix
 (or any reordered one) would read wrong bytes and is refused; a
 field-wise re-pack would be a conversion, not a zero-cost flow.
*/
fn bool Low.struct_match(Low* lw, AirTyp* g, AirTyp* w)
{
    if (g == null || w == null) { return false; }
    if (lw.sm_depth > 8) { return false; }
    Node* gd = lw.sts_decl(g);
    Node* wd = lw.sts_decl(w);
    if (gd == null || wd == null || gd == wd) { return false; }
    if ((wd.flags & pfront_core::NF_STRUCTURAL) == 0) { return false; }
    Node*[64] gf; usz gn = 0;
    Node*[64] wf; usz wn = 0;
    for (usz i = 0; i < gd.child_count && gn < 64; i++)
    {
        Node* f = gd.children[i];
        if (f != null && f.kind == Nk.N_DECL_FIELD) { gf[gn] = f; gn++; }
    }
    for (usz i = 0; i < wd.child_count && wn < 64; i++)
    {
        Node* f = wd.children[i];
        if (f != null && f.kind == Nk.N_DECL_FIELD) { wf[wn] = f; wn++; }
    }
    bool open = (wd.flags & pfront_core::NF_OPENROW) != 0;
    if (open) { if (gn < wn) { return false; } }
    else if (gn != wn) { return false; }
    usz kn9 = open ? wn : gn;
    lw.sm_depth++;
    bool ok = true;
    for (usz i = 0; i < kn9; i++)
    {
        char* gnm = lw.text(gf[i]);
        char* wnm = lw.text(wf[i]);
        if (gnm == null || wnm == null || !seq(gnm, wnm)) { ok = false; break; }
        AirTyp* t1 = lw.ty(gf[i].type_ann);
        AirTyp* t2 = lw.ty(wf[i].type_ann);
        if (t1 == null || t2 == null) { ok = false; break; }
        if (t1 == t2 || air_util::ty_eq(t1, t2)) { continue; }
        if (t1.tag == ATYP_NOMINAL && t2.tag == ATYP_NOMINAL && lw.struct_match(t1, t2)) { continue; }
        ok = false; break;
    }
    lw.sm_depth--;
    return ok;
}
// Declaration attributes the low profile carries: section("x"), align(N), packed, naked, noinline, inline, cold.
// Anything else (and a malformed argument) is dropped, never invented.
fn void Low.copy_attrs(Low* lw, AirDecl* ad, Node* src)
{
    if (src == null) { return; }
    char* nm; usz nl; char* arg; usz al; bool isstr;
    for (usz k = 0; pfront_core::attr_at(src, k, &nm, &nl, &arg, &al, &isstr); k++)
    {
        char[32] nb; if (nl >= 31) { continue; }
        for (usz i = 0; i < nl; i++) { nb[i] = nm[i]; } nb[nl] = 0;
        char* nn = &nb[0];
        if (seq(nn, "section"))
        {
            if (!isstr || arg == null || al == 0) { continue; }
            char[256] sb; if (al >= 255) { continue; }
            for (usz i = 0; i < al; i++) { sb[i] = arg[i]; } sb[al] = 0;
            air_ir::air_add_attr(ad, lw.dup("section"), lw.dup(&sb[0]), 0, false);
        }
        else if (seq(nn, "callconv"))
        {
            if (!isstr || arg == null || al == 0 || al > 30) { continue; }
            char[32] cb; for (usz i = 0; i < al; i++) { cb[i] = arg[i]; } cb[al] = 0;
            if (!air_util::cc_known(&cb[0])) { lw.unsup(src, "unknown calling convention"); continue; }
            air_ir::air_add_attr(ad, lw.dup("callconv"), lw.dup(&cb[0]), 0, false);
        }
        else if (seq(nn, "align"))
        {
            if (isstr || arg == null || al == 0 || al > 9) { continue; }
            long v = 0; bool ok = true;
            for (usz i = 0; i < al; i++) { if (arg[i] < '0' || arg[i] > '9') { ok = false; break; } v = v * 10 + (long)(arg[i] - '0'); }
            if (!ok || v <= 0 || (v & (v - 1)) != 0) { continue; }
            air_ir::air_add_attr(ad, lw.dup("align"), null, v, true);
        }
        else if (seq(nn, "packed") || seq(nn, "noredzone") || seq(nn, "no_builtins") || seq(nn, "thread_local") || seq(nn, "naked") || seq(nn, "noinline") || seq(nn, "inline") || seq(nn, "cold"))
        {
            air_ir::air_add_attr(ad, lw.dup(nn), null, 0, false);
        }
    }
}
fn AirTyp* Low.struct_inst(Low* lw, Node* decl, AirTyp** targs, usz nt)
{
    // Same rule as union_ty and enum_for: this emits a `data` (+ ctor + fields)
    // for the struct, so the declaration is consumed here. The tell that it was
    // missing: on tests/exec/55_type_capacity.pie the audit reported exactly 60
    // UNLOWERED structs for a file that emits exactly 60 `data S0..S59`.
    if (lw.audit && decl != null) { air_audit::mark_tree(decl); }
    for (usz i = 0; i < lw.nst; i++)
    {
        if (lw.sts[i].decl != decl || lw.sts[i].nt != nt) { continue; }
        bool same = true;
        for (usz j = 0; j < nt; j++) { if (!air_util::ty_eq(lw.sts[i].targs[j], targs[j])) { same = false; } }
        if (same) { return lw.sts[i].ty; }
    }
    if (lw.nst >= MAXST) { lw.unsup(decl, "more than 1024 struct types"); return null; }
    char* base = lw.text(decl);
    if (base == null) { base = "S"; }
    char[300] bb; usz bn = (usz)snprintf(&bb[0], 300, "%s", base);
    for (usz j = 0; j < nt; j++) { bn += (usz)snprintf(&bb[0] + bn, (usz)(300 - bn), "."); bn = mang(targs[j], &bb[0], bn, 300); }
    base = lw.dup(&bb[0]);
    // unique among data names
    char* nm = lw.dup(base);
    int k = 1;
    while (true)
    {
        bool clash = false;
        for (usz i = 0; i < lw.nst; i++) { if (seq(lw.sts[i].name, nm)) { clash = true; } }
        for (usz i = 0; i < lw.nen; i++) { if (seq(lw.ens[i].name, nm)) { clash = true; } }
        if (!clash) { break; }
        char[360] b; k++; snprintf(&b[0], 360, "%s.%d", base, k); nm = lw.dup(&b[0]);
    }
    AirTyp* t = lw.nominal(nm);
    lw.sts[lw.nst].decl = decl; lw.sts[lw.nst].name = nm; lw.sts[lw.nst].ty = t; lw.sts[lw.nst].nt = nt;
    for (usz j = 0; j < nt; j++) { lw.sts[lw.nst].targs[j] = targs[j]; }
    lw.nst++;
    AirDecl* d = air_ir::air_mk_decl(lw.a, ADECL_DATA, nm);
    d.s_recursive = (decl.flags & pfront_core::NF_RECURSIVE_TY) != 0;   // §dormant: the C emitter forward-declares this one
    lw.copy_attrs(d, decl);
    AirCtorDecl* c = air_ir::air_mk_ctor_decl(lw.a, nm);
    c.result_ty = t;
    d.add_ctor(c);
    lw.m.add_decl(d);
    Node*[MAXTP] tps; usz ntp = lw.typarams(decl, &tps[0]);
    usz mark = lw.ntsub;
    for (usz j = 0; j < ntp && j < nt; j++) { lw.tsub_push(tps[j], targs[j]); }
    for (usz i = 0; i < decl.child_count; i++)
    {
        Node* f = decl.children[i];
        if (f == null || f.kind != Nk.N_DECL_FIELD) { continue; }
        AirTyp* ft = lw.ty(f.type_ann);
        if (ft == null) { lw.unsup(f, "field type"); ft = lw.m.t_i64; }
        char* fnm = lw.text(f);
        c.add_field(air_ir::air_mk_field(lw.a, lw.dup(fnm != null ? fnm : "_"), ft, AMULT_UNR));
    }
    lw.ntsub = mark;
    return t;
}
// bind the type parameters of a generic declaration by matching its declared types against actual ones
fn void Low.unify(Low* lw, Node* tn, AirTyp* a)
{
    if (tn == null || a == null) { return; }
    switch (tn.kind)
    {
        case Nk.N_TY_NAME:
        {
            Node* r = tn.resolved;
            if (r != null && r.kind == Nk.N_DECL_TYPEPARAM)
            {
                for (usz i = lw.ntsub; i > 0; i--) { if (lw.tsub[i - 1].tp == r) { if (lw.tsub[i - 1].t == null) { lw.tsub[i - 1].t = a; } return; } }
            }
            return;
        }
        case Nk.N_TY_ARRAY: if (a.tag == ATYP_ARRAY && tn.child_count > 0) { lw.unify(tn.children[0], a.args[0]); } return;
        case Nk.N_TY_PTR: if (a.tag == ATYP_PTR && tn.child_count > 0) { lw.unify(tn.children[0], a.args[0]); } return;
        case Nk.N_TY_SLICE: { AirTyp* fe = lw.fat_elem(a); if (fe != null && tn.child_count > 0) { lw.unify(tn.children[0], fe); } return; }
        case Nk.N_TY_TUPLE: if (a.tag == ATYP_TUPLE) { for (usz i = 0; i < tn.child_count && i < a.arg_count; i++) { lw.unify(tn.children[i], a.args[i]); } } return;
        case Nk.N_TY_CONSTRAINT: if (tn.child_count > 0) { lw.unify(tn.children[0], a); } return;
        case Nk.N_TY_GENERIC:
        {
            StInfo* st = lw.st_of(a);
            if (st != null && tn.child_count > 0 && tn.children[0].resolved == st.decl) { for (usz i = 1; i < tn.child_count && i - 1 < st.nt; i++) { lw.unify(tn.children[i], st.targs[i - 1]); } }
            return;
        }
        case Nk.N_TY_FN:
        {
            CloI* ci = lw.clo_of(a); if (ci == null || tn.child_count < 2) { return; }
            Node* dom = tn.children[0];
            if (dom.kind == Nk.N_TY_TUPLE) { for (usz i = 0; i < dom.child_count && i < ci.np; i++) { lw.unify(dom.children[i], ci.ps[i]); } }
            else if (dom.kind != Nk.N_TY_UNIT && ci.np > 0) { lw.unify(dom, ci.ps[0]); }
            lw.unify(tn.children[1], ci.ret);
            return;
        }
        default: return;
    }
}

fn AirTyp* Low.ty(Low* lw, Node* t)
{
    if (t == null) { return null; }
    switch (t.kind)
    {
        case Nk.N_TY_UNIT: return lw.m.t_unit;
        case Nk.N_TY_BOTTOM: return lw.m.t_bottom;
        case Nk.N_TY_NAME: case Nk.N_TY_PATH:
        {
            char* nm = air_types::air_node_text(t, lw.it);
            if (t.kind == Nk.N_TY_NAME && t.p.aux == 77)   // `dyn Shape`
            {
                Node* di = t.resolved;
                if (di == null || di.kind != Nk.N_DECL_INTERFACE) { di = lw.iface_named(nm); }
                if (di == null) { lw.err(t, "dyn needs an interface", nm); return null; }
                return lw.dyn_ty(di);
            }
            if (nm != null && seq(nm, "str")) { return lw.fat_ty(null, true); }
            if (nm != null && seq(nm, "ptr")) { return lw.ptr(lw.m.t_u8); }   // the untyped pointer
            if (nm != null)
            {
                AirTyp* pr = air_types::air_prim_ty(lw.m, nm);
                if (pr != null && pr.tag != ATYP_STR && pr.tag != ATYP_BYTES) { return pr; }
            }
            Node* r = t.resolved;
            if (r == null && t.kind == Nk.N_TY_PATH) { r = lw.resolve_tpath(t); }
            if (r == null && t.kind == Nk.N_TY_NAME && lw.ty_root != null) { r = lw.type_in_root(lw.ty_root, nm); }   // a global's annotation is never resolved by the front end
            if (r != null && r.kind == Nk.N_DECL_IMPL) { Node* tg = lw.impl_target(r); return tg == null || tg == t ? null : lw.ty(tg); }   // `Self` inside an impl
            if (r != null && r.kind == Nk.N_DECL_TYPEPARAM)
            {
                AirTyp* bt = lw.tsub_get(r);
                if (bt == null) { lw.unsup(t, "type parameter with no instantiation"); return null; }
                return bt;
            }
            if (r != null && (r.kind == Nk.N_DECL_STRUCT)) { return lw.struct_ty(r); }
            if (r != null && r.kind == Nk.N_DECL_UNION) { return lw.union_ty(r); }
            if (r != null && r.kind == Nk.N_DECL_ENUM) { Enm* en = lw.enum_for(r); return en == null ? null : en.ty; }
            // A newtype has a distinct source-level identity, but its low-profile
            // runtime representation is its single declared underlying type.
            // Resolve it here just like a transparent alias: N_DECL_NEWTYPE is a
            // separate declaration kind, so the alias arm above cannot match it.
            if (r != null && (r.kind == Nk.N_DECL_TYPE || r.kind == Nk.N_DECL_NEWTYPE)
                && r.type_ann != null && r.type_ann != t) { return lw.ty(r.type_ann); }
            lw.unsup(t, nm != null ? nm : "type"); return null;
        }
        case Nk.N_TY_PTR:
        {
            if (t.child_count == 0) { return null; }
            Node* c0 = t.children[0];
            AirTyp* in_ = (c0 != null && c0.kind == Nk.N_TY_UNIT) ? lw.m.t_u8 : lw.ty(c0);   // *() is an untyped pointer: ptr(u8)
            return in_ == null ? null : lw.ptr(in_);
        }
        case Nk.N_TY_UNION:
        {
            AirTyp*[8] ms; usz nm = 0;
            lw.flatten_union(t, &ms[0], &nm, false);
            if (nm == 0) { return null; }
            if (nm == 1) { return ms[0]; }
            return lw.union_enum_ty(&ms[0], nm);
        }
        case Nk.N_TY_INTERSECT:
        {
            AirTyp*[8] ms; usz nm = 0;
            lw.flatten_union(t, &ms[0], &nm, true);
            if (nm == 1) { return ms[0]; }
            lw.unsup(t, "intersection of distinct types"); return null;
        }
        case Nk.N_TY_GENERIC:
        {
            Node* h = t.child_count > 0 ? t.children[0] : null;
            if (h == null || h.resolved == null || h.resolved.kind != Nk.N_DECL_STRUCT) { lw.unsup(t, "generic type"); return null; }
            AirTyp*[MAXTP] ta; usz nta = 0;
            for (usz i = 1; i < t.child_count && nta < MAXTP; i++) { AirTyp* x = lw.ty(t.children[i]); if (x == null) { return null; } ta[nta] = x; nta++; }
            return lw.struct_inst(h.resolved, &ta[0], nta);
        }
        case Nk.N_TY_SLICE:
        {
            AirTyp* el = t.child_count > 0 ? lw.ty(t.children[0]) : null;
            return el == null ? null : lw.fat_ty(el, false);
        }
        case Nk.N_TY_ARRAY:
        {
            long alen = 0;
            if (t.child_count < 2 || !lw.const_int(t.children[1], &alen) || alen < 0) { lw.unsup(t, "array type without a constant length"); return null; }
            AirTyp* el = lw.ty(t.children[0]);
            return el == null ? null : air_ir::air_mk_typ_array(lw.a, el, alen);
        }
        case Nk.N_TY_TUPLE:
        {
            AirTyp*[MAXA] ts; usz n = 0;
            for (usz i = 0; i < t.child_count; i++) { if (n >= MAXA) { lw.unsup(t, "a tuple type with more than 64 elements"); return null; } AirTyp* e = lw.ty(t.children[i]); if (e == null) { return null; } ts[n] = e; n++; }
            return air_ir::air_mk_typ_tuple(lw.a, &ts[0], n);
        }
        case Nk.N_TY_FN:
        {
            AirTyp*[MAXA] ps; usz np; AirTyp* rt;
            if (!lw.sig_of(t, &ps[0], &np, &rt)) { return null; }
            return lw.clo_ty(&ps[0], np, rt);   // a function-typed value is a closure record
        }
        case Nk.N_TY_CONSTRAINT: case Nk.N_TY_WHERE:
            return t.child_count > 0 ? lw.ty(t.children[0]) : null;
        default:
            lw.unsup(t, "type"); return null;
    }
}

// `A -> R ! [fx]`: parameters are the domain (a tuple = several), the result is the constraint child
fn bool Low.sig_of(Low* lw, Node* tf, AirTyp** ps, usz* np, AirTyp** rt)
{
    // The parser produces ty-fn in exactly two shapes:
    //
    //   <dom>   <result>                      arrow form:  a -> b,  (a, b) -> c
    //   <t..>   <result>   [<effect-row>]     fn(..) -> r: fn(a, b) -> c
    //
    // In BOTH, the last non-effect child is the result and everything before it is
    // the domain. The domain is one slot when it is a single type or a tuple, and
    // one slot per child when it is the flattened `fn(a, b)` form.
    //
    // Reading "more than two children" as "the parameters are the leading
    // children" treated the RESULT as a parameter whenever the domain was a single
    // type: `extern fn f : i64 -> ()` got a parameter of type `()` instead of
    // `i64`, and `(i64, i64) -> ()` got one parameter instead of two. The call
    // site then saw the wrong arity and either dropped the argument or reported
    // "unit given, i64 wanted".
    usz cc = tf.child_count;
    if (cc > 0 && tf.children[cc - 1] != null && tf.children[cc - 1].kind == Nk.N_TY_EFFECT_ROW) { cc--; }
    if (cc < 2) { lw.unsup(tf, "function type shape"); return false; }
    *np = 0;
    usz ndom = cc - 1;                       // children 0 .. ndom-1 are the domain
    if (ndom == 1)
    {
        Node* dom = tf.children[0];
        if (dom == null) { return false; }
        if (dom.kind == Nk.N_TY_UNIT) { }                       // `() -> r`: no parameters
        else if (dom.kind == Nk.N_TY_TUPLE)
        {
            for (usz i = 0; i < dom.child_count; i++)
            {
                if (dom.children[i] != null && dom.children[i].kind == Nk.N_TY_INFER && i + 1 == dom.child_count) { continue; }   // trailing `...` of a variadic extern
                if (*np >= MAXA) { lw.unsup(tf, "a function type with more than 64 parameters"); return false; }
                AirTyp* e = lw.ty(dom.children[i]); if (e == null) { return false; }
                ps[*np] = e; *np = *np + 1;
            }
        }
        else
        {
            AirTyp* e = lw.ty(dom); if (e == null) { return false; }
            ps[0] = e; *np = 1;
        }
    }
    else
    {
        // the flattened `fn(a, b) -> r` form: one parameter per domain child
        for (usz i = 0; i < ndom; i++)
        {
            if (*np >= MAXA) { lw.unsup(tf, "a function type with more than 64 parameters"); return false; }
            AirTyp* e = lw.ty(tf.children[i]); if (e == null) { return false; }
            ps[*np] = e; *np = *np + 1;
        }
    }
    AirTyp* r = lw.ty(tf.children[cc - 1]);
    if (r == null) { return false; }
    *rt = r;
    return true;
}

// ── function registry ──────────────────────────────────────────────────────
fn FnInfo* Low.fn_for(Low* lw, Node* d)
{
    // every function the lowerer will emit passes through here
    if (lw.audit && d != null) { air_audit::mark(d); }
    Node*[MAXTP] tps;
    if (lw.typarams(d, &tps[0]) > 0) { lw.unsup(d, "generic function used without type arguments"); return null; }
    return lw.fn_inst(d, null, 0);
}
fn FnInfo* Low.fn_inst(Low* lw, Node* d, AirTyp** targs, usz nt)
{
    if (lw.audit && d != null) { air_audit::mark(d); }
    for (usz i = 0; i < lw.nfn; i++)
    {
        if (lw.fns[i].decl != d || lw.fns[i].is_lam || lw.fns[i].is_adapt || lw.fns[i].nts != nt) { continue; }
        bool same = true;
        for (usz j = 0; j < nt; j++) { if (!air_util::ty_eq(lw.fns[i].ts[j].t, targs[j])) { same = false; } }
        if (same) { return &lw.fns[i]; }
    }
    usz mark = lw.ntsub;
    Node*[MAXTP] tps; usz ntp = lw.typarams(d, &tps[0]);
    for (usz j = 0; j < ntp && j < nt; j++) { lw.tsub_push(tps[j], targs[j]); }
    FnInfo* f = lw.fn_build(d, targs, nt, &tps[0]);
    lw.ntsub = mark;
    return f;
}
// pick the instance a call refers to: infer the type arguments by unifying the declared parameter types with the arguments
fn FnInfo* Low.callee_fn(Low* lw, Node* call, Node* cr)
{
    Node*[MAXA1] ar; usz nar = 0;
    for (usz i = 1; i < call.child_count && nar < MAXA; i++) { ar[nar] = call.children[i]; nar++; }
    return lw.callee_fn_a(call, cr, &ar[0], nar);
}
fn FnInfo* Low.callee_fn_a(Low* lw, Node* call, Node* cr, Node** args, usz nargs)
{
    // The callee expression -- an ident, or a module-qualified path like
    // `modsys.lib.add` -- is resolved by name here and is never dispatched
    // through expr(), so its nodes are consumed at this point.
    if (lw.audit && cr != null) { air_audit::mark_tree(cr); }
    Node*[MAXTP] tps; usz ntp = lw.typarams(cr, &tps[0]);
    if (ntp == 0) { return lw.fn_for(cr); }
    usz mark = lw.ntsub;
    for (usz j = 0; j < ntp; j++) { lw.tsub_push(tps[j], null); }
    Node* ft = cr.type_ann;
    if (ft != null && ft.kind == Nk.N_TY_FN && ft.child_count > 0)
    {
        Node* dom = ft.children[0];
        for (usz i = 1; i <= nargs; i++)
        {
            Node* pn = null;
            if (dom.kind == Nk.N_TY_TUPLE) { pn = (i - 1) < dom.child_count ? dom.children[i - 1] : null; }
            else if (i == 1) { pn = dom; }
            AirTyp* ah = lw.hint(args[i - 1]);
            if (ah == null && args[i - 1].kind == Nk.N_EXPR_INT) { ah = lw.m.t_i64; }
            lw.unify(pn, ah);
        }
    }
    AirTyp*[MAXTP] ta; bool ok = true;
    for (usz j = 0; j < ntp; j++) { ta[j] = lw.tsub[mark + j].t; if (ta[j] == null) { ok = false; } }
    lw.ntsub = mark;
    if (!ok) { lw.err(call, "cannot infer the type arguments of this call", lw.text(cr)); return null; }
    return lw.fn_inst(cr, &ta[0], ntp);
}
fn FnInfo* Low.fn_build(Low* lw, Node* d, AirTyp** targs, usz nt, Node** tps)
{
    if (lw.nfn >= MAXFN) { lw.unsup(d, "more than 4096 functions"); return null; }
    FnInfo* f = &lw.fns[lw.nfn];
    usz esl = 0; char* esp = pfront_core::ext_sym_of(d, &esl);
    f.decl = d; f.ext = d.kind == Nk.N_DECL_EXTERN_FN || (d.kind == Nk.N_DECL_FN && esp != null); f.nts = nt;
    char* xsym = null;   // #export("symbol"): a definition under exactly that symbol (an OS supplies `malloc`, `memcpy`, `_start`, ... itself)
    {
        char* an; usz anl; char* aa; usz aal; bool ais;
        for (usz k = 0; pfront_core::attr_at(d, k, &an, &anl, &aa, &aal, &ais); k++)
        {
            if (anl == 6 && an[0] == 'e' && an[1] == 'x' && an[2] == 'p' && an[3] == 'o' && an[4] == 'r' && an[5] == 't' && ais && aa != null && aal > 0 && aal < 199 && nt == 0 && !f.ext)
            {
                char[200] xb; for (usz i = 0; i < aal; i++) { xb[i] = aa[i]; } xb[aal] = 0; xsym = lw.dup(&xb[0]);
            }
        }
    }
    for (usz j = 0; j < nt; j++) { f.ts[j].tp = tps[j]; f.ts[j].t = targs[j]; }
    char* base = lw.text(d); if (base == null) { base = "_fn"; }
    if (esp != null)   // #extern("symbol"): the C symbol is the name
    {
        char[200] sb; usz k = esl < 199 ? esl : 199;
        for (usz i = 0; i < k; i++) { sb[i] = esp[i]; } sb[k] = 0;
        base = lw.dup(&sb[0]);
    }
    if (nt > 0)
    {
        char[300] bb; usz bn = (usz)snprintf(&bb[0], 300, "%s", base);
        for (usz j = 0; j < nt; j++) { bn += (usz)snprintf(&bb[0] + bn, (usz)(300 - bn), "."); bn = mang(targs[j], &bb[0], bn, 300); }
        base = lw.dup(&bb[0]);
    }
    // names are unique across the program; externs keep their C symbol, so they are never renamed
    char* nm = lw.dup(base);
    if (xsym != null)
    {
        nm = xsym;
        for (usz i = 0; i < lw.nfn; i++) { if (seq(lw.fns[i].name, nm)) { lw.err(d, "two definitions export the same symbol", nm); } }
    }
    else if (!f.ext)
    {
        int k = 1;
        while (true)
        {
            bool clash = seq(nm, "malloc") || seq(nm, "free") || seq(nm, "write") || seq(nm, "syscall") || seq(nm, "main") && !lw.is_entry(d);
            if (!clash && lw.is_extern_symbol(nm)) { clash = true; }   // an extern keeps its C symbol, so a Pride def of the same name is the one renamed
            for (usz i = 0; i < lw.nfn; i++) { if (seq(lw.fns[i].name, nm)) { clash = true; } }
            if (!clash) { break; }
            char[160] b; k++; snprintf(&b[0], 160, "%s.%d", base, k); nm = lw.dup(&b[0]);
        }
    }
    f.name = nm;
    lw.nfn++;
    // An extern declaration carries its signature as a function TYPE
    // (`extern fn f : i64 -> ()`), exactly like a `fn` with an arrow signature.
    // This used to test only N_DECL_FN, so every extern skipped this branch and
    // fell into the "parameters are N_DECL_PARAM children" one below -- where an
    // `extern fn` has none. Result: every extern was registered with zero
    // parameters, its declaration emitted as `extern declare f() : unit`, and its
    // call sites silently lost their arguments (or reported "unit given, i64
    // wanted" when the return type differed).
    // `fn K : u64 = 7u64` is a named CONSTANT, not a function: the parser gives it
    // a ty-fn with a single child (the type) and a clause holding the value, so it
    // is a zero-argument definition whose body is that value. Without this it fell
    // into sig_of and was refused as "function type shape".
    if ((d.kind == Nk.N_DECL_FN) && d.type_ann != null && d.type_ann.kind == Nk.N_TY_FN && d.type_ann.child_count == 1)
    {
        AirTyp* ct = lw.ty(d.type_ann.children[0]);
        if (ct == null) { lw.nfn--; return null; }
        f.np = 0; f.ret = ct;
        f.is_const = true;
        // the last child is a `clause` wrapping the value; take the value itself
        Node* cv = (d.child_count > 0) ? d.children[d.child_count - 1] : null;
        if (cv != null && cv.kind == Nk.N_CLAUSE && cv.child_count > 0) { cv = cv.children[cv.child_count - 1]; }
        f.const_value = cv;
        f.fnty = lw.arrow(&f.pty[0], f.np, f.ret);
        return f;
    }
    if ((d.kind == Nk.N_DECL_FN || d.kind == Nk.N_DECL_EXTERN_FN) && d.type_ann != null && d.type_ann.kind == Nk.N_TY_FN)
    {
        if (!lw.sig_of(d.type_ann, &f.pty[0], &f.np, &f.ret)) { lw.nfn--; return null; }
        if (d.type_ann.child_count > 0 && d.type_ann.children[0] != null && (d.type_ann.children[0].flags & pfront_core::NF_VARIADIC) != 0) { f.variadic = true; }
    }
    else if (f.ext || d.kind == Nk.N_DECL_FN)
    {
        // `extern fn` and brace-style `fn f(a: T, b: U) -> R { .. }`: params are N_DECL_PARAM children,
        // the result is the node's own annotation
        f.np = 0;
        for (usz i = 0; i < d.child_count; i++)
        {
            Node* c = d.children[i];
            if (c == null || c.kind != Nk.N_DECL_PARAM) { continue; }
            Node* tn = c.type_ann;
            if (tn == null && c.child_count > 0 && c.children[0] != null) { tn = c.children[0].type_ann; }
            if (tn == null && c.child_count > 0 && c.children[0] != null && c.children[0].kind == Nk.N_PAT_WILDCARD) { continue; }   // `main(_)`: no parameter
            AirTyp* pt = lw.ty(tn); if (pt == null) { lw.nfn--; return null; }
            if (f.np >= MAXA) { lw.unsup(d, "a function with more than 64 parameters"); lw.nfn--; return null; }
            f.pty[f.np] = pt; f.np++;
        }
        Node* rn = d.type_ann;
        f.ret = (rn == null || rn.kind == Nk.N_TY_FN) ? lw.m.t_unit : lw.ty(rn);
        if (f.ret == null) { lw.nfn--; return null; }
        f.variadic = (d.flags & pfront_core::NF_VARIADIC) != 0;
    }
    else { lw.unsup(d, "function without a signature"); lw.nfn--; return null; }
    f.fnty = lw.arrow(&f.pty[0], f.np, f.ret);
    return f;
}
fn bool Low.is_brace_fn(Low* lw, Node* d)
{
    for (usz i = 0; i < d.child_count; i++) { if (d.children[i] != null && d.children[i].kind == Nk.N_DECL_PARAM) { return true; } }
    return d.type_ann != null && d.type_ann.kind != Nk.N_TY_FN;
}
fn bool Low.is_entry(Low* lw, Node* d) { return d != null && d == lw.entry_decl; }

// ── blocks ─────────────────────────────────────────────────────────────────
fn usz Low.blk(Low* lw, char* stem)
{
    if (lw.nb >= MAXBLK) { lw.unsup(null, "more than 8192 basic blocks in one function"); return 0; }
    usz i = lw.nb; lw.nb++;
    Blk* b = &lw.blks[i];
    b.name = lw.fresh(stem); b.np = 0; b.ni = 0; b.tk = T_NONE; b.npred = 0; b.nj = 0;
    return i;
}
fn bool Low.live(Low* lw) { return lw.cur != NOBLK; }
fn Ins* Low.push(Low* lw, InsK k)
{
    if (lw.cur == NOBLK) { return null; }
    Blk* b = &lw.blks[lw.cur];
    if (b.ni >= b.cap)
    {
        usz nc = b.cap == 0 ? 16 : b.cap * 2;
        b.ins = (Ins*)realloc(b.ins, nc * Ins::size); b.cap = nc;
    }
    Ins* r = &b.ins[b.ni]; b.ni++;
    r.k = k; r.name = null; r.a = null; r.b = null; r.nargs = 0; r.fld = null; r.idx = 0;
    // `realloc` does not zero: every field push does not itself assign is heap
    // garbage, and `I_STORE.vol` garbage made ordinary `let mut` initialisers
    // emit `store volatile` on one build and plain stores on another (the C
    // target then refused to compile its own output). Initialize the rest.
    r.aop = 0; r.aord = 0; r.vol = false; r.rty = null; r.text = null;
    r.cons = null; r.dialect = 0;
    for (usz zi = 0; zi < MAXA; zi++) { r.args[zi] = null; }
    return r;
}
fn Vx Low.unit(Low* lw) { Vx v; v.p = lw.m.p_unit; v.t = lw.m.t_unit; return v; }
fn Vx Low.vref(Low* lw, char* nm, AirTyp* t) { Vx v; v.p = air_ir::air_mk_var(lw.a, nm); v.t = t; if (v.p == null) { lw.errors++; return lw.unit(); } return v; }

fn Vx Low.let_(Low* lw, AirPrd* p, AirTyp* t, char* stem)
{
    // `p.ty = t` used to run before any null check, so an arena that had just
    // run out (every air_mk_* returns null once oom is set) segfaulted the
    // compiler here instead of reporting the failure. A null value cannot be
    // bound at all, so hand back unit and let the caller continue; the arena
    // flag is re-checked at the end of emit_low_program, which refuses to write
    // a .air and turns it into an error.
    if (p == null) { lw.errors++; return lw.unit(); }
    p.ty = t;
    Ins* i = lw.push(I_LET);
    if (i == null) { lw.errors++; return lw.unit(); }
    i.name = lw.fresh(stem); i.a = p;
    return lw.vref(i.name, t);
}
fn bool is_lit(AirPrd* p) { return p != null && (p.tag == APRD_INT || p.tag == APRD_BOOL || p.tag == APRD_FLOAT || p.tag == APRD_CHAR || p.tag == APRD_NULL || p.tag == APRD_UNIT); }
fn bool is_atom(AirPrd* p) { return p != null && (p.tag == APRD_VAR || is_lit(p)); }
// a name for a value (jump arguments are names)
fn char* Low.name_of(Low* lw, Vx v)
{
    if (v.p != null && v.p.tag == APRD_VAR) { return v.p.name; }
    Vx t = lw.let_(v.p, v.t, "_v");
    return t.p != null && t.p.tag == APRD_VAR ? t.p.name : "_v";
}

fn Vx Low.lit_int(Low* lw, long v, AirTyp* t)
{
    AirPrd* p = air_ir::air_mk_int(lw.a, v); p.ty = t;
    Vx r; r.p = p; r.t = t; return r;
}
fn Vx Low.lit_bool(Low* lw, bool b) { Vx r; r.p = air_ir::air_mk_prd_bool(lw.a, b); r.p.ty = lw.m.t_bool; r.t = lw.m.t_bool; return r; }

fn Vx Low.binop(Low* lw, AirBinop op, Vx a, Vx b)
{
    bool cmp = op == ABIN_EQ || op == ABIN_NEQ || op == ABIN_LT || op == ABIN_GT || op == ABIN_LE || op == ABIN_GE;
    // ENUM EQUALITY is deep now (B13): variant_pack zero-fills every payload
    // word, and the C backend lowers == on the enum record byte-wise
    // (memcmp), so tag AND payload both participate. The old special case
    // compared only the tag, which made A(1) == A(2) true.
    AirPrd* p = air_ir::air_mk_binop(lw.a, op, a.p, b.p);
    return lw.let_(p, cmp ? lw.m.t_bool : a.t, "_t");
}
fn Vx Low.coerce(Low* lw, Vx v, AirTyp* to)
{
    if (to == null || v.t == null || air_util::ty_eq(v.t, to)) { return v; }
    if (v.p != null && v.p.tag == APRD_INT && air_util::ty_is_int(to)) { return lw.lit_int(v.p.ival, to); }
    if (v.p != null && v.p.tag == APRD_NULL && to.tag == ATYP_PTR) { AirPrd* np_ = air_ir::air_mk_prd_null(lw.a); np_.ty = to; Vx r; r.p = np_; r.t = to; return r; }
    if (v.t.tag == ATYP_PTR && lw.clo_of(to) != null) { return lw.raw_clo(v, to); }   // `code_ptr as fn(..) -> r`: a closure whose env IS the code pointer
    AirPrd* p = air_ir::air_new_AirPrd(lw.a); p.tag = APRD_COERCE; p.add_sub(v.p); p.ty = to;
    return lw.let_(p, to, "_c");
}
fn Vx Low.load(Low* lw, AirPrd* ptr, AirTyp* t)
{
    AirPrd* p = air_ir::air_new_AirPrd(lw.a); p.tag = APRD_LOAD; p.add_sub(ptr);
    return lw.let_(p, t, "_l");
}
fn Vx Low.load_v(Low* lw, AirPrd* ptr, AirTyp* t)   // `volatile` read: the access can be neither removed nor merged
{
    AirPrd* p = air_ir::air_new_AirPrd(lw.a); p.tag = APRD_LOAD; p.add_sub(ptr); p.bval = true;
    return lw.let_(p, t, "_l");
}
fn void Low.store_v(Low* lw, AirPrd* ptr, Vx v)
{
    Ins* i = lw.push(I_STORE); if (i == null) { return; }
    i.a = ptr; i.b = v.p; i.vol = true;
}
fn void Low.store(Low* lw, AirPrd* ptr, Vx v)
{
    Ins* i = lw.push(I_STORE); if (i == null) { return; }
    i.a = ptr; i.b = v.p;
}
// gep[T](base, idx...) with the resulting pointer type
fn Vx Low.gep(Low* lw, AirPrd* base, AirTyp* src, Vx* idx, usz ni, AirTyp* result_pointee)
{
    AirPrd* p = air_ir::air_new_AirPrd(lw.a); p.tag = APRD_GEP; p.ty_arg = src; p.add_sub(base);
    for (usz i = 0; i < ni; i++) { p.add_sub(idx[i].p); }
    return lw.let_(p, lw.ptr(result_pointee), "_g");
}
// sizeof(T): the producer's own `ty` IS the measured type (the result is always usz), so no let_() annotation
fn Vx Low.sizeof_(Low* lw, AirTyp* t)
{
    Ins* i = lw.push(I_LET); if (i == null) { return lw.unit(); }
    i.name = lw.fresh("_sz"); i.a = air_ir::air_mk_sizeof(lw.a, t);
    return lw.vref(i.name, lw.m.t_usz);
}
fn Vx Low.alloca_(Low* lw, AirTyp* t)
{
    AirPrd* p = air_ir::air_new_AirPrd(lw.a); p.tag = APRD_ALLOCA; p.ty_arg = t;
    return lw.let_(p, lw.ptr(t), "_s");
}

fn void Low.mark_pred(Low* lw, usz b) { if (b != NOBLK) { lw.blks[b].npred++; } }
fn void Low.t_ret(Low* lw, Vx v)
{
    if (lw.cur == NOBLK) { return; }
    Blk* b = &lw.blks[lw.cur]; b.tk = T_RET; b.tp = v.p; lw.cur = NOBLK;
}
fn void Low.t_jump(Low* lw, usz to, Vx* args, usz n)
{
    if (lw.cur == NOBLK) { return; }
    char*[8] names;
    for (usz i = 0; i < n && i < 8; i++) { names[i] = lw.name_of(args[i]); }
    Blk* b = &lw.blks[lw.cur];
    b.tk = T_JUMP; b.t1 = to; b.nj = n;
    for (usz i = 0; i < n && i < 8; i++) { b.jargs[i] = names[i]; }
    lw.mark_pred(to); lw.cur = NOBLK;
}
fn void Low.t_jump0(Low* lw, usz to) { Vx[1] none; lw.t_jump(to, &none[0], 0); }
fn void Low.t_cond(Low* lw, Vx c, usz yes, usz no)
{
    if (lw.cur == NOBLK) { return; }
    // A non-bool condition is TRUTHINESS ("not zero"): the front end accepts it
    // with a type warning (conformance 11/81), so the producer normalises it
    // here -- every branch the low profile sees tests a bool, and the old C
    // emitter compiled exactly this coercion in C's own `if (x)` semantics.
    if (c.t != null && c.t.tag != ATYP_BOOL && lw.live())
        { c = lw.binop(ABIN_NEQ, c, lw.zero_of(c.t)); }
    Blk* b = &lw.blks[lw.cur]; b.tk = T_COND; b.tp = c.p; b.t1 = yes; b.t2 = no;
    lw.mark_pred(yes); lw.mark_pred(no); lw.cur = NOBLK;
}
fn void Low.t_end(Low* lw, TermK k)
{
    if (lw.cur == NOBLK) { return; }
    lw.blks[lw.cur].tk = k; lw.cur = NOBLK;
}
fn void Low.t_switch(Low* lw, AirPrd* scrut, long* vals, usz* tos, usz n, usz defb, bool dense)
{
    if (lw.cur == NOBLK) { return; }
    Blk* b = &lw.blks[lw.cur];
    b.tk = T_SWITCH; b.tp = scrut; b.nsw = 0; b.swdense = dense;
    // Sized to the dispatch. The fixed [32] pair dropped case 33+ with no
    // diagnostic, while blk_cmd then re-checked `nb < 33` -- so a switch that
    // certifies 40 cases emitted 32 of them and fell to the default for the
    // rest. Refuse instead of dropping if the allocation itself fails.
    if (n > 0)
    {
        b.swvals = (long*)malloc( (sz)(n * long::size) );
        b.swto = (usz*)malloc( (sz)(n * usz::size) );
        if (b.swvals == null || b.swto == null) { lw.err(null, "out of memory sizing a switch", null); return; }
    }
    for (usz i = 0; i < n; i++) { b.swvals[i] = vals[i]; b.swto[i] = tos[i]; b.nsw++; }
    b.swdef = defb;
    for (usz i = 0; i < n; i++) { lw.mark_pred(tos[i]); }
    lw.mark_pred(defb);
    lw.cur = NOBLK;
}

// ── variables ──────────────────────────────────────────────────────────────
fn void Low.bind_var(Low* lw, Node* decl, AirPrd* p, AirTyp* t, bool slot)
{
    if (lw.nvars >= MAXVAR) { lw.unsup(decl, "more than 8192 locals in one function"); return; }
    lw.vars[lw.nvars].decl = decl; lw.vars[lw.nvars].p = p; lw.vars[lw.nvars].t = t; lw.vars[lw.nvars].slot = slot; lw.vars[lw.nvars].lit = false; lw.nvars++;
}
fn VarB* Low.find_var(Low* lw, Node* decl)
{
    for (usz i = lw.nvars; i > 0; i--) { if (lw.vars[i - 1].decl == decl) { return &lw.vars[i - 1]; } }
    return null;
}

// ── type hints (no code is emitted) ────────────────────────────────────────
fn AirTyp* Low.pointee(Low* lw, AirTyp* t) { return (t != null && t.tag == ATYP_PTR) ? t.args[0] : null; }
fn AirTyp* Low.field_ty(Low* lw, AirTyp* st, char* f, long* idx)
{
    UniI* un = lw.uni_of(st);
    if (un != null) { *idx = 0; return lw.uni_field(un, f); }
    AirDecl* d = lw.data_of(st);
    if (d == null || d.ctor_count != 1) { return null; }
    AirCtorDecl* c = d.ctors[0];
    for (usz i = 0; i < c.field_count; i++) { if (seq(c.fields[i].name, f)) { *idx = (long)i; return c.fields[i].ty; } }
    return null;
}
fn AirTyp* Low.int_suffix_ty(Low* lw, Node* n)   // `5u8` -> u8; an unsuffixed literal has no type of its own
{
    if (n.p.width == 0 || (n.p.aux == 99 && n.p.width == 64 && n.p.is_signed)) { return null; }
    char[16] sb; snprintf(&sb[0], 16, "%c%d", n.p.is_signed ? 'i' : 'u', (int)n.p.width);
    AirTyp* st = air_types::air_prim_ty(lw.m, &sb[0]);
    return (st != null && air_util::ty_is_int(st)) ? st : null;
}
fn AirTyp* Low.hint(Low* lw, Node* n)
{
    if (n == null) { return null; }
    switch (n.kind)
    {
        case Nk.N_EXPR_BOOL: return lw.m.t_bool;
        case Nk.N_EXPR_CHAR: return lw.m.t_char;
        case Nk.N_EXPR_INT: return lw.int_suffix_ty(n);
        case Nk.N_EXPR_FLOAT: return lw.m.t_f64;
        case Nk.N_EXPR_STRING: return lw.ptr(lw.m.t_u8);
        case Nk.N_EXPR_LAMBDA:
        {
            AirTyp*[MAXA] hps; usz hnp = 0; AirTyp* hret = null;
            for (usz i = 0; i < n.child_count; i++)
            {
                Node* c = n.children[i]; if (c == null || c.kind != Nk.N_DECL_PARAM) { continue; }
                Node* pat = c.child_count > 0 ? c.children[0] : null;
                Node* tn = c.type_ann != null ? c.type_ann : (pat != null ? pat.type_ann : null);
                AirTyp* pt = tn == null ? null : lw.ty_quiet(tn); if (pt == null || hnp >= MAXA - 1) { return null; }
                hps[hnp] = pt; hnp++;
            }
            hret = n.type_ann == null ? null : lw.ty_quiet(n.type_ann); if (hret == null) { return null; }
            return lw.clo_ty(&hps[0], hnp, hret);
        }
        case Nk.N_EXPR_PERFORM:
        {
            Node* eff = null; Node* op = null; AirTyp*[MAXA] ps; usz np = 0; AirTyp* ret = null;
            if (n.child_count == 0 || !lw.eff_path(n.children[0], &eff, &op)) { return null; }
            return lw.op_sig(op, &ps[0], &np, &ret) ? ret : null;
        }
        case Nk.N_EXPR_HANDLE: return n.child_count > 0 ? lw.hint(n.children[0]) : null;
        case Nk.N_EXPR_METHOD:
        {
            if (n.child_count > 0 && n.children[0] != null && n.children[0].resolved != null && n.children[0].resolved.kind == Nk.N_DECL_EFFECT)
            {
                Node* op = lw.effect_op(n.children[0].resolved, lw.dname(n)); AirTyp*[MAXA] ps; usz np = 0; AirTyp* ret = null;
                return (op != null && lw.op_sig(op, &ps[0], &np, &ret)) ? ret : null;
            }
            Node* mcr = n.resolved;
            if (mcr != null && (mcr.kind == Nk.N_DECL_FN || mcr.kind == Nk.N_DECL_EXTERN_FN))
            {
                Node*[MAXTP] mtp; FnInfo* mf = null;
                if (lw.typarams(mcr, &mtp[0]) == 0) { mf = lw.fn_for(mcr); }
                else { int se = lw.errors; int sfe = lw.fn_errors; mf = lw.callee_fn(n, mcr); if (mf == null) { lw.errors = se; lw.fn_errors = sfe; } }
                return mf == null ? null : mf.ret;
            }
            { DynI* dh = n.child_count > 0 ? lw.dyn_recv(n.children[0]) : null; if (dh != null) { return lw.dyn_ret(dh, lw.dname(n)); } }
            Node* hm = lw.method_target(n);
            if (hm != null)
            {
                Node*[MAXA1] har; usz nhar = 0;
                for (usz i = 0; i < n.child_count && nhar < MAXA; i++) { har[nhar] = n.children[i]; nhar++; }
                int se2 = lw.errors; int sfe2 = lw.fn_errors;
                FnInfo* hf = lw.callee_fn_a(n, hm, &har[0], nhar);
                if (hf == null) { lw.errors = se2; lw.fn_errors = sfe2; }
                return hf == null ? null : hf.ret;
            }
            long hv = -1; Enm* he = n.child_count > 0 ? lw.enum_ctor_base(n.children[0], lw.dname(n), &hv) : null;
            return he == null ? null : he.ty;
        }
        case Nk.N_EXPR_VOLATILE: return n.child_count > 0 ? lw.hint(n.children[0]) : null;
        case Nk.N_EXPR_FENCE: return lw.m.t_unit;
        case Nk.N_EXPR_ATOMIC:
        {
            if (n.p.op == 1) { return lw.m.t_unit; }
            AirTyp* ap = n.child_count > 0 ? lw.hint(n.children[0]) : null;
            return ap == null ? null : lw.pointee(ap);
        }
        case Nk.N_EXPR_ASM:
        {
            for (usz i = 0; i + 1 < n.child_count; i++)
            { Node* cn = n.children[i]; if (cn != null && cn.kind == Nk.N_EXPR_STRING && cn.p.aux == 1 && n.children[i + 1] != null) { AirTyp* ot = lw.hint(n.children[i + 1]); if (ot != null) { return ot; } } }
            return lw.m.t_unit;
        }
        case Nk.N_EXPR_QUOTE:
        {
            AirTyp* qr = n.child_count > 0 ? lw.hint_or_lit(n.children[0]) : null;
            return qr == null ? null : lw.clo_ty(null, 0, qr);
        }
        case Nk.N_EXPR_INTERP: return lw.ptr(lw.m.t_u8);
        case Nk.N_EXPR_IF:
        {
            // An if-EXPRESSION's value type is its branches' type. Without this
            // arm the node had no type at all, so `(if c then a else b).field`
            // -- and every value receiver built out of a branch -- refused with
            // "not lowered yet (method call)". children[0] is the CONDITION and
            // carries no value, so only the two arms are consulted; they agree
            // because the checker's join already typed them as one type.
            if (n.child_count < 3) { return null; }
            AirTyp* tt = lw.hint(n.children[1]);
            AirTyp* et = lw.hint(n.children[2]);
            if (tt == null || et == null || !air_util::ty_eq(tt, et)) { return null; }
            return tt;
        }
        case Nk.N_EXPR_SPLICE:
        case Nk.N_EXPR_EVAL:
        {
            AirTyp* qc = n.child_count > 0 ? lw.hint(n.children[0]) : null;
            CloI* qi = qc == null ? null : lw.clo_of(qc);
            return qi == null ? null : qi.ret;
        }
        case Nk.N_EXPR_ARRAY:
        {
            if (n.child_count == 0) { return null; }
            AirTyp* e0 = lw.hint(n.children[0]);
            long hc = (long)n.child_count;
            if (n.p.aux == 8 && !lw.const_int(n.children[1], &hc)) { return null; }
            return e0 == null ? null : air_ir::air_mk_typ_array(lw.a, e0, hc);
        }
        case Nk.N_EXPR_IDENT:
        {
            Node* r = n.resolved;
            VarB* v = lw.find_var(r);
            if (v != null) { return v.t; }
            if (r != null && r.kind == Nk.N_DECL_CONST && r.type_ann != null) { return lw.ty(r.type_ann); }
            if (r != null && (r.kind == Nk.N_DECL_STATIC || r.kind == Nk.N_DECL_LET)) { return lw.static_ty(r); }
            /*
             A FUNCTION is a value too, and it has a type: the closure record it
             is converted to when used as one. Without this arm `hint` had no
             answer for a bare function name, so `~Bytes my_function` refused
             with "cannot determine the type of the quoted code" -- the quoted
             operand's type is that closure type, and the only thing missing was
             the identifier having an answer at all.

             Errors are saved and restored because fn_for reports unsupported
             shapes (a generic function used without type arguments); a HINT
             must never turn a probe into a diagnostic. `hint` returns null on
             failure and the caller reports once.
            */
            if (r != null && (r.kind == Nk.N_DECL_FN || r.kind == Nk.N_DECL_EXTERN_FN))
            {
                int he = lw.errors; int hfe = lw.fn_errors;
                FnInfo* hfi = lw.fn_for(r);
                if (hfi == null) { lw.errors = he; lw.fn_errors = hfe; return null; }
                return hfi.fnty;   // a function VALUE's type is its closure record, not its return
            }
            return null;
        }
        case Nk.N_EXPR_CAST: return lw.ty(n.type_ann);
        case Nk.N_EXPR_CALL:
        {
            if (n.child_count == 0) { return null; }
            Node* cr = n.children[0].resolved;
            if (cr == null && n.children[0].kind == Nk.N_EXPR_IDENT) { cr = lw.fn_by_name(lw.text(n.children[0])); }
            if (cr != null && cr.kind == Nk.N_DECL_FN && lw.is_iface_fn(cr))
            {
                DynI* dh = n.child_count > 1 ? lw.dyn_recv(n.children[1]) : null;
                if (dh != null) { return lw.dyn_ret(dh, lw.text(cr)); }
                cr = lw.iface_impl(n, cr); if (cr == null) { return null; }
            }
            if (cr != null && (cr.kind == Nk.N_DECL_FN || cr.kind == Nk.N_DECL_EXTERN_FN))
            {
                Node*[MAXTP] htp; FnInfo* f = null;
                if (lw.typarams(cr, &htp[0]) == 0) { f = lw.fn_for(cr); }
                else { int se = lw.errors; int sfe = lw.fn_errors; f = lw.callee_fn(n, cr); if (f == null) { lw.errors = se; lw.fn_errors = sfe; } }
                return f == null ? null : f.ret;
            }
            return null;
        }
        case Nk.N_EXPR_BINARY:
        {
            Tk op = (Tk)n.p.op;
            if (op == Tk.TOKEN_EQEQ || op == Tk.TOKEN_NEQ || op == Tk.TOKEN_LT || op == Tk.TOKEN_GT || op == Tk.TOKEN_LTEQ || op == Tk.TOKEN_GTEQ
                || op == Tk.TOKEN_AMPAMP || op == Tk.TOKEN_PIPEPIPE || op == Tk.TOKEN_KW_AND || op == Tk.TOKEN_KW_OR) { return lw.m.t_bool; }
            AirTyp* l = lw.hint(n.children[0]);
            if (l != null) { return l; }
            return lw.hint(n.children[1]);
        }
        case Nk.N_EXPR_UNARY:
        {
            if ((Tk)n.p.op == Tk.TOKEN_BANG) { return lw.m.t_bool; }
            return lw.hint(n.children[0]);
        }
        case Nk.N_EXPR_DEREF: return lw.pointee(lw.hint(n.children[0]));
        case Nk.N_EXPR_REF: { AirTyp* t = lw.hint(n.children[0]); return t == null ? null : lw.ptr(t); }
        case Nk.N_EXPR_INDEX:
        {
            AirTyp* b = lw.hint(n.children[0]);
            if (n.child_count > 1 && n.children[1] != null && n.children[1].kind == Nk.N_EXPR_RANGE)   // `x[lo..hi]` is a slice
            {
                if (b != null && b.tag == ATYP_ARRAY) { return lw.fat_ty(b.args[0], false); }
                if (lw.fat_elem(b) != null) { return b; }
                AirTyp* pe = lw.pointee(b); return pe == null ? null : lw.fat_ty(pe, false);
            }
            if (b != null && b.tag == ATYP_ARRAY) { return b.args[0]; }
            AirTyp* fe = lw.fat_elem(b); if (fe != null) { return fe; }
            return lw.pointee(b);
        }
        case Nk.N_EXPR_FIELD:
        {
            long hv = -1; Enm* he = lw.enum_ctor_base(n.children[0], lw.dname(n), &hv);
            if (he != null) { return he.ty; }
            AirTyp* b = lw.hint(n.children[0]);
            if (b != null && b.tag == ATYP_TUPLE && n.p.aux == 1)
            {
                long hti = (long)n.p.ival;
                return hti < (long)b.arg_count ? b.args[hti] : null;
            }
            if (b != null && b.tag == ATYP_PTR) { b = b.args[0]; }
            char* f = lw.text(n); long ix = 0;
            return b == null || f == null ? null : lw.field_ty(b, f, &ix);
        }
        case Nk.N_EXPR_STRUCT_LIT:
        {
            Node* r = n.resolved; if (r == null && n.child_count > 0) { r = n.children[0].resolved; }
            if (r != null && r.kind == Nk.N_DECL_UNION) { return lw.union_ty(r); }
            if (r == null || r.kind != Nk.N_DECL_STRUCT) { return null; }
            Node*[MAXTP] hq; if (lw.typarams(r, &hq[0]) > 0) { int se = lw.errors; int sf = lw.fn_errors; AirTyp* gt = lw.lit_struct_ty(n, r, null); if (gt == null) { lw.errors = se; lw.fn_errors = sf; } return gt; }
            return lw.struct_ty(r);
        }
        case Nk.N_EXPR_SIZEOF: case Nk.N_EXPR_ALIGNOF: return lw.m.t_usz;
        case Nk.N_EXPR_SYSCALL: return lw.m.t_i64;
        case Nk.N_BLOCK: return n.child_count > 0 ? lw.hint(n.children[n.child_count - 1]) : lw.m.t_unit;
        case Nk.N_EXPR_TUPLE:
        {
            if (n.child_count == 0 || n.child_count > MAXA) { return null; }
            AirTyp*[MAXA] hts;
            for (usz i = 0; i < n.child_count; i++) { hts[i] = lw.hint(n.children[i]); if (hts[i] == null) { return null; } }
            return air_ir::air_mk_typ_tuple(lw.a, &hts[0], n.child_count);
        }
        case Nk.N_EXPR_ALLOC:
        {
            AirTyp* e = lw.alloc_elem(n, null);
            return e == null ? null : lw.ptr(e);
        }
        default: return null;
    }
}

// ── statics ────────────────────────────────────────────────────────────────
fn AirTyp* Low.static_ty(Low* lw, Node* d)
{
    for (usz i = 0; i < lw.ngl; i++) { if (lw.gls[i].decl == d) { return lw.gls[i].ty; } }
    Node* saved_root = lw.ty_root; lw.ty_root = lw.root_of(d);
    AirTyp* st = lw.static_ty_in(d);
    lw.ty_root = saved_root;
    return st;
}
fn AirTyp* Low.static_ty_in(Low* lw, Node* d)
{
    AirTyp* t = d.type_ann != null ? lw.ty(d.type_ann) : null;
    if (t == null)
    {
        for (usz i = 0; i < d.child_count; i++) { Node* c = d.children[i]; if (c != null && c.type_ann != null && pfront_core::is_type(c.type_ann.kind)) { t = lw.ty(c.type_ann); break; } }
    }
    return t;
}
fn GlInfo* Low.global_for(Low* lw, Node* d)
{
    for (usz i = 0; i < lw.ngl; i++) { if (lw.gls[i].decl == d) { return &lw.gls[i]; } }
    if (lw.ngl >= MAXGL) { lw.unsup(d, "more than 1024 globals"); return null; }
    AirTyp* t = lw.static_ty(d);
    if (t == null)
    {
        for (usz i = 0; i < d.child_count && t == null; i++) { Node* c = d.children[i]; if (c != null && pfront_core::is_expr(c.kind)) { t = lw.hint_or_lit(c); } }
    }
    if (t == null) { lw.unsup(d, "global without a declared type"); return null; }
    char* base = lw.text(d); if (base == null) { base = "g"; }
    char* nm = lw.dup(base); int k = 1;
    // #extern("sym"): storage defined elsewhere (the linker, a linker script, C, the OS loader) under exactly that symbol, never renamed.
    // #export("sym"): a definition under exactly that symbol (a kernel's `boot_info`, a vector table the loader looks up by name).
    usz gesl = 0; char* gesp = pfront_core::ext_sym_of(d, &gesl);
    char* gxsym = null;
    {
        char* an; usz anl; char* aa; usz aal; bool ais;
        for (usz kk = 0; pfront_core::attr_at(d, kk, &an, &anl, &aa, &aal, &ais); kk++)
        {
            if (anl == 6 && an[0] == 'e' && an[1] == 'x' && an[2] == 'p' && an[3] == 'o' && an[4] == 'r' && an[5] == 't' && ais && aa != null && aal > 0 && aal < 199)
            { char[200] xb; for (usz i = 0; i < aal; i++) { xb[i] = aa[i]; } xb[aal] = 0; gxsym = lw.dup(&xb[0]); }
            if (anl == 6 && an[0] == 'e' && an[1] == 'x' && an[2] == 't' && an[3] == 'e' && an[4] == 'r' && an[5] == 'n' && ais && aa != null && aal > 0 && gesp == null) { gesp = aa; gesl = aal; }
        }
    }
    bool g_ext = gesp != null && gesl > 0;
    if (g_ext) { char[200] sb; usz kk = gesl < 199 ? gesl : 199; for (usz i = 0; i < kk; i++) { sb[i] = gesp[i]; } sb[kk] = 0; nm = lw.dup(&sb[0]); }
    else if (gxsym != null) { nm = gxsym; }
    bool g_dup = false;
    if (g_ext || gxsym != null)
    {
        for (usz i = 0; i < lw.ngl; i++) { if (seq(lw.gls[i].name, nm)) { if (g_ext && lw.gls[i].is_ext) { g_dup = true; } else { lw.err(d, "two globals use the same symbol", nm); } } }
        for (usz i = 0; i < lw.nfn; i++) { if (seq(lw.fns[i].name, nm) && !lw.fns[i].ext) { lw.err(d, "a global and a function use the same symbol", nm); } }
    }
    while (!g_ext && gxsym == null)
    {
        bool clash = false;
        for (usz i = 0; i < lw.ngl; i++) { if (seq(lw.gls[i].name, nm)) { clash = true; } }
        for (usz i = 0; i < lw.nfn; i++) { if (seq(lw.fns[i].name, nm)) { clash = true; } }
        if (!clash) { break; }
        char[160] b; k++; snprintf(&b[0], 160, "%s.%d", base, k); nm = lw.dup(&b[0]);
    }
    GlInfo* g = &lw.gls[lw.ngl]; g.decl = d; g.name = nm; g.ty = t; g.is_ext = g_ext; lw.ngl++;
    if (g_dup) { return g; }   // a second declaration of one extern symbol is the same storage
    AirDecl* ad = air_ir::air_mk_decl(lw.a, ADECL_GLOBAL, nm);
    lw.copy_attrs(ad, d);
    ad.ret_ty = t; ad.g_mut = (d.flags & pfront_core::NF_MUT) != 0; ad.is_extern = g_ext;
    // constant initialiser: a literal (anything else needs a run-time initialiser, not lowered yet)
    Node* init = null;
    for (usz i = 0; i < d.child_count; i++) { Node* c = d.children[i]; if (c != null && pfront_core::is_expr(c.kind)) { init = c; } }
    if (init != null && g_ext) { lw.unsup(init, "an #extern global has no initialiser (its storage is defined elsewhere)"); init = null; }
    if (init != null)
    {
        Node* e = init;
        bool neg = false;
        if (e.kind == Nk.N_EXPR_UNARY && (Tk)e.p.op == Tk.TOKEN_MINUS && e.child_count > 0) { neg = true; e = e.children[0]; }
        if (e.kind == Nk.N_EXPR_INT && air_util::ty_is_int(t)) { ad.g_init = air_ir::air_mk_int(lw.a, neg ? -(long)e.p.ival : (long)e.p.ival); ad.g_init.ty = t; }
        else if (e.kind == Nk.N_EXPR_FLOAT && air_util::ty_is_float(t)) { ad.g_init = air_ir::air_mk_float(lw.a, neg ? -e.p.fval : e.p.fval); ad.g_init.ty = t; }
        else if (e.kind == Nk.N_EXPR_BOOL && t.tag == ATYP_BOOL) { ad.g_init = air_ir::air_mk_prd_bool(lw.a, e.p.ival != 0); ad.g_init.ty = t; }
        else if (t.tag == ATYP_PTR && (e.kind == Nk.N_EXPR_NULL || (e.kind == Nk.N_EXPR_INT && e.p.ival == 0)
                 || (e.kind == Nk.N_EXPR_CAST && e.child_count > 0 && e.children[0] != null && e.children[0].kind == Nk.N_EXPR_INT && e.children[0].p.ival == 0)))
        { AirPrd* gz = air_ir::air_mk_prd_null(lw.a); gz.ty = t; ad.g_init = gz; }   // `0 as *T` / `null`
        else
        {
            AirPrd* ci = lw.const_init(init, t);
            if (ci != null) { ad.g_init = ci; }
            else { lw.unsup(init, "global initialiser that is not a constant"); }
        }
    }
    ad.is_pub = lw.visible(d, nm);
    lw.m.add_decl(ad);
    g.ad = ad;
    return g;
}


// ── fat pointers: `[T]` and `str` are the record { ptr: ptr(T), len: i64 } ──────────────────────
fn usz mang(AirTyp* t, char* b, usz n, usz cap)
{
    if (t == null || n + 8 >= cap) { return n; }
    if (t.tag == ATYP_PTR) { n += (usz)snprintf(b + n, (usz)(cap - n), "p."); return mang(t.args[0], b, n, cap); }
    if (t.tag == ATYP_NOMINAL) { return n + (usz)snprintf(b + n, (usz)(cap - n), "%s", t.name); }
    if (t.tag == ATYP_ARRAY) { n += (usz)snprintf(b + n, (usz)(cap - n), "a%ld.", t.ival); return mang(t.args[0], b, n, cap); }
    if (t.tag == ATYP_TUPLE) { n += (usz)snprintf(b + n, (usz)(cap - n), "t%d.", (int)t.arg_count); for (usz i = 0; i < t.arg_count; i++) { n = mang(t.args[i], b, n, cap); n += (usz)snprintf(b + n, (usz)(cap - n), "."); } return n; }
    if (t.tag == ATYP_ARROW) { n += (usz)snprintf(b + n, (usz)(cap - n), "fn."); n = mang(t.args[0], b, n, cap); n += (usz)snprintf(b + n, (usz)(cap - n), ">"); return mang(t.args[1], b, n, cap); }
    return n + (usz)snprintf(b + n, (usz)(cap - n), "%s", air_text::typ_kw(t.tag));
}
fn AirTyp* Low.fat_ty(Low* lw, AirTyp* elem, bool is_str)
{
    for (usz i = 0; i < lw.nfat; i++)
    {
        if (lw.fats[i].is_str == is_str && (is_str || air_util::ty_eq(lw.fats[i].elem, elem))) { return lw.fats[i].ty; }
    }
    if (lw.nfat >= 128) { lw.unsup(null, "more than 128 slice types"); return null; }
    if (is_str) { elem = lw.m.t_u8; }
    char[200] nm; usz n = 0;
    if (is_str) { snprintf(&nm[0], 200, "str"); }
    else { n = (usz)snprintf(&nm[0], 200, "slice."); mang(elem, &nm[0], n, 200); }
    char* name = lw.dup(&nm[0]);
    AirTyp* t = lw.nominal(name);
    lw.fats[lw.nfat].elem = elem; lw.fats[lw.nfat].ty = t; lw.fats[lw.nfat].is_str = is_str; lw.nfat++;
    AirDecl* d = air_ir::air_mk_decl(lw.a, ADECL_DATA, name);
    AirCtorDecl* c = air_ir::air_mk_ctor_decl(lw.a, name);
    c.result_ty = t;
    d.add_ctor(c);
    c.add_field(air_ir::air_mk_field(lw.a, lw.dup("ptr"), lw.ptr(elem), AMULT_UNR));
    c.add_field(air_ir::air_mk_field(lw.a, lw.dup("len"), lw.m.t_usz, AMULT_UNR));   // the length is as wide as a pointer of the target
    lw.m.add_decl(d);
    return t;
}
// the element type when `t` is a slice (or `str`), else null
fn AirTyp* Low.fat_elem(Low* lw, AirTyp* t)
{
    if (t == null || t.tag != ATYP_NOMINAL) { return null; }
    for (usz i = 0; i < lw.nfat; i++) { if (lw.fats[i].ty == t || (lw.fats[i].ty.name != null && seq(lw.fats[i].ty.name, t.name))) { return lw.fats[i].elem; } }
    return null;
}
fn Vx Low.mk_fat(Low* lw, AirTyp* ft, Vx ptr, Vx len0)
{
    Vx len = lw.coerce(len0, lw.m.t_usz);
    AirPrd* p = air_ir::air_new_AirPrd(lw.a); p.tag = APRD_RECORD;
    AirFieldInit* f0 = air_ir::air_new_AirFieldInit(lw.a); f0.name = lw.dup("ptr"); f0.value = ptr.p;
    AirFieldInit* f1 = air_ir::air_new_AirFieldInit(lw.a); f1.name = lw.dup("len"); f1.value = len.p;
    p.push_rec(f0); p.push_rec(f1);
    return lw.let_(p, ft, "_fat");
}
fn Vx Low.field_of(Low* lw, Vx v, char* f, long k, AirTyp* t)
{
    Ins* ins = lw.push(I_FIELD); if (ins == null) { return lw.unit(); }
    ins.name = lw.fresh("_f"); ins.a = v.p; ins.fld = f; ins.idx = k;
    return lw.vref(ins.name, t);
}
// a slice over an array that lives in memory (aliases it: writes through the slice are visible in the array)
fn Vx Low.slice_at(Low* lw, AirPrd* ptr, AirTyp* arr, AirTyp* sl)
{
    Vx[2] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int(0, lw.m.t_i64);
    Vx g = lw.gep(ptr, arr, &ix[0], 2, arr.args[0]);
    return lw.mk_fat(sl, g, lw.lit_int(arr.ival, lw.m.t_i64));
}
// an array VALUE (a literal, a call result) becomes a slice over a stack copy of it
fn Vx Low.array_to_slice(Low* lw, Vx arr, AirTyp* sl)
{
    Vx slot = lw.alloca_(arr.t);
    lw.store(slot.p, arr);
    return lw.slice_at(slot.p, arr.t, sl);
}
// trap unless 0 <= i < len (one unsigned compare); `unchecked { }` removes the
// test, and an index the abstract interpreter PROVED in range (the
// NF_BOUNDS_PROVEN flag it writes on the access node) removes it too: the
// analysis fact has a codegen consumer, so proven-safe indexes cost nothing
// at run time and unproven ones still get checked.
fn void Low.bounds_n(Low* lw, Node* src, Vx i, Vx len)
{
    if (lw.unchecked > 0 || !lw.live()) { return; }
    // Defense in depth: only elide for an independently checkable literal
    // array bound, even if a future analysis accidentally sets a bad flag.
    if (src != null && (src.flags & pfront_core::NF_BOUNDS_PROVEN) != 0 &&
        i.p != null && i.p.tag == APRD_INT && len.p != null && len.p.tag == APRD_INT &&
        i.p.ival >= 0 && i.p.ival < len.p.ival) { return; }
    lw.bounds(i, len);
}
fn void Low.bounds(Low* lw, Vx i, Vx len)
{
    if (lw.unchecked > 0 || !lw.live()) { return; }
    AirTyp* u = lw.m.t_u64;
    Vx c = lw.binop(ABIN_LT, lw.coerce(i, u), lw.coerce(len, u));
    usz ok = lw.blk("bnd.ok"); usz bad = lw.blk("bnd.fail");
    lw.t_cond(c, ok, bad);
    lw.cur = bad; lw.t_end(T_TRAP);
    lw.cur = ok;
}
// integer constant expressions: literals, `const` names, + - * / << and parentheses of those
fn bool Low.const_int(Low* lw, Node* n, long* out)
{
    if (n == null) { return false; }
    if (n.kind == Nk.N_EXPR_INT) { *out = (long)n.p.ival; return true; }
    if (n.kind == Nk.N_EXPR_IDENT && n.resolved != null && n.resolved.kind == Nk.N_DECL_CONST)
    {
        for (usz i = 0; i < n.resolved.child_count; i++) { Node* c = n.resolved.children[i]; if (c != null && pfront_core::is_expr(c.kind)) { return lw.const_int(c, out); } }
        return false;
    }
    if (n.kind == Nk.N_EXPR_BINARY && n.child_count == 2)
    {
        long a = 0; long b = 0;
        if (!lw.const_int(n.children[0], &a) || !lw.const_int(n.children[1], &b)) { return false; }
        switch ((Tk)n.p.op)
        {
            case Tk.TOKEN_PLUS: *out = a + b; return true;
            case Tk.TOKEN_MINUS: *out = a - b; return true;
            case Tk.TOKEN_STAR: *out = a * b; return true;
            case Tk.TOKEN_SLASH: if (b == 0) { return false; } *out = a / b; return true;
            case Tk.TOKEN_LSHIFT: *out = a << b; return true;
            default: return false;
        }
    }
    return false;
}
// `[v; n]`: fill a stack array in place (a loop for large n); returns the slot
fn Vx Low.repeat_slot(Low* lw, Node* n, AirTyp* want, AirTyp** aty)
{
    long cnt = 0;
    if (n.child_count < 2 || !lw.const_int(n.children[1], &cnt) || cnt < 0) { lw.err(n, "array repeat count must be a constant", null); return lw.unit(); }
    AirTyp* el = (want != null && want.tag == ATYP_ARRAY) ? want.args[0] : null;
    Vx v = lw.expr(n.children[0], el);
    if (el == null) { el = v.t; } else { v = lw.coerce_arg(n.children[0], v, el); }
    if (!lw.live() || el == null) { return lw.unit(); }
    AirTyp* at = air_ir::air_mk_typ_array(lw.a, el, cnt);
    *aty = at;
    Vx slot = lw.alloca_(at);
    if (cnt == 0) { return slot; }
    Vx ix = lw.alloca_(lw.m.t_i64); lw.store(ix.p, lw.lit_int(0, lw.m.t_i64));
    usz head = lw.blk("rep.head"); usz body = lw.blk("rep.body"); usz exit = lw.blk("rep.exit");
    lw.t_jump0(head); lw.cur = head;
    Vx i = lw.load(ix.p, lw.m.t_i64);
    Vx more = lw.binop(ABIN_LT, i, lw.lit_int(cnt, lw.m.t_i64));
    lw.t_cond(more, body, exit);
    lw.cur = body;
    Vx[2] gi; gi[0] = lw.lit_int(0, lw.m.t_i64); gi[1] = i;
    Vx ep = lw.gep(slot.p, at, &gi[0], 2, el);
    lw.store(ep.p, v);
    lw.store(ix.p, lw.binop(ABIN_ADD, i, lw.lit_int(1, lw.m.t_i64)));
    lw.t_jump0(head);
    lw.cur = exit;
    return slot;
}
/*
 String interpolation `"text \{e} more"` (N_EXPR_INTERP, children
 [chunk, expr, chunk, expr, ..., chunk]) builds a NUL-terminated C string in
 a stack buffer and yields element 0's address. Chunks decode statically
 (lit_decode, the same decoder plain string literals use) and are stored at
 the runtime cursor; each integer expression formats as decimal into a
 21-byte scratch (digit loop, sign handled on the magnitude) and its digit
 run is copied to the cursor, so the pieces stay contiguous no matter how
 many digits each value produced. String VALUES interpolate too: a `str`
 (fat {ptr,len}) or a raw `*u8` is byte-copied to the cursor (a strlen loop
 for the raw pointer). Any interpolation whose length is only known at run
 time switches the whole buffer to a fixed 4096-byte stack array guarded by
 a bounds trap on every store (a byte-copied piece cannot be sized
 statically). Floats and pointers to non-u8 are an honest refusal: they
 need an explicit conversion, and there is no heap builder yet.
*/
const usz SI_MAX_PIECES = 256;

fn Vx Low.string_interp(Low* lw, Node* n, AirTyp* want)
{
    if (n.child_count > SI_MAX_PIECES) { lw.err(n, "string interpolation with more than 256 pieces (split the literal)", null); return lw.unit(); }
    AirTyp* u8t = lw.m.t_u8;
    char[4096] acc;
    usz[SI_MAX_PIECES] coff;
    usz[SI_MAX_PIECES] clen;
    usz[SI_MAX_PIECES] pkind;   // 0 = integer (or an unknown hint: +21 and a guard), 1 = fat str, 2 = raw *u8
    bool has_dyn = false;
    usz total = 0;
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* c = n.children[i];
        if (c == null) { continue; }
        if (c.kind == Nk.N_EXPR_STRING)
        {
            usz sl = c.p.sptr == null ? 0 : (usz)c.p.slen;
            // a chunk that closed the string still spans the terminating
            // quote (interp chunks have no leading quote for lit_decode to
            // pair it with), so drop it before decoding
            if (sl > 0 && c.p.sptr[sl - 1] == '"') { sl = sl - 1; }
            usz dl = sl == 0 ? 0 : air_lower::lit_decode(c.p.sptr, sl, &acc[total]);
            coff[i] = total; clen[i] = dl;
            total = total + dl;
        }
        else
        {
            usz pk = 0;
            AirTyp* ht = lw.hint(c);
            if (ht != null)
            {
                AirTyp* fe = lw.fat_elem(ht);
                if (fe != null && air_util::ty_eq(fe, u8t)) { pk = 1; }
                else if (ht.tag == ATYP_PTR && ht.arg_count > 0 && air_util::ty_eq(ht.args[0], u8t)) { pk = 2; }
            }
            pkind[i] = pk;
            if (pk != 0) { has_dyn = true; }
            else if (ht == null) { has_dyn = true; total = total + 21; }   // an unresolvable hint may still be a string at run time
            else { total = total + 21; }
            coff[i] = 0; clen[i] = 0;
        }
    }
    if (total + 1 > (usz)4096)
    {
        lw.err(n, "interpolated string larger than 4096 bytes (split the literal)", null);
        return lw.unit();
    }
    AirTyp* buft = air_ir::air_mk_typ_array(lw.a, u8t, (long)(has_dyn ? (usz)4096 : total + 1));
    Vx buf = lw.alloca_(buft);
    Vx curslot = lw.alloca_(lw.m.t_usz);
    lw.store(curslot.p, lw.lit_int(0, lw.m.t_usz));
    AirTyp* sct = air_ir::air_mk_typ_array(lw.a, u8t, 21);
    Vx scratch = lw.alloca_(sct);
    Vx magslot = lw.alloca_(lw.m.t_u64);
    Vx idxslot = lw.alloca_(lw.m.t_u64);
    Vx negslot = lw.alloca_(lw.m.t_u64);   // 1 = the signed value was negative
    for (usz i = 0; i < n.child_count && lw.live(); i++)
    {
        Node* c = n.children[i];
        if (c == null) { continue; }
        if (c.kind == Nk.N_EXPR_STRING)
        {
            usz off = coff[i];
            usz dl = clen[i];
            for (usz j = 0; j < dl; j++)
            {
                Vx cur = lw.load(curslot.p, lw.m.t_usz);
                Vx dsti = lw.binop(ABIN_ADD, cur, lw.lit_int((long)j, lw.m.t_usz));
                if (has_dyn) { lw.bounds(dsti, lw.lit_int(4096, lw.m.t_usz)); }
                Vx gi2 = lw.coerce(dsti, lw.m.t_i64);
                Vx[2] gi; gi[0] = lw.lit_int(0, lw.m.t_i64); gi[1] = gi2;
                Vx ep = lw.gep(buf.p, buft, &gi[0], 2, u8t);
                char bb = acc[off + j];
                lw.store(ep.p, lw.lit_int((long)bb, u8t));
            }
            Vx cur2 = lw.load(curslot.p, lw.m.t_usz);
            lw.store(curslot.p, lw.binop(ABIN_ADD, cur2, lw.lit_int((long)dl, lw.m.t_usz)));
        }
        else
        {
            Vx v = lw.expr(c, null);
            if (!lw.live()) { return lw.unit(); }
            AirTyp* fel = lw.fat_elem(v.t);
            bool isfat = fel != null && air_util::ty_eq(fel, u8t);
            bool israw = !isfat && v.t.tag == ATYP_PTR && v.t.arg_count > 0 && air_util::ty_eq(v.t.args[0], u8t);
            if ((isfat || israw) && !has_dyn)
            {
                lw.err(c, "a string-valued interpolation needs the run-time-sized buffer (the static type of this expression was not known at sizing time)", null);
                return lw.unit();
            }
            if (isfat || israw)
            {
                // byte-copy the value to the cursor: a fat str walks
                // {ptr,len}; a raw *u8 walks to the NUL. Every store is
                // bounds-guarded (has_dyn), so an over-long run traps
                // instead of smashing the frame.
                Vx sp;
                Vx sl;
                if (isfat)
                {
                    sp = lw.field_of(v, "ptr", 0, lw.ptr(u8t));
                    sl = lw.coerce(lw.field_of(v, "len", 1, lw.m.t_usz), lw.m.t_u64);
                }
                else
                {
                    sp = v;
                    sl = lw.lit_int(0, lw.m.t_u64);   // unused on the raw path
                }
                lw.store(magslot.p, lw.lit_int(0, lw.m.t_u64));
                usz fh = lw.blk("si.fhead"); usz fb = lw.blk("si.fbody"); usz fx = lw.blk("si.fexit");
                lw.t_jump0(fh); lw.cur = fh;
                Vx fi = lw.load(magslot.p, lw.m.t_u64);
                Vx fmore;
                if (isfat) { fmore = lw.binop(ABIN_LT, fi, sl); }
                else
                {
                    Vx[1] ix1; ix1[0] = lw.coerce(fi, lw.m.t_i64);
                    Vx srcp = lw.gep(sp.p, u8t, &ix1[0], 1, u8t);
                    Vx b0 = lw.load(srcp.p, u8t);
                    fmore = lw.binop(ABIN_NEQ, lw.coerce(b0, lw.m.t_u64), lw.lit_int(0, lw.m.t_u64));
                }
                lw.t_cond(fmore, fb, fx);
                lw.cur = fb;
                Vx byte;
                {
                    Vx[1] ix1; ix1[0] = lw.coerce(fi, lw.m.t_i64);
                    Vx srcp = lw.gep(sp.p, u8t, &ix1[0], 1, u8t);
                    byte = lw.load(srcp.p, u8t);
                }
                Vx dst = lw.load(curslot.p, lw.m.t_usz);
                if (has_dyn) { lw.bounds(dst, lw.lit_int(4096, lw.m.t_usz)); }
                Vx[2] gi; gi[0] = lw.lit_int(0, lw.m.t_i64); gi[1] = lw.coerce(dst, lw.m.t_i64);
                Vx ep = lw.gep(buf.p, buft, &gi[0], 2, u8t);
                lw.store(ep.p, byte);
                lw.store(curslot.p, lw.binop(ABIN_ADD, dst, lw.lit_int(1, lw.m.t_usz)));
                lw.store(magslot.p, lw.binop(ABIN_ADD, fi, lw.lit_int(1, lw.m.t_u64)));
                lw.t_jump0(fh);
                lw.cur = fx;
                continue;
            }
            AirTypTag vt = v.t.tag;
            bool isint = (vt >= AirTypTag.ATYP_I8 && vt <= AirTypTag.ATYP_U128)
                      || vt == AirTypTag.ATYP_ISZ || vt == AirTypTag.ATYP_USZ;
            if (!isint)
            {
                lw.err(c, "string interpolation takes integer and string expressions (floats and pointers to non-u8 need an explicit conversion)", null);
                return lw.unit();
            }
            bool sgn = air_util::ty_is_signed(v.t);
            Vx vi = lw.coerce(v, lw.m.t_i64);
            lw.store(negslot.p, lw.lit_int(0, lw.m.t_u64));
            if (sgn)
            {
                Vx negc = lw.binop(ABIN_LT, vi, lw.lit_int(0, lw.m.t_i64));
                usz bn = lw.blk("si.neg"); usz bp = lw.blk("si.pos"); usz bj = lw.blk("si.join");
                lw.t_cond(negc, bn, bp);
                lw.cur = bn;
                lw.store(negslot.p, lw.lit_int(1, lw.m.t_u64));
                lw.store(magslot.p, lw.binop(ABIN_SUB, lw.lit_int(0, lw.m.t_u64), lw.coerce(vi, lw.m.t_u64)));
                lw.t_jump0(bj);
                lw.cur = bp;
                lw.store(magslot.p, lw.coerce(vi, lw.m.t_u64));
                lw.t_jump0(bj);
                lw.cur = bj;
            }
            else
            {
                lw.store(magslot.p, lw.coerce(v, lw.m.t_u64));
            }
            lw.store(idxslot.p, lw.lit_int(20, lw.m.t_u64));
            usz hd = lw.blk("si.digit"); usz bd = lw.blk("si.dback"); usz dx = lw.blk("si.dexit");
            lw.t_jump0(hd); lw.cur = hd;
            Vx m = lw.load(magslot.p, lw.m.t_u64);
            Vx ix = lw.load(idxslot.p, lw.m.t_u64);
            Vx d = lw.binop(ABIN_MOD, m, lw.lit_int(10, lw.m.t_u64));
            Vx ch = lw.binop(ABIN_ADD, d, lw.lit_int(48, lw.m.t_u64));
            {
                Vx[2] gi; gi[0] = lw.lit_int(0, lw.m.t_i64); gi[1] = lw.coerce(ix, lw.m.t_i64);
                Vx ep = lw.gep(scratch.p, sct, &gi[0], 2, u8t);
                lw.store(ep.p, lw.coerce(ch, u8t));
            }
            Vx m2 = lw.binop(ABIN_DIV, m, lw.lit_int(10, lw.m.t_u64));
            lw.store(magslot.p, m2);
            lw.store(idxslot.p, lw.binop(ABIN_SUB, ix, lw.lit_int(1, lw.m.t_u64)));
            Vx more = lw.binop(ABIN_NEQ, m2, lw.lit_int(0, lw.m.t_u64));
            lw.t_cond(more, bd, dx);
            lw.cur = bd;
            lw.t_jump0(hd);
            lw.cur = dx;
            // the sign (only when the value was negative)
            usz sn = lw.blk("si.sign"); usz sj = lw.blk("si.signed");
            Vx negv = lw.load(negslot.p, lw.m.t_u64);
            Vx isneg = lw.binop(ABIN_NEQ, negv, lw.lit_int(0, lw.m.t_u64));
            lw.t_cond(isneg, sn, sj);
            lw.cur = sn;
            Vx i3 = lw.load(idxslot.p, lw.m.t_u64);
            {
                Vx[2] gi; gi[0] = lw.lit_int(0, lw.m.t_i64); gi[1] = lw.coerce(i3, lw.m.t_i64);
                Vx ep = lw.gep(scratch.p, sct, &gi[0], 2, u8t);
                lw.store(ep.p, lw.lit_int(45, u8t));
            }
            lw.store(idxslot.p, lw.binop(ABIN_SUB, i3, lw.lit_int(1, lw.m.t_u64)));
            lw.t_jump0(sj);
            lw.cur = sj;
            // copy scratch[run_start .. 20] to the cursor; idxslot holds
            // run_start - 1 after the digit/sign handling, so jump it forward
            {
                Vx j0 = lw.load(idxslot.p, lw.m.t_u64);
                lw.store(idxslot.p, lw.binop(ABIN_ADD, j0, lw.lit_int(1, lw.m.t_u64)));
            }
            usz chd = lw.blk("si.copy"); usz cbd = lw.blk("si.cback"); usz cex = lw.blk("si.cexit");
            lw.t_jump0(chd); lw.cur = chd;
            Vx jj = lw.load(idxslot.p, lw.m.t_u64);
            Vx cmore = lw.binop(ABIN_LE, jj, lw.lit_int(20, lw.m.t_u64));
            lw.t_cond(cmore, cbd, cex);
            lw.cur = cbd;
            {
                Vx[2] gi3; gi3[0] = lw.lit_int(0, lw.m.t_i64); gi3[1] = lw.coerce(jj, lw.m.t_i64);
                Vx sp = lw.gep(scratch.p, sct, &gi3[0], 2, u8t);
                Vx cv = lw.load(sp.p, u8t);
                Vx dst = lw.load(curslot.p, lw.m.t_usz);
                if (has_dyn) { lw.bounds(dst, lw.lit_int(4096, lw.m.t_usz)); }
                Vx[2] gi; gi[0] = lw.lit_int(0, lw.m.t_i64); gi[1] = lw.coerce(dst, lw.m.t_i64);
                Vx ep = lw.gep(buf.p, buft, &gi[0], 2, u8t);
                lw.store(ep.p, cv);
                lw.store(curslot.p, lw.binop(ABIN_ADD, dst, lw.lit_int(1, lw.m.t_usz)));
                lw.store(idxslot.p, lw.binop(ABIN_ADD, jj, lw.lit_int(1, lw.m.t_u64)));
            }
            lw.t_jump0(chd);
            lw.cur = cex;
        }
    }
    if (!lw.live()) { return lw.unit(); }
    {
        Vx dst = lw.load(curslot.p, lw.m.t_usz);
        if (has_dyn) { lw.bounds(dst, lw.lit_int(4096, lw.m.t_usz)); }
        Vx[2] gi; gi[0] = lw.lit_int(0, lw.m.t_i64); gi[1] = lw.coerce(dst, lw.m.t_i64);
        Vx ep = lw.gep(buf.p, buft, &gi[0], 2, u8t);
        lw.store(ep.p, lw.lit_int(0, u8t));
    }
    Vx[2] zi; zi[0] = lw.lit_int(0, lw.m.t_i64); zi[1] = lw.lit_int(0, lw.m.t_i64);
    Vx r = lw.gep(buf.p, buft, &zi[0], 2, u8t);
    if (want != null && lw.is_str_t(want)) { return lw.mk_fat(want, r, lw.coerce(lw.load(curslot.p, lw.m.t_usz), lw.m.t_i64)); }
    return r;
}

fn Vx Low.array_lit(Low* lw, Node* n, AirTyp* want)
{
    // A literal bound to a RAW POINTER (`let xs : *i64 = [10, 20, 30]` or the
    // repeat form `[v; n]`): materialize the array into a stack slot and bind
    // element 0's address. Same stack-copy semantics array_to_slice already
    // gives slice bindings of array values; `alloc [T; n]` stays the explicit
    // heap form. Computed elements are ordinary expressions, evaluated in
    // source order into the slot.
    if (want != null && want.tag == ATYP_PTR)
    {
        AirTyp* el = want.args[0];
        if (el == null) { lw.err(n, "array literal bound to a pointer without a known element type", null); return lw.unit(); }
        AirTyp* rat = null;
        Vx slot;
        if (n.p.aux == 8)
        {
            slot = lw.repeat_slot(n, null, &rat);
            if (!lw.live() || rat == null) { return lw.unit(); }
        }
        else
        {
            usz cnt = n.child_count;
            rat = air_ir::air_mk_typ_array(lw.a, el, (long)cnt);
            slot = lw.alloca_(rat);
            for (usz i = 0; i < cnt; i++)
            {
                Vx v = lw.expr(n.children[i], el);
                if (el != null) { v = lw.coerce_arg(n.children[i], v, el); }
                if (!lw.live()) { return lw.unit(); }
                Vx[2] gi; gi[0] = lw.lit_int(0, lw.m.t_i64); gi[1] = lw.lit_int((long)i, lw.m.t_i64);
                Vx ep = lw.gep(slot.p, rat, &gi[0], 2, el);
                lw.store(ep.p, v);
            }
        }
        Vx[2] zi; zi[0] = lw.lit_int(0, lw.m.t_i64); zi[1] = lw.lit_int(0, lw.m.t_i64);
        return lw.gep(slot.p, rat, &zi[0], 2, el);
    }
    if (n.p.aux == 8)   // the repeat form
    {
        AirTyp* rat = null; Vx sl = lw.repeat_slot(n, want, &rat);
        if (!lw.live() || rat == null) { return lw.unit(); }
        Vx lv = lw.load(sl.p, rat);
        AirTyp* wf = (want != null && want.tag != ATYP_ARRAY) ? lw.fat_elem(want) : null;
        if (wf != null && !lw.is_str_t(want)) { return lw.array_to_slice(lv, want); }
        return lv;
    }
    AirTyp* el = null; AirTyp* sl = null;
    if (want != null && want.tag == ATYP_ARRAY) { el = want.args[0]; }
    else if (want != null) { AirTyp* fe = lw.fat_elem(want); if (fe != null && !lw.is_str_t(want)) { el = fe; sl = want; } }
    Vx[1024] vs; usz cnt = 0;
    for (usz i = 0; i < n.child_count; i++)
    {
        if (cnt >= 1024) { lw.unsup(n, "array literal with more than 1024 elements (use a constant global table)"); return lw.unit(); }
        Vx v = lw.expr(n.children[i], el);
        if (el == null) { el = v.t; }
        if (el != null) { v = lw.coerce_arg(n.children[i], v, el); }
        vs[cnt] = v; cnt++;
    }
    if (el == null) { lw.err(n, "empty array literal without a known element type", null); return lw.unit(); }
    AirTyp* at = air_ir::air_mk_typ_array(lw.a, el, (long)cnt);
    Vx v;
    if (cnt > 64)   // a long literal is built in memory: alloca, one store per element, one load
    {
        Vx slot = lw.alloca_(at);
        for (usz i = 0; i < cnt; i++)
        {
            Vx[2] gi; gi[0] = lw.lit_int(0, lw.m.t_i64); gi[1] = lw.lit_int((long)i, lw.m.t_i64);
            Vx ep = lw.gep(slot.p, at, &gi[0], 2, el);
            lw.store(ep.p, vs[i]);
        }
        v = lw.load(slot.p, at);
    }
    else
    {
        AirPrd* p = air_ir::air_new_AirPrd(lw.a); p.tag = APRD_ARRAY;
        for (usz i = 0; i < cnt; i++) { p.add_sub(vs[i].p); }
        v = lw.let_(p, at, "_arr");
    }
    if (sl != null) { return lw.array_to_slice(v, sl); }
    return v;
}
fn bool Low.is_str_t(Low* lw, AirTyp* t)
{
    if (t == null || t.tag != ATYP_NOMINAL) { return false; }
    for (usz i = 0; i < lw.nfat; i++) { if (lw.fats[i].is_str && seq(lw.fats[i].ty.name, t.name)) { return true; } }
    return false;
}
// Is `t` the UNTYPED pointer `ptr` (AIR spells it `p.u8`)? Only this spelling
// may stand in for an arbitrary pointer type at a call boundary: a typed
// pointer is a different address, and treating it as interchangeable would be
// a real type error rather than a missing conversion.
fn bool Low.is_untyped_ptr(Low* lw, AirTyp* t)
{
    if (t == null || t.tag != ATYP_PTR || t.args[0] == null) { return false; }
    AirTyp* e = t.args[0];
    return air_util::ty_is_int(e) && air_util::ty_bits(e) == 8 && !air_util::ty_is_signed(e);
}



// ── untagged unions ───────────────────────────────────────────────────────
fn AirTyp* Low.union_ty(Low* lw, Node* decl)
{
    /*
     Mark BEFORE the memo check, exactly as enum_for does. This function EMITS a
     `data` declaration for the union on first sight, so the declaration is
     lowered by definition; without the mark the audit reports every emitted
     union as UNLOWERED, which is an instrument that lies about the thing it
     exists to measure.
    */
    if (lw.audit && decl != null) { air_audit::mark_tree(decl); }
    for (usz i = 0; i < lw.nuni; i++) { if (lw.unis[i].decl == decl) { return lw.unis[i].ty; } }
    if (lw.nuni >= 64) { lw.unsup(decl, "more than 64 union types"); return null; }
    UniI* u = &lw.unis[lw.nuni]; lw.nuni++;
    u.decl = decl; u.nf = 0; u.words = 1;
    char* base = lw.dname(decl); if (base == null) { base = "Union"; }
    char* nm = lw.dup(base); int k = 1;
    while (true)
    {
        bool clash = false;
        for (usz i = 0; i + 1 < lw.nuni; i++) { if (seq(lw.unis[i].ty.name, nm)) { clash = true; } }
        for (usz i = 0; i < lw.nst; i++) { if (seq(lw.sts[i].name, nm)) { clash = true; } }
        for (usz i = 0; i < lw.nen; i++) { if (seq(lw.ens[i].name, nm)) { clash = true; } }
        if (!clash) { break; }
        char[160] b; k++; snprintf(&b[0], 160, "%s.%d", base, k); nm = lw.dup(&b[0]);
    }
    u.ty = lw.nominal(nm);
    for (usz i = 0; i < decl.child_count; i++)
    {
        Node* f = decl.children[i]; if (f == null || f.kind != Nk.N_DECL_FIELD) { continue; }
        if (u.nf >= 12) { lw.unsup(decl, "union with more than 12 fields"); return null; }
        AirTyp* ft = lw.ty(f.type_ann); if (ft == null) { return null; }
        u.fnames[u.nf] = lw.dup(lw.text(f)); u.ft[u.nf] = ft; u.nf++;
        usz w = lw.words(ft); if (w > u.words) { u.words = w; }
    }
    AirDecl* d = air_ir::air_mk_decl(lw.a, ADECL_DATA, nm);
    AirCtorDecl* c = air_ir::air_mk_ctor_decl(lw.a, nm);
    c.result_ty = u.ty; d.add_ctor(c);
    c.add_field(air_ir::air_mk_field(lw.a, lw.dup("bits"), air_ir::air_mk_typ_array(lw.a, lw.m.t_i64, (long)u.words), AMULT_UNR));
    lw.m.add_decl(d);
    return u.ty;
}
fn UniI* Low.uni_of(Low* lw, AirTyp* t)
{
    if (t == null || t.tag != ATYP_NOMINAL) { return null; }
    for (usz i = 0; i < lw.nuni; i++) { if (seq(lw.unis[i].ty.name, t.name)) { return &lw.unis[i]; } }
    return null;
}
fn AirTyp* Low.uni_field(Low* lw, UniI* u, char* f)
{
    if (f == null) { return null; }
    for (usz i = 0; i < u.nf; i++) { if (seq(u.fnames[i], f)) { return u.ft[i]; } }
    return null;
}
fn Vx Low.union_lit(Low* lw, Node* n, Node* r)
{
    AirTyp* ut = lw.union_ty(r); UniI* u = lw.uni_of(ut);
    if (ut == null || u == null) { return lw.unit(); }
    Vx slot = lw.alloca_(ut);
    // zero the whole block first: bytes outside the written field are defined
    AirPrd* z = air_ir::air_new_AirPrd(lw.a); z.tag = APRD_ARRAY;
    for (usz i = 0; i < u.words; i++) { AirPrd* zi = air_ir::air_mk_int(lw.a, 0); zi.ty = lw.m.t_i64; z.add_sub(zi); }
    Vx zv = lw.let_(z, air_ir::air_mk_typ_array(lw.a, lw.m.t_i64, (long)u.words), "_z");
    Vx zr; AirPrd* rec = air_ir::air_new_AirPrd(lw.a); rec.tag = APRD_RECORD;
    AirFieldInit* f0 = air_ir::air_new_AirFieldInit(lw.a); f0.name = lw.dup("bits"); f0.value = zv.p; rec.push_rec(f0);
    zr = lw.let_(rec, ut, "_u0");
    lw.store(slot.p, zr);
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* fi = n.children[i]; if (fi == null || fi.kind != Nk.N_EXPR_FIELD_INIT || fi.child_count == 0) { continue; }
        char* fnm = lw.text(fi); AirTyp* ft = lw.uni_field(u, fnm);
        if (ft == null) { lw.err(fi, "field is not declared", fnm); return lw.unit(); }
        Vx v = lw.expr(fi.children[0], ft); v = lw.coerce_arg(fi, v, ft);
        Vx pp = lw.coerce(slot, lw.ptr(ft));
        lw.store(pp.p, v);
    }
    return lw.load(slot.p, ut);
}

// ── enums ─────────────────────────────────────────────────────────────────
fn char* Low.dname(Low* lw, Node* n)   // a declaration's own name (variants: the first child is a payload TYPE)
{
    if (n != null && lw.it != null && n.name_id != 0) { char* t = lw.it.text(n.name_id); if (t != null && t[0] != 0) { return t; } }
    return lw.text(n);
}
// 8-byte words a value of this type occupies inside an enum payload (an over-approximation, never less than its size)
fn usz Low.words(Low* lw, AirTyp* t)
{
    if (t == null) { return 1; }
    switch (t.tag)
    {
        case ATYP_UNIT: return 0;
        case ATYP_ARRAY: return (usz)t.ival * lw.words(t.args[0]);
        case ATYP_TUPLE: { usz w = 0; for (usz i = 0; i < t.arg_count; i++) { w += lw.words(t.args[i]); } return w; }
        case ATYP_NOMINAL:
        {
            AirDecl* d = lw.data_of(t);
            if (d == null || d.ctor_count == 0) { return 1; }
            usz w = 0; AirCtorDecl* c = d.ctors[0];
            for (usz i = 0; i < c.field_count; i++) { w += lw.words(c.fields[i].ty); }
            return w;
        }
        default:
            if (air_util::ty_is_int(t) && air_util::ty_bits(t) > 64) { return (usz)((air_util::ty_bits(t) + 63) / 64); }
            return 1;
    }
}
fn Enm* Low.enum_for(Low* lw, Node* decl)
{
    if (lw.audit && decl != null) { air_audit::mark_tree(decl); }
    for (usz i = 0; i < lw.nen; i++) { if (lw.ens[i].decl == decl) { return &lw.ens[i]; } }
    if (lw.nen >= 256) { lw.unsup(decl, "more than 256 enum types"); return null; }
    Enm* e = &lw.ens[lw.nen]; lw.nen++;
    e.decl = decl; e.nv = 0; e.words = 1; e.nm = 0;
    char* base = lw.dname(decl); if (base == null) { base = "Enum"; }
    char* nm = lw.dup(base); int k = 1;
    while (true)
    {
        bool clash = false;
        for (usz i = 0; i + 1 < lw.nen; i++) { if (seq(lw.ens[i].name, nm)) { clash = true; } }
        for (usz i = 0; i < lw.nst; i++) { if (seq(lw.sts[i].name, nm)) { clash = true; } }
        if (!clash) { break; }
        char[160] b; k++; snprintf(&b[0], 160, "%s.%d", base, k); nm = lw.dup(&b[0]);
    }
    e.name = nm; e.ty = lw.nominal(nm);
    for (usz i = 0; i < decl.child_count; i++)
    {
        Node* vn = decl.children[i];
        if (vn == null || vn.kind != Nk.N_DECL_VARIANT) { continue; }
        if (e.nv >= 96) { lw.unsup(decl, "enum with more than 96 variants"); return null; }
        VarI* vi = &e.v[e.nv]; e.nv++;
        vi.name = lw.dname(vn); vi.decl = vn; vi.nf = 0;
        for (usz b = 0; b < 12; b++) { vi.box[b] = false; }
        usz off = 0;
        for (usz j = 0; j < vn.child_count; j++)
        {
            Node* tn = vn.children[j]; if (tn == null || !pfront_core::is_type(tn.kind)) { continue; }
            if (vi.nf >= 12) { lw.unsup(vn, "variant with more than 12 payload fields"); return null; }
            AirTyp* ft = lw.ty(tn); if (ft == null) { return null; }
            // B04: a payload field whose type is the enum ITSELF is stored as
            // one heap-pointer word. Sizing it by lw.words() would ask for the
            // size of the enum being built (its decl is only registered after
            // this loop) and fall back to one word, so `Node(Tree, Tree)`
            // reserved 2 words -- 16 bytes for 48 bytes of children -- and
            // every sibling field overlapped. By-value recursion cannot be
            // laid out at all; the box keeps the record finite and the
            // children reachable. (Tuples/structs containing the enum are
            // still unsized -- those need a rewrite, not a word.)
            bool boxed = ft.tag == ATYP_NOMINAL && lw.data_of(ft) == null && seq(ft.name, nm);
            vi.box[vi.nf] = boxed;
            vi.ft[vi.nf] = ft; vi.off[vi.nf] = off; vi.nf++;
            off += boxed ? 1 : lw.words(ft);
        }
        if (off > e.words) { e.words = off; }
    }
    AirDecl* d = air_ir::air_mk_decl(lw.a, ADECL_DATA, nm);
    AirCtorDecl* c = air_ir::air_mk_ctor_decl(lw.a, nm);
    c.result_ty = e.ty; d.add_ctor(c);
    c.add_field(air_ir::air_mk_field(lw.a, lw.dup("tag"), lw.m.t_i64, AMULT_UNR));
    c.add_field(air_ir::air_mk_field(lw.a, lw.dup("payload"), air_ir::air_mk_typ_array(lw.a, lw.m.t_i64, (long)e.words), AMULT_UNR));
    lw.m.add_decl(d);
    return e;
}
fn Enm* Low.enum_of_ty(Low* lw, AirTyp* t)
{
    if (t == null || t.tag != ATYP_NOMINAL) { return null; }
    for (usz i = 0; i < lw.nen; i++) { if (seq(lw.ens[i].name, t.name)) { return &lw.ens[i]; } }
    return null;
}
fn long Low.variant_index(Low* lw, Enm* e, char* name, Node* decl)
{
    for (usz i = 0; i < e.nv; i++) { if ((decl != null && e.v[i].decl == decl) || (name != null && seq(e.v[i].name, name))) { return (long)i; } }
    return -1;
}
// typed pointer to payload field `i` of variant `vi` inside the enum stored at `slot`
// address of the pointer WORD holding a boxed payload field: typed
// ptr(ptr(T)) so a load through it yields the pointer VALUE (air_c's load
// takes its form from the address's pointee, so a ptr(T)-typed address would
// load the whole enum record instead of reading the word)
fn Vx Low.payload_box_ptr(Low* lw, Vx slot, Enm* e, usz vi, usz i)
{
    Vx[3] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int(1, lw.m.t_i32); ix[2] = lw.lit_int((long)e.v[vi].off[i], lw.m.t_i64);
    Vx g = lw.gep(slot.p, e.ty, &ix[0], 3, lw.m.t_i64);
    return lw.coerce(g, lw.ptr(lw.ptr(e.v[vi].ft[i])));
}
fn Vx Low.payload_ptr(Low* lw, Vx slot, Enm* e, usz vi, usz i)
{
    Vx[3] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int(1, lw.m.t_i32); ix[2] = lw.lit_int((long)e.v[vi].off[i], lw.m.t_i64);
    Vx g = lw.gep(slot.p, e.ty, &ix[0], 3, lw.m.t_i64);
    return lw.coerce(g, lw.ptr(e.v[vi].ft[i]));
}
fn Vx Low.variant_value(Low* lw, Enm* e, usz vi, Node** argn, usz na, Node* at)
{
    VarI* v = &e.v[vi];
    if (na != v.nf) { lw.err(at, "wrong number of payload values for the variant", v.name); return lw.unit(); }
    Vx[MAXA] av;
    for (usz i = 0; i < na; i++) { av[i] = lw.expr(argn[i], v.ft[i]); av[i] = lw.coerce_arg(argn[i], av[i], v.ft[i]); }
    return lw.variant_pack(e, vi, &av[0], na);
}
fn Vx Low.variant_pack(Low* lw, Enm* e, usz vi, Vx* av, usz na)
{
    VarI* v = &e.v[vi];
    if (!lw.live()) { return lw.unit(); }
    Vx slot = lw.alloca_(e.ty);
    Vx[2] ti; ti[0] = lw.lit_int(0, lw.m.t_i64); ti[1] = lw.lit_int(0, lw.m.t_i32);
    Vx tg = lw.gep(slot.p, e.ty, &ti[0], 2, lw.m.t_i64);
    lw.store(tg.p, lw.lit_int((long)vi, lw.m.t_i64));
    // ZERO every payload word before storing the variant's fields. Unused
    // words must read as 0, not garbage: enum == compares the whole record
    // byte-wise (B13), and a garbage word would make A(1) != A(1).
    for (usz w = 0; w < e.words; w++)
    {
        Vx[3] zx; zx[0] = lw.lit_int(0, lw.m.t_i64); zx[1] = lw.lit_int(1, lw.m.t_i32); zx[2] = lw.lit_int((long)w, lw.m.t_i64);
        Vx zp = lw.gep(slot.p, e.ty, &zx[0], 3, lw.m.t_i64);
        lw.store(zp.p, lw.lit_int(0, lw.m.t_i64));
    }
    for (usz i = 0; i < na; i++)
    {
        if (lw.is_unit_t(v.ft[i])) { continue; }
        if (v.box[i])
        {
            Vx bb = lw.payload_box_ptr(slot, e, vi, i);
            Vx bp = lw.heap_box(v.ft[i]);
            lw.store(bp.p, av[i]);
            lw.store(bb.p, bp);
        }
        else { Vx pp = lw.payload_ptr(slot, e, vi, i); lw.store(pp.p, av[i]); }
    }
    return lw.load(slot.p, e.ty);
}
// ── set-theoretic unions: a tagged record over the member types ──
fn void Low.flatten_union(Low* lw, Node* t, AirTyp** out, usz* n, bool inter)
{
    if (t == null) { return; }
    if ((!inter && t.kind == Nk.N_TY_UNION) || (inter && t.kind == Nk.N_TY_INTERSECT))
    {
        for (usz i = 0; i < t.child_count; i++) { lw.flatten_union(t.children[i], out, n, inter); }
        return;
    }
    if (t.kind == Nk.N_TY_NAME && t.resolved != null && t.resolved.kind == Nk.N_DECL_TYPE && t.resolved.type_ann != null
        && ((!inter && t.resolved.type_ann.kind == Nk.N_TY_UNION) || (inter && t.resolved.type_ann.kind == Nk.N_TY_INTERSECT)))
    { lw.flatten_union(t.resolved.type_ann, out, n, inter); return; }
    AirTyp* m = lw.ty(t); if (m == null) { return; }
    for (usz i = 0; i < *n; i++) { if (air_util::ty_eq(out[i], m)) { return; } }
    if (*n < 8) { out[*n] = m; *n = *n + 1; }
}
fn AirTyp* Low.union_enum_ty(Low* lw, AirTyp** ms, usz nm)
{
    for (usz i = 0; i < lw.nen; i++)
    {
        Enm* e = &lw.ens[i]; if (e.nm != nm) { continue; }
        bool same = true;
        for (usz j = 0; j < nm; j++) { if (!air_util::ty_eq(e.um[j], ms[j])) { same = false; } }
        if (same) { return e.ty; }
    }
    if (lw.nen >= 256) { lw.unsup(null, "more than 256 enum/union types"); return null; }
    Enm* e = &lw.ens[lw.nen]; lw.nen++;
    e.decl = null; e.nv = 0; e.words = 1; e.nm = nm;
    char[300] bb; usz bn = (usz)snprintf(&bb[0], 300, "Union");
    for (usz j = 0; j < nm; j++) { bn += (usz)snprintf(&bb[0] + bn, (usz)(300 - bn), "."); bn = mang(ms[j], &bb[0], bn, 300); }
    e.name = lw.dup(&bb[0]); e.ty = lw.nominal(e.name);
    for (usz j = 0; j < nm; j++)
    {
        e.um[j] = ms[j];
        VarI* vi = &e.v[e.nv]; e.nv++;
        char[16] vn; snprintf(&vn[0], 16, "m%d", (int)j);
        vi.name = lw.dup(&vn[0]); vi.decl = null; vi.nf = 1; vi.ft[0] = ms[j]; vi.off[0] = 0;
        usz w = lw.words(ms[j]); if (w > e.words) { e.words = w; }
    }
    AirDecl* d = air_ir::air_mk_decl(lw.a, ADECL_DATA, e.name);
    AirCtorDecl* c = air_ir::air_mk_ctor_decl(lw.a, e.name);
    c.result_ty = e.ty; d.add_ctor(c);
    c.add_field(air_ir::air_mk_field(lw.a, lw.dup("tag"), lw.m.t_i64, AMULT_UNR));
    c.add_field(air_ir::air_mk_field(lw.a, lw.dup("payload"), air_ir::air_mk_typ_array(lw.a, lw.m.t_i64, (long)e.words), AMULT_UNR));
    lw.m.add_decl(d);
    return e.ty;
}
// `u as T` for a union `u`: switch on the tag, convert the active member, join
fn Vx Low.union_cast(Low* lw, Vx u, AirTyp* to, Enm* e)
{
    if (!lw.live()) { return lw.unit(); }
    Vx slot = lw.alloca_(e.ty); lw.store(slot.p, u);
    Vx tag = lw.field_of(u, "tag", 0, lw.m.t_i64);
    usz jb = lw.blk("ucast.join"); char* pn = lw.fresh("_uc");
    lw.blks[jb].pnames[0] = pn; lw.blks[jb].ptys[0] = to; lw.blks[jb].np = 1;
    for (usz i = 0; i < e.nv; i++)
    {
        usz arm = lw.blk("ucast.arm"); usz nxt = lw.blk("ucast.next");
        Vx eq = lw.binop(ABIN_EQ, tag, lw.lit_int((long)i, lw.m.t_i64));
        lw.t_cond(eq, arm, nxt);
        lw.cur = arm;
        Vx pp = lw.payload_ptr(slot, e, i, 0);
        Vx val = lw.load(pp.p, e.v[i].ft[0]);
        Vx cv = lw.cast(val, to);
        Vx[1] ja; ja[0] = cv; lw.t_jump(jb, &ja[0], 1);
        lw.cur = nxt;
    }
    lw.t_end(T_TRAP);
    lw.cur = jb;
    return lw.vref(pn, to);
}
// `E.V` / `E.V(args)`: the base names an enum
fn Enm* Low.enum_ctor_base(Low* lw, Node* base, char* name, long* vi)
{
    if (base == null || base.resolved == null || base.resolved.kind != Nk.N_DECL_ENUM) { return null; }
    Enm* e = lw.enum_for(base.resolved); if (e == null) { return null; }
    long k = lw.variant_index(e, name, null);
    if (k < 0) { return null; }
    *vi = k; return e;
}
// the enum that declares a variant NODE: used for module-qualified variant
// values (`m.lib.Color.Red`), which the resolver binds as a whole chain to the
// variant declaration (try_resolve_module_chain), not as `enum` + `variant`.
fn Enm* Low.enum_of_variant_decl(Low* lw, Node* vd)
{
    for (usz i = 0; i < lw.nen; i++)
    {
        for (usz k = 0; k < lw.ens[i].nv; k++)
        {
            if (lw.ens[i].v[k].decl == vd) { return &lw.ens[i]; }
        }
    }
    return null;
}
// pattern on an enum scrutinee: test the tag, then match the payload fields
fn bool Low.pat_variant(Low* lw, Enm* e, usz vi, Node** subs, usz nsub, Vx v, usz fail)
{
    Vx tag = lw.field_of(v, "tag", 0, lw.m.t_i64);
    Vx eq = lw.binop(ABIN_EQ, tag, lw.lit_int((long)vi, lw.m.t_i64));
    usz ok = lw.blk("pat.ok");
    lw.t_cond(eq, ok, fail); lw.cur = ok;
    if (nsub == 0) { return true; }
    VarI* vr = &e.v[vi];
    Vx slot = lw.alloca_(e.ty);
    lw.store(slot.p, v);
    for (usz i = 0; i < nsub && i < vr.nf; i++)
    {
        Vx pp = lw.payload_ptr(slot, e, vi, i);
        Vx val;
        if (vr.box[i])
        {
            // Read the heap-pointer WORD: through a ptr(ptr(T)) slot address,
            // so the load yields the pointer value instead of re-typing the
            // address (air_c's load derefs the address as its pointee).
            Vx bb = lw.payload_box_ptr(slot, e, vi, i);
            Vx bp = lw.load(bb.p, lw.ptr(vr.ft[i]));
            val = lw.load(bp.p, vr.ft[i]);
        }
        else { val = lw.load(pp.p, vr.ft[i]); }
        if (!lw.pat(subs[i], val, fail)) { return false; }
    }
    return true;
}

// ── expressions ────────────────────────────────────────────────────────────
fn bool Low.is_unit_t(Low* lw, AirTyp* t) { return t != null && t.tag == ATYP_UNIT; }

// the AirTyp of the element an `alloc` produces; count (when not constant) is lowered by the caller
fn AirTyp* Low.alloc_elem(Low* lw, Node* n, Node** count)
{
    Node* t = n.type_ann != null ? n.type_ann : (n.child_count > 0 ? n.children[0] : null);
    if (t == null) { return null; }
    if (t.kind == Nk.N_TY_ARRAY && t.child_count >= 2)
    {
        if (count != null) { *count = t.children[1]; }
        return lw.ty(t.children[0]);
    }
    if (pfront_core::is_type(t.kind)) { return lw.ty(t); }
    if (t.kind == Nk.N_EXPR_IDENT && t.resolved != null && t.resolved.kind == Nk.N_DECL_STRUCT) { return lw.struct_ty(t.resolved); }   // `alloc Grid`
    // `alloc i32`: a bare builtin scalar name. The resolver binds it in the
    // TYPE namespace, but builtins carry no declaration node, so `resolved` is
    // null and only `sym` says what the ident is -- the struct rule above
    // cannot see it, and it fell through to `return null` ("not lowered yet").
    // Check FIRST, convert second: the bound symbol must be a builtin type and
    // its name must land in the primitive table (the same table `lw.ty` uses
    // for N_TY_NAME, so type-naming stays in one place). Anything else keeps
    // this refusal -- handing a wrong guess to `lw.ty` would trade it for
    // `lw.unsup("type")`, a different and less useful error.
    if (t.kind == Nk.N_EXPR_IDENT && t.sym != null && t.sym.kind == pfront_core::SymKind.SYM_BUILTIN_TYPE)
    {
        char* nm = air_types::air_node_text(t, lw.it);
        AirTyp* pr = nm != null ? air_types::air_prim_ty(lw.m, nm) : null;
        if (pr != null && pr.tag != ATYP_STR && pr.tag != ATYP_BYTES) { return pr; }   // scalars only; `str`/`bytes` are fat and stay refused
    }
    return null;
}

fn Vx Low.lit(Low* lw, Node* n, AirTyp* want)
{
    switch (n.kind)
    {
        case Nk.N_EXPR_INT:
        {
            if (want != null && want.tag == ATYP_PTR && n.p.ival == 0)   // a bare `0` where a pointer is wanted is null
            { AirPrd* zp = air_ir::air_mk_prd_null(lw.a); zp.ty = want; Vx zr; zr.p = zp; zr.t = want; return zr; }
            AirTyp* t = want;
            if (t == null || !(air_util::ty_is_int(t) || air_util::ty_is_float(t)))
            {
                t = lw.m.t_i64;
                AirTyp* a = n.type_ann != null ? lw.ty_quiet(n.type_ann) : null;
                if (a != null && air_util::ty_is_int(a)) { t = a; }
            }
            if (n.p.width != 0 && !(n.p.aux == 99 && n.p.width == 64 && n.p.is_signed))   // an explicit suffix (`5u8`, `0xFFu32`) is the literal's type
            {
                char[16] sb; snprintf(&sb[0], 16, "%c%d", n.p.is_signed ? 'i' : 'u', (int)n.p.width);
                AirTyp* st = air_types::air_prim_ty(lw.m, &sb[0]);
                if (st != null && air_util::ty_is_int(st)) { t = st; }
            }
            if (air_util::ty_is_float(t))
            {
                AirPrd* f = air_ir::air_mk_float(lw.a, (double)(long)n.p.ival); f.ty = t; Vx r; r.p = f; r.t = t; return r;
            }
            return lw.lit_int((long)n.p.ival, t);
        }
        case Nk.N_EXPR_FLOAT:
        {
            AirTyp* t = (want != null && air_util::ty_is_float(want)) ? want : lw.m.t_f64;
            AirPrd* f = air_ir::air_mk_float(lw.a, n.p.fval); f.ty = t; Vx r; r.p = f; r.t = t; return r;
        }
        case Nk.N_EXPR_BOOL: return lw.lit_bool(n.p.ival != 0);
        case Nk.N_EXPR_CHAR: { AirTyp* t = (want != null && air_util::ty_is_int(want)) ? want : lw.m.t_char; return lw.lit_int((long)n.p.ival, t); }
        case Nk.N_EXPR_UNIT: return lw.unit();
        case Nk.N_EXPR_NULL:
        {
            AirTyp* t = (want != null && want.tag == ATYP_PTR) ? want : lw.ptr(lw.m.t_u8);
            AirPrd* p = air_ir::air_mk_prd_null(lw.a); p.ty = t; Vx r; r.p = p; r.t = t; return r;
        }
        case Nk.N_EXPR_STRING: case Nk.N_EXPR_BYTES:
        {
            usz sl = n.p.sptr == null ? 0 : (usz)n.p.slen;
            char* tmp = lw.a.dup(n.p.sptr == null ? (char*)"" : n.p.sptr, sl);
            usz dl = sl == 0 ? 0 : air_lower::lit_decode(n.p.sptr, sl, tmp);
            AirPrd* p = n.kind == Nk.N_EXPR_BYTES ? air_ir::air_mk_bytes(lw.a, tmp, dl) : air_ir::air_mk_str(lw.a, tmp, dl);
            Vx r; r.p = p; r.t = lw.ptr(lw.m.t_u8); p.ty = r.t;
            if (n.kind == Nk.N_EXPR_STRING && want != null && lw.is_str_t(want)) { return lw.mk_fat(want, r, lw.lit_int((long)dl, lw.m.t_i64)); }   // str = { ptr, len }
            return r;
        }
        default: break;
    }
    /*
     Not a literal. Every current caller pre-guards on kind -- 2680 lists the
     eight literal kinds and matches them into the case above, 2076 and 3030
     test the kind before calling -- and 2076 also rejects a non-literal tag on
     the way out, so this is not reachable today.

     Returning `lw.unit()` here would make a non-literal silently lower to unit,
     which is the failure this file has spent the day removing elsewhere: a
     well-formed .air for a construct the lowerer did not model. Refuse.
    */
    lw.unsup(n, "a non-literal expression reached the literal lowerer");
    return lw.unit();
}
// translate a type but do not report an unsupported one (hints only)
fn AirTyp* Low.ty_quiet(Low* lw, Node* t)
{
    int e0 = lw.errors; int f0 = lw.fn_errors;
    AirTyp* r = lw.ty(t);
    lw.errors = e0; lw.fn_errors = f0;
    return r;
}

fn VarB* Low.find_var_named(Low* lw, Node* id)
{
    char* nm = lw.text(id);
    if (nm == null) { return null; }
    for (usz i = lw.nvars; i > 0; i--)
    {
        char* vn = lw.text(lw.vars[i - 1].decl);
        if (vn != null && seq(vn, nm)) { return &lw.vars[i - 1]; }
    }
    return null;
}
// `let origin = 0` at the top level, never reassigned and without a type: a literal constant that takes the type of each use
fn Node* Low.lit_global_init(Low* lw, Node* r)
{
    if (r == null || r.kind != Nk.N_DECL_LET || r.child_count < 2 || r.type_ann != null || (r.flags & pfront_core::NF_MUT) != 0) { return null; }
    Node* pat = r.children[0]; Node* init = r.children[1];
    if (pat == null || pat.kind != Nk.N_PAT_IDENT || pat.type_ann != null || (pat.flags & (pfront_core::NF_MUT | pfront_core::NF_ADDR_TAKEN)) != 0 || (r.flags & pfront_core::NF_ADDR_TAKEN) != 0) { return null; }
    return lw.is_lit_init(init) ? init : null;
}
fn Vx Low.read_var(Low* lw, Node* id, AirTyp* want)
{
    Node* r = id.resolved;
    // A bare variant name is a nullary constructor: `None` is a value of its
    // enum, not a variable. The resolver labels it `variant 'None'`, but only the
    // call form (`Some(1)`) was routed to construction, so `None` fell through to
    // "name does not resolve to a local, function or global".
    if (r != null && r.kind == Nk.N_DECL_VARIANT && r.parent != null)
    {
        Enm* ve = lw.enum_for(r.parent);
        if (ve != null)
        {
            long vi = lw.variant_index(ve, null, r);
            if (vi >= 0) { return lw.variant_value(ve, (usz)vi, null, 0, id); }
        }
    }
    VarB* v = lw.find_var(r);
    if (v == null && r == null) { v = lw.find_var_named(id); }   // names inside type positions (`[u8; n + 1]`) are not resolved by the front end
    if (v != null)
    {
        if (v.slot) { return lw.load(v.p, v.t); }
        Vx x; x.p = v.p; x.t = v.t; return x;
    }
    if (r != null && (r.kind == Nk.N_DECL_FN || r.kind == Nk.N_DECL_EXTERN_FN))
    {
        FnInfo* f = lw.fn_for(r);
        if (f == null) { return lw.unit(); }
        lw.queue(f);
        // A named constant is a zero-argument DEFINITION in the emitted AIR
        // (`pub def K() : u64 = ret(7 : u64)`), not a variable, so a use of it has
        // to become a call. Referring to it by bare name leaves the name unbound
        // for the backend ("jump argument is unbound: K").
        if (f.is_const && f.lowering_const)
        {
            // The const's value refers to the const itself (`fn K : u64 = K` is a
            // cycle, and a duplicate name in the AST resolves here). Emitting a
            // call would make K call itself; report the cycle instead.
            lw.err(id, "a constant's value refers to the constant itself", f.name);
            return lw.unit();
        }
        if (f.is_const)
        {
            Ins* ci = lw.push(I_CALL); if (ci == null) { return lw.unit(); }
            ci.name = lw.fresh("_k"); ci.a = air_ir::air_mk_var(lw.a, f.name); ci.nargs = 0;
            Vx cr2; cr2.p = air_ir::air_mk_var(lw.a, ci.name); cr2.t = f.ret;
            return cr2;
        }
        Vx x; x.p = air_ir::air_mk_var(lw.a, f.name); x.t = f.fnty; return x;
    }
    if (r != null && r.kind == Nk.N_DECL_CONST)
    {
        Node* init = null;
        for (usz i = 0; i < r.child_count; i++) { Node* c = r.children[i]; if (c != null && pfront_core::is_expr(c.kind)) { init = c; } }
        if (init != null) { return lw.expr(init, r.type_ann != null ? lw.ty_quiet(r.type_ann) : null); }
    }
    if (r != null && r.kind == Nk.N_DECL_LET) { Node* li = lw.lit_global_init(r); if (li != null) { return lw.expr(li, want); } }
    if (r != null && (r.kind == Nk.N_DECL_STATIC || r.kind == Nk.N_DECL_LET))   // a top-level `let` is a global
    {
        GlInfo* g = lw.global_for(r);
        if (g == null) { return lw.unit(); }
        return lw.load(air_ir::air_mk_var(lw.a, g.name), g.ty);
    }
    lw.err(id, "name does not resolve to a local, function or global", lw.text(id));
    return lw.unit();
}
// the module an identifier names: resolved to one, or (the front end lets a same-named fn shadow it) looked up by name
fn bool Low.dotted_of(Low* lw, Node* b, char* buf, usz cap, usz* len)   // `a.b.c` made only of identifiers and field accesses
{
    if (b == null) { return false; }
    if (b.kind == Nk.N_EXPR_FIELD && b.child_count == 1) { if (!lw.dotted_of(b.children[0], buf, cap, len)) { return false; } }
    else if (b.kind != Nk.N_EXPR_IDENT) { return false; }
    char* nm = lw.dname(b); if (nm == null) { return false; }
    usz k = 0; while (nm[k] != 0) { k++; }
    if (*len + k + 2 >= cap) { return false; }
    if (*len > 0) { buf[*len] = '.'; (*len)++; }
    for (usz i = 0; i < k; i++) { buf[*len + i] = nm[i]; }
    *len += k; buf[*len] = 0; return true;
}
fn Node* Low.mod_of_ident(Low* lw, Node* b)
{
    if (b != null && b.kind == Nk.N_EXPR_FIELD)
    {
        char[200] pb; usz pl = 0;
        if (!lw.dotted_of(b, &pb[0], 200, &pl)) { return null; }
        return lw.module_root(&pb[0]);
    }
    if (b == null || b.kind != Nk.N_EXPR_IDENT) { return null; }
    Node* m = b.resolved;
    if (m != null && (m.kind == Nk.N_PROGRAM || m.kind == Nk.N_MODULE)) { return m; }
    if (m == null || m.kind == Nk.N_DECL_FN || m.kind == Nk.N_DECL_EXTERN_FN)
    {
        char* t = lw.dname(b); if (t == null) { return null; }
        return lw.module_root(t);
    }
    return null;
}
fn Node* Low.mod_member(Low* lw, Node* m, char* fnm, bool fns_only)
{
    for (usz i = 0; i < m.child_count; i++)
    {
        Node* d = m.children[i]; if (d == null) { continue; }
        bool isfn = d.kind == Nk.N_DECL_FN || d.kind == Nk.N_DECL_EXTERN_FN;
        if (!isfn && (fns_only || (d.kind != Nk.N_DECL_CONST && d.kind != Nk.N_DECL_STATIC && d.kind != Nk.N_DECL_LET))) { continue; }
        char* dn = lw.dname(d);
        if (dn != null && seq(dn, fnm)) { return d; }
    }
    return null;
}
// `mod.NAME` where `mod` is a module: rewrite the field access into a plain reference to the member declaration;
// `mod.f(args)` the front end could not resolve gets its callee
fn void Low.norm_modfields(Low* lw, Node* n, usz depth)
{
    if (n == null || depth > 400) { return; }
    for (usz i = 0; i < n.child_count; i++) { lw.norm_modfields(n.children[i], depth + 1); }
    if (n.child_count == 0 || n.children[0] == null) { return; }
    if (n.kind == Nk.N_EXPR_FIELD && n.child_count == 1)
    {
        Node* m = lw.mod_of_ident(n.children[0]); if (m == null) { return; }
        char* fnm = lw.dname(n); if (fnm == null) { return; }
        Node* d = lw.mod_member(m, fnm, false);
        if (d != null) { n.kind = Nk.N_EXPR_IDENT; n.resolved = d; n.child_count = 0; }
    }
    else if (n.kind == Nk.N_EXPR_METHOD && n.resolved == null)
    {
        Node* m = lw.mod_of_ident(n.children[0]); if (m == null) { return; }
        char* fnm = lw.dname(n); if (fnm == null) { return; }
        Node* d = lw.mod_member(m, fnm, true);
        if (d != null) { n.resolved = d; }
    }
}
// dotted module path of a `ty-path` (`str.string.String` -> prefix "str.string", last "String")
fn bool Low.tpath_flat(Low* lw, Node* t, char* buf, usz cap, usz* len, bool* last_seg)
{
    if (t == null) { return false; }
    if (t.kind == Nk.N_TY_NAME || t.kind == Nk.N_PATH_SEG)
    {
        char* nm = lw.dname(t); if (nm == null) { return false; }
        usz k = 0; while (nm[k] != 0) { k++; }
        if (*len + k + 2 >= cap) { return false; }
        if (*len > 0) { buf[*len] = '.'; (*len)++; }
        for (usz i = 0; i < k; i++) { buf[*len + i] = nm[i]; }
        *len += k; buf[*len] = 0; return true;
    }
    if (t.kind == Nk.N_TY_PATH)
    {
        for (usz i = 0; i < t.child_count; i++) { if (!lw.tpath_flat(t.children[i], buf, cap, len, last_seg)) { return false; } }
        return true;
    }
    return false;
}
fn Node* Low.module_root(Low* lw, char* dotted)
{
    usz dl = 0; while (dotted[dl] != 0) { dl++; }
    for (usz r = 0; r < lw.nroots; r++)
    {
        Node* root = lw.roots[r]; if (root == null) { continue; }
        for (usz i = 0; i < root.child_count; i++)
        {
            Node* c = root.children[i];
            if (c == null || c.kind != Nk.N_MODULE) { continue; }
            char* mn = lw.dname(c); if (mn == null) { break; }
            usz ml = 0; while (mn[ml] != 0) { ml++; }
            if (ml == dl && seq(mn, dotted)) { return root; }
            if (ml > dl && mn[ml - dl - 1] == '.' && seq(mn + (ml - dl), dotted)) { return root; }
            break;
        }
    }
    return null;
}
fn Node* Low.resolve_tpath(Low* lw, Node* t)
{
    if (t == null || t.kind != Nk.N_TY_PATH || t.child_count < 2) { return null; }
    Node* lastseg = t.children[t.child_count - 1];
    char* ln = lw.dname(lastseg); if (ln == null) { return null; }
    char[200] buf; usz len = 0; bool ls = false;
    if (!lw.tpath_flat(t.children[0], &buf[0], 200, &len, &ls)) { return null; }
    for (usz i = 1; i + 1 < t.child_count; i++) { if (!lw.tpath_flat(t.children[i], &buf[0], 200, &len, &ls)) { return null; } }
    Node* root = lw.module_root(&buf[0]); if (root == null) { return null; }
    for (usz i = 0; i < root.child_count; i++)
    {
        Node* d = root.children[i]; if (d == null) { continue; }
        if (d.kind != Nk.N_DECL_STRUCT && d.kind != Nk.N_DECL_UNION && d.kind != Nk.N_DECL_ENUM
            && d.kind != Nk.N_DECL_TYPE && d.kind != Nk.N_DECL_NEWTYPE) { continue; }
        char* dn = lw.dname(d); if (dn != null && seq(dn, ln)) { return d; }
    }
    return null;
}
fn void Low.queue(Low* lw, FnInfo* f) { if (!f.seen) { f.seen = true; f.queued = true; } }

// places: an address plus the type stored there
// ── value receivers ────────────────────────────────────────────────────────
// `recv.method(args)` desugars to `method(recv, args)` (UFCS), and the receiver
// takes the method's FIRST PARAMETER. A call argument must be a typed value,
// while `place()` -- the structural path to an address -- accepts just
// ident / field / index / deref of something addressable. So a receiver that IS
// a place takes the place reading, and every other receiver SHAPE is lowered
// once into a temporary slot and read back through it. Anything unknown refuses.
//
// The slot is keyed by the SOURCE node, not by a synthesised node: the receiver
// may be an arbitrary expression (`mk(6).area()`, `(if c then a else b).area()`)
// and lowering it twice would evaluate it twice.
fn bool Low.recv_slot(Low* lw, Node* n, Pl* out)
{
    switch (n.kind)
    {
        // A place reading succeeds where the value has an address: a mutable
        // local's slot, a global, a field/index/deref of one. It FAILS for an
        // immutable local, which is an SSA name with no address -- the slot
        // reading below materialises one. Both readings must compose: an
        // early `return` here made every immutable receiver refuse with
        // "not lowered yet (method call)".
        case Nk.N_EXPR_IDENT:
        case Nk.N_EXPR_FIELD:
        case Nk.N_EXPR_INDEX:
        case Nk.N_EXPR_DEREF:
        case Nk.N_EXPR_VOLATILE:
            if (lw.place(n, out)) { return true; }
            break;
        default: break;
    }
    AirTyp* t = lw.hint(n);
    if (t == null || t.tag == ATYP_UNIT || t.tag == ATYP_BOTTOM) { return false; }
    for (usz i = 0; i < lw.ntmps; i++)
    {
        if (lw.tmps[i].src == n) { out.ptr = air_ir::air_mk_var(lw.a, lw.tmps[i].name); out.t = lw.tmps[i].t; return true; }
    }
    if (lw.ntmps >= 256) { lw.unsup(n, "more than 256 value receivers in one function"); return false; }
    Vx v = lw.expr(n, t);
    if (!lw.live() || v.t == null) { return false; }
    Vx sl = lw.alloca_(v.t);
    lw.store(sl.p, v);
    lw.tmps[lw.ntmps].src = n; lw.tmps[lw.ntmps].name = lw.fresh("_recv"); lw.tmps[lw.ntmps].t = v.t;
    out.ptr = sl.p; out.t = v.t;
    lw.ntmps++;
    return true;
}

fn bool Low.place(Low* lw, Node* n, Pl* out)
{
    // A place is resolved structurally (ident / field-access / index / deref) by
    // this function, not dispatched through expr(), so its nodes are consumed
    // here even though nothing calls expr() on them.
    if (lw.audit && n != null) { air_audit::mark(n); }
    switch (n.kind)
    {
        case Nk.N_EXPR_VOLATILE: return n.child_count > 0 && lw.place(n.children[0], out);
        case Nk.N_EXPR_IDENT:
        {
            Node* r = n.resolved;
            VarB* v = lw.find_var(r);
            if (v != null && v.slot) { out.ptr = v.p; out.t = v.t; return true; }
            if (r != null && (r.kind == Nk.N_DECL_STATIC || r.kind == Nk.N_DECL_LET))
            {
                GlInfo* g = lw.global_for(r); if (g == null) { return false; }
                out.ptr = air_ir::air_mk_var(lw.a, g.name); out.t = g.ty; return true;
            }
            return false;
        }
        case Nk.N_EXPR_DEREF:
        {
            Vx p = lw.expr(n.children[0], null);
            AirTyp* e = lw.pointee(p.t);
            if (e == null) { lw.err(n, "dereference of a non-pointer", null); return false; }
            out.ptr = p.p; out.t = e; return true;
        }
        case Nk.N_EXPR_INDEX:
        {
            if (n.child_count < 2) { return false; }
            AirTyp* bt = lw.hint(n.children[0]);
            Vx i = lw.expr(n.children[1], lw.m.t_i64);
            if (bt != null && bt.tag == ATYP_ARRAY)
            {
                Pl bp;
                if (!lw.place(n.children[0], &bp))   // an array held as a value (a by-value parameter): spill it so it can be indexed by address
                {
                    Vx bv = lw.expr(n.children[0], bt); if (!lw.live()) { return false; }
                    Vx sl = lw.alloca_(bt); lw.store(sl.p, bv);
                    bp.ptr = sl.p; bp.t = bt;
                }
                Vx z = lw.lit_int(0, lw.m.t_i64); Vx[2] ix; ix[0] = z; ix[1] = lw.coerce(i, lw.m.t_i64);
                // Attach the certificate to this access, not to the enclosing
                // declaration or to an index expression that may itself index.
                bool proven = lw.unchecked == 0 && (n.flags & pfront_core::NF_BOUNDS_PROVEN) != 0 &&
                    bp.t != null && bp.t.tag == ATYP_ARRAY && bp.t.ival == bt.ival && ix[1].p != null && ix[1].p.tag == APRD_INT && ix[1].p.ival >= 0 && ix[1].p.ival < bt.ival;
                lw.bounds_n(proven ? n : null, ix[1], lw.lit_int(bt.ival, lw.m.t_i64));
                AirPrd* gp = air_ir::air_new_AirPrd(lw.a); gp.tag = APRD_GEP; gp.ty_arg = bp.t; gp.bval = proven;
                gp.add_sub(bp.ptr); gp.add_sub(ix[0].p); gp.add_sub(ix[1].p);
                Vx g = lw.let_(gp, lw.ptr(bt.args[0]), "_g");
                out.ptr = g.p; out.t = bt.args[0]; return true;
            }
            AirTyp* se = lw.fat_elem(bt);
            if (se != null)
            {
                Vx sv = lw.expr(n.children[0], null);
                Vx sp = lw.field_of(sv, "ptr", 0, lw.ptr(se)); Vx sn = lw.coerce(lw.field_of(sv, "len", 1, lw.m.t_usz), lw.m.t_i64);
                Vx ii = lw.coerce(i, lw.m.t_i64);
                lw.bounds_n(n, ii, sn);
                Vx[1] ix1; ix1[0] = ii;
                Vx g = lw.gep(sp.p, se, &ix1[0], 1, se);
                out.ptr = g.p; out.t = se; return true;
            }
            Vx b = lw.expr(n.children[0], null);
            AirTyp* e = lw.pointee(b.t);
            if (e == null) { lw.err(n, "indexing a value that is neither a pointer, an array nor a slice", null); return false; }
            Vx[1] ix; ix[0] = i.t != null && air_util::ty_is_int(i.t) ? i : lw.coerce(i, lw.m.t_i64);
            Vx g = lw.gep(b.p, e, &ix[0], 1, e);
            out.ptr = g.p; out.t = e; return true;
        }
        case Nk.N_EXPR_FIELD:
        {
            AirTyp* bt = lw.hint(n.children[0]);
            char* f = lw.text(n); long k = -1;
            if (bt == null || f == null) { return false; }
            {   // a union field is a typed view of offset 0
                AirTyp* ubt = bt.tag == ATYP_PTR ? bt.args[0] : bt;
                UniI* un = lw.uni_of(ubt);
                if (un != null)
                {
                    AirTyp* uft = lw.uni_field(un, f);
                    if (uft == null) { lw.err(n, "field is not declared", f); return false; }
                    AirPrd* base = null;
                    if (bt.tag == ATYP_PTR) { Vx bv = lw.expr(n.children[0], null); base = bv.p; }
                    else
                    {
                        Pl ub;
                        if (lw.place(n.children[0], &ub)) { base = ub.ptr; }
                        else { Vx bv = lw.expr(n.children[0], null); Vx sl = lw.alloca_(bv.t); lw.store(sl.p, bv); base = sl.p; }
                    }
                    Vx bp; bp.p = base; bp.t = lw.ptr(ubt);
                    Vx pp = lw.coerce(bp, lw.ptr(uft));
                    out.ptr = pp.p; out.t = uft; return true;
                }
            }
            if (bt.tag == ATYP_PTR)
            {
                AirTyp* st = bt.args[0]; AirTyp* ft = lw.field_ty(st, f, &k);
                if (ft == null) { lw.err(n, "field is not declared", f); return false; }
                Vx b = lw.expr(n.children[0], null);
                Vx[2] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int(k, lw.m.t_i32);
                Vx g = lw.gep(b.p, st, &ix[0], 2, ft);
                out.ptr = g.p; out.t = ft; return true;
            }
            AirTyp* ft = lw.field_ty(bt, f, &k);
            if (ft == null) { return false; }
            Pl bp;
            if (!lw.place(n.children[0], &bp)) { return false; }
            Vx[2] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int(k, lw.m.t_i32);
            Vx g = lw.gep(bp.ptr, bt, &ix[0], 2, ft);
            out.ptr = g.p; out.t = ft; return true;
        }
        default: return false;
    }
}

// theory rewrites (IRDL rule right-hand sides) build new call nodes whose callee identifier is not resolved: find the
// function by name in the program (the entry module first)
// A constant initialiser for a global, as a pure predicate tree (no instructions): scalar literals,
// null, string literals, and struct / tuple / array literals of constants.  null = not a constant.
// a VARIANT value as a constant record { tag, payload }: bare `Red` or
// qualified `Color.Red` in a global initialiser. Scalar payload fields are
// placed at their word offsets; anything non-scalar (boxed, float, array,
// string) refuses — those need a run-time initialiser.
fn AirPrd* Low.variant_const_of(Low* lw, Enm* e, usz vi, AirTyp* t, Node** args, usz na)
{
    if (e == null || t == null || t.name == null || e.name == null || !seq(t.name, e.name)) { return null; }
    VarI* v = &e.v[vi];
    if (na != v.nf) { return null; }
    AirPrd* p = air_ir::air_new_AirPrd(lw.a); p.tag = APRD_RECORD; p.ty = e.ty;
    AirFieldInit* tf = air_ir::air_new_AirFieldInit(lw.a); tf.name = lw.dup("tag");
    AirPrd* tv = air_ir::air_mk_int(lw.a, (long)vi); tv.ty = lw.m.t_i64; tf.value = tv;
    p.push_rec(tf);
    AirPrd* pay = air_ir::air_new_AirPrd(lw.a); pay.tag = APRD_ARRAY;
    pay.ty = air_ir::air_mk_typ_array(lw.a, lw.m.t_i64, (long)e.words);
    for (usz w = 0; w < e.words; w++)
    {
        AirPrd* zw = air_ir::air_mk_int(lw.a, 0); zw.ty = lw.m.t_i64;
        for (usz j = 0; j < na; j++)
        {
            if (v.box[j]) { return null; }   // a boxed field needs a heap box at run time
            if (v.off[j] != w) { continue; }
            AirPrd* fv = lw.const_init(args[j], v.ft[j]);
            if (fv == null || (fv.tag != APRD_INT && fv.tag != APRD_BOOL && fv.tag != APRD_CHAR)) { return null; }
            zw = fv; zw.ty = lw.m.t_i64;
        }
        pay.push_sub(zw);
    }
    AirFieldInit* pf = air_ir::air_new_AirFieldInit(lw.a); pf.name = lw.dup("payload"); pf.value = pay;
    p.push_rec(pf);
    return p;
}
fn AirPrd* Low.variant_const(Low* lw, Node* vd, AirTyp* t)
{
    Enm* e = lw.enum_of_variant_decl(vd);
    if (e == null) { return null; }
    long vi = lw.variant_index(e, null, vd);
    if (vi < 0) { return null; }
    return lw.variant_const_of(e, (usz)vi, t, null, 0);
}
fn AirPrd* Low.const_init(Low* lw, Node* e, AirTyp* t)
{
    if (e == null || t == null) { return null; }
    switch (e.kind)
    {
        case Nk.N_EXPR_INT: case Nk.N_EXPR_FLOAT: case Nk.N_EXPR_BOOL: case Nk.N_EXPR_CHAR: case Nk.N_EXPR_NULL: case Nk.N_EXPR_STRING: case Nk.N_EXPR_BYTES:
        {
            if (e.kind == Nk.N_EXPR_INT && t.tag == ATYP_PTR && e.p.ival != 0) { return null; }
            if (e.kind == Nk.N_EXPR_INT && t.tag == ATYP_PTR) { AirPrd* z = air_ir::air_mk_prd_null(lw.a); z.ty = t; return z; }
            if (e.kind == Nk.N_EXPR_STRING && !(t.tag == ATYP_PTR)) { return null; }
            Vx v = lw.lit(e, t);
            if (v.p == null || v.t == null || !air_util::ty_eq(v.t, t)) { return null; }
            if (v.p.tag != APRD_INT && v.p.tag != APRD_FLOAT && v.p.tag != APRD_BOOL && v.p.tag != APRD_NULL && v.p.tag != APRD_STRING && v.p.tag != APRD_BYTES && v.p.tag != APRD_CHAR) { return null; }
            return v.p;
        }
        case Nk.N_EXPR_UNARY:
        {
            if ((Tk)e.p.op != Tk.TOKEN_MINUS || e.child_count == 0 || e.children[0] == null) { return null; }
            Node* c0 = e.children[0];
            if (c0.kind == Nk.N_EXPR_INT && air_util::ty_is_int(t)) { AirPrd* r = air_ir::air_mk_int(lw.a, -(long)c0.p.ival); r.ty = t; return r; }
            if (c0.kind == Nk.N_EXPR_FLOAT && air_util::ty_is_float(t)) { AirPrd* r = air_ir::air_mk_float(lw.a, -c0.p.fval); r.ty = t; return r; }
            return null;
        }
        case Nk.N_EXPR_CAST:
        {
            if (e.child_count == 0 || e.children[0] == null) { return null; }
            AirTyp* to = lw.ty(e.type_ann); if (to == null || !air_util::ty_eq(to, t)) { return null; }
            Node* c0 = e.children[0];
            if (t.tag == ATYP_PTR && c0.kind == Nk.N_EXPR_INT && c0.p.ival == 0) { AirPrd* z = air_ir::air_mk_prd_null(lw.a); z.ty = t; return z; }
            if (t.tag == ATYP_PTR && c0.kind == Nk.N_EXPR_IDENT && c0.resolved != null && c0.resolved.kind == Nk.N_DECL_FN)   // `f as ptr`: the code address, a link-time constant
            {
                Vx fv = lw.expr(c0, null);
                if (fv.p != null && fv.p.tag == APRD_VAR && fv.t != null && fv.t.tag == ATYP_ARROW) { AirPrd* g = air_ir::air_mk_var(lw.a, fv.p.name); g.ty = t; return g; }
                return null;
            }
            return lw.const_init(c0, t);
        }
        case Nk.N_EXPR_STRUCT_LIT:
        {
            Node* r = e.resolved; if (r == null && e.child_count > 0) { r = e.children[0].resolved; }
            if (r == null || r.kind != Nk.N_DECL_STRUCT || t.tag != ATYP_NOMINAL) { return null; }
            AirDecl* d = lw.data_of(t); if (d == null || d.ctor_count != 1) { return null; }
            AirCtorDecl* c = d.ctors[0]; if (c.field_count > MAXA) { return null; }
            AirPrd*[MAXA] vals; bool[MAXA] seen;
            for (usz i = 0; i < MAXA; i++) { seen[i] = false; vals[i] = null; }
            for (usz i = 0; i < e.child_count; i++)
            {
                Node* fi = e.children[i];
                if (fi == null || fi.kind != Nk.N_EXPR_FIELD_INIT) { continue; }
                char* fnm = lw.text(fi); long k = -1;
                AirTyp* ft = fnm == null ? null : lw.field_ty(t, fnm, &k);
                if (ft == null || k < 0 || k >= (long)MAXA || fi.child_count == 0) { return null; }
                AirPrd* v = lw.const_init(fi.children[0], ft); if (v == null) { return null; }
                vals[(usz)k] = v; seen[(usz)k] = true;
            }
            AirPrd* p = air_ir::air_new_AirPrd(lw.a); p.tag = APRD_RECORD; p.ty = t;
            for (usz i = 0; i < c.field_count; i++)
            {
                if (!seen[i]) { return null; }
                AirFieldInit* fi = air_ir::air_new_AirFieldInit(lw.a);
                fi.name = c.fields[i].name; fi.value = vals[i];
                p.push_rec(fi);
            }
            return p;
        }
        case Nk.N_EXPR_TUPLE:
        {
            if (t.tag != ATYP_TUPLE || t.arg_count != e.child_count || e.child_count > MAXA) { return null; }
            AirPrd* p = air_ir::air_new_AirPrd(lw.a); p.tag = APRD_TUPLE; p.ty = t;
            for (usz i = 0; i < e.child_count; i++)
            {
                AirPrd* v = lw.const_init(e.children[i], t.args[i]); if (v == null) { return null; }
                p.push_sub(v);
            }
            return p;
        }
        case Nk.N_EXPR_ARRAY:
        {
            if (t.tag != ATYP_ARRAY) { return null; }
            if (e.p.aux == 8)   // [v; n]: only a zero fill is a constant we can write compactly
            {
                if (e.child_count == 0 || e.children[0] == null) { return null; }
                Node* f0 = e.children[0];
                bool zero = (f0.kind == Nk.N_EXPR_INT && f0.p.ival == 0) || (f0.kind == Nk.N_EXPR_BOOL && f0.p.ival == 0) || f0.kind == Nk.N_EXPR_NULL;
                if (!zero) { return null; }
                AirPrd* z = air_ir::air_mk_prd_unit(lw.a); z.ty = t; return z;   // zeroinitializer
            }
            if (t.ival != (long)e.child_count) { return null; }
            AirPrd* p = air_ir::air_new_AirPrd(lw.a); p.tag = APRD_ARRAY; p.ty = t;
            for (usz i = 0; i < e.child_count; i++)
            {
                AirPrd* v = lw.const_init(e.children[i], t.args[0]); if (v == null) { return null; }
                p.push_sub(v);
            }
            return p;
        }
        case Nk.N_EXPR_IDENT:
        {
            // B07c: a bare variant name (`let base : Color = Red`)
            if (e.resolved != null && e.resolved.kind == Nk.N_DECL_VARIANT) { return lw.variant_const(e.resolved, t); }
            // B07d: a global referencing another global's constant value
            if (e.resolved != null && (e.resolved.kind == Nk.N_DECL_LET || e.resolved.kind == Nk.N_DECL_STATIC))
            {
                GlInfo* g = lw.global_for(e.resolved);
                if (g != null && g.ad != null && g.ad.g_init != null && g.ty != null && air_util::ty_eq(g.ty, t)) { return g.ad.g_init; }
            }
            return null;
        }
        case Nk.N_EXPR_FIELD:
        {
            // B07c: a qualified variant (`Color.Red`); reuses the same
            // enum-ctor detection the lowering path uses
            if (e.resolved != null && e.resolved.kind == Nk.N_DECL_VARIANT) { return lw.variant_const(e.resolved, t); }
            long vi2 = -1;
            if (e.child_count > 0 && e.children[0] != null)
            {
                Enm* ee = lw.enum_ctor_base(e.children[0], lw.dname(e), &vi2);
                if (ee != null && vi2 >= 0) { return lw.variant_const_of(ee, (usz)vi2, t, null, 0); }
            }
            return null;
        }
        case Nk.N_EXPR_BINARY:
        {
            // B07d: `k * 2` — fold a binary over two constant operands
            if (e.child_count != 2 || e.children[0] == null || e.children[1] == null) { return null; }
            Tk op = (Tk)e.p.op;
            if (op != Tk.TOKEN_PLUS && op != Tk.TOKEN_MINUS && op != Tk.TOKEN_STAR && op != Tk.TOKEN_SLASH
                && op != Tk.TOKEN_AMP && op != Tk.TOKEN_PIPE && op != Tk.TOKEN_XOR && op != Tk.TOKEN_PERCENT) { return null; }
            AirPrd* a = lw.const_init(e.children[0], t); if (a == null || a.tag != APRD_INT) { return null; }
            AirPrd* b = lw.const_init(e.children[1], t); if (b == null || b.tag != APRD_INT) { return null; }
            long va = a.ival; long vb = b.ival; long vr;
            if (op == Tk.TOKEN_PLUS) { vr = va + vb; }
            else if (op == Tk.TOKEN_MINUS) { vr = va - vb; }
            else if (op == Tk.TOKEN_STAR) { vr = va * vb; }
            else if (op == Tk.TOKEN_SLASH) { if (vb == 0) { return null; } vr = va / vb; }
            else if (op == Tk.TOKEN_PERCENT) { if (vb == 0) { return null; } vr = va % vb; }
            else if (op == Tk.TOKEN_AMP) { vr = va & vb; }
            else if (op == Tk.TOKEN_PIPE) { vr = va | vb; }
            else { vr = va ^ vb; }   // TOKEN_CARET
            AirPrd* r = air_ir::air_mk_int(lw.a, vr); r.ty = t;
            return r;
        }
        default: return null;
    }
}

fn bool Low.is_extern_symbol(Low* lw, char* nm)
{
    for (usz r = 0; r < lw.nroots; r++)
    {
        Node* root = lw.roots[r]; if (root == null) { continue; }
        for (usz i = 0; i < root.child_count; i++)
        {
            Node* c = root.children[i];
            if (c == null || (c.kind != Nk.N_DECL_FN && c.kind != Nk.N_DECL_EXTERN_FN)) { continue; }
            usz esl = 0; char* esp = pfront_core::ext_sym_of(c, &esl);
            if (esp != null) { char[160] sb; usz k = esl < 159 ? esl : 159; for (usz j = 0; j < k; j++) { sb[j] = esp[j]; } sb[k] = 0; if (seq(&sb[0], nm)) { return true; } }
            else if (c.kind == Nk.N_DECL_EXTERN_FN) { char* cn = lw.text(c); if (cn != null && seq(cn, nm)) { return true; } }
        }
    }
    return false;
}
fn Node* Low.type_in_root(Low* lw, Node* root, char* nm)
{
    if (nm == null || root == null) { return null; }
    for (usz i = 0; i < root.child_count; i++)
    {
        Node* c = root.children[i];
        if (c == null) { continue; }
        if (c.kind != Nk.N_DECL_STRUCT && c.kind != Nk.N_DECL_UNION && c.kind != Nk.N_DECL_ENUM
            && c.kind != Nk.N_DECL_TYPE && c.kind != Nk.N_DECL_NEWTYPE) { continue; }
        char* cn = lw.text(c);
        if (cn != null && seq(cn, nm)) { return c; }
    }
    return null;
}
fn Node* Low.root_of(Low* lw, Node* d)
{
    for (usz r = 0; r < lw.nroots; r++)
    {
        Node* root = lw.roots[r]; if (root == null) { continue; }
        for (usz i = 0; i < root.child_count; i++) { if (root.children[i] == d) { return root; } }
    }
    return null;
}
fn Node* Low.fn_by_name(Low* lw, char* nm)
{
    if (nm == null) { return null; }
    for (usz r = 0; r < lw.nroots; r++)
    {
        Node* root = lw.roots[r]; if (root == null) { continue; }
        for (usz i = 0; i < root.child_count; i++)
        {
            Node* c = root.children[i];
            if (c == null || (c.kind != Nk.N_DECL_FN && c.kind != Nk.N_DECL_EXTERN_FN)) { continue; }
            char* cn = lw.text(c);
            if (cn != null && seq(cn, nm)) { return c; }
        }
    }
    return null;
}
// ── interfaces: `impl I for T` methods are resolved statically (every generic body is instantiated per type, so a method
// call has one target); there is no dynamic dispatch / dictionary yet ──
// ── `dyn I`: dynamic dispatch through a vtable ──
fn Node* Low.iface_named(Low* lw, char* nm)
{
    if (nm == null) { return null; }
    for (usz r = 0; r < lw.nroots; r++)
    {
        Node* root = lw.roots[r]; if (root == null) { continue; }
        for (usz i = 0; i < root.child_count; i++)
        {
            Node* c = root.children[i];
            if (c != null && c.kind == Nk.N_DECL_INTERFACE) { char* cn = lw.text(c); if (cn != null && seq(cn, nm)) { return c; } }
        }
    }
    return null;
}
fn AirTyp* Low.dyn_ty(Low* lw, Node* iface)
{
    for (usz i = 0; i < lw.ndyn; i++) { if (lw.dyns[i].iface == iface) { return lw.dyns[i].ty; } }
    if (lw.ndyn >= 24) { lw.unsup(iface, "more than 24 dyn interface types"); return null; }
    char[200] b; snprintf(&b[0], 200, "dyn.%s", lw.text(iface));
    char* name = lw.dup(&b[0]);
    AirTyp* t = lw.nominal(name);
    lw.dyns[lw.ndyn].iface = iface; lw.dyns[lw.ndyn].ty = t; lw.ndyn++;
    AirDecl* d = air_ir::air_mk_decl(lw.a, ADECL_DATA, name);
    AirCtorDecl* c = air_ir::air_mk_ctor_decl(lw.a, name);
    c.result_ty = t;
    d.add_ctor(c);
    c.add_field(air_ir::air_mk_field(lw.a, lw.dup("data"), lw.ptr(lw.m.t_u8), AMULT_UNR));
    c.add_field(air_ir::air_mk_field(lw.a, lw.dup("vt"), lw.ptr(lw.m.t_u8), AMULT_UNR));
    lw.m.add_decl(d);
    return t;
}
fn DynI* Low.dyn_of(Low* lw, AirTyp* t)
{
    if (t == null || t.tag != ATYP_NOMINAL) { return null; }
    for (usz i = 0; i < lw.ndyn; i++) { if (lw.dyns[i].ty == t || seq(lw.dyns[i].ty.name, t.name)) { return &lw.dyns[i]; } }
    return null;
}
// the dyn type of an expression's receiver (null when it is not a trait object)
fn DynI* Low.dyn_recv(Low* lw, Node* rv)
{
    if (rv == null) { return null; }
    int se = lw.errors; int sfe = lw.fn_errors;
    AirTyp* t = lw.hint(rv);
    lw.errors = se; lw.fn_errors = sfe;
    return lw.dyn_of(t);
}
fn bool Low.mentions_self(Low* lw, Node* t)
{
    if (t == null) { return false; }
    if (t.kind == Nk.N_TY_SELF) { return true; }
    if (t.kind == Nk.N_TY_NAME) { char* nm = air_types::air_node_text(t, lw.it); return nm != null && seq(nm, "Self"); }
    for (usz i = 0; i < t.child_count; i++) { if (lw.mentions_self(t.children[i])) { return true; } }
    return false;
}
fn Node* Low.dyn_method(Low* lw, Node* iface, char* nm, usz* idx)
{
    usz k = 0;
    for (usz i = 0; i < iface.child_count; i++)
    {
        Node* m = iface.children[i]; if (m == null || m.kind != Nk.N_DECL_FN) { continue; }
        char* mn = lw.text(m);
        if (mn != null && nm != null && seq(mn, nm)) { *idx = k; return m; }
        k++;
    }
    return null;
}
fn usz Low.dyn_nmethods(Low* lw, Node* iface)
{
    usz k = 0;
    for (usz i = 0; i < iface.child_count; i++) { Node* m = iface.children[i]; if (m != null && m.kind == Nk.N_DECL_FN) { k++; } }
    return k;
}
// the signature of a method as seen through the trait object: the receiver is `Self`, `*Self` or `&Self`; nothing else may mention Self
fn bool Low.dyn_sig(Low* lw, Node* m, AirTyp** ps, usz* np, AirTyp** rt)
{
    Node* tf = m.type_ann;
    if (tf == null || tf.kind != Nk.N_TY_FN || tf.child_count < 2) { lw.err(m, "interface method without a signature", lw.text(m)); return false; }
    usz cc = tf.child_count;
    if (cc > 0 && tf.children[cc - 1] != null && tf.children[cc - 1].kind == Nk.N_TY_EFFECT_ROW) { cc--; }
    Node* dom = tf.children[0];
    Node* recv = dom.kind == Nk.N_TY_TUPLE ? (dom.child_count > 0 ? dom.children[0] : null) : dom;
    if (recv == null || !lw.mentions_self(recv)) { lw.err(m, "a method without a Self receiver cannot be called through dyn", lw.text(m)); return false; }
    *np = 0;
    if (dom.kind == Nk.N_TY_TUPLE)
    {
        for (usz i = 1; i < dom.child_count; i++)
        {
            if (lw.mentions_self(dom.children[i])) { lw.err(m, "a method that takes Self besides the receiver cannot be called through dyn", lw.text(m)); return false; }
            if (*np >= MAXA - 1) { lw.unsup(m, "dyn method with more than 63 parameters"); return false; }
            AirTyp* e = lw.ty(dom.children[i]); if (e == null) { return false; }
            ps[*np] = e; *np = *np + 1;
        }
    }
    Node* rn = tf.children[cc - 1];
    if (lw.mentions_self(rn)) { lw.err(m, "a method that returns Self cannot be called through dyn", lw.text(m)); return false; }
    AirTyp* r = lw.ty(rn); if (r == null) { return false; }
    *rt = r;
    return true;
}
fn AirTyp* Low.dyn_ret(Low* lw, DynI* di, char* mname)
{
    usz k = 0; Node* m = lw.dyn_method(di.iface, mname, &k); if (m == null) { return null; }
    AirTyp*[MAXA] ps; usz np = 0; AirTyp* rt = null;
    int se = lw.errors; int sfe = lw.fn_errors;
    bool ok = lw.dyn_sig(m, &ps[0], &np, &rt);
    lw.errors = se; lw.fn_errors = sfe;
    return ok ? rt : null;
}
// the thunk the vtable holds for one method of T: (data: ptr, args..) -> ret; it loads the receiver and calls T's impl
fn FnInfo* Low.dyn_thunk(Low* lw, Node* iface, Node* m, AirTyp* t, Node* at)
{
    Node* im = lw.impl_method(t, lw.text(m));
    if (im == null) { lw.err(at, "this type does not implement the interface method", lw.text(m)); return null; }
    AirTyp*[MAXA] ps; usz np = 0; AirTyp* rt = null;
    if (!lw.dyn_sig(m, &ps[0], &np, &rt)) { return null; }
    FnInfo* tg = lw.fn_for(im); if (tg == null) { return null; }
    AirTyp* pt = lw.ptr(t);
    bool by_ptr = tg.np >= 1 && air_util::ty_eq(tg.pty[0], pt);
    if (tg.np != np + 1 || !(by_ptr || air_util::ty_eq(tg.pty[0], t)) || !air_util::ty_eq(tg.ret, rt)) { lw.err(at, "the impl's signature differs from the interface's (needed to build the vtable)", lw.text(m)); return null; }
    for (usz i = 0; i < np; i++) { if (!air_util::ty_eq(tg.pty[i + 1], ps[i])) { lw.err(at, "the impl's signature differs from the interface's (needed to build the vtable)", lw.text(m)); return null; } }
    char[240] b; usz n = (usz)snprintf(&b[0], 240, "dynthunk.%s.%s.", lw.text(iface), lw.text(m)); mang(t, &b[0], n, 240);
    for (usz i = 0; i < lw.nfn; i++) { if (lw.fns[i].is_dyn && seq(lw.fns[i].name, &b[0])) { return &lw.fns[i]; } }
    if (lw.nfn >= MAXFN) { lw.unsup(null, "more than 4096 functions"); return null; }
    lw.queue(tg);
    FnInfo* f = &lw.fns[lw.nfn]; lw.nfn++;
    f.name = lw.dup(&b[0]); f.is_dyn = true; f.adapt = tg; f.dself = t; f.decl = null;
    f.np = np + 1; f.pty[0] = lw.ptr(lw.m.t_u8);
    for (usz i = 0; i < np; i++) { f.pty[i + 1] = ps[i]; }
    f.ret = rt; f.fnty = lw.arrow(&f.pty[0], f.np, f.ret);
    lw.queue(f);
    return f;
}
fn void Low.lower_dynthunk(Low* lw, FnInfo* f)
{
    lw.cur_fn = f.name; lw.fn_errors = 0; lw.cur_node = null;
    lw.nb = 0; lw.nvars = 0; lw.ntmps = 0; lw.nloops = 0; lw.nhx = 0; lw.arm.on = false; lw.nnames = 0; lw.tmpn = 0; lw.nlexh = 0;
    lw.ret_ty = f.ret; lw.ndefer = 0; lw.in_replay = false;
    usz entry = lw.blk("entry"); lw.cur = entry;
    AirBinder*[MAXA] pb; Vx[MAXA] pv;
    for (usz i = 0; i < f.np; i++)
    {
        char* pnm = lw.fresh("a");
        pb[i] = air_ir::air_mk_binder(lw.a, pnm, f.pty[i], AMULT_UNR);
        pv[i] = lw.vref(pnm, f.pty[i]);
    }
    AirTyp* pt = lw.ptr(f.dself);
    Vx sp = lw.coerce(pv[0], pt);
    Vx recv = air_util::ty_eq(f.adapt.pty[0], f.dself) ? lw.load(sp.p, f.dself) : sp;
    Ins* ins = lw.push(I_CALL);
    ins.name = lw.fresh("_r"); ins.a = air_ir::air_mk_var(lw.a, f.adapt.name); ins.nargs = f.np;
    ins.args[0] = recv.p;
    for (usz i = 1; i < f.np; i++) { ins.args[i] = pv[i].p; }
    Vx r = lw.vref(ins.name, f.ret);
    if (f.ret.tag == ATYP_BOTTOM) { lw.t_end(T_UNREACH); } else { lw.finish_ret(r, null); }
    AirDecl* ad = air_ir::air_mk_decl(lw.a, ADECL_DEF, f.name);
    ad.is_pub = false;
    for (usz i = 0; i < f.np; i++) { ad.add_param(pb[i]); }
    ad.ret_ty = f.ret; ad.def_body = lw.assemble();
    lw.m.add_decl(ad); lw.fns_ok++;
}
// the constant vtable of (interface, T): one thunk address per method, in declaration order
fn char* Low.dyn_vtable(Low* lw, DynI* di, AirTyp* t, Node* at)
{
    char[240] b; usz n = (usz)snprintf(&b[0], 240, "vt.%s.", lw.text(di.iface)); mang(t, &b[0], n, 240);
    char* nm = lw.dup(&b[0]);
    for (usz i = 0; i < lw.ngl; i++) { if (seq(lw.gls[i].name, nm)) { return nm; } }
    usz nm_ = lw.dyn_nmethods(di.iface);
    if (nm_ == 0 || nm_ > 64) { lw.err(at, "a dyn interface needs 1 to 64 methods", lw.text(di.iface)); return null; }
    if (lw.ngl >= MAXGL) { lw.unsup(null, "more than 1024 globals"); return null; }
    AirTyp* pu8 = lw.ptr(lw.m.t_u8);
    AirTyp* at_ = air_ir::air_mk_typ_array(lw.a, pu8, (long)nm_);
    AirPrd* init = air_ir::air_new_AirPrd(lw.a); init.tag = APRD_ARRAY; init.ty = at_;
    for (usz i = 0; i < di.iface.child_count; i++)
    {
        Node* m = di.iface.children[i]; if (m == null || m.kind != Nk.N_DECL_FN) { continue; }
        FnInfo* th = lw.dyn_thunk(di.iface, m, t, at); if (th == null) { return null; }
        AirPrd* v = air_ir::air_mk_var(lw.a, th.name); v.ty = pu8;
        init.push_sub(v);
    }
    GlInfo* g = &lw.gls[lw.ngl]; g.decl = null; g.name = nm; g.ty = at_; lw.ngl++;
    AirDecl* ad = air_ir::air_mk_decl(lw.a, ADECL_GLOBAL, nm); ad.ret_ty = at_; ad.g_mut = false; ad.g_init = init;
    lw.m.add_decl(ad);
    return nm;
}
// a pointer to a concrete T becomes the trait object {data, vtable of T}
fn Vx Low.to_dyn(Low* lw, Vx a, DynI* di, Node* at)
{
    if (a.t == null || air_util::ty_eq(a.t, di.ty)) { return a; }
    if (a.t.tag != ATYP_PTR || a.t.args[0] == null || (air_util::ty_is_int(a.t.args[0]) && air_util::ty_bits(a.t.args[0]) == 8))
    { lw.err(at, "a dyn value is made from a pointer to a concrete type (write &x)", lw.text(di.iface)); return lw.unit(); }
    AirTyp* t = a.t.args[0];
    char* vt = lw.dyn_vtable(di, t, at); if (vt == null) { return lw.unit(); }
    if (!lw.live()) { return lw.unit(); }
    AirTyp* pu8 = lw.ptr(lw.m.t_u8);
    Vx data = lw.coerce(a, pu8);
    AirTyp* at_ = air_ir::air_mk_typ_array(lw.a, pu8, (long)lw.dyn_nmethods(di.iface));
    Vx vg = lw.gptr(vt, at_); Vx vp = lw.coerce(vg, pu8);
    AirPrd* p = air_ir::air_new_AirPrd(lw.a); p.tag = APRD_RECORD;
    AirFieldInit* f0 = air_ir::air_new_AirFieldInit(lw.a); f0.name = lw.dup("data"); f0.value = data.p;
    AirFieldInit* f1 = air_ir::air_new_AirFieldInit(lw.a); f1.name = lw.dup("vt"); f1.value = vp.p;
    p.push_rec(f0); p.push_rec(f1);
    return lw.let_(p, di.ty, "_dyn");
}
// d.m(args): load the thunk from the vtable and call it with the data pointer
fn Vx Low.dyn_call(Low* lw, Node* n, Node* recv, Node** args, usz nargs, DynI* di, char* mname)
{
    usz k = 0; Node* m = lw.dyn_method(di.iface, mname, &k);
    if (m == null) { lw.err(n, "the interface has no such method", mname); return lw.unit(); }
    AirTyp*[MAXA] ps; usz np = 0; AirTyp* rt = null;
    if (!lw.dyn_sig(m, &ps[0], &np, &rt)) { return lw.unit(); }
    if (nargs == 1 && np == 0 && args[0] != null && args[0].kind == Nk.N_EXPR_UNIT) { nargs = 0; }
    if (nargs != np) { lw.err(n, "wrong number of arguments", mname); return lw.unit(); }
    Vx d = lw.expr(recv, di.ty);
    Vx[MAXA] av;
    for (usz i = 0; i < np; i++) { av[i] = lw.expr(args[i], ps[i]); av[i] = lw.coerce_arg(args[i], av[i], ps[i]); }
    if (!lw.live()) { return lw.unit(); }
    AirTyp* pu8 = lw.ptr(lw.m.t_u8);
    Vx data = lw.field_of(d, "data", 0, pu8); Vx vt = lw.field_of(d, "vt", 1, pu8);
    Vx vtp = lw.coerce(vt, lw.ptr(pu8));
    Vx[1] ix; ix[0] = lw.lit_int((long)k, lw.m.t_i64);
    Vx slot = lw.gep(vtp.p, pu8, &ix[0], 1, pu8);
    Vx code = lw.load(slot.p, pu8);
    AirTyp*[MAXA1] fps; fps[0] = pu8; for (usz i = 0; i < np; i++) { fps[i + 1] = ps[i]; }
    AirTyp* fty = lw.arrow(&fps[0], np + 1, rt);
    Vx fp = lw.coerce(code, fty);
    Ins* ins = lw.push(I_CALL); if (ins == null) { return lw.unit(); }
    ins.name = lw.fresh("_r"); ins.a = fp.p; ins.nargs = np + 1; ins.args[0] = data.p;
    for (usz i = 0; i < np; i++) { ins.args[i + 1] = av[i].p; }
    Vx r = lw.vref(ins.name, rt);
    if (rt.tag == ATYP_BOTTOM) { lw.t_end(T_UNREACH); } else { lw.check_unw(); }
    return r;
}
// the impl method that `m(x, ..)` (a call node) dispatches to, chosen by the type of its first argument
fn Node* Low.iface_impl(Low* lw, Node* call, Node* ifn)
{
    if (call.child_count < 2 || call.children[1] == null) { return null; }
    int se = lw.errors; int sfe = lw.fn_errors;
    AirTyp* rt = lw.hint(call.children[1]);
    lw.errors = se; lw.fn_errors = sfe;
    return rt == null ? null : lw.impl_method(rt, lw.text(ifn));
}
// is `d` a method declaration inside an `interface`?
fn bool Low.is_iface_fn(Low* lw, Node* d)
{
    for (usz r = 0; r < lw.nroots; r++)
    {
        Node* root = lw.roots[r]; if (root == null) { continue; }
        for (usz i = 0; i < root.child_count; i++)
        {
            Node* it = root.children[i];
            if (it == null || it.kind != Nk.N_DECL_INTERFACE) { continue; }
            for (usz j = 0; j < it.child_count; j++) { if (it.children[j] == d) { return true; } }
        }
    }
    return false;
}
fn Node* Low.impl_target(Low* lw, Node* im)
{
    Node* tg = null;
    for (usz i = 0; i < im.child_count; i++) { Node* c = im.children[i]; if (c != null && pfront_core::is_type(c.kind)) { tg = c; } }   // `impl I for T`: the last type child; `impl T`: the only one
    return tg;
}
fn Node* Low.impl_method(Low* lw, AirTyp* self_t, char* mname)
{
    if (self_t == null || mname == null) { return null; }
    for (usz r = 0; r < lw.nroots; r++)
    {
        Node* root = lw.roots[r]; if (root == null) { continue; }
        for (usz i = 0; i < root.child_count; i++)
        {
            Node* im = root.children[i];
            if (im == null || im.kind != Nk.N_DECL_IMPL) { continue; }
            Node*[MAXTP] itp; usz n_itp = lw.typarams(im, &itp[0]);
            if (n_itp > 0) { continue; }
            Node* tg = lw.impl_target(im); if (tg == null) { continue; }
            int se = lw.errors; int sfe = lw.fn_errors;
            AirTyp* it = lw.ty(tg);
            lw.errors = se; lw.fn_errors = sfe;
            if (it == null || !air_util::ty_eq(it, self_t)) { continue; }
            for (usz j = 0; j < im.child_count; j++)
            {
                Node* m = im.children[j];
                if (m == null || m.kind != Nk.N_DECL_FN) { continue; }
                char* mn = lw.text(m);
                if (mn != null && seq(mn, mname)) { return m; }
            }
        }
    }
    return null;
}
// `recv.m(args)` where the receiver's type has an `impl` method m
fn Node* Low.method_target(Low* lw, Node* n)
{
    // n.resolved != null is fine now: the resolver may have bound the name as
    // a UFCS free function (B01) while an impl method with the same name takes
    // precedence — the receiver check below is what excludes module paths.
    if (n.child_count == 0 || n.children[0] == null) { return null; }
    Node* rv = n.children[0];
    if (rv.resolved != null && (rv.resolved.kind == Nk.N_DECL_EFFECT || rv.resolved.kind == Nk.N_DECL_ENUM || rv.resolved.kind == Nk.N_PROGRAM || rv.resolved.kind == Nk.N_MODULE || rv.resolved.kind == Nk.N_DECL_INTERFACE)) { return null; }
    int se = lw.errors; int sfe = lw.fn_errors;
    AirTyp* rt = lw.hint(rv);
    lw.errors = se; lw.fn_errors = sfe;
    if (rt == null) { return null; }
    return lw.impl_method(rt, lw.dname(n));
}
fn Vx Low.call_method(Low* lw, Node* n, Node* m, AirTyp* want)
{
    Node*[MAXA1] ar; usz nar = 0;
    for (usz i = 0; i < n.child_count && nar < MAXA; i++) { ar[nar] = n.children[i]; nar++; }   // the receiver is the first argument
    return lw.call_to_a(n, m, &ar[0], nar, want);
}
fn Vx Low.call(Low* lw, Node* n, AirTyp* want)
{
    if (n.child_count == 0) { return lw.unit(); }
    Node* cal = n.children[0];
    // the callee is resolved by NAME (callee_fn_a), never dispatched through expr(),
    // so mark it here or it reads as an unlowered node on every call.
    if (lw.audit && cal != null) { air_audit::mark_tree(cal); }
    if (lw.arm.on && lw.arm.kdecl != null && lw.is_resume(n, lw.arm.kdecl)) { return lw.resume_do(n.child_count > 1 ? n.children[1] : null, n); }
    Node* cr = cal.resolved;
    // An enum variant used as a callee is a CONSTRUCTOR, not a function:
    // `Some(1)` / `Cons(x, t)` build a value. variant_value() has always been
    // here (matching uses it), but nothing routed construction to it, so the
    // callee fell through to "not a function or a function value" and the whole
    // expression was refused -- enum construction was unimplemented for any
    // program, while enum *matching* worked.
    if (cr != null && cr.kind == Nk.N_DECL_VARIANT && cr.parent != null)
    {
        Enm* ve = lw.enum_for(cr.parent);
        if (ve == null) { lw.err(n, "variant whose enum type could not be built", lw.text(cr)); return lw.unit(); }
        long vi = lw.variant_index(ve, null, cr);
        if (vi < 0) { lw.err(n, "variant not found in its enum", lw.text(cr)); return lw.unit(); }
        return lw.variant_value(ve, (usz)vi, &n.children[1], n.child_count - 1, n);
    }
    if (cr == null && cal.kind == Nk.N_EXPR_IDENT) { cr = lw.fn_by_name(lw.text(cal)); }
    if (cr != null && cr.kind == Nk.N_DECL_FN && lw.is_iface_fn(cr))
    {
        // `area(x)` for an interface method: the same as `x.area()`; the receiver's type picks the impl
        if (n.child_count < 2 || n.children[1] == null) { lw.unsup(n, "interface method called with no receiver (the first argument selects the impl)"); return lw.unit(); }
        { DynI* dd = lw.dyn_recv(n.children[1]); if (dd != null) { return lw.dyn_call(n, n.children[1], &n.children[2], n.child_count - 2, dd, lw.text(cr)); } }
        Node* im = lw.iface_impl(n, cr);
        if (im == null) { lw.err(n, "no impl of this interface method for the type of the first argument", lw.text(cr)); return lw.unit(); }
        return lw.call_to(n, im, want);
    }
    if (cr == null || !(cr.kind == Nk.N_DECL_FN || cr.kind == Nk.N_DECL_EXTERN_FN))
    {
        // a call through a function VALUE (a closure record)
        AirTyp* ch = lw.hint(cal);
        if (ch == null || lw.clo_of(ch) == null) { lw.unsup(n, "call through a callee that is not a function or a function value"); return lw.unit(); }
        Vx cv = lw.expr(cal, null);
        return lw.call_clo(n, cv, lw.clo_of(cv.t));
    }
    return lw.call_to(n, cr, want);
}
// a call whose callee declaration is known; `n.children[1..]` are the arguments (a call node or a `Module.fn(..)` method node)
fn Vx Low.call_to(Low* lw, Node* n, Node* cr, AirTyp* want)
{
    Node*[MAXA1] ar; usz nar = 0;
    for (usz i = 1; i < n.child_count && nar < MAXA; i++) { ar[nar] = n.children[i]; nar++; }
    return lw.call_to_a(n, cr, &ar[0], nar, want);
}
fn Vx Low.call_to_a(Low* lw, Node* n, Node* cr, Node** args, usz nargs, AirTyp* want)
{
    FnInfo* f = lw.callee_fn_a(n, cr, args, nargs);
    if (f == null) { return lw.unit(); }
    lw.queue(f);
    usz na = nargs;
    // a single `()` argument means no arguments
    if (na == 1 && f.np == 0) { na = 0; }
    if (na != f.np && !(f.variadic && na >= f.np)) { lw.err(n, "wrong number of arguments", f.name); return lw.unit(); }
    Vx[MAXA] av;
    for (usz i = 0; i < na && i < MAXA; i++)
    {
        AirTyp* pt = i < f.np ? f.pty[i] : null;
        Vx a = lw.expr(args[i], pt);
        if (pt != null) { a = lw.coerce_arg(args[i], a, pt); }
        av[i] = a;
    }
    if (!lw.live()) { return lw.unit(); }
    if (f.ext && seq(f.name, "syscall"))   // libc's variadic `syscall(nr, a…)` is the AIR `syscall` instruction
    {
        if (na == 0 || na > 7) { lw.err(n, "syscall needs 1 to 7 operands", null); return lw.unit(); }
        Ins* si = lw.push(I_SYS); if (si == null) { return lw.unit(); }
        si.name = lw.fresh("_sys"); si.nargs = na;
        for (usz i = 0; i < na; i++) { Vx ci = lw.cast(av[i], lw.m.t_i64); si.args[i] = ci.p; }
        return lw.vref(si.name, lw.m.t_i64);
    }
    Ins* ins = lw.push(I_CALL); if (ins == null) { return lw.unit(); }
    ins.name = lw.fresh("_r"); ins.a = air_ir::air_mk_var(lw.a, f.name); ins.nargs = na;
    for (usz i = 0; i < na && i < MAXA; i++) { ins.args[i] = av[i].p; }
    if (na > MAXA) { lw.unsup(n, "call with more than 64 arguments"); }
    Vx r = lw.vref(ins.name, f.ret);
    if (f.ret.tag == ATYP_BOTTOM) { lw.t_end(T_UNREACH); }
    else if (!f.ext) { lw.check_unw(); }
    return r;
}
// an argument must already have the parameter's type (literals adopt it); anything else is a type error
fn Vx Low.coerce_arg(Low* lw, Node* at, Vx a, AirTyp* want)
{
    if (a.t == null || air_util::ty_eq(a.t, want)) { return a; }
    if (a.p != null && a.p.tag == APRD_INT && air_util::ty_is_int(want)) { return lw.lit_int(a.p.ival, want); }
    if (a.p != null && a.p.tag == APRD_INT && want.tag == ATYP_PTR && air_util::ty_is_int(a.t))   // the literal `0` as a pointer is null (a constant-folded `0 as *T`)
    {
        if (a.p.ival == 0) { AirPrd* np1 = air_ir::air_mk_prd_null(lw.a); np1.ty = want; Vx nr1; nr1.p = np1; nr1.t = want; return nr1; }
        return lw.coerce(lw.lit_int(a.p.ival, lw.m.t_usz), want);
    }
    Enm* ue = lw.enum_of_ty(want);
    if (ue != null && ue.nm > 0)   // a member flows into its union
    {
        for (usz i = 0; i < ue.nm; i++)
        {
            Vx m = a;
            if (air_util::ty_eq(ue.um[i], a.t) || (a.p != null && a.p.tag == APRD_INT && air_util::ty_is_int(ue.um[i]) && air_util::ty_is_int(a.t) == false))
            { Vx[1] av1; av1[0] = m; return lw.variant_pack(ue, i, &av1[0], 1); }
        }
    }
    if (a.t.tag == ATYP_ARROW && lw.clo_of(want) != null) { return lw.to_clo(a, want, at); }
    { DynI* dw = lw.dyn_of(want); if (dw != null) { return lw.to_dyn(a, dw, at); } }
    if (a.t.tag == ATYP_ARRAY && lw.fat_elem(want) != null && !lw.is_str_t(want) && air_util::ty_eq(a.t.args[0], lw.fat_elem(want))) {
        Pl pl;   // an array that has an address decays to a slice that ALIASES it
        if (at != null && (at.kind == Nk.N_EXPR_IDENT || at.kind == Nk.N_EXPR_FIELD || at.kind == Nk.N_EXPR_INDEX || at.kind == Nk.N_EXPR_DEREF)
            && lw.place(at, &pl) && air_util::ty_eq(pl.t, a.t)) { return lw.slice_at(pl.ptr, pl.t, want); }
        return lw.array_to_slice(a, want);
    }
    if (a.t.tag == ATYP_PTR && want.tag == ATYP_PTR)   // `ptr` is the untyped pointer: any pointer flows to it and back
    {
        AirTyp* ae = a.t.args[0]; AirTyp* we = want.args[0];
        if ((ae != null && air_util::ty_is_int(ae) && air_util::ty_bits(ae) == 8 && !air_util::ty_is_signed(ae)) || (we != null && air_util::ty_is_int(we) && air_util::ty_bits(we) == 8 && !air_util::ty_is_signed(we))) { return lw.coerce(a, want); }
    }
    // Integer conversion at a call boundary. Widening is always lossless and is
    // implicit; narrowing needs `as`. The signedness condition here used to
    // require matching signs even for a SAME-WIDTH conversion, so `i64` -> `u64`
    // (the ordinary case of passing a size to a `u64` parameter, e.g.
    // `os.linux.malloc(n as u64)`) was rejected as "u64 given, i64 wanted".
    // A same-width integer reinterpretation is exactly what `as` would produce,
    // so it is safe to apply here; widening into a narrower-magnitude unsigned
    // type is the only case that could lose a value, and that still requires `as`.
    if (air_util::ty_is_int(a.t) && air_util::ty_is_int(want))
    {
        usz ab = (usz)air_util::ty_bits(a.t); usz wb = (usz)air_util::ty_bits(want);
        if (ab < wb) { return lw.cast(a, want); }          // widening: lossless either way
        if (ab == wb) { return lw.cast(a, want); }         // same width: reinterpret, as `as` would
    }
    if (lw.lit_note(at, want)) { return a; }
    // §11.9 zero-cost structural polymorphism: a named struct whose shape
    // matches a `{ ... }`-declared parameter flows in unchanged.
    if (a.t.tag == ATYP_NOMINAL && want.tag == ATYP_NOMINAL && lw.struct_match(a.t, want))
    {
        pfront_core::g_st_match = pfront_core::g_st_match + 1;
        return lw.coerce(a, want);   // zero-cost: air_c re-types through the address, no conversion
    }
    /*
     THE RULE: a parameter (or declared type) of type `T` accepts an argument of
     type `p.T`, because the value crossed the boundary by reference; it is
     unwrapped with a LOAD from the reference, never ignored and never merely
     re-typed (a wrapper read as a value would verify and then be wrong).
     The untyped pointer `p.u8` (`ptr`) is also accepted where a 64-bit integer
     is wanted: AIR holds `ptr/ref/refmut` as 64-bit integers, so that
     conversion is the same-width reinterpret `as` would perform. Both cases
     only fire where the old comparison produced its hard error, so every
     conversion already accepted above keeps its own rule.

     THE SECOND RULE: a parameter of type `*T` accepts an argument of type
     `p.ptr`, because `ptr` and `*T` are the same 64-bit address and the
     argument is a REFERENCE TO THE SLOT that holds it: the slot is loaded as
     `ptr` and the loaded address re-tagged as `*T`. A typed `p.*U` is still
     refused, because that slot really holds a `*U` and reading it as a `*T`
     would be a different address, not the same one under another name.
    */
    if (a.t.tag == ATYP_PTR && a.p != null && a.p.tag != APRD_NULL && a.t.args[0] != null)
    {
        if (air_util::ty_eq(a.t.args[0], want)) { return lw.load(a.p, want); }
        if (air_util::ty_is_int(want) && air_util::ty_bits(want) == 64
            && air_util::ty_is_int(a.t.args[0]) && !air_util::ty_is_signed(a.t.args[0])
            && air_util::ty_bits(a.t.args[0]) == 8)
        {
            return lw.cast(a, want);   // the untyped `ptr` as its 64-bit integer value
        }
        // `p.ptr` where `*T` is wanted: read the untyped slot (a real load,
        // annotated with the slot's own type `ptr`), then re-tag the same
        // address as the `*T` the callee declared. Only the UNTYPED pointer
        // qualifies; `p.*U` for a typed `U` stays a refusal, because the slot
        // really does hold a `*U` and handing it back as a `*T` would be wrong.
        if (want.tag == ATYP_PTR && lw.is_untyped_ptr(a.t.args[0]))
        {
            Vx raw = lw.load(a.p, a.t.args[0]);
            return lw.coerce(raw, want);
        }
    }
    { char[200] lb; usz ln = mang(a.t, &lb[0], 0, 90); lb[ln] = 0; char[100] rb; usz rn = mang(want, &rb[0], 0, 90); rb[rn] = 0; char[320] mb; snprintf(&mb[0], 320, "%s given, %s wanted", &lb[0], &rb[0]); lw.err(at, "argument type differs from the parameter type", lw.dup(&mb[0])); }
    return a;
}

fn Vx Low.expr(Low* lw, Node* n, AirTyp* want)
{
    if (n == null) { return lw.unit(); }
    if (lw.fn_errors > 0) { return lw.unit(); }
    // audit: this node reached the live lowerer. Reporting compares marks against
    // a walk of the source tree, so anything the .air never mentions shows up.
    if (lw.audit) { air_audit::mark(n); }
    lw.cur_node = n;
    bool dsc = lw.discard; lw.discard = false;
    switch (n.kind)
    {
        case Nk.N_EXPR_INT: case Nk.N_EXPR_FLOAT: case Nk.N_EXPR_BOOL: case Nk.N_EXPR_CHAR: case Nk.N_EXPR_UNIT:
        case Nk.N_EXPR_NULL: case Nk.N_EXPR_STRING: case Nk.N_EXPR_BYTES:
            return lw.lit(n, want);
        case Nk.N_EXPR_IDENT: return lw.read_var(n, want);
        case Nk.N_BLOCK: lw.blk_discard = dsc || (want != null && !lw.carries(want)); return lw.block(n, want);
        case Nk.N_EXPR_BINARY: return lw.binary(n, want);
        case Nk.N_EXPR_UNARY: return lw.unary(n, want);
        case Nk.N_EXPR_CALL:
        {
            Vx cv2 = lw.call(n, want);
            /*
             NF_TAIL: theory_cps proved (after_app) that this call's
             continuation is the function's return -- never under a prompt,
             never effectful -- and clears the flag when a written `tail`
             annotation lies (W4200). Return the result directly instead of
             funneling it through the branch join: the emitted C becomes
             `tmp = f(x); return tmp;` inside the branch block, the shape
             gcc's tailc pass turns into a sibling call, so self-recursion
             runs in O(1) stack instead of one frame per level. Every branch
             that does not end here still joins as before; the dead block
             after t_ret is skipped by the live() guards the trap path
             already exercises.
            */
            if ((n.flags & pfront_core::NF_TAIL) != 0 && lw.live() && cv2.t != null)
            {
                if (lw.carries(cv2.t)) { lw.t_ret(cv2); } else { lw.t_ret(lw.unit()); }
            }
            return cv2;
        }
        case Nk.N_EXPR_CAST:
        {
            AirTyp* to = lw.ty(n.type_ann);
            if (to == null || n.child_count == 0) { return lw.unit(); }
            AirTyp* h = lw.hint(n.children[0]);
            // literals take the target type directly; everything else is evaluated at its own type
            Node* c0 = n.children[0];
            if (c0.kind == Nk.N_EXPR_INT && to.tag == ATYP_PTR)   // `0 as *T` is null; any other integer is an address
            {
                if (c0.p.ival == 0) { AirPrd* np0 = air_ir::air_mk_prd_null(lw.a); np0.ty = to; Vx nr; nr.p = np0; nr.t = to; return nr; }
                return lw.coerce(lw.lit_int((long)c0.p.ival, lw.m.t_usz), to);
            }
            bool lit0 = c0.kind == Nk.N_EXPR_INT || c0.kind == Nk.N_EXPR_FLOAT;
            Vx v = lw.expr(c0, lit0 ? to : h);
            { DynI* dcast = lw.dyn_of(to); if (dcast != null) { return lw.to_dyn(v, dcast, n); } }
            Enm* ce = lw.enum_of_ty(v.t);
            if (ce != null && ce.nm > 0) { return lw.union_cast(v, to, ce); }
            if (v.t != null && v.t.tag == ATYP_ARRAY && to.tag == ATYP_PTR)   // an array decays to the address of its storage (a stack slot of this function)
            {
                if (!lw.live()) { return lw.unit(); }
                Vx asl = lw.alloca_(v.t); lw.store(asl.p, v);
                return lw.cast(asl, to);
            }
            return lw.cast(v, to);
        }
        case Nk.N_EXPR_IF: lw.if_discard = dsc || (want != null && !lw.carries(want)); return lw.if_(n, want);
        case Nk.N_EXPR_WHILE: return lw.while_(n);
        case Nk.N_EXPR_FOR: return lw.for_(n);
        case Nk.N_EXPR_LOOP: return lw.loop_(n);
        case Nk.N_EXPR_MATCH: return lw.match_(n, want);
        case Nk.N_STMT_RETURN:
        {
            Vx v = n.child_count > 0 ? lw.expr(n.children[0], lw.ret_ty) : lw.unit();
            lw.finish_ret(v, n);
            return lw.unit();
        }
        case Nk.N_STMT_BREAK:
        {
            if (lw.nloops == 0) { lw.err(n, "break outside a loop", null); return lw.unit(); }
            lw.t_jump0(lw.loops[lw.nloops - 1].brk); return lw.unit();
        }
        case Nk.N_STMT_CONTINUE:
        {
            if (lw.nloops == 0) { lw.err(n, "continue outside a loop", null); return lw.unit(); }
            lw.t_jump0(lw.loops[lw.nloops - 1].cont); return lw.unit();
        }
        case Nk.N_STMT_EXPR: return n.child_count > 0 ? lw.expr(n.children[0], null) : lw.unit();
        case Nk.N_DECL_LET: lw.let_decl(n); return lw.unit();
        case Nk.N_STMT_DEFER: lw.register_defer(n); return lw.unit();
        case Nk.N_DECL_FN: return lw.unit();   // a nested fn is a top-level def of its own (it captures nothing); reached through its call sites
        case Nk.N_STMT_ASSIGN: case Nk.N_EXPR_ASSIGN: case Nk.N_STMT_COMPOUND_ASSIGN: lw.assign(n); return lw.unit();
        case Nk.N_EXPR_INDEX: case Nk.N_EXPR_FIELD: case Nk.N_EXPR_DEREF:
            if (n.kind == Nk.N_EXPR_INDEX && n.child_count > 1 && n.children[1] != null && n.children[1].kind == Nk.N_EXPR_RANGE) { return lw.slicing(n); }
        {
            Pl p;
            if (n.kind == Nk.N_EXPR_FIELD && n.child_count > 0)
            {
                long evi = -1; Enm* ee = lw.enum_ctor_base(n.children[0], lw.dname(n), &evi);   // `E.B`
                if (ee != null) { return lw.variant_value(ee, (usz)evi, null, 0, n); }
                // a module-qualified variant (`x.lib.Color.Red`): the resolver
                // bound the whole chain to the variant declaration
                if (n.resolved != null && n.resolved.kind == Nk.N_DECL_VARIANT)
                {
                    Enm* ev = lw.enum_of_variant_decl(n.resolved);
                    if (ev != null)
                    {
                        long vi2 = lw.variant_index(ev, null, n.resolved);
                        if (vi2 >= 0) { return lw.variant_value(ev, (usz)vi2, null, 0, n); }
                    }
                }
                AirTyp* abt = lw.hint(n.children[0]); char* af = lw.text(n);
                if (abt != null && abt.tag == ATYP_ARRAY && af != null && seq(af, "len")) { return lw.lit_int(abt.ival, lw.m.t_i64); }
                if (abt != null && af != null && seq(af, "len") && lw.fat_elem(abt) != null)   // the stored length is `usz`; the language-level `.len` is `i64`
                {
                    Vx sv = lw.expr(n.children[0], null); if (!lw.live()) { return lw.unit(); }
                    return lw.coerce(lw.field_of(sv, "len", 1, lw.m.t_usz), lw.m.t_i64);
                }
                if (abt != null && abt.tag == ATYP_TUPLE && n.p.aux == 1)   // `t.0`
                {
                    long ti = (long)n.p.ival;
                    if (ti >= (long)abt.arg_count) { lw.err(n, "tuple index out of range", null); return lw.unit(); }
                    Vx tb = lw.expr(n.children[0], abt);
                    Ins* pi = lw.push(I_PROJ); if (pi == null) { return lw.unit(); }
                    pi.name = lw.fresh("_p"); pi.a = tb.p; pi.idx = ti;
                    return lw.vref(pi.name, abt.args[ti]);
                }
            }
            if (lw.place(n, &p)) { return lw.load(p.ptr, p.t); }
            if (n.kind == Nk.N_EXPR_FIELD && n.child_count > 0)
            {
                AirTyp* bt = lw.hint(n.children[0]); char* f = lw.text(n); long k = -1;
                AirTyp* ft = (bt != null && f != null) ? lw.field_ty(bt, f, &k) : null;
                if (ft != null)
                {
                    Vx b = lw.expr(n.children[0], bt);
                    Ins* ins = lw.push(I_FIELD); if (ins == null) { return lw.unit(); }
                    ins.name = lw.fresh("_f"); ins.a = b.p; ins.fld = f; ins.idx = k;
                    return lw.vref(ins.name, ft);
                }
            }
            if (lw.fn_errors == 0) { lw.unsup(n, "this access path"); }
            return lw.unit();
        }
        case Nk.N_EXPR_REF:
        {
            Pl p;
            if (n.child_count > 0 && lw.place(n.children[0], &p)) { Vx r; r.p = p.ptr; r.t = lw.ptr(p.t); return r; }
            if (n.child_count == 0 || lw.fn_errors > 0) { return lw.unit(); }
            // `&e` of a value that has no address (an immutable `let`, a call result): the address of a stack copy
            Vx sv = lw.expr(n.children[0], (want != null && want.tag == ATYP_PTR) ? want.args[0] : null);
            if (!lw.live() || sv.t == null) { return lw.unit(); }
            Vx sl = lw.alloca_(sv.t); lw.store(sl.p, sv); return sl;
        }
        case Nk.N_EXPR_STRUCT_LIT: return lw.struct_lit(n, want);
        case Nk.N_EXPR_ARRAY: return lw.array_lit(n, want);
        case Nk.N_EXPR_INTERP: return lw.string_interp(n, want);
        case Nk.N_EXPR_LAMBDA: return lw.lambda(n, want);
        case Nk.N_EXPR_QUOTE: return lw.lambda(n, want);
        case Nk.N_EXPR_SPLICE:
        case Nk.N_EXPR_EVAL:
        {
            // code is a delayed computation: splicing or running it calls it
            if (n.child_count == 0) { return lw.unit(); }
            Vx cv = lw.expr(n.children[0], null);
            CloI* ci = lw.clo_of(cv.t);
            if (ci == null || ci.np != 0) { lw.err(n, "splice/eval of something that is not code", null); return lw.unit(); }
            Vx fp = lw.field_of(cv, "fn", 0, ci.fnty); Vx ep = lw.field_of(cv, "env", 1, lw.ptr(lw.m.t_u8));
            Ins* ins = lw.push(I_CALL); if (ins == null) { return lw.unit(); }
            ins.name = lw.fresh("_r"); ins.a = fp.p; ins.nargs = 1; ins.args[0] = ep.p;
            Vx r = lw.vref(ins.name, ci.ret); lw.check_unw(); return r;
        }
        case Nk.N_EXPR_PERFORM:
        {
            Node* eff = null; Node* op = null;
            if (n.child_count == 0 || !lw.eff_path(n.children[0], &eff, &op)) { lw.err(n, "perform of an unknown effect operation", null); return lw.unit(); }
            return lw.perform_op(eff, op, n.child_count > 1 ? &n.children[1] : null, n.child_count - 1, n);
        }
        case Nk.N_EXPR_HANDLE: return lw.handle(n, want);
        case Nk.N_EXPR_ASSERT:
        {
            if (n.child_count == 0) { return lw.unit(); }
            Vx c = lw.expr(n.children[0], lw.m.t_bool);
            if (!lw.live()) { return lw.unit(); }
            usz okb = lw.blk("assert.ok"); usz bad = lw.blk("assert.fail");
            lw.t_cond(c, okb, bad);
            lw.cur = bad; lw.t_end(T_TRAP);
            lw.cur = okb; return lw.unit();
        }
        case Nk.N_EXPR_POISON:   // an arbitrary value (a use of it is the program's undefined behaviour, which the optimiser may exploit)
            return lw.zero_of(want != null ? want : lw.m.t_i64);
        case Nk.N_EXPR_RESUME: return lw.resume_do(n.child_count > 0 ? n.children[0] : null, n);
        case Nk.N_EXPR_VOLATILE:
        {
            if (n.child_count == 0) { return lw.unit(); }
            Pl vp;
            if (lw.place(n.children[0], &vp)) { return lw.load_v(vp.ptr, vp.t); }
            return lw.expr(n.children[0], want);
        }
        case Nk.N_EXPR_ATOMIC: return lw.atomic_(n);
        case Nk.N_EXPR_FENCE:
        {
            if (n.p.ival < 1 || n.p.ival > 4) { lw.err(n, "a fence needs at least acquire ordering", null); return lw.unit(); }
            Ins* fi = lw.push(I_FENCE); if (fi != null) { fi.aord = (int)n.p.ival; }
            return lw.unit();
        }
        case Nk.N_EXPR_ASM: return lw.asm_(n);
        case Nk.N_EXPR_METHOD:
        {
            // `a.b.c(x)` / `module.fn(x)`: the path is resolved by name to a declaration
            // or a module, never evaluated as an expression, so mark it here.
            if (lw.audit && n.child_count > 0 && n.children[0] != null) { air_audit::mark_tree(n.children[0]); }
            if (n.child_count > 0 && n.children[0] != null && n.children[0].resolved != null && n.children[0].resolved.kind == Nk.N_DECL_EFFECT)
            {
                Node* eff = n.children[0].resolved; Node* op = lw.effect_op(eff, lw.dname(n));
                if (op == null) { lw.err(n, "unknown effect operation", lw.dname(n)); return lw.unit(); }
                return lw.perform_op(eff, op, &n.children[1], n.child_count - 1, n);
            }
            // Order for a VALUE receiver: impl method first, then dyn call,
            // then UFCS. A MODULE-path receiver keeps the qualified call.
            bool qualified = n.child_count > 0 && n.children[0] != null
                && n.children[0].resolved != null
                && (n.children[0].resolved.kind == Nk.N_PROGRAM || n.children[0].resolved.kind == Nk.N_MODULE);
            if (!qualified)
            {
                Node* imm = lw.method_target(n);
                if (imm != null) { return lw.call_method(n, imm, want); }   // `value.method(args)` through an `impl`
                { DynI* dm = lw.dyn_recv(n.children[0]); if (dm != null) { return lw.dyn_call(n, n.children[0], &n.children[1], n.child_count - 1, dm, lw.dname(n)); } }
            }
            // `Area.area(x)` (B01): the base names an INTERFACE. The checker
            // has already resolved the method name to the IMPL for the first
            // argument's type, so this is a direct call whose arguments are
            // children[1..]. Without the checker's pick, dispatch by the
            // first argument's type, exactly like the bare-call iface path.
            if (n.child_count > 0 && n.children[0] != null && n.children[0].resolved != null
                && n.children[0].resolved.kind == Nk.N_DECL_INTERFACE)
            {
                if (n.resolved != null && (n.resolved.kind == Nk.N_DECL_FN || n.resolved.kind == Nk.N_DECL_EXTERN_FN)
                    && !lw.is_iface_fn(n.resolved)) { return lw.call_to(n, n.resolved, want); }
                if (n.child_count >= 2)
                {
                    { DynI* dd = lw.dyn_recv(n.children[1]); if (dd != null) { return lw.dyn_call(n, n.children[1], &n.children[2], n.child_count - 2, dd, lw.dname(n)); } }
                    // fn_by_name only scans root-level declarations; the
                    // interface's method lives INSIDE the interface decl.
                    Node* cr = null;
                    Node* idl = n.children[0].resolved;
                    for (usz j = 0; j < idl.child_count; j++)
                    {
                        Node* m = idl.children[j];
                        if (m != null && m.kind == Nk.N_DECL_FN && seq(lw.text(m), lw.dname(n))) { cr = m; break; }
                    }
                    if (cr != null && lw.is_iface_fn(cr))
                    {
                        Node* im = lw.iface_impl(n, cr);
                        if (im == null) { lw.err(n, "no impl of this interface method for the type of the first argument", lw.text(cr)); return lw.unit(); }
                        return lw.call_to(n, im, want);
                    }
                }
            }
            if (n.resolved != null && (n.resolved.kind == Nk.N_DECL_FN || n.resolved.kind == Nk.N_DECL_EXTERN_FN))
            {
                if (qualified) { return lw.call_to(n, n.resolved, want); }   // `module.fn(args)`
                // UFCS (B01): `recv.method(args)` is `method(recv, args)`;
                // `Type.method(inst)` is `method(inst)` -- a receiver whose
                // decl lives in the TYPE namespace is disambiguation, not a
                // value, so it is dropped from the argument list.
                // ... and only the NAME spelling can be a type. A struct LITERAL
                // receiver (`Sq { side: 5 }.area()`) resolves to the very same
                // struct declaration, so testing `resolved.kind` alone dropped it
                // from the argument list and every literal receiver died with
                // "wrong number of arguments".
                bool ty_recv = n.children[0].kind == Nk.N_EXPR_IDENT
                    && n.children[0].resolved != null
                    && (n.children[0].resolved.kind == Nk.N_DECL_STRUCT
                     || n.children[0].resolved.kind == Nk.N_DECL_TYPE
                     || n.children[0].resolved.kind == Nk.N_DECL_ENUM
                     || n.children[0].resolved.kind == Nk.N_DECL_UNION);
                Node*[MAXA] xs; Node** xa = &xs[0]; usz nx = 0;
                if (!ty_recv) { xs[nx] = n.children[0]; nx = nx + 1; }
                for (usz i = 1; i < n.child_count && nx < MAXA; i++) { xs[nx] = n.children[i]; nx = nx + 1; }
                return lw.call_to_a(n, n.resolved, xa, nx, want);
            }
            // `o.f(args)` where `f` is a FUNCTION-VALUED FIELD of the
            // receiver's struct (B01, corpus 28_fn_struct_field): a call
            // through that field's value. `(*o).f` is loaded and invoked with
            // the remaining arguments; a pointer receiver auto-derefs.
            char* mn = lw.dname(n);
            AirTyp* rt0 = n.child_count > 0 && n.children[0] != null ? lw.hint(n.children[0]) : null;
            AirTyp* rt = (rt0 != null && rt0.tag == ATYP_PTR && rt0.arg_count > 0) ? rt0.args[0] : rt0;
            if (rt != null && mn != null)
            {
                long fk = -1;
                AirTyp* ft = lw.field_ty(rt, mn, &fk);
                if (ft != null && fk >= 0 && lw.clo_of(ft) != null)
                {
                    Vx fp;
                    if (rt0.tag == ATYP_PTR)
                    {
                        Vx b = lw.expr(n.children[0], null);
                        Vx[2] fx; fx[0] = lw.lit_int(0, lw.m.t_i64); fx[1] = lw.lit_int(fk, lw.m.t_i32);
                        Vx g = lw.gep(b.p, rt, &fx[0], 2, ft);
                        fp = lw.load(g.p, ft);
                    }
                    else
                    {
                        Pl bp2;
                        // The receiver is a VALUE: a structural place reads in place, any other
                        // shape is materialised once into a slot (recv_slot) and read there.
                        if (!lw.recv_slot(n.children[0], &bp2)) { lw.unsup(n, "method call"); return lw.unit(); }
                        Vx[2] fx; fx[0] = lw.lit_int(0, lw.m.t_i64); fx[1] = lw.lit_int(fk, lw.m.t_i32);
                        Vx g = lw.gep(bp2.ptr, rt, &fx[0], 2, ft);
                        fp = lw.load(g.p, ft);
                    }
                    if (!lw.live()) { return lw.unit(); }
                    return lw.call_clo(n, fp, lw.clo_of(fp.t));
                }
            }
            long vi = -1;
            Enm* e = n.child_count > 0 ? lw.enum_ctor_base(n.children[0], mn, &vi) : null;
            if (e == null) { lw.unsup(n, "method call"); return lw.unit(); }
            return lw.variant_value(e, (usz)vi, &n.children[1], n.child_count - 1, n);
        }
        case Nk.N_EXPR_TUPLE:
        {
            AirTyp* wt = (want != null && want.tag == ATYP_TUPLE) ? want : null;
            if (n.child_count == 0) { return lw.unit(); }
            AirPrd* p = air_ir::air_new_AirPrd(lw.a); p.tag = APRD_TUPLE;
            AirTyp*[MAXA] ts;
            for (usz i = 0; i < n.child_count && i < MAXA; i++)
            {
                Vx e = lw.expr(n.children[i], wt != null && i < wt.arg_count ? wt.args[i] : null);
                ts[i] = e.t; p.add_sub(e.p);
            }
            AirTyp* tt = air_ir::air_mk_typ_tuple(lw.a, &ts[0], n.child_count);
            return lw.let_(p, tt, "_tu");
        }
        case Nk.N_EXPR_ALLOC: return lw.alloc(n);
        case Nk.N_EXPR_FREE:
        {
            if (n.child_count == 0) { return lw.unit(); }
            Vx p = lw.expr(n.children[0], null);
            Vx b = lw.coerce(p, lw.ptr(lw.m.t_u8));
            Ins* ins = lw.push(I_CALL); if (ins == null) { return lw.unit(); }
            ins.name = lw.fresh("_fr"); ins.a = air_ir::air_mk_var(lw.a, "free"); ins.nargs = 1; ins.args[0] = b.p;
            return lw.unit();
        }
        case Nk.N_EXPR_SIZEOF:
        {
            AirTyp* t = n.child_count > 0 ? lw.ty(n.children[0]) : lw.ty(n.type_ann);
            if (t == null) { return lw.unit(); }
            return lw.sizeof_(t);
        }
        case Nk.N_EXPR_OFFSETOF:
        {
            // `offsetof(T, field)` -- AIR carries APRD_OFFSETOF since 3.1 and the
            // writer prints it, but NOTHING produced one, so the construct fell
            // through to the default arm and refused with "not lowered yet
            // (expression): offsetof".
            //
            // The parser does NOT put the type or the field in children:
            //   n.type_ann = the parsed type;  n.name_id / n.p.sptr = the field
            // (see parse offset_of). Reading children here silently missed both
            // and made the case reject valid input.
            AirTyp* t = lw.ty(n.type_ann);
            if (t == null) { lw.unsup(n, "offsetof without a type"); return lw.unit(); }
            char* f = lw.text(n);
            if (f == null) { lw.err(n, "offsetof without a field name", null); return lw.unit(); }
            long idx = -1;
            if (lw.field_ty(t, f, &idx) == null || idx < 0)
            {
                lw.err(n, "offsetof of a field that is not declared", f);
                return lw.unit();   // refuse: a bad offset would be a silent 0
            }
            AirPrd* op = air_ir::air_new_AirPrd(lw.a);
            if (op == null) { return lw.unit(); }
            op.tag = APRD_OFFSETOF; op.ty = t; op.name = f;
            // NOT lw.let_(op, ...): let_ assigns p.ty = <the RESULT type>, which
            // would overwrite the struct type the writer prints as offsetof's
            // first argument and emit `offsetof(usz, y)`. Push the binding
            // directly, like sizeof_ does, so op.ty stays the struct.
            Ins* oi = lw.push(I_LET);
            if (oi == null) { return lw.unit(); }
            oi.name = lw.fresh("_off"); oi.a = op;
            return lw.vref(oi.name, lw.m.t_usz);
        }
        case Nk.N_EXPR_SYSCALL:
        {
            if (n.child_count == 0 || n.child_count > 7) { lw.err(n, "syscall needs 1 to 7 operands", null); return lw.unit(); }
            Vx[8] av;
            for (usz i = 0; i < n.child_count; i++)
            {
                Vx a = lw.expr(n.children[i], lw.m.t_i64);
                av[i] = lw.cast(a, lw.m.t_i64);
            }
            Ins* ins = lw.push(I_SYS); if (ins == null) { return lw.unit(); }
            ins.name = lw.fresh("_sys"); ins.nargs = n.child_count;
            for (usz i = 0; i < n.child_count; i++) { ins.args[i] = av[i].p; }
            return lw.vref(ins.name, lw.m.t_i64);
        }
        case Nk.N_EXPR_UB: lw.t_end(T_UNREACH); return lw.unit();
        case Nk.N_EXPR_TRAP: lw.t_end(T_TRAP); return lw.unit();
        case Nk.N_EXPR_UNREACHABLE: lw.t_end(T_UNREACH); return lw.unit();
        case Nk.N_EXPR_UNSAFE: case Nk.N_EXPR_UNCHECKED:
        {
            if (n.kind == Nk.N_EXPR_UNCHECKED) { lw.unchecked++; }
            Vx uv = n.child_count > 0 ? lw.expr(n.children[n.child_count - 1], want) : lw.unit();
            if (n.kind == Nk.N_EXPR_UNCHECKED) { lw.unchecked--; }
            return uv;
        }
        /*
         `with name = resource` ...body...

         The value of the construct is the value of the body. The resource is
         evaluated first and bound to the name as a value in the environment,
         so the body's references to it resolve to it; there is no destructor
         to run at the boundary because Pride has no implicit Drop (a resource
         that must be released does so through its own effect, which the
         body -- not the binder -- performs).

         Order matters and is the whole point of the form: the resource
         expression is lowered BEFORE the body, and the binding is pushed
         before the body is lowered, then popped.
        */
        case Nk.N_EXPR_WITH:
        {
            if (n.child_count < 2) { lw.unsup(n, "with without a resource"); return lw.unit(); }
            Node* bind = n.child(0);
            usz saved_vars = lw.nvars;              // the binder is scoped to the body
            Vx res = lw.expr(n.child(1), null);
            if (bind != null && bind.kind == Nk.N_PAT_IDENT && bind.name_id != 0)
            {
                AirTyp* bt = bind.type_ann != null ? lw.ty(bind.type_ann) : res.t;
                if (bt != null) { lw.bind_var(bind, res.p, bt, true); }
            }
            Vx wv = lw.expr(n.children[n.child_count - 1], want);
            lw.nvars = saved_vars;
            return wv;
        }
        default:
            lw.unsup(n, "expression"); return lw.unit();
    }
}

// value conversion with the rules of `as`
fn Vx Low.cast(Low* lw, Vx v, AirTyp* to)
{
    if (v.t == null || to == null) { return v; }
    return lw.coerce(v, to);
}

fn Vx Low.alloc(Low* lw, Node* n)
{
    Node* cnt = null;
    AirTyp* el = lw.alloc_elem(n, &cnt);
    if (el == null) { lw.unsup(n, "alloc of this type"); return lw.unit(); }
    Vx count = cnt == null ? lw.lit_int(1, lw.m.t_i64) : lw.coerce(lw.expr(cnt, lw.m.t_i64), lw.m.t_i64);
    Vx esz = lw.sizeof_(el);
    Vx esz64 = lw.coerce(esz, lw.m.t_i64);
    Vx bytes = lw.binop(ABIN_MUL, count, esz64);
    Ins* ins = lw.push(I_CALL); if (ins == null) { return lw.unit(); }
    ins.name = lw.fresh("_m"); ins.a = air_ir::air_mk_var(lw.a, "malloc"); ins.nargs = 1; ins.args[0] = bytes.p;
    Vx raw = lw.vref(ins.name, lw.ptr(lw.m.t_u8));
    return lw.coerce(raw, lw.ptr(el));
}

// the (possibly generic) struct type of a literal: from the expected type, else from the field values
fn AirTyp* Low.lit_struct_ty(Low* lw, Node* n, Node* r, AirTyp* want)
{
    Node*[MAXTP] tps; usz ntp = lw.typarams(r, &tps[0]);
    if (ntp == 0) { return lw.struct_ty(r); }
    StInfo* ws = lw.st_of(want);
    if (ws != null && ws.decl == r) { return want; }
    usz mark = lw.ntsub;
    for (usz j = 0; j < ntp; j++) { lw.tsub_push(tps[j], null); }
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* fi = n.children[i]; if (fi == null || fi.kind != Nk.N_EXPR_FIELD_INIT || fi.child_count == 0) { continue; }
        char* fnm = lw.text(fi);
        for (usz k = 0; k < r.child_count; k++)
        {
            Node* fd = r.children[k];
            if (fd == null || fd.kind != Nk.N_DECL_FIELD) { continue; }
            char* dn = lw.text(fd);
            if (dn == null || fnm == null || !seq(dn, fnm)) { continue; }
            AirTyp* ah = lw.hint(fi.children[0]);
            if (ah == null && fi.children[0].kind == Nk.N_EXPR_INT) { ah = lw.m.t_i64; }
            lw.unify(fd.type_ann, ah);
        }
    }
    AirTyp*[MAXTP] ta; bool ok = true;
    for (usz j = 0; j < ntp; j++) { ta[j] = lw.tsub[mark + j].t; if (ta[j] == null) { ok = false; } }
    lw.ntsub = mark;
    if (!ok) { lw.err(n, "cannot infer the type arguments of this struct literal", lw.text(r)); return null; }
    return lw.struct_inst(r, &ta[0], ntp);
}
fn Vx Low.struct_lit(Low* lw, Node* n, AirTyp* want)
{
    Node* r = n.resolved; if (r == null && n.child_count > 0) { r = n.children[0].resolved; }
    if (r != null && r.kind == Nk.N_DECL_UNION) { return lw.union_lit(n, r); }
    if (r == null || r.kind != Nk.N_DECL_STRUCT) { lw.unsup(n, "literal of a non-struct type"); return lw.unit(); }
    AirTyp* st = lw.lit_struct_ty(n, r, want);
    AirDecl* d = lw.data_of(st);
    if (st == null || d == null) { return lw.unit(); }
    AirCtorDecl* c = d.ctors[0];
    if (c.field_count > 128) { lw.unsup(n, "struct literal with more than 128 fields"); return lw.unit(); }
    Vx[128] vals; bool[128] seen;
    for (usz i = 0; i < 128; i++) { seen[i] = false; }
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* fi = n.children[i];
        // A field initialiser is consumed by name: `AstArena { nodes: x }` reads
        // the identifier `nodes` to pick the field, never through expr(). Mark it
        // or every struct literal reports its field names as unlowered.
        if (lw.audit && fi != null) { air_audit::mark_tree(fi); }
        if (fi == null || fi.kind != Nk.N_EXPR_FIELD_INIT) { continue; }
        char* fnm = lw.text(fi); long k = -1;
        AirTyp* ft = fnm == null ? null : lw.field_ty(st, fnm, &k);
        if (ft == null || k < 0 || k >= 64) { lw.err(fi, "field is not declared", fnm); return lw.unit(); }
        Vx v = lw.expr(fi.child_count > 0 ? fi.children[0] : null, ft);
        v = lw.coerce_arg(fi, v, ft);
        vals[(usz)k] = v; seen[(usz)k] = true;
    }
    if (c.field_count > 16)   // a record predicate holds 16 fields: a wide struct is built in memory (alloca, one store per field, one load)
    {
        for (usz i = 0; i < c.field_count; i++) { if (!seen[i]) { lw.err(n, "field is not initialised", c.fields[i].name); return lw.unit(); } }
        Vx slot = lw.alloca_(st);
        for (usz i = 0; i < c.field_count; i++)
        {
            Vx[2] gi; gi[0] = lw.lit_int(0, lw.m.t_i64); gi[1] = lw.lit_int((long)i, lw.m.t_i32);
            Vx fp = lw.gep(slot.p, st, &gi[0], 2, c.fields[i].ty);
            lw.store(fp.p, vals[i]);
        }
        return lw.load(slot.p, st);
    }
    AirPrd* p = air_ir::air_new_AirPrd(lw.a); p.tag = APRD_RECORD;
    for (usz i = 0; i < c.field_count; i++)
    {
        if (!seen[i]) { lw.err(n, "field is not initialised", c.fields[i].name); return lw.unit(); }
        AirFieldInit* fi = air_ir::air_new_AirFieldInit(lw.a);
        fi.name = c.fields[i].name; fi.value = vals[i].p;
        p.push_rec(fi);
    }
    return lw.let_(p, st, "_rec");
}

fn Vx Low.unary(Low* lw, Node* n, AirTyp* want)
{
    if (n.child_count == 0) { return lw.unit(); }
    Tk op = (Tk)n.p.op;
    if (op == Tk.TOKEN_MINUS)
    {
        Node* c0 = n.children[0];
        if (c0.kind == Nk.N_EXPR_INT)
        {
            Vx l = lw.lit(c0, want);
            return lw.lit_int(-l.p.ival, l.t);
        }
        Vx v = lw.expr(c0, want);
        AirPrd* p = air_ir::air_mk_unop(lw.a, AUN_NEG, v.p);
        return lw.let_(p, v.t, "_n");
    }
    if (op == Tk.TOKEN_BANG || op == Tk.TOKEN_KW_NOT || op == Tk.TOKEN_NEGATION)
    {
        Vx v = lw.expr(n.children[0], null);
        AirUnop u = (v.t != null && v.t.tag == ATYP_BOOL) ? AUN_NOT : AUN_BITNOT;
        AirPrd* p = air_ir::air_mk_unop(lw.a, u, v.p);
        return lw.let_(p, v.t, "_n");
    }
    if (op == Tk.TOKEN_TILDE)
    {
        Vx v = lw.expr(n.children[0], want);
        AirPrd* p = air_ir::air_mk_unop(lw.a, AUN_BITNOT, v.p);
        return lw.let_(p, v.t, "_n");
    }
    lw.unsup(n, "unary operator"); return lw.unit();
}

fn bool Low.binop_for(Low* lw, Tk op, AirBinop* out)
{
    switch (op)
    {
        case Tk.TOKEN_PLUS: case Tk.TOKEN_PLUS_PERCENT: *out = ABIN_ADD; return true;
        case Tk.TOKEN_MINUS: case Tk.TOKEN_MINUS_PERCENT: *out = ABIN_SUB; return true;
        case Tk.TOKEN_STAR: case Tk.TOKEN_STAR_PERCENT: *out = ABIN_MUL; return true;
        case Tk.TOKEN_SLASH: *out = ABIN_DIV; return true;
        case Tk.TOKEN_PERCENT: *out = ABIN_MOD; return true;
        case Tk.TOKEN_AMP: *out = ABIN_AND; return true;
        case Tk.TOKEN_PIPE: *out = ABIN_OR; return true;
        case Tk.TOKEN_XOR: *out = ABIN_XOR; return true;
        case Tk.TOKEN_LSHIFT: *out = ABIN_SHL; return true;
        case Tk.TOKEN_RSHIFT: *out = ABIN_SHR; return true;
        case Tk.TOKEN_EQEQ: *out = ABIN_EQ; return true;
        case Tk.TOKEN_NEQ: *out = ABIN_NEQ; return true;
        case Tk.TOKEN_LT: *out = ABIN_LT; return true;
        case Tk.TOKEN_GT: *out = ABIN_GT; return true;
        case Tk.TOKEN_LTEQ: *out = ABIN_LE; return true;
        case Tk.TOKEN_GTEQ: *out = ABIN_GE; return true;
        // unicode spellings of the same comparisons (lexer: §24 -- the spec
        // lists them as equal; the parser wires their precedence, but this
        // dispatch was built from the ASCII set alone, so `a ≠ b` parsed and
        // type-checked and then died in the lowerer as "not lowered yet")
        case Tk.TOKEN_NEQ_UNI: *out = ABIN_NEQ; return true;
        case Tk.TOKEN_GEQ_UNI: *out = ABIN_GE; return true;
        case Tk.TOKEN_LEQ_UNI: *out = ABIN_LE; return true;
        default: return false;
    }
}

// an extern declaration for an LLVM intrinsic: the low profile has no operation for it, an ordinary call to
// a function named `llvm.*` is the escape hatch (a consumer that is not LLVM must implement the name)
fn char* Low.intrinsic(Low* lw, char* nm, AirTyp** ps, usz np, AirTyp* ret)
{
    for (usz i = 0; i < lw.m.decl_count; i++) { AirDecl* d = lw.m.decls[i]; if (d != null && d.tag == ADECL_DECLARE && seq(d.name, nm)) { return d.name; } }
    char* nn = lw.dup(nm);
    AirDecl* ad = air_ir::air_mk_decl(lw.a, ADECL_DECLARE, nn);
    ad.is_extern = true; ad.ret_ty = ret;
    for (usz i = 0; i < np; i++) { ad.add_param(air_ir::air_mk_binder(lw.a, lw.dup("_"), ps[i], AMULT_UNR)); }
    lw.m.add_decl(ad);
    return nn;
}
fn Vx Low.saturating(Low* lw, Node* n, bool add, AirTyp* want)
{
    AirTyp* h = lw.hint(n.children[0]); if (h == null) { h = lw.hint(n.children[1]); } if (h == null) { h = want; }
    Vx l = lw.expr(n.children[0], h); Vx r = lw.expr(n.children[1], h != null ? h : l.t);
    if (l.t == null || !air_util::ty_is_int(l.t)) { lw.err(n, "saturating arithmetic needs integers", null); return lw.unit(); }
    if (!air_util::ty_eq(l.t, r.t)) { r = lw.coerce_arg(n.children[1], r, l.t); }
    char[64] b; int bits = air_util::ty_bits(l.t);
    snprintf(&b[0], 64, "llvm.%c%s.sat.i%d", air_util::ty_is_signed(l.t) ? 's' : 'u', add ? "add" : "sub", bits);
    AirTyp*[2] ps; ps[0] = l.t; ps[1] = l.t;
    char* fnm = lw.intrinsic(&b[0], &ps[0], 2, l.t);
    if (!lw.live()) { return lw.unit(); }
    Ins* ins = lw.push(I_CALL); if (ins == null) { return lw.unit(); }
    ins.name = lw.fresh("_sat"); ins.a = air_ir::air_mk_var(lw.a, fnm); ins.nargs = 2; ins.args[0] = l.p; ins.args[1] = r.p;
    return lw.vref(ins.name, l.t);
}
// `x |> f`: application of a function (or function value) to x
fn Vx Low.pipeline(Low* lw, Node* n, AirTyp* want)
{
    Node* f = n.children[1];
    Node* cr = f.resolved;
    if (cr != null && (cr.kind == Nk.N_DECL_FN || cr.kind == Nk.N_DECL_EXTERN_FN))
    {
        // call_to reads its arguments from children[1..]: build a call node on the stack-free arena copy
        FnInfo* fi = lw.fn_for(cr); if (fi == null) { return lw.unit(); }
        lw.queue(fi);
        if (fi.np != 1) { lw.err(n, "`|>` needs a function of one argument", fi.name); return lw.unit(); }
        Vx a = lw.expr(n.children[0], fi.pty[0]); a = lw.coerce_arg(n.children[0], a, fi.pty[0]);
        if (!lw.live()) { return lw.unit(); }
        Ins* ins = lw.push(I_CALL); if (ins == null) { return lw.unit(); }
        ins.name = lw.fresh("_r"); ins.a = air_ir::air_mk_var(lw.a, fi.name); ins.nargs = 1; ins.args[0] = a.p;
        Vx r = lw.vref(ins.name, fi.ret);
        if (!fi.ext) { lw.check_unw(); }
        return r;
    }
    Vx cv = lw.expr(f, null); CloI* ci = lw.clo_of(cv.t);
    if (ci == null || ci.np != 1) { lw.err(n, "`|>` needs a function of one argument", null); return lw.unit(); }
    Vx a = lw.expr(n.children[0], ci.ps[0]); a = lw.coerce_arg(n.children[0], a, ci.ps[0]);
    if (!lw.live()) { return lw.unit(); }
    Vx fp = lw.field_of(cv, "fn", 0, ci.fnty); Vx ep = lw.field_of(cv, "env", 1, lw.ptr(lw.m.t_u8));
    Ins* ins = lw.push(I_CALL); if (ins == null) { return lw.unit(); }
    ins.name = lw.fresh("_r"); ins.a = fp.p; ins.nargs = 2; ins.args[0] = ep.p; ins.args[1] = a.p;
    Vx r = lw.vref(ins.name, ci.ret); lw.check_unw(); return r;
}
fn Vx Low.binary(Low* lw, Node* n, AirTyp* want)
{
    if (n.child_count < 2) { return lw.unit(); }
    Tk op = (Tk)n.p.op;
    if (op == Tk.TOKEN_AMPAMP || op == Tk.TOKEN_PIPEPIPE || op == Tk.TOKEN_KW_AND || op == Tk.TOKEN_KW_OR) { return lw.shortcircuit(n, op == Tk.TOKEN_AMPAMP || op == Tk.TOKEN_KW_AND); }
    if (op == Tk.TOKEN_PIPELINE) { return lw.pipeline(n, want); }
    if (op == Tk.TOKEN_AT) { return lw.matmul(n); }
    if (op == Tk.TOKEN_PLUS_PIPE || op == Tk.TOKEN_MINUS_PIPE) { return lw.saturating(n, op == Tk.TOKEN_PLUS_PIPE, want); }
    AirBinop b;
    if (!lw.binop_for(op, &b)) { lw.unsup(n, "binary operator"); return lw.unit(); }
    if (op == Tk.TOKEN_PLUS || op == Tk.TOKEN_MINUS)   // pointer arithmetic: p + n / p - n advance by n elements; p - q is the element distance
    {
        AirTyp* lh = lw.hint(n.children[0]);
        if (lh != null && lh.tag == ATYP_PTR)
        {
            AirTyp* el = lh.args[0];
            Vx pl = lw.expr(n.children[0], lh);
            AirTyp* rh = lw.hint(n.children[1]);
            if (op == Tk.TOKEN_MINUS && rh != null && rh.tag == ATYP_PTR)
            {
                Vx pr = lw.expr(n.children[1], rh);
                if (!lw.live()) { return lw.unit(); }
                Vx li = lw.coerce(pl, lw.m.t_i64); Vx ri = lw.coerce(pr, lw.m.t_i64);
                Vx bytes = lw.binop(ABIN_SUB, li, ri);
                Vx esz = lw.coerce(lw.sizeof_(el), lw.m.t_i64);
                return lw.binop(ABIN_DIV, bytes, esz);
            }
            Vx off = lw.expr(n.children[1], lw.m.t_i64);
            if (off.t != null && !air_util::ty_eq(off.t, lw.m.t_i64)) { off = lw.coerce(off, lw.m.t_i64); }
            if (!lw.live()) { return lw.unit(); }
            if (op == Tk.TOKEN_MINUS) { off = lw.binop(ABIN_SUB, lw.lit_int(0, lw.m.t_i64), off); }
            Vx[1] gi; gi[0] = off;
            return lw.gep(pl.p, el, &gi[0], 1, el);
        }
    }
    bool cmp = b == ABIN_EQ || b == ABIN_NEQ || b == ABIN_LT || b == ABIN_GT || b == ABIN_LE || b == ABIN_GE;
    bool shift = b == ABIN_SHL || b == ABIN_SHR;
    AirTyp* h = lw.hint(n.children[0]);
    if (h == null) { h = lw.hint(n.children[1]); }
    if (h == null && !cmp) { h = want; }
    Vx l = lw.expr(n.children[0], h);
    Vx r = lw.expr(n.children[1], shift ? l.t : (h != null ? h : l.t));
    if (l.t != null && r.t != null && !air_util::ty_eq(l.t, r.t))
    {
        if (r.p != null && r.p.tag == APRD_INT && air_util::ty_is_int(l.t)) { r = lw.lit_int(r.p.ival, l.t); }
        else if (l.p != null && l.p.tag == APRD_INT && air_util::ty_is_int(r.t)) { l = lw.lit_int(l.p.ival, r.t); }
        else if (l.t.tag == ATYP_PTR && r.p != null && r.p.tag == APRD_NULL) { r = lw.coerce(r, l.t); }
        else if (shift && air_util::ty_is_int(l.t) && air_util::ty_is_int(r.t)) { r = lw.coerce(r, l.t); }
        else if (lw.lit_note(n.children[0], r.t) || lw.lit_note(n.children[1], l.t)) { return lw.unit(); }
        else { char[200] lb; usz ln = mang(l.t, &lb[0], 0, 90); lb[ln] = 0; char[100] rb; usz rn = mang(r.t, &rb[0], 0, 90); rb[rn] = 0; char[320] mb; snprintf(&mb[0], 320, "%s vs %s", &lb[0], &rb[0]); lw.err(n, "operands have different types", lw.dup(&mb[0])); return lw.unit(); }
    }
    if (!lw.live()) { return lw.unit(); }
    return lw.binop(b, l, r);
}

// `a @ b` on ranked arrays: vector . vector -> scalar, matrix @ vector -> vector, matrix @ matrix -> matrix.
// Both operands are stored to stack slots; three counted loops (i over rows, j over columns, k over the shared
// dimension) accumulate into the result slot. The shapes are checked here, at lowering time.
fn Vx Low.mm_zero(Low* lw, AirTyp* e)
{
    if (air_util::ty_is_float(e)) { AirPrd* f = air_ir::air_mk_float(lw.a, 0.0); f.ty = e; Vx r; r.p = f; r.t = e; return r; }
    return lw.lit_int(0, e);
}
// open a counted loop `slot` in 0..lim: returns the header block through *hd and the exit block through *ex; the body runs in the current block
fn void Low.mm_loop_open(Low* lw, AirPrd* slot, long lim, usz* hd, usz* ex)
{
    AirTyp* i64t = lw.m.t_i64;
    lw.store(slot, lw.lit_int(0, i64t));
    *hd = lw.blk("mm.h"); usz body = lw.blk("mm.b"); *ex = lw.blk("mm.x");
    lw.t_jump0(*hd);
    lw.cur = *hd;
    Vx iv = lw.load(slot, i64t);
    Vx c = lw.binop(ABIN_LT, iv, lw.lit_int(lim, i64t));
    lw.t_cond(c, body, *ex);
    lw.cur = body;
}
fn void Low.mm_loop_close(Low* lw, AirPrd* slot, usz hd, usz ex)
{
    AirTyp* i64t = lw.m.t_i64;
    Vx iv = lw.load(slot, i64t);
    lw.store(slot, lw.binop(ABIN_ADD, iv, lw.lit_int(1, i64t)));
    lw.t_jump0(hd);
    lw.cur = ex;
}
fn Vx Low.matmul(Low* lw, Node* n)
{
    Vx l = lw.expr(n.children[0], lw.hint(n.children[0]));
    Vx r = lw.expr(n.children[1], lw.hint(n.children[1]));
    if (!lw.live()) { return lw.unit(); }
    AirTyp* at = l.t; AirTyp* bt = r.t;
    if (at == null || bt == null || at.tag != ATYP_ARRAY || bt.tag != ATYP_ARRAY) { lw.err(n, "`@` needs two ranked arrays (Tensor / [| |] values)", null); return lw.unit(); }
    bool a2 = at.args[0].tag == ATYP_ARRAY; bool b2 = bt.args[0].tag == ATYP_ARRAY;
    AirTyp* ea = a2 ? at.args[0].args[0] : at.args[0];
    AirTyp* eb = b2 ? bt.args[0].args[0] : bt.args[0];
    if ((a2 && at.args[0].args[0].tag == ATYP_ARRAY) || (b2 && bt.args[0].args[0].tag == ATYP_ARRAY)) { lw.err(n, "`@` supports rank 1 and rank 2 operands", null); return lw.unit(); }
    if (!air_util::ty_eq(ea, eb) || !(air_util::ty_is_int(ea) || air_util::ty_is_float(ea))) { lw.err(n, "`@` needs numeric operands of one element type", null); return lw.unit(); }
    long dm = a2 ? at.ival : 1;
    long dk = a2 ? at.args[0].ival : at.ival;
    long dk2 = b2 ? bt.ival : bt.ival;
    long dn = b2 ? bt.args[0].ival : 1;
    if (dk != dk2) { lw.err(n, "`@`: the shared dimensions differ", null); return lw.unit(); }
    AirTyp* i64t = lw.m.t_i64;
    AirTyp* rty = ea;                                   // vector . vector
    if (a2 && b2) { rty = air_ir::air_mk_typ_array(lw.a, air_ir::air_mk_typ_array(lw.a, ea, dn), dm); }
    else if (a2) { rty = air_ir::air_mk_typ_array(lw.a, ea, dm); }
    else if (b2) { lw.err(n, "`@`: vector @ matrix is not supported (transpose the matrix side)", null); return lw.unit(); }
    Vx as_ = lw.alloca_(at); lw.store(as_.p, l);
    Vx bs_ = lw.alloca_(bt); lw.store(bs_.p, r);
    Vx cs_ = lw.alloca_(rty);
    Vx is_ = lw.alloca_(i64t); Vx js_ = lw.alloca_(i64t); Vx ks_ = lw.alloca_(i64t);
    Vx acc = lw.alloca_(ea);
    usz ih; usz ix; lw.mm_loop_open(is_.p, dm, &ih, &ix);
    usz jh; usz jx; lw.mm_loop_open(js_.p, dn, &jh, &jx);
    lw.store(acc.p, lw.mm_zero(ea));
    usz kh; usz kx; lw.mm_loop_open(ks_.p, dk, &kh, &kx);
    {
        Vx iv = lw.load(is_.p, i64t); Vx jv = lw.load(js_.p, i64t); Vx kv = lw.load(ks_.p, i64t);
        Vx z = lw.lit_int(0, i64t);
        Vx pa; Vx pb;
        if (a2) { Vx[3] ix3; ix3[0] = z; ix3[1] = iv; ix3[2] = kv; pa = lw.gep(as_.p, at, &ix3[0], 3, ea); }
        else { Vx[2] ix2; ix2[0] = z; ix2[1] = kv; pa = lw.gep(as_.p, at, &ix2[0], 2, ea); }
        if (b2) { Vx[3] ix3; ix3[0] = z; ix3[1] = kv; ix3[2] = jv; pb = lw.gep(bs_.p, bt, &ix3[0], 3, ea); }
        else { Vx[2] ix2; ix2[0] = z; ix2[1] = kv; pb = lw.gep(bs_.p, bt, &ix2[0], 2, ea); }
        Vx x = lw.load(pa.p, ea); Vx y = lw.load(pb.p, ea);
        Vx pr = lw.binop(ABIN_MUL, x, y);
        Vx sum = lw.binop(ABIN_ADD, lw.load(acc.p, ea), pr);
        lw.store(acc.p, sum);
    }
    lw.mm_loop_close(ks_.p, kh, kx);
    {
        Vx iv = lw.load(is_.p, i64t); Vx jv = lw.load(js_.p, i64t); Vx z = lw.lit_int(0, i64t);
        Vx pc;
        if (a2 && b2) { Vx[3] ix3; ix3[0] = z; ix3[1] = iv; ix3[2] = jv; pc = lw.gep(cs_.p, rty, &ix3[0], 3, ea); }
        else if (a2) { Vx[2] ix2; ix2[0] = z; ix2[1] = iv; pc = lw.gep(cs_.p, rty, &ix2[0], 2, ea); }
        else { pc.p = cs_.p; pc.t = lw.ptr(ea); }
        lw.store(pc.p, lw.load(acc.p, ea));
    }
    lw.mm_loop_close(js_.p, jh, jx);
    lw.mm_loop_close(is_.p, ih, ix);
    return lw.load(cs_.p, rty);
}

// a && b / a || b: the right side runs only when needed; the result is a bool block parameter
fn Vx Low.shortcircuit(Low* lw, Node* n, bool is_and)
{
    Vx l = lw.expr(n.children[0], lw.m.t_bool);
    if (!lw.live()) { return lw.unit(); }
    usz rhs = lw.blk("sc.rhs"); usz join = lw.blk("sc.join");
    char* pn = lw.fresh("_b");
    lw.blks[join].pnames[0] = pn; lw.blks[join].ptys[0] = lw.m.t_bool; lw.blks[join].np = 1;
    // short value goes straight to the join
    usz shortb = lw.blk("sc.short");
    if (is_and) { lw.t_cond(l, rhs, shortb); } else { lw.t_cond(l, shortb, rhs); }
    lw.cur = shortb;
    { Vx[1] a; a[0] = lw.lit_bool(!is_and); lw.t_jump(join, &a[0], 1); }
    lw.cur = rhs;
    Vx r = lw.expr(n.children[1], lw.m.t_bool);
    // the rhs flows into the bool join parameter: a truthy non-bool operand is
    // coerced here (the same warning the front end issued for the lhs)
    if (lw.live() && r.t != null && r.t.tag != ATYP_BOOL)
        { r = lw.binop(ABIN_NEQ, r, lw.zero_of(r.t)); }
    if (lw.live()) { Vx[1] a; a[0] = r; lw.t_jump(join, &a[0], 1); }
    lw.cur = join;
    return lw.vref(pn, lw.m.t_bool);
}

fn Vx Low.block(Low* lw, Node* n, AirTyp* want)
{
    Vx last = lw.unit();
    bool bdsc = lw.blk_discard; lw.blk_discard = false;
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* c = n.children[i];
        if (c == null) { continue; }
        bool is_last = i + 1 == n.child_count;
        lw.discard = !is_last || bdsc;
        last = lw.expr(c, is_last ? want : null);
        lw.discard = false;
        if (lw.fn_errors > 0) { break; }
        if (!lw.live()) { break; }       // code after return/break/trap is unreachable
    }
    return last;
}

fn void Low.let_decl(Low* lw, Node* n)
{
    // children: pattern, [initialiser]
    Node* pat = n.child_count > 0 ? n.children[0] : null;
    Node* init = n.child_count > 1 ? n.children[1] : null;
    if (pat == null) { lw.unsup(n, "let without a pattern"); return; }
    if (pat.kind != Nk.N_PAT_IDENT && pat.kind != Nk.N_PAT_WILDCARD)
    {
        // destructuring let: an irrefutable pattern; a refutable one that does not match traps
        if (init == null) { lw.unsup(pat, "destructuring let without an initialiser"); return; }
        AirTyp* dh = pat.type_ann != null ? lw.ty(pat.type_ann) : (n.type_ann != null ? lw.ty(n.type_ann) : null);
        Vx dv = lw.expr(init, dh);
        if (!lw.live()) { return; }
        // B10: `let mut (a, b) = t` — mutability propagates through the
        // pattern: each ident pat() binds becomes a stack slot a later
        // assignment can target (previously the components came out as
        // immutable SSA names and `m = ...` died as "not a mutable place").
        lw.pat_mut = ((n.flags | pat.flags) & (pfront_core::NF_MUT | pfront_core::NF_ADDR_TAKEN)) != 0;
        usz bad = lw.blk("let.fail");
        usz sv = lw.cur; lw.cur = bad; lw.t_end(T_TRAP); lw.cur = sv;
        lw.pat(pat, dv, bad);
        lw.pat_mut = false;
        return;
    }
    if (pat.type_ann != null && pat.type_ann.kind == Nk.N_TY_NAME)   // a `Rewrite` value exists at compile time only: the theory layer applied it at every `e |> rules` site
    {
        char* tn = lw.text(pat.type_ann);
        if (tn != null && seq(tn, "Rewrite")) { return; }
    }
    AirTyp* declared = pat.type_ann != null ? lw.ty(pat.type_ann) : (n.type_ann != null ? lw.ty(n.type_ann) : null);
    if (pat.type_ann != null && declared == null) { return; }
    bool litinit = false;
    if (declared == null && init != null && pat.kind == Nk.N_PAT_IDENT && lw.is_lit_init(init))
    {
        litinit = true;
        AirTyp* lt = lw.lit_lookup(pat); if (lt != null) { declared = lt; }
    }
    if (init != null && init.kind == Nk.N_EXPR_ARRAY && init.p.aux == 8 && pat.kind == Nk.N_PAT_IDENT && (declared == null || declared.tag == ATYP_ARRAY))
    {
        AirTyp* rat = null; Vx sl = lw.repeat_slot(init, declared, &rat);   // `let a = [v; n]` fills the array in place
        if (lw.live() && rat != null) { lw.bind_var(pat, sl.p, rat, true); }
        return;
    }
    Vx v;
    if (init != null) { v = lw.expr(init, declared); v = declared != null ? lw.coerce_arg(init, v, declared) : v; }
    else
    {
        if (declared == null) { lw.unsup(n, "let without a type or initialiser"); return; }
        v.t = declared; v.p = null;
    }
    AirTyp* t = declared != null ? declared : v.t;
    if (t == null) { lw.unsup(n, "let of an untyped value"); return; }
    if (!lw.live()) { return; }
    bool mutable = (n.flags & pfront_core::NF_MUT) != 0 || (pat.flags & pfront_core::NF_MUT) != 0
                   || (n.flags & pfront_core::NF_ADDR_TAKEN) != 0 || (pat.flags & pfront_core::NF_ADDR_TAKEN) != 0;
    if (pat.kind == Nk.N_PAT_WILDCARD) { return; }
    char* nm = lw.uname(lw.text(pat));
    if (mutable || (v.p == null) || t.tag == ATYP_ARRAY)   // arrays live in memory: they can be sliced / indexed by address
    {
        Vx s = lw.alloca_(t);
        // the slot gets the user's name so the .air stays readable
        if (s.p != null && s.p.tag == APRD_VAR) { s.p = air_ir::air_mk_var(lw.a, s.p.name); }
        if (v.p != null) { lw.store(s.p, v); }
        lw.bind_var(pat, s.p, t, true);
        if (litinit) { VarB* vb = lw.find_var(pat); if (vb != null) { vb.lit = true; } }
        return;
    }
    // immutable: an SSA name
    if (v.p != null && v.p.tag == APRD_VAR) { lw.bind_var(pat, v.p, t, false); if (litinit) { VarB* vb = lw.find_var(pat); if (vb != null) { vb.lit = true; } } return; }
    Ins* ins = lw.push(I_LET); if (ins == null) { return; }
    ins.name = nm; ins.a = v.p; v.p.ty = t;
    lw.bind_var(pat, air_ir::air_mk_var(lw.a, nm), t, false);
    if (litinit) { VarB* vb = lw.find_var(pat); if (vb != null) { vb.lit = true; } }
}
// an initialiser whose type is only a default: an unsuffixed number (possibly negated)
fn bool Low.is_lit_init(Low* lw, Node* e)
{
    if (e == null) { return false; }
    if (e.kind == Nk.N_EXPR_UNARY && e.child_count == 1 && (Tk)e.p.op == Tk.TOKEN_MINUS) { return lw.is_lit_init(e.children[0]); }
    if (e.kind == Nk.N_EXPR_IDENT && e.resolved != null && e.resolved.kind == Nk.N_DECL_LET && e.resolved != lw.cur_node) { return lw.lit_global_init(e.resolved) != null; }
    if (e.kind != Nk.N_EXPR_INT && e.kind != Nk.N_EXPR_FLOAT) { return false; }
    if (e.kind == Nk.N_EXPR_FLOAT) { return true; }   // a float literal has no width suffix
    return lw.hint(e) == null;
}

fn void Low.assign(Low* lw, Node* n)
{
    if (n.child_count < 2) { return; }
    Pl p;
    bool vol = n.children[0].kind == Nk.N_EXPR_VOLATILE;
    if (!lw.place(n.children[0], &p))
    {
        if (lw.fn_errors == 0) { lw.unsup(n.children[0], "assignment target that is not a mutable place"); }
        return;
    }
    if (n.kind == Nk.N_STMT_COMPOUND_ASSIGN)
    {
        AirBinop b = air_lower::compound_binop((long)n.p.op);
        Vx cur = vol ? lw.load_v(p.ptr, p.t) : lw.load(p.ptr, p.t);
        bool shift = b == ABIN_SHL || b == ABIN_SHR;
        Vx r = lw.expr(n.children[1], p.t);
        if (!shift && r.t != null && !air_util::ty_eq(r.t, p.t) && !(r.p != null && r.p.tag == APRD_INT) && lw.lit_note(n.children[0], r.t)) { return; }
        if (shift) { r = lw.coerce(r, p.t); }
        else { r = lw.coerce_arg(n.children[1], r, p.t); }
        if (!lw.live()) { return; }
        Vx res = lw.binop(b, cur, r);
        if (vol) { lw.store_v(p.ptr, res); } else { lw.store(p.ptr, res); }
        return;
    }
    Vx v = lw.expr(n.children[1], p.t);
    if (v.t != null && !air_util::ty_eq(v.t, p.t) && !(v.p != null && v.p.tag == APRD_INT) && lw.lit_note(n.children[0], v.t)) { return; }
    v = lw.coerce_arg(n.children[1], v, p.t);
    if (!lw.live()) { return; }
    if (vol) { lw.store_v(p.ptr, v); } else { lw.store(p.ptr, v); }
}

// a value flowing out of if/match arms: unit/bottom arms carry nothing
fn bool Low.carries(Low* lw, AirTyp* t) { return t != null && t.tag != ATYP_UNIT && t.tag != ATYP_BOTTOM; }

fn Vx Low.if_(Low* lw, Node* n, AirTyp* want)
{
    bool dsc = lw.if_discard; lw.if_discard = false;
    if (n.child_count < 2) { return lw.unit(); }
    Vx c = lw.expr(n.children[0], lw.m.t_bool);
    if (!lw.live()) { return lw.unit(); }
    if (c.t == null || c.t.tag != ATYP_BOOL) { lw.err(n, "if condition is not a bool", null); return lw.unit(); }
    bool has_else = n.child_count > 2;
    usz tb = lw.blk("then"); usz eb = lw.blk("else"); usz jb = lw.blk("join");
    lw.t_cond(c, tb, eb);
    AirTyp* rt = null; bool t_live = false; bool e_live = false; Vx tv = lw.unit(); Vx ev = lw.unit();
    lw.cur = tb;
    AirTyp* twant = want;
    if (has_else && twant == null && !dsc) { AirTyp* eh = lw.hint(n.children[2]); if (eh != null && lw.carries(eh)) { twant = eh; } }   // the else arm may know the type the untyped literals of the then arm need
    lw.discard = dsc; tv = lw.expr(n.children[1], has_else ? twant : null);
    t_live = lw.live();
    if (t_live) { rt = tv.t; }
    usz t_end = lw.cur;
    // the then-arm's last block still needs its jump: delay it until the join's parameter is known
    lw.cur = eb;
    lw.discard = dsc;
    if (has_else) { ev = lw.expr(n.children[2], (rt != null && lw.carries(rt)) ? rt : want); }
    e_live = lw.live();
    usz e_end = lw.cur;
    AirTyp* jt = null;
    if (has_else)
    {
        if (t_live && e_live)
        {
            if (tv.t != null && ev.t != null && !air_util::ty_eq(tv.t, ev.t) && dsc) { tv = lw.unit(); ev = lw.unit(); }   // the value is discarded
            else if (tv.t != null && ev.t != null && !air_util::ty_eq(tv.t, ev.t))
            {
                if (ev.p != null && ev.p.tag == APRD_INT && air_util::ty_is_int(tv.t)) { ev = lw.lit_int(ev.p.ival, tv.t); }
                else if (tv.p != null && tv.p.tag == APRD_INT && air_util::ty_is_int(ev.t)) { tv = lw.lit_int(tv.p.ival, ev.t); }
                else if (tv.p != null && tv.p.tag == APRD_INT && ev.t.tag == ATYP_PTR) { tv = lw.coerce_arg(n.children[1], tv, ev.t); }
                else if (ev.p != null && ev.p.tag == APRD_INT && tv.t.tag == ATYP_PTR) { ev = lw.coerce_arg(n.children[2], ev, tv.t); }
                else if (lw.carries(tv.t) || lw.carries(ev.t)) { char[200] tb2; usz tn2 = mang(tv.t, &tb2[0], 0, 100); tb2[tn2] = 0; char[100] eb2; usz en2 = mang(ev.t, &eb2[0], 0, 100); eb2[en2] = 0; char[320] mb2; snprintf(&mb2[0], 320, "%s vs %s", &tb2[0], &eb2[0]); lw.err(n, "if branches have different types", lw.dup(&mb2[0])); return lw.unit(); }
            }
            jt = tv.t;
        }
        else if (t_live) { jt = tv.t; }
        else if (e_live) { jt = ev.t; }
    }
    bool carry = has_else && lw.carries(jt);
    char* pn = null;
    if (carry) { pn = lw.fresh("_j"); lw.blks[jb].pnames[0] = pn; lw.blks[jb].ptys[0] = jt; lw.blks[jb].np = 1; }
    if (t_live)
    {
        lw.cur = t_end;
        if (carry) { Vx[1] a; a[0] = tv; lw.t_jump(jb, &a[0], 1); } else { lw.t_jump0(jb); }
    }
    if (e_live)
    {
        lw.cur = e_end;
        if (carry) { Vx[1] a; a[0] = ev; lw.t_jump(jb, &a[0], 1); } else { lw.t_jump0(jb); }
    }
    if (lw.blks[jb].npred == 0) { lw.cur = NOBLK; return lw.unit(); }
    lw.cur = jb;
    if (carry) { return lw.vref(pn, jt); }
    return lw.unit();
}

fn Vx Low.while_(Low* lw, Node* n)
{
    if (n.child_count < 2) { return lw.unit(); }
    bool post = (n.flags & pfront_core::NF_POSTTEST) != 0;
    if (post)
    {
        lw.posttest_count++;
        // `do body while cond`: the body runs once before the first test.
        // Shape: entry -> body -> head(cond ? body : exit). `continue`
        // targets head (the TEST), not the body -- re-running the body
        // unconditionally would skip the condition forever.
        usz body = lw.blk("dw.body"); usz head = lw.blk("dw.head"); usz exit = lw.blk("dw.exit");
        lw.t_jump0(body);
        lw.cur = body;
        lw.loops[lw.nloops].brk = exit; lw.loops[lw.nloops].cont = head; lw.nloops++;
        lw.expr(n.children[1], null);
        lw.nloops--;
        if (lw.live()) { lw.t_jump0(head); }
        if (lw.blks[head].npred == 0) { lw.cur = NOBLK; return lw.unit(); }
        lw.cur = head;
        Vx c = lw.expr(n.children[0], lw.m.t_bool);
        if (lw.live())
        {
            if (c.t == null || c.t.tag != ATYP_BOOL) { lw.err(n, "while condition is not a bool", null); return lw.unit(); }
            lw.t_cond(c, body, exit);
        }
        lw.cur = lw.blks[exit].npred > 0 ? exit : NOBLK;
        return lw.unit();
    }
    usz head = lw.blk("wh.head"); usz body = lw.blk("wh.body"); usz exit = lw.blk("wh.exit");
    lw.t_jump0(head);
    lw.cur = head;
    Vx c = lw.expr(n.children[0], lw.m.t_bool);
    if (lw.live())
    {
        if (c.t == null || c.t.tag != ATYP_BOOL) { lw.err(n, "while condition is not a bool", null); return lw.unit(); }
        lw.t_cond(c, body, exit);
    }
    lw.cur = body;
    lw.loops[lw.nloops].brk = exit; lw.loops[lw.nloops].cont = head; lw.nloops++;
    lw.expr(n.children[1], null);
    lw.nloops--;
    if (lw.live()) { lw.t_jump0(head); }
    lw.cur = lw.blks[exit].npred > 0 ? exit : NOBLK;
    return lw.unit();
}

fn Vx Low.loop_(Low* lw, Node* n)
{
    usz head = lw.blk("lp.head"); usz exit = lw.blk("lp.exit");
    lw.t_jump0(head);
    lw.cur = head;
    lw.loops[lw.nloops].brk = exit; lw.loops[lw.nloops].cont = head; lw.nloops++;
    if (n.child_count > 0) { lw.expr(n.children[n.child_count - 1], null); }
    lw.nloops--;
    if (lw.live()) { lw.t_jump0(head); }
    lw.cur = lw.blks[exit].npred > 0 ? exit : NOBLK;
    return lw.unit();
}

// ── systems primitives ──
// `atomic_add(p, v)` & co: p is a typed pointer to an integer of 8..64 bits; the result is the OLD value (the new value for
// nothing), `atomic_load(p)` the value, `atomic_store(p, v)` unit, `atomic_cmpxchg(p, expected, new)` the old value.
// A trailing "acquire"/"release"/"acq_rel"/"relaxed"/"seq_cst" string picks the memory order (default seq_cst).
fn Vx Low.atomic_(Low* lw, Node* n)
{
    long op = (long)n.p.op; long ord = (long)n.p.ival;
    usz want_ops = (op == 0) ? 1 : (op == 13 ? 3 : 2);
    if (n.child_count != want_ops) { lw.err(n, "wrong number of operands for an atomic operation", null); return lw.unit(); }
    Vx pv = lw.expr(n.children[0], null); if (!lw.live()) { return lw.unit(); }
    AirTyp* el = pv.t != null && pv.t.tag == ATYP_PTR ? pv.t.args[0] : null;
    if (el == null || !air_util::ty_is_int(el) || air_util::ty_bits(el) > 64) { lw.err(n, "an atomic operation needs a pointer to an integer of at most 64 bits", null); return lw.unit(); }
    if (op == 0 && (ord == 2 || ord == 3)) { lw.err(n, "an atomic load cannot be release or acq_rel", null); return lw.unit(); }
    if (op == 1 && (ord == 1 || ord == 3)) { lw.err(n, "an atomic store cannot be acquire or acq_rel", null); return lw.unit(); }
    // (operands are evaluated after the pointer; literals take the element type)
    Vx[2] ov; usz no = 0;
    for (usz i = 1; i < n.child_count; i++)
    {
        Vx v = lw.expr(n.children[i], el); v = lw.coerce_arg(n.children[i], v, el);
        if (!lw.live()) { return lw.unit(); }
        ov[no] = v; no++;
    }
    Ins* ins = lw.push(I_ATOMIC); if (ins == null) { return lw.unit(); }
    ins.nargs = 1 + no; ins.args[0] = pv.p;
    for (usz i = 0; i < no; i++) { ins.args[i + 1] = ov[i].p; }
    ins.aop = (int)op; ins.aord = (int)ord;
    ins.name = lw.fresh("_at");
    return lw.vref(ins.name, op == 1 ? lw.m.t_unit : el);
}
// GCC-style `asm { "template" : "=r"(out) : "r"(in) : "memory" }` becomes one LLVM inline-asm call. `%N` is the Nth operand
// (outputs first), `%%` a percent. Up to 8 outputs (one: its value is the value of the asm expression; several: a tuple, each
// output also stored to its place). `+r` is an in/out operand: an output tied to an input that is the place's current value.
fn Vx Low.asm_(Low* lw, Node* n)
{
    air_util::Sb tmpl; tmpl.init(); air_util::Sb cons; cons.init();
    Pl[8] outps; AirTyp*[8] ots; bool[8] plus; usz no = 0; bool inputs_seen = false;
    Vx[16] iv; usz ni = 0; usz nt = 0;
    char[320] clob; clob[0] = 0; usz cl = 0;
    // pass 1: the template strings (no group) and the single output
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* cn = n.children[i]; if (cn == null) { continue; }
        if (cn.kind == Nk.N_EXPR_STRING && cn.p.aux == 0 && cn.p.sptr != null)
        {
            char* raw = lw.a.dup(cn.p.sptr, (usz)cn.p.slen); usz dl = air_lower::lit_decode(cn.p.sptr, (usz)cn.p.slen, raw);
            if (nt > 0) { tmpl.putc('\n'); }
            for (usz j = 0; j < dl; j++)
            {
                char ch = raw[j];
                if (ch == '%' && j + 1 < dl && raw[j + 1] == '%') { tmpl.putc('%'); j++; }
                else if (ch == '%' && j + 1 < dl && raw[j + 1] >= '0' && raw[j + 1] <= '9') { tmpl.putc('$'); }
                else if (ch == '$') { tmpl.put("$$"); }
                else { tmpl.putc(ch); }
            }
            nt++;
        }
    }
    // pass 2: outputs (group 1), inputs (group 2), clobbers (group 3), in source order
    for (int grp = 1; grp <= 3; grp++)
    {
        for (usz i = 0; i < n.child_count; i++)
        {
            Node* cn = n.children[i];
            if (cn == null || cn.kind != Nk.N_EXPR_STRING || cn.p.aux != grp || cn.p.sptr == null) { continue; }
            char* raw = lw.a.dup(cn.p.sptr, (usz)cn.p.slen); usz dl = air_lower::lit_decode(cn.p.sptr, (usz)cn.p.slen, raw);
            raw[dl] = 0;
            Node* operand = (i + 1 < n.child_count && n.children[i + 1] != null && !(n.children[i + 1].kind == Nk.N_EXPR_STRING && n.children[i + 1].p.aux != 0)) ? n.children[i + 1] : null;
            if (grp == 3)
            {
                if (cons.n > 0) { cons.putc(','); }
                cons.put("~{"); cons.put(raw); cons.putc('}');
            }
            else if (grp == 1)
            {
                if (no >= 8) { lw.unsup(n, "asm with more than 8 outputs"); return lw.unit(); }
                Pl op1;
                if (operand == null || !lw.place(operand, &op1)) { lw.unsup(n, "asm output that is not a place"); return lw.unit(); }
                outps[no] = op1; ots[no] = op1.t; plus[no] = raw[0] == '+'; no++;
                if (cons.n > 0) { cons.putc(','); }
                if (raw[0] == '+') { cons.putc('='); cons.put(raw + 1); } else { cons.put(raw); }
            }
            else
            {
                if (operand == null) { lw.err(n, "asm input without an operand", null); return lw.unit(); }
                Vx v = lw.expr(operand, null); if (!lw.live()) { return lw.unit(); }
                if (ni >= 32) { lw.unsup(n, "asm with more than 32 inputs"); return lw.unit(); }
                iv[ni] = v; ni++; inputs_seen = true;
                if (cons.n > 0) { cons.putc(','); }
                cons.put(raw);
            }
        }
    }
    (void)inputs_seen; (void)cl; (void)clob;
    for (usz k = 0; k < no; k++)   // the hidden inputs of `+` operands come after the explicit ones: each is tied to its output by number
    {
        if (!plus[k]) { continue; }
        if (ni >= 32) { lw.unsup(n, "asm with more than 32 inputs"); return lw.unit(); }
        iv[ni] = lw.load(outps[k].ptr, outps[k].t); ni++;
        cons.putc(','); cons.putc((char)('0' + k));
    }
    if (!lw.live()) { return lw.unit(); }
    Ins* ins = lw.push(I_ASM); if (ins == null) { return lw.unit(); }
    ins.nargs = ni; for (usz i = 0; i < ni; i++) { ins.args[i] = iv[i].p; }
    ins.text = lw.dup(tmpl.d == null ? (char*)"" : tmpl.d); ins.cons = lw.dup(cons.d == null ? (char*)"" : cons.d);
    ins.rty = no == 0 ? lw.m.t_unit : (no == 1 ? ots[0] : air_ir::air_mk_typ_tuple(lw.a, &ots[0], no));
    ins.dialect = (n.p.aux & 2) != 0 ? 1 : 0;
    ins.name = lw.fresh("_asm");
    Vx r = lw.vref(ins.name, ins.rty);
    if (no == 0) { return lw.unit(); }
    if (no == 1) { lw.store(outps[0].ptr, r); return r; }
    for (usz k = 0; k < no; k++)
    {
        Ins* pi = lw.push(I_PROJ); if (pi == null) { return lw.unit(); }
        pi.name = lw.fresh("_p"); pi.a = r.p; pi.idx = (long)k;
        lw.store(outps[k].ptr, lw.vref(pi.name, ots[k]));
    }
    return r;
}
// `x[lo..hi]` / `x[lo..=hi]` over an array (aliases it), a slice or `str`, or a pointer (unchecked)
fn Vx Low.slicing(Low* lw, Node* n)
{
    Node* rg = n.children[1];
    bool open_hi = rg.child_count < 2;     // `xs[lo..]`: up to the length
    bool incl = (rg.flags & pfront_core::NF_INCLUSIVE) != 0;
    AirTyp* bt = lw.hint(n.children[0]);
    AirTyp* i64t = lw.m.t_i64;
    Vx lo = lw.coerce(lw.expr(rg.children[0], i64t), i64t);
    Vx hi;
    if (!open_hi) { hi = lw.coerce(lw.expr(rg.children[1], i64t), i64t); }
    if (!lw.live()) { return lw.unit(); }
    if (incl && !open_hi) { hi = lw.binop(ABIN_ADD, hi, lw.lit_int(1, i64t)); }
    AirPrd* base = null; AirTyp* el = null; AirTyp* rt = null; bool checked = true; Vx len;
    if (bt != null && bt.tag == ATYP_ARRAY)
    {
        el = bt.args[0]; rt = lw.fat_ty(el, false); len = lw.lit_int(bt.ival, i64t);
        if (open_hi) { hi = len; }
        Pl bp;
        if (!lw.place(n.children[0], &bp) || !air_util::ty_eq(bp.t, bt))
        {
            Vx av = lw.expr(n.children[0], bt); if (!lw.live()) { return lw.unit(); }
            Vx sl = lw.alloca_(bt); lw.store(sl.p, av); bp.ptr = sl.p; bp.t = bt;
        }
        lw.bounds(hi, lw.binop(ABIN_ADD, len, lw.lit_int(1, i64t)));
        lw.bounds(lo, lw.binop(ABIN_ADD, hi, lw.lit_int(1, i64t)));
        Vx[2] ix; ix[0] = lw.lit_int(0, i64t); ix[1] = lo;
        base = lw.gep(bp.ptr, bt, &ix[0], 2, el).p;
        // (the gep above is one past the end for lo == len, which is fine: the length is zero)
    }
    else if (lw.fat_elem(bt) != null)
    {
        el = lw.fat_elem(bt); rt = bt;
        Vx sv = lw.expr(n.children[0], null); if (!lw.live()) { return lw.unit(); }
        Vx sp = lw.field_of(sv, "ptr", 0, lw.ptr(el)); len = lw.coerce(lw.field_of(sv, "len", 1, lw.m.t_usz), i64t);
        if (open_hi) { hi = len; }
        lw.bounds(hi, lw.binop(ABIN_ADD, len, lw.lit_int(1, i64t)));
        lw.bounds(lo, lw.binop(ABIN_ADD, hi, lw.lit_int(1, i64t)));
        Vx[1] ix1; ix1[0] = lo;
        base = lw.gep(sp.p, el, &ix1[0], 1, el).p;
    }
    else
    {
        Vx pv = lw.expr(n.children[0], null); if (!lw.live()) { return lw.unit(); }
        el = lw.pointee(pv.t);
        if (el == null) { lw.err(n, "slicing a value that is neither a pointer, an array nor a slice", null); return lw.unit(); }
        rt = lw.fat_ty(el, false); checked = false;
        if (open_hi) { lw.err(n, "an open-ended slice of a raw pointer has no length to run to", null); return lw.unit(); }
        Vx[1] ix1; ix1[0] = lo;
        base = lw.gep(pv.p, el, &ix1[0], 1, el).p;
    }
    if (!checked) { }
    Vx cnt = lw.binop(ABIN_SUB, hi, lo);
    Vx bp2; bp2.p = base; bp2.t = lw.ptr(el);
    return lw.mk_fat(rt, bp2, cnt);
}
// `for x in xs`: an array or slice (or `str`, as bytes) is walked by index; the iterable is evaluated once
fn Vx Low.for_each(Low* lw, Node* n, Node* pat, Node* it, Node* body)
{
    AirTyp* bt = lw.hint(it);
    AirPrd* base = null; AirTyp* el = null; Vx len;
    Vx pre; bool have_pre = false;
    if (bt == null) { pre = lw.expr(it, null); if (!lw.live()) { return lw.unit(); } bt = pre.t; have_pre = true; }   // a literal array: its own type
    if (bt != null && bt.tag == ATYP_ARRAY)
    {
        el = bt.args[0]; len = lw.lit_int(bt.ival, lw.m.t_i64);
        Pl bp;
        if (!have_pre && lw.place(it, &bp) && air_util::ty_eq(bp.t, bt))
        {
            Vx[2] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int(0, lw.m.t_i64);
            base = lw.gep(bp.ptr, bt, &ix[0], 2, el).p;
        }
        else
        {
            Vx av = have_pre ? pre : lw.expr(it, bt); if (!lw.live()) { return lw.unit(); }
            Vx sl = lw.alloca_(bt); lw.store(sl.p, av);
            Vx[2] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int(0, lw.m.t_i64);
            base = lw.gep(sl.p, bt, &ix[0], 2, el).p;
        }
    }
    else if (lw.fat_elem(bt) != null)
    {
        el = lw.fat_elem(bt);
        Vx sv = have_pre ? pre : lw.expr(it, null); if (!lw.live()) { return lw.unit(); }
        base = lw.field_of(sv, "ptr", 0, lw.ptr(el)).p; len = lw.coerce(lw.field_of(sv, "len", 1, lw.m.t_usz), lw.m.t_i64);
    }
    else if (it != null && it.kind == Nk.N_EXPR_STRING)
    {
        // `for c in "..."`: a string literal has no hint-based type (hint()
        // answers ptr u8, which is not a fat), but ASKED FOR the str record it
        // lowers to { ptr, len } like any slice -- elements are the bytes.
        el = lw.m.t_u8;
        Vx sv = lw.expr(it, lw.fat_ty(null, true));
        if (!lw.live()) { return lw.unit(); }
        base = lw.field_of(sv, "ptr", 0, lw.ptr(el)).p;
        len = lw.coerce(lw.field_of(sv, "len", 1, lw.m.t_usz), lw.m.t_i64);
    }
    else { lw.unsup(n, "for over something that is not a range, an array or a slice"); return lw.unit(); }
    if (!lw.live()) { return lw.unit(); }
    Vx slot = lw.alloca_(lw.m.t_i64);
    lw.store(slot.p, lw.lit_int(0, lw.m.t_i64));
    usz head = lw.blk("fe.head"); usz body_b = lw.blk("fe.body"); usz step = lw.blk("fe.step"); usz exit = lw.blk("fe.exit");
    lw.t_jump0(head);
    lw.cur = head;
    Vx i = lw.load(slot.p, lw.m.t_i64);
    Vx c = lw.binop(ABIN_LT, i, len);
    lw.t_cond(c, body_b, exit);
    lw.cur = body_b;
    if (pat != null && pat.kind == Nk.N_PAT_IDENT)
    {
        Vx[1] ix1; ix1[0] = i;
        Vx g = lw.gep(base, el, &ix1[0], 1, el);
        Vx ev = lw.load(g.p, el);
        if ((pat.flags & (pfront_core::NF_MUT | pfront_core::NF_ADDR_TAKEN)) != 0 || lw.has_defer(body))
        {
            Vx es = lw.alloca_(el); lw.store(es.p, ev); lw.bind_var(pat, es.p, el, true);
        }
        else
        {
            char* nm = lw.uname(lw.text(pat));
            Ins* ins = lw.push(I_LET);
            if (ins != null) { ins.name = nm; ins.a = ev.p; ev.p.ty = el; lw.bind_var(pat, air_ir::air_mk_var(lw.a, nm), el, false); }
        }
    }
    lw.loops[lw.nloops].brk = exit; lw.loops[lw.nloops].cont = step; lw.nloops++;
    lw.expr(body, null);
    lw.nloops--;
    if (lw.live()) { lw.t_jump0(step); }
    if (lw.blks[step].npred > 0)
    {
        lw.cur = step;
        Vx cur = lw.load(slot.p, lw.m.t_i64);
        Vx nx = lw.binop(ABIN_ADD, cur, lw.lit_int(1, lw.m.t_i64));
        lw.store(slot.p, nx);
        lw.t_jump0(head);
    }
    lw.cur = exit;
    return lw.unit();
}
fn Vx Low.for_(Low* lw, Node* n)
{
    if (n.child_count < 3) { return lw.unit(); }
    Node* pat = n.children[0]; Node* it = n.children[1]; Node* body = n.children[2];
    if (it != null && (it.kind != Nk.N_EXPR_RANGE || it.child_count < 2)) { return lw.for_each(n, pat, it, body); }
    if (it == null) { lw.unsup(n, "for without an iterable"); return lw.unit(); }
    bool incl = (it.flags & pfront_core::NF_INCLUSIVE) != 0;
    AirTyp* h = lw.hint(it.children[0]); if (h == null) { h = lw.hint(it.children[1]); }
    if (h == null) { h = lw.m.t_i64; }
    Vx lo = lw.expr(it.children[0], h); Vx hi = lw.expr(it.children[1], h);
    if (!lw.live()) { return lw.unit(); }
    if (lo.t != null && !air_util::ty_is_int(lo.t)) { lw.err(n, "for range bounds are not integers", null); return lw.unit(); }
    if (hi.t != null && !air_util::ty_eq(lo.t, hi.t)) { hi = lw.coerce(hi, lo.t); }
    AirTyp* t = lo.t;
    // Static-range unrolling: when BOTH bounds lowered to integer constants
    // and the trip count is small, the `for` becomes its body inlined once
    // per trip with the counter bound to a fresh constant each time -- no
    // header block, no compare, no backedge. `find_var` answers the LATEST
    // binding of the pattern, so each trip's rebinding is exactly what the
    // loop header's reload would have produced. A body with `break` /
    // `continue` has no loop blocks to target and keeps the real loop, as
    // does a mutable or address-taken counter (a slot must survive across
    // trips) and a body with `defer` (it reads the counter at replay time).
    if (lo.p != null && lo.p.tag == APRD_INT && hi.p != null && hi.p.tag == APRD_INT
        && pat != null && pat.kind == Nk.N_PAT_IDENT
        && (pat.flags & (pfront_core::NF_MUT | pfront_core::NF_ADDR_TAKEN)) == 0
        && !lw.has_defer(body) && !lw.has_loop_ctl(body))
    {
        long vlo = lo.p.ival; long vhi = hi.p.ival;
        long ntrip = incl ? (vhi - vlo + 1) : (vhi - vlo);
        if (ntrip >= 0 && ntrip <= 8)
        {
            for (long k = vlo; k < (incl ? vhi + 1 : vhi); k++)
            {
                Vx ik = lw.lit_int(k, t);
                char* nm = lw.uname(lw.text(pat));
                Ins* ins = lw.push(I_LET);
                if (ins != null) { ins.name = nm; ins.a = ik.p; ik.p.ty = t; }
                lw.bind_var(pat, air_ir::air_mk_var(lw.a, nm), t, false);
                lw.expr(body, null);
                if (!lw.live()) { return lw.unit(); }   // the body returned
            }
            lw.unroll_trip = lw.unroll_trip + (usz)(ntrip < 0 ? 0 : ntrip);
            return lw.unit();
        }
    }
    Vx slot = lw.alloca_(t);
    lw.store(slot.p, lo);
    usz head = lw.blk("for.head"); usz body_b = lw.blk("for.body"); usz step = lw.blk("for.step"); usz exit = lw.blk("for.exit");
    lw.t_jump0(head);
    lw.cur = head;
    Vx i = lw.load(slot.p, t);
    Vx c = lw.binop(incl ? ABIN_LE : ABIN_LT, i, hi);
    lw.t_cond(c, body_b, exit);
    lw.cur = body_b;
    if (pat != null && pat.kind == Nk.N_PAT_IDENT && lw.has_defer(body))
    {
        lw.bind_var(pat, slot.p, t, true);   // a deferred statement reads the counter when it replays (after the loop: the exit value)
    }
    else if (pat != null && pat.kind == Nk.N_PAT_IDENT)
    {
        char* nm = lw.uname(lw.text(pat));
        Ins* ins = lw.push(I_LET);
        if (ins != null) { ins.name = nm; ins.a = i.p; i.p.ty = t; lw.bind_var(pat, air_ir::air_mk_var(lw.a, nm), t, false); }
    }
    lw.loops[lw.nloops].brk = exit; lw.loops[lw.nloops].cont = step; lw.nloops++;
    lw.expr(body, null);
    lw.nloops--;
    if (lw.live()) { lw.t_jump0(step); }
    if (lw.blks[step].npred > 0)
    {
        lw.cur = step;
        Vx cur = lw.load(slot.p, t);
        Vx nx = lw.binop(ABIN_ADD, cur, lw.lit_int(1, t));
        lw.store(slot.p, nx);
        lw.t_jump0(head);
    }
    lw.cur = exit;
    return lw.unit();
}

// ── patterns and match ─────────────────────────────────────────────────────
// Tests `v` against pattern `p`; on mismatch control goes to `fail`. Binds names. Returns false if unsupported.
fn bool Low.pat(Low* lw, Node* p, Vx v, usz fail)
{
    // A pattern is consumed as a whole -- its sub-patterns, literals and field
    // names are read by pat_node/pat_variant rather than dispatched one by one --
    // so mark the whole subtree here or every sub-pattern reads as unlowered.
    if (lw.audit && p != null) { air_audit::mark_tree(p); }
    if (p == null) { return true; }
    switch (p.kind)
    {
        case Nk.N_PAT_WILDCARD: return true;
        case Nk.N_PAT_IDENT:
        {
            if (lw.is_unit_t(v.t)) { return true; }
            if (lw.pat_mut || (p.flags & (pfront_core::NF_MUT | pfront_core::NF_ADDR_TAKEN)) != 0)   // `mut x` / `&x` / `let mut (a, b)`: a stack slot
            {
                Vx sl = lw.alloca_(v.t); lw.store(sl.p, v); lw.bind_var(p, sl.p, v.t, true); return true;
            }
            char* nm = lw.uname(lw.text(p));
            Ins* ins = lw.push(I_LET); if (ins == null) { return true; }
            ins.name = nm; ins.a = v.p; v.p.ty = v.t;
            lw.bind_var(p, air_ir::air_mk_var(lw.a, nm), v.t, false);
            return true;
        }
        case Nk.N_PAT_LITERAL:
        {
            if (p.child_count == 0) { lw.unsup(p, "literal pattern"); return false; }
            Node* lit = p.children[0];
            Vx l = lw.expr(lit, v.t);
            if (!lw.live()) { return true; }
            if (l.t != null && v.t != null && !air_util::ty_eq(l.t, v.t))
            {
                if (l.p != null && l.p.tag == APRD_INT && air_util::ty_is_int(v.t)) { l = lw.lit_int(l.p.ival, v.t); }
                else { lw.err(p, "pattern type differs from the scrutinee", null); return false; }
            }
            Vx eq = lw.binop(ABIN_EQ, v, l);
            usz ok = lw.blk("pat.ok");
            lw.t_cond(eq, ok, fail);
            lw.cur = ok;
            return true;
        }
        case Nk.N_PAT_RANGE:
        {
            if (p.child_count < 2) { lw.unsup(p, "range pattern"); return false; }
            Vx lo = lw.expr(p.children[0], v.t); Vx hi = lw.expr(p.children[1], v.t);
            Vx a = lw.binop(ABIN_GE, v, lo);
            Vx b = lw.binop((p.flags & pfront_core::NF_INCLUSIVE) != 0 ? ABIN_LE : ABIN_LT, v, hi);
            usz mid = lw.blk("pat.mid"); usz ok = lw.blk("pat.ok");
            lw.t_cond(a, mid, fail);
            lw.cur = mid;
            lw.t_cond(b, ok, fail);
            lw.cur = ok;
            return true;
        }
        case Nk.N_PAT_TUPLE:
        {
            if (p.child_count == 0 && lw.is_unit_t(v.t)) { return true; }
            if (v.t == null || v.t.tag != ATYP_TUPLE || v.t.arg_count != p.child_count) { lw.unsup(p, "tuple pattern against this type"); return false; }
            for (usz i = 0; i < p.child_count; i++)
            {
                Ins* ins = lw.push(I_PROJ); if (ins == null) { return true; }
                ins.name = lw.fresh("_p"); ins.a = v.p; ins.idx = (long)i;
                Vx e = lw.vref(ins.name, v.t.args[i]);
                if (!lw.pat(p.children[i], e, fail)) { return false; }
            }
            return true;
        }
        case Nk.N_PAT_VARIANT: case Nk.N_PAT_STRUCT:
        {
            Enm* e = lw.enum_of_ty(v.t);
            Node*[12] subs; usz ns = 0;
            if (e != null && p.kind == Nk.N_PAT_VARIANT)
            {
                long vi = lw.variant_index(e, lw.dname(p), p.resolved);
                if (vi < 0) { lw.err(p, "pattern names no variant of the scrutinee's enum", lw.dname(p)); return false; }
                for (usz i = 0; i < p.child_count && ns < 12; i++) { Node* c = p.children[i]; if (c != null && pfront_core::is_pattern(c.kind)) { subs[ns] = c; ns++; } }
                return lw.pat_variant(e, (usz)vi, &subs[0], ns, v, fail);
            }
            if (e != null)    // `{ A: a }` / `{ B }` on an enum
            {
                for (usz i = 0; i < p.child_count; i++)
                {
                    Node* f = p.children[i]; if (f == null || f.kind != Nk.N_PAT_FIELD) { continue; }
                    long vi = lw.variant_index(e, lw.dname(f), null);
                    if (vi < 0) { lw.err(f, "pattern names no variant of the scrutinee's enum", lw.dname(f)); return false; }
                    if (e.v[(usz)vi].nf > 0 && f.child_count > 0) { subs[0] = f.children[0]; ns = 1; }
                    return lw.pat_variant(e, (usz)vi, &subs[0], ns, v, fail);
                }
                lw.unsup(p, "enum struct-pattern without a variant"); return false;
            }
            AirDecl* sd = lw.data_of(v.t);   // struct pattern
            if (sd == null || sd.ctor_count != 1) { lw.unsup(p, "struct pattern against this type"); return false; }
            for (usz i = 0; i < p.child_count; i++)
            {
                Node* f = p.children[i]; if (f == null || f.kind != Nk.N_PAT_FIELD) { continue; }
                char* fnm = lw.dname(f); long k = -1;
                AirTyp* ft = fnm == null ? null : lw.field_ty(v.t, fnm, &k);
                if (ft == null) { lw.err(f, "field is not declared", fnm); return false; }
                Vx fv = lw.field_of(v, fnm, k, ft);
                if (f.child_count > 0 && f.children[0] != null) { if (!lw.pat(f.children[0], fv, fail)) { return false; } }
            }
            return true;
        }
        case Nk.N_PAT_OR:
        {
            /*
             Or-pattern: `| A | B -> ...`, parsed as an n-ary N_PAT_OR.

             Neither lowerer handled this, so every or-pattern was refused with
             "pattern (not lowered yet)" even though AIR has carried an APAT_OR
             constructor all along (air_ir.c3, air_write, air_read, air_emit all
             define it) -- the producer was simply missing. A construct the IR
             can express and the front end refuses is not a backend gap; it is
             an unfinished lowering.

             Each alternative matches the SAME scrutinee, and only one of them
             runs, so each is compiled against `fail` = the next alternative's
             entry block. The last alternative falls through to the caller's
             `fail`. Bindings inside alternatives therefore live in separate
             blocks, which is what the semantics require: `| Some(x) | None`
             must not promise `x` after the match.

             Binds correct by construction: the arm body is only reachable after
             one alternative succeeded.
            */
            if (p.child_count < 2) { lw.unsup(p, "or-pattern with fewer than two alternatives"); return false; }
            usz n = p.child_count;
            bool ok = true;
            for (usz i = 0; i < n && ok; i++)
            {
                /*
                 Each alternative tests the same scrutinee and jumps to the next
                 one's block when it does not match; the last alternative falls
                 through to the caller's `fail`.

                 A failed alternative does NOT leave `lw.cur` live -- pat_variant
                 sets cur to NOBLK after emitting t_cond -- so the next
                 alternative has to be entered explicitly rather than assumed.
                */
                usz alt_fail = (i + 1 < n) ? lw.blk("or.next") : fail;
                lw.cur = alt_fail;
                ok = lw.pat(p.children[i], v, alt_fail);
            }
            return ok;
        }
        default:
            lw.unsup(p, "pattern"); return false;
    }
}
fn bool Low.irrefutable(Low* lw, Node* p)
{
    if (p == null) { return true; }
    if (p.kind == Nk.N_PAT_WILDCARD || p.kind == Nk.N_PAT_IDENT) { return true; }
    if (p.kind == Nk.N_PAT_TUPLE)
    {
        for (usz i = 0; i < p.child_count; i++) { if (!lw.irrefutable(p.children[i])) { return false; } }
        return true;
    }
    return false;
}

// arms: clause/match-arm nodes (pattern, [guard], body); scrutinees: one value per tuple slot
fn Vx Low.arms(Low* lw, Node** arms, usz narms, Vx* scr, usz nscr, AirTyp* want, bool tuple_pat)
{
    char* pn = null; AirTyp* jt = null; bool carry_known = false; bool carry = false;
    usz jb = lw.blk("m.join");
    // results are collected while arms are lowered; the join parameter is added
    // once the type is known. Grown on demand: the fixed [256] cap refused the
    // 257th arm with a lowering error, but a `case` of any width is legal and
    // the arm chain is the FALLBACK every other dispatch path relies on, so it
    // must not be the narrowest one left.
    usz end_cap = narms + 1;
    usz* end_blk = (usz*)malloc( (sz)(end_cap * usz::size) );
    Vx* end_val = (Vx*)malloc( (sz)(end_cap * Vx::size) );
    if (end_blk == null || end_val == null) { lw.err(null, "out of memory collecting match arms", null); return lw.unit(); }
    usz nend = 0;
    bool exhaustive = false;
    for (usz ai = 0; ai < narms; ai++)
    {
        Node* arm = arms[ai];
        if (lw.audit && arm != null) { air_audit::mark(arm); }
        if (arm == null || arm.child_count == 0) { continue; }
        usz next = lw.blk("arm.next");
        usz nv0 = lw.nvars;
        Node* pat = arm.children[0];
        bool ok = true;
        if (tuple_pat && nscr != 1)
        {
            if (pat.kind == Nk.N_PAT_IDENT || pat.kind == Nk.N_PAT_WILDCARD)   // `t`: the whole argument tuple
            {
                AirTyp*[MAXA] tts; for (usz i = 0; i < nscr && i < MAXA; i++) { tts[i] = scr[i].t; }
                AirPrd* tp = air_ir::air_new_AirPrd(lw.a); tp.tag = APRD_TUPLE;
                for (usz i = 0; i < nscr && i < MAXA; i++) { tp.add_sub(scr[i].p); }
                Vx tv = lw.let_(tp, air_ir::air_mk_typ_tuple(lw.a, &tts[0], nscr), "_tu");
                ok = lw.pat(pat, tv, next);
            }
            else
            {
                if (pat.kind != Nk.N_PAT_TUPLE || pat.child_count != nscr) { lw.unsup(pat, "clause pattern shape"); return lw.unit(); }
                for (usz i = 0; i < nscr && ok; i++) { ok = lw.pat(pat.children[i], scr[i], next); }
            }
        }
        else if (nscr == 0) { }
        else { ok = lw.pat(pat, scr[0], next); }
        if (!ok) { return lw.unit(); }
        Node* guard = null; Node* body = null;
        for (usz j = 1; j < arm.child_count; j++)
        {
            Node* c = arm.children[j]; if (c == null) { continue; }
            if (c.kind == Nk.N_GUARD) { guard = c; } else { body = c; }
        }
        bool irref = true;
        if (tuple_pat && nscr != 1 && pat.kind != Nk.N_PAT_TUPLE) { irref = lw.irrefutable(pat); }
        else if (tuple_pat && nscr != 1) { for (usz i = 0; i < nscr && i < pat.child_count; i++) { if (!lw.irrefutable(pat.children[i])) { irref = false; } } }
        else if (nscr > 0) { irref = lw.irrefutable(pat); }
        if (guard != null)
        {
            irref = false;
            Vx g = lw.expr(guard.child_count > 0 ? guard.children[0] : null, lw.m.t_bool);
            if (lw.live()) { usz gok = lw.blk("guard.ok"); lw.t_cond(g, gok, next); lw.cur = gok; }
        }
        Vx bv = body != null ? lw.expr(body, (carry_known && carry) ? jt : want) : lw.unit();
        if (lw.fn_errors > 0) { return lw.unit(); }
        if (lw.live())
        {
            end_blk[nend] = lw.cur; end_val[nend] = bv; nend++;
            if (!carry_known) { carry_known = true; jt = bv.t; carry = lw.carries(bv.t); }
            lw.cur = NOBLK;
        }
        lw.nvars = nv0;             // pattern names go out of scope
        if (irref && lw.blks[next].npred == 0) { exhaustive = true; break; }
        lw.cur = next;
        if (ai + 1 == narms)
        {
            // fell through every arm: the front end proved exhaustiveness, so this is unreachable;
            // a trap keeps a wrong proof from becoming silent undefined behaviour
            lw.t_end(T_TRAP);
        }
    }
    if (!exhaustive && lw.live()) { lw.t_end(T_TRAP); }
    if (carry) { pn = lw.fresh("_m"); lw.blks[jb].pnames[0] = pn; lw.blks[jb].ptys[0] = jt; lw.blks[jb].np = 1; }
    for (usz i = 0; i < nend; i++)
    {
        lw.cur = end_blk[i];
        Vx ev = end_val[i];
        if (carry)
        {
            if (ev.t != null && !air_util::ty_eq(ev.t, jt))
            {
                if (ev.p != null && ev.p.tag == APRD_INT && air_util::ty_is_int(jt)) { ev = lw.lit_int(ev.p.ival, jt); }
                else { lw.err(null, "match arms have different types", null); free((void*)end_blk); free((void*)end_val); return lw.unit(); }
            }
            Vx[1] a; a[0] = ev; lw.t_jump(jb, &a[0], 1);
        }
        else { lw.t_jump0(jb); }
    }
    free((void*)end_blk); free((void*)end_val);
    if (lw.blks[jb].npred == 0) { lw.cur = NOBLK; return lw.unit(); }
    lw.cur = jb;
    if (carry) { return lw.vref(pn, jt); }
    return lw.unit();
}

// A scalar-literal match — every arm is an integer/char/bool literal pattern
// (a wildcard last, optional) with no guards — lowers to ONE T_SWITCH
// terminator instead of a chain of compare-and-branch blocks. air_c writes
// that as a real C `switch`, and the match-analysis hint (NF_DENSE_SWITCH)
// rides along on the command. Returns false when the shape does not qualify;
// the caller then uses the general arm chain.
// Release the staging arrays of try_str_switch. The list it is called from is
// the same set at every exit, so one helper beats nine frees copy-pasted at each
// of the dozen "not this shape" returns (this codebase has no `goto`). The
// pointers a caller frees EARLY are nulled first, so the second release here is
// a no-op on them.
fn void ss_free(Node** arms, char* b0, usz* armix, char* cases,
                    usz* bodyb, usz* endb, Vx* endv, long* vals, usz* tos)
{
    free((void*)arms); free((void*)b0); free((void*)armix); free((void*)cases);
    free((void*)bodyb); free((void*)endb); free((void*)endv);
    free((void*)vals); free((void*)tos);
}

/*
 String-switch dispatch (two-level). A `match` on a `str` with string-literal
 arms lowered through the general arm chain runs one full comparison PER ARM.
 This lowerer dispatches on the scrutinee's LENGTH through a real jump table
 (t_switch, the same machinery the scalar switch uses -- as many slots as the
 literal has distinct lengths) and runs
 the byte comparison only inside the matching length's group: for k arms that
 is one field read plus a table jump plus at most one memcmp, instead of k
 comparisons. Arms whose literals share a length chain within their group;
 the empty-string arm is length 0 and an empty scrutinee dispatches there. A
 trailing wildcard or binder is the default, and without one the dispatch
 falls to a trap block, exactly like the scalar switch. The comparison inside
 the group is the fat equality -- length first, then memcmp -- so a string
 built at runtime matches its literal by content, not by pointer identity.
*/
fn Vx Low.try_str_switch(Low* lw, Node** armsx, usz narmsx, Vx* s, AirTyp* want)
{
    Vx nope; nope.p = null; nope.t = null;
    if (narmsx < 3) { return nope; }
    if (s.t == null || !lw.is_str_t(s.t)) { return nope; }   // str is the fat NOMINAL type, not the ATYP_STR tag
    usz na = narmsx;

    // qualify: string-literal arms (+ trailing wildcard/binder), no guards.
    // The lists are sized to the match: the [64] staging arrays used to drop
    // arm 65+ (and `nc >= 32` dropped the 33rd distinct LENGTH entirely).
    // Declared up front so the single cleanup label below can release all of
    // them: this function has a dozen "not this shape" exits and each one used
    // to have to remember six frees.
    char* cases = null;
    usz* bodyb = null; usz* endb = null; Vx* endv = null;
    long* vals = null; usz* tos = null;
    Node** arms = (Node**)malloc( (sz)((na + 1) * Node*::size) );
    char* b0 = (char*)malloc( (sz)((na + 1) * char::size) );
    usz* armix = (usz*)malloc( (sz)((na + 1) * usz::size) );
    if (arms == null || b0 == null || armix == null) { ss_free(arms, b0, armix, cases, bodyb, endb, endv, vals, tos); return nope; }
    usz nb = 0;
    Node* defpat = null; Node* defarm = null;
    for (usz ai = 0; ai < na; ai++)
    {
        Node* arm = armsx[ai];
        if (arm == null || arm.child_count == 0) { ss_free(arms, b0, armix, cases, bodyb, endb, endv, vals, tos); return nope; }
        bool guarded = false;
        for (usz j = 1; j < arm.child_count; j++) { if (arm.children[j] != null && arm.children[j].kind == Nk.N_GUARD) { guarded = true; } }
        if (guarded) { ss_free(arms, b0, armix, cases, bodyb, endb, endv, vals, tos); return nope; }
        Node* pat = arm.children[0];
        if (pat == null) { ss_free(arms, b0, armix, cases, bodyb, endb, endv, vals, tos); return nope; }
        if (pat.kind == Nk.N_PAT_WILDCARD || pat.kind == Nk.N_PAT_IDENT)
        {
            if (ai + 1 != na) { ss_free(arms, b0, armix, cases, bodyb, endb, endv, vals, tos); return nope; }   // binder/wildcard only as the last arm
            defpat = pat; defarm = arm;
            continue;
        }
        if (pat.kind != Nk.N_PAT_LITERAL || pat.child_count == 0) { ss_free(arms, b0, armix, cases, bodyb, endb, endv, vals, tos); return nope; }
        Node* lit = pat.children[0];
        if (lit == null || lit.kind != Nk.N_EXPR_STRING || lit.p.sptr == null) { ss_free(arms, b0, armix, cases, bodyb, endb, endv, vals, tos); return nope; }
        // the DECODED LENGTH of the literal: the dispatch groups by it. Two
        // arms of the same length land in one group and chain there. A
        // literal longer than the measurement window stays on the general
        // chain -- a capped length would name a group that cannot match it.
        if ((usz)lit.p.slen > 64) { ss_free(arms, b0, armix, cases, bodyb, endb, endv, vals, tos); return nope; }
        usz dl0 = (usz)lit.p.slen;
        char* raw = lw.a.dup(lit.p.sptr, dl0); usz dlen = air_lower::lit_decode(lit.p.sptr, dl0, raw);
        arms[nb] = arm; b0[nb] = (char)(long)dlen; armix[nb] = ai; nb++;
    }
    if (nb < 2) { ss_free(arms, b0, armix, cases, bodyb, endb, endv, vals, tos); return nope; }
    // distinct lengths -> case labels (duplicate labels are not C); too many
    // distinct lengths would spill the table
    cases = (char*)malloc( (sz)((nb + 1) * char::size) );
    if (cases == null) { ss_free(arms, b0, armix, cases, bodyb, endb, endv, vals, tos); return nope; }
    usz nc = 0;
    for (usz i = 0; i < nb; i++)
    {
        bool seen = false;
        for (usz j = 0; j < nc; j++) { if (cases[j] == b0[i]) { seen = true; } }
        if (!seen) { cases[nc] = b0[i]; nc++; }
    }

    // commit: lower every arm body into its own block, then the group chains.
    // `entry` is captured BEFORE the bodies: it is the block that holds the
    // scrutinee, and it gets the dispatch terminator at the end.
    usz entry = lw.cur;
    // Sized to the match, not to MAXA: a string switch with more than 64 arms
    // wrote past this buffer.
    bodyb = (usz*)malloc( (sz)((nb + 1) * usz::size) );
    endb = (usz*)malloc( (sz)((nb + 1) * usz::size) );
    endv = (Vx*)malloc( (sz)((nb + 1) * Vx::size) );
    if (bodyb == null || endb == null || endv == null) { ss_free(arms, b0, armix, cases, bodyb, endb, endv, vals, tos); return nope; }
    usz nend = 0;
    for (usz i = 0; i < nb; i++)
    {
        Node* arm = arms[i];
        Node* body = null;
        for (usz j = 1; j < arm.child_count; j++)
        {
            Node* c = arm.children[j]; if (c != null && c.kind != Nk.N_GUARD) { body = c; }
        }
        bodyb[i] = lw.blk("ss.arm"); lw.cur = bodyb[i];
        usz nv0 = lw.nvars;
        Vx bv = body != null ? lw.expr(body, want) : lw.unit();
        if (lw.fn_errors > 0) { ss_free(arms, b0, armix, cases, bodyb, endb, endv, vals, tos); return lw.unit(); }
        if (lw.live()) { endb[nend] = lw.cur; endv[nend] = bv; nend++; lw.cur = NOBLK; }
        lw.nvars = nv0;
    }
    // the default: the wildcard arm's body, or a trap when the front end has
    // every leading byte covered... it usually has not, so a missing wildcard
    // falls to the trap the scalar switch uses
    usz defb = lw.blk("ss.def"); lw.cur = defb;
    if (defarm != null)
    {
        Node* body = null;
        for (usz j = 1; j < defarm.child_count; j++)
        {
            Node* c = defarm.children[j]; if (c != null && c.kind != Nk.N_GUARD) { body = c; }
        }
        usz nv0 = lw.nvars;
        Vx bv = body != null ? lw.expr(body, want) : lw.unit();
        if (lw.fn_errors > 0) { ss_free(arms, b0, armix, cases, bodyb, endb, endv, vals, tos); return lw.unit(); }
        if (lw.live())
        {
            endb[nend] = lw.cur; endv[nend] = bv; nend++;
            if (defpat != null && defpat.kind == Nk.N_PAT_IDENT)
            {
                char* nm = lw.uname(lw.text(defpat));
                Ins* ins = lw.push(I_LET); if (ins != null) { ins.name = nm; ins.a = s.p; s.p.ty = s.t; }
                lw.bind_var(defpat, air_ir::air_mk_var(lw.a, nm), s.t, false);
            }
            lw.cur = NOBLK;
        }
        lw.nvars = nv0;
    }
    else { lw.t_end(T_TRAP); }

    // the LENGTH dispatch on the block that holds the scrutinee: one field
    // read, then a jump table over the literals' lengths. `entry` was captured
    // before the arm bodies were lowered -- after them cur is NOBLK.
    lw.cur = entry;
    Vx slen = lw.field_of(s[0], "len", 1, lw.m.t_usz);
    if (!lw.live()) { ss_free(arms, b0, armix, cases, bodyb, endb, endv, vals, tos); return lw.unit(); }

    vals = (long*)malloc( (sz)((nc + 1) * long::size) );
    tos = (usz*)malloc( (sz)((nc + 1) * usz::size) );
    if (vals == null || tos == null) { ss_free(arms, b0, armix, cases, bodyb, endb, endv, vals, tos); return nope; }
    usz nv = 0;
    for (usz ci = 0; ci < nc; ci++)
    {
        // the group: chain every arm whose literal has this length; inside,
        // the fat equality compares length again (one i64) and then the bytes
        usz grp = lw.blk("ss.grp"); lw.cur = grp;
        long cv = (long)cases[ci] & 0xFF;
        for (usz i = 0; i < nb; i++)
        {
            if (((long)b0[i] & 0xFF) != cv) { continue; }
            Node* arm = arms[i];
            Node* pat = arm.children[0];
            Node* lit = pat.children[0];
            Vx lv = lw.expr(lit, s.t);
            if (!lw.live()) { ss_free(arms, b0, armix, cases, bodyb, endb, endv, vals, tos); return lw.unit(); }
            Vx eq = lw.binop(ABIN_EQ, s[0], lv);
            usz ok = bodyb[i];
            usz nx = lw.blk("ss.nx");
            lw.t_cond(eq, ok, nx);
            lw.cur = nx;
        }
        // every arm of this length missed: the default
        lw.t_jump0(defb);
        vals[nv] = cv; tos[nv] = grp; nv++;
    }
    lw.cur = entry;
    lw.t_switch(slen.p, vals, tos, nv, defb, true);
    // Everything except the per-arm end blocks is dead once the table is
    // installed; release it before the join plumbing, which has its own exits.
    free((void*)vals); free((void*)tos); free((void*)arms); free((void*)b0);
    free((void*)armix); free((void*)cases); free((void*)bodyb);
    vals = null; tos = null; arms = null; b0 = null; armix = null; cases = null; bodyb = null;

    // join plumbing, identical to the scalar switch
    usz jb = lw.blk("ss.join");
    char* pn = null; AirTyp* jt = null; bool carry_known = false; bool carry = false;
    for (usz i = 0; i < nend; i++)
    {
        lw.cur = endb[i];
        Vx ev = endv[i];
        if (!carry_known) { carry_known = true; jt = ev.t; carry = lw.carries(ev.t); }
        if (carry)
        {
            if (jt == null || !air_util::ty_eq(ev.t, jt))
            {
                if (ev.p != null && ev.p.tag == APRD_INT && jt != null && air_util::ty_is_int(jt)) { ev = lw.lit_int(ev.p.ival, jt); }
                else { lw.err(null, "match arms have different types", null); ss_free(arms, b0, armix, cases, bodyb, endb, endv, vals, tos); return lw.unit(); }
            }
            Vx[1] a; a[0] = ev;
            if (lw.blks[jb].np == 0) { pn = lw.fresh("_m"); lw.blks[jb].pnames[0] = pn; lw.blks[jb].ptys[0] = jt; lw.blks[jb].np = 1; }
            lw.t_jump(jb, &a[0], 1);
        }
        else { lw.t_jump0(jb); }
    }
    free((void*)endb); free((void*)endv); endb = null; endv = null;
    if (lw.blks[jb].npred == 0) { lw.cur = NOBLK; return lw.unit(); }
    lw.cur = jb;
    if (carry && pn != null) { return lw.vref(pn, jt); }
    return lw.unit();

}

fn Vx Low.try_switch_match(Low* lw, Node* n, Vx* s, AirTyp* want)
{
    Vx nope; nope.p = null; nope.t = null;
    // Any number of arms: the table is sized to the match. It used to bail to
    // the arm chain past 32 arms, which is correct but needed the chain to be
    // correct too (it is, after arms() below). `nvals < 3` still keeps tiny
    // matches on the chain, where they are cheaper.
    if (n.child_count < 3) { return nope; }
    if (s.t == null || !(air_util::ty_is_int(s.t) || s.t.tag == ATYP_BOOL || s.t.tag == ATYP_CHAR)) { return nope; }
    usz na = n.child_count - 1;
    long* vals = (long*)malloc( (sz)((na + 1) * long::size) );
    if (vals == null) { return nope; }
    usz nvals = 0; bool has_def = false;
    for (usz ai = 0; ai < na; ai++)
    {
        Node* arm = n.children[ai + 1];
        if (arm == null || arm.child_count == 0) { return nope; }
        Node* pat = arm.children[0];
        bool guard = false;
        for (usz j = 1; j < arm.child_count; j++) { if (arm.children[j] != null && arm.children[j].kind == Nk.N_GUARD) { guard = true; } }
        if (guard) { return nope; }
        if (pat.kind == Nk.N_PAT_WILDCARD)
        {
            if (ai + 1 != na) { return nope; }   // only a trailing wildcard becomes the default
            has_def = true;
            continue;
        }
        if (pat.kind != Nk.N_PAT_LITERAL || pat.child_count == 0) { return nope; }
        Node* lit = pat.children[0];
        if (lit == null) { return nope; }
        long v;
        if (lit.kind == Nk.N_EXPR_INT) { v = (long)lit.p.ival; }
        else if (lit.kind == Nk.N_EXPR_CHAR) { v = (long)lit.p.ival; }
        else if (lit.kind == Nk.N_EXPR_BOOL) { v = (long)lit.p.ival; }
        else { return nope; }   // float/string/expr patterns stay on the chain
        if (v < -2147483648L || v > 2147483647L) { return nope; }   // a C case label is an int
        for (usz k = 0; k < nvals; k++) { if (vals[k] == v) { free((void*)vals); return nope; } }   // duplicate case label is not C
        vals[nvals] = v; nvals++;
    }
    if (nvals < 3) { return nope; }
    // density: a sparse table the C compiler would refuse to tabulate still
    // compiles, so this only records the hint — the switch is emitted either way
    long mn = vals[0]; long mx = vals[0];
    for (usz k = 1; k < nvals; k++) { if (vals[k] < mn) { mn = vals[k]; } if (vals[k] > mx) { mx = vals[k]; } }
    bool dense = (mx - mn) < 512 && ((long)nvals * 2) >= ((mx - mn) + 1);
    if ((n.flags & pfront_core::NF_DENSE_SWITCH) != 0) { dense = true; }

    // ── commit: lower the arm bodies into their own blocks ──
    usz* bodyb = (usz*)malloc( (sz)((na + 1) * usz::size) );
    usz* endb = (usz*)malloc( (sz)((na + 1) * usz::size) );
    Vx* endv = (Vx*)malloc( (sz)((na + 1) * Vx::size) );
    if (bodyb == null || endb == null || endv == null) { free((void*)vals); return nope; }
    usz nend = 0;
    char* pn = null; AirTyp* jt = null; bool carry_known = false; bool carry = false;
    usz entry = lw.cur;   // the block holding the scrutinee gets the dispatch
    usz defb = lw.blk("sw.trap");
    usz litidx = 0;
    for (usz ai = 0; ai < na; ai++)
    {
        Node* arm = n.children[ai + 1];
        if (lw.audit && arm != null) { air_audit::mark(arm); }
        Node* pat = arm.children[0];
        Node* body = null;
        for (usz j = 1; j < arm.child_count; j++)
        {
            Node* c = arm.children[j]; if (c != null && c.kind != Nk.N_GUARD) { body = c; }
        }
        bool isdef = pat.kind == Nk.N_PAT_WILDCARD;
        if (!isdef) { bodyb[litidx] = lw.blk("sw.arm"); lw.cur = bodyb[litidx]; litidx++; }
        else { lw.cur = defb; }
        usz nv0 = lw.nvars;
        Vx bv = body != null ? lw.expr(body, (carry_known && carry) ? jt : want) : lw.unit();
        if (lw.fn_errors > 0) { free((void*)bodyb); free((void*)endb); free((void*)endv); free((void*)vals); return lw.unit(); }   // failing anyway; do not re-run the chain
        if (lw.live())
        {
            endb[nend] = lw.cur; endv[nend] = bv; nend++;
            if (!carry_known) { carry_known = true; jt = bv.t; carry = lw.carries(bv.t); }
            lw.cur = NOBLK;
        }
        lw.nvars = nv0;
    }
    // no wildcard: the front end proved exhaustiveness (the chain traps here too)
    if (!has_def) { lw.cur = defb; lw.t_end(T_TRAP); }
    // install the dispatch on the block holding the scrutinee. `bodyb` is
    // indexed by literal ORDINAL (litidx), which is why it is sized to the arm
    // count rather than to the old MAXA.
    lw.cur = entry;
    lw.t_switch(s.p, vals, bodyb, nvals, defb, dense);
    free((void*)vals);
    // join plumbing, identical to the arm chain
    usz jb = lw.blk("m.join");
    if (carry_known && carry) { pn = lw.fresh("_m"); lw.blks[jb].pnames[0] = pn; lw.blks[jb].ptys[0] = jt; lw.blks[jb].np = 1; }
    for (usz i = 0; i < nend; i++)
    {
        lw.cur = endb[i];
        Vx ev = endv[i];
        if (carry)
        {
            if (ev.t != null && !air_util::ty_eq(ev.t, jt))
            {
                if (ev.p != null && ev.p.tag == APRD_INT && air_util::ty_is_int(jt)) { ev = lw.lit_int(ev.p.ival, jt); }
                else { lw.err(null, "match arms have different types", null); free((void*)bodyb); free((void*)endb); free((void*)endv); return lw.unit(); }
            }
            Vx[1] a; a[0] = ev; lw.t_jump(jb, &a[0], 1);
        }
        else { lw.t_jump0(jb); }
    }
    free((void*)bodyb); free((void*)endb); free((void*)endv);
    if (lw.blks[jb].npred == 0) { lw.cur = NOBLK; return lw.unit(); }
    lw.cur = jb;
    if (carry) { return lw.vref(pn, jt); }
    return lw.unit();
}

fn Vx Low.match_(Low* lw, Node* n, AirTyp* want)
{
    if (n.child_count < 2) { return lw.unit(); }
    AirTyp* h = lw.hint(n.children[0]);
    Vx s = lw.expr(n.children[0], h);
    if (!lw.live()) { return lw.unit(); }
    Vx[1] sv; sv[0] = s;
    Vx ssr = lw.try_str_switch(&n.children[1], n.child_count - 1, &sv[0], want);
    if (ssr.t != null || lw.fn_errors > 0) { return ssr; }
    Vx swr = lw.try_switch_match(n, &sv[0], want);
    // "not this shape" is the one Vx with a null type; everything the switch
    // path produced (a join value or unit) has a type, as does an error path
    if (swr.t != null || lw.fn_errors > 0) { return swr; }
    return lw.arms(&n.children[1], n.child_count - 1, &sv[0], 1, want, false);
}

// ── functions ──────────────────────────────────────────────────────────────

// ── defer ─────────────────────────────────────────────────────────────────
// `break` / `continue` in the subtree: these target loop blocks, and a
// statically unrolled `for` has none -- the body must keep the real loop.
fn bool Low.has_loop_ctl(Low* lw, Node* n)
{
    if (n == null) { return false; }
    if (n.kind == Nk.N_STMT_BREAK || n.kind == Nk.N_STMT_CONTINUE) { return true; }
    if (n.kind == Nk.N_EXPR_LAMBDA || n.kind == Nk.N_DECL_FN) { return false; }
    for (usz i = 0; i < n.child_count; i++) { if (lw.has_loop_ctl(n.children[i])) { return true; } }
    return false;
}
fn bool Low.has_defer(Low* lw, Node* n)
{
    if (n == null) { return false; }
    if (n.kind == Nk.N_STMT_DEFER) { return true; }
    if (n.kind == Nk.N_EXPR_LAMBDA || n.kind == Nk.N_DECL_FN) { return false; }
    for (usz i = 0; i < n.child_count; i++) { if (lw.has_defer(n.children[i])) { return true; } }
    return false;
}
// at function entry: one `registered` flag per defer statement (false until its statement executes)
fn void Low.scan_defers(Low* lw, Node* n, Node* top)
{
    if (n == null) { return; }
    if (n != top && (n.kind == Nk.N_EXPR_LAMBDA || n.kind == Nk.N_DECL_FN)) { return; }
    if (n.kind == Nk.N_STMT_DEFER)
    {
        if (lw.ndefer >= 32) { lw.unsup(n, "more than 32 defer statements in one function"); return; }
        DeferR* d = &lw.defers[lw.ndefer]; lw.ndefer++;
        d.node = n; d.nsnap = 0;
        Vx fl = lw.alloca_(lw.m.t_bool);
        lw.store(fl.p, lw.lit_bool(false));
        d.flag = fl.p;
    }
    for (usz i = 0; i < n.child_count; i++) { lw.scan_defers(n.children[i], top); }
}
fn void Low.register_defer(Low* lw, Node* n)
{
    DeferR* d = null;
    for (usz i = 0; i < lw.ndefer; i++) { if (lw.defers[i].node == n) { d = &lw.defers[i]; } }
    if (d == null) { lw.unsup(n, "defer in this position"); return; }
    if (!lw.live()) { return; }
    // SSA values the body mentions are copied now (they may not dominate the exits); memory slots are read at replay
    Cap[MAXC] caps; usz nc = 0;
    for (usz i = 0; i < n.child_count; i++) { lw.collect_caps(n.children[i], n, &caps[0], &nc); }
    d.nsnap = 0;
    for (usz i = 0; i < nc && d.nsnap < MAXC; i++)
    {
        if (caps[i].by_ref) { continue; }
        VarB* v = lw.find_var(caps[i].decl); if (v == null) { continue; }
        Vx sl = lw.alloca_(v.t);
        Vx val; val.p = v.p; val.t = v.t;
        lw.store(sl.p, val);
        d.snap[d.nsnap].decl = caps[i].decl; d.snap[d.nsnap].t = v.t; d.snap[d.nsnap].sp = sl.p; d.nsnap++;
    }
    lw.store(d.flag, lw.lit_bool(true));
}
fn void Low.replay_defers(Low* lw)
{
    if (lw.in_replay || lw.ndefer == 0 || !lw.live()) { return; }
    lw.in_replay = true;
    for (usz k = lw.ndefer; k > 0; k--)
    {
        DeferR* d = &lw.defers[k - 1];
        Vx fl = lw.load(d.flag, lw.m.t_bool);
        usz run = lw.blk("defer.run"); usz skip = lw.blk("defer.done");
        lw.t_cond(fl, run, skip);
        lw.cur = run;
        usz saved = lw.nvars;
        for (usz j = 0; j < d.nsnap; j++) { lw.bind_var(d.snap[j].decl, d.snap[j].sp, d.snap[j].t, true); }
        for (usz i = 0; i < d.node.child_count; i++) { lw.expr(d.node.children[i], null); }
        lw.nvars = saved;
        if (lw.live()) { lw.t_jump0(skip); }
        lw.cur = skip;
        if (lw.blks[skip].npred == 0) { lw.cur = NOBLK; break; }
    }
    lw.in_replay = false;
}

fn void Low.finish_ret(Low* lw, Vx v, Node* at)
{
    if (!lw.live()) { return; }
    lw.replay_defers();
    if (!lw.live()) { return; }
    if (lw.ret_ty == null) { return; }
    if (lw.ret_ty.tag == ATYP_UNIT || lw.ret_ty.tag == ATYP_BOTTOM) { lw.t_ret(lw.unit()); return; }
    Vx c = lw.coerce_arg(at, v, lw.ret_ty);
    lw.t_ret(c);
}


// ── function values and closures ──────────────────────────────────────────
// the consumer's arrow type always has a TUPLE domain (zero or more parameters)
fn AirTyp* Low.arrow(Low* lw, AirTyp** ps, usz np, AirTyp* ret)
{
    return air_ir::air_mk_typ_arrow(lw.a, air_ir::air_mk_typ_tuple(lw.a, ps, np), ret);
}
fn AirTyp* Low.clo_ty(Low* lw, AirTyp** ps, usz np, AirTyp* ret)
{
    for (usz i = 0; i < lw.nclo; i++)
    {
        CloI* c = &lw.clos[i];
        if (c.np != np || !air_util::ty_eq(c.ret, ret)) { continue; }
        bool same = true;
        for (usz j = 0; j < np; j++) { if (!air_util::ty_eq(c.ps[j], ps[j])) { same = false; } }
        if (same) { return c.ty; }
    }
    if (lw.nclo >= 128) { lw.unsup(null, "more than 128 function types"); return null; }
    if (np >= MAXA) { lw.unsup(null, "function value with more than 63 parameters"); return null; }
    char[1200] nm; usz n = (usz)snprintf(&nm[0], 1200, "Fn.");
    for (usz j = 0; j < np; j++) { n = mang(ps[j], &nm[0], n, 1200); n += (usz)snprintf(&nm[0] + n, (usz)(1200 - n), "."); }
    n += (usz)snprintf(&nm[0] + n, (usz)(1200 - n), ">"); n = mang(ret, &nm[0], n, 1200);
    if (n + 40 >= 1200) { n = 1100; snprintf(&nm[0] + n, 100, ".#%d", (int)lw.nclo); }   // a name too long to spell stays unique
    char* name = lw.dup(&nm[0]);
    AirTyp* t = lw.nominal(name);
    CloI* c = &lw.clos[lw.nclo]; lw.nclo++;
    c.ty = t; c.np = np; c.ret = ret;
    AirTyp*[MAXA1] fps; fps[0] = lw.ptr(lw.m.t_u8);
    for (usz j = 0; j < np; j++) { c.ps[j] = ps[j]; fps[j + 1] = ps[j]; }
    c.fnty = lw.arrow(&fps[0], np + 1, ret);
    AirDecl* d = air_ir::air_mk_decl(lw.a, ADECL_DATA, name);
    AirCtorDecl* cd = air_ir::air_mk_ctor_decl(lw.a, name);
    cd.result_ty = t; d.add_ctor(cd);
    cd.add_field(air_ir::air_mk_field(lw.a, lw.dup("fn"), c.fnty, AMULT_UNR));
    cd.add_field(air_ir::air_mk_field(lw.a, lw.dup("env"), lw.ptr(lw.m.t_u8), AMULT_UNR));
    lw.m.add_decl(d);
    return t;
}
fn CloI* Low.clo_of(Low* lw, AirTyp* t)
{
    if (t == null || t.tag != ATYP_NOMINAL) { return null; }
    for (usz i = 0; i < lw.nclo; i++) { if (seq(lw.clos[i].ty.name, t.name)) { return &lw.clos[i]; } }
    return null;
}
fn Vx Low.mk_clo(Low* lw, AirTyp* cty, AirPrd* fnp, AirPrd* envp)
{
    AirPrd* p = air_ir::air_new_AirPrd(lw.a); p.tag = APRD_RECORD;
    AirFieldInit* f0 = air_ir::air_new_AirFieldInit(lw.a); f0.name = lw.dup("fn"); f0.value = fnp;
    AirFieldInit* f1 = air_ir::air_new_AirFieldInit(lw.a); f1.name = lw.dup("env"); f1.value = envp;
    p.push_rec(f0); p.push_rec(f1);
    return lw.let_(p, cty, "_clo");
}
fn Vx Low.null_env(Low* lw)
{
    AirTyp* t = lw.ptr(lw.m.t_u8);
    AirPrd* p = air_ir::air_mk_prd_null(lw.a); p.ty = t; Vx r; r.p = p; r.t = t; return r;
}
// a top-level function used as a value: wrap it in an adapter that ignores the environment
fn FnInfo* Low.adapter_for(Low* lw, FnInfo* tg)
{
    for (usz i = 0; i < lw.nfn; i++) { if (lw.fns[i].is_adapt && lw.fns[i].adapt == tg) { return &lw.fns[i]; } }
    if (lw.nfn >= MAXFN) { lw.unsup(null, "more than 4096 functions"); return null; }
    FnInfo* f = &lw.fns[lw.nfn]; lw.nfn++;
    char[200] b; snprintf(&b[0], 200, "%s.clo", tg.name);
    f.name = lw.dup(&b[0]); f.is_adapt = true; f.adapt = tg; f.decl = null;
    f.np = tg.np + 1; f.pty[0] = lw.ptr(lw.m.t_u8);
    for (usz i = 0; i < tg.np; i++) { f.pty[i + 1] = tg.pty[i]; }
    f.ret = tg.ret; f.fnty = lw.arrow(&f.pty[0], f.np, f.ret);
    lw.queue(f);
    return f;
}
// function value of the right closure type from `a` (a plain function name, or already a closure)
fn Vx Low.to_clo(Low* lw, Vx a, AirTyp* want, Node* at)
{
    CloI* ci = lw.clo_of(want);
    if (ci == null || a.t == null || a.t.tag != ATYP_ARROW || a.p == null || a.p.tag != APRD_VAR) { return a; }
    FnInfo* tg = null;
    for (usz i = 0; i < lw.nfn; i++) { if (!lw.fns[i].is_adapt && !lw.fns[i].is_lam && seq(lw.fns[i].name, a.p.name)) { tg = &lw.fns[i]; } }
    if (tg == null) { return a; }
    bool ok = tg.np == ci.np && air_util::ty_eq(tg.ret, ci.ret);
    for (usz j = 0; ok && j < ci.np; j++) { if (!air_util::ty_eq(tg.pty[j], ci.ps[j])) { ok = false; } }
    if (!ok) { lw.err(at, "function does not have the expected function type", tg.name); return a; }
    if (tg.ext) { Vx ec = lw.coerce(a, lw.ptr(lw.m.t_u8)); return lw.raw_clo(ec, want); }   // an extern is a bare code pointer: wrap it
    lw.queue(tg);
    FnInfo* ad = lw.adapter_for(tg); if (ad == null) { return a; }
    return lw.mk_clo(want, air_ir::air_mk_var(lw.a, ad.name), lw.null_env().p);
}
// ── lambda capture analysis ──
fn bool Low.decl_inside(Low* lw, Node* d, Node* top)
{
    Node* c = d;
    while (c != null) { if (c == top) { return true; } c = c.parent; }
    return false;
}
fn void Low.collect_caps(Low* lw, Node* n, Node* lam, Cap* caps, usz* nc)
{
    if (n == null) { return; }
    if (n.kind == Nk.N_EXPR_IDENT && n.resolved != null && !lw.decl_inside(n.resolved, lam))
    {
        VarB* v = lw.find_var(n.resolved);
        if (v != null)
        {
            bool have = false;
            for (usz i = 0; i < *nc; i++) { if (caps[i].decl == n.resolved) { have = true; } }
            if (!have && *nc >= MAXC) { lw.err(n, "more than 64 captured variables in one closure / defer", null); }
            if (!have && *nc < MAXC) { caps[*nc].decl = n.resolved; caps[*nc].t = v.t; caps[*nc].by_ref = v.slot; *nc = *nc + 1; }
        }
    }
    for (usz i = 0; i < n.child_count; i++) { lw.collect_caps(n.children[i], lam, caps, nc); }
}
// a type for an expression whose only type information is its literals (an untyped literal is i64 / f64)
fn AirTyp* Low.hint_or_lit(Low* lw, Node* n)
{
    if (n == null) { return null; }
    AirTyp* h = lw.hint(n); if (h != null) { return h; }
    switch (n.kind)
    {
        case Nk.N_EXPR_INT: return lw.m.t_i64;
        case Nk.N_EXPR_FLOAT: return lw.m.t_f64;
        case Nk.N_EXPR_BOOL: return lw.m.t_bool;
        case Nk.N_EXPR_BINARY:
        {
            Tk op = (Tk)n.p.op;
            if (op == Tk.TOKEN_EQEQ || op == Tk.TOKEN_NEQ || op == Tk.TOKEN_LT || op == Tk.TOKEN_GT || op == Tk.TOKEN_LTEQ || op == Tk.TOKEN_GTEQ) { return lw.m.t_bool; }
            return n.child_count > 0 ? lw.hint_or_lit(n.children[0]) : null;
        }
        default:
            if (n.child_count == 1 && n.kind == Nk.N_EXPR_SPLICE) { return lw.hint_or_lit(n.children[0]); }
            return null;
    }
}
fn bool Low.lam_sig(Low* lw, Node* n, AirTyp* want, AirTyp** ps, usz* np, AirTyp** ret)
{
    CloI* wc = lw.clo_of(want);
    *np = 0;
    if (n.kind == Nk.N_EXPR_QUOTE)   // `quote e` is the delayed computation `fn () -> T { e }`
    {
        *ret = (wc != null && wc.np == 0) ? wc.ret : (n.child_count > 0 ? lw.hint_or_lit(n.children[0]) : null);
        if (*ret == null) { lw.err(n, "cannot determine the type of the quoted code", null); return false; }
        return true;
    }
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* c = n.children[i]; if (c == null || c.kind != Nk.N_DECL_PARAM) { continue; }
        Node* pat = c.child_count > 0 ? c.children[0] : null;
        Node* tn = c.type_ann != null ? c.type_ann : (pat != null ? pat.type_ann : null);
        AirTyp* pt = tn != null ? lw.ty(tn) : ((wc != null && *np < wc.np) ? wc.ps[*np] : null);
        if (pt == null) { lw.err(c, "lambda parameter needs a type", null); return false; }
        if (*np >= MAXA - 1) { lw.unsup(n, "lambda with more than 63 parameters"); return false; }
        ps[*np] = pt; *np = *np + 1;
    }
    *ret = n.type_ann != null ? lw.ty(n.type_ann) : (wc != null ? wc.ret : null);
    if (*ret == null) { lw.err(n, "lambda needs a result type", null); return false; }
    return true;
}
// A closure whose environment may outlive the creating call needs a heap environment. Only a lambda written directly as a
// call argument (or the callee) keeps its environment on the stack (it is the same discipline Rust enforces with lifetimes
// and the callee is trusted not to keep it); every other position -- let, return, field, assignment -- heap-allocates.
fn bool Low.lam_escapes(Low* lw, Node* n)
{
    // theory_defun's verdict first: NF_NOESCAPE is a whole-function escape
    // analysis (captures, calls it flows into, stores it reaches), not a
    // shape guess. A lambda it proved local keeps its environment on the
    // creating frame -- no heap box, no ownership move of captured `mut`
    // variables -- which is the zero-cost part of zero-cost closures. When
    // the analysis has not marked the node (level below its threshold) the
    // old parent heuristic still answers, so the consumer can only ever be
    // as strong as the proof it was given.
    if ((n.flags & pfront_core::NF_NOESCAPE) != 0)
    {
        if (lw.nlam > 0) { pfront_core::g_st_noescape = pfront_core::g_st_noescape + 1; }
        return false;
    }
    Node* p = n.parent;
    if (p != null && p.kind == Nk.N_EXPR_CALL) { return false; }
    return true;
}
// malloc(sizeof T) as a ptr(T)
fn Vx Low.heap_box(Low* lw, AirTyp* t)
{
    Vx esz = lw.coerce(lw.sizeof_(t), lw.m.t_i64);
    Ins* ins = lw.push(I_CALL); if (ins == null) { return lw.unit(); }
    ins.name = lw.fresh("_m"); ins.a = air_ir::air_mk_var(lw.a, "malloc"); ins.nargs = 1; ins.args[0] = esz.p;
    Vx raw = lw.vref(ins.name, lw.ptr(lw.m.t_u8));
    return lw.coerce(raw, lw.ptr(t));
}
fn Vx Low.lambda(Low* lw, Node* n, AirTyp* want)
{
    AirTyp*[MAXA] ps; usz np = 0; AirTyp* ret = null;
    if (!lw.lam_sig(n, want, &ps[0], &np, &ret)) { return lw.unit(); }
    AirTyp* cty = lw.clo_ty(&ps[0], np, ret); if (cty == null) { return lw.unit(); }
    if (lw.nfn >= MAXFN) { lw.unsup(n, "more than 4096 functions"); return lw.unit(); }
    FnInfo* f = &lw.fns[lw.nfn]; lw.nfn++;
    lw.nlam++;
    char[200] b; snprintf(&b[0], 200, "%s.lam%d", lw.cur_fn, (int)lw.nlam);
    f.name = lw.dup(&b[0]); f.is_lam = true; f.decl = n;
    lw.collect_caps(n, n, &f.caps[0], &f.ncaps);
    f.np = np + 1; f.pty[0] = lw.ptr(lw.m.t_u8);
    for (usz i = 0; i < np; i++) { f.pty[i + 1] = ps[i]; }
    f.ret = ret; f.fnty = lw.arrow(&f.pty[0], f.np, f.ret);
    Vx env = lw.null_env();
    if (f.ncaps > 0)
    {
        char[200] en; snprintf(&en[0], 200, "Env.%s", f.name);
        char* ename = lw.dup(&en[0]);
        f.envty = lw.nominal(ename);
        AirDecl* d = air_ir::air_mk_decl(lw.a, ADECL_DATA, ename);
        AirCtorDecl* cd = air_ir::air_mk_ctor_decl(lw.a, ename);
        cd.result_ty = f.envty; d.add_ctor(cd);
        for (usz i = 0; i < f.ncaps; i++)
        {
            char[40] fnm; snprintf(&fnm[0], 40, "c%d", (int)i);
            AirTyp* ft = f.caps[i].by_ref ? lw.ptr(f.caps[i].t) : f.caps[i].t;
            cd.add_field(air_ir::air_mk_field(lw.a, lw.dup(&fnm[0]), ft, AMULT_UNR));
        }
        lw.m.add_decl(d);
        bool heap = lw.lam_escapes(n);
        Vx slot = heap ? lw.heap_box(f.envty) : lw.alloca_(f.envty);
        for (usz i = 0; i < f.ncaps; i++)
        {
            VarB* v = lw.find_var(f.caps[i].decl);
            Vx[2] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int((long)i, lw.m.t_i32);
            AirTyp* ft = f.caps[i].by_ref ? lw.ptr(f.caps[i].t) : f.caps[i].t;
            Vx g = lw.gep(slot.p, f.envty, &ix[0], 2, ft);
            Vx val; val.p = v.p; val.t = v.t;
            if (f.caps[i].by_ref)
            {
                if (heap)
                {
                    // an escaping closure owns a heap copy of a captured `mut` variable (the stack slot would dangle):
                    // writes by the closure persist in the box, the creator's variable is no longer shared (move semantics)
                    Vx box = lw.heap_box(v.t);
                    Vx cur = lw.load(v.p, v.t);
                    lw.store(box.p, cur);
                    val.p = box.p; val.t = lw.ptr(v.t);
                }
                else { val.t = lw.ptr(v.t); }   // the slot's address: later writes are visible both ways
            }
            lw.store(g.p, val);
        }
        env = lw.coerce(slot, lw.ptr(lw.m.t_u8));
    }
    lw.queue(f);
    return lw.mk_clo(cty, air_ir::air_mk_var(lw.a, f.name), env.p);
}
fn Vx Low.call_clo(Low* lw, Node* n, Vx c, CloI* ci) { return lw.call_clo_a(n, 1, c, ci); }
// `c(args)` where the closure value is `c`: the arguments are children[from..].
// `from` is 1 for a call node (`f(a)`), and 1 for a method node too
// (`v.f(a)`: children[0] is the receiver, children[1..] the arguments).
fn Vx Low.call_clo_a(Low* lw, Node* n, usz from, Vx c, CloI* ci)
{
    usz na = n.child_count > from ? n.child_count - from : 0;
    if (na == 1 && ci.np == 0) { na = 0; }
    if (na != ci.np) { lw.err(n, "wrong number of arguments for a function value", null); return lw.unit(); }
    Vx[MAXA] av;
    for (usz i = 0; i < na; i++) { av[i] = lw.expr(n.children[from + i], ci.ps[i]); av[i] = lw.coerce_arg(n.children[from + i], av[i], ci.ps[i]); }
    if (!lw.live()) { return lw.unit(); }
    Vx fp = lw.field_of(c, "fn", 0, ci.fnty); Vx ep = lw.field_of(c, "env", 1, lw.ptr(lw.m.t_u8));
    Ins* ins = lw.push(I_CALL); if (ins == null) { return lw.unit(); }
    ins.name = lw.fresh("_r"); ins.a = fp.p; ins.nargs = na + 1; ins.args[0] = ep.p;
    for (usz i = 0; i < na; i++) { ins.args[i + 1] = av[i].p; }
    Vx r = lw.vref(ins.name, ci.ret);
    if (ci.ret.tag == ATYP_BOTTOM) { lw.t_end(T_UNREACH); } else { lw.check_unw(); }
    return r;
}
fn void Low.lower_lambda(Low* lw, FnInfo* f)
{
    Node* n = f.decl;
    lw.cur_fn = f.name; lw.fn_errors = 0; lw.cur_node = n;
    lw.nb = 0; lw.nvars = 0; lw.ntmps = 0; lw.nloops = 0; lw.nhx = 0; lw.arm.on = false; lw.nnames = 0; lw.tmpn = 0; lw.nlexh = 0; lw.unchecked = 0;
    lw.ret_ty = f.ret; lw.ndefer = 0; lw.in_replay = false;
    usz entry = lw.blk("entry"); lw.cur = entry;
    lw.scan_defers(n, n);
    AirBinder*[MAXA] pb; Vx[MAXA] pv;
    for (usz i = 0; i < f.np; i++)
    {
        char* pnm = lw.fresh("a");
        pb[i] = air_ir::air_mk_binder(lw.a, pnm, f.pty[i], AMULT_UNR);
        pv[i] = lw.vref(pnm, f.pty[i]);
    }
    if (f.ncaps > 0)
    {
        Vx ep = lw.coerce(pv[0], lw.ptr(f.envty));
        for (usz i = 0; i < f.ncaps; i++)
        {
            Vx[2] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int((long)i, lw.m.t_i32);
            AirTyp* ft = f.caps[i].by_ref ? lw.ptr(f.caps[i].t) : f.caps[i].t;
            Vx g = lw.gep(ep.p, f.envty, &ix[0], 2, ft);
            Vx val = lw.load(g.p, ft);
            lw.bind_var(f.caps[i].decl, val.p, f.caps[i].t, f.caps[i].by_ref);
        }
    }
    usz pi = 1; Node* body = null;
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* c = n.children[i]; if (c == null) { continue; }
        if (c.kind == Nk.N_DECL_PARAM)
        {
            Node* pat = c.child_count > 0 ? c.children[0] : null;
            if (pat != null && pi < f.np) { lw.pat(pat, pv[pi], NOBLK); }
            pi++;
        }
        else if (c.kind == Nk.N_BLOCK || pfront_core::is_expr(c.kind)) { body = c; }
    }
    Vx rv = lw.unit();
    if (body == null) { lw.unsup(n, "lambda without a body"); }
    else { rv = lw.expr(body, f.ret); lw.finish_ret(rv, n); }
    if (lw.live() && lw.fn_errors == 0) { lw.t_end(T_TRAP); }
    if (lw.fn_errors > 0) { lw.fail_fn++; return; }
    AirDecl* ad = air_ir::air_mk_decl(lw.a, ADECL_DEF, f.name);
    ad.is_pub = false;   // generated (lambda, adapter, handler arm): only referenced from inside the module
    for (usz i = 0; i < f.np; i++) { ad.add_param(pb[i]); }
    ad.ret_ty = f.ret; ad.def_body = lw.assemble();
    lw.m.add_decl(ad); lw.fns_ok++;
}
// a raw code pointer as a function value: {fn = indirect adapter, env = the pointer}; the adapter calls its env with the arguments
fn FnInfo* Low.ind_for(Low* lw, CloI* ci)
{
    char[240] b; snprintf(&b[0], 240, "ind.%s", ci.ty.name);
    for (usz i = 0; i < lw.nfn; i++) { if (lw.fns[i].is_ind && seq(lw.fns[i].name, &b[0])) { return &lw.fns[i]; } }
    if (lw.nfn >= MAXFN) { lw.unsup(null, "more than 4096 functions"); return null; }
    FnInfo* f = &lw.fns[lw.nfn]; lw.nfn++;
    f.name = lw.dup(&b[0]); f.is_ind = true; f.decl = null;
    f.np = ci.np + 1; f.pty[0] = lw.ptr(lw.m.t_u8);
    for (usz i = 0; i < ci.np; i++) { f.pty[i + 1] = ci.ps[i]; }
    f.ret = ci.ret; f.fnty = lw.arrow(&f.pty[0], f.np, f.ret);
    lw.queue(f);
    return f;
}
fn Vx Low.raw_clo(Low* lw, Vx code, AirTyp* want)
{
    CloI* ci = lw.clo_of(want); if (ci == null) { return code; }
    FnInfo* ind = lw.ind_for(ci); if (ind == null) { return code; }
    Vx env = code;
    AirTyp* pu8 = lw.ptr(lw.m.t_u8);
    if (!air_util::ty_eq(code.t, pu8)) { env = lw.coerce(code, pu8); }
    return lw.mk_clo(want, air_ir::air_mk_var(lw.a, ind.name), env.p);
}
fn void Low.lower_ind(Low* lw, FnInfo* f)
{
    lw.cur_fn = f.name; lw.fn_errors = 0; lw.cur_node = null;
    lw.nb = 0; lw.nvars = 0; lw.ntmps = 0; lw.nloops = 0; lw.nhx = 0; lw.arm.on = false; lw.nnames = 0; lw.tmpn = 0; lw.nlexh = 0;
    lw.ret_ty = f.ret; lw.ndefer = 0; lw.in_replay = false;
    usz entry = lw.blk("entry"); lw.cur = entry;
    AirBinder*[MAXA] pb; Vx[MAXA] pv;
    for (usz i = 0; i < f.np; i++)
    {
        char* pnm = lw.fresh("a");
        pb[i] = air_ir::air_mk_binder(lw.a, pnm, f.pty[i], AMULT_UNR);
        pv[i] = lw.vref(pnm, f.pty[i]);
    }
    AirTyp* raw = lw.arrow(&f.pty[1], f.np - 1, f.ret);
    Vx fp = lw.coerce(pv[0], raw);
    Ins* ins = lw.push(I_CALL);
    ins.name = lw.fresh("_r"); ins.a = fp.p; ins.nargs = f.np - 1;
    for (usz i = 1; i < f.np; i++) { ins.args[i - 1] = pv[i].p; }
    Vx r = lw.vref(ins.name, f.ret);
    if (f.ret.tag == ATYP_BOTTOM) { lw.t_end(T_UNREACH); } else { lw.finish_ret(r, null); }
    AirDecl* ad = air_ir::air_mk_decl(lw.a, ADECL_DEF, f.name);
    ad.is_pub = false;   // generated (lambda, adapter, handler arm): only referenced from inside the module
    for (usz i = 0; i < f.np; i++) { ad.add_param(pb[i]); }
    ad.ret_ty = f.ret; ad.def_body = lw.assemble();
    lw.m.add_decl(ad); lw.fns_ok++;
}
fn void Low.lower_adapter(Low* lw, FnInfo* f)
{
    lw.cur_fn = f.name; lw.fn_errors = 0; lw.cur_node = null;
    lw.nb = 0; lw.nvars = 0; lw.ntmps = 0; lw.nloops = 0; lw.nhx = 0; lw.arm.on = false; lw.nnames = 0; lw.tmpn = 0; lw.nlexh = 0;
    lw.ret_ty = f.ret; lw.ndefer = 0; lw.in_replay = false;
    usz entry = lw.blk("entry"); lw.cur = entry;
    AirBinder*[MAXA] pb; Vx[MAXA] pv;
    for (usz i = 0; i < f.np; i++)
    {
        char* pnm = lw.fresh("a");
        pb[i] = air_ir::air_mk_binder(lw.a, pnm, f.pty[i], AMULT_UNR);
        pv[i] = lw.vref(pnm, f.pty[i]);
    }
    Ins* ins = lw.push(I_CALL);
    ins.name = lw.fresh("_r"); ins.a = air_ir::air_mk_var(lw.a, f.adapt.name); ins.nargs = f.np - 1;
    for (usz i = 1; i < f.np; i++) { ins.args[i - 1] = pv[i].p; }
    Vx r = lw.vref(ins.name, f.ret);
    if (f.ret.tag == ATYP_BOTTOM) { lw.t_end(T_UNREACH); } else { lw.finish_ret(r, null); }
    AirDecl* ad = air_ir::air_mk_decl(lw.a, ADECL_DEF, f.name);
    ad.is_pub = false;   // generated (lambda, adapter, handler arm): only referenced from inside the module
    for (usz i = 0; i < f.np; i++) { ad.add_param(pb[i]); }
    ad.ret_ty = f.ret; ad.def_body = lw.assemble();
    lw.m.add_decl(ad); lw.fns_ok++;
}


// ══ effects and handlers ═══════════════════════════════════════════════════
fn Node* Low.effect_named(Low* lw, char* nm)
{
    for (usz r = 0; r < lw.nroots; r++)
    {
        Node* root = lw.roots[r]; if (root == null) { continue; }
        for (usz i = 0; i < root.child_count; i++)
        {
            Node* c = root.children[i];
            if (c != null && c.kind == Nk.N_DECL_EFFECT && seq(lw.dname(c), nm)) { return c; }
        }
    }
    return null;
}
fn Node* Low.effect_op(Low* lw, Node* eff, char* nm)
{
    if (eff == null) { return null; }
    for (usz i = 0; i < eff.child_count; i++)
    {
        Node* c = eff.children[i];
        if (c != null && c.kind == Nk.N_DECL_EFFECT_OP && seq(lw.dname(c), nm)) { return c; }
    }
    return null;
}
// `E.op` from a module path (perform) -> effect and operation declarations
fn bool Low.eff_path(Low* lw, Node* path, Node** eff, Node** op)
{
    if (path == null || path.child_count < 2) { return false; }
    *eff = lw.effect_named(lw.dname(path.children[0]));
    *op = lw.effect_op(*eff, lw.dname(path.children[path.child_count - 1]));
    return *op != null;
}
fn bool Low.op_sig(Low* lw, Node* op, AirTyp** ps, usz* np, AirTyp** ret)
{
    *np = 0; *ret = lw.m.t_unit;
    for (usz i = 0; i < op.child_count; i++)
    {
        Node* c = op.children[i]; if (c == null) { continue; }
        if (c.kind == Nk.N_TY_CONSTRAINT)
        {
            if (c.child_count > 0) { *ret = lw.ty(c.children[0]); if (*ret == null) { return false; } }
            continue;
        }
        if (c.kind == Nk.N_TY_UNIT && *np == 0) { continue; }
        if (c.kind == Nk.N_TY_TUPLE && *np == 0)   // `(A, B) -> R`: several parameters
        {
            for (usz k = 0; k < c.child_count; k++)
            {
                AirTyp* tk = lw.ty(c.children[k]); if (tk == null) { return false; }
                if (*np >= MAXA - 1) { lw.unsup(op, "effect operation with more than 63 parameters"); return false; }
                ps[*np] = tk; *np = *np + 1;
            }
            continue;
        }
        if (!pfront_core::is_type(c.kind)) { continue; }
        AirTyp* t = lw.ty(c); if (t == null) { return false; }
        if (*np >= MAXA - 1) { lw.unsup(op, "effect operation with more than 63 parameters"); return false; }
        ps[*np] = t; *np = *np + 1;
    }
    return true;
}
fn AirTyp* Low.hop_ty(Low* lw, AirTyp* cty)
{
    CloI* ci = lw.clo_of(cty); if (ci == null) { return null; }
    char[300] b; snprintf(&b[0], 300, "Hop.%s", cty.name);
    for (usz i = 0; i < lw.nhop; i++) { if (seq(lw.hopn[i], &b[0])) { return lw.hopt[i]; } }
    if (lw.nhop >= 256) { lw.unsup(null, "more than 256 handler cell types"); return null; }
    char* nm = lw.dup(&b[0]); AirTyp* t = lw.nominal(nm);
    lw.hopn[lw.nhop] = nm; lw.hopt[lw.nhop] = t; lw.nhop++;
    AirDecl* d = air_ir::air_mk_decl(lw.a, ADECL_DATA, nm);
    AirCtorDecl* c = air_ir::air_mk_ctor_decl(lw.a, nm); c.result_ty = t; d.add_ctor(c);
    c.add_field(air_ir::air_mk_field(lw.a, lw.dup("fn"), ci.fnty, AMULT_UNR));
    c.add_field(air_ir::air_mk_field(lw.a, lw.dup("env"), lw.ptr(lw.m.t_u8), AMULT_UNR));
    c.add_field(air_ir::air_mk_field(lw.a, lw.dup("on"), lw.m.t_i64, AMULT_UNR));
    lw.m.add_decl(d);
    return t;
}
// the global cell of one operation: { fn, env, on }; zero = no handler installed
fn char* Low.hop_global(Low* lw, char* en, char* on, AirTyp* hty)
{
    char[200] b; snprintf(&b[0], 200, "hop.%s.%s", en, on);
    char* nm = lw.dup(&b[0]);
    for (usz i = 0; i < lw.ngl; i++) { if (seq(lw.gls[i].name, nm)) { return nm; } }
    if (lw.ngl >= MAXGL) { lw.unsup(null, "more than 1024 globals"); return nm; }
    GlInfo* g = &lw.gls[lw.ngl]; g.decl = null; g.name = nm; g.ty = hty; lw.ngl++;
    AirDecl* ad = air_ir::air_mk_decl(lw.a, ADECL_GLOBAL, nm); ad.ret_ty = hty; ad.g_mut = true;
    lw.m.add_decl(ad);
    return nm;
}
fn char* Low.unw_global(Low* lw)
{
    if (!lw.unw_made)
    {
        lw.unw_made = true;
        AirDecl* ad = air_ir::air_mk_decl(lw.a, ADECL_GLOBAL, "__unw"); ad.ret_ty = lw.m.t_i64; ad.g_mut = true;
        ad.g_init = air_ir::air_mk_int(lw.a, 0); ad.g_init.ty = lw.m.t_i64;
        lw.m.add_decl(ad);
        GlInfo* g = &lw.gls[lw.ngl]; g.decl = null; g.name = "__unw"; g.ty = lw.m.t_i64; lw.ngl++;
    }
    return "__unw";
}
fn Vx Low.gptr(Low* lw, char* g, AirTyp* t)
{
    Vx r; r.p = air_ir::air_mk_var(lw.a, g); r.t = lw.ptr(t); return r;
}
// an arbitrary value of the type (the dummy returned while unwinding / after an abort)
fn Vx Low.zero_of(Low* lw, AirTyp* t)
{
    if (t == null || !lw.carries(t)) { return lw.unit(); }
    Vx s = lw.alloca_(t); return lw.load(s.p, t);
}
// after anything that may abort: if the unwinding flag is raised, leave this region
fn void Low.check_unw(Low* lw)
{
    if (!lw.eff_on || !lw.live()) { return; }
    Vx up = lw.gptr(lw.unw_global(), lw.m.t_i64);
    Vx u = lw.load(up.p, lw.m.t_i64);
    Vx raised = lw.binop(ABIN_NEQ, u, lw.lit_int(0, lw.m.t_i64));
    usz uw = lw.blk("unwind"); usz ok = lw.blk("cont");
    lw.t_cond(raised, uw, ok);
    lw.cur = uw;
    if (lw.nhx > 0)
    {
        AirTyp* ht = lw.hxt[lw.nhx - 1];
        if (lw.carries(ht)) { Vx[1] a; a[0] = lw.zero_of(ht); lw.t_jump(lw.hx[lw.nhx - 1], &a[0], 1); }
        else { lw.t_jump0(lw.hx[lw.nhx - 1]); }
    }
    else { lw.finish_ret(lw.zero_of(lw.ret_ty), null); }
    lw.cur = ok;
}
fn Vx Low.mk_hop(Low* lw, AirTyp* hty, AirPrd* fnp, AirPrd* envp, long on)
{
    AirPrd* p = air_ir::air_new_AirPrd(lw.a); p.tag = APRD_RECORD;
    AirFieldInit* f0 = air_ir::air_new_AirFieldInit(lw.a); f0.name = lw.dup("fn"); f0.value = fnp;
    AirFieldInit* f1 = air_ir::air_new_AirFieldInit(lw.a); f1.name = lw.dup("env"); f1.value = envp;
    AirFieldInit* f2 = air_ir::air_new_AirFieldInit(lw.a); f2.name = lw.dup("on"); f2.value = lw.lit_int(on, lw.m.t_i64).p;
    p.push_rec(f0); p.push_rec(f1); p.push_rec(f2);
    return lw.let_(p, hty, "_hop");
}
fn Vx Low.perform_op(Low* lw, Node* eff, Node* op, Node** args, usz na, Node* at)
{
    AirTyp*[MAXA] ps; usz np = 0; AirTyp* ret = null;
    if (!lw.op_sig(op, &ps[0], &np, &ret)) { return lw.unit(); }
    if (na == 1 && np == 0) { na = 0; }
    if (na != np) { lw.err(at, "wrong number of arguments for the effect operation", lw.dname(op)); return lw.unit(); }
    AirTyp* cty = lw.clo_ty(&ps[0], np, ret); if (cty == null) { return lw.unit(); }
    CloI* ci = lw.clo_of(cty); AirTyp* hty = lw.hop_ty(cty); if (hty == null) { return lw.unit(); }
    Vx[MAXA] av;
    for (usz i = 0; i < na; i++) { av[i] = lw.expr(args[i], ps[i]); av[i] = lw.coerce_arg(args[i], av[i], ps[i]); }
    if (!lw.live()) { return lw.unit(); }
    // §11.7 handler stacks, lexical half: the innermost enclosing cells-mode
    // handle whose body is being lowered in THIS function covers the op --
    // call its arm directly. The entry exists exactly while the handler is
    // installed (pushed after the cells are written, popped before they are
    // restored), so no on-flag check is needed; abort arms still raise __unw,
    // which check_unw() dispatches to the handler exit.
    if (lw.nlexh > 0)
    {
        for (usz e = lw.nlexh; e > 0; e--)
        {
            LexH* le = &lw.lexh[e - 1];
            for (usz j = 0; j < le.nops; j++)
            {
                if (le.ops[j] != op) { continue; }
                Ins* ins = lw.push(I_CALL); if (ins == null) { return lw.unit(); }
                ins.name = lw.fresh("_r"); ins.a = air_ir::air_mk_var(lw.a, le.fnm[j]); ins.nargs = na + 1;
                ins.args[0] = le.env[j].p;
                for (usz i = 0; i < na; i++) { ins.args[i + 1] = av[i].p; }
                lw.n_hnd_direct = lw.n_hnd_direct + 1;
                Vx r = lw.vref(ins.name, ret);
                lw.check_unw();
                return r;
            }
        }
    }
    lw.n_hnd_cell = lw.n_hnd_cell + 1;
    char* g = lw.hop_global(lw.dname(eff), lw.dname(op), hty);
    Vx gp = lw.gptr(g, hty);
    Vx h = lw.load(gp.p, hty);
    Vx on = lw.field_of(h, "on", 2, lw.m.t_i64);
    Vx has = lw.binop(ABIN_NEQ, on, lw.lit_int(0, lw.m.t_i64));
    usz go = lw.blk("perform"); usz bad = lw.blk("unhandled");
    lw.t_cond(has, go, bad);
    lw.cur = bad; lw.t_end(T_TRAP);   // an operation performed with no handler installed
    lw.cur = go;
    Vx fp = lw.field_of(h, "fn", 0, ci.fnty); Vx ep = lw.field_of(h, "env", 1, lw.ptr(lw.m.t_u8));
    Ins* ins = lw.push(I_CALL); if (ins == null) { return lw.unit(); }
    ins.name = lw.fresh("_r"); ins.a = fp.p; ins.nargs = na + 1; ins.args[0] = ep.p;
    for (usz i = 0; i < na; i++) { ins.args[i + 1] = av[i].p; }
    Vx r = lw.vref(ins.name, ret);
    lw.check_unw();
    return r;
}
// ── resume ──
fn Vx Low.resume_do(Low* lw, Node* arg, Node* at)
{
    if (!lw.arm.on)
    {
        // outside a handler arm `resume(x)` is an ordinary call when the program defines a function of that name
        // (stdlib/pride/effects.pie wraps the runtime's __pride_resume as `resume`)
        Node* rf = arg == null ? null : lw.fn_by_name("resume");
        FnInfo* f = rf == null ? null : lw.fn_for(rf);
        if (f != null && f.np == 1)
        {
            lw.queue(f);
            Vx a = lw.expr(arg, f.pty[0]); a = lw.coerce_arg(arg, a, f.pty[0]);
            if (!lw.live()) { return lw.unit(); }
            Ins* ci = lw.push(I_CALL); if (ci == null) { return lw.unit(); }
            ci.name = lw.fresh("_r"); ci.a = air_ir::air_mk_var(lw.a, f.name); ci.nargs = 1; ci.args[0] = a.p;
            Vx r = lw.vref(ci.name, f.ret);
            if (!f.ext) { lw.check_unw(); }
            return r;
        }
        lw.err(at, "resume outside a handler arm", null); return lw.unit();
    }
    if (lw.arm.fib)   // non-tail resumption: store the answer, run the continuation (the driver), its result is the value of the resume
    {
        HndI* h = &lw.hnds[lw.arm.hix]; usz j = lw.arm.j; AirTyp* i64t = lw.m.t_i64;
        Vx v = lw.unit(); bool hv = false;
        if (arg != null)
        {
            v = lw.expr(arg, lw.arm.opret);
            if (lw.carries(lw.arm.opret)) { v = lw.coerce_arg(arg, v, lw.arm.opret); hv = true; }
        }
        if (!lw.live()) { return lw.unit(); }
        Vx frame; frame.p = lw.arm.frame; frame.t = lw.ptr(h.frame);
        Vx gp = lw.hfield(frame, h, h.f_gen, i64t); Vx g0 = lw.load(gp.p, i64t); Vx kg = lw.load(lw.arm.kgen, i64t);
        Vx fresh = lw.binop(ABIN_EQ, g0, kg);
        usz go = lw.blk("resume"); usz rp0 = lw.blk("reshot"); usz rj = lw.blk("rjoin");
        lw.t_cond(fresh, go, rp0);
        // Both resumption forms run the driver again and their value is the
        // value of `resume`; the join block carries whichever ran to the arm's
        // continuation. The two arms are lowered FULLY before either is closed
        // and the join's parameter is set -- the exact discipline of if_ -- so
        // the C emitter never sees a half-wired merge.
        //
        // §11.7 multi-shot resumption: a LATER resume of the same captured
        // continuation re-runs the handled computation from its beginning with
        // the new answer planted at the captured perform site (frame.rp /
        // frame.rsite; the yielder consumes it there and no dispatch happens).
        // The replay is honest work: the continuation's machine state lived on
        // a fiber stack that a completed run has consumed, so the only way to
        // answer again is to reach the same site again. Scope: the captured
        // site must be the FIRST site the run executed -- a continuation
        // captured behind earlier answered requests has moved on and stays
        // one-shot (trap), because replaying past other arms' answers would
        // silently change what those requests meant.
        // arm A: the replay path (rp0)
        lw.cur = rp0;
        AirTyp* pu9 = lw.ptr(lw.m.t_u8);
        Vx kg9 = lw.load(lw.arm.ksite, i64t);
        Vx first = lw.binop(ABIN_EQ, kg9, lw.lit_int(1, i64t));
        usz rgo = lw.blk("respawn"); usz bad = lw.blk("resumed_stale");
        lw.t_cond(first, rgo, bad);
        lw.cur = bad; lw.t_end(T_TRAP);
        lw.cur = rgo;
        lw.store(lw.hfield(frame, h, h.f_rp, i64t).p, lw.lit_int(1, i64t));
        lw.store(lw.hfield(frame, h, h.f_rsite, i64t).p, kg9);
        lw.store(lw.hfield(frame, h, h.f_site, i64t).p, lw.lit_int(0, i64t));
        lw.store(lw.hfield(frame, h, h.f_st, i64t).p, lw.lit_int(0, i64t));
        if (hv) { lw.store(lw.hfield(frame, h, h.f_rv[j], lw.arm.opret).p, v); }
        lw.store(lw.hfield(frame, h, h.f_live, i64t).p, lw.lit_int(1, i64t));
        usz nenv9 = h.nops + (h.retarm != null ? (usz)1 : (usz)0);
        Vx tenv9 = lw.load(lw.hfield(frame, h, h.f_env[nenv9], pu9).p, pu9);
        Vx tfn9; tfn9.p = air_ir::air_mk_var(lw.a, h.fthk.name); tfn9.t = h.fthk.fnty;
        Vx tfp9 = lw.coerce(tfn9, pu9);
        Vx[2] sa9; sa9[0] = tfp9; sa9[1] = tenv9;
        Vx fib9 = lw.call_rt("__pride_fiber_spawn", &sa9[0], 2, pu9);
        lw.store(lw.hfield(frame, h, h.f_fib, pu9).p, fib9);
        Ins* ins9 = lw.push(I_CALL); if (ins9 == null) { return lw.unit(); }
        ins9.name = lw.fresh("_r"); ins9.a = air_ir::air_mk_var(lw.a, h.fdrv.name); ins9.nargs = 1; ins9.args[0] = frame.p;
        Vx r9 = lw.vref(ins9.name, h.th);
        lw.check_unw();
        usz a_end = lw.cur; Vx a_val = r9; bool a_live = lw.live();
        // arm B: the fresh path (go)
        lw.cur = go;
        lw.store(gp.p, lw.binop(ABIN_ADD, g0, lw.lit_int(1, i64t)));
        if (hv) { lw.store(lw.hfield(frame, h, h.f_rv[j], lw.arm.opret).p, v); }
        Ins* ins = lw.push(I_CALL); if (ins == null) { return lw.unit(); }
        ins.name = lw.fresh("_r"); ins.a = air_ir::air_mk_var(lw.a, h.fdrv.name); ins.nargs = 1; ins.args[0] = frame.p;
        Vx r = lw.vref(ins.name, h.th);
        lw.check_unw();
        usz b_end = lw.cur; Vx b_val = r; bool b_live = lw.live();
        // the join, wired exactly like if_ wires its own
        char* rjn = null;
        bool carry = lw.carries(h.th);
        if (carry)
        {
            rjn = lw.fresh("_rj");
            lw.blks[rj].pnames[0] = rjn; lw.blks[rj].ptys[0] = h.th; lw.blks[rj].np = 1;
        }
        if (a_live)
        {
            lw.cur = a_end;
            if (carry) { Vx[1] a9; a9[0] = a_val; lw.t_jump(rj, &a9[0], 1); } else { lw.t_jump0(rj); }
        }
        if (b_live)
        {
            lw.cur = b_end;
            if (carry) { Vx[1] a1; a1[0] = b_val; lw.t_jump(rj, &a1[0], 1); } else { lw.t_jump0(rj); }
        }
        lw.cur = rj;
        return carry ? lw.vref(rjn, h.th) : lw.unit();
    }
    if (arg != null)
    {
        Vx v = lw.expr(arg, lw.arm.opret);
        if (lw.carries(lw.arm.opret)) { v = lw.coerce_arg(arg, v, lw.arm.opret); lw.store(lw.arm.rv, v); }
    }
    lw.store(lw.arm.flag, lw.lit_int(1, lw.m.t_i64));
    return lw.zero_of(lw.arm.th);
}
fn bool Low.is_resume(Low* lw, Node* n, Node* kdecl)
{
    if (n == null) { return false; }
    if (n.kind == Nk.N_EXPR_RESUME) { return true; }
    return n.kind == Nk.N_EXPR_CALL && n.child_count > 0 && n.children[0] != null && n.children[0].kind == Nk.N_EXPR_IDENT
        && kdecl != null && n.children[0].resolved == kdecl;
}
// resume may only be a TAIL form of the arm (once, on every path that resumes)
fn bool Low.tail_ok(Low* lw, Node* n, Node* kdecl, bool tail)
{
    if (n == null) { return true; }
    if (lw.is_resume(n, kdecl))
    {
        if (!tail) { return false; }
        for (usz i = 1; i < n.child_count; i++) { if (!lw.tail_ok(n.children[i], kdecl, false)) { return false; } }
        return true;
    }
    if (n.kind == Nk.N_BLOCK)
    {
        for (usz i = 0; i < n.child_count; i++) { if (!lw.tail_ok(n.children[i], kdecl, tail && i + 1 == n.child_count)) { return false; } }
        return true;
    }
    if (n.kind == Nk.N_EXPR_IF)
    {
        for (usz i = 0; i < n.child_count; i++) { if (!lw.tail_ok(n.children[i], kdecl, tail && i > 0)) { return false; } }
        return true;
    }
    if (n.kind == Nk.N_EXPR_MATCH)
    {
        for (usz i = 0; i < n.child_count; i++)
        {
            Node* c = n.children[i]; if (c == null) { continue; }
            if (c.kind == Nk.N_MATCH_ARM)
            {
                for (usz j = 0; j < c.child_count; j++)
                { if (!lw.tail_ok(c.children[j], kdecl, tail && j + 1 == c.child_count)) { return false; } }
            }
            else if (!lw.tail_ok(c, kdecl, false)) { return false; }
        }
        return true;
    }
    for (usz i = 0; i < n.child_count; i++) { if (!lw.tail_ok(n.children[i], kdecl, false)) { return false; } }
    return true;
}
// ── handle census (the lowerer's own half of the §11.7 classification) ──
// Can this subtree perform one of the handled ops? A callee may perform when
// its declared effect row intersects the handled effects, cannot be read, or
// the callee is computed. Lambdas and nested fns are separate functions: they
// make the site non-lexical (their performs dispatch through the cell) but
// they still count as reachable (they may run in the body's extent). A
// theory_cps classifier stamps the same facts as NF_HND_* flags; handle()
// compares and counts disagreements, so the two models audit each other.
fn bool Low.hnd_fn_performs(Low* lw, Node* cd, Node** effs, usz nops)
{
    if (cd == null) { return true; }
    if ((cd.flags & pfront_core::NF_PURE_FN) != 0) { return false; }
    Node* t = cd.type_ann;
    if (t == null) { return cd.kind != Nk.N_DECL_EXTERN_FN; }   // an extern without a row cannot perform Pride effects
    bool saw_row = false;
    for (usz i = 0; i < t.child_count && !saw_row; i++)
    {
        Node* c = t.children[i];
        if (c != null && c.kind == Nk.N_TY_EFFECT_ROW) { saw_row = true; }
    }
    if (!saw_row) { return false; }   // declared with an empty row: cannot perform
    for (usz i = 0; i < t.child_count; i++)
    {
        Node* row = t.children[i];
        if (row == null || row.kind != Nk.N_TY_EFFECT_ROW) { continue; }
        for (usz j = 0; j < row.child_count; j++)
        {
            Node* el = row.children[j];
            if (el == null) { continue; }
            /*
             An OPEN ROW TAIL (`! [..r]`, parser aux=1) forwards whatever
             the CALLER's row carries: effect polymorphism (r53). It matches
             no concrete effect here, but assuming it performs nothing made
             both inert-handle censuses elide the handler of a `twice`
             forwarded perform -- and the perform trapped at runtime. An
             open tail may perform ANYTHING; answer may-perform.
            */
            if (el.p.aux == 1) { return true; }
            for (usz k = 0; k < nops; k++)
            {
                if (effs[k] == null) { continue; }
                if (el.resolved == effs[k]) { return true; }
                if (el.name_id != 0 && el.name_id == effs[k].name_id) { return true; }
            }
        }
    }
    return false;
}

fn void Low.hnd_scan(Low* lw, Node* n, Node** ops, Node** effs, usz nops, bool* perf, bool* lex, int depth)
{
    if (n == null || depth > 400) { return; }
    if (n.kind == Nk.N_EXPR_PERFORM)
    {
        // the perform's operation path resolves through eff_path by NAME at the
        // dispatch site; the census matches the same way: (effect, op) names
        Node* pth = n.child_count > 0 ? n.children[0] : null;
        if (pth != null && pth.child_count >= 2)
        {
            char* en = lw.dname(pth.children[0]);
            char* on = lw.dname(pth.children[pth.child_count - 1]);
            for (usz i = 0; i < nops; i++)
            {
                if (ops[i] == null || effs[i] == null) { continue; }
                if (seq(on, lw.dname(ops[i])) && seq(en, lw.dname(effs[i]))) { *perf = true; }
            }
        }
        else { *perf = true; *lex = false; }   // unreadable perform path: assume the worst
    }
    else if (n.kind == Nk.N_EXPR_CALL || n.kind == Nk.N_EXPR_METHOD)
    {
        // `Ask.ask(x)` parses as a METHOD call whose receiver resolves to the
        // effect: that IS the perform, lexically in this function
        if (n.kind == Nk.N_EXPR_METHOD && n.child_count > 0 && n.children[0] != null
            && n.children[0].resolved != null && n.children[0].resolved.kind == Nk.N_DECL_EFFECT)
        {
            Node* effd = n.children[0].resolved;
            char* on = lw.dname(n);
            for (usz i = 0; i < nops; i++)
            {
                if (effs[i] == effd && seq(on, lw.dname(ops[i]))) { *perf = true; }
            }
        }
        else
        {
            Node* cd = n.kind == Nk.N_EXPR_CALL ? (n.child_count > 0 && n.children[0] != null ? n.children[0].resolved : null) : n.resolved;
            if (cd == null) { *perf = true; *lex = false; }   // computed callee
            else if (lw.hnd_fn_performs(cd, effs, nops)) { *perf = true; *lex = false; }
        }
    }
    else if (n.kind == Nk.N_EXPR_LAMBDA || n.kind == Nk.N_DECL_FN)
    {
        for (usz i = 0; i < n.child_count; i++) { lw.hnd_scan(n.children[i], ops, effs, nops, perf, lex, depth + 1); }
        return;
    }
    for (usz i = 0; i < n.child_count; i++) { lw.hnd_scan(n.children[i], ops, effs, nops, perf, lex, depth + 1); }
}

// ── handle ──
fn Vx Low.handle(Low* lw, Node* n, AirTyp* want)
{
    if (n.child_count < 2) { return lw.unit(); }
    Node* body = n.children[0];
    AirTyp* th = want != null ? want : lw.hint(body);
    if (th == null) { for (usz i = 1; i < n.child_count && th == null; i++) { Node* arm = n.children[i]; if (arm != null && arm.child_count > 0) { th = lw.hint(arm.children[arm.child_count - 1]); } } }
    if (th == null) { lw.err(n, "cannot determine the result type of the handle expression", null); return lw.unit(); }
    if (lw.nhnd >= 256) { lw.unsup(n, "more than 256 handle expressions"); return lw.unit(); }
    HndI* h = &lw.hnds[lw.nhnd]; h.id = lw.nhnd + 1; lw.nhnd++;
    h.th = th; h.nops = 0;
    Node*[16] arms; Node*[16] ops; Node*[16] effs; Node* retarm = null;
    for (usz i = 1; i < n.child_count; i++)
    {
        Node* arm = n.children[i]; if (arm == null) { continue; }
        if (lw.audit) { air_audit::mark(arm); }   // consumed here as a handler arm, not via expr()
        Node* op = arm.resolved;
        if ((op == null || op.kind != Nk.N_DECL_EFFECT_OP) && lw.is_ret_arm(arm))   // `| return(x) -> e`: applied to the value of the handled computation
        {
            if (retarm != null) { lw.err(arm, "two return arms", null); return lw.unit(); }
            retarm = arm; continue;
        }
        if (op == null || op.kind != Nk.N_DECL_EFFECT_OP) { lw.unsup(arm, "handler arm that is neither an effect operation nor a return arm"); return lw.unit(); }
        if (h.nops >= 16) { lw.unsup(n, "handler with more than 16 operations"); return lw.unit(); }
        for (usz j = 0; j < h.nops; j++) { if (ops[j] == op) { lw.err(arm, "two arms for one operation", null); return lw.unit(); } }
        arms[h.nops] = arm; ops[h.nops] = op; effs[h.nops] = op.parent; h.nops++;
    }
    // the value of the handled computation: the handle's own type unless a return arm maps it
    AirTyp* bt = th;
    if (retarm != null) { AirTyp* hb = lw.hint(body); if (hb != null) { bt = hb; } }
    lw.n_hnd_sites = lw.n_hnd_sites + 1;
    // census: can the handled computation perform one of the handled ops? If
    // it cannot, the arms are dead weight: no cell is ever loaded, so the
    // whole frame/env/closure installation is elided.
    bool perf = false; bool lex = true;
    lw.hnd_scan(body, &ops[0], &effs[0], h.nops, &perf, &lex, 0);
    // cross-model check: theory_cps stamped what ITS census concluded. Two
    // independent models of one site must agree; neither flag present means
    // the theory layer did not run (the lowerer's census is the primary).
    uint st = n.flags & (pfront_core::NF_HND_INERT | pfront_core::NF_HND_PERFORMS);
    if (st != 0)
    {
        lw.n_hnd_agree = lw.n_hnd_agree + 1;
        if ((n.flags & pfront_core::NF_HND_INERT) != 0 && perf) { lw.n_hnd_disagree = lw.n_hnd_disagree + 1; }
        if ((n.flags & pfront_core::NF_HND_PERFORMS) != 0 && !perf) { lw.n_hnd_disagree = lw.n_hnd_disagree + 1; }
    }
    if (!perf)
    {
        lw.n_hnd_inert = lw.n_hnd_inert + 1;
        if (retarm == null)
        {
            Vx bv = lw.expr(body, th);
            if (lw.live()) { bv = lw.coerce_arg(body, bv, th); }
            return lw.carries(th) ? bv : lw.unit();
        }
        // inert + a return arm: the arm still maps the body's value, but no
        // unwinding is possible (nothing can abort), so no frame, no check.
        usz hx = lw.blk("hexit");
        char* hpn = lw.fresh("_hx");
        lw.blks[hx].pnames[0] = hpn; lw.blks[hx].ptys[0] = bt; lw.blks[hx].np = lw.carries(bt) ? 1 : 0;
        Vx bv = lw.expr(body, bt);
        if (lw.live())
        {
            bv = lw.coerce_arg(body, bv, bt);
            if (lw.carries(bt)) { Vx[1] a; a[0] = bv; lw.t_jump(hx, &a[0], 1); } else { lw.t_jump0(hx); }
        }
        if (lw.blks[hx].npred == 0) { lw.cur = NOBLK; return lw.unit(); }
        lw.cur = hx;
        usz done = lw.blk("hdone");
        char* dpn = lw.fresh("_hd");
        lw.blks[done].pnames[0] = dpn; lw.blks[done].ptys[0] = th; lw.blks[done].np = lw.carries(th) ? 1 : 0;
        Node* rp = null; Node* rb = null; lw.ret_arm_parts(retarm, &rp, &rb);
        Vx hval = lw.vref(hpn, bt);
        if (rp != null) { lw.pat(rp, hval, NOBLK); }
        Vx rv2 = rb != null ? lw.expr(rb, th) : lw.unit();
        if (lw.live())
        {
            if (lw.carries(th)) { rv2 = lw.coerce_arg(rb, rv2, th); Vx[1] a; a[0] = rv2; lw.t_jump(done, &a[0], 1); } else { lw.t_jump0(done); }
        }
        lw.cur = done;
        return lw.carries(th) ? lw.vref(dpn, th) : lw.unit();
    }
    bool fibm = false;
    for (usz j = 0; j < h.nops; j++) { if (!lw.arm_tail(arms[j], ops[j])) { fibm = true; } }
    if (fibm) { lw.n_hnd_fiber = lw.n_hnd_fiber + 1; return lw.handle_fib(h, n, body, bt, &arms[0], &ops[0], &effs[0], retarm); }
    // one frame on this function's stack: the displaced handler cells and the result slot
    char[64] fnm; snprintf(&fnm[0], 64, "Frame.%d", (int)h.id);
    h.frame = lw.nominal(lw.dup(&fnm[0]));
    AirDecl* fd = air_ir::air_mk_decl(lw.a, ADECL_DATA, h.frame.name);
    AirCtorDecl* fc = air_ir::air_mk_ctor_decl(lw.a, h.frame.name); fc.result_ty = h.frame; fd.add_ctor(fc);
    FnInfo*[16] afs;
    char*[16] lex_fnm; Vx[16] lex_env;
    for (usz j = 0; j < h.nops; j++)
    {
        AirTyp*[MAXA] ps; usz np = 0; AirTyp* ret = null;
        if (!lw.op_sig(ops[j], &ps[0], &np, &ret)) { return lw.unit(); }
        AirTyp* cty = lw.clo_ty(&ps[0], np, ret); if (cty == null) { return lw.unit(); }
        h.cty[j] = cty; h.hty[j] = lw.hop_ty(cty);
        h.g[j] = lw.hop_global(lw.dname(effs[j]), lw.dname(ops[j]), h.hty[j]);
        char[16] pn; snprintf(&pn[0], 16, "prev%d", (int)j);
        fc.add_field(air_ir::air_mk_field(lw.a, lw.dup(&pn[0]), h.hty[j], AMULT_UNR));
    }
    fc.add_field(air_ir::air_mk_field(lw.a, lw.dup("res"), lw.carries(th) ? th : lw.m.t_i64, AMULT_UNR));
    lw.m.add_decl(fd);
    if (!lw.live()) { return lw.unit(); }
    Vx fslot = lw.alloca_(h.frame);
    for (usz j = 0; j < h.nops; j++)
    {
        Vx gp = lw.gptr(h.g[j], h.hty[j]); Vx cur = lw.load(gp.p, h.hty[j]);
        Vx[2] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int((long)j, lw.m.t_i32);
        Vx slotp = lw.gep(fslot.p, h.frame, &ix[0], 2, h.hty[j]);
        lw.store(slotp.p, cur);
    }
    // the arm closures
    for (usz j = 0; j < h.nops; j++)
    {
        Node* arm = arms[j]; Node* op = ops[j];
        AirTyp*[MAXA] ps; usz np = 0; AirTyp* ret = null; lw.op_sig(op, &ps[0], &np, &ret);
        if (lw.nfn >= MAXFN) { lw.unsup(n, "more than 4096 functions"); return lw.unit(); }
        FnInfo* f = &lw.fns[lw.nfn]; lw.nfn++; lw.nlam++;
        char[200] b; snprintf(&b[0], 200, "%s.arm%d", lw.cur_fn, (int)lw.nlam);
        f.name = lw.dup(&b[0]); f.is_lam = true; f.is_arm = true; f.decl = arm; f.hnd = (long)(h.id - 1); f.arm_j = j;
        lw.collect_caps(arm, arm, &f.caps[0], &f.ncaps);
        f.np = np + 1; f.pty[0] = lw.ptr(lw.m.t_u8);
        for (usz i = 0; i < np; i++) { f.pty[i + 1] = ps[i]; }
        f.ret = ret; f.fnty = lw.arrow(&f.pty[0], f.np, f.ret);
        char[200] en; snprintf(&en[0], 200, "Env.%s", f.name);
        char* ename = lw.dup(&en[0]);
        f.envty = lw.nominal(ename);
        AirDecl* d = air_ir::air_mk_decl(lw.a, ADECL_DATA, ename);
        AirCtorDecl* cd = air_ir::air_mk_ctor_decl(lw.a, ename); cd.result_ty = f.envty; d.add_ctor(cd);
        for (usz i = 0; i < f.ncaps; i++)
        {
            char[40] fnm2; snprintf(&fnm2[0], 40, "c%d", (int)i);
            AirTyp* ft = f.caps[i].by_ref ? lw.ptr(f.caps[i].t) : f.caps[i].t;
            cd.add_field(air_ir::air_mk_field(lw.a, lw.dup(&fnm2[0]), ft, AMULT_UNR));
        }
        cd.add_field(air_ir::air_mk_field(lw.a, lw.dup("frame"), lw.ptr(h.frame), AMULT_UNR));
        lw.m.add_decl(d);
        Vx eslot = lw.alloca_(f.envty);
        for (usz i = 0; i < f.ncaps; i++)
        {
            VarB* v = lw.find_var(f.caps[i].decl);
            Vx[2] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int((long)i, lw.m.t_i32);
            AirTyp* ft = f.caps[i].by_ref ? lw.ptr(f.caps[i].t) : f.caps[i].t;
            Vx g = lw.gep(eslot.p, f.envty, &ix[0], 2, ft);
            Vx val; val.p = v.p; val.t = v.t;
            if (f.caps[i].by_ref) { val.t = lw.ptr(v.t); }
            lw.store(g.p, val);
        }
        {
            Vx[2] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int((long)f.ncaps, lw.m.t_i32);
            Vx g = lw.gep(eslot.p, f.envty, &ix[0], 2, lw.ptr(h.frame));
            lw.store(g.p, fslot);
        }
        Vx env = lw.coerce(eslot, lw.ptr(lw.m.t_u8));
        lw.queue(f);
        Vx hv = lw.mk_hop(h.hty[j], air_ir::air_mk_var(lw.a, f.name), env.p, 1);
        Vx gp = lw.gptr(h.g[j], h.hty[j]);
        lw.store(gp.p, hv);
        afs[j] = f;
        lex_fnm[j] = f.name;
        lex_env[j] = env;
    }
    // push the compile-time handler stack entry: while THIS function's body is
    // walked, performs of these ops call the arm functions directly
    if (lw.nlexh < 16)
    {
        LexH* le = &lw.lexh[lw.nlexh];
        le.h = h; le.nops = h.nops;
        for (usz j = 0; j < h.nops; j++) { le.ops[j] = ops[j]; le.fnm[j] = lex_fnm[j]; le.env[j] = lex_env[j]; }
        lw.nlexh = lw.nlexh + 1;
    }
    bool lex_pushed = lw.nlexh > 0 && lw.lexh[lw.nlexh - 1].h == h;
    // the handled computation, with an exit block for abort-unwinding
    usz hx = lw.blk("hexit");
    char* hpn = lw.fresh("_hx");
    lw.blks[hx].pnames[0] = hpn; lw.blks[hx].ptys[0] = bt; lw.blks[hx].np = lw.carries(bt) ? 1 : 0;
    if (lw.nhx >= 32) { lw.unsup(n, "handle nested deeper than 32 in one function"); return lw.unit(); }
    lw.hx[lw.nhx] = hx; lw.hxt[lw.nhx] = bt; lw.nhx++;
    Vx bv = lw.expr(body, bt);
    if (lex_pushed) { lw.nlexh = lw.nlexh - 1; }   // the entry is only valid while the body is in this frame
    lw.nhx--;
    if (lw.live())
    {
        bv = lw.coerce_arg(body, bv, bt);
        if (lw.carries(bt)) { Vx[1] a; a[0] = bv; lw.t_jump(hx, &a[0], 1); } else { lw.t_jump0(hx); }
    }
    if (lw.blks[hx].npred == 0) { lw.cur = NOBLK; return lw.unit(); }
    lw.cur = hx;
    for (usz j = 0; j < h.nops; j++)
    {
        Vx[2] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int((long)j, lw.m.t_i32);
        Vx slotp = lw.gep(fslot.p, h.frame, &ix[0], 2, h.hty[j]);
        Vx pv = lw.load(slotp.p, h.hty[j]);
        Vx gp = lw.gptr(h.g[j], h.hty[j]); lw.store(gp.p, pv);
    }
    Vx hval = lw.vref(hpn, bt);
    Vx up = lw.gptr(lw.unw_global(), lw.m.t_i64);
    Vx u = lw.load(up.p, lw.m.t_i64);
    Vx mine = lw.binop(ABIN_EQ, u, lw.lit_int((long)h.id, lw.m.t_i64));
    usz caught = lw.blk("caught"); usz pass = lw.blk("pass"); usz done = lw.blk("hdone");
    char* dpn = lw.fresh("_hd");
    lw.blks[done].pnames[0] = dpn; lw.blks[done].ptys[0] = th; lw.blks[done].np = lw.carries(th) ? 1 : 0;
    lw.t_cond(mine, caught, pass);
    lw.cur = caught;
    lw.store(up.p, lw.lit_int(0, lw.m.t_i64));
    if (lw.carries(th))
    {
        Vx[2] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int((long)h.nops, lw.m.t_i32);
        Vx rp = lw.gep(fslot.p, h.frame, &ix[0], 2, th);
        Vx r = lw.load(rp.p, th);
        Vx[1] a; a[0] = r; lw.t_jump(done, &a[0], 1);
    }
    else { lw.t_jump0(done); }
    lw.cur = pass;
    if (retarm != null)   // the handled computation finished: the return arm maps its value (outside the handler, like the op arms)
    {
        Node* rp = null; Node* rb = null; lw.ret_arm_parts(retarm, &rp, &rb);
        if (rp != null) { lw.pat(rp, hval, NOBLK); }
        Vx rv2 = rb != null ? lw.expr(rb, th) : lw.unit();
        if (lw.live())
        {
            if (lw.carries(th)) { rv2 = lw.coerce_arg(rb, rv2, th); Vx[1] a; a[0] = rv2; lw.t_jump(done, &a[0], 1); } else { lw.t_jump0(done); }
        }
    }
    else if (lw.carries(th)) { Vx[1] a; a[0] = hval; lw.t_jump(done, &a[0], 1); } else { lw.t_jump0(done); }
    lw.cur = done;
    Vx res = lw.carries(th) ? lw.vref(dpn, th) : lw.unit();
    lw.check_unw();   // an abort aimed at an enclosing handler continues to unwind
    return res;
}
// ── handlers whose arm resumes in NON-TAIL position (`(resume k v) + 1`, resume inside a loop, code after the resume) ──
// The handled computation runs on its OWN FIBER (runtime/pride_fiber.c: __pride_fiber_spawn / _resume / _yield / _release).
// A `perform` calls the per-operation cell as before, but the cell now holds a YIELDER: it stores the arguments and the operation
// number in the handler's frame, raises `__hreq` (= the handler id) and yields the fiber.  The handler's DRIVER function resumes the
// fiber; when the fiber yields it runs the arm on the handler's own stack (outside the handler: deep semantics), and `resume k v`
// inside the arm stores v, then calls the driver again (the continuation's result is the value of `resume`).  A request aimed at an
// OUTER handler passes through the driver (it yields its own fiber and, when answered, resumes the inner fiber).  An arm that does
// not resume ABORTS the computation: its value is the handle's value and the fiber is released.  One-shot: a second `resume` of the
// same continuation traps.  Needs the fiber runtime: native targets that link runtime/pride_fiber.c (not wasm32 / freestanding).
fn bool Low.is_ret_marker(Low* lw, Node* c)
{
    if (c == null || c.kind != Nk.N_PAT_IDENT) { return false; }
    char* t = lw.text(c); return t != null && seq(t, "return");
}
fn bool Low.is_ret_arm(Low* lw, Node* arm)
{
    if (arm == null || arm.kind != Nk.N_HANDLER_ARM) { return false; }
    for (usz i = 0; i < arm.child_count; i++) { if (arm.children[i] != null && arm.children[i].kind == Nk.N_MODULE_PATH) { return false; } }
    for (usz i = 0; i < arm.child_count; i++)
    {
        Node* c = arm.children[i]; if (c == null) { continue; }
        if (pfront_core::is_pattern(c.kind)) { return lw.is_ret_marker(c); }
        return false;
    }
    return false;
}
// the binder of the return arm and its body
fn void Low.ret_arm_parts(Low* lw, Node* arm, Node** pat, Node** body)
{
    *pat = null; *body = null; bool first = true;
    for (usz i = 0; i < arm.child_count; i++)
    {
        Node* c = arm.children[i]; if (c == null) { continue; }
        if (pfront_core::is_pattern(c.kind))
        {
            if (first && lw.is_ret_marker(c)) { first = false; continue; }
            first = false; if (*pat == null) { *pat = c; }
            continue;
        }
        *body = c;
    }
}
// payload binders / continuation binder / body of an operation arm
fn void Low.arm_parts(Low* lw, Node* arm, usz nargs, Node** pats, usz* npat, Node** kdecl, Node** body, Node** bodyseq)
{
    *npat = 0; *body = null; *bodyseq = null; *kdecl = null;
    for (usz i = 0; i < arm.child_count; i++)
    {
        Node* c = arm.children[i]; if (c == null) { continue; }
        if (c.kind == Nk.N_MODULE_PATH || c.kind == Nk.N_EXPR_PATH) { continue; }
        if (pfront_core::is_pattern(c.kind)) { if (*npat < 8) { pats[*npat] = c; *npat = *npat + 1; } continue; }
        if (*body != null) { *bodyseq = *body; }
        *body = c;
    }
    if (*npat > nargs) { *kdecl = pats[*npat - 1]; }
}
fn bool Low.arm_tail(Low* lw, Node* arm, Node* op)
{
    AirTyp*[MAXA] ps; usz np = 0; AirTyp* ret = null;
    if (!lw.op_sig(op, &ps[0], &np, &ret)) { return true; }
    Node*[8] pats; usz npat = 0; Node* kdecl = null; Node* body = null; Node* bodyseq = null;
    lw.arm_parts(arm, np, &pats[0], &npat, &kdecl, &body, &bodyseq);
    if (body == null) { return true; }
    return lw.tail_ok(body, kdecl, true) && (bodyseq == null || lw.tail_ok(bodyseq, kdecl, false));
}
// `return` / `defer` in a handled body that runs on a fiber would leave the thunk, not the function that wrote them
fn bool Low.has_ctl(Low* lw, Node* n)
{
    if (n == null) { return false; }
    if (n.kind == Nk.N_STMT_RETURN || n.kind == Nk.N_STMT_DEFER) { return true; }
    if (n.kind == Nk.N_EXPR_LAMBDA || n.kind == Nk.N_DECL_FN) { return false; }
    for (usz i = 0; i < n.child_count; i++) { if (lw.has_ctl(n.children[i])) { return true; } }
    return false;
}
fn char* Low.hreq_global(Low* lw)
{
    for (usz i = 0; i < lw.ngl; i++) { if (seq(lw.gls[i].name, "__hreq")) { return "__hreq"; } }
    if (lw.ngl >= MAXGL) { lw.unsup(null, "more than 1024 globals"); return "__hreq"; }
    AirDecl* ad = air_ir::air_mk_decl(lw.a, ADECL_GLOBAL, "__hreq"); ad.ret_ty = lw.m.t_i64; ad.g_mut = true;
    ad.g_init = air_ir::air_mk_int(lw.a, 0); ad.g_init.ty = lw.m.t_i64;
    lw.m.add_decl(ad);
    GlInfo* g = &lw.gls[lw.ngl]; g.decl = null; g.name = "__hreq"; g.ty = lw.m.t_i64; lw.ngl++;
    return "__hreq";
}
fn Vx Low.hfield(Low* lw, Vx frame, HndI* h, usz idx, AirTyp* t)
{
    Vx[2] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int((long)idx, lw.m.t_i32);
    return lw.gep(frame.p, h.frame, &ix[0], 2, t);
}
fn Vx Low.null_ptr(Low* lw)
{
    AirTyp* pu = lw.ptr(lw.m.t_u8); AirPrd* np_ = air_ir::air_mk_prd_null(lw.a); np_.ty = pu;
    Vx r; r.p = np_; r.t = pu; return r;
}
fn Vx Low.call_rt(Low* lw, char* nm, Vx* args, usz n, AirTyp* ret)
{
    if (!lw.live()) { return lw.unit(); }
    Ins* ins = lw.push(I_CALL); if (ins == null) { return lw.unit(); }
    ins.name = lw.fresh("_r"); ins.a = air_ir::air_mk_var(lw.a, nm); ins.nargs = n;
    for (usz i = 0; i < n; i++) { ins.args[i] = args[i].p; }
    return lw.vref(ins.name, ret);
}
fn char* Low.rt_decl(Low* lw, char* nm, usz np, AirTyp* ret)
{
    AirTyp* pu = lw.ptr(lw.m.t_u8); AirTyp*[2] ps; ps[0] = pu; ps[1] = pu;
    return lw.intrinsic(nm, &ps[0], np, ret);
}
fn FnInfo* Low.new_gfn(Low* lw, char* stem, usz hid, long hn)
{
    if (lw.nfn >= MAXFN) { lw.unsup(null, "more than 4096 functions"); return null; }
    FnInfo* f = &lw.fns[lw.nfn]; lw.nfn++; lw.nlam++;
    char[200] b; snprintf(&b[0], 200, "%s.%s%d", lw.cur_fn, stem, (int)lw.nlam);
    f.name = lw.dup(&b[0]); f.is_lam = true; f.hnd = hn; f.decl = null; (void)hid;
    return f;
}
// the environment of a generated function: the captured variables of `scope` and the handler frame
fn void Low.mk_genv(Low* lw, FnInfo* f, Node* scope, HndI* h)
{
    lw.collect_caps(scope, scope, &f.caps[0], &f.ncaps);
    char[200] en; snprintf(&en[0], 200, "Env.%s", f.name);
    char* ename = lw.dup(&en[0]);
    f.envty = lw.nominal(ename);
    AirDecl* d = air_ir::air_mk_decl(lw.a, ADECL_DATA, ename);
    AirCtorDecl* cd = air_ir::air_mk_ctor_decl(lw.a, ename); cd.result_ty = f.envty; d.add_ctor(cd);
    for (usz i = 0; i < f.ncaps; i++)
    {
        char[40] fnm2; snprintf(&fnm2[0], 40, "c%d", (int)i);
        AirTyp* ft = f.caps[i].by_ref ? lw.ptr(f.caps[i].t) : f.caps[i].t;
        cd.add_field(air_ir::air_mk_field(lw.a, lw.dup(&fnm2[0]), ft, AMULT_UNR));
    }
    cd.add_field(air_ir::air_mk_field(lw.a, lw.dup("frame"), lw.ptr(h.frame), AMULT_UNR));
    lw.m.add_decl(d);
}
fn Vx Low.fill_genv(Low* lw, FnInfo* f, Vx fslot, HndI* h)
{
    Vx eslot = lw.alloca_(f.envty);
    for (usz i = 0; i < f.ncaps; i++)
    {
        VarB* v = lw.find_var(f.caps[i].decl);
        Vx[2] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int((long)i, lw.m.t_i32);
        AirTyp* ft = f.caps[i].by_ref ? lw.ptr(f.caps[i].t) : f.caps[i].t;
        Vx g = lw.gep(eslot.p, f.envty, &ix[0], 2, ft);
        Vx val; val.p = v.p; val.t = v.t;
        if (f.caps[i].by_ref) { val.t = lw.ptr(v.t); }
        lw.store(g.p, val);
    }
    Vx[2] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int((long)f.ncaps, lw.m.t_i32);
    Vx g = lw.gep(eslot.p, f.envty, &ix[0], 2, lw.ptr(h.frame));
    lw.store(g.p, fslot);
    return lw.coerce(eslot, lw.ptr(lw.m.t_u8));
}
fn Vx Low.load_genv(Low* lw, FnInfo* f, HndI* h, Vx envp)
{
    Vx ep = lw.coerce(envp, lw.ptr(f.envty));
    for (usz i = 0; i < f.ncaps; i++)
    {
        Vx[2] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int((long)i, lw.m.t_i32);
        AirTyp* ft = f.caps[i].by_ref ? lw.ptr(f.caps[i].t) : f.caps[i].t;
        Vx g = lw.gep(ep.p, f.envty, &ix[0], 2, ft);
        Vx val = lw.load(g.p, ft);
        lw.bind_var(f.caps[i].decl, val.p, f.caps[i].t, f.caps[i].by_ref);
    }
    Vx[2] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int((long)f.ncaps, lw.m.t_i32);
    Vx g = lw.gep(ep.p, f.envty, &ix[0], 2, lw.ptr(h.frame));
    return lw.load(g.p, lw.ptr(h.frame));
}
fn void Low.gfn_begin(Low* lw, FnInfo* f, Node* at)
{
    lw.cur_fn = f.name; lw.fn_errors = 0; lw.cur_node = at;
    lw.nb = 0; lw.nvars = 0; lw.ntmps = 0; lw.nloops = 0; lw.nnames = 0; lw.tmpn = 0; lw.unchecked = 0; lw.nhx = 0; lw.arm.on = false;
    lw.ret_ty = f.ret; lw.ndefer = 0; lw.in_replay = false;
    usz entry = lw.blk("entry"); lw.cur = entry;
}
fn void Low.gfn_end(Low* lw, FnInfo* f, AirBinder** pb)
{
    if (lw.fn_errors > 0) { lw.fail_fn++; return; }
    AirDecl* ad = air_ir::air_mk_decl(lw.a, ADECL_DEF, f.name);
    ad.is_pub = false;
    for (usz i = 0; i < f.np; i++) { ad.add_param(pb[i]); }
    ad.ret_ty = f.ret; ad.def_body = lw.assemble();
    lw.m.add_decl(ad); lw.fns_ok++;
}
fn void Low.fib_release(Low* lw, Vx frame, HndI* h)
{
    AirTyp* pu = lw.ptr(lw.m.t_u8);
    Vx lp = lw.hfield(frame, h, h.f_live, lw.m.t_i64); Vx lv = lw.load(lp.p, lw.m.t_i64);
    Vx nz = lw.binop(ABIN_NEQ, lv, lw.lit_int(0, lw.m.t_i64));
    usz rel = lw.blk("frel"); usz keep = lw.blk("fkeep");
    lw.t_cond(nz, rel, keep);
    lw.cur = rel;
    lw.store(lp.p, lw.lit_int(0, lw.m.t_i64));
    Vx fp = lw.hfield(frame, h, h.f_fib, pu); Vx fv = lw.load(fp.p, pu);
    Vx[1] ra; ra[0] = fv; lw.call_rt("__pride_fiber_release", &ra[0], 1, lw.m.t_unit);
    lw.t_jump0(keep);
    lw.cur = keep;
}
fn Vx Low.handle_fib(Low* lw, HndI* h, Node* n, Node* body, AirTyp* bt, Node** arms, Node** ops, Node** effs, Node* retarm)
{
    if (lw.has_ctl(body)) { lw.unsup(n, "`return` / `defer` inside a handle body whose arms resume in non-tail position"); return lw.unit(); }
    AirTyp* th = h.th; AirTyp* pu = lw.ptr(lw.m.t_u8); AirTyp* i64t = lw.m.t_i64;
    h.fib = true; h.bt = bt; h.retarm = retarm;
    char[64] fnm; snprintf(&fnm[0], 64, "Frame.%d", (int)h.id);
    h.frame = lw.nominal(lw.dup(&fnm[0]));
    AirDecl* fd = air_ir::air_mk_decl(lw.a, ADECL_DATA, h.frame.name);
    AirCtorDecl* fc = air_ir::air_mk_ctor_decl(lw.a, h.frame.name); fc.result_ty = h.frame; fd.add_ctor(fc);
    AirTyp*[16][MAXA] pty2;
    usz fi = 0;
    for (usz j = 0; j < h.nops; j++)
    {
        AirTyp*[MAXA] ps; usz np = 0; AirTyp* ret = null;
        if (!lw.op_sig(ops[j], &ps[0], &np, &ret)) { return lw.unit(); }
        AirTyp* cty = lw.clo_ty(&ps[0], np, ret); if (cty == null) { return lw.unit(); }
        h.cty[j] = cty; h.hty[j] = lw.hop_ty(cty);
        h.g[j] = lw.hop_global(lw.dname(effs[j]), lw.dname(ops[j]), h.hty[j]);
        h.np[j] = np; h.rty[j] = ret;
        for (usz i = 0; i < np; i++) { pty2[j][i] = ps[i]; }
        char[16] pn; snprintf(&pn[0], 16, "prev%d", (int)j);
        fc.add_field(air_ir::air_mk_field(lw.a, lw.dup(&pn[0]), h.hty[j], AMULT_UNR)); fi++;
    }
    fc.add_field(air_ir::air_mk_field(lw.a, lw.dup("res"), lw.carries(th) ? th : i64t, AMULT_UNR)); fi++;
    h.f_bres = fi; fc.add_field(air_ir::air_mk_field(lw.a, lw.dup("bres"), lw.carries(bt) ? bt : i64t, AMULT_UNR)); fi++;
    h.f_fib = fi; fc.add_field(air_ir::air_mk_field(lw.a, lw.dup("fib"), pu, AMULT_UNR)); fi++;
    h.f_st = fi; fc.add_field(air_ir::air_mk_field(lw.a, lw.dup("st"), i64t, AMULT_UNR)); fi++;
    h.f_live = fi; fc.add_field(air_ir::air_mk_field(lw.a, lw.dup("live"), i64t, AMULT_UNR)); fi++;
    h.f_gen = fi; fc.add_field(air_ir::air_mk_field(lw.a, lw.dup("gen"), i64t, AMULT_UNR)); fi++;
    h.f_op = fi; fc.add_field(air_ir::air_mk_field(lw.a, lw.dup("op"), i64t, AMULT_UNR)); fi++;
    h.f_site = fi; fc.add_field(air_ir::air_mk_field(lw.a, lw.dup("site"), i64t, AMULT_UNR)); fi++;
    h.f_rp = fi; fc.add_field(air_ir::air_mk_field(lw.a, lw.dup("rp"), i64t, AMULT_UNR)); fi++;
    h.f_rsite = fi; fc.add_field(air_ir::air_mk_field(lw.a, lw.dup("rsite"), i64t, AMULT_UNR)); fi++;
    usz nenv = h.nops + (retarm != null ? (usz)1 : (usz)0);
    for (usz j = 0; j <= nenv; j++)   // the last slot holds the fiber body's environment: the runtime hands the FIRST resume's argument to the entry function
    {
        char[16] en; snprintf(&en[0], 16, "env%d", (int)j);
        h.f_env[j] = fi; fc.add_field(air_ir::air_mk_field(lw.a, lw.dup(&en[0]), pu, AMULT_UNR)); fi++;
    }
    for (usz j = 0; j < h.nops; j++)
    {
        h.f_arg[j] = fi;
        for (usz i = 0; i < h.np[j]; i++)
        {
            char[24] an; snprintf(&an[0], 24, "a%d_%d", (int)j, (int)i);
            fc.add_field(air_ir::air_mk_field(lw.a, lw.dup(&an[0]), pty2[j][i], AMULT_UNR)); fi++;
        }
        char[16] rn; snprintf(&rn[0], 16, "rv%d", (int)j);
        h.f_rv[j] = fi; fc.add_field(air_ir::air_mk_field(lw.a, lw.dup(&rn[0]), lw.carries(h.rty[j]) ? h.rty[j] : i64t, AMULT_UNR)); fi++;
    }
    if (fi > 60) { lw.unsup(n, "handler whose operations have more than 60 parameters in total (non-tail resumption)"); return lw.unit(); }
    lw.m.add_decl(fd);
    // generated functions
    for (usz j = 0; j < h.nops; j++)
    {
        FnInfo* f = lw.new_gfn("arm", h.id, (long)(h.id - 1)); if (f == null) { return lw.unit(); }
        f.is_arm = true; f.arm_j = j; f.decl = arms[j];
        f.np = h.np[j] + 1; f.pty[0] = pu; for (usz i = 0; i < h.np[j]; i++) { f.pty[i + 1] = pty2[j][i]; }
        f.ret = th; f.fnty = lw.arrow(&f.pty[0], f.np, f.ret);
        lw.mk_genv(f, arms[j], h);
        h.farm[j] = f;
        FnInfo* y = lw.new_gfn("yld", h.id, (long)(h.id - 1)); if (y == null) { return lw.unit(); }
        y.is_yld = true; y.arm_j = j;
        y.np = h.np[j] + 1; y.pty[0] = pu; for (usz i = 0; i < h.np[j]; i++) { y.pty[i + 1] = pty2[j][i]; }
        y.ret = h.rty[j]; y.fnty = lw.arrow(&y.pty[0], y.np, y.ret);
        h.fy[j] = y;
    }
    if (retarm != null)
    {
        FnInfo* f = lw.new_gfn("ret", h.id, (long)(h.id - 1)); if (f == null) { return lw.unit(); }
        f.is_arm = true; f.is_ret = true; f.arm_j = h.nops; f.decl = retarm;
        f.pty[0] = pu; f.np = 1; if (lw.carries(bt)) { f.pty[1] = bt; f.np = 2; }
        f.ret = th; f.fnty = lw.arrow(&f.pty[0], f.np, f.ret);
        lw.mk_genv(f, retarm, h);
        h.fret = f;
    }
    FnInfo* tk = lw.new_gfn("body", h.id, (long)(h.id - 1)); if (tk == null) { return lw.unit(); }
    tk.is_thk = true; tk.decl = body; tk.np = 1; tk.pty[0] = pu; tk.ret = pu; tk.fnty = lw.arrow(&tk.pty[0], 1, pu);
    lw.mk_genv(tk, body, h);
    h.fthk = tk;
    FnInfo* dr = lw.new_gfn("drive", h.id, (long)(h.id - 1)); if (dr == null) { return lw.unit(); }
    dr.is_drv = true; dr.np = 1; dr.pty[0] = lw.ptr(h.frame); dr.ret = th; dr.fnty = lw.arrow(&dr.pty[0], 1, th);
    h.fdrv = dr;
    for (usz j = 0; j < h.nops; j++) { lw.queue(h.farm[j]); lw.queue(h.fy[j]); }
    if (h.fret != null) { lw.queue(h.fret); }
    lw.queue(tk); lw.queue(dr);
    lw.rt_decl("__pride_fiber_spawn", 2, pu); lw.rt_decl("__pride_fiber_resume", 2, pu);
    lw.rt_decl("__pride_fiber_yield", 1, pu); lw.rt_decl("__pride_fiber_release", 1, lw.m.t_unit);
    lw.hreq_global();
    if (!lw.live()) { return lw.unit(); }
    // at the handle expression: the frame, the displaced cells, the environments, the fiber
    Vx fslot = lw.alloca_(h.frame);
    for (usz j = 0; j < h.nops; j++)
    {
        Vx gp = lw.gptr(h.g[j], h.hty[j]); Vx cur = lw.load(gp.p, h.hty[j]);
        Vx slotp = lw.hfield(fslot, h, j, h.hty[j]);
        lw.store(slotp.p, cur);
    }
    lw.store(lw.hfield(fslot, h, h.f_st, i64t).p, lw.lit_int(0, i64t));
    lw.store(lw.hfield(fslot, h, h.f_live, i64t).p, lw.lit_int(1, i64t));
    lw.store(lw.hfield(fslot, h, h.f_gen, i64t).p, lw.lit_int(0, i64t));
    lw.store(lw.hfield(fslot, h, h.f_op, i64t).p, lw.lit_int(0, i64t));
    lw.store(lw.hfield(fslot, h, h.f_site, i64t).p, lw.lit_int(0, i64t));
    lw.store(lw.hfield(fslot, h, h.f_rp, i64t).p, lw.lit_int(0, i64t));
    lw.store(lw.hfield(fslot, h, h.f_rsite, i64t).p, lw.lit_int(0, i64t));
    for (usz j = 0; j < h.nops; j++) { Vx ev = lw.fill_genv(h.farm[j], fslot, h); lw.store(lw.hfield(fslot, h, h.f_env[j], pu).p, ev); }
    if (retarm != null) { Vx ev = lw.fill_genv(h.fret, fslot, h); lw.store(lw.hfield(fslot, h, h.f_env[h.nops], pu).p, ev); }
    Vx tenv = lw.fill_genv(tk, fslot, h);
    lw.store(lw.hfield(fslot, h, h.f_env[nenv], pu).p, tenv);
    Vx tfn; tfn.p = air_ir::air_mk_var(lw.a, tk.name); tfn.t = tk.fnty;
    Vx tfp = lw.coerce(tfn, pu);
    Vx[2] sa; sa[0] = tfp; sa[1] = tenv;
    Vx fib = lw.call_rt("__pride_fiber_spawn", &sa[0], 2, pu);
    lw.store(lw.hfield(fslot, h, h.f_fib, pu).p, fib);
    Ins* ins = lw.push(I_CALL); if (ins == null) { return lw.unit(); }
    ins.name = lw.fresh("_r"); ins.a = air_ir::air_mk_var(lw.a, dr.name); ins.nargs = 1; ins.args[0] = fslot.p;
    Vx r = lw.vref(ins.name, th);
    lw.check_unw();
    return r;
}
// the handled computation, as the fiber's entry function: runs the body, parks its value in the frame, marks the fiber done
fn void Low.lower_thunk(Low* lw, FnInfo* f)
{
    HndI* h = &lw.hnds[f.hnd]; Node* body = f.decl;
    lw.gfn_begin(f, body);
    AirBinder*[1] pb; char* pnm = lw.fresh("a");
    pb[0] = air_ir::air_mk_binder(lw.a, pnm, f.pty[0], AMULT_UNR);
    Vx ev = lw.vref(pnm, f.pty[0]);
    Vx frame = lw.load_genv(f, h, ev);
    Vx bv = lw.expr(body, h.bt);
    if (lw.live())
    {
        if (lw.carries(h.bt)) { bv = lw.coerce_arg(body, bv, h.bt); lw.store(lw.hfield(frame, h, h.f_bres, h.bt).p, bv); }
        lw.store(lw.hfield(frame, h, h.f_st, lw.m.t_i64).p, lw.lit_int(1, lw.m.t_i64));
        lw.t_ret(lw.null_ptr());
    }
    lw.gfn_end(f, &pb[0]);
}
// the YIELDER installed in a handled operation's cell: hand the request to the driver, wait for the answer
fn void Low.lower_yielder(Low* lw, FnInfo* f)
{
    HndI* h = &lw.hnds[f.hnd]; usz j = f.arm_j; AirTyp* i64t = lw.m.t_i64; AirTyp* pu = lw.ptr(lw.m.t_u8);
    lw.gfn_begin(f, null);
    AirBinder*[MAXA] pb; Vx[MAXA] pv;
    for (usz i = 0; i < f.np; i++)
    {
        char* pnm = lw.fresh("a");
        pb[i] = air_ir::air_mk_binder(lw.a, pnm, f.pty[i], AMULT_UNR);
        pv[i] = lw.vref(pnm, f.pty[i]);
    }
    Vx frame = lw.coerce(pv[0], lw.ptr(h.frame));
    for (usz i = 0; i < h.np[j]; i++) { lw.store(lw.hfield(frame, h, h.f_arg[j] + i, f.pty[i + 1]).p, pv[i + 1]); }
    lw.store(lw.hfield(frame, h, h.f_op, i64t).p, lw.lit_int((long)j, i64t));
    // §11.7 multi-shot: a replay run re-enters the yielder for every perform
    // site. The captured site consumes the replayed answer and the computation
    // continues WITHOUT yielding; every other site asks for a handler as usual.
    Vx spv = lw.hfield(frame, h, h.f_site, i64t); Vx s0v = lw.load(spv.p, i64t);
    Vx s1v = lw.binop(ABIN_ADD, s0v, lw.lit_int(1, i64t));
    lw.store(spv.p, s1v);
    Vx rpv = lw.load(lw.hfield(frame, h, h.f_rp, i64t).p, i64t);
    usz ychk = lw.blk("rchk"); usz yld0 = lw.blk("ask");
    // t_cond's condition is bool in the low profile; the raw replay-pending
    // flag is i64 (0/1). Passing it raw made air_c refuse the module ("if
    // condition is not a bool") while still writing correct C -- rc=2 with a
    // working artifact, so every fiber-mode program failed exec runners.
    Vx replay = lw.binop(ABIN_NEQ, rpv, lw.lit_int(0, i64t));
    lw.t_cond(replay, ychk, yld0);
    lw.cur = ychk;
    Vx rsv = lw.load(lw.hfield(frame, h, h.f_rsite, i64t).p, i64t);
    Vx smatch = lw.binop(ABIN_EQ, s1v, rsv);
    usz ycons = lw.blk("replay"); usz yld = lw.blk("ask2");
    lw.t_cond(smatch, ycons, yld);
    lw.cur = yld; lw.t_jump0(yld0);
    lw.cur = ycons;
    lw.store(lw.hfield(frame, h, h.f_rp, i64t).p, lw.lit_int(0, i64t));
    if (lw.carries(f.ret)) { Vx rv = lw.load(lw.hfield(frame, h, h.f_rv[j], f.ret).p, f.ret); lw.t_ret(rv); } else { lw.t_ret(lw.unit()); }
    lw.cur = yld0;
    Vx gp = lw.hfield(frame, h, h.f_gen, i64t); Vx g0 = lw.load(gp.p, i64t);
    lw.store(gp.p, lw.binop(ABIN_ADD, g0, lw.lit_int(1, i64t)));
    Vx hq = lw.gptr(lw.hreq_global(), i64t); lw.store(hq.p, lw.lit_int((long)h.id, i64t));
    Vx[1] ya; ya[0] = lw.null_ptr(); lw.call_rt("__pride_fiber_yield", &ya[0], 1, pu);
    if (lw.carries(f.ret)) { Vx rv = lw.load(lw.hfield(frame, h, h.f_rv[j], f.ret).p, f.ret); lw.t_ret(rv); } else { lw.t_ret(lw.unit()); }
    lw.gfn_end(f, &pb[0]);
}
// the DRIVER: resume the fiber until it finishes or asks for something this handler answers
fn void Low.lower_drive(Low* lw, FnInfo* f)
{
    HndI* h = &lw.hnds[f.hnd]; AirTyp* th = h.th; AirTyp* pu = lw.ptr(lw.m.t_u8); AirTyp* i64t = lw.m.t_i64;
    lw.gfn_begin(f, null);
    AirBinder*[1] pb; char* pnm = lw.fresh("a");
    pb[0] = air_ir::air_mk_binder(lw.a, pnm, f.pty[0], AMULT_UNR);
    Vx frame = lw.vref(pnm, f.pty[0]);
    usz loop = lw.blk("dloop"); lw.t_jump0(loop); lw.cur = loop;
    for (usz j = 0; j < h.nops; j++)   // the handled operations answer through their yielders while the fiber runs
    {
        Vx fe = lw.coerce(frame, pu);
        Vx hv = lw.mk_hop(h.hty[j], air_ir::air_mk_var(lw.a, h.fy[j].name), fe.p, 1);
        Vx gp = lw.gptr(h.g[j], h.hty[j]); lw.store(gp.p, hv);
    }
    Vx fv = lw.load(lw.hfield(frame, h, h.f_fib, pu).p, pu);
    usz nenv = h.nops + (h.retarm != null ? (usz)1 : (usz)0);
    Vx te = lw.load(lw.hfield(frame, h, h.f_env[nenv], pu).p, pu);
    Vx[2] ra; ra[0] = fv; ra[1] = te; lw.call_rt("__pride_fiber_resume", &ra[0], 2, pu);
    for (usz j = 0; j < h.nops; j++)   // outside the handler again: what it displaced
    {
        Vx pvv = lw.load(lw.hfield(frame, h, j, h.hty[j]).p, h.hty[j]);
        Vx gp = lw.gptr(h.g[j], h.hty[j]); lw.store(gp.p, pvv);
    }
    Vx st = lw.load(lw.hfield(frame, h, h.f_st, i64t).p, i64t);
    Vx isdone = lw.binop(ABIN_NEQ, st, lw.lit_int(0, i64t));
    usz dn = lw.blk("fdone"); usz rq = lw.blk("freq");
    lw.t_cond(isdone, dn, rq);
    lw.cur = dn;
    {
        Vx up = lw.gptr(lw.unw_global(), i64t); Vx u = lw.load(up.p, i64t);
        Vx raised = lw.binop(ABIN_NEQ, u, lw.lit_int(0, i64t));
        usz ab = lw.blk("faborted"); usz ok = lw.blk("fok");
        lw.t_cond(raised, ab, ok);
        lw.cur = ab; lw.fib_release(frame, h); lw.t_ret(lw.zero_of(th));   // another handler's abort unwound the body: its caller continues unwinding
        lw.cur = ok; lw.fib_release(frame, h);
        Vx x = lw.carries(h.bt) ? lw.load(lw.hfield(frame, h, h.f_bres, h.bt).p, h.bt) : lw.unit();
        if (h.fret != null)
        {
            Vx re = lw.load(lw.hfield(frame, h, h.f_env[h.nops], pu).p, pu);
            Ins* ins = lw.push(I_CALL); if (ins == null) { return; }
            ins.name = lw.fresh("_r"); ins.a = air_ir::air_mk_var(lw.a, h.fret.name); ins.args[0] = re.p; ins.nargs = 1;
            if (lw.carries(h.bt)) { ins.args[1] = x.p; ins.nargs = 2; }
            Vx r = lw.vref(ins.name, th);
            lw.t_ret(r);
        }
        else { lw.t_ret(x); }
    }
    lw.cur = rq;
    Vx hr = lw.load(lw.gptr(lw.hreq_global(), i64t).p, i64t);
    Vx own = lw.binop(ABIN_EQ, hr, lw.lit_int((long)h.id, i64t));
    usz mine = lw.blk("fmine"); usz fwd = lw.blk("fforward");
    lw.t_cond(own, mine, fwd);
    lw.cur = fwd;   // a request for an outer handler: pass it up on our own fiber, then go on with the inner one
    { Vx[1] ya; ya[0] = lw.null_ptr(); lw.call_rt("__pride_fiber_yield", &ya[0], 1, pu); lw.t_jump0(loop); }
    lw.cur = mine;
    Vx opv = lw.load(lw.hfield(frame, h, h.f_op, i64t).p, i64t);
    for (usz j = 0; j < h.nops; j++)
    {
        usz bj = 0; usz nx = 0;
        if (j + 1 < h.nops)
        {
            Vx isj = lw.binop(ABIN_EQ, opv, lw.lit_int((long)j, i64t));
            bj = lw.blk("farm"); nx = lw.blk("fnext");
            lw.t_cond(isj, bj, nx); lw.cur = bj;
        }
        Vx ev = lw.load(lw.hfield(frame, h, h.f_env[j], pu).p, pu);
        // the arguments are loaded before the call (the frame is rewritten by a nested resume)
        Vx[MAXA] av;
        for (usz i = 0; i < h.np[j]; i++) { av[i] = lw.load(lw.hfield(frame, h, h.f_arg[j] + i, h.farm[j].pty[i + 1]).p, h.farm[j].pty[i + 1]); }
        Ins* ci = lw.push(I_CALL); if (ci == null) { return; }
        ci.name = lw.fresh("_r"); ci.a = air_ir::air_mk_var(lw.a, h.farm[j].name); ci.nargs = h.np[j] + 1; ci.args[0] = ev.p;
        for (usz i = 0; i < h.np[j]; i++) { ci.args[i + 1] = av[i].p; }
        Vx r = lw.vref(ci.name, th);
        lw.fib_release(frame, h);   // an arm that did not resume abandoned the computation
        lw.t_ret(r);
        if (j + 1 < h.nops) { lw.cur = nx; }
    }
    lw.gfn_end(f, &pb[0]);
}

fn void Low.lower_arm_fib(Low* lw, FnInfo* f)
{
    HndI* h = &lw.hnds[f.hnd]; Node* arm = f.decl; AirTyp* th = h.th;
    lw.gfn_begin(f, arm);
    AirBinder*[MAXA] pb; Vx[MAXA] pv;
    for (usz i = 0; i < f.np; i++)
    {
        char* pnm = lw.fresh("a");
        pb[i] = air_ir::air_mk_binder(lw.a, pnm, f.pty[i], AMULT_UNR);
        pv[i] = lw.vref(pnm, f.pty[i]);
    }
    Vx frame = lw.load_genv(f, h, pv[0]);
    Node* body = null;
    if (f.is_ret)
    {
        Node* rp = null; lw.ret_arm_parts(arm, &rp, &body);
        if (rp != null) { lw.pat(rp, f.np > 1 ? pv[1] : lw.unit(), NOBLK); }
    }
    else
    {
        Node*[8] pats; usz npat = 0; Node* kdecl = null; Node* bodyseq = null;
        usz nargs = h.np[f.arm_j];
        lw.arm_parts(arm, nargs, &pats[0], &npat, &kdecl, &body, &bodyseq);
        for (usz i = 0; i < nargs && i < npat; i++) { lw.pat(pats[i], pv[i + 1], NOBLK); }
        lw.arm.kdecl = kdecl; lw.arm.fib = true; lw.arm.frame = frame.p; lw.arm.hix = (usz)f.hnd; lw.arm.j = f.arm_j;
        lw.arm.opret = h.rty[f.arm_j]; lw.arm.th = th;
        Vx ks = lw.alloca_(lw.m.t_i64);
        Vx g0 = lw.load(lw.hfield(frame, h, h.f_gen, lw.m.t_i64).p, lw.m.t_i64);
        lw.store(ks.p, g0); lw.arm.kgen = ks.p;
        Vx kss = lw.alloca_(lw.m.t_i64);
        Vx ksv = lw.load(lw.hfield(frame, h, h.f_site, lw.m.t_i64).p, lw.m.t_i64);
        lw.store(kss.p, ksv); lw.arm.ksite = kss.p;
        lw.arm.on = true;
        if (bodyseq != null) { lw.expr(bodyseq, null); }
    }
    Vx bv = lw.unit();
    if (body == null) { lw.unsup(arm, "handler arm without a body"); }
    else { bv = lw.expr(body, th); }
    lw.arm.on = false; lw.arm.fib = false;
    if (lw.live())
    {
        if (lw.carries(th)) { Vx c = lw.coerce_arg(body, bv, th); lw.t_ret(c); } else { lw.t_ret(lw.unit()); }
    }
    lw.gfn_end(f, &pb[0]);
}
// the code of one handler arm: runs in the context OUTSIDE its handler (deep handlers)
fn void Low.lower_arm(Low* lw, FnInfo* f)
{
    Node* arm = f.decl; HndI* h = &lw.hnds[f.hnd];
    lw.cur_fn = f.name; lw.fn_errors = 0; lw.cur_node = arm;
    lw.nb = 0; lw.nvars = 0; lw.ntmps = 0; lw.nloops = 0; lw.nnames = 0; lw.tmpn = 0; lw.unchecked = 0; lw.nhx = 0;
    lw.ret_ty = f.ret; lw.ndefer = 0; lw.in_replay = false;
    usz entry = lw.blk("entry"); lw.cur = entry;
    AirBinder*[MAXA] pb; Vx[MAXA] pv;
    for (usz i = 0; i < f.np; i++)
    {
        char* pnm = lw.fresh("a");
        pb[i] = air_ir::air_mk_binder(lw.a, pnm, f.pty[i], AMULT_UNR);
        pv[i] = lw.vref(pnm, f.pty[i]);
    }
    Vx ep = lw.coerce(pv[0], lw.ptr(f.envty));
    for (usz i = 0; i < f.ncaps; i++)
    {
        Vx[2] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int((long)i, lw.m.t_i32);
        AirTyp* ft = f.caps[i].by_ref ? lw.ptr(f.caps[i].t) : f.caps[i].t;
        Vx g = lw.gep(ep.p, f.envty, &ix[0], 2, ft);
        Vx val = lw.load(g.p, ft);
        lw.bind_var(f.caps[i].decl, val.p, f.caps[i].t, f.caps[i].by_ref);
    }
    Vx frame;
    {
        Vx[2] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int((long)f.ncaps, lw.m.t_i32);
        Vx g = lw.gep(ep.p, f.envty, &ix[0], 2, lw.ptr(h.frame));
        frame = lw.load(g.p, lw.ptr(h.frame));
    }
    // run in the handler's outer context: install what the handle displaced, remember what is installed now
    Vx[16] saved;
    for (usz j = 0; j < h.nops; j++)
    {
        Vx gp = lw.gptr(h.g[j], h.hty[j]);
        saved[j] = lw.load(gp.p, h.hty[j]);
        Vx[2] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int((long)j, lw.m.t_i32);
        Vx slotp = lw.gep(frame.p, h.frame, &ix[0], 2, h.hty[j]);
        Vx prev = lw.load(slotp.p, h.hty[j]);
        lw.store(gp.p, prev);
    }
    // payload and continuation binders
    usz nargs = f.np - 1; Node*[8] pats; usz npat = 0; Node* body = null; Node* bodyseq = null;
    for (usz i = 0; i < arm.child_count; i++)
    {
        Node* c = arm.children[i]; if (c == null) { continue; }
        if (c.kind == Nk.N_MODULE_PATH || c.kind == Nk.N_EXPR_PATH) { continue; }
        if (pfront_core::is_pattern(c.kind)) { if (npat < 8) { pats[npat] = c; npat++; } continue; }
        if (body != null) { bodyseq = body; }
        body = c;
    }
    Node* kdecl = null;
    if (npat > nargs) { kdecl = pats[npat - 1]; }
    for (usz i = 0; i < nargs && i < npat; i++) { lw.pat(pats[i], pv[i + 1], NOBLK); }
    if (nargs == 1 && npat == 0) { }
    lw.arm.on = true; lw.arm.kdecl = kdecl; lw.arm.opret = f.ret; lw.arm.th = h.th;
    lw.arm.flag = lw.alloca_(lw.m.t_i64).p;
    lw.store(lw.arm.flag, lw.lit_int(0, lw.m.t_i64));
    lw.arm.rv = lw.carries(f.ret) ? lw.alloca_(f.ret).p : null;
    Vx bv = lw.unit();
    if (body == null) { lw.unsup(arm, "handler arm without a body"); }
    else if (!lw.tail_ok(body, kdecl, true)) { lw.unsup(arm, "resume that is not in tail position of the handler arm (needs continuations)"); }
    else { if (bodyseq != null) { lw.expr(bodyseq, null); } bv = lw.expr(body, h.th); }
    lw.arm.on = false;
    if (lw.live())
    {
        for (usz j = 0; j < h.nops; j++) { Vx gp = lw.gptr(h.g[j], h.hty[j]); lw.store(gp.p, saved[j]); }
        Vx fl = lw.load(lw.arm.flag, lw.m.t_i64);
        Vx resumed = lw.binop(ABIN_NEQ, fl, lw.lit_int(0, lw.m.t_i64));
        usz rb = lw.blk("resumed"); usz ab = lw.blk("aborted");
        lw.t_cond(resumed, rb, ab);
        lw.cur = rb;
        if (lw.carries(f.ret)) { Vx r = lw.load(lw.arm.rv, f.ret); lw.t_ret(r); } else { lw.t_ret(lw.unit()); }
        lw.cur = ab;
        if (lw.carries(h.th))
        {
            Vx c = lw.coerce_arg(body, bv, h.th);
            Vx[2] ix; ix[0] = lw.lit_int(0, lw.m.t_i64); ix[1] = lw.lit_int((long)h.nops, lw.m.t_i32);
            Vx rp = lw.gep(frame.p, h.frame, &ix[0], 2, h.th);
            lw.store(rp.p, c);
        }
        Vx up = lw.gptr(lw.unw_global(), lw.m.t_i64);
        lw.store(up.p, lw.lit_int((long)h.id, lw.m.t_i64));
        lw.t_ret(lw.zero_of(f.ret));
    }
    if (lw.fn_errors > 0) { lw.fail_fn++; return; }
    AirDecl* ad = air_ir::air_mk_decl(lw.a, ADECL_DEF, f.name);
    ad.is_pub = false;   // generated (lambda, adapter, handler arm): only referenced from inside the module
    for (usz i = 0; i < f.np; i++) { ad.add_param(pb[i]); }
    ad.ret_ty = f.ret; ad.def_body = lw.assemble();
    lw.m.add_decl(ad); lw.fns_ok++;
}

fn void Low.lower_const(Low* lw, FnInfo* f)
{
    // Per-function state must be reset exactly as lower_fn does it. Without the
    // block list reset, a const lowered after another function reused that
    // function's blocks and emitted a body calling itself.
    lw.nb = 0; lw.nvars = 0; lw.ntmps = 0; lw.nloops = 0; lw.nhx = 0; lw.arm.on = false; lw.nnames = 0; lw.tmpn = 0; lw.nlexh = 0; lw.unchecked = 0;
    usz b = lw.blk("entry");
    lw.cur = b; lw.cur_fn = f.name;
    lw.fn_errors = 0; lw.ret_ty = f.ret; lw.ndefer = 0; lw.in_replay = false;
    f.lowering_const = true;
    Vx v = f.const_value != null ? lw.expr(f.const_value, f.ret) : lw.unit();
    f.lowering_const = false;
    if (lw.fn_errors > 0) { lw.fail_fn++; return; }
    v = lw.coerce_arg(f.const_value, v, f.ret);
    lw.t_ret(v);
    AirDecl* ad = air_ir::air_mk_decl(lw.a, ADECL_DEF, f.name);
    ad.is_pub = true; ad.ret_ty = f.ret; ad.def_body = lw.assemble();
    lw.m.add_decl(ad);
    lw.fns_ok++;
}

fn void Low.lower_fn(Low* lw, FnInfo* f)
{
    // A named constant lowers like a zero-argument definition whose body is the
    // value: `fn K : u64 = 7u64` becomes `def K() : u64 = ret 7`. Callers refer to
    // it by name through fn_by_name, so no special call-site handling is needed.
    if (f.is_const) { lw.lower_const(f); return; }
    usz decl_start = lw.m.decl_count;
    lw.nlit = 0; lw.lit_final = false;
    for (int att = 0; att < 6; att++)
    {
        lw.lit_retry = false; usz nfn0 = lw.nfn; int fb = lw.fail_fn; int e0 = lw.errors;
        if (att == 5) { lw.lit_final = true; }
        lw.lower_fn1(f);
        if (!lw.lit_retry) { break; }
        lw.fail_fn = fb; lw.errors = e0;   // the discarded attempt is no failure; the lambdas / arms it created are rebuilt by the next one
        for (usz k = nfn0; k < lw.nfn; k++) { if (lw.fns[k].is_lam) { lw.fns[k].queued = false; } }
    }
    if (lw.posttest_count > 0)
    {
        for (usz di = lw.m.decl_count; di > decl_start; di--)
        {
            AirDecl* ad = lw.m.decls[di - 1];
            if (ad != null && ad.tag == ADECL_DEF && seq(ad.name, f.name))
            {
                air_ir::air_add_attr(ad, lw.dup("posttest"), null, (long)lw.posttest_count, true);
                break;
            }
        }
    }
    lw.lit_final = false;
}
fn void Low.lower_fn1(Low* lw, FnInfo* f)
{
    lw.posttest_count = 0;
    if (f.is_thk) { lw.lower_thunk(f); return; }
    if (f.is_yld) { lw.lower_yielder(f); return; }
    if (f.is_drv) { lw.lower_drive(f); return; }
    if (f.is_arm && lw.hnds[f.hnd].fib) { lw.lower_arm_fib(f); return; }
    if (f.is_arm) { lw.lower_arm(f); return; }
    if (f.is_lam) { lw.lower_lambda(f); return; }
    if (f.is_ind) { lw.lower_ind(f); return; }
    if (f.is_adapt) { lw.lower_adapter(f); return; }
    if (f.is_dyn) { lw.lower_dynthunk(f); return; }
    Node* d = f.decl;
    lw.ntsub = 0; for (usz j = 0; j < f.nts; j++) { lw.tsub_push(f.ts[j].tp, f.ts[j].t); }
    lw.cur_fn = f.name; lw.fn_errors = 0; lw.cur_node = d;
    lw.nb = 0; lw.nvars = 0; lw.ntmps = 0; lw.nloops = 0; lw.nhx = 0; lw.arm.on = false; lw.nnames = 0; lw.tmpn = 0; lw.nlexh = 0;
    lw.ret_ty = f.ret; lw.ndefer = 0; lw.in_replay = false;
    usz entry = lw.blk("entry");
    lw.cur = entry;
    lw.norm_modfields(d, 0);
    lw.scan_defers(d, d);
    // parameters
    AirBinder*[MAXA] pb;
    Vx[MAXA] pv;
    for (usz i = 0; i < f.np; i++)
    {
        char* pnm = lw.fresh("a");
        pb[i] = air_ir::air_mk_binder(lw.a, pnm, f.pty[i], AMULT_UNR);
        pv[i] = lw.vref(pnm, f.pty[i]);
    }
    // Clauses are collected first, then lowered: sized to the function. This
    // used to be `Node*[256]` with a silent `narms < 256` drop, so `fn pick
    // |1..300` lowered 256 clauses, reported no error, and produced an
    // artifact that looked well-formed. It then became a loud refusal at 256,
    // but a function with more clauses than that is legal -- and the reader
    // accepts whatever any producer writes -- so the list grows and the only
    // limit left is memory.
    usz nclauses = 0;
    for (usz i = 0; i < d.child_count; i++)
    {
        Node* c = d.children[i];
        if (c != null && c.kind == Nk.N_CLAUSE) { nclauses++; }
    }
    Node** arms = (Node**)malloc( (sz)((nclauses + 1) * Node*::size) );
    if (arms == null) { lw.err(null, "out of memory collecting function clauses", null); return; }
    usz narms = 0;
    for (usz i = 0; i < d.child_count; i++)
    {
        Node* c = d.children[i]; if (c == null) { continue; }
        if (c.kind != Nk.N_CLAUSE) { continue; }
        arms[narms] = c; narms++;
    }
    Vx rv = lw.unit();
    if (narms == 0 && lw.is_brace_fn(d))
    {
        usz pi = 0; Node* body = null;
        for (usz i = 0; i < d.child_count; i++)
        {
            Node* c = d.children[i]; if (c == null) { continue; }
            if (c.kind == Nk.N_DECL_PARAM)
            {
                Node* pat = c.child_count > 0 ? c.children[0] : null;
                if (pat != null && pat.kind == Nk.N_PAT_WILDCARD && c.type_ann == null && pat.type_ann == null) { continue; }
                if (pi < f.np && pat != null) { lw.pat(pat, pv[pi], NOBLK); }
                pi++;
            }
            else if (c.kind == Nk.N_BLOCK || pfront_core::is_expr(c.kind)) { body = c; }
        }
        if (body == null) { lw.unsup(d, "function without a body"); }
        else { rv = lw.expr(body, f.ret); lw.finish_ret(rv, d); }
    }
    else if (narms == 0) { lw.unsup(d, "function without clauses"); }
    else
    {
        // a single irrefutable clause binds names directly; several clauses are an arm chain.
        // A one-parameter fn whose clauses are string literals (>= 3, no guards) gets the
        // two-level dispatch first -- the same shape rule as the scalar switch, which the
        // fn-clause path likewise shares through arms.
        bool strsw_done = false;
        if (narms >= 3 && f.np == 1 && pv[0].t != null && lw.is_str_t(pv[0].t))
        {
            rv = lw.try_str_switch(arms, narms, &pv[0], f.ret);
            strsw_done = rv.t != null || lw.fn_errors > 0;   // the dispatch claims the shape, or the lower already failed
        }
        if (!strsw_done) { rv = lw.arms(arms, narms, &pv[0], f.np, f.ret, true); }
        lw.finish_ret(rv, d);
    }
    free((void*)arms);
    if (lw.live() && lw.fn_errors == 0) { lw.t_end(T_TRAP); }
    if (lw.fn_errors > 0) { lw.fail_fn++; return; }
    AirDecl* ad = air_ir::air_mk_decl(lw.a, ADECL_DEF, f.name);
    ad.is_pub = lw.visible(d, f.name);
    lw.copy_attrs(ad, d);
    for (usz i = 0; i < f.np; i++) { ad.add_param(pb[i]); }
    ad.ret_ty = f.ret;
    ad.def_body = lw.assemble();
    lw.m.add_decl(ad);
    lw.fns_ok++;
}

fn AirCmd* Low.blk_cmd(Low* lw, Blk* b)
{
    AirCmd* c = null;
    switch (b.tk)
    {
        case T_RET: { c = air_ir::air_new_AirCmd(lw.a); c.tag = ACMD_RET; c.prd = b.tp; break; }
        case T_JUMP: { c = air_ir::air_mk_jump(lw.a, lw.blks[b.t1].name, &b.jargs[0], b.nj); break; }
        case T_COND:
            c = air_ir::air_mk_if(lw.a, b.tp, air_ir::air_mk_jump0(lw.a, lw.blks[b.t1].name), air_ir::air_mk_jump0(lw.a, lw.blks[b.t2].name)); break;
        case T_TRAP: c = air_ir::air_mk_trap(lw.a); break;
        case T_SWITCH:
        {
            // nsw + 1 (the wildcard default), sized to the dispatch: the old
            // [33] buffer and `nb < 33` guard silently stopped at 32 cases.
            AirBranch** bs = (AirBranch**)malloc( (sz)((b.nsw + 2) * AirBranch*::size) );
            if (bs == null) { lw.err(null, "out of memory emitting a switch", null); break; }
            usz nb = 0;
            for (usz i = 0; i < b.nsw; i++)
            {
                AirPat* p = air_ir::air_mk_pat_int(lw.a, b.swvals[i]);
                if (b.swvals[i] < -2147483648L || b.swvals[i] > 2147483647L) { p = null; }   // out of int range: refuse this dispatch
                if (p == null) { c = air_ir::air_mk_ub(lw.a, null); break; }
                bs[nb] = air_ir::air_mk_branch(lw.a, p, air_ir::air_mk_jump0(lw.a, lw.blks[b.swto[i]].name)); nb++;
            }
            if (c != null) { free((void*)bs); break; }
            bs[nb] = air_ir::air_mk_branch(lw.a, air_ir::air_mk_pat_wild(lw.a), air_ir::air_mk_jump0(lw.a, lw.blks[b.swdef].name));
            nb++;
            c = air_ir::air_mk_match(lw.a, b.tp, bs, nb);
            c.dense_switch = b.swdense;
            free((void*)bs);
            break;
        }
        default: c = air_ir::air_mk_ub(lw.a, null); break;
    }
    for (usz ii = b.ni; ii > 0; ii--)
    {
        Ins* i = &b.ins[ii - 1];
        switch (i.k)
        {
            case I_LET: c = air_ir::air_mk_let(lw.a, i.name, i.a, c); break;
            case I_STORE:
            {
                AirCmd* s = air_ir::air_new_AirCmd(lw.a); s.tag = ACMD_STORE; s.add_prd(i.a); s.add_prd(i.b); s.vol = i.vol;
                c = air_ir::air_mk_seq(lw.a, s, c); break;
            }
            case I_ATOMIC:
            {
                AirCmd* s = air_ir::air_new_AirCmd(lw.a); s.tag = ACMD_ATOMIC; s.prd = i.args[0];
                for (usz j = 1; j < i.nargs; j++) { s.add_prd(i.args[j]); }
                s.atomic_op = i.aop; s.atomic_order = i.aord;
                s.cns = air_ir::air_mk_comu_cns(lw.a, i.name, c); c = s; break;
            }
            case I_FENCE:
            {
                AirCmd* s = air_ir::air_new_AirCmd(lw.a); s.tag = ACMD_FENCE; s.atomic_order = i.aord;
                c = air_ir::air_mk_seq(lw.a, s, c); break;
            }
            case I_ASM:
            {
                AirCmd* s = air_ir::air_new_AirCmd(lw.a); s.tag = ACMD_ASM;
                for (usz j = 0; j < i.nargs; j++) { s.add_prd(i.args[j]); }
                s.asm_text = i.text; s.asm_cons = i.cons; s.asm_ret = i.rty; s.asm_dialect = i.dialect;
                s.cns = air_ir::air_mk_comu_cns(lw.a, i.name, c); c = s; break;
            }
            case I_CALL:
                c = air_ir::air_mk_cut(lw.a, i.a, air_ir::air_mk_call(lw.a, &i.args[0], i.nargs, air_ir::air_mk_comu_cns(lw.a, i.name, c))); break;
            case I_FIELD:
            {
                AirCns* k = air_ir::air_mk_field_cns(lw.a, i.fld, air_ir::air_mk_comu_cns(lw.a, i.name, c)); k.idx = i.idx;
                c = air_ir::air_mk_cut(lw.a, i.a, k); break;
            }
            case I_PROJ:
                c = air_ir::air_mk_cut(lw.a, i.a, air_ir::air_mk_proj(lw.a, i.idx, air_ir::air_mk_comu_cns(lw.a, i.name, c))); break;
            case I_SYS:
            {
                AirCmd* s = air_ir::air_new_AirCmd(lw.a); s.tag = ACMD_SYSCALL; s.prd = i.args[0];
                for (usz j = 1; j < i.nargs; j++) { s.add_prd(i.args[j]); }
                s.cns = air_ir::air_mk_comu_cns(lw.a, i.name, c); c = s; break;
            }
        }
    }
    return c;
}

fn AirCmd* Low.assemble(Low* lw)
{
    AirCmd* spine = lw.blk_cmd(&lw.blks[0]);
    for (usz bi = lw.nb; bi > 1; bi--)
    {
        Blk* b = &lw.blks[bi - 1];
        if (b.npred == 0) { continue; }
        AirBinder*[8] ps;
        for (usz i = 0; i < b.np; i++) { ps[i] = air_ir::air_mk_binder(lw.a, b.pnames[i], b.ptys[i], AMULT_UNR); }
        AirCmd* lb = air_ir::air_mk_label(lw.a, b.name, &ps[0], b.np, lw.blk_cmd(b));
        spine = air_ir::air_mk_seq(lw.a, lb, spine);
    }
    return spine;
}

fn Node* find_main(Node* root, pfront_core::Interner* it)
{
    if (root == null) { return null; }
    for (usz i = 0; i < root.child_count; i++)
    {
        Node* c = root.children[i];
        if (c == null || c.kind != Nk.N_DECL_FN) { continue; }
        char* nm = air_lower::node_text(c, it);
        if (nm != null && seq(nm, "main")) { return c; }
    }
    return null;
}

// does the declaration carry `#name`?
// Visible to the linker: `pub`, `main`, `_start`, `#export`, `#used`, `#section` (a linker script names it), `#naked`, interrupt handlers and
// externs. Everything else is only referenced from inside the module: `emit-ll --internalize` gives it `internal` linkage.
// (A function or global that only assembly text names must be `pub` or `#used`.)
fn bool Low.visible(Low* lw, Node* d, char* name)
{
    if ((d.flags & pfront_core::NF_PUB) != 0) { return true; }
    if (lw.lib_root != null && d.parent == lw.lib_root) { return true; }   // a library exports the top level of its module
    if (name != null && (seq(name, "main") || seq(name, "_start"))) { return true; }
    return node_has_attr(d, "export") || node_has_attr(d, "used") || node_has_attr(d, "section") || node_has_attr(d, "naked") || node_has_attr(d, "callconv");
}
fn bool node_has_attr(Node* d, char* want)
{
    char* an; usz anl; char* aa; usz aal; bool ais;
    for (usz k = 0; pfront_core::attr_at(d, k, &an, &anl, &aa, &aal, &ais); k++)
    {
        usz wl = 0; while (want[wl] != 0) { wl++; }
        if (anl != wl) { continue; }
        bool same = true; for (usz i = 0; i < wl; i++) { if (an[i] != want[i]) { same = false; } }
        if (same) { return true; }
    }
    return false;
}
// emit_low_program -- lower the program reachable from `main` to FILE.low.air.
// Returns the number of lowering errors (0 = a .air was written), or -1/-2 on setup failure.
fn int emit_low_program(Node** roots, usz root_count, Node* entry_root, pfront_core::Interner* it, char* src_path, char* out_path)
{
    if (roots == null || root_count == 0) { return -2; }
    char* ovr = getenv("PFRONT_LOW_OUT");   // tests: keep the artifact out of the source tree
    if (ovr != null && ovr[0] != 0) { out_path = ovr; }
    AirArena arena;
    if (!arena.init()) { return -2; }
    AirModule mod;
    if (!mod.init(&arena, "Main", src_path)) { arena.destroy(); return -2; }
    mod.low = true;
    Low lw;
    lw.lib_root = null;
    lw.a = &arena; lw.m = &mod; lw.it = it; lw.roots = roots; lw.nroots = root_count;
    for (usz r = 0; r < root_count; r++) { for (usz i = 0; roots[r] != null && i < roots[r].child_count; i++) { Node* c = roots[r].children[i]; if (c != null && c.kind == Nk.N_DECL_EFFECT) { lw.eff_on = true; } } }
    lw.fns = (FnInfo*)calloc(MAXFN, (usz)(FnInfo::size) ); lw.nfn = 0; lw.done_fn = 0;
    lw.sts = (StInfo*)calloc(MAXST, (usz)(StInfo::size) ); lw.nst = 0;
    lw.gls = (GlInfo*)calloc(MAXGL, (usz)(GlInfo::size) ); lw.ngl = 0;
    lw.blks = (Blk*)calloc(MAXBLK, (usz)(Blk::size) ); lw.nb = 0;
    lw.vars = (VarB*)calloc(MAXVAR, (usz)(VarB::size) ); lw.nvars = 0;
    lw.ntmps = 0;
    lw.names = (char**)calloc(MAXNM, 8); lw.nnames = 0;
    lw.nfat = 0; lw.unchecked = 0; lw.nuni = 0;
    lw.ens = (Enm*)calloc(256, (usz)(Enm::size) ); lw.nen = 0;
    lw.clos = (CloI*)calloc(128, (usz)(CloI::size) ); lw.nclo = 0; lw.nlam = 0;
    lw.errors = 0; lw.fn_errors = 0; lw.fns_ok = 0; lw.fail_fn = 0; lw.cur = NOBLK;
    lw.audit = air_audit::enabled();
    Node* mn = null;
    for (usz i = 0; i < root_count && mn == null; i++) { mn = find_main(roots[i], it); }
    if (mn != null)
    {
        lw.entry_decl = mn;
        lw.cur_fn = "main";
        FnInfo* mf = lw.fn_for(mn);
        if (mf == null) { arena.destroy(); return lw.errors > 0 ? lw.errors : 1; }
        lw.queue(mf);
    }
    else
    {
        // a library: every non-generic function of the entry module is a root
        Node* er = entry_root != null ? entry_root : roots[0];
        lw.lib_root = er;
        usz nroots_q = 0;
        for (usz i = 0; i < er.child_count; i++)
        {
            Node* c = er.children[i];
            if (c == null || c.kind != Nk.N_DECL_FN) { continue; }
            Node*[MAXTP] tpq; if (lw.typarams(c, &tpq[0]) > 0) { continue; }   // generics are instantiated by their callers
            lw.cur_fn = lw.text(c);
            FnInfo* fq = lw.fn_for(c);
            if (fq != null) { lw.queue(fq); nroots_q++; }
        }
        if (nroots_q == 0) { printf("air-low: note: no function to lower (constants only); writing an empty library module\n"); }
    }
    // `#used` globals are kept although no Pride code names them (assembly does: a GDT, a stack, a vector table)
    {
        Node* er2 = entry_root != null ? entry_root : roots[0];
        for (usz i = 0; i < er2.child_count; i++)
        {
            Node* c = er2.children[i];
            if (c == null || (c.kind != Nk.N_DECL_STATIC && c.kind != Nk.N_DECL_LET) || !node_has_attr(c, "used")) { continue; }
            lw.cur_fn = lw.text(c); lw.global_for(c);
        }
    }
    // worklist: functions are lowered as they are first referenced
    bool progress = true;
    while (progress)
    {
        progress = false;
        for (usz i = 0; i < lw.nfn; i++)
        {
            FnInfo* f = &lw.fns[i];
            if (!f.queued) { continue; }
            f.queued = false; progress = true;
            if (f.ext)
            {
                bool dup_decl = false;   // two source declarations of one C symbol: one declaration
                for (usz di = 0; di < lw.m.decl_count; di++) { AirDecl* od = lw.m.decls[di]; if (od != null && od.tag == ADECL_DECLARE && seq(od.name, f.name)) { dup_decl = true; } }
                if (dup_decl) { continue; }
                AirDecl* ad = air_ir::air_mk_decl(lw.a, ADECL_DECLARE, f.name);
                ad.is_extern = true; ad.ret_ty = f.ret; ad.is_varargs = f.variadic;
                for (usz k = 0; k < f.np; k++) { ad.add_param(air_ir::air_mk_binder(lw.a, lw.dup("_"), f.pty[k], AMULT_UNR)); }
                lw.m.add_decl(ad);
                continue;
            }
            lw.lower_fn(f);
        }
    }
    // An exhausted arena means nodes were never built. The flag was set and
    // nobody looked at it: the write below could then either emit a tree with
    // holes or report an incidental "null declaration" that says nothing about
    // the cause. Check it first so the diagnostic names the real failure, and
    // never write a .air built from a truncated tree.
    if (arena.oom && lw.errors == 0) { lw.errors = lw.errors + 1; }
    int errs = lw.errors;
    if (errs == 0)
    {
        int w = air_write::write_module(&mod, out_path);
        if (w != 0) { printf("air-low: %d writer error(s)\n", w); errs = w; }
        else
        {
            printf("air-low: %d function(s) lowered -> %s\n", lw.fns_ok, out_path);
            if (lw.unroll_trip > 0) { printf("air-low:   %llu trip(s) inlined by static-range for unrolling\n", (ulong)lw.unroll_trip); }
            if (lw.n_hnd_sites > 0)
            {
                printf("air-low:   handles: %d site(s): %d inert elided, %d direct lexical dispatch(es), %d cell dispatch(es), %d on fibers; cps flags: %d checked, %d disagree\n",
                       (int)lw.n_hnd_sites, (int)lw.n_hnd_inert, (int)lw.n_hnd_direct, (int)lw.n_hnd_cell, (int)lw.n_hnd_fiber, (int)lw.n_hnd_agree, (int)lw.n_hnd_disagree);
            }
        }
    }
    else { printf("air-low: %d error(s) in %d function(s); no .air written\n", errs, lw.fail_fn); }
    // The audit answers "did every source construct reach AIR?". It walks the same
    // roots the lowerer was given and reports the outermost node of any subtree the
    // live lowerer never marked -- the silent-drop class, measured rather than argued.
    if (lw.audit)
    {
        // Only the roots handed to the lowerer are candidates: a library module is
        // not lowered unless something in it is reachable, so reporting its contents
        // as "unlowered" would be noise. The entry file is the one being compiled.
        Node* are = entry_root != null ? entry_root : roots[0];
        air_audit::report_low(are, src_path, 0);
    }
    if (arena.oom) { printf("air-low: AIR arena exhausted (out of memory): %d slabs, %zu bytes; no .air written\n", (int)arena.slab_count, arena.bytes_used); }
    arena.destroy();
    return errs;
}
