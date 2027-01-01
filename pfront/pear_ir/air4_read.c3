// ============================================================================
// air4_read.c3 — the AIR 4.0 text reader: model, lexer, parser.
// ----------------------------------------------------------------------------
// AIR 4 text is THE interchange contract between the front end and the
// runtime, and until now the compiler never read its own output back: the
// emitter wrote text, and the only verifier lived in the separate C++ AIR
// tool. Phase 5 makes AIR an analysis site, and an analysis site starts with
// a model the compiler itself owns. This module parses .air text into a
// retained tree (module → defs → bodies → bindings + one end command) that
// the verifier (air4_verify.c3) and, later, the transformation framework
// consume.
//
// The grammar is the surface EBNF of specs/air.md and the shared lexical
// rules of specs/text.md, implemented literally:
//
//   file     = "air", "4.0", ";", "module", global, "{", {decl}, "}" ;
//   decl     = function | extern | gdef | gextern ;
//   function = ["pub"], "def", global, params, "->", type, "as", dest, body ;
//   extern   = "extern", "def", global, params, "->", type, ";" ;
//   gdef     = ["pub"], "global", global, ":", type, "=",
//              (natural | decimal | string), ":", type, ";" ;
//   gextern  = "extern", "global", global, ":", type, ";" ;
//   body     = "{", command, "}" ;
//   command  = {binding}, end ;
//   binding  = "let", local, {",", local}, "=", operation, ";" ;
//   end      = cut | if | join | jump | trap ;
//
// with the operator surface (twelve integer ops, four float ops, the ten
// conversions, load/store/addr/stack/vload/vstore, call/calli/fnptr/gptr/
// select/asm) and exactly the eight core types (i1, i8, i16, i32, i64, ptr,
// f32, f64). The lexical layer enforces what the spec demands: a BOM, a NUL
// byte, a leading-zero natural, an unknown escape and a string crossing a
// line are all errors; `air 4.0;` is matched as the exact version token,
// never as a float; `⟨⟩` and `< >` are the same cut punctuation; a sigil and
// its name are one token; `//` comments run to end of line. Any byte ≥ 0x80
// outside the two UTF-8 cut brackets is rejected — the core draft's names,
// strings and comments are byte-oriented.
//
// Parsing fails fast at the first error, reporting its position; everything
// past the grammar is the verifier's job. The model keeps every construct's
// source position so verifier diagnostics point at text.
// ============================================================================

module air4_read;

import pfront_core;

extern fn void* malloc(usz size);
extern fn void  free(void* ptr);
extern fn void* memcpy(void* dst, void* src, usz n);
extern fn int   printf(char* fmt, ...);

// ── the model ───────────────────────────────────────────────────────────────

// The eight core types. Widths are the spec's; ptr is 64 bits for bitcast.
enum A4Ty : int
{
    A4T_I1, A4T_I8, A4T_I16, A4T_I32, A4T_I64, A4T_PTR, A4T_F32, A4T_F64,
    A4T_NONE,   // "no annotation" marker, never a parsed type
}

enum A4ValKind : int { A4V_LOCAL, A4V_LIT }

struct A4Val
{
    A4ValKind kind;
    char*     name;     // LOCAL: the name, sigil stripped
    ulong     bits;     // LIT: the integer's bit pattern
    double    fdec;     // LIT: the decimal value, when decimal
    bool      is_dec;   // LIT: written as a decimal (float position only)
    char*     dec_text; // LIT: the exact decimal spelling (the writer re-emits
                        // it verbatim; a double has no shortest-round-trip
                        // formatter in the core draft)
    A4Ty      ty;       // LIT: always set; LOCAL: A4T_NONE (declared where bound)
}

struct A4Param
{
    char* name;
    A4Ty  ty;
}

// Every operation the surface grammar carries, one tag each.
enum A4Op : int
{
    // twelve integer ops + four float ops
    A4O_ADD, A4O_SUB, A4O_MUL, A4O_EQ, A4O_ULT, A4O_SLT,
    A4O_AND, A4O_OR, A4O_XOR, A4O_SHL, A4O_SAR, A4O_SHR,
    A4O_FDIV, A4O_FEQ, A4O_FLT, A4O_FLE,
    // conversions (annotated unary)
    A4O_TRUNC, A4O_ZEXT, A4O_SEXT, A4O_FPEXT, A4O_FPTRUNC,
    A4O_SITOFP, A4O_UITOFP, A4O_FPTOSI, A4O_FPTOUI, A4O_BITCAST,
    // memory (load/vload/stack annotate; store/addr/vstore do not)
    A4O_LOAD, A4O_VLOAD, A4O_STACK, A4O_STORE, A4O_ADDR, A4O_VSTORE,
    // control and function values
    A4O_CALL, A4O_CALLI, A4O_FNPTR, A4O_GPTR, A4O_SELECT, A4O_ASM,
}

// Classes the verifier dispatches on.
fn bool a4op_binary_int(A4Op op)
{
    return (op >= A4Op.A4O_ADD && op <= A4Op.A4O_SHR) && op != A4Op.A4O_EQ &&
           op != A4Op.A4O_ULT && op != A4Op.A4O_SLT;
}

fn bool a4op_compare(A4Op op)
{
    return op == A4Op.A4O_EQ || op == A4Op.A4O_ULT || op == A4Op.A4O_SLT ||
           op == A4Op.A4O_FEQ || op == A4Op.A4O_FLT || op == A4Op.A4O_FLE;
}

fn bool a4op_cvt(A4Op op)
{
    return op >= A4Op.A4O_TRUNC && op <= A4Op.A4O_BITCAST;
}

fn bool a4op_mem_annotated(A4Op op)
{
    return op == A4Op.A4O_LOAD || op == A4Op.A4O_VLOAD || op == A4Op.A4O_STACK;
}

fn bool a4op_mem_plain(A4Op op)
{
    return op == A4Op.A4O_STORE || op == A4Op.A4O_ADDR || op == A4Op.A4O_VSTORE;
}

// Ordered bindings: the state chain rides the binding list in order, and the
// optimizer may not reorder across them (specs/air.md, "ordered bindings").
fn bool a4op_ordered(A4Op op)
{
    return op == A4Op.A4O_CALL || op == A4Op.A4O_CALLI || op == A4Op.A4O_FNPTR ||
           op == A4Op.A4O_GPTR || op == A4Op.A4O_ASM || a4op_mem_annotated(op) ||
           a4op_mem_plain(op);
}

struct A4Instr
{
    A4Op   op;
    char** res;      // result names (sigils stripped); 1 everywhere except asm
    usz    nres;
    A4Val* args;
    usz    nargs;
    A4Ty   ann;      // the written result type where the grammar has one
    char*  callee;   // call / fnptr / gptr target (sigil stripped)
    char*  str1;     // asm template (unescaped bytes; escapes can make NULs)
    usz    str1_len;
    char*  str2;     // asm constraint list (same)
    usz    str2_len;
    int    line;
    int    col;
}

enum A4EndTag : int { A4E_CUT, A4E_IF, A4E_JOIN, A4E_JUMP, A4E_TRAP }

struct A4End
{
    A4EndTag  tag;
    A4Val     cutval;      // CUT: the transferred value; IF: the condition
    char*     dest;        // CUT / JOIN / JUMP destination (sigil stripped)
    A4Val*    args;        // JUMP arguments
    usz       nargs;
    A4Param*  jparams;     // JOIN parameters
    usz       jn;
    A4Body*   first;       // IF: then; JOIN: K (the continuation defined)
    A4Body*   second;      // IF: else; JOIN: C (where execution continues)
    int       line;
    int       col;
}

struct A4Body
{
    A4Instr** b;
    usz       nb;
    A4End*    end;
}

struct A4Def
{
    char*    name;
    bool     pub;
    A4Param* params;
    usz      np;
    A4Ty     ret;
    char*    as_dest;
    A4Body*  body;
    int      line;
}

struct A4Extern
{
    char*    name;
    A4Param* params;
    usz      np;
    bool     variadic;
    A4Ty     ret;
    int      line;
}

struct A4GDef
{
    char*  name;
    bool   pub;
    A4Ty   ty;       // the declared storage type
    bool   is_str;   // string byte-blob initialiser
    char*  sdata;
    usz    slen;
    ulong  bits;     // integer literal bits
    double fdec;     // decimal literal value
    bool   is_dec;
    char*  dec_text; // the decimal's exact spelling (writer re-emits verbatim)
    A4Ty   init_ty;  // the initialiser's written type
    int    line;
}

struct A4GExtern
{
    char* name;
    A4Ty  ty;
    int   line;
}

struct A4Module
{
    char*       name;
    A4Def**     defs;
    usz         ndef;
    A4Extern**  exts;
    usz         next_;
    A4GDef**    gdefs;
    usz         ngdef;
    A4GExtern** gext;
    usz         ngext;
}

struct A4Diag
{
    int   line;
    int   col;
    char* msg;
}

struct A4Stats
{
    usz defs;
    usz exts;
    usz globals;
    usz instrs;
    usz ends;
}

// ── shared token helpers (the reader and the verifier agree on these) ───────

fn bool a4_streq(char* a, char* b)
{
    if (a == null || b == null) { return a == b; }
    usz i = 0;
    while (a[i] != 0 && b[i] != 0) { if (a[i] != b[i]) { return false; } i++; }
    return a[i] == b[i];
}

fn int a4_ty_width(A4Ty t)
{
    if (t == A4Ty.A4T_I1) { return 1; }
    if (t == A4Ty.A4T_I8) { return 8; }
    if (t == A4Ty.A4T_I16) { return 16; }
    if (t == A4Ty.A4T_I32) { return 32; }
    if (t == A4Ty.A4T_F32) { return 32; }
    if (t == A4Ty.A4T_I64) { return 64; }
    if (t == A4Ty.A4T_PTR) { return 64; }
    if (t == A4Ty.A4T_F64) { return 64; }
    return 0;
}

fn bool a4_ty_is_int(A4Ty t)   { return t >= A4Ty.A4T_I1 && t <= A4Ty.A4T_I64; }
fn bool a4_ty_is_float(A4Ty t) { return t == A4Ty.A4T_F32 || t == A4Ty.A4T_F64; }

// ── the lexer ───────────────────────────────────────────────────────────────

enum A4Tk : int
{
    A4TK_EOF, A4TK_NAME, A4TK_GLOBAL, A4TK_LOCAL, A4TK_DEST,
    A4TK_NAT, A4TK_DEC, A4TK_STR, A4TK_ARROW, A4TK_DOTS,
    A4TK_CUTO, A4TK_CUTC, A4TK_BAR, A4TK_LP, A4TK_RP, A4TK_LB, A4TK_RB,
    A4TK_COMMA, A4TK_COLON, A4TK_SEMI, A4TK_EQ,
}

const usz A4_MAX_DIAGS = 16;

struct A4Lex
{
    char*  src;
    usz    len;
    usz    pos;
    int    line;
    int    col;
    // the current token
    A4Tk   tk;
    char*  tname;    // NAME / sigil token text (sigil stripped, arena copy)
    char*  traw;     // raw spelling of NAT / DEC (for the exact `4.0` check)
    ulong  tnat;
    double tdec;
    char*  tstr;     // STR: unescaped bytes, arena copy
    usz    tstrlen;
    int    tline;
    int    tcol;
    // diagnostics
    A4Diag*  diags;
    usz      ndiag;
    bool     failed;
    Arena*   a;
}

fn void A4Lex.err(A4Lex* l, int line, int col, char* msg)
{
    if (l.failed) { return; }   // fail fast: the first error is the report
    if (l.diags == null)
    {
        l.diags = (A4Diag*)l.a.alloc(A4_MAX_DIAGS * A4Diag::size, 8);
        if (l.diags == null) { l.failed = true; return; }
    }
    if (l.ndiag >= A4_MAX_DIAGS) { l.failed = true; return; }
    l.diags[l.ndiag].line = line;
    l.diags[l.ndiag].col = col;
    l.diags[l.ndiag].msg = msg;
    l.ndiag = l.ndiag + 1;
    l.failed = true;
}

fn char* A4Lex.dupn(A4Lex* l, char* s, usz n)
{
    char* d = (char*)l.a.alloc(n + 1, 1);
    if (d == null) { l.err(1, 1, (char*)"out of memory"); return (char*)""; }
    memcpy(d, s, n);
    d[n] = 0;
    return d;
}

// Skip whitespace and `//` comments, counting lines (CRLF is one newline).
fn void A4Lex.skip_trivia(A4Lex* l)
{
    while (l.pos < l.len)
    {
        int c = (int)l.src[l.pos] & 0xFF;
        if (c == 32 || c == 9)
        {
            l.col = l.col + 1;
            l.pos = l.pos + 1;
            continue;
        }
        if (c == 10)
        {
            l.line = l.line + 1;
            l.col = 0;
            l.pos = l.pos + 1;
            continue;
        }
        if (c == 13)
        {
            // CRLF is one newline: consume both halves here
            if (l.pos + 1 < l.len && ((int)l.src[l.pos + 1] & 0xFF) == 10) { l.pos = l.pos + 1; }
            l.line = l.line + 1;
            l.col = 0;
            l.pos = l.pos + 1;
            continue;
        }
        if (c == '/' && l.pos + 1 < l.len && ((int)l.src[l.pos + 1] & 0xFF) == '/')
        {
            while (l.pos < l.len)
            {
                int k = (int)l.src[l.pos] & 0xFF;
                if (k == 10 || k == 13) { break; }
                l.pos = l.pos + 1;
                l.col = l.col + 1;
            }
            continue;
        }
        break;
    }
}

// The only legal multi-byte tokens: ⟨ (U+27E8) and ⟩ (U+27E9), three bytes
// each. Any other byte ≥ 0x80 is rejected as malformed or illegal.
fn bool A4Lex.next(A4Lex* l)
{
    if (l.failed) { return false; }
    l.skip_trivia();
    l.tline = l.line;
    l.tcol = l.col;
    l.tname = null;
    l.traw = null;
    l.tstr = null;
    l.tstrlen = 0;
    if (l.pos >= l.len) { l.tk = A4Tk.A4TK_EOF; return true; }
    int c = (int)l.src[l.pos] & 0xFF;
    // sigils: @name %name ^name — one token
    if (c == 64 || c == 37 || c == 94)   // @ % ^
    {
        usz start = l.pos + 1;
        usz p = start;
        while (p < l.len)
        {
            int n = (int)l.src[p] & 0xFF;
            if ((n >= 65 && n <= 90) || (n >= 97 && n <= 122) || n == 95 ||
                (n >= 48 && n <= 57) || n == 46) { p = p + 1; continue; }
            break;
        }
        if (p == start) { l.err(l.line, l.col, (char*)"a sigil must be followed by a name"); return false; }
        l.tname = l.dupn(l.src + start, p - start);
        l.tk = c == 64 ? A4Tk.A4TK_GLOBAL : (c == 37 ? A4Tk.A4TK_LOCAL : A4Tk.A4TK_DEST);
        l.col = l.col + (int)(p - l.pos);
        l.pos = p;
        return true;
    }
    // numbers: natural (no leading zeros) or decimal
    if (c >= 48 && c <= 57)
    {
        usz p = l.pos;
        while (p < l.len)
        {
            int n = (int)l.src[p] & 0xFF;
            if (n >= 48 && n <= 57) { p = p + 1; continue; }
            break;
        }
        bool dec = p + 1 < l.len && ((int)l.src[p] & 0xFF) == 46 &&
                   ((int)l.src[p + 1] & 0xFF) >= 48 && ((int)l.src[p + 1] & 0xFF) <= 57;
        if (dec)
        {
            usz p2 = p + 1;
            while (p2 < l.len)
            {
                int n = (int)l.src[p2] & 0xFF;
                if (n >= 48 && n <= 57) { p2 = p2 + 1; continue; }
                break;
            }
            l.traw = l.dupn(l.src + l.pos, p2 - l.pos);
            double v = 0.0;
            for (usz k = l.pos; k < p; k++) { v = v * 10.0 + (double)((int)l.src[k] - 48); }
            double frac = 0.0;
            double scale = 1.0;
            for (usz k = p + 1; k < p2; k++)
            {
                frac = frac * 10.0 + (double)((int)l.src[k] - 48);
                scale = scale * 10.0;
            }
            l.tdec = v + frac / scale;
            l.tk = A4Tk.A4TK_DEC;
            l.col = l.col + (int)(p2 - l.pos);
            l.pos = p2;
            return true;
        }
        if (((int)l.src[l.pos] & 0xFF) == 48 && p - l.pos > 1)
        {
            l.err(l.line, l.col, (char*)"a natural has no leading zeros (01 is not a spelling)");
            return false;
        }
        l.traw = l.dupn(l.src + l.pos, p - l.pos);
        ulong v = 0;
        for (usz k = l.pos; k < p; k++) { v = v * 10 + (ulong)((int)l.src[k] - 48); }
        l.tnat = v;
        l.tk = A4Tk.A4TK_NAT;
        l.col = l.col + (int)(p - l.pos);
        l.pos = p;
        return true;
    }
    // strings
    if (c == 34)
    {
        usz p = l.pos + 1;
        usz cap = 16;
        char* buf = (char*)l.a.alloc(cap, 1);
        if (buf == null) { l.err(l.line, l.col, (char*)"out of memory"); return false; }
        usz n = 0;
        while (true)
        {
            if (p >= l.len) { l.err(l.line, l.col, (char*)"unterminated string"); return false; }
            int s = (int)l.src[p] & 0xFF;
            if (s == 10 || s == 13) { l.err(l.line, l.col, (char*)"a string never spans a line"); return false; }
            if (s == 34) { break; }
            if (s == 92)   // backslash
            {
                if (p + 1 >= l.len) { l.err(l.line, l.col, (char*)"unterminated escape"); return false; }
                int e = (int)l.src[p + 1] & 0xFF;
                int out;
                if (e == 34) { out = 34; }
                else if (e == 92) { out = 92; }
                else if (e == 110) { out = 10; }
                else if (e == 116) { out = 9; }
                else if (e == 114) { out = 13; }
                else if (e == 48) { out = 0; }
                else { l.err(l.line, l.col, (char*)"unknown string escape (only \\\" \\\\ \\n \\t \\r \\0 exist)"); return false; }
                if (n + 1 > cap)
                {
                    usz ncap = cap * 2;
                    char* nb = (char*)l.a.alloc(ncap, 1);
                    if (nb == null) { l.err(l.line, l.col, (char*)"out of memory"); return false; }
                    memcpy(nb, buf, n);
                    buf = nb;
                    cap = ncap;
                }
                buf[n] = (char)out;
                n = n + 1;
                p = p + 2;
                continue;
            }
            if (s < 32 || s == 127 || s >= 128) { l.err(l.line, l.col, (char*)"illegal byte in string (printable ASCII and the five escapes only)"); return false; }
            if (n + 1 > cap)
            {
                usz ncap = cap * 2;
                char* nb = (char*)l.a.alloc(ncap, 1);
                if (nb == null) { l.err(l.line, l.col, (char*)"out of memory"); return false; }
                memcpy(nb, buf, n);
                buf = nb;
                cap = ncap;
            }
            buf[n] = (char)s;
            n = n + 1;
            p = p + 1;
        }
        l.tstr = buf;
        l.tstrlen = n;
        l.tk = A4Tk.A4TK_STR;
        l.col = l.col + (int)(p + 1 - l.pos);
        l.pos = p + 1;
        return true;
    }
    // punctuation and the multi-byte cut brackets
    if (c == 45)   // '-'
    {
        if (l.pos + 1 < l.len && ((int)l.src[l.pos + 1] & 0xFF) == 62)
        {
            l.tk = A4Tk.A4TK_ARROW;
            l.col = l.col + 2;
            l.pos = l.pos + 2;
            return true;
        }
        l.err(l.line, l.col, (char*)"a bare '-' is not a token (negative literals do not exist; values are bit patterns)");
        return false;
    }
    if (c == 46 && l.pos + 2 < l.len && ((int)l.src[l.pos + 1] & 0xFF) == 46 &&
        ((int)l.src[l.pos + 2] & 0xFF) == 46)
    {
        l.tk = A4Tk.A4TK_DOTS;
        l.col = l.col + 3;
        l.pos = l.pos + 3;
        return true;
    }
    if (c == 0xE2 && l.pos + 2 < l.len &&
        ((int)l.src[l.pos + 1] & 0xFF) == 0x9F && ((int)l.src[l.pos + 2] & 0xFF) == 0xA8)
    {
        l.tk = A4Tk.A4TK_CUTO;
        l.col = l.col + 1;
        l.pos = l.pos + 3;
        return true;
    }
    if (c == 0xE2 && l.pos + 2 < l.len &&
        ((int)l.src[l.pos + 1] & 0xFF) == 0x9F && ((int)l.src[l.pos + 2] & 0xFF) == 0xA9)
    {
        l.tk = A4Tk.A4TK_CUTC;
        l.col = l.col + 1;
        l.pos = l.pos + 3;
        return true;
    }
    if (c == 60) { l.tk = A4Tk.A4TK_CUTO; l.col = l.col + 1; l.pos = l.pos + 1; return true; }
    if (c == 62) { l.tk = A4Tk.A4TK_CUTC; l.col = l.col + 1; l.pos = l.pos + 1; return true; }
    if (c == 124) { l.tk = A4Tk.A4TK_BAR; l.col = l.col + 1; l.pos = l.pos + 1; return true; }
    if (c == 40) { l.tk = A4Tk.A4TK_LP; l.col = l.col + 1; l.pos = l.pos + 1; return true; }
    if (c == 41) { l.tk = A4Tk.A4TK_RP; l.col = l.col + 1; l.pos = l.pos + 1; return true; }
    if (c == 123) { l.tk = A4Tk.A4TK_LB; l.col = l.col + 1; l.pos = l.pos + 1; return true; }
    if (c == 125) { l.tk = A4Tk.A4TK_RB; l.col = l.col + 1; l.pos = l.pos + 1; return true; }
    if (c == 44) { l.tk = A4Tk.A4TK_COMMA; l.col = l.col + 1; l.pos = l.pos + 1; return true; }
    if (c == 58) { l.tk = A4Tk.A4TK_COLON; l.col = l.col + 1; l.pos = l.pos + 1; return true; }
    if (c == 59) { l.tk = A4Tk.A4TK_SEMI; l.col = l.col + 1; l.pos = l.pos + 1; return true; }
    if (c == 61) { l.tk = A4Tk.A4TK_EQ; l.col = l.col + 1; l.pos = l.pos + 1; return true; }
    if (c >= 128 || c < 32 || c == 127)
    {
        l.err(l.line, l.col, (char*)"illegal byte (the core draft is byte-oriented outside the ⟨⟩ cut brackets)");
        return false;
    }
    // bare names: letter {letter | digit | .}
    if (!((c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95))
    {
        l.err(l.line, l.col, (char*)"unexpected character");
        return false;
    }
    usz p = l.pos;
    while (p < l.len)
    {
        int n = (int)l.src[p] & 0xFF;
        if ((n >= 65 && n <= 90) || (n >= 97 && n <= 122) || n == 95 ||
            (n >= 48 && n <= 57) || n == 46) { p = p + 1; continue; }
        break;
    }
    l.tname = l.dupn(l.src + l.pos, p - l.pos);
    l.tk = A4Tk.A4TK_NAME;
    l.col = l.col + (int)(p - l.pos);
    l.pos = p;
    return true;
}

// ── the parser ──────────────────────────────────────────────────────────────

struct A4Parse
{
    A4Lex*  l;
    Arena*  a;
    A4Stats stats;
}

fn bool A4Parse.at(A4Parse* p, A4Tk t) { return p.l.tk == t && !p.l.failed; }

fn bool A4Parse.eat(A4Parse* p, A4Tk t, char* what)
{
    if (p.l.failed) { return false; }
    if (p.l.tk != t)
    {
        p.l.err(p.l.tline, p.l.tcol, what);
        return false;
    }
    return p.l.next();
}

fn A4Ty A4Parse.parse_type(A4Parse* p)
{
    if (p.l.failed) { return A4Ty.A4T_NONE; }
    if (p.l.tk != A4Tk.A4TK_NAME)
    {
        p.l.err(p.l.tline, p.l.tcol, (char*)"expected a type (i1, i8, i16, i32, i64, ptr, f32, f64)");
        return A4Ty.A4T_NONE;
    }
    A4Ty t = A4Ty.A4T_NONE;
    if (a4_streq(p.l.tname, "i1")) { t = A4Ty.A4T_I1; }
    else if (a4_streq(p.l.tname, "i8")) { t = A4Ty.A4T_I8; }
    else if (a4_streq(p.l.tname, "i16")) { t = A4Ty.A4T_I16; }
    else if (a4_streq(p.l.tname, "i32")) { t = A4Ty.A4T_I32; }
    else if (a4_streq(p.l.tname, "i64")) { t = A4Ty.A4T_I64; }
    else if (a4_streq(p.l.tname, "ptr")) { t = A4Ty.A4T_PTR; }
    else if (a4_streq(p.l.tname, "f32")) { t = A4Ty.A4T_F32; }
    else if (a4_streq(p.l.tname, "f64")) { t = A4Ty.A4T_F64; }
    if (t == A4Ty.A4T_NONE)
    {
        p.l.err(p.l.tline, p.l.tcol, (char*)"unknown type spelling (the core draft has exactly i1 i8 i16 i32 i64 ptr f32 f64)");
        return A4Ty.A4T_NONE;
    }
    if (!p.l.next()) { return A4Ty.A4T_NONE; }
    return t;
}

fn bool A4Parse.parse_value(A4Parse* p, A4Val* out)
{
    out.kind = A4ValKind.A4V_LOCAL;
    out.name = null;
    out.bits = 0;
    out.fdec = 0.0;
    out.is_dec = false;
    out.dec_text = null;
    out.ty = A4Ty.A4T_NONE;
    if (p.l.failed) { return false; }
    if (p.l.tk == A4Tk.A4TK_LOCAL)
    {
        out.kind = A4ValKind.A4V_LOCAL;
        out.name = p.l.tname;
        return p.l.next();
    }
    if (p.l.tk == A4Tk.A4TK_NAT || p.l.tk == A4Tk.A4TK_DEC)
    {
        out.kind = A4ValKind.A4V_LIT;
        out.is_dec = p.l.tk == A4Tk.A4TK_DEC;
        out.fdec = out.is_dec ? p.l.tdec : 0.0;
        out.dec_text = out.is_dec ? p.l.traw : null;
        out.bits = out.is_dec ? 0 : p.l.tnat;
        if (!p.l.next()) { return false; }
        if (!p.eat(A4Tk.A4TK_COLON, (char*)"expected ':' and the literal's type")) { return false; }
        A4Ty t = p.parse_type();
        if (t == A4Ty.A4T_NONE) { return false; }
        // The literal's spelling must fit its type: a natural is unsigned
        // and lives in [0, 2^N) for an iN annotation; a decimal is a float
        // literal and is refused in an integer position. A natural with a
        // float annotation is the emitter's own spelling (sub(0:f64, ...)),
        // so it stays legal.
        if (air4_read::a4_ty_is_int(t))
        {
            if (out.is_dec)
            {
                p.l.err(p.l.tline, p.l.tcol, (char*)"a decimal literal is a float literal and is refused in an integer position");
                return false;
            }
            int w = air4_read::a4_ty_width(t);
            if (w < 64 && (out.bits >> w) != 0)
            {
                p.l.err(p.l.tline, p.l.tcol, (char*)"the literal is outside its type's range ([0, 2^N) for iN)");
                return false;
            }
        }
        out.ty = t;
        return true;
    }
    p.l.err(p.l.tline, p.l.tcol, (char*)"expected a value (a %local or a literal with its type)");
    return false;
}

fn bool A4Parse.parse_params(A4Parse* p, A4Param** out, usz* np, bool* variadic)
{
    *out = null;
    *np = 0;
    *variadic = false;
    if (!p.eat(A4Tk.A4TK_LP, (char*)"expected '(' to open the parameter list")) { return false; }
    if (p.l.tk == A4Tk.A4TK_RP) { return p.l.next(); }
    while (true)
    {
        if (p.l.failed) { return false; }
        if (p.l.tk == A4Tk.A4TK_DOTS)
        {
            *variadic = true;
            if (!p.l.next()) { return false; }
            break;
        }
        if (p.l.tk != A4Tk.A4TK_LOCAL)
        {
            p.l.err(p.l.tline, p.l.tcol, (char*)"expected a typed %param in the parameter list");
            return false;
        }
        char* nm = p.l.tname;
        if (!p.l.next()) { return false; }
        if (!p.eat(A4Tk.A4TK_COLON, (char*)"expected ':' and the parameter's type")) { return false; }
        A4Ty t = p.parse_type();
        if (t == A4Ty.A4T_NONE) { return false; }
        A4Param* np2 = (A4Param*)p.a.alloc((*np + 1) * A4Param::size, 8);
        if (np2 == null) { p.l.err(1, 1, (char*)"out of memory"); return false; }
        if (*np > 0) { memcpy(np2, *out, *np * A4Param::size); }
        np2[*np].name = nm;
        np2[*np].ty = t;
        *out = np2;
        *np = *np + 1;
        if (p.l.tk == A4Tk.A4TK_COMMA)
        {
            if (!p.l.next()) { return false; }
            continue;
        }
        break;
    }
    return p.eat(A4Tk.A4TK_RP, (char*)"expected ')' to close the parameter list");
}

fn bool A4Parse.parse_args(A4Parse* p, A4Val** out, usz* np)
{
    *out = null;
    *np = 0;
    if (!p.eat(A4Tk.A4TK_LP, (char*)"expected '(' to open the argument list")) { return false; }
    if (p.l.tk == A4Tk.A4TK_RP) { return p.l.next(); }
    while (true)
    {
        if (p.l.failed) { return false; }
        A4Val v;
        if (!p.parse_value(&v)) { return false; }
        A4Val* nv = (A4Val*)p.a.alloc((*np + 1) * A4Val::size, 8);
        if (nv == null) { p.l.err(1, 1, (char*)"out of memory"); return false; }
        if (*np > 0) { memcpy(nv, *out, *np * A4Val::size); }
        nv[*np] = v;
        *out = nv;
        *np = *np + 1;
        if (p.l.tk == A4Tk.A4TK_COMMA)
        {
            if (!p.l.next()) { return false; }
            continue;
        }
        break;
    }
    return p.eat(A4Tk.A4TK_RP, (char*)"expected ')' to close the argument list");
}

// operation = the whole right-hand side of a binding (no semicolon). The
// keyword surface decides the shape; every spelling is matched literally.
fn bool A4Parse.parse_op(A4Parse* p, A4Instr* in)
{
    in.op = A4Op.A4O_ADD;
    in.args = null;
    in.nargs = 0;
    in.ann = A4Ty.A4T_NONE;
    in.callee = null;
    in.str1 = null;
    in.str1_len = 0;
    in.str2 = null;
    in.str2_len = 0;
    if (p.l.failed) { return false; }
    if (p.l.tk != A4Tk.A4TK_NAME)
    {
        p.l.err(p.l.tline, p.l.tcol, (char*)"expected an operation");
        return false;
    }
    char* nm = p.l.tname;
    A4Op op = A4Op.A4O_ADD;
    bool known = true;
    if (a4_streq(nm, "add")) { op = A4Op.A4O_ADD; }
    else if (a4_streq(nm, "sub")) { op = A4Op.A4O_SUB; }
    else if (a4_streq(nm, "mul")) { op = A4Op.A4O_MUL; }
    else if (a4_streq(nm, "eq")) { op = A4Op.A4O_EQ; }
    else if (a4_streq(nm, "ult")) { op = A4Op.A4O_ULT; }
    else if (a4_streq(nm, "slt")) { op = A4Op.A4O_SLT; }
    else if (a4_streq(nm, "and")) { op = A4Op.A4O_AND; }
    else if (a4_streq(nm, "or")) { op = A4Op.A4O_OR; }
    else if (a4_streq(nm, "xor")) { op = A4Op.A4O_XOR; }
    else if (a4_streq(nm, "shl")) { op = A4Op.A4O_SHL; }
    else if (a4_streq(nm, "sar")) { op = A4Op.A4O_SAR; }
    else if (a4_streq(nm, "shr")) { op = A4Op.A4O_SHR; }
    else if (a4_streq(nm, "fdiv")) { op = A4Op.A4O_FDIV; }
    else if (a4_streq(nm, "feq")) { op = A4Op.A4O_FEQ; }
    else if (a4_streq(nm, "flt")) { op = A4Op.A4O_FLT; }
    else if (a4_streq(nm, "fle")) { op = A4Op.A4O_FLE; }
    else if (a4_streq(nm, "trunc")) { op = A4Op.A4O_TRUNC; }
    else if (a4_streq(nm, "zext")) { op = A4Op.A4O_ZEXT; }
    else if (a4_streq(nm, "sext")) { op = A4Op.A4O_SEXT; }
    else if (a4_streq(nm, "fpext")) { op = A4Op.A4O_FPEXT; }
    else if (a4_streq(nm, "fptrunc")) { op = A4Op.A4O_FPTRUNC; }
    else if (a4_streq(nm, "sitofp")) { op = A4Op.A4O_SITOFP; }
    else if (a4_streq(nm, "uitofp")) { op = A4Op.A4O_UITOFP; }
    else if (a4_streq(nm, "fptosi")) { op = A4Op.A4O_FPTOSI; }
    else if (a4_streq(nm, "fptoui")) { op = A4Op.A4O_FPTOUI; }
    else if (a4_streq(nm, "bitcast")) { op = A4Op.A4O_BITCAST; }
    else if (a4_streq(nm, "load")) { op = A4Op.A4O_LOAD; }
    else if (a4_streq(nm, "vload")) { op = A4Op.A4O_VLOAD; }
    else if (a4_streq(nm, "stack")) { op = A4Op.A4O_STACK; }
    else if (a4_streq(nm, "store")) { op = A4Op.A4O_STORE; }
    else if (a4_streq(nm, "addr")) { op = A4Op.A4O_ADDR; }
    else if (a4_streq(nm, "vstore")) { op = A4Op.A4O_VSTORE; }
    else if (a4_streq(nm, "select")) { op = A4Op.A4O_SELECT; }
    else if (a4_streq(nm, "fnptr")) { op = A4Op.A4O_FNPTR; }
    else if (a4_streq(nm, "gptr")) { op = A4Op.A4O_GPTR; }
    else if (a4_streq(nm, "call")) { op = A4Op.A4O_CALL; }
    else if (a4_streq(nm, "calli")) { op = A4Op.A4O_CALLI; }
    else if (a4_streq(nm, "asm")) { op = A4Op.A4O_ASM; }
    else { known = false; }
    if (!known)
    {
        p.l.err(p.l.tline, p.l.tcol, (char*)"unknown operation spelling");
        return false;
    }
    in.op = op;
    if (!p.l.next()) { return false; }
    // argument shapes by class
    if (a4op_binary_int(op) || a4op_compare(op) || op == A4Op.A4O_FDIV ||
        a4op_mem_plain(op) || op == A4Op.A4O_SELECT)
    {
        // (v, v) — select has three
        bool sel = op == A4Op.A4O_SELECT;
        if (!p.eat(A4Tk.A4TK_LP, (char*)"expected '(' to open the operands")) { return false; }
        usz want = sel ? 3 : 2;
        A4Val* args = (A4Val*)p.a.alloc(want * A4Val::size, 8);
        if (args == null) { p.l.err(1, 1, (char*)"out of memory"); return false; }
        for (usz k = 0; k < want; k++)
        {
            if (!p.parse_value(&args[k])) { return false; }
            if (k + 1 < want && !p.eat(A4Tk.A4TK_COMMA, (char*)"expected ',' between operands")) { return false; }
        }
        in.args = args;
        in.nargs = want;
        return p.eat(A4Tk.A4TK_RP, (char*)"expected ')' to close the operands");
    }
    if (a4op_cvt(op) || a4op_mem_annotated(op))
    {
        // (v) : type
        if (!p.eat(A4Tk.A4TK_LP, (char*)"expected '(' to open the operand")) { return false; }
        A4Val* args = (A4Val*)p.a.alloc(A4Val::size, 8);
        if (args == null) { p.l.err(1, 1, (char*)"out of memory"); return false; }
        if (!p.parse_value(&args[0])) { return false; }
        in.args = args;
        in.nargs = 1;
        if (!p.eat(A4Tk.A4TK_RP, (char*)"expected ')' to close the operand")) { return false; }
        if (!p.eat(A4Tk.A4TK_COLON, (char*)"expected ':' and the result type")) { return false; }
        A4Ty t = p.parse_type();
        if (t == A4Ty.A4T_NONE) { return false; }
        in.ann = t;
        return true;
    }
    if (op == A4Op.A4O_CALL)
    {
        if (p.l.tk != A4Tk.A4TK_GLOBAL)
        {
            p.l.err(p.l.tline, p.l.tcol, (char*)"expected the callee @global");
            return false;
        }
        in.callee = p.l.tname;
        if (!p.l.next()) { return false; }
        return p.parse_args(&in.args, &in.nargs);
    }
    if (op == A4Op.A4O_CALLI)
    {
        if (!p.parse_args(&in.args, &in.nargs)) { return false; }
        if (!p.eat(A4Tk.A4TK_COLON, (char*)"expected ':' and the result type")) { return false; }
        A4Ty t = p.parse_type();
        if (t == A4Ty.A4T_NONE) { return false; }
        in.ann = t;
        return true;
    }
    if (op == A4Op.A4O_FNPTR || op == A4Op.A4O_GPTR)
    {
        // the emitter (and the corpus) spell the parenthesised form:
        //   fnptr(@name) : ptr    gptr(@name) : ptr
        if (!p.eat(A4Tk.A4TK_LP, (char*)"expected '(' around the @global")) { return false; }
        if (p.l.tk != A4Tk.A4TK_GLOBAL)
        {
            p.l.err(p.l.tline, p.l.tcol, (char*)"expected a @global here");
            return false;
        }
        in.callee = p.l.tname;
        if (!p.l.next()) { return false; }
        if (!p.eat(A4Tk.A4TK_RP, (char*)"expected ')' after the @global")) { return false; }
        if (!p.eat(A4Tk.A4TK_COLON, (char*)"expected ':' and the result type")) { return false; }
        A4Ty t = p.parse_type();
        if (t == A4Ty.A4T_NONE) { return false; }
        in.ann = t;
        return true;
    }
    if (op == A4Op.A4O_ASM)
    {
        if (p.l.tk != A4Tk.A4TK_STR)
        {
            p.l.err(p.l.tline, p.l.tcol, (char*)"expected the asm template string");
            return false;
        }
        in.str1 = p.l.tstr;
        in.str1_len = p.l.tstrlen;
        if (!p.l.next()) { return false; }
        if (!p.eat(A4Tk.A4TK_COMMA, (char*)"expected ',' between the asm strings")) { return false; }
        if (p.l.tk != A4Tk.A4TK_STR)
        {
            p.l.err(p.l.tline, p.l.tcol, (char*)"expected the asm constraint string");
            return false;
        }
        in.str2 = p.l.tstr;
        in.str2_len = p.l.tstrlen;
        if (!p.l.next()) { return false; }
        if (!p.eat(A4Tk.A4TK_COMMA, (char*)"expected ',' between the constraint list and the operands")) { return false; }
        if (!p.parse_args(&in.args, &in.nargs)) { return false; }
        if (!p.eat(A4Tk.A4TK_COLON, (char*)"expected ':' and the result type")) { return false; }
        A4Ty t = p.parse_type();
        if (t == A4Ty.A4T_NONE) { return false; }
        in.ann = t;
        return true;
    }
    p.l.err(p.l.tline, p.l.tcol, (char*)"unhandled operation class");
    return false;
}

fn A4End* A4Parse.parse_end(A4Parse* p)
{
    if (p.l.failed) { return null; }
    A4End* e = (A4End*)p.a.alloc(A4End::size, 8);
    if (e == null) { p.l.err(1, 1, (char*)"out of memory"); return null; }
    e.tag = A4EndTag.A4E_TRAP;
    e.dest = null;
    e.args = null;
    e.nargs = 0;
    e.jparams = null;
    e.jn = 0;
    e.first = null;
    e.second = null;
    e.line = p.l.tline;
    e.col = p.l.tcol;
    if (p.l.tk == A4Tk.A4TK_CUTO)
    {
        e.tag = A4EndTag.A4E_CUT;
        if (!p.l.next()) { return null; }
        if (!p.parse_value(&e.cutval)) { return null; }
        if (!p.eat(A4Tk.A4TK_BAR, (char*)"expected '|' between the cut's value and destination")) { return null; }
        if (p.l.tk != A4Tk.A4TK_DEST) { p.l.err(p.l.tline, p.l.tcol, (char*)"expected a ^destination after the cut's value"); return null; }
        e.dest = p.l.tname;
        if (!p.l.next()) { return null; }
        if (!p.eat(A4Tk.A4TK_CUTC, (char*)"expected '⟩' to close the cut")) { return null; }
        p.stats.ends = p.stats.ends + 1;
        return e;
    }
    if (p.l.tk == A4Tk.A4TK_NAME && a4_streq(p.l.tname, "if"))
    {
        e.tag = A4EndTag.A4E_IF;
        if (!p.l.next()) { return null; }
        if (!p.parse_value(&e.cutval)) { return null; }
        e.first = p.parse_body();
        if (e.first == null) { return null; }
        if (p.l.tk != A4Tk.A4TK_NAME || !a4_streq(p.l.tname, "else"))
        {
            p.l.err(p.l.tline, p.l.tcol, (char*)"expected 'else' and the second body");
            return null;
        }
        if (!p.l.next()) { return null; }
        e.second = p.parse_body();
        if (e.second == null) { return null; }
        p.stats.ends = p.stats.ends + 1;
        return e;
    }
    if (p.l.tk == A4Tk.A4TK_NAME && a4_streq(p.l.tname, "join"))
    {
        e.tag = A4EndTag.A4E_JOIN;
        if (!p.l.next()) { return null; }
        if (p.l.tk != A4Tk.A4TK_DEST) { p.l.err(p.l.tline, p.l.tcol, (char*)"expected the join's ^destination"); return null; }
        e.dest = p.l.tname;
        if (!p.l.next()) { return null; }
        bool jvar = false;   // joins take exact parameters; no variadic tail
        if (!p.parse_params(&e.jparams, &e.jn, &jvar)) { return null; }
        e.first = p.parse_body();
        if (e.first == null) { return null; }
        if (p.l.tk != A4Tk.A4TK_NAME || !a4_streq(p.l.tname, "in"))
        {
            p.l.err(p.l.tline, p.l.tcol, (char*)"expected 'in' and the join's continuation body");
            return null;
        }
        if (!p.l.next()) { return null; }
        e.second = p.parse_body();
        if (e.second == null) { return null; }
        p.stats.ends = p.stats.ends + 1;
        return e;
    }
    if (p.l.tk == A4Tk.A4TK_NAME && a4_streq(p.l.tname, "jump"))
    {
        e.tag = A4EndTag.A4E_JUMP;
        if (!p.l.next()) { return null; }
        if (p.l.tk != A4Tk.A4TK_DEST) { p.l.err(p.l.tline, p.l.tcol, (char*)"expected the jump's ^destination"); return null; }
        e.dest = p.l.tname;
        if (!p.l.next()) { return null; }
        if (!p.parse_args(&e.args, &e.nargs)) { return null; }
        if (!p.eat(A4Tk.A4TK_SEMI, (char*)"expected ';' after the jump")) { return null; }
        p.stats.ends = p.stats.ends + 1;
        return e;
    }
    if (p.l.tk == A4Tk.A4TK_NAME && a4_streq(p.l.tname, "trap"))
    {
        e.tag = A4EndTag.A4E_TRAP;
        if (!p.l.next()) { return null; }
        if (!p.eat(A4Tk.A4TK_SEMI, (char*)"expected ';' after trap")) { return null; }
        p.stats.ends = p.stats.ends + 1;
        return e;
    }
    p.l.err(p.l.tline, p.l.tcol, (char*)"expected a final command (cut, if, join, jump or trap)");
    return null;
}

fn A4Body* A4Parse.parse_body(A4Parse* p)
{
    if (!p.eat(A4Tk.A4TK_LB, (char*)"expected '{' to open the body")) { return null; }
    A4Body* b = (A4Body*)p.a.alloc(A4Body::size, 8);
    if (b == null) { p.l.err(1, 1, (char*)"out of memory"); return null; }
    b.b = null;
    b.nb = 0;
    b.end = null;
    while (p.l.tk == A4Tk.A4TK_NAME && a4_streq(p.l.tname, "let"))
    {
        if (!p.l.next()) { return null; }
        A4Instr* in = (A4Instr*)p.a.alloc(A4Instr::size, 8);
        if (in == null) { p.l.err(1, 1, (char*)"out of memory"); return null; }
        in.op = A4Op.A4O_ADD;
        in.res = null;
        in.nres = 0;
        in.args = null;
        in.nargs = 0;
        in.ann = A4Ty.A4T_NONE;
        in.callee = null;
        in.str1 = null;
        in.str1_len = 0;
        in.str2 = null;
        in.str2_len = 0;
        in.line = p.l.tline;
        in.col = p.l.tcol;
        // let local {, local} = operation ;
        char** res = (char**)p.a.alloc(8 * usz::size, 8);
        if (res == null) { p.l.err(1, 1, (char*)"out of memory"); return null; }
        usz nres = 0;
        while (true)
        {
            if (p.l.failed) { return null; }
            if (p.l.tk != A4Tk.A4TK_LOCAL)
            {
                p.l.err(p.l.tline, p.l.tcol, (char*)"expected the binding's %local");
                return null;
            }
            if (nres >= 8) { p.l.err(p.l.tline, p.l.tcol, (char*)"more than eight bound results"); return null; }
            res[nres] = p.l.tname;
            nres = nres + 1;
            if (!p.l.next()) { return null; }
            if (p.l.tk == A4Tk.A4TK_COMMA) { if (!p.l.next()) { return null; } continue; }
            break;
        }
        if (!p.eat(A4Tk.A4TK_EQ, (char*)"expected '=' between the bound names and the operation")) { return null; }
        if (!p.parse_op(in)) { return null; }
        in.res = res;
        in.nres = nres;
        if (!p.eat(A4Tk.A4TK_SEMI, (char*)"expected ';' after the binding")) { return null; }
        A4Instr** nb = (A4Instr**)p.a.alloc((b.nb + 1) * usz::size, 8);
        if (nb == null) { p.l.err(1, 1, (char*)"out of memory"); return null; }
        if (b.nb > 0) { memcpy(nb, b.b, b.nb * usz::size); }
        nb[b.nb] = in;
        b.b = nb;
        b.nb = b.nb + 1;
        p.stats.instrs = p.stats.instrs + 1;
    }
    A4End* e = p.parse_end();
    if (e == null) { return null; }
    b.end = e;
    if (!p.eat(A4Tk.A4TK_RB, (char*)"expected '}' to close the body")) { return null; }
    return b;
}

fn bool A4Parse.parse_module(A4Parse* p, char* text, usz len, A4Module** out, A4Diag** diags, usz* ndiag)
{
    A4Lex* l = (A4Lex*)p.a.alloc(A4Lex::size, 8);
    if (l == null) { return false; }
    l.src = text;
    l.len = len;
    l.pos = 0;
    l.line = 1;
    l.col = 0;
    l.diags = null;
    l.ndiag = 0;
    l.failed = false;
    l.a = p.a;
    p.l = l;

    // Byte-level pre-checks the spec puts on the FILE, not on a token: no
    // BOM, no embedded NUL. The lexer rejects any other ≥0x80 byte.
    if (len >= 3 && ((int)text[0] & 0xFF) == 0xEF && ((int)text[1] & 0xFF) == 0xBB &&
        ((int)text[2] & 0xFF) == 0xBF)
    {
        l.err(1, 1, (char*)"the file starts with a byte-order mark; the draft rejects one");
    }
    for (usz k = 0; k < len; k++)
    {
        if (((int)text[k] & 0xFF) == 0) { l.err(1, 1, (char*)"embedded NUL byte"); break; }
    }

    if (!l.next()) { *diags = l.diags; *ndiag = l.ndiag; return false; }
    // header: exactly `air 4.0 ;`
    if (l.tk != A4Tk.A4TK_NAME || !a4_streq(l.tname, "air"))
    {
        l.err(l.tline, l.tcol, (char*)"expected the header 'air 4.0;'");
        *diags = l.diags; *ndiag = l.ndiag; return false;
    }
    if (!l.next()) { *diags = l.diags; *ndiag = l.ndiag; return false; }
    if (l.tk != A4Tk.A4TK_DEC || l.traw == null || !a4_streq(l.traw, "4.0"))
    {
        l.err(l.tline, l.tcol, (char*)"the version token is exactly 4.0 (4.00, 4.1 and 4 are different tokens and all rejected)");
        *diags = l.diags; *ndiag = l.ndiag; return false;
    }
    if (!l.next()) { *diags = l.diags; *ndiag = l.ndiag; return false; }
    if (!p.eat(A4Tk.A4TK_SEMI, (char*)"expected ';' after the version")) { *diags = l.diags; *ndiag = l.ndiag; return false; }
    if (l.tk != A4Tk.A4TK_NAME || !a4_streq(l.tname, "module"))
    {
        l.err(l.tline, l.tcol, (char*)"expected 'module'");
        *diags = l.diags; *ndiag = l.ndiag; return false;
    }
    if (!l.next()) { *diags = l.diags; *ndiag = l.ndiag; return false; }
    if (l.tk != A4Tk.A4TK_GLOBAL)
    {
        l.err(l.tline, l.tcol, (char*)"expected the module's @name");
        *diags = l.diags; *ndiag = l.ndiag; return false;
    }
    A4Module* m = (A4Module*)p.a.alloc(A4Module::size, 8);
    if (m == null) { *diags = l.diags; *ndiag = l.ndiag; return false; }
    m.name = l.tname;
    m.defs = null;
    m.ndef = 0;
    m.exts = null;
    m.next_ = 0;
    m.gdefs = null;
    m.ngdef = 0;
    m.gext = null;
    m.ngext = 0;
    if (!l.next()) { *diags = l.diags; *ndiag = l.ndiag; return false; }
    if (!p.eat(A4Tk.A4TK_LB, (char*)"expected '{' to open the module")) { *diags = l.diags; *ndiag = l.ndiag; return false; }

    // declarations
    while (l.tk != A4Tk.A4TK_RB && l.tk != A4Tk.A4TK_EOF)
    {
        if (l.failed) { break; }
        bool pub = false;
        if (l.tk == A4Tk.A4TK_NAME && a4_streq(l.tname, "pub"))
        {
            pub = true;
            if (!l.next()) { break; }
        }
        if (l.tk != A4Tk.A4TK_NAME)
        {
            l.err(l.tline, l.tcol, (char*)"expected a declaration (def, extern def, global or extern global)");
            break;
        }
        if (a4_streq(l.tname, "def"))
        {
            if (!l.next()) { break; }
            if (l.tk != A4Tk.A4TK_GLOBAL) { l.err(l.tline, l.tcol, (char*)"expected the function's @name"); break; }
            A4Def* d = (A4Def*)p.a.alloc(A4Def::size, 8);
            if (d == null) { break; }
            d.name = l.tname;
            d.pub = pub;
            d.line = l.tline;
            d.params = null;
            d.np = 0;
            if (!l.next()) { break; }
            bool var_unused = false;
            if (!p.parse_params(&d.params, &d.np, &var_unused)) { break; }
            if (!p.eat(A4Tk.A4TK_ARROW, (char*)"expected '->' and the return type")) { break; }
            d.ret = p.parse_type();
            if (d.ret == A4Ty.A4T_NONE) { break; }
            if (l.tk != A4Tk.A4TK_NAME || !a4_streq(l.tname, "as"))
            {
                l.err(l.tline, l.tcol, (char*)"expected 'as' and the return destination");
                break;
            }
            if (!l.next()) { break; }
            if (l.tk != A4Tk.A4TK_DEST) { l.err(l.tline, l.tcol, (char*)"expected the return ^destination"); break; }
            d.as_dest = l.tname;
            if (!l.next()) { break; }
            d.body = p.parse_body();
            if (d.body == null) { break; }
            A4Def** nd = (A4Def**)p.a.alloc((m.ndef + 1) * usz::size, 8);
            if (nd == null) { break; }
            if (m.ndef > 0) { memcpy(nd, m.defs, m.ndef * usz::size); }
            nd[m.ndef] = d;
            m.defs = nd;
            m.ndef = m.ndef + 1;
            p.stats.defs = p.stats.defs + 1;
            continue;
        }
        if (a4_streq(l.tname, "extern"))
        {
            if (!l.next()) { break; }
            if (l.tk == A4Tk.A4TK_NAME && a4_streq(l.tname, "global"))
            {
                // extern global @g : T ;
                if (!l.next()) { break; }
                if (l.tk != A4Tk.A4TK_GLOBAL) { l.err(l.tline, l.tcol, (char*)"expected the global extern's @name"); break; }
                A4GExtern* gx = (A4GExtern*)p.a.alloc(A4GExtern::size, 8);
                if (gx == null) { break; }
                gx.name = l.tname;
                gx.line = l.tline;
                if (!l.next()) { break; }
                if (!p.eat(A4Tk.A4TK_COLON, (char*)"expected ':' and the global extern's type")) { break; }
                gx.ty = p.parse_type();
                if (gx.ty == A4Ty.A4T_NONE) { break; }
                if (!p.eat(A4Tk.A4TK_SEMI, (char*)"expected ';' after the global extern")) { break; }
                A4GExtern** ngx = (A4GExtern**)p.a.alloc((m.ngext + 1) * usz::size, 8);
                if (ngx == null) { break; }
                if (m.ngext > 0) { memcpy(ngx, m.gext, m.ngext * usz::size); }
                ngx[m.ngext] = gx;
                m.gext = ngx;
                m.ngext = m.ngext + 1;
                p.stats.globals = p.stats.globals + 1;
                continue;
            }
            if (l.tk != A4Tk.A4TK_NAME || !a4_streq(l.tname, "def"))
            {
                l.err(l.tline, l.tcol, (char*)"expected 'def' or 'global' after 'extern'");
                break;
            }
            if (!l.next()) { break; }
            if (l.tk != A4Tk.A4TK_GLOBAL) { l.err(l.tline, l.tcol, (char*)"expected the extern's @name"); break; }
            A4Extern* e = (A4Extern*)p.a.alloc(A4Extern::size, 8);
            if (e == null) { break; }
            e.name = l.tname;
            e.line = l.tline;
            e.variadic = false;
            e.params = null;
            e.np = 0;
            if (!l.next()) { break; }
            if (!p.parse_params(&e.params, &e.np, &e.variadic)) { break; }
            if (!p.eat(A4Tk.A4TK_ARROW, (char*)"expected '->' and the return type")) { break; }
            e.ret = p.parse_type();
            if (e.ret == A4Ty.A4T_NONE) { break; }
            if (!p.eat(A4Tk.A4TK_SEMI, (char*)"expected ';' after the extern declaration")) { break; }
            A4Extern** ne = (A4Extern**)p.a.alloc((m.next_ + 1) * usz::size, 8);
            if (ne == null) { break; }
            if (m.next_ > 0) { memcpy(ne, m.exts, m.next_ * usz::size); }
            ne[m.next_] = e;
            m.exts = ne;
            m.next_ = m.next_ + 1;
            p.stats.exts = p.stats.exts + 1;
            continue;
        }
        if (a4_streq(l.tname, "global"))
        {
            if (!l.next()) { break; }
            if (l.tk != A4Tk.A4TK_GLOBAL) { l.err(l.tline, l.tcol, (char*)"expected the global's @name"); break; }
            A4GDef* g = (A4GDef*)p.a.alloc(A4GDef::size, 8);
            if (g == null) { break; }
            g.name = l.tname;
            g.pub = pub;
            g.is_str = false;
            g.is_dec = false;
            g.bits = 0;
            g.fdec = 0.0;
            g.dec_text = null;
            g.sdata = null;
            g.slen = 0;
            g.line = l.tline;
            if (!l.next()) { break; }
            if (!p.eat(A4Tk.A4TK_COLON, (char*)"expected ':' and the storage type")) { break; }
            g.ty = p.parse_type();
            if (g.ty == A4Ty.A4T_NONE) { break; }
            if (!p.eat(A4Tk.A4TK_EQ, (char*)"expected '=' and the initialiser")) { break; }
            if (l.tk == A4Tk.A4TK_STR)
            {
                g.is_str = true;
                g.sdata = l.tstr;
                g.slen = l.tstrlen;
                if (!l.next()) { break; }
            }
            else if (l.tk == A4Tk.A4TK_NAT || l.tk == A4Tk.A4TK_DEC)
            {
                g.is_dec = l.tk == A4Tk.A4TK_DEC;
                g.fdec = g.is_dec ? l.tdec : 0.0;
                g.dec_text = g.is_dec ? l.traw : null;
                g.bits = g.is_dec ? 0 : l.tnat;
                if (!l.next()) { break; }
            }
            else
            {
                l.err(l.tline, l.tcol, (char*)"a global's initialiser is a natural, a decimal or a string");
                break;
            }
            if (!p.eat(A4Tk.A4TK_COLON, (char*)"expected ':' and the initialiser's type")) { break; }
            g.init_ty = p.parse_type();
            if (g.init_ty == A4Ty.A4T_NONE) { break; }
            if (!p.eat(A4Tk.A4TK_SEMI, (char*)"expected ';' after the global definition")) { break; }
            A4GDef** ng = (A4GDef**)p.a.alloc((m.ngdef + 1) * usz::size, 8);
            if (ng == null) { break; }
            if (m.ngdef > 0) { memcpy(ng, m.gdefs, m.ngdef * usz::size); }
            ng[m.ngdef] = g;
            m.gdefs = ng;
            m.ngdef = m.ngdef + 1;
            p.stats.globals = p.stats.globals + 1;
            continue;
        }
        l.err(l.tline, l.tcol, (char*)"unknown declaration (def, extern def, global, extern global)");
        break;
    }
    if (!l.failed)
    {
        if (l.tk != A4Tk.A4TK_RB)
        {
            l.err(l.tline, l.tcol, (char*)"expected '}' to close the module");
        }
        else
        {
            if (!l.next()) { }
            if (!l.failed && l.tk != A4Tk.A4TK_EOF)
            {
                l.err(l.tline, l.tcol, (char*)"trailing tokens after the module (a file is exactly one module)");
            }
        }
    }
    *diags = l.diags;
    *ndiag = l.ndiag;
    *out = l.failed ? null : m;
    return !l.failed;
}

// The one entry: read `text` into a retained module on `a`. On any error the
// diagnostics carry position and reason, `*out` stays null and false comes
// back; stats are best-effort up to the failure point.
fn bool air4_read_module(Arena* a, char* text, usz len, A4Module** out,
                         A4Diag** diags, usz* ndiag, A4Stats* stats)
{
    A4Parse p;
    p.l = null;
    p.a = a;
    p.stats.defs = 0;
    p.stats.exts = 0;
    p.stats.globals = 0;
    p.stats.instrs = 0;
    p.stats.ends = 0;
    A4Module* m = null;
    bool ok = p.parse_module(text, len, &m, diags, ndiag);
    *stats = p.stats;
    *out = m;
    return ok && m != null;
}
