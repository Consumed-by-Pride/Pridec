// ============================================================================
// air4_llvm.c3 — AIR 4 → LLVM (bitcode) backend, on the LLVM C API.
// ----------------------------------------------------------------------------
// This module lowers the verified in-memory AIR model straight into LLVM's
// own object model through the LLVM C API (LLVM 23.1.8), and publishes the
// result with LLVMWriteBitcodeToFile. There is no textual LLVM IR anywhere
// in this path: every instruction, block, phi, constant and global is a real
// LLVM object the moment the builder emits it, and the bitcode that lands on
// disk is whatever those objects serialize to — nothing re-parsed, nothing
// translated through a middle format.
//
// The discipline is the same one the textual slice pinned: a fact AIR does
// not carry is never invented.
//
//   * add/sub/mul are PLAIN Add/Sub/Mul (AIR semantics wrap and mask;
//     inventing `nsw` would be a guess). The future flags slice carries the
//     front end's overflow proofs as `nsw`/`nuw`/`exact`.
//   * shifts follow AIR's saturation exactly: a literal amount below the
//     width lowers bare; a literal at or past the width folds to its value
//     (0, or the sign fill for ashr — the sign fill of a non-literal x is
//     `ashr x, w-1`, which needs no guard); a NON-literal amount lowers
//     guarded — `icmp ult` against the width plus a `select` — because
//     LLVM's unguarded shift past the width is poison and AIR says 0/fill.
//   * comparisons are `icmp eq/ult/slt`; the float family is `fcmp
//     oeq/olt/ole`; fdiv is plain FDiv (no fast-math flags — none are
//     proven yet).
//   * memory: load/store at the ABI-default alignment (no invented `align`;
//     the alignment-facts slice writes what the front end knows), vload/
//     vstore as `volatile` (spec: observable, no forwarding), addr as an
//     i8 `getelementptr` WITHOUT `inbounds` (AIR has no proof), stack as
//     `alloca` of bytes with the byte count zero-extended to i64.
//   * fnptr/gptr are substituted at their use sites (a function IS the
//     pointer under opaque pointers); a store's result binding substitutes
//     to the stored operand (LLVM's store is void; AIR's returns the value).
//   * joins become labeled basic blocks with `phi` nodes for their
//     parameters: AIR 4 is already SSA (one binding per name, no shadowing),
//     so the mapping is direct — every `jump ^k(a, b)` is a `br` and one
//     phi entry per predecessor. Phis are wired in a post-pass once the
//     liveness sweep has decided which predecessor edges survive: dead
//     blocks' contents are replaced by `unreachable` (a phi needs an entry),
//     transitively.
//   * module shape: `internal` linkage on every non-`pub` def and global
//     (real information — it licenses LLVM to delete and devirtualise),
//     default linkage on `pub`; externs are declarations (variadic ones
//     with `...`); byte blobs are `[N x i8]` string constants with every
//     byte carried exactly (LLVM escapes them in textual form itself).
//
// asm is REFUSED with a named diagnostic: AIR's constraint model
// (`outputs : inputs`) is not LLVM's (`outputs`, `inputs`) and a mechanical
// rewrite would guess. Refusing is honest; a constraint-translating slice
// lands later. Narrow vararg call arguments are zero-extended to i32 (C
// ABI promotion without a signedness fact — the signedness slice fixes the
// sign when the front end carries one).
//
// The gate is real LLVM and nothing else: tests/pfront/air4/llvm.py runs
// `opt -verify-each` over the whole corpus and `llvm-dis` for the probe
// assertions. Nothing ships that LLVM itself refuses.
// ============================================================================

module air4_llvm;

import air4_read;

// ── LLVM C API (LLVM 23.1.8, opaque pointer refs) ───────────────────────────

alias LVal  = void*;   // LLVMValueRef
alias LTy  = void*;   // LLVMTypeRef
alias LBuilder  = void*;   // LLVMBuilderRef
alias LModule  = void*;   // LLVMModuleRef
alias LCtx  = void*;   // LLVMContextRef
alias LBlock = void*;   // LLVMBasicBlockRef

extern fn LCtx  llvm_context_create() @cname("LLVMContextCreate");
extern fn void llvm_context_dispose(LCtx c) @cname("LLVMContextDispose");
extern fn LModule  llvm_module_create(char* name, LCtx c) @cname("LLVMModuleCreateWithNameInContext");
extern fn void llvm_dispose_module(LModule m) @cname("LLVMDisposeModule");
extern fn void llvm_set_module_identifier(LModule m, char* ident, usz n) @cname("LLVMSetModuleIdentifier");
extern fn void llvm_set_source_filename(LModule m, char* name, usz n) @cname("LLVMSetSourceFileName");

extern fn LTy  llvm_int_type(LCtx c, uint w) @cname("LLVMIntTypeInContext");
extern fn LTy  llvm_float_type(LCtx c) @cname("LLVMFloatTypeInContext");
extern fn LTy  llvm_double_type(LCtx c) @cname("LLVMDoubleTypeInContext");
extern fn LTy  llvm_pointer_type(LCtx c, uint addrspace) @cname("LLVMPointerTypeInContext");
extern fn LTy  llvm_array_type2(LTy elem, ulong count) @cname("LLVMArrayType2");
extern fn LTy  llvm_function_type(LTy ret, LTy* params, uint n, int is_vararg) @cname("LLVMFunctionType");

extern fn LVal  llvm_add_function(LModule m, char* name, LTy fnty) @cname("LLVMAddFunction");
extern fn LVal  llvm_get_named_function(LModule m, char* name) @cname("LLVMGetNamedFunction");
extern fn LVal  llvm_get_named_global(LModule m, char* name) @cname("LLVMGetNamedGlobal");
extern fn LVal  llvm_add_global(LModule m, LTy ty, char* name) @cname("LLVMAddGlobal");
extern fn void llvm_set_initializer(LVal gv, LVal init) @cname("LLVMSetInitializer");
extern fn void llvm_set_linkage(LVal gv, int linkage) @cname("LLVMSetLinkage");
extern fn LVal  llvm_get_param(LVal func, uint i) @cname("LLVMGetParam");
extern fn void llvm_set_value_name2(LVal v, char* name, usz n) @cname("LLVMSetValueName2");
extern fn LBlock llvm_append_block(LCtx c, LVal func, char* name) @cname("LLVMAppendBasicBlockInContext");
extern fn void llvm_delete_instruction(LVal inst) @cname("LLVMDeleteInstruction");

extern fn LBuilder  llvm_create_builder(LCtx c) @cname("LLVMCreateBuilderInContext");
extern fn void llvm_dispose_builder(LBuilder b) @cname("LLVMDisposeBuilder");
extern fn void llvm_position_at_end(LBuilder b, LBlock bb) @cname("LLVMPositionBuilderAtEnd");

extern fn LVal  llvm_build_add(LBuilder b, LVal l, LVal r, char* name) @cname("LLVMBuildAdd");
extern fn LVal  llvm_build_sub(LBuilder b, LVal l, LVal r, char* name) @cname("LLVMBuildSub");
extern fn LVal  llvm_build_mul(LBuilder b, LVal l, LVal r, char* name) @cname("LLVMBuildMul");
extern fn LVal  llvm_build_and(LBuilder b, LVal l, LVal r, char* name) @cname("LLVMBuildAnd");
extern fn LVal  llvm_build_or(LBuilder b, LVal l, LVal r, char* name) @cname("LLVMBuildOr");
extern fn LVal  llvm_build_xor(LBuilder b, LVal l, LVal r, char* name) @cname("LLVMBuildXor");
extern fn LVal  llvm_build_shl(LBuilder b, LVal l, LVal r, char* name) @cname("LLVMBuildShl");
extern fn LVal  llvm_build_lshr(LBuilder b, LVal l, LVal r, char* name) @cname("LLVMBuildLShr");
extern fn LVal  llvm_build_ashr(LBuilder b, LVal l, LVal r, char* name) @cname("LLVMBuildAShr");
extern fn LVal  llvm_build_fadd(LBuilder b, LVal l, LVal r, char* name) @cname("LLVMBuildFAdd");
extern fn LVal  llvm_build_fsub(LBuilder b, LVal l, LVal r, char* name) @cname("LLVMBuildFSub");
extern fn LVal  llvm_build_fmul(LBuilder b, LVal l, LVal r, char* name) @cname("LLVMBuildFMul");
extern fn LVal  llvm_build_fdiv(LBuilder b, LVal l, LVal r, char* name) @cname("LLVMBuildFDiv");
extern fn LVal  llvm_build_icmp(LBuilder b, int pred, LVal l, LVal r, char* name) @cname("LLVMBuildICmp");
extern fn LVal  llvm_build_fcmp(LBuilder b, int pred, LVal l, LVal r, char* name) @cname("LLVMBuildFCmp");
extern fn LVal  llvm_build_select(LBuilder b, LVal cond, LVal then, LVal else_, char* name) @cname("LLVMBuildSelect");

extern fn LVal  llvm_build_trunc(LBuilder b, LVal v, LTy ty, char* name) @cname("LLVMBuildTrunc");
extern fn LVal  llvm_build_zext(LBuilder b, LVal v, LTy ty, char* name) @cname("LLVMBuildZExt");
extern fn LVal  llvm_build_sext(LBuilder b, LVal v, LTy ty, char* name) @cname("LLVMBuildSExt");
extern fn LVal  llvm_build_inttoptr(LBuilder b, LVal v, LTy ty, char* name) @cname("LLVMBuildIntToPtr");
extern fn LVal  llvm_build_ptrtoint(LBuilder b, LVal v, LTy ty, char* name) @cname("LLVMBuildPtrToInt");
extern fn LVal  llvm_build_bitcast(LBuilder b, LVal v, LTy ty, char* name) @cname("LLVMBuildBitCast");
extern fn LVal  llvm_build_sitofp(LBuilder b, LVal v, LTy ty, char* name) @cname("LLVMBuildSIToFP");
extern fn LVal  llvm_build_uitofp(LBuilder b, LVal v, LTy ty, char* name) @cname("LLVMBuildUIToFP");
extern fn LVal  llvm_build_fptosi(LBuilder b, LVal v, LTy ty, char* name) @cname("LLVMBuildFPToSI");
extern fn LVal  llvm_build_fptoui(LBuilder b, LVal v, LTy ty, char* name) @cname("LLVMBuildFPToUI");
extern fn LVal  llvm_build_fpext(LBuilder b, LVal v, LTy ty, char* name) @cname("LLVMBuildFPExt");
extern fn LVal  llvm_build_fptrunc(LBuilder b, LVal v, LTy ty, char* name) @cname("LLVMBuildFPTrunc");

extern fn LVal  llvm_build_gep2(LBuilder b, LTy elemty, LVal ptr, LVal* indices, uint n, char* name) @cname("LLVMBuildGEP2");
extern fn LVal  llvm_build_array_alloca(LBuilder b, LTy elemty, LVal size, char* name) @cname("LLVMBuildArrayAlloca");
extern fn LVal  llvm_build_load2(LBuilder b, LTy ty, LVal ptr, char* name) @cname("LLVMBuildLoad2");
extern fn LVal  llvm_build_store(LBuilder b, LVal v, LVal ptr) @cname("LLVMBuildStore");
extern fn void llvm_set_volatile(LVal inst, int v) @cname("LLVMSetVolatile");
extern fn LVal  llvm_build_call2(LBuilder b, LTy fnty, LVal callee, LVal* args, uint n, char* name) @cname("LLVMBuildCall2");

extern fn LVal  llvm_build_phi(LBuilder b, LTy ty, char* name) @cname("LLVMBuildPhi");
extern fn void llvm_add_incoming(LVal phi, LVal* vals, LBlock* blocks, uint n) @cname("LLVMAddIncoming");
extern fn LVal  llvm_build_ret(LBuilder b, LVal v) @cname("LLVMBuildRet");
extern fn LVal  llvm_build_br(LBuilder b, LBlock dest) @cname("LLVMBuildBr");
extern fn LVal  llvm_build_cond_br(LBuilder b, LVal cond, LBlock then, LBlock else_) @cname("LLVMBuildCondBr");
extern fn LVal  llvm_build_unreachable(LBuilder b) @cname("LLVMBuildUnreachable");

extern fn LVal  llvm_const_int(LTy ty, ulong bits, int sign_extend) @cname("LLVMConstInt");
extern fn LVal  llvm_const_real(LTy ty, double d) @cname("LLVMConstReal");
extern fn LVal  llvm_const_null(LTy ty) @cname("LLVMConstNull");
extern fn LVal  llvm_const_int_to_ptr(LVal v, LTy ty) @cname("LLVMConstIntToPtr");
extern fn LVal  llvm_const_string2(LCtx c, char* data, usz len, int dont_nul) @cname("LLVMConstStringInContext2");

extern fn LTy  llvm_type_of(LVal v) @cname("LLVMTypeOf");
extern fn int llvm_get_type_kind(LTy ty) @cname("LLVMGetTypeKind");
extern fn LVal  llvm_get_undef(LTy ty) @cname("LLVMGetUndef");
extern fn void llvm_replace_uses(LVal old_val, LVal new_val) @cname("LLVMReplaceAllUsesWith");
extern fn LVal  llvm_get_first_instruction(LBlock bb) @cname("LLVMGetFirstInstruction");
extern fn LVal  llvm_get_next_instruction(LVal inst) @cname("LLVMGetNextInstruction");
extern fn void llvm_instruction_erase(LVal inst) @cname("LLVMInstructionEraseFromParent");
extern fn int llvm_write_bitcode(LModule m, char* path) @cname("LLVMWriteBitcodeToFile");

// ── per-function emission state ─────────────────────────────────────────────

const usz A4LL_MAX_BLOCKS = 4096;
const usz A4LL_MAX_SUBST = 8192;
const usz A4LL_MAX_VALS = 16384;
const usz A4LL_MAX_PREDS = 4096;
const usz A4LL_MAX_TYPES = 8192;
const usz A4LL_MAX_SIGS = 4096;
const usz A4LL_PHI_ARGS = 16;
const int LLVM_VOID_TYPE_KIND = 0;
const int LLVM_EXTERNAL_LINKAGE = 0;
const int LLVM_INTERNAL_LINKAGE = 8;

// LLVMIntPredicate
const int LLVM_INT_EQ  = 32;
const int LLVM_INT_ULT = 36;
const int LLVM_INT_SLT = 40;
// LLVMRealPredicate
const int LLVM_REAL_OEQ = 1;
const int LLVM_REAL_OLT = 4;
const int LLVM_REAL_OLE = 5;

struct A4LBlock
{
    LBlock      bb;
    char*    label;   // the join destination name (borrowed from the
                      // arena-allocated A4End) or "then"/"else"/"entry"
    bool     is_dest;
    A4Param* params;
    usz      jn;
    LVal[A4LL_PHI_ARGS] phis;
}

struct A4LPred
{
    usz dest;
    usz src;      // the block this edge leaves; dead blocks' edges are
                  // excluded from phi entry lists by the liveness sweep
    usz nargs;    // one value per join parameter (the k-th arg feeds the
                  // k-th phi); a join with more parameters than A4LL_PHI_ARGS
                  // refuses honestly
    LVal[A4LL_PHI_ARGS] vals;
}

struct A4LSubst
{
    // the name is COPIED: sources live in a4l_instr's stack frame, and a
    // stored pointer would dangle the moment that frame returns
    char[128] name;
    LVal ref;
}

struct A4LValEnt { char* name; LVal ref; }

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
    LCtx        ctx;
    LModule        mod;
    LBuilder        builder;
    LVal        func;
    A4Ty      ret_ty;
    A4LBlock* blocks;
    usz       nblocks;
    usz       cur;
    A4LValEnt* vals;
    usz       nvals;
    A4LSubst* subst;
    usz       nsubst;
    A4LPred*  preds;
    usz       npreds;
    A4LScope  sc;
    bool      full;
    bool      failed;
    char[192] err;
}

struct A4LSig
{
    char* name;
    A4Ty* params;
    usz   np;
    A4Ty  ret;
    LVal    func;     // the module's own function/declaration
    LTy    fnty;     // its exact LLVM function type (LLVMBuildCall2 needs it)
}

extern fn void* malloc(usz size_);
extern fn void  free(void* ptr);
extern fn usz   strlen(char* s);
extern fn void* memcpy(void* dst, void* src, usz n);
extern fn int   snprintf(char* buf, usz cap, char* fmt, ...);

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

fn LTy a4l_ty(LCtx ctx, A4Ty t)
{
    if (t == A4Ty.A4T_I1) { return llvm_int_type(ctx, 1); }
    if (t == A4Ty.A4T_I8) { return llvm_int_type(ctx, 8); }
    if (t == A4Ty.A4T_I16) { return llvm_int_type(ctx, 16); }
    if (t == A4Ty.A4T_I32) { return llvm_int_type(ctx, 32); }
    if (t == A4Ty.A4T_I64) { return llvm_int_type(ctx, 64); }
    if (t == A4Ty.A4T_PTR) { return llvm_pointer_type(ctx, 0); }
    if (t == A4Ty.A4T_F32) { return llvm_float_type(ctx); }
    if (t == A4Ty.A4T_F64) { return llvm_double_type(ctx); }
    return null;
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
    f.sc.ent = (A4LTyEnt*)malloc(A4LL_MAX_TYPES * A4LTyEnt::size);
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
    if (f.sc.n >= A4LL_MAX_TYPES) { f.sc.full = true; return false; }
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

// ── the SSA value table (name -> LLVMValueRef) ─────────────────────────────

fn bool a4l_vals_add(A4LFn* f, char* name, LVal ref)
{
    if (f.nvals >= A4LL_MAX_VALS) { f.full = true; return false; }
    f.vals[f.nvals].name = name;
    f.vals[f.nvals].ref = ref;
    f.nvals = f.nvals + 1;
    return true;
}

fn LVal a4l_vals_find(A4LFn* f, char* name)
{
    for (usz k = f.nvals; k > 0; k--)
    {
        if (air4_read::a4_streq(f.vals[k - 1].name, name)) { return f.vals[k - 1].ref; }
    }
    return null;
}

// ── substitutions (a name aliases a value: bitcast identities, stores,
//    fnptr/gptr targets, folded literal shifts) ─────────────────────────────

fn LVal a4l_subst_find(A4LFn* f, char* name)
{
    for (usz k = f.nsubst; k > 0; k--)
    {
        if (air4_read::a4_streq(&f.subst[k - 1].name[0], name)) { return f.subst[k - 1].ref; }
    }
    return null;
}

fn void a4l_subst_add(A4LFn* f, char* name, LVal ref)
{
    if (f.nsubst >= A4LL_MAX_SUBST) { f.full = true; return; }
    snprintf(&f.subst[f.nsubst].name[0], 128, "%s", name);
    f.subst[f.nsubst].ref = ref;
    f.nsubst = f.nsubst + 1;
}

// ── literal materialization ──────────────────────────────────────────────────

fn LVal a4l_lit_const(A4LFn* f, A4Val v, A4Ty ty)
{
    LTy t = a4l_ty(f.ctx, ty);
    if (t == null) { return null; }
    if (a4l_is_int_ty(ty))
    {
        int w = air4_read::a4_ty_width(ty);
        ulong bits = v.bits;
        if (w < 64) { bits = bits & a4l_mask(w); }
        return llvm_const_int(t, bits, 0);
    }
    if (ty == A4Ty.A4T_PTR)
    {
        if (v.bits == 0) { return llvm_const_null(t); }
        LTy i64ty = llvm_int_type(f.ctx, 64);
        return llvm_const_int_to_ptr(llvm_const_int(i64ty, v.bits, 0), t);
    }
    if (ty == A4Ty.A4T_F32 || ty == A4Ty.A4T_F64)
    {
        double d = v.is_dec ? v.fdec : (double)v.bits;
        return llvm_const_real(t, d);
    }
    return null;
}

fn bool a4l_is_int_ty(A4Ty t)
{
    return t >= A4Ty.A4T_I1 && t <= A4Ty.A4T_I64;
}

// A value reference with no expected type (the literal's own type is used).
fn LVal a4l_val_ref(A4LFn* f, A4Val v)
{
    if (v.kind == A4ValKind.A4V_LIT) { return a4l_lit_const(f, v, v.ty); }
    LVal s = a4l_subst_find(f, v.name);
    if (s != null) { return s; }
    return a4l_vals_find(f, v.name);
}

// A value reference materialized at `ty` (literal constants are typed; locals
// carry their SSA type, which the verifier has already matched to `ty`).
fn LVal a4l_val_ref_typed(A4LFn* f, A4Val v, A4Ty ty)
{
    if (v.kind == A4ValKind.A4V_LIT) { return a4l_lit_const(f, v, ty); }
    return a4l_val_ref(f, v);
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

// ── names ────────────────────────────────────────────────────────────────────

fn char* a4l_res_name(A4Instr* in)
{
    if (in.nres == 1 && in.res[0] != null) { return in.res[0]; }
    return (char*)"";
}

// ── block management ────────────────────────────────────────────────────────

fn usz a4l_new_block(A4LFn* f, char* label)
{
    if (f.nblocks >= A4LL_MAX_BLOCKS)
    {
        // refusing beats emitting: an OOB block index would corrupt the walk
        a4l_fail(f, (char*)"too many basic blocks in one function for the LLVM backend");
        return 0;
    }
    usz idx = f.nblocks;
    // the LLVM block keeps the label for readability; all references go
    // through the refs in this table
    f.blocks[idx].bb = llvm_append_block(f.ctx, f.func, label);
    f.blocks[idx].label = label;
    f.blocks[idx].is_dest = false;
    f.blocks[idx].params = null;
    f.blocks[idx].jn = 0;
    for (usz j = 0; j < A4LL_PHI_ARGS; j++) { f.blocks[idx].phis[j] = null; }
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

// ── widening to i64 (alloca sizes, gep indices) ─────────────────────────────

fn LVal a4l_widen_to_i64(A4LFn* f, A4Val v)
{
    LTy i64ty = llvm_int_type(f.ctx, 64);
    if (v.kind == A4ValKind.A4V_LIT)
    {
        // the literal is a bit pattern; the context is i64
        return llvm_const_int(i64ty, v.bits, 0);
    }
    A4Ty t = a4l_val_ty(f, v);
    LVal ref = a4l_val_ref(f, v);
    if (ref == null) { return null; }
    int w = air4_read::a4_ty_width(t);
    if (w == 64) { return ref; }
    llvm_position_at_end(f.builder, f.blocks[f.cur].bb);
    return llvm_build_zext(f.builder, ref, i64ty, (char*)"");
}

// ── the per-instruction lowering ────────────────────────────────────────────

fn bool a4l_operands(A4LFn* f, A4Instr* in, LVal* o0, LVal* o1, LVal* o2)
{
    if (in.nargs > 0 && in.args != null)
    {
        *o0 = a4l_val_ref(f, in.args[0]);
        if (*o0 == null) { return false; }
        if (in.nargs > 1)
        {
            *o1 = a4l_val_ref(f, in.args[1]);
            if (*o1 == null) { return false; }
        }
        if (in.nargs > 2)
        {
            *o2 = a4l_val_ref(f, in.args[2]);
            if (*o2 == null) { return false; }
        }
    }
    return true;
}

fn void a4l_instr(A4LFn* f, A4Instr* in, A4LSig* sigs, usz nsig)
{
    if (f.failed || f.full) { return; }
    llvm_position_at_end(f.builder, f.blocks[f.cur].bb);
    LVal o0 = null;
    LVal o1 = null;
    LVal o2 = null;
    // operands may be unbound yet for fnptr/gptr (no args); checked per path
    if (!a4l_operands(f, in, &o0, &o1, &o2))
    {
        a4l_fail(f, (char*)"an operand reference is not bound in this function");
        return;
    }
    A4Op op = in.op;
    LCtx ctx = f.ctx;
    LBuilder b = f.builder;
    if (op == A4Op.A4O_ASM)
    {
        a4l_fail(f, (char*)"asm is not lowered to LLVM yet (AIR's 'outputs : inputs' constraint model is not LLVM's 'outputs', 'inputs'; a constraint-translating slice lands later)");
        return;
    }
    char* nm = a4l_res_name(in);
    bool has_res = in.nres == 1 && in.res[0] != null && in.op != A4Op.A4O_ASM;
    // shifts: the saturation guards come after the plain families
    if (op == A4Op.A4O_SHL || op == A4Op.A4O_SHR || op == A4Op.A4O_SAR)
    {
        a4l_shift(f, in, o0, o1, has_res ? nm : null);
        return;
    }
    if (air4_read::a4op_binary_int(op))
    {
        A4Ty t = a4l_val_ty(f, in.args[0]);
        bool fl = t == A4Ty.A4T_F32 || t == A4Ty.A4T_F64;
        LVal res = null;
        if (op == A4Op.A4O_SUB) { res = fl ? llvm_build_fsub(b, o0, o1, nm) : llvm_build_sub(b, o0, o1, nm); }
        else if (op == A4Op.A4O_MUL) { res = fl ? llvm_build_fmul(b, o0, o1, nm) : llvm_build_mul(b, o0, o1, nm); }
        else if (op == A4Op.A4O_AND) { res = llvm_build_and(b, o0, o1, nm); }
        else if (op == A4Op.A4O_OR) { res = llvm_build_or(b, o0, o1, nm); }
        else if (op == A4Op.A4O_XOR) { res = llvm_build_xor(b, o0, o1, nm); }
        else { res = fl ? llvm_build_fadd(b, o0, o1, nm) : llvm_build_add(b, o0, o1, nm); }
        if (has_res) { if (!a4l_vals_add(f, nm, res)) { return; } }
        return;
    }
    if (air4_read::a4op_compare(op))
    {
        A4Ty t = a4l_val_ty(f, in.args[0]);
        bool fl = op == A4Op.A4O_FEQ || op == A4Op.A4O_FLT || op == A4Op.A4O_FLE ||
                  (op == A4Op.A4O_EQ && (t == A4Ty.A4T_F32 || t == A4Ty.A4T_F64));
        LVal res = null;
        if (fl)
        {
            int pred = LLVM_REAL_OEQ;
            if (op == A4Op.A4O_FLT) { pred = LLVM_REAL_OLT; }
            else if (op == A4Op.A4O_FLE) { pred = LLVM_REAL_OLE; }
            else if (op == A4Op.A4O_FEQ) { pred = LLVM_REAL_OEQ; }
            res = llvm_build_fcmp(b, pred, o0, o1, nm);
        }
        else
        {
            int pred = LLVM_INT_EQ;
            if (op == A4Op.A4O_ULT) { pred = LLVM_INT_ULT; }
            else if (op == A4Op.A4O_SLT) { pred = LLVM_INT_SLT; }
            res = llvm_build_icmp(b, pred, o0, o1, nm);
        }
        if (has_res) { if (!a4l_vals_add(f, nm, res)) { return; } }
        return;
    }
    if (op == A4Op.A4O_FDIV)
    {
        LVal res = llvm_build_fdiv(b, o0, o1, nm);
        if (has_res) { if (!a4l_vals_add(f, nm, res)) { return; } }
        return;
    }
    if (air4_read::a4op_cvt(op))
    {
        A4Ty t = a4l_val_ty(f, in.args[0]);
        LTy to = a4l_ty(ctx, in.ann);
        if (to == null) { a4l_fail(f, (char*)"conversion target type is not a legal LLVM type"); return; }
        LVal res = null;
        if (op == A4Op.A4O_TRUNC) { res = llvm_build_trunc(b, o0, to, nm); }
        else if (op == A4Op.A4O_ZEXT) { res = llvm_build_zext(b, o0, to, nm); }
        else if (op == A4Op.A4O_SEXT) { res = llvm_build_sext(b, o0, to, nm); }
        else if (op == A4Op.A4O_FPEXT) { res = llvm_build_fpext(b, o0, to, nm); }
        else if (op == A4Op.A4O_FPTRUNC) { res = llvm_build_fptrunc(b, o0, to, nm); }
        else if (op == A4Op.A4O_SITOFP) { res = llvm_build_sitofp(b, o0, to, nm); }
        else if (op == A4Op.A4O_UITOFP) { res = llvm_build_uitofp(b, o0, to, nm); }
        else if (op == A4Op.A4O_FPTOSI) { res = llvm_build_fptosi(b, o0, to, nm); }
        else if (op == A4Op.A4O_FPTOUI) { res = llvm_build_fptoui(b, o0, to, nm); }
        else if (op == A4Op.A4O_BITCAST && t == A4Ty.A4T_PTR && in.ann != A4Ty.A4T_PTR)
        {
            // LLVM has no ptr bitcasts: ptr→int is ptrtoint
            res = llvm_build_ptrtoint(b, o0, to, nm);
        }
        else if (op == A4Op.A4O_BITCAST && t != A4Ty.A4T_PTR && in.ann == A4Ty.A4T_PTR)
        {
            // int→ptr is inttoptr
            res = llvm_build_inttoptr(b, o0, to, nm);
        }
        else if (op == A4Op.A4O_BITCAST && t == A4Ty.A4T_PTR)
        {
            // ptr→ptr under opaque pointers is the identity: substitute
            if (has_res) { a4l_subst_add(f, nm, o0); }
            return;
        }
        else if (op == A4Op.A4O_BITCAST) { res = llvm_build_bitcast(b, o0, to, nm); }
        if (res == null) { a4l_fail(f, (char*)"could not lower the conversion"); return; }
        if (has_res) { if (!a4l_vals_add(f, nm, res)) { return; } }
        return;
    }
    if (op == A4Op.A4O_LOAD || op == A4Op.A4O_VLOAD)
    {
        LTy lty = a4l_ty(ctx, in.ann);
        LVal ld = llvm_build_load2(b, lty, o0, nm);
        if (op == A4Op.A4O_VLOAD) { llvm_set_volatile(ld, 1); }
        if (has_res) { if (!a4l_vals_add(f, nm, ld)) { return; } }
        return;
    }
    if (op == A4Op.A4O_STACK)
    {
        LVal sze = a4l_widen_to_i64(f, in.args[0]);
        if (sze == null) { a4l_fail(f, (char*)"stack size operand is not bound"); return; }
        LTy i8ty = llvm_int_type(ctx, 8);
        LVal al = llvm_build_array_alloca(b, i8ty, sze, nm);
        if (has_res) { if (!a4l_vals_add(f, nm, al)) { return; } }
        return;
    }
    if (op == A4Op.A4O_ADDR)
    {
        LVal idx = a4l_widen_to_i64(f, in.args[1]);
        if (idx == null) { a4l_fail(f, (char*)"addr index operand is not bound"); return; }
        LTy i8ty = llvm_int_type(ctx, 8);
        LVal gep = llvm_build_gep2(b, i8ty, o0, &idx, 1, nm);
        if (has_res) { if (!a4l_vals_add(f, nm, gep)) { return; } }
        return;
    }
    if (op == A4Op.A4O_STORE || op == A4Op.A4O_VSTORE)
    {
        A4Ty stvty = a4l_val_ty(f, in.args[1]);
        LVal val = a4l_val_ref_typed(f, in.args[1], stvty);
        if (val == null) { a4l_fail(f, (char*)"stored operand is not bound"); return; }
        LVal st = llvm_build_store(b, val, o0);
        if (op == A4Op.A4O_VSTORE) { llvm_set_volatile(st, 1); }
        if (has_res) { a4l_subst_add(f, nm, val); }
        return;
    }
    if (op == A4Op.A4O_CALL)
    {
        A4LSig* s = a4l_find_sig(sigs, nsig, in.callee);
        if (s == null) { a4l_fail(f, (char*)"call target is not declared in this module"); return; }
        LVal* argp = (LVal*)malloc((in.nargs > 0 ? in.nargs : 1) * (usz)8);
        if (argp == null) { a4l_fail(f, (char*)"out of memory for the call argument list"); return; }
        for (usz k = 0; k < in.nargs; k++)
        {
            if (k < s.np)
            {
                // fixed prefix: the declared types
                argp[k] = a4l_val_ref_typed(f, in.args[k], s.params[k]);
            }
            else
            {
                A4Ty at = a4l_val_ty(f, in.args[k]);
                LVal ref = a4l_val_ref(f, in.args[k]);
                if (ref != null && a4l_is_int_ty(at) && air4_read::a4_ty_width(at) < 32)
                {
                    // promote to i32 (C ABI; unsigned until the signedness slice)
                    ref = llvm_build_zext(b, ref, llvm_int_type(ctx, 32), (char*)"");
                }
                argp[k] = ref;
            }
            if (argp[k] == null)
            {
                free(argp);
                a4l_fail(f, (char*)"call argument is not bound in this function");
                return;
            }
        }
        LVal res = llvm_build_call2(b, s.fnty, s.func, argp, (uint)in.nargs, nm);
        free(argp);
        if (has_res) { if (!a4l_vals_add(f, nm, res)) { return; } }
        return;
    }
    if (op == A4Op.A4O_CALLI)
    {
        // the callee arrives as a value; LLVM still wants the callee's
        // function type, which AIR does not declare for indirect calls —
        // synthesize it from the argument types (the values are typed)
        LTy* ptys = (LTy*)malloc((in.nargs > 1 ? in.nargs - 1 : 1) * (usz)8);
        if (ptys == null) { a4l_fail(f, (char*)"out of memory for the indirect call type"); return; }
        for (usz k = 1; k < in.nargs; k++)
        {
            ptys[k - 1] = a4l_ty(ctx, a4l_val_ty(f, in.args[k]));
            if (ptys[k - 1] == null)
            {
                free(ptys);
                a4l_fail(f, (char*)"indirect call argument type is not a legal LLVM type");
                return;
            }
        }
        LTy cfs = llvm_function_type(a4l_ty(ctx, in.ann), ptys, (uint)(in.nargs > 1 ? in.nargs - 1 : 0), 0);
        free(ptys);
        if (cfs == null) { a4l_fail(f, (char*)"could not synthesize the indirect call type"); return; }
        LVal* argp = (LVal*)malloc((in.nargs > 1 ? in.nargs - 1 : 1) * (usz)8);
        if (argp == null) { a4l_fail(f, (char*)"out of memory for the indirect call argument list"); return; }
        for (usz k = 1; k < in.nargs; k++)
        {
            A4Ty at = a4l_val_ty(f, in.args[k]);
            argp[k - 1] = a4l_val_ref_typed(f, in.args[k], at);
            if (argp[k - 1] == null)
            {
                free(argp);
                a4l_fail(f, (char*)"indirect call argument is not bound in this function");
                return;
            }
        }
        LVal res = llvm_build_call2(b, cfs, o0, argp, (uint)(in.nargs > 1 ? in.nargs - 1 : 0), nm);
        free(argp);
        if (has_res) { if (!a4l_vals_add(f, nm, res)) { return; } }
        return;
    }
    if (op == A4Op.A4O_FNPTR || op == A4Op.A4O_GPTR)
    {
        LVal g = op == A4Op.A4O_FNPTR
            ? llvm_get_named_function(f.mod, in.callee)
            : llvm_get_named_global(f.mod, in.callee);
        if (g == null)
        {
            a4l_fail(f, (char*)"function/global pointer names a target this module does not carry");
            return;
        }
        a4l_subst_add(f, nm, g);
        return;
    }
    if (op == A4Op.A4O_SELECT)
    {
        A4Ty t = a4l_val_ty(f, in.args[1]);
        LVal xd = a4l_val_ref_typed(f, in.args[1], t);
        LVal xe = a4l_val_ref_typed(f, in.args[2], t);
        if (xd == null || xe == null)
        {
            a4l_fail(f, (char*)"select operand is not bound in this function");
            return;
        }
        LVal res = llvm_build_select(b, o0, xd, xe, nm);
        if (has_res) { if (!a4l_vals_add(f, nm, res)) { return; } }
        return;
    }
    a4l_fail(f, (char*)"unhandled operation class in the LLVM backend");
}


// ── shifts (saturation is AIR semantics; LLVM's unguarded shift is poison) ──

fn void a4l_shift(A4LFn* f, A4Instr* in, LVal x, LVal amt, char* rname)
{
    LCtx ctx = f.ctx;
    LBuilder b = f.builder;
    char* nm = rname != null ? rname : (char*)"";
    A4Ty xt = a4l_val_ty(f, in.args[0]);
    int w = air4_read::a4_ty_width(xt);
    A4Val amtv = in.args[1];
    LTy xty = a4l_ty(ctx, xt);
    if (amtv.kind == A4ValKind.A4V_LIT && amtv.bits < (ulong)w)
    {
        // LLVM wants both shift operands in the same type
        int aw0 = air4_read::a4_ty_width(amtv.ty);
        LVal amtN = amt;
        if (aw0 < w) { amtN = llvm_build_zext(b, amt, xty, (char*)""); }
        else if (aw0 > w) { amtN = llvm_build_trunc(b, amt, xty, (char*)""); }
        LVal res = null;
        if (in.op == A4Op.A4O_SHR) { res = llvm_build_lshr(b, x, amtN, nm); }
        else if (in.op == A4Op.A4O_SAR) { res = llvm_build_ashr(b, x, amtN, nm); }
        else { res = llvm_build_shl(b, x, amtN, nm); }
        if (rname != null) { if (!a4l_vals_add(f, rname, res)) { return; } }
        return;
    }
    if (amtv.kind == A4ValKind.A4V_LIT)
    {
        // the value AIR denotes: 0, or the sign fill for ashr
        if (in.op == A4Op.A4O_SAR)
        {
            A4Val xv = in.args[0];
            if (xv.kind == A4ValKind.A4V_LIT)
            {
                LVal c = llvm_const_int(xty, a4l_sign_bit(xv.bits, w) ? a4l_mask(w) : 0UL, 0);
                a4l_subst_add(f, rname, c);
                return;
            }
            // sign fill of a non-literal x: ashr(x, w-1) — no guard needed;
            // LLVM wants the shift amount in the operand's own type
            LVal shamt = llvm_const_int(xty, (ulong)(w - 1), 0);
            LVal res = llvm_build_ashr(b, x, shamt, nm);
            if (rname != null) { if (!a4l_vals_add(f, rname, res)) { return; } }
            return;
        }
        LVal zero = llvm_const_int(xty, 0, 0);
        a4l_subst_add(f, rname, zero);
        return;
    }
    // non-literal amount: guard with icmp ult + select. LLVM wants both
    // shift operands in the same type, so normalize the amount's type for
    // the raw shift (the guard keeps the amount's own width, which is
    // where AIR compares it against the width)
    A4Ty amtvty = a4l_val_ty(f, amtv);
    int aw = air4_read::a4_ty_width(amtvty);
    LTy amtty2 = a4l_ty(ctx, amtvty);
    LVal wlim = llvm_const_int(amtty2, (ulong)w, 0);
    LVal guard = llvm_build_icmp(b, LLVM_INT_ULT, amt, wlim, (char*)"");
    LVal amtForShift = amt;
    if (aw < w) { amtForShift = llvm_build_zext(b, amt, xty, (char*)""); }
    else if (aw > w) { amtForShift = llvm_build_trunc(b, amt, xty, (char*)""); }
    LVal raw = null;
    if (in.op == A4Op.A4O_SHR) { raw = llvm_build_lshr(b, x, amtForShift, (char*)""); }
    else if (in.op == A4Op.A4O_SAR) { raw = llvm_build_ashr(b, x, amtForShift, (char*)""); }
    else { raw = llvm_build_shl(b, x, amtForShift, (char*)""); }
    LVal fill = null;
    if (in.op == A4Op.A4O_SAR)
    {
        // the sign fill: ashr(x, w-1); the amount goes in the operand's type
        LVal shamt = llvm_const_int(xty, (ulong)(w - 1), 0);
        fill = llvm_build_ashr(b, x, shamt, (char*)"");
    }
    else
    {
        fill = llvm_const_int(xty, 0, 0);
    }
    LVal res = llvm_build_select(b, guard, raw, fill, nm);
    if (rname != null) { if (!a4l_vals_add(f, rname, res)) { return; } }
}

// ── the body walk ───────────────────────────────────────────────────────────

// Emit the branch to a join block and record this block as its predecessor
// with the values the join's phis receive.
fn void a4l_transfer(A4LFn* f, usz dest, A4Val* args, usz nargs)
{
    if (nargs > A4LL_PHI_ARGS) { f.full = true; return; }
    LBuilder b = f.builder;
    llvm_position_at_end(b, f.blocks[f.cur].bb);
    llvm_build_br(b, f.blocks[dest].bb);
    if (f.npreds < A4LL_MAX_PREDS)
    {
        f.preds[f.npreds].dest = dest;
        f.preds[f.npreds].src = f.cur;
        f.preds[f.npreds].nargs = nargs;
        for (usz k = 0; k < nargs; k++)
        {
            f.preds[f.npreds].vals[k] = a4l_phi_val_typed(f, args[k], dest, k);
        }
        f.npreds = f.npreds + 1;
    }
    else { f.full = true; }
}

// A jump argument materialized at the k-th join parameter's type.
fn LVal a4l_phi_val_typed(A4LFn* f, A4Val v, usz dest, usz k)
{
    if (k < f.blocks[dest].jn)
    {
        A4Ty pty = f.blocks[dest].params[k].ty;
        return a4l_val_ref_typed(f, v, pty);
    }
    return a4l_val_ref(f, v);
}

fn void a4l_end(A4LFn* f, A4End* e, A4LSig* sigs, usz nsig)
{
    if (f.failed || f.full) { return; }
    LBuilder b = f.builder;
    llvm_position_at_end(b, f.blocks[f.cur].bb);
    if (e.tag == A4EndTag.A4E_CUT)
    {
        // a cut targets EITHER the function's epilogue name (ret) or an
        // opened join (a transfer: br + the phi argument it carries)
        usz dest = a4l_dest_block(f, e.dest);
        if (dest != ~0UL)
        {
            a4l_transfer(f, dest, &e.cutval, 1);
            return;
        }
        LVal rv = a4l_val_ref_typed(f, e.cutval, f.ret_ty);
        if (rv == null) { a4l_fail(f, (char*)"the cut value is not bound in this function"); return; }
        llvm_build_ret(b, rv);
        return;
    }
    if (e.tag == A4EndTag.A4E_TRAP)
    {
        llvm_build_unreachable(b);
        return;
    }
    if (e.tag == A4EndTag.A4E_JUMP)
    {
        usz dest = a4l_dest_block(f, e.dest);
        if (dest == ~0UL) { a4l_fail(f, (char*)"jump to a join this walk has not opened"); return; }
        a4l_transfer(f, dest, e.args, e.nargs);
        return;
    }
    if (e.tag == A4EndTag.A4E_IF)
    {
        LVal cond = a4l_val_ref(f, e.cutval);
        if (cond == null) { a4l_fail(f, (char*)"the if condition is not bound in this function"); return; }
        usz t1 = a4l_new_block(f, (char*)"then");
        usz t2 = a4l_new_block(f, (char*)"else");
        if (f.failed) { return; }
        llvm_position_at_end(b, f.blocks[f.cur].bb);
        llvm_build_cond_br(b, cond, f.blocks[t1].bb, f.blocks[t2].bb);
        // the branch itself is two valueless edges; they keep the arms
        // alive in the liveness sweep and never contribute phi entries
        if (f.npreds + 1 < A4LL_MAX_PREDS)
        {
            f.preds[f.npreds].dest = t1;
            f.preds[f.npreds].src = f.cur;
            f.preds[f.npreds].nargs = 0;
            f.npreds = f.npreds + 1;
            f.preds[f.npreds].dest = t2;
            f.preds[f.npreds].src = f.cur;
            f.preds[f.npreds].nargs = 0;
            f.npreds = f.npreds + 1;
        }
        else { f.full = true; return; }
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
        if (f.failed) { return; }
        f.blocks[d].is_dest = true;
        f.blocks[d].params = e.jparams;
        f.blocks[d].jn = e.jn;
        // the continuation's parameters ARE phi definitions; create them
        // before any arm can wire them
        llvm_position_at_end(b, f.blocks[d].bb);
        for (usz k = 0; k < e.jn && k < A4LL_PHI_ARGS; k++)
        {
            LTy pty = a4l_ty(f.ctx, e.jparams[k].ty);
            LVal phi = llvm_build_phi(b, pty, e.jparams[k].name);
            f.blocks[d].phis[k] = phi;
            if (!a4l_vals_add(f, e.jparams[k].name, phi)) { return; }
        }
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
    a4l_fail(f, (char*)"unhandled end command in the LLVM backend");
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

// `f` is caller-owned: the caller zeroes it, and reads f.failed / f.full /
// f.err after the call to decide whether the module may be published.
fn void a4l_function(A4Module* m, A4Def* d, LVal fn_val, A4LSig* sigs, usz nsig, LCtx ctx, LModule mod, A4LFn* f)
{
    (void)m;
    f.ctx = ctx;
    f.mod = mod;
    f.builder = llvm_create_builder(ctx);
    f.func = fn_val;
    f.ret_ty = d.ret;
    f.blocks = (A4LBlock*)malloc(A4LL_MAX_BLOCKS * A4LBlock::size);
    f.vals = (A4LValEnt*)malloc(A4LL_MAX_VALS * A4LValEnt::size);
    f.subst = (A4LSubst*)malloc(A4LL_MAX_SUBST * A4LSubst::size);
    f.preds = (A4LPred*)malloc(A4LL_MAX_PREDS * A4LPred::size);
    f.nblocks = 0;
    f.nvals = 0;
    f.nsubst = 0;
    f.npreds = 0;
    f.full = false;
    f.failed = false;
    f.err[0] = 0;
    if (f.blocks == null || f.vals == null || f.subst == null || f.preds == null || f.builder == null || !a4l_scope_init(f))
    {
        a4l_fail(f, (char*)"out of memory in the LLVM backend");
        if (f.builder != null) { llvm_dispose_builder(f.builder); f.builder = null; }
        if (f.blocks != null) { free(f.blocks); f.blocks = null; }
        if (f.vals != null) { free(f.vals); f.vals = null; }
        if (f.subst != null) { free(f.subst); f.subst = null; }
        if (f.preds != null) { free(f.preds); f.preds = null; }
        return;
    }
    usz entry = a4l_new_block(f, (char*)"entry");
    f.cur = entry;
    a4l_push(f);
    llvm_position_at_end(f.builder, f.blocks[entry].bb);
    for (usz k = 0; k < d.np; k++)
    {
        LVal prm = llvm_get_param(fn_val, (uint)k);
        llvm_set_value_name2(prm, d.params[k].name, strlen(d.params[k].name));
        a4l_bind(f, d.params[k].name, d.params[k].ty);
        if (!a4l_vals_add(f, d.params[k].name, prm)) { break; }
    }
    a4l_body(f, d.body, sigs, nsig);
    a4l_pop(f);
    if (!f.failed && !f.full)
    {
        // liveness sweep: the entry (block 0) seeds a fixpoint over the edge
        // table; a block nothing reaches is dead code — its contents (and any
        // phi edges leaving it) are suppressed, honestly and transitively
        bool* live = (bool*)malloc(f.nblocks > 0 ? f.nblocks * (usz)1 : (usz)1);
        if (live == null)
        {
            f.full = true;
        }
        else
        {
            for (usz k = 0; k < f.nblocks; k++) { live[k] = false; }
            live[0] = true;
            bool grown = true;
            while (grown)
            {
                grown = false;
                for (usz p = 0; p < f.npreds; p++)
                {
                    if (live[f.preds[p].src] && !live[f.preds[p].dest])
                    {
                        live[f.preds[p].dest] = true;
                        grown = true;
                    }
                }
            }
            // dead blocks: everything defined in them becomes undef at every
            // use site and the block becomes `unreachable`. The phi nodes go
            // with them. A terminator with no successors cannot dangle.
            for (usz k = 0; k < f.nblocks; k++)
            {
                if (live[k]) { continue; }
                LVal inst = llvm_get_first_instruction(f.blocks[k].bb);
                while (inst != null)
                {
                    LVal next = llvm_get_next_instruction(inst);
                    LTy it = llvm_type_of(inst);
                    if (llvm_get_type_kind(it) != LLVM_VOID_TYPE_KIND)
                    {
                        llvm_replace_uses(inst, llvm_get_undef(it));
                    }
                    llvm_instruction_erase(inst);
                    inst = next;
                }
                llvm_position_at_end(f.builder, f.blocks[k].bb);
                llvm_build_unreachable(f.builder);
            }
            // phi entries: one per LIVE registered predecessor; wired only
            // after liveness, so dead edges never contribute
            for (usz p = 0; p < f.npreds; p++)
            {
                if (!live[f.preds[p].src] || !live[f.preds[p].dest]) { continue; }
                A4LBlock* blk = &f.blocks[f.preds[p].dest];
                if (!blk.is_dest) { continue; }
                LBlock pb = f.blocks[f.preds[p].src].bb;
                for (usz j = 0; j < f.preds[p].nargs && j < blk.jn && j < A4LL_PHI_ARGS; j++)
                {
                    LVal[1] one;
                    LBlock[1] onebb;
                    one[0] = f.preds[p].vals[j];
                    onebb[0] = pb;
                    llvm_add_incoming(blk.phis[j], &one[0], &onebb[0], 1);
                }
            }
            free(live);
        }
    }
    llvm_dispose_builder(f.builder);
    f.builder = null;
    a4l_scope_free(f);
    free(f.blocks);
    free(f.vals);
    free(f.subst);
    free(f.preds);
    f.blocks = null;
    f.vals = null;
    f.subst = null;
    f.preds = null;
}

// ── the module ──────────────────────────────────────────────────────────────

// The one entry: lower `m` and write the bitcode to `out_path`. On refusal
// the first diagnostic is copied into `err` (never null-terminated past cap)
// and false comes back; nothing is written that should be published.
fn bool air4_llvm_module(A4Module* m, char* out_path, char* err, usz errcap)
{
    LCtx ctx = llvm_context_create();
    if (ctx == null) { snprintf(err, errcap, "could not create the LLVM context"); return false; }
    LModule mod = llvm_module_create(m.name, ctx);
    if (mod == null)
    {
        snprintf(err, errcap, "could not create the LLVM module");
        llvm_context_dispose(ctx);
        return false;
    }
    bool ok = true;

    // signatures once for the whole module; every def and extern becomes a
    // real function (or declaration) right here
    A4LSig* sigs = null;
    usz nsig = m.ndef + m.next_;
    if (nsig > 0)
    {
        if (nsig > A4LL_MAX_SIGS)
        {
            snprintf(err, errcap, "too many signatures in one module for the LLVM backend");
            llvm_dispose_module(mod);
            llvm_context_dispose(ctx);
            return false;
        }
        sigs = (A4LSig*)malloc(nsig * A4LSig::size);
        if (sigs == null) { snprintf(err, errcap, "out of memory"); llvm_dispose_module(mod); llvm_context_dispose(ctx); return false; }
        usz at = 0;
        for (usz pass = 0; pass < 2 && ok; pass++)
        {
            usz n = pass == 0 ? m.ndef : m.next_;
            for (usz k = 0; k < n; k++)
            {
                A4Ty* params = null;
                char* name = null;
                bool variadic = false;
                A4Ty ret = A4Ty.A4T_NONE;
                usz np = 0;
                bool pub = false;
                if (pass == 0)
                {
                    A4Def* d = m.defs[k];
                    params = (A4Ty*)malloc((d.np > 0 ? d.np : 1) * A4Ty::size);
                    name = d.name;
                    ret = d.ret;
                    np = d.np;
                    pub = d.pub;
                    if (params == null) { snprintf(err, errcap, "out of memory"); ok = false; break; }
                    for (usz j = 0; j < d.np; j++) { params[j] = d.params[j].ty; }
                }
                else
                {
                    A4Extern* x = m.exts[k];
                    params = (A4Ty*)malloc((x.np > 0 ? x.np : 1) * A4Ty::size);
                    name = x.name;
                    ret = x.ret;
                    np = x.np;
                    variadic = x.variadic;
                    if (params == null) { snprintf(err, errcap, "out of memory"); ok = false; break; }
                    for (usz j = 0; j < x.np; j++) { params[j] = x.params[j].ty; }
                }
                // the LLVM function type: exact, and the same one the call
                // sites will use
                LTy* ptys = (LTy*)malloc((np > 0 ? np : 1) * (usz)8);
                if (ptys == null) { free(params); snprintf(err, errcap, "out of memory"); ok = false; break; }
                bool types_ok = true;
                for (usz j = 0; j < np; j++)
                {
                    ptys[j] = a4l_ty(ctx, params[j]);
                    if (ptys[j] == null) { types_ok = false; break; }
                }
                LTy rt = a4l_ty(ctx, ret);
                if (!types_ok || rt == null)
                {
                    free(ptys);
                    free(params);
                    snprintf(err, errcap, "a signature carries a type this LLVM cannot represent");
                    ok = false;
                    break;
                }
                LTy fnty = llvm_function_type(rt, ptys, (uint)np, variadic ? 1 : 0);
                free(ptys);
                if (fnty == null) { free(params); snprintf(err, errcap, "out of memory"); ok = false; break; }
                LVal fn_val = llvm_add_function(mod, name, fnty);
                if (fn_val == null) { free(params); snprintf(err, errcap, "could not add a function to the module"); ok = false; break; }
                if (pass == 0 && !pub) { llvm_set_linkage(fn_val, LLVM_INTERNAL_LINKAGE); }
                sigs[at].name = name;
                sigs[at].np = np;
                sigs[at].ret = ret;
                sigs[at].params = params;
                sigs[at].func = fn_val;
                sigs[at].fnty = fnty;
                at = at + 1;
            }
        }
    }

    // globals: byte blobs as [N x i8] string constants, scalars bare;
    // external globals are declarations
    if (ok)
    {
        for (usz k = 0; k < m.ngext; k++)
        {
            A4GExtern* gx = m.gext[k];
            LTy ty = a4l_ty(ctx, gx.ty);
            if (ty == null) { snprintf(err, errcap, "an external global carries a type this LLVM cannot represent"); ok = false; break; }
            LVal gv = llvm_add_global(mod, ty, gx.name);
            if (gv == null) { snprintf(err, errcap, "could not add an external global"); ok = false; break; }
        }
    }
    if (ok)
    {
        for (usz k = 0; k < m.ngdef; k++)
        {
            A4GDef* g = m.gdefs[k];
            LTy ty = a4l_ty(ctx, g.ty);
            if (ty == null) { snprintf(err, errcap, "a global carries a type this LLVM cannot represent"); ok = false; break; }
            LVal gv = null;
            if (g.is_str)
            {
                LTy i8ty = llvm_int_type(ctx, 8);
                LTy arrty = llvm_array_type2(i8ty, (ulong)g.slen);
                LVal bytes = llvm_const_string2(ctx, g.sdata, g.slen, 1);
                gv = llvm_add_global(mod, arrty, g.name);
                if (gv != null) { llvm_set_initializer(gv, bytes); }
            }
            else if (g.is_dec)
            {
                if (g.ty != A4Ty.A4T_F32 && g.ty != A4Ty.A4T_F64)
                {
                    snprintf(err, errcap, "a decimal global initializer on a non-float storage type");
                    ok = false;
                    break;
                }
                LVal init = llvm_const_real(ty, g.fdec);
                gv = llvm_add_global(mod, ty, g.name);
                if (gv != null) { llvm_set_initializer(gv, init); }
            }
            else
            {
                int w = air4_read::a4_ty_width(g.ty);
                ulong bits = g.bits;
                if (w < 64) { bits = bits & a4l_mask(w); }
                LVal init = llvm_const_int(ty, bits, 0);
                gv = llvm_add_global(mod, ty, g.name);
                if (gv != null) { llvm_set_initializer(gv, init); }
            }
            if (gv == null) { snprintf(err, errcap, "could not add a global to the module"); ok = false; break; }
            if (!g.pub) { llvm_set_linkage(gv, LLVM_INTERNAL_LINKAGE); }
        }
    }

    // functions
    if (ok)
    {
        for (usz k = 0; k < m.ndef; k++)
        {
            A4LFn f;
            a4l_function(m, m.defs[k], sigs[k].func, sigs, nsig, ctx, mod, &f);
            if (f.failed) { snprintf(err, errcap, "%s", &f.err[0]); ok = false; }
            else if (f.full) { snprintf(err, errcap, "an emission table ran out of capacity"); ok = false; }
        }
    }

    if (ok)
    {
        llvm_set_module_identifier(mod, m.name, strlen(m.name));
        llvm_set_source_filename(mod, m.name, strlen(m.name));
        if (llvm_write_bitcode(mod, out_path) != 0)
        {
            snprintf(err, errcap, "could not write '%s'", out_path);
            ok = false;
        }
    }
    for (usz k = 0; k < nsig && sigs != null; k++) { free(sigs[k].params); }
    if (sigs != null) { free(sigs); }
    llvm_dispose_module(mod);
    llvm_context_dispose(ctx);
    return ok;
}
