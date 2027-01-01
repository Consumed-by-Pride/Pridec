// ============================================================================
// air4_write.c3 — serialise the in-memory AIR 4 model back to text.
// ----------------------------------------------------------------------------
// The reader (air4_read.c3) gives the compiler a data form of its artifact;
// this module is the way back OUT. Without it no transformation could
// persist: read → pass → write is the whole Phase 5 loop, and the write side
// is also a self-check — re-serialised text must parse, verify and
// re-serialise byte-identically (the writer is a fixed point), which the
// rewrite gate (tests/pfront/air4/rewrite.py) asserts over the whole corpus.
//
// Canonical form (what this writer emits, one scheme, no lowering-time
// indentation state):
//
//   air 4.0;
//   module @name {
//     [pub ]def @f(%p: T, ...) -> T as ^d {
//       let %x = add(%p, 1:i64);
//       join ^k(%a: T) {
//         ⟨ %v | ^d⟩
//       }
//       in {
//         ...
//       }
//     }
//     extern def @f(%p: T, ...) -> T;        // `, ...` = variadic tail
//     extern global @g : T;
//     [pub ]global @g : T = 7 : i64;
//     [pub ]global @g : i8 = "hi\0" : i8;    // byte blobs, escapes re-applied
//   }
//
// Token spacing follows the emitter's own conventions (the ones the corpus
// and the C++ checker both accept): one space after commas and around
// operators, NO space in a literal's type suffix (`255:i8`), `) : T` with a
// space before the colon on annotated operations, cuts spelled
// `⟨ %v | ^d⟩`. Two spaces per nesting level. LF endings, final newline.
//
// What is deliberately NOT preserved: comments (the model does not keep
// them; the emitter's extern `// calling convention` annotations are
// documentation, not semantics) and the original interleaving of the four
// declaration kinds (the model stores four lists; AIR 4 semantics are
// order-free — signatures are collected before bodies, the namespace is
// flat). The rewrite gate compares the writer against ITSELF, never against
// the emitter's bytes.
// ============================================================================

module air4_write;

import air4_read;

extern fn void* malloc(usz size_);
extern fn void* realloc(void* ptr, usz size_);
extern fn void  free(void* ptr);
extern fn usz   strlen(char* s);

// ── the output buffer ───────────────────────────────────────────────────────

struct WBuf
{
    char* data;
    usz   len;
    usz   cap;
    bool  oom;
}

fn void wbuf_grow(WBuf* b, usz need)
{
    if (b.oom) { return; }
    if (b.len + need <= b.cap) { return; }
    usz ncap = b.cap == 0 ? 1024 : b.cap;
    while (ncap < b.len + need) { ncap = ncap * 2; }
    char* nd;
    if (b.data == null) { nd = (char*)malloc(ncap); }
    else { nd = (char*)realloc(b.data, ncap); }
    if (nd == null) { b.oom = true; return; }
    b.data = nd;
    b.cap = ncap;
}

fn void wbuf_addn(WBuf* b, char* s, usz n)
{
    wbuf_grow(b, n);
    if (b.oom) { return; }
    for (usz k = 0; k < n; k++) { b.data[b.len + k] = s[k]; }
    b.len = b.len + n;
}

fn void wbuf_add(WBuf* b, char* s)
{
    wbuf_addn(b, s, strlen(s));
}

fn void wbuf_ch(WBuf* b, char c)
{
    wbuf_grow(b, 1);
    if (b.oom) { return; }
    b.data[b.len] = c;
    b.len = b.len + 1;
}

fn void wbuf_indent(WBuf* b, int depth)
{
    for (int k = 0; k < depth; k++) { wbuf_ch(b, ' '); wbuf_ch(b, ' '); }
}

fn void wbuf_usz(WBuf* b, ulong v)
{
    char[24] tmp;
    usz n = 0;
    char[24] rev;
    usz rn = 0;
    ulong x = v;
    if (x == 0) { rev[rn] = '0'; rn = rn + 1; }
    while (x > 0)
    {
        rev[rn] = (char)('0' + (int)(x % 10));
        rn = rn + 1;
        x = x / 10;
    }
    for (usz k = 0; k < rn; k++) { tmp[k] = rev[rn - 1 - k]; }
    n = rn;
    wbuf_addn(b, &tmp[0], n);
}

// ── spellings ───────────────────────────────────────────────────────────────

fn char* a4w_ty_name(A4Ty t)
{
    if (t == A4Ty.A4T_I1) { return (char*)"i1"; }
    if (t == A4Ty.A4T_I8) { return (char*)"i8"; }
    if (t == A4Ty.A4T_I16) { return (char*)"i16"; }
    if (t == A4Ty.A4T_I32) { return (char*)"i32"; }
    if (t == A4Ty.A4T_I64) { return (char*)"i64"; }
    if (t == A4Ty.A4T_PTR) { return (char*)"ptr"; }
    if (t == A4Ty.A4T_F32) { return (char*)"f32"; }
    if (t == A4Ty.A4T_F64) { return (char*)"f64"; }
    return (char*)"?";
}

fn char* a4w_opname(A4Op op)
{
    if (op == A4Op.A4O_ADD) { return (char*)"add"; }
    if (op == A4Op.A4O_SUB) { return (char*)"sub"; }
    if (op == A4Op.A4O_MUL) { return (char*)"mul"; }
    if (op == A4Op.A4O_EQ) { return (char*)"eq"; }
    if (op == A4Op.A4O_ULT) { return (char*)"ult"; }
    if (op == A4Op.A4O_SLT) { return (char*)"slt"; }
    if (op == A4Op.A4O_AND) { return (char*)"and"; }
    if (op == A4Op.A4O_OR) { return (char*)"or"; }
    if (op == A4Op.A4O_XOR) { return (char*)"xor"; }
    if (op == A4Op.A4O_SHL) { return (char*)"shl"; }
    if (op == A4Op.A4O_SAR) { return (char*)"sar"; }
    if (op == A4Op.A4O_SHR) { return (char*)"shr"; }
    if (op == A4Op.A4O_FDIV) { return (char*)"fdiv"; }
    if (op == A4Op.A4O_FEQ) { return (char*)"feq"; }
    if (op == A4Op.A4O_FLT) { return (char*)"flt"; }
    if (op == A4Op.A4O_FLE) { return (char*)"fle"; }
    if (op == A4Op.A4O_TRUNC) { return (char*)"trunc"; }
    if (op == A4Op.A4O_ZEXT) { return (char*)"zext"; }
    if (op == A4Op.A4O_SEXT) { return (char*)"sext"; }
    if (op == A4Op.A4O_FPEXT) { return (char*)"fpext"; }
    if (op == A4Op.A4O_FPTRUNC) { return (char*)"fptrunc"; }
    if (op == A4Op.A4O_SITOFP) { return (char*)"sitofp"; }
    if (op == A4Op.A4O_UITOFP) { return (char*)"uitofp"; }
    if (op == A4Op.A4O_FPTOSI) { return (char*)"fptosi"; }
    if (op == A4Op.A4O_FPTOUI) { return (char*)"fptoui"; }
    if (op == A4Op.A4O_BITCAST) { return (char*)"bitcast"; }
    if (op == A4Op.A4O_LOAD) { return (char*)"load"; }
    if (op == A4Op.A4O_VLOAD) { return (char*)"vload"; }
    if (op == A4Op.A4O_STACK) { return (char*)"stack"; }
    if (op == A4Op.A4O_STORE) { return (char*)"store"; }
    if (op == A4Op.A4O_ADDR) { return (char*)"addr"; }
    if (op == A4Op.A4O_VSTORE) { return (char*)"vstore"; }
    if (op == A4Op.A4O_CALL) { return (char*)"call"; }
    if (op == A4Op.A4O_CALLI) { return (char*)"calli"; }
    if (op == A4Op.A4O_FNPTR) { return (char*)"fnptr"; }
    if (op == A4Op.A4O_GPTR) { return (char*)"gptr"; }
    if (op == A4Op.A4O_SELECT) { return (char*)"select"; }
    if (op == A4Op.A4O_ASM) { return (char*)"asm"; }
    return (char*)"?";
}

// Re-apply the six escapes the reader accepted. Every byte in a model string
// came from a legal literal, so it is printable ASCII or one of the six.
fn void a4w_write_escaped(WBuf* b, char* s, usz n)
{
    wbuf_ch(b, '"');
    for (usz k = 0; k < n; k++)
    {
        int c = (int)s[k] & 0xFF;
        if (c == 34) { wbuf_addn(b, "\\\"", 2); }
        else if (c == 92) { wbuf_addn(b, "\\\\", 2); }
        else if (c == 10) { wbuf_addn(b, "\\n", 2); }
        else if (c == 9) { wbuf_addn(b, "\\t", 2); }
        else if (c == 13) { wbuf_addn(b, "\\r", 2); }
        else if (c == 0) { wbuf_addn(b, "\\0", 2); }
        else { wbuf_ch(b, s[k]); }
    }
    wbuf_ch(b, '"');
}

// ── values, operands, bodies ────────────────────────────────────────────────

fn void a4w_val(WBuf* b, A4Val v)
{
    if (v.kind == A4ValKind.A4V_LOCAL)
    {
        wbuf_ch(b, '%');
        wbuf_add(b, v.name);
        return;
    }
    if (v.is_dec)
    {
        wbuf_add(b, v.dec_text != null ? v.dec_text : (char*)"0.0");
    }
    else
    {
        wbuf_usz(b, v.bits);
    }
    wbuf_ch(b, ':');
    wbuf_add(b, a4w_ty_name(v.ty));
}

// The parameter list WITHOUT its parentheses: the extern-def writer needs
// the variadic tail INSIDE the parens (`extern def @v(%a: i64, ...)`), so
// the paren pair is the caller's.
fn void a4w_params_inner(WBuf* b, A4Param* ps, usz np)
{
    for (usz k = 0; k < np; k++)
    {
        if (k > 0) { wbuf_add(b, ", "); }
        wbuf_ch(b, '%');
        wbuf_add(b, ps[k].name);
        wbuf_add(b, ": ");
        wbuf_add(b, a4w_ty_name(ps[k].ty));
    }
}

fn void a4w_params(WBuf* b, A4Param* ps, usz np)
{
    wbuf_ch(b, '(');
    a4w_params_inner(b, ps, np);
    wbuf_ch(b, ')');
}

fn void a4w_args(WBuf* b, A4Val* vs, usz nv)
{
    wbuf_ch(b, '(');
    for (usz k = 0; k < nv; k++)
    {
        if (k > 0) { wbuf_add(b, ", "); }
        a4w_val(b, vs[k]);
    }
    wbuf_ch(b, ')');
}

fn void a4w_instr(WBuf* b, A4Instr* in, int depth)
{
    wbuf_indent(b, depth);
    wbuf_add(b, "let ");
    for (usz r = 0; r < in.nres; r++)
    {
        if (r > 0) { wbuf_add(b, ", "); }
        wbuf_ch(b, '%');
        wbuf_add(b, in.res[r]);
    }
    wbuf_add(b, " = ");
    wbuf_add(b, a4w_opname(in.op));
    if (air4_read::a4op_binary_int(in.op) || air4_read::a4op_compare(in.op) ||
        in.op == A4Op.A4O_FDIV || air4_read::a4op_mem_plain(in.op) ||
        in.op == A4Op.A4O_SELECT)
    {
        a4w_args(b, in.args, in.nargs);
    }
    else if (air4_read::a4op_cvt(in.op) || air4_read::a4op_mem_annotated(in.op))
    {
        a4w_args(b, in.args, in.nargs);
        wbuf_add(b, " : ");
        wbuf_add(b, a4w_ty_name(in.ann));
    }
    else if (in.op == A4Op.A4O_CALL)
    {
        wbuf_add(b, " @");
        wbuf_add(b, in.callee);
        a4w_args(b, in.args, in.nargs);
    }
    else if (in.op == A4Op.A4O_CALLI)
    {
        a4w_args(b, in.args, in.nargs);
        wbuf_add(b, " : ");
        wbuf_add(b, a4w_ty_name(in.ann));
    }
    else if (in.op == A4Op.A4O_FNPTR || in.op == A4Op.A4O_GPTR)
    {
        wbuf_add(b, "(@");
        wbuf_add(b, in.callee);
        wbuf_add(b, ") : ");
        wbuf_add(b, a4w_ty_name(in.ann));
    }
    else if (in.op == A4Op.A4O_ASM)
    {
        wbuf_ch(b, ' ');
        a4w_write_escaped(b, in.str1, in.str1_len);
        wbuf_add(b, ", ");
        a4w_write_escaped(b, in.str2, in.str2_len);
        wbuf_add(b, ", ");
        a4w_args(b, in.args, in.nargs);
        wbuf_add(b, " : ");
        wbuf_add(b, a4w_ty_name(in.ann));
    }
    wbuf_add(b, ";\n");
}

fn void a4w_end(WBuf* b, A4End* e, int depth)
{
    if (e.tag == A4EndTag.A4E_CUT)
    {
        wbuf_indent(b, depth);
        wbuf_add(b, "⟨ ");
        a4w_val(b, e.cutval);
        wbuf_add(b, " | ^");
        wbuf_add(b, e.dest);
        wbuf_add(b, "⟩\n");
        return;
    }
    if (e.tag == A4EndTag.A4E_TRAP)
    {
        wbuf_indent(b, depth);
        wbuf_add(b, "trap;\n");
        return;
    }
    if (e.tag == A4EndTag.A4E_JUMP)
    {
        wbuf_indent(b, depth);
        wbuf_add(b, "jump ^");
        wbuf_add(b, e.dest);
        a4w_args(b, e.args, e.nargs);
        wbuf_add(b, ";\n");
        return;
    }
    if (e.tag == A4EndTag.A4E_IF)
    {
        wbuf_indent(b, depth);
        wbuf_add(b, "if ");
        a4w_val(b, e.cutval);
        wbuf_add(b, " {\n");
        a4w_body(b, e.first, depth + 1);
        wbuf_indent(b, depth);
        wbuf_add(b, "} else {\n");
        a4w_body(b, e.second, depth + 1);
        wbuf_indent(b, depth);
        wbuf_add(b, "}\n");
        return;
    }
    // join: K body defined first, C follows `in`
    wbuf_indent(b, depth);
    wbuf_add(b, "join ^");
    wbuf_add(b, e.dest);
    a4w_params(b, e.jparams, e.jn);
    wbuf_add(b, " {\n");
    a4w_body(b, e.first, depth + 1);
    wbuf_indent(b, depth);
    wbuf_add(b, "}\n");
    wbuf_indent(b, depth);
    wbuf_add(b, "in {\n");
    a4w_body(b, e.second, depth + 1);
    wbuf_indent(b, depth);
    wbuf_add(b, "}\n");
}

fn void a4w_body(WBuf* b, A4Body* body, int depth)
{
    for (usz k = 0; k < body.nb; k++) { a4w_instr(b, body.b[k], depth); }
    a4w_end(b, body.end, depth);
}

// ── the module ──────────────────────────────────────────────────────────────

fn bool air4_write_module(A4Module* m, WBuf* b)
{
    b.data = null;
    b.len = 0;
    b.cap = 0;
    b.oom = false;
    wbuf_add(b, "air 4.0;\nmodule @");
    wbuf_add(b, m.name);
    wbuf_add(b, " {\n");
    for (usz k = 0; k < m.ndef; k++)
    {
        A4Def* d = m.defs[k];
        wbuf_indent(b, 1);
        if (d.pub) { wbuf_add(b, "pub "); }
        wbuf_add(b, "def @");
        wbuf_add(b, d.name);
        a4w_params(b, d.params, d.np);
        wbuf_add(b, " -> ");
        wbuf_add(b, a4w_ty_name(d.ret));
        wbuf_add(b, " as ^");
        wbuf_add(b, d.as_dest);
        wbuf_add(b, " {\n");
        a4w_body(b, d.body, 2);
        wbuf_indent(b, 1);
        wbuf_add(b, "}\n");
    }
    for (usz k = 0; k < m.next_; k++)
    {
        A4Extern* x = m.exts[k];
        wbuf_indent(b, 1);
        wbuf_add(b, "extern def @");
        wbuf_add(b, x.name);
        wbuf_ch(b, '(');
        a4w_params_inner(b, x.params, x.np);
        if (x.variadic)
        {
            if (x.np > 0) { wbuf_add(b, ", "); }
            wbuf_add(b, "...");
        }
        wbuf_ch(b, ')');
        wbuf_add(b, " -> ");
        wbuf_add(b, a4w_ty_name(x.ret));
        wbuf_add(b, ";\n");
    }
    for (usz k = 0; k < m.ngext; k++)
    {
        A4GExtern* gx = m.gext[k];
        wbuf_indent(b, 1);
        wbuf_add(b, "extern global @");
        wbuf_add(b, gx.name);
        wbuf_add(b, " : ");
        wbuf_add(b, a4w_ty_name(gx.ty));
        wbuf_add(b, ";\n");
    }
    for (usz k = 0; k < m.ngdef; k++)
    {
        A4GDef* g = m.gdefs[k];
        wbuf_indent(b, 1);
        if (g.pub) { wbuf_add(b, "pub "); }
        wbuf_add(b, "global @");
        wbuf_add(b, g.name);
        wbuf_add(b, " : ");
        wbuf_add(b, a4w_ty_name(g.ty));
        wbuf_add(b, " = ");
        if (g.is_str)
        {
            a4w_write_escaped(b, g.sdata, g.slen);
        }
        else if (g.is_dec)
        {
            wbuf_add(b, g.dec_text != null ? g.dec_text : (char*)"0.0");
        }
        else
        {
            wbuf_usz(b, g.bits);
        }
        wbuf_add(b, " : ");
        wbuf_add(b, a4w_ty_name(g.init_ty));
        wbuf_add(b, ";\n");
    }
    wbuf_add(b, "}\n");
    if (b.oom) { free(b.data); b.data = null; b.len = 0; }
    return !b.oom;
}

fn void air4_write_free(WBuf* b)
{
    if (b.data != null) { free(b.data); }
    b.data = null;
    b.len = 0;
    b.cap = 0;
}
