// Pfront -> AIR 4.0 emitter.
//
// Pride is untyped by design. This emitter lowers the recognized Pfront AST
// fragment into checked AIR 4: integer/bool/char scalar values, direct same
// module calls, and structured control flow (if / while / for / match)
// expressed with AIR's ANF bindings, cuts, joins and jumps. Output is built
// in memory and published atomically; a refusal reports a source location,
// deletes any stale artifact, and writes nothing. This is not a replacement
// for the AIR 3.0/3.1 paths; support grows here one family at a time.
module air4_emit;
import pfront_core;
import pfront_lex;
import pfront_constfold;
extern fn void* fopen(char* path, char* mode);
extern fn int fputs(char* text, void* stream);
extern fn int fclose(void* stream);
extern fn int remove(char* path);
extern fn int rename(char* old_path, char* new_path);
extern fn int snprintf(char* buf, usz cap, char* fmt, ...);
extern fn int printf(char* fmt, ...);
extern fn void* malloc(usz size);
extern fn void* calloc(usz count, usz size);
extern fn void* realloc(void* p, usz size);
extern fn void free(void* p);

alias Node = pfront_core::PNode;
alias Nk = pfront_core::NodeKind;
alias Tk = pfront_lex::TokenType;

// ── small helpers ───────────────────────────────────────────────────────────

fn usz xlen(char* s)
{
    usz n = 0;
    if (s == null) { return 0; }
    while (s[n] != 0) { n = n + 1; }
    return n;
}

fn bool same(char* a, char* b)
{
    if (a == null || b == null) { return a == b; }
    usz i = 0;
    while (a[i] != 0 && b[i] != 0)
    {
        if (a[i] != b[i]) { return false; }
        i = i + 1;
    }
    return a[i] == b[i];
}

fn bool global_name(char* name)
{
    if (name == null || name[0] == 0) { return false; }
    for (usz i = 0; name[i] != 0; i++)
    {
        char c = name[i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
              (c >= '0' && c <= '9') || c == '_')) { return false; }
    }
    return true;
}

// First clause's pattern — decides tuple-input arity (spread params when the
// pattern is a tuple pattern, a single tuple parameter otherwise).
fn Node* first_clause_pat(Node* decl)
{
    for (usz i = 0; i < decl.child_count; i++)
    {
        Node* cl = decl.children[i];
        if (cl != null && cl.kind == Nk.N_CLAUSE && cl.child_count >= 1)
        {
            return cl.children[0];
        }
    }
    return null;
}

// AIR identifiers must be ASCII; escape offending bytes as _xHH so unicode
// source names (utf8_ident) keep a deterministic, unique AIR spelling.
fn bool san_name(char* dst, usz cap, char* src)
{
    if (dst == null || cap == 0) { return false; }
    if (src == null || src[0] == 0) { dst[0] = 0; return false; }
    if (global_name(src))
    {
        copy_str(dst, cap, src);
        return true;
    }
    usz o = 0;
    for (usz i = 0; src[i] != 0 && o + 5 < cap; i++)
    {
        char ch = src[i];
        if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
            (ch >= '0' && ch <= '9') || ch == '_')
        {
            dst[o] = ch;
            o = o + 1;
        }
        else
        {
            int b = (int)ch;
            char[8] hx;
            snprintf(&hx[0], 8, "_x%02x", b);
            for (usz k = 0; k < 4 && o + 1 < cap; k++)
            {
                dst[o] = hx[k];
                o = o + 1;
            }
        }
    }
    dst[o] = 0;
    return o > 0;
}


// A string / byte-string token is the raw lexeme (`"a\n"` including the
// quotes and the backslash escapes).  The AIR 4 emitter is its own side of
// the AIR boundary (checker retired to legacy/tests/air/boundary.sh): it may
// not import the AIR 3.1
// lowering, so the lexeme decoding lives here.  Same rules: optional `b`
// prefix, surrounding quotes, and the escapes \\ \" \' \n \t \r \0 \xHH.
fn usz a4_lit_decode(char* s, usz len, char* buf)
{
    usz i = 0; usz end = len; usz o = 0;
    if (len > 1 && s[0] == 'b' && s[1] == '"') { i = 1; }
    if (i < len && s[i] == '"') { i++; if (end > i && s[end - 1] == '"') { end--; } }
    while (i < end)
    {
        char c = s[i]; i++;
        if (c != '\\' || i >= end) { buf[o] = c; o++; continue; }
        char e = s[i]; i++;
        switch (e)
        {
            case 'n': buf[o] = '\n'; o++;
            case 't': buf[o] = '\t'; o++;
            case 'r': buf[o] = '\r'; o++;
            case '0': buf[o] = (char)0; o++;
            case 'x':
            {
                int v = 0; int nd = 0;
                while (nd < 2 && i < end)
                {
                    char h = s[i]; int d = -1;
                    if (h >= '0' && h <= '9') { d = h - '0'; }
                    else if (h >= 'a' && h <= 'f') { d = h - 'a' + 10; }
                    else if (h >= 'A' && h <= 'F') { d = h - 'A' + 10; }
                    if (d < 0) { break; }
                    v = v * 16 + d; i++; nd++;
                }
                buf[o] = (char)v; o++;
            }
            default: buf[o] = e; o++;
        }
    }
    return o;
}

// Reinterpret a double's bits as an integer (no bitcast intrinsic in C3):
// the same byte-copy trick theory_term uses.
fn ulong f64_bits(double v)
{
    ulong out = 0;
    char* src = (char*)&v;
    char* dst = (char*)&out;
    for (usz i = 0; i < 8; i++) { dst[i] = src[i]; }
    return out;
}

fn void copy_str(char* dst, usz cap, char* src)
{
    if (cap == 0) { return; }
    usz i = 0;
    while (src != null && src[i] != 0 && i + 1 < cap) { dst[i] = src[i]; i = i + 1; }
    dst[i] = 0;
}

fn void append_str(char* dst, usz cap, char* src)
{
    usz i = xlen(dst);
    usz j = 0;
    while (src != null && src[j] != 0 && i + 1 < cap) { dst[i] = src[j]; i = i + 1; j = j + 1; }
    dst[i] = 0;
}

// ── growable buffer ─────────────────────────────────────────────────────────

struct Buf { char* data; usz len; usz cap; }

// Latched by any text-buffer allocation failure. A dropped chunk would otherwise
// publish a silently truncated .air file, so emit() turns this into a lowering
// error before anything is written. Reset at the start of every emit().
bool g_emit_text_oom = false;

fn void buf_init(Buf* b)
{
    b.cap = 4096;
    b.data = (char*)malloc(b.cap);
    b.len = 0;
    if (b.data == null) { g_emit_text_oom = true; return; }
    b.data[0] = 0;
}

fn bool buf_room(Buf* b, usz n)
{
    if (b.data == null) { g_emit_text_oom = true; return false; }
    if (b.len + n + 1 <= b.cap) { return true; }
    usz cap = b.cap;
    while (b.len + n + 1 > cap) { cap = cap * 2; }
    char* nd = (char*)realloc(b.data, cap);
    if (nd == null) { g_emit_text_oom = true; return false; }
    b.data = nd;
    b.cap = cap;
    return true;
}

fn void buf_add(Buf* b, char* s)
{
    if (s == null) { return; }
    usz n = xlen(s);
    if (!buf_room(b, n)) { return; }
    for (usz i = 0; i < n; i++) { b.data[b.len + i] = s[i]; }
    b.len = b.len + n;
    b.data[b.len] = 0;
}

fn void buf_free(Buf* b)
{
    if (b.data != null) { free(b.data); }
    b.data = null;
    b.len = 0;
    b.cap = 0;
}

// ── types ───────────────────────────────────────────────────────────────────

// AIR 4's kernel is i1|i8|i16|i32|i64. Signedness is a Pfront notion kept
// alongside the bitvector; signed comparisons emit slt.
// A pointee a `ptr` remembers: the IR's `ptr` carries none, and an
// unannotated `let q = p` must still know what a later `*q` loads. Lives in
// Ctx's pool so TyInfo stays small — it is copied through every Val.
struct PtrElem
{
    char[16] air;
    int width;
    bool sg;
    AggInfo* agg; // pointee layout when the pointee is an aggregate
}
// Field of an aggregate layout: source name, byte offset, field type.
// Offsets are packed, the same rule fold_offsetof uses, so a slot written
// through this record reads back consistently.
struct AggField
{
    uint name_id;
    long off;
    TyInfo ty;
}

// Layout of a tuple or named record (decision 4: aggregates are not AIR
// value types — their values are data-stack slots reached through ptr).
const int AGG_CAP = 1024;
const int ARR_MEMO_CAP = 512;

struct AggInfo
{
    long size;
    int n;
    bool un;    // tagged: a union or an enum carries an active-variant tag
    int tag_w;  // tag width in bytes (4 = union i32, 8 = enum i64); 0 = struct
    Node* decl; // the record declaration (variant ordinals are its order)
    bool arr;   // `[T; N]`: no named fields; f[0] is the element type
    int cnt;    // element count of an array layout
    AggField[64] f;
}

struct TyInfo
{
    char[16] air;
    int width;
    bool sg;
    bool set;
    PtrElem* ptr_elem; // null = unknown pointee (see ty_ptr)
    AggInfo* agg;      // non-null = ptr to an aggregate slot (see ty_agg)
}

fn TyInfo ty_unset()
{
    TyInfo t;
    t.air[0] = 0;
    t.width = 0;
    t.sg = true;
    t.set = false;
    t.ptr_elem = null;
    t.agg = null;
    return t;
}

fn TyInfo ty_make(char* air, int width, bool sg)
{
    TyInfo t;
    copy_str(&t.air[0], 16, air);
    t.width = width;
    t.sg = sg;
    t.set = true;
    t.ptr_elem = null;
    t.agg = null;
    return t;
}

// An opaque pointer that remembers its pointee for the producer: loads name
// it, address arithmetic scales by it. The record comes from Ctx's pool so
// the type itself stays one pointer bigger than before.
fn TyInfo ty_ptr(Ctx* c, TyInfo elem)
{
    TyInfo t = ty_make((char*)"ptr", 1000, false);
    if (elem.set && c != null && c.pe_n < 1024)
    {
        PtrElem* pe = &c.pe_pool[c.pe_n];
        c.pe_n++;
        copy_str(&pe.air[0], 16, &elem.air[0]);
        pe.width = elem.width;
        pe.sg = elem.sg;
        pe.agg = elem.agg;
        t.ptr_elem = pe;
    }
    return t;
}

// The pointee a pointer Val remembers, as a TyInfo (unset when unknown).
fn TyInfo ty_ptr_elem_of(TyInfo* pty)
{
    if (pty == null || pty.ptr_elem == null) { return ty_unset(); }
    TyInfo t = ty_make(&pty.ptr_elem.air[0], pty.ptr_elem.width, pty.ptr_elem.sg);
    t.agg = pty.ptr_elem.agg;
    return t;
}

// The byte size of one element a pointer steps over. An aggregate element is
// a slot pointer whose `width` is the pointer placeholder, so its layout size
// is the scale; a scalar element scales by its width.
fn long elem_bytes(TyInfo* t)
{
    if (t.agg != null && t.agg.size > 0) { return t.agg.size; }
    if (t.set && t.width > 0) { return (long)(t.width + 7) / 8; }
    return 1;
}

fn TyInfo ty_default() { return ty_make((char*)"i64", 64, true); }

// AIR 4's checker knows the integer widths 1..64 only; a 128-bit literal
// lowers as its low 64 bits — the same truncation the i128/u128 rows of
// ty_from_node apply.
fn TyInfo ty_int_width(int width, bool sg)
{
    if (width > 64) { width = 64; }
    char[8] w;
    snprintf(&w[0], 8, "i%d", width);
    return ty_make(&w[0], width, sg);
}
fn TyInfo ty_i1() { return ty_make((char*)"i1", 1, false); }
fn TyInfo ty_unit() { return ty_make((char*)"i8", 8, false); }

// 0 ok, 1 unset (defaultable), 2 unsupported.
// Declaration index of a variant inside its enum — the same tag the AIR 3.1
// lowerer assigns (Low.variant_index).
fn bool variant_ord(Node* vd, long* out)
{
    if (vd == null || vd.kind != Nk.N_DECL_VARIANT) { return false; }
    Node* en = vd.parent;
    if (en == null || en.kind != Nk.N_DECL_ENUM) { return false; }
    long i = 0;
    for (usz k = 0; k < en.child_count; k++)
    {
        Node* v = en.children[k];
        if (v == null || v.kind != Nk.N_DECL_VARIANT) { continue; }
        if (v == vd) { *out = i; return true; }
        i++;
    }
    return false;
}

// Byte size of a scalar primitive by name; -1 when the name is not one.
fn long agg_prim_size(char* nm)
{
    if (nm == null) { return -1; }
    if (same(nm, "i1")) { return 1; }
    if (same(nm, "i8") || same(nm, "u8")) { return 1; }
    if (same(nm, "i16") || same(nm, "u16")) { return 2; }
    if (same(nm, "i32") || same(nm, "u32") || same(nm, "f32")) { return 4; }
    if (same(nm, "i64") || same(nm, "u64") || same(nm, "f64")) { return 8; }
    if (same(nm, "bool")) { return 1; }
    if (same(nm, "str")) { return 16; } // (ptr, len) pair
    if (same(nm, "ptr")) { return 8; }
    return -1;
}

// Byte size of any type for layout purposes: scalars by name, aggregates
// from their fields, arrays from element x count.  Independent of
// size_of_type so a named record never falls into its 8-byte placeholder.
fn long agg_size(Ctx* c, Node* tn)
{
    if (tn == null) { return 8; }
    if (tn.kind == Nk.N_TY_CONSTRAINT && tn.child_count >= 1) { return agg_size(c, tn.children[0]); }
    // An active monomorphization binding sizes the bound type; an applied
    // generic sizes through its instantiated layout.
    if (tn.kind == Nk.N_TY_NAME || tn.kind == Nk.N_TY_PATH)
    {
        char* bnm = c != null ? c.names.text(tn.name_id) : null;
        if (c != null && c.tp_n > 0 && bnm != null)
        {
            for (int i = 0; i < c.tp_n; i++)
            {
                if (same(&c.tp_name[i][0], bnm))
                {
                    TyInfo b = c.tp_ty[i];
                    if (b.agg != null) { return b.agg.size; }
                    if (b.set && b.width > 0) { return (long)(b.width + 7) / 8; }
                    return 8;
                }
            }
        }
    }
    if (tn.kind == Nk.N_TY_GENERIC)
    {
        TyInfo g = ty_unset();
        if (ty_from_node(tn, c, &g) == 0 && g.set)
        {
            if (g.agg != null) { return g.agg.size; }
            if (g.width > 0) { return (long)(g.width + 7) / 8; }
        }
        return 8;
    }
    if (tn.kind == Nk.N_TY_UNIT || tn.kind == Nk.N_TY_BOTTOM) { return 0; }
    if (tn.kind == Nk.N_TY_PTR || tn.kind == Nk.N_TY_REF) { return 8; }
    if (tn.kind == Nk.N_TY_SLICE) { return 16; }
    if (tn.kind == Nk.N_TY_ARRAY)
    {
        if (tn.child_count >= 2)
        {
            long elem = agg_size(c, tn.children[0]);
            Node* snd = tn.children[1];
            long cnt = 1;
            if (snd != null && snd.kind == Nk.N_EXPR_INT) { cnt = (long)snd.p.ival; }
            return elem * cnt;
        }
        return 0;
    }
    if (tn.kind == Nk.N_TY_TUPLE)
    {
        long total = 0;
        for (usz i = 0; i < tn.child_count; i++) { total = total + agg_size(c, tn.children[i]); }
        return total;
    }
    if (tn.kind == Nk.N_TY_NAME || tn.kind == Nk.N_TY_PATH)
    {
        long prim = agg_prim_size(c != null ? c.names.text(tn.name_id) : null);
        if (prim >= 0) { return prim; }
        Node* decl = tn.resolved;
        if (decl != null && (decl.kind == Nk.N_DECL_STRUCT || decl.kind == Nk.N_DECL_UNION))
        {
            // A struct packs its fields in sequence; a concrete union is an
            // untagged C-union (docs/reference/v.md: "one shared cell, fields
            // reinterpret it"), so every member overlays at offset 0 and the
            // size is the widest member's.
            bool is_union = decl.kind == Nk.N_DECL_UNION;
            long total = 0;
            for (usz i = 0; i < decl.child_count; i++)
            {
                Node* f = decl.children[i];
                if (f == null || f.kind != Nk.N_DECL_FIELD) { continue; }
                long fs = agg_size(c, f.type_ann);
                if (is_union) { if (fs > total) { total = fs; } }
                else { total = total + fs; }
            }
            return total;
        }
        return 8;
    }
    return 8;
}

// Builds (or reuses) the layout record for a tuple type node.
fn AggInfo* agg_build_tuple(Ctx* c, Node* ty)
{
    if (c == null) { return null; }
    if (c.agg_n >= AGG_CAP) { return null; }
    AggInfo* ai = &c.agg_pool[c.agg_n];
    c.agg_n = c.agg_n + 1;
    ai.size = 0;
    ai.n = 0;
    for (usz i = 0; i < ty.child_count && ai.n < 64; i++)
    {
        Node* ch = ty.children[i];
        if (ch == null) { continue; }
        AggField* af = &ai.f[ai.n];
        af.name_id = ch.name_id;
        af.off = ai.size;
        af.ty = ty_unset();
        ty_from_node(ch, c, &af.ty);
        ai.size = ai.size + agg_size(c, ch);
        ai.n = ai.n + 1;
    }
    return ai;
}

// Builds (or reuses) the layout record for a struct or union declaration.
fn AggInfo* agg_build_decl(Ctx* c, Node* decl)
{
    if (c == null || decl == null) { return null; }
    // Under an active monomorphization the decl alone does not identify
    // the layout: each argument list gets its own record (the write below
    // still happens, so a self-referential instantiation cannot recurse).
    if (c.tp_n == 0)
    {
        for (int i = 0; i < c.agg_map_n; i++)
        {
            if (c.agg_map_decl[i] == decl)
            {
                return c.agg_map_ai[i];
            }
        }
    }
    if (c.agg_n >= AGG_CAP || c.agg_map_n >= AGG_CAP) { return null; }
    AggInfo* ai = &c.agg_pool[c.agg_n];
    c.agg_n = c.agg_n + 1;
    c.agg_map_decl[c.agg_map_n] = decl;
    c.agg_map_ai[c.agg_map_n] = ai;
    c.agg_map_n = c.agg_map_n + 1;
    ai.size = 0;
    ai.n = 0;
    ai.decl = decl;
    ai.un = decl.kind == Nk.N_DECL_UNION || decl.kind == Nk.N_DECL_ENUM;
    ai.tag_w = 0;
    if (decl.kind == Nk.N_DECL_UNION)
    {
        // A concrete union is an untagged C-union (docs/reference/v.md: "one
        // shared cell, fields reinterpret it"): every member overlays at
        // offset 0 and the size is the widest member's.  There is no tag --
        // constructing one writes exactly one field, reading one reinterprets
        // the cell at its declared type.  (A union mentioning a type
        // parameter is a tagged sum type, which is the generic case and is
        // not laid out here.)
        ai.tag_w = 0;
        ai.size = 0;
        for (usz i = 0; i < decl.child_count && ai.n < 64; i++)
        {
            Node* f = decl.children[i];
            if (f == null || f.kind != Nk.N_DECL_FIELD) { continue; }
            AggField* af = &ai.f[ai.n];
            af.name_id = f.name_id;
            af.off = 0;
            af.ty = ty_unset();
            ty_from_node(f.type_ann, c, &af.ty);
            long fs = agg_size(c, f.type_ann);
            if (fs > ai.size) { ai.size = fs; }
            ai.n = ai.n + 1;
        }
        return ai;
    }
    if (decl.kind == Nk.N_DECL_ENUM)
    {
        // An enum with payloads is the same shape: an i64 tag at offset 0
        // naming the variant by index, then the active variant's payload
        // words at offset 8. A payload is one field (its type, or a tuple
        // region for the multi-word forms `T(i64, i64)`); variants without
        // a payload take no field entry — the tag alone names them.
        ai.un = true;
        ai.tag_w = 8;
        ai.size = 8;
        for (usz i = 0; i < decl.child_count && ai.n < 64; i++)
        {
            Node* v = decl.children[i];
            if (v == null || v.kind != Nk.N_DECL_VARIANT) { continue; }
            TyInfo pty = ty_unset();
            int np = 0;
            TyInfo[8] ws;
            for (usz k = 0; k < v.child_count && np < 8; k++)
            {
                Node* tn = v.children[k];
                if (tn == null || !pfront_core::is_type(tn.kind)) { continue; }
                if (ty_from_node(tn, c, &ws[np]) != 0) { ws[np] = ty_unset(); }
                if (ws[np].set) { np = np + 1; }
            }
            if (np == 0) { continue; }
            if (np == 1)
            {
                pty = ws[0];
            }
            else
            {
                // Multi-word payload: a packed tuple region inside the slot.
                if (c.agg_n >= AGG_CAP || c.agg_map_n >= AGG_CAP) { return ai; }
                AggInfo* pa = &c.agg_pool[c.agg_n];
                c.agg_n = c.agg_n + 1;
                pa.size = 0;
                pa.n = np;
                pa.un = false;
                pa.tag_w = 0;
                for (int w = 0; w < np; w++)
                {
                    pa.f[w].name_id = 0;
                    pa.f[w].off = pa.size;
                    pa.f[w].ty = ws[w];
                    pa.size = pa.size + ty_size_of(&ws[w]);
                }
                pty = ty_agg(c, pa);
            }
            AggField* af = &ai.f[ai.n];
            af.name_id = v.name_id;
            af.off = 8;
            af.ty = pty;
            long ps = ty_size_of(&pty);
            if (8 + ps > ai.size) { ai.size = 8 + ps; }
            ai.n = ai.n + 1;
        }
        return ai;
    }
    for (usz i = 0; i < decl.child_count && ai.n < 64; i++)
    {
        Node* f = decl.children[i];
        if (f == null || f.kind != Nk.N_DECL_FIELD) { continue; }
        AggField* af = &ai.f[ai.n];
        af.name_id = f.name_id;
        af.off = ai.size;
        af.ty = ty_unset();
        ty_from_node(f.type_ann, c, &af.ty);
        ai.size = ai.size + agg_size(c, f.type_ann);
        ai.n = ai.n + 1;
    }
    return ai;
}

// An aggregate-typed value is a pointer to its data-stack slot (decision 4).
fn TyInfo ty_agg(Ctx* c, AggInfo* ai)
{
    TyInfo t = ty_ptr(c, ty_unset());
    t.agg = ai;
    return t;
}

// Layout of the builtin `str` type (decision 7): a (ptr, len) pair on
// the data stack — ptr to the byte data at offset 0, byte length at 8.
// Memoized per emit, like agg_build_decl's record map.
fn AggInfo* str_agg_of(Ctx* c)
{
    if (c == null) { return null; }
    if (c.str_ai != null) { return c.str_ai; }
    if (c.agg_n >= AGG_CAP) { return null; }
    AggInfo* ai = &c.agg_pool[c.agg_n];
    c.agg_n = c.agg_n + 1;
    ai.size = 16;
    ai.n = 2;
    ai.un = false;
    ai.tag_w = 0;
    ai.decl = null;
    ai.f[0].name_id = (uint)c.names.intern((char*)"ptr", 3);
    ai.f[0].off = 0;
    ai.f[0].ty = ty_ptr(c, ty_unset());
    ai.f[1].name_id = (uint)c.names.intern((char*)"len", 3);
    ai.f[1].off = 8;
    ai.f[1].ty = ty_make((char*)"i64", 64, true);
    c.str_ai = ai;
    return ai;
}

// Layout of `[T; N]` (decision 8): the value IS the N-element slot —
// inline data reached through a pointer — so it rides the aggregate rule
// (decision 4). `n` stays 0 (no named fields); f[0] carries the element
// type, `cnt` the element count, and `arr` marks the layout.
fn AggInfo* agg_array_of(Ctx* c, TyInfo elem, long cnt)
{
    if (c == null || cnt < 0 || cnt > 1000000) { return null; }
    // Equal element layouts and counts share one record: a module with many
    // arrays of the same shape must not spend the aggregate pool on copies.
    for (int m = 0; m < c.arr_memo_n; m++)
    {
        TyInfo* me = &c.arr_memo_elem[m];
        if (c.arr_memo_cnt[m] == cnt && me.set == elem.set && me.width == elem.width &&
            me.sg == elem.sg && me.agg == elem.agg && same(&me.air[0], &elem.air[0]))
        {
            return c.arr_memo_ai[m];
        }
    }
    if (c.agg_n >= AGG_CAP) { return null; }
    long es = 1;
    if (elem.set)
    {
        if (elem.agg != null) { es = elem.agg.size; }
        else if (elem.width > 0) { es = (long)(elem.width + 7) / 8; }
    }
    AggInfo* ai = &c.agg_pool[c.agg_n];
    c.agg_n = c.agg_n + 1;
    ai.size = es * cnt;
    ai.n = 0;
    ai.un = false;
    ai.tag_w = 0;
    ai.decl = null;
    ai.arr = true;
    ai.cnt = (int)cnt;
    ai.f[0].name_id = 0;
    ai.f[0].off = 0;
    ai.f[0].ty = elem;
    if (c.arr_memo_n < ARR_MEMO_CAP)
    {
        c.arr_memo_ai[c.arr_memo_n] = ai;
        c.arr_memo_elem[c.arr_memo_n] = elem;
        c.arr_memo_cnt[c.arr_memo_n] = cnt;
        c.arr_memo_n = c.arr_memo_n + 1;
    }
    return ai;
}

fn AggInfo* agg_build_array(Ctx* c, Node* ty)
{
    if (ty == null || ty.child_count < 2) { return null; }
    Node* cntn = ty.children[1];
    if (cntn == null || cntn.kind != Nk.N_EXPR_INT) { return null; }
    TyInfo elem = ty_unset();
    if (ty_from_node(ty.children[0], c, &elem) != 0) { return null; }
    return agg_array_of(c, elem, (long)cntn.p.ival);
}

// Layout of `[T]` (decision 8): the same (ptr, len) pair as `str`
// (decision 7) — len counts ELEMENTS — memoized once per emit; the
// element type rides the value's pointer metadata.
fn AggInfo* slice_agg_of(Ctx* c)
{
    if (c == null) { return null; }
    if (c.slice_ai != null) { return c.slice_ai; }
    if (c.agg_n >= AGG_CAP) { return null; }
    AggInfo* ai = &c.agg_pool[c.agg_n];
    c.agg_n = c.agg_n + 1;
    ai.size = 16;
    ai.n = 2;
    ai.un = false;
    ai.tag_w = 0;
    ai.decl = null;
    ai.arr = false;
    ai.cnt = 0;
    ai.f[0].name_id = (uint)c.names.intern((char*)"ptr", 3);
    ai.f[0].off = 0;
    ai.f[0].ty = ty_ptr(c, ty_unset());
    ai.f[1].name_id = (uint)c.names.intern((char*)"len", 3);
    ai.f[1].off = 8;
    ai.f[1].ty = ty_make((char*)"i64", 64, true);
    c.slice_ai = ai;
    return ai;
}

// True for a slice layout (vs str or a plain record).
fn bool is_slice_ai(Ctx* c, AggInfo* ai)
{
    return c != null && ai != null && ai == c.slice_ai;
}

// Layout of a `dyn I` trait object: a {vtable, data} pair on the data
// stack — vtable pointer at offset 0, the receiver's slot pointer at 8.
// Memoized per interface declaration; every value of `dyn I` shares it.
fn AggInfo* dyn_agg_of(Ctx* c, Node* iface)
{
    if (c == null || iface == null) { return null; }
    for (int i = 0; i < c.dyn_n; i++)
    {
        if (c.dyn_iface[i] == iface) { return c.dyn_ai[i]; }
    }
    if (c.dyn_n >= 32) { return null; }
    if (c.agg_n >= AGG_CAP) { return null; }
    AggInfo* ai = &c.agg_pool[c.agg_n];
    c.agg_n = c.agg_n + 1;
    ai.size = 16;
    ai.n = 2;
    ai.un = false;
    ai.tag_w = 0;
    ai.decl = iface;
    ai.f[0].name_id = (uint)c.names.intern((char*)"vtable", 6);
    ai.f[0].off = 0;
    ai.f[0].ty = ty_ptr(c, ty_unset());
    ai.f[1].name_id = (uint)c.names.intern((char*)"data", 4);
    ai.f[1].off = 8;
    ai.f[1].ty = ty_ptr(c, ty_unset());
    c.dyn_iface[c.dyn_n] = iface;
    c.dyn_ai[c.dyn_n] = ai;
    c.dyn_n = c.dyn_n + 1;
    return ai;
}

// True for a str layout.
fn bool is_str_ai(Ctx* c, AggInfo* ai)
{
    return c != null && ai != null && ai == c.str_ai;
}

// Layout of a function value (decision 5): a {fn, env} pair on the data
// stack — code pointer at offset 0, environment pointer at 8. Memoized
// per ty-fn NODE through the aggregate map so the arrow signature stays
// reachable via `agg.decl`; the null-key singleton is layout-only.
fn AggInfo* fn_agg_of(Ctx* c, Node* tfn)
{
    if (c == null) { return null; }
    if (tfn != null)
    {
        for (int i = 0; i < c.agg_map_n; i++)
        {
            if (c.agg_map_decl[i] == tfn) { return c.agg_map_ai[i]; }
        }
    }
    else if (c.fn_ai != null) { return c.fn_ai; }
    if (c.agg_n >= AGG_CAP) { return null; }
    AggInfo* ai = &c.agg_pool[c.agg_n];
    c.agg_n = c.agg_n + 1;
    ai.size = 16;
    ai.n = 2;
    ai.un = false;
    ai.tag_w = 0;
    ai.decl = tfn;
    ai.f[0].name_id = (uint)c.names.intern((char*)"fn", 2);
    ai.f[0].off = 0;
    ai.f[0].ty = ty_ptr(c, ty_unset());
    ai.f[1].name_id = (uint)c.names.intern((char*)"env", 3);
    ai.f[1].off = 8;
    ai.f[1].ty = ty_ptr(c, ty_unset());
    if (tfn != null && c.agg_map_n < AGG_CAP)
    {
        c.agg_map_decl[c.agg_map_n] = tfn;
        c.agg_map_ai[c.agg_map_n] = ai;
        c.agg_map_n = c.agg_map_n + 1;
    }
    else { c.fn_ai = ai; }
    return ai;
}

fn int ty_from_node(Node* type, Ctx* c, TyInfo* out)
{
    *out = ty_unset();
    if (type == null) { return 1; }
    if (type.kind == Nk.N_TY_CONSTRAINT)
    {
        if (type.child_count != 1) { return 2; }
        return ty_from_node(type.children[0], c, out);
    }
    if (type.kind == Nk.N_TY_UNIT) { *out = ty_unit(); return 0; }
    if (type.kind == Nk.N_TY_BOTTOM) { *out = ty_i1(); return 0; }
    // An opaque pointer: the IR carries no pointee, so `*T` becomes `ptr`.
    // The pointee only matters where the producer scales (address arithmetic)
    // or a `load` names its result — both read the source annotation.
    if (type.kind == Nk.N_TY_PTR)
    {
        TyInfo elem = ty_unset();
        if (type.child_count >= 1) { ty_from_node(type.children[0], c, &elem); }
        *out = ty_ptr(c, elem);
        return 0;
    }
    // A function type is a value of the {fn, env} closure pair (decision 5).
    if (type.kind == Nk.N_TY_FN)
    {
        AggInfo* fai = fn_agg_of(c, type);
        if (fai == null) { return 2; }
        *out = ty_agg(c, fai);
        return 0;
    }
    // Aggregates (decision 4): a tuple or named record is not an AIR value
    // type — a value of aggregate type is a pointer to its data-stack slot,
    // with the field offsets carried alongside the pointer type.
    if (type.kind == Nk.N_TY_TUPLE)
    {
        AggInfo* ai = agg_build_tuple(c, type);
        if (ai == null) { return 2; }
        *out = ty_agg(c, ai);
        return 0;
    }
    if (type.kind == Nk.N_DECL_STRUCT || type.kind == Nk.N_DECL_UNION ||
        type.kind == Nk.N_DECL_ENUM)
    {
        AggInfo* ai = agg_build_decl(c, type);
        if (ai == null) { return 2; }
        // A tag-only enum has no payload to carry: its values are the
        // variant index itself, the way the lowerer has always spelled it.
        if (type.kind == Nk.N_DECL_ENUM && ai.n == 0)
        {
            *out = ty_make((char*)"i32", 32, true);
            return 0;
        }
        *out = ty_agg(c, ai);
        return 0;
    }
    // A set-theoretic union annotation (`i32 ∪ i64`, `Num ∪ (i8 ∪ i16)`):
    // every member shares the value representation, so the widest
    // representable member is the runtime type.  An intersection narrows to
    // its narrowest representable member (a value of `A ∩ B` is both); a
    // complement `¬A` is representable whenever A is, with A's shape.
    if (type.kind == Nk.N_TY_UNION || type.kind == Nk.N_TY_INTERSECT)
    {
        TyInfo best = ty_unset();
        bool want_wide = type.kind == Nk.N_TY_UNION;
        for (usz i = 0; i < type.child_count; i++)
        {
            TyInfo m;
            if (ty_from_node(type.children[i], c, &m) != 0) { continue; }
            if (!m.set) { continue; }
            if (!best.set) { best = m; continue; }
            if (m.agg != null && best.agg == null) { best = m; continue; }
            if (best.agg != null && m.agg == null) { continue; }
            if (m.agg == null && best.agg == null && m.width != best.width)
            {
                if (want_wide ? (m.width > best.width) : (m.width < best.width)) { best = m; }
            }
        }
        if (!best.set) { return 2; }
        *out = best;
        return 0;
    }
    if (type.kind == Nk.N_TY_NEGATION)
    {
        if (type.child_count != 1) { return 2; }
        return ty_from_node(type.children[0], c, out);
    }
    if (type.kind == Nk.N_TY_PATH)
    {
        // `mod.Type`: the resolver binds the path to its declaration.
        if (type.resolved != null && type.resolved.kind != Nk.N_TY_NAME)
        {
            Node* r = type.resolved;
            Node* base = r.type_ann;
            if (base == null && r.child_count > 0 && r.kind != Nk.N_DECL_FN) { base = r.children[0]; }
            if (r.kind == Nk.N_DECL_TYPE || r.kind == Nk.N_DECL_NEWTYPE)
            {
                if (base != null) { return ty_from_node(base, c, out); }
            }
            if (r.kind == Nk.N_DECL_ENUM)
            {
                // Same shape the plain N_TY_NAME branch lays out: a
                // tag-only enum is its index, a payload enum is the
                // record slot (opt.option.Option through a path used to
                // refuse here while the identical name resolved fine).
                AggInfo* ai = agg_build_decl(c, r);
                if (ai == null) { return 2; }
                if (ai.n == 0)
                {
                    *out = ty_make((char*)"i32", 32, true);
                    return 0;
                }
                *out = ty_agg(c, ai);
                return 0;
            }
            if (r.kind == Nk.N_DECL_STRUCT || r.kind == Nk.N_DECL_UNION)
            {
                // `mod.Point`: the path resolves to the record declaration.
                AggInfo* ai = agg_build_decl(c, r);
                if (ai == null) { return 2; }
                *out = ty_agg(c, ai);
                return 0;
            }
        }
        // A path whose declaration was not kept on the node (a `mod.Type`
        // written inside the same program): look the last path segment's
        // name up among the program's type declarations.
        if (type.child_count >= 1 && c != null)
        {
            Node* last = type.children[type.child_count - 1];
            if (last != null && last.name_id != 0)
            {
                char* ln = c.names.text(last.name_id);
                if (ln != null)
                {
                    for (int i = 0; i < c.tydecl_n; i++)
                    {
                        Node* d = c.tydecl_node[i];
                        if (d == null || d.name_id == 0) { continue; }
                        char* dn = c.names.text(d.name_id);
                        if (dn == null || !same(dn, ln)) { continue; }
                        if (d.kind == Nk.N_DECL_STRUCT || d.kind == Nk.N_DECL_UNION)
                        {
                            AggInfo* ai = agg_build_decl(c, d);
                            if (ai == null) { return 2; }
                            *out = ty_agg(c, ai);
                            return 0;
                        }
                        return ty_from_node(d, c, out);
                    }
                }
            }
        }
        return 2;
    }
    // `[T; N]` is an aggregate slot of inline elements (decision 8).
    if (type.kind == Nk.N_TY_ARRAY)
    {
        AggInfo* ai = agg_build_array(c, type);
        if (ai == null) { return 2; }
        *out = ty_agg(c, ai);
        return 0;
    }
    // `[T]` is the (ptr, len) pair slot; the element type rides the
    // pointer metadata so `s[i]` knows what to load.
    if (type.kind == Nk.N_TY_SLICE)
    {
        TyInfo elem = ty_unset();
        if (type.child_count >= 1) { ty_from_node(type.children[0], c, &elem); }
        AggInfo* sai = slice_agg_of(c);
        if (sai == null) { return 2; }
        TyInfo t = ty_ptr(c, elem);
        t.agg = sai;
        *out = t;
        return 0;
    }
    // `Duo<i64, Box<i64>>` — a generic record applied to concrete
    // arguments: bind the declaration's typarams to the arguments (the
    // same tp table a monomorphized body uses) and lay out the record.
    if (type.kind == Nk.N_TY_GENERIC)
    {
        if (type.child_count < 1) { return 2; }
        Node* base = type.children[0];
        Node* decl = base != null ? base.resolved : null;
        if (decl == null) { return 2; }
        if (decl.kind != Nk.N_DECL_STRUCT && decl.kind != Nk.N_DECL_UNION &&
            decl.kind != Nk.N_DECL_ENUM) { return 2; }
        // Type the arguments in the OUTER binding scope first: an argument
        // may mention the enclosing instantiation's parameters.
        TyInfo[8] gargs;
        int ng = 0;
        for (usz i = 1; i < type.child_count && ng < 8; i++)
        {
            TyInfo at = ty_unset();
            if (ty_from_node(type.children[i], c, &at) != 0 || !at.set) { return 2; }
            gargs[ng] = at;
            ng = ng + 1;
        }
        int mark = c.tp_n;
        int nb2 = 0;
        for (usz i = 0; i < decl.child_count; i++)
        {
            Node* tp = decl.children[i];
            if (tp == null || tp.kind != Nk.N_DECL_TYPEPARAM) { continue; }
            if (nb2 >= ng || c.tp_n >= MAX_TPS) { c.tp_n = mark; return 2; }
            char* tnm = c.names.text(tp.name_id);
            if (tnm == null) { c.tp_n = mark; return 2; }
            copy_str(&c.tp_name[c.tp_n][0], 16, tnm);
            c.tp_ty[c.tp_n] = gargs[nb2];
            c.tp_n = c.tp_n + 1;
            nb2 = nb2 + 1;
        }
        AggInfo* ai = agg_build_decl(c, decl);
        c.tp_n = mark;
        if (ai == null) { return 2; }
        if (decl.kind == Nk.N_DECL_ENUM && ai.n == 0)
        {
            *out = ty_make((char*)"i32", 32, true);
            return 0;
        }
        *out = ty_agg(c, ai);
        return 0;
    }
    if (type.kind != Nk.N_TY_NAME) { return 2; }
    // `str` is a Pfront type that lowers (decision 7): its AIR value is
    // the (ptr, len) pair slot, so it lays out like a two-field record.
    {
        char* snm = c != null ? c.names.text(type.name_id) : null;
        if (snm != null && same(snm, "str"))
        {
            AggInfo* sai = str_agg_of(c);
            if (sai == null) { return 2; }
            *out = ty_agg(c, sai);
            return 0;
        }
    }
    // A generic parameter resolves through the active instantiation.
    if (c != null && c.tp_n > 0)
    {
        char* tnm = c.names.text(type.name_id);
        if (tnm != null)
        {
            for (int i = 0; i < c.tp_n; i++)
            {
                if (same(&c.tp_name[i][0], tnm))
                {
                    // An erased parameter has no value form: a use that needs one
                    // is not representable.
                    if (!c.tp_ty[i].set) { return 2; }
                    *out = c.tp_ty[i];
                    return 0;
                }
            }
        }
    }
    // A name bound straight to a record declaration is that record's slot
    // (a payload enum) or, when every variant is tag-only, the index itself.
    if (type.resolved != null &&
        (type.resolved.kind == Nk.N_DECL_STRUCT || type.resolved.kind == Nk.N_DECL_UNION ||
         type.resolved.kind == Nk.N_DECL_ENUM))
    {
        AggInfo* ai = agg_build_decl(c, type.resolved);
        if (ai == null) { return 2; }
        if (type.resolved.kind == Nk.N_DECL_ENUM && ai.n == 0)
        {
            *out = ty_make((char*)"i32", 32, true);
            return 0;
        }
        *out = ty_agg(c, ai);
        return 0;
    }
    // A declared record/enum whose name the node was not bound to (a type
    // written in a module other than the one the binding was made for): look
    // the name up among the program's type declarations, as the path form does.
    if (type.resolved == null && c != null)
    {
        char* tn = c.names.text(type.name_id);
        if (tn != null)
        {
            for (int i = 0; i < c.tydecl_n; i++)
            {
                Node* d = c.tydecl_node[i];
                if (d == null || d.name_id == 0) { continue; }
                char* dn = c.names.text(d.name_id);
                if (dn == null || !same(dn, tn)) { continue; }
                if (d.kind == Nk.N_DECL_STRUCT || d.kind == Nk.N_DECL_UNION)
                {
                    AggInfo* ai = agg_build_decl(c, d);
                    if (ai == null) { return 2; }
                    *out = ty_agg(c, ai);
                    return 0;
                }
            }
        }
    }
    // `dyn Shape`: an interface name in type position is the trait
    // object — the {vtable, data} pair slot (parser marks it with aux 77).
    if (type.resolved != null && type.resolved.kind == Nk.N_DECL_INTERFACE)
    {
        AggInfo* dai = dyn_agg_of(c, type.resolved);
        if (dai == null) { return 2; }
        *out = ty_agg(c, dai);
        return 0;
    }
    // `Self` inside an impl resolves to the impl declaration: the
    // receiver parameter is the implementing type's slot pointer.
    if (type.resolved != null && type.resolved.kind == Nk.N_DECL_IMPL)
    {
        if (type.resolved.child_count < 2) { return 2; }
        Node* ibase = type.resolved.children[1];
        if (ibase == null || ibase == type) { return 2; }
        return ty_from_node(ibase, c, out);
    }
    // Type aliases and newtypes resolve to their underlying type;
    // refinement intersections keep the representable operand.
    if (type.resolved != null &&
        (type.resolved.kind == Nk.N_DECL_TYPE || type.resolved.kind == Nk.N_DECL_NEWTYPE))
    {
        Node* base = type.resolved.type_ann;
        if (base == null && type.resolved.child_count > 0)
        {
            base = type.resolved.children[0];
        }
        int guard = 0;
        while (base != null && guard < 8 &&
               (base.kind == Nk.N_TY_INTERSECT || base.kind == Nk.N_TY_REFINE))
        {
            Node* next = null;
            for (usz i = 0; i < base.child_count; i++)
            {
                Node* op = base.children[i];
                if (op == null) { continue; }
                TyInfo probe;
                if (ty_from_node(op, c, &probe) == 0) { next = op; break; }
            }
            if (next == null) { return 2; }
            base = next;
            guard = guard + 1;
        }
        if (base != null && base != type) { return ty_from_node(base, c, out); }
        return 2;
    }
    char* nm = c != null ? c.names.text(type.name_id) : null;
    if (nm == null) { return 2; }
    if (same(nm, "i8")) { *out = ty_make((char*)"i8", 8, true); return 0; }
    if (same(nm, "i16")) { *out = ty_make((char*)"i16", 16, true); return 0; }
    if (same(nm, "i32")) { *out = ty_make((char*)"i32", 32, true); return 0; }
    if (same(nm, "i64")) { *out = ty_make((char*)"i64", 64, true); return 0; }
    if (same(nm, "u8")) { *out = ty_make((char*)"i8", 8, false); return 0; }
    if (same(nm, "u16")) { *out = ty_make((char*)"i16", 16, false); return 0; }
    if (same(nm, "u32")) { *out = ty_make((char*)"i32", 32, false); return 0; }
    if (same(nm, "u64")) { *out = ty_make((char*)"i64", 64, false); return 0; }
    if (same(nm, "usz")) { *out = ty_make((char*)"i64", 64, false); return 0; }
    if (same(nm, "isz")) { *out = ty_make((char*)"i64", 64, true); return 0; }
    if (same(nm, "bool")) { *out = ty_i1(); return 0; }
    if (same(nm, "char")) { *out = ty_make((char*)"i32", 32, false); return 0; }
    if (same(nm, "unit")) { *out = ty_unit(); return 0; }
    if (same(nm, "never")) { *out = ty_unit(); return 0; }
    if (same(nm, "f32")) { *out = ty_make((char*)"f32", 32, true); return 0; }
    if (same(nm, "f64")) { *out = ty_make((char*)"f64", 64, true); return 0; }
    // 128-bit integers: AIR 4's checker knows only the widths 1..64 plus
    // ptr/f32/f64, so i128/u128 lower as their low 64 bits (the same
    // representable-width truncation u64's row above applies). Legacy
    // writes them as `?` in AIR 3.1; the corpus only returns 128-bit
    // literals, where the low half is the value.
    if (same(nm, "i128")) { *out = ty_make((char*)"i64", 64, true); return 0; }
    if (same(nm, "u128")) { *out = ty_make((char*)"i64", 64, false); return 0; }
    // The bare `ptr` builtin is the opaque pointer; the pointee is unknown
    // (it is `*u8` in the legacy model, but AIR's `ptr` carries no pointee).
    // The bare `ptr` builtin: an opaque pointer whose element is a byte
    // (`*u8`), so `p[i]` scales by one and a deref loads a byte.
    if (same(nm, "ptr")) { *out = ty_ptr(c, ty_make((char*)"i8", 8, false)); return 0; }
    // Plain enums are integer-backed (tagged by declaration index, like the
    // AIR 3.1 lowerer); enums with payload variants are aggregates.
    if (type.resolved != null && type.resolved.kind == Nk.N_DECL_ENUM)
    {
        Node* en = type.resolved;
        for (usz i = 0; i < en.child_count; i++)
        {
            Node* v = en.children[i];
            if (v == null || v.kind != Nk.N_DECL_VARIANT) { continue; }
            for (usz j = 0; j < v.child_count; j++)
            {
                Node* pc = v.children[j];
                if (pc != null && pfront_core::is_type(pc.kind)) { return 2; }
            }
        }
        *out = ty_make((char*)"i32", 32, true);
        return 0;
    }
    return 2; // f32/f64, i128/u128, str, ptr, void, ... : not representable
}

fn void cat_str(char* dst, usz cap, char* src)
{
    usz i = 0;
    while (i + 1 < cap && dst[i] != 0) { i = i + 1; }
    copy_str(&dst[i], cap - i, src);
}

// Short human-readable text of a type node, for refusal diagnostics.
fn void ty_desc(Node* t, pfront_core::Interner* names, char* out, usz cap)
{
    out[0] = 0;
    if (t == null) { copy_str(out, cap, (char*)"?"); return; }
    if (t.kind == Nk.N_TY_CONSTRAINT && t.child_count == 1) { ty_desc(t.children[0], names, out, cap); return; }
    if (t.kind == Nk.N_TY_UNIT) { copy_str(out, cap, (char*)"unit"); return; }
    if (t.kind == Nk.N_TY_NAME)
    {
        char* nm = names.text(t.name_id);
        copy_str(out, cap, nm != null ? nm : (char*)"?");
        return;
    }
    if (t.kind == Nk.N_TY_TUPLE)
    {
        copy_str(out, cap, (char*)"(");
        for (usz i = 0; i < t.child_count; i++)
        {
            if (i > 0) { cat_str(out, cap, (char*)", "); }
            char[80] part;
            ty_desc(t.children[i], names, &part[0], 80);
            cat_str(out, cap, &part[0]);
        }
        cat_str(out, cap, (char*)")");
        return;
    }
    copy_str(out, cap, pfront_core::kind_name(t.kind));
}

// ── values ──────────────────────────────────────────────────────────────────

struct Val
{
    bool lit;
    bool width_set;
    ulong ival;
    char[96] name;
    TyInfo ty;
}

fn Val val_name(char* name, TyInfo ty)
{
    Val v;
    v.lit = false;
    v.width_set = false;
    v.ival = 0;
    copy_str(&v.name[0], 96, name);
    v.ty = ty;
    return v;
}

fn Val val_lit(ulong ival, TyInfo ty, bool width_set)
{
    Val v;
    v.lit = true;
    v.width_set = width_set;
    v.ival = ival;
    v.name[0] = 0;
    // A float literal's text is what prints (val_str emits "<text>:f64");
    // a zero float made by a coercion or trap needs its text set or the
    // binding prints as ":f64".
    if (ty.set && ty.air[0] == 'f')
    {
        // A decimal literal's text rides val_str; a float value that came
        // from an integer (a folded `~1.5`, a retagged literal) needs one
        // written, or the binding prints as ":f64".
        if (ty.sg) { snprintf(&v.name[0], 96, "%d.0", (int)(long)ival); }
        else { snprintf(&v.name[0], 96, "%llu.0", (ulong)ival); }
    }
    v.ty = ty;
    return v;
}

fn void val_str(Val* v, char* out, usz cap)
{
    if (v.lit)
    {
        char[128] tmp;
        // A decimal literal carries its text (never an exponent form), so
        // what the checker parses back is exactly what the source wrote.
        if (v.ty.set && v.ty.air[0] == 'f')
        {
            snprintf(&tmp[0], 128, "%s:%s", &v.name[0], &v.ty.air[0]);
            copy_str(out, cap, &tmp[0]);
            return;
        }
        ulong iv = v.ival;
        if (v.ty.set && v.ty.width > 0 && v.ty.width < 64)
        {
            iv = iv & ((1UL << v.ty.width) - 1);
        }
        if (v.ty.set) { snprintf(&tmp[0], 128, "%llu:%s", iv, &v.ty.air[0]); }
        // An untyped Pride integer defaults to i64, and AIR refuses a
        // literal without a type (P006: "expected ':' before AIR literal
        // type") -- a bare `store(p, 18446744073709550542)` was the shape
        // that surfaced it.
        else { snprintf(&tmp[0], 128, "%llu:i64", iv); }
        copy_str(out, cap, &tmp[0]);
    }
    else
    {
        out[0] = '%';
        out[1] = 0;
        append_str(out, cap, &v.name[0]);
    }
}

// ── tables ──────────────────────────────────────────────────────────────────

const usz MAX_FNS = 1024;
// Headroom for nested instantiation: the tp table appends an enclosing
// instantiation's entries before the inner rebinding (6+6 for Six), so a
// single bound-parameter cap of 8 rejected well-formed nested generics.
const int MAX_TPS = 64;
const usz FN_POOL_STRIDE = 96;
const int MAX_PARAMS = 32;
const int SC_MAX_FIELDS = 4; // widest aggregate passed by value (fields)

struct FnEnt
{
    Node* decl;
    char* name;
    bool pub;
    bool eff; // declared `! [..]` — takes the handler-stack pointer
    TyInfo res;
    int arity;
    TyInfo[MAX_PARAMS] param_ty;
    char*[MAX_PARAMS] param_src;
    // Monomorphization bindings for a generic declaration.
    char[16][MAX_TPS] tp_name;
    TyInfo[MAX_TPS] tp_ty;
    int tp_n;
    bool ext;         // signature-only `extern def` import
    bool ext_line;    // its AIR declaration line has been queued
    bool variadic;    // `...` after the fixed prefix — extra args are legal
    // By-value scalar parameters (non-pub aggregates): param k travels as one
    // scalar parameter per field instead of a slot pointer. scal_bind[k] is
    // the clause binder the body names the parameter by.
    bool[MAX_PARAMS] scal;
    Node*[MAX_PARAMS] scal_bind;
}

struct VarEnt
{
    char* src;
    Val v;
    int scope;
    bool alive;
}

struct Dest
{
    bool is_done;
    int join_idx;   // index into c.joins when >= 0
    int loop_idx;   // index into c.loops (continue to head) when >= 0
}

struct JoinEnt
{
    char[96] label;
    bool has_primary;
    char[96] pri_src;
    bool has_pri_src;
    TyInfo pri_ty;
    int nargs;
    char*[64] arg_src;
    bool[64] arg_pri;
    TyInfo[64] arg_ty;
    char*[64] arg_name;
    Buf* prod;
}

struct LoopEnt
{
    char[96] head;
    Dest exit;
    int nparams;
    char*[64] p_src;    // source names, in parameter order
    TyInfo[64] p_ty;    // parameter types, in parameter order
    bool has_binder;
    // do-while rotation (C16): `continue` targets the latch join that re-tests
    // the condition, instead of a phase bit carried through the loop. The latch
    // takes the same carried values as the head, so `continue` goes through the
    // join-edge path and passes the current ones.
    int latch_join;
    bool has_latch;
}

struct Region
{
    usz var_mark;
    int join_mark;
    int loop_mark;
    int scope;
    Buf* cur;
    int depth;
    bool terminated;
}

const usz MAX_USED = 65536;
const int MAX_VARS = 32768;
const int MAX_JOINS = 4096;
const int MAX_LOOPS = 1024;
const int MAX_REGIONS = 2048;
const usz USED_STRIDE = 96;

struct Ctx
{
    int braces;

    pfront_core::Interner* names;
    // Pointee records for `ptr` types (see ty_ptr); heap-side, so the emitter
    // frame cost of remembering a pointee is one pointer.
    PtrElem[1024] pe_pool;
    AggInfo[AGG_CAP] agg_pool;
    int agg_n;
    // Record declarations already laid out, so a recursive field
    // (`next : *ListNode`) reuses the layout instead of rebuilding it —
    // rebuilding recursed until the pool starved and later functions
    // lost their pointee.
    Node*[AGG_CAP] agg_map_decl;
    AggInfo*[AGG_CAP] agg_map_ai;
    // Memo for `[T; N]` layouts: one record per (element layout, count).
    AggInfo*[ARR_MEMO_CAP] arr_memo_ai;
    TyInfo[ARR_MEMO_CAP] arr_memo_elem;
    long[ARR_MEMO_CAP] arr_memo_cnt;
    int arr_memo_n;
    int agg_map_n;
    AggInfo* str_ai; // memoized `str` layout: (ptr, len) (decision 7)
    // `dyn I` trait-object layouts, memoized per interface declaration:
    // the {vtable, data} pair every value of that dyn type shares.
    Node*[32] dyn_iface;
    AggInfo*[32] dyn_ai;
    int dyn_n;
    AggInfo* slice_ai; // memoized `[T]` layout: (ptr, len), len in elements (decision 8)
    // Top-level type declarations by name (a `ty-path` like `geom::Vec2`
    // arrives without a resolved declaration; the emitter looks the last
    // segment up here, recursing into `module` blocks).
    Node*[512] tydecl_node;
    int tydecl_n;
    AggInfo* fn_ai; // memoized layout-only {fn, env} pair (null-key, decision 5)
    Node* root; // the program, for effect/op declaration lookup (decision 6)
    Node** imports;   // N_MODULE roots of the program's other loaded modules
    usz    import_n;  // their count; searched after `root` for effect ops
    char[64][64] op_keys; // "Effect.op" interning: one op id per file
    int op_n;
    Node* k_pat; // the resume-continuation binder of the arm being lowered
    int cont_inline_n; // nesting of continuation-passing calls being inlined
    int arm_n; // generated handler-arm counter
    // Rung 27 — handler specialization. While a handle body lowers, `hose_n`
    // active frames record their tags; a perform marks the innermost frame
    // its walk would consult, and hp_var (every effectful call or closure)
    // marks all tagged frames. A frame never marked skips push, dispatch
    // and complete entirely — its tags can never be consulted.
    int hose_n;
    int[32] hose_tag_n;
    int[512] hose_tag;   // frame * 16 + slot -> op id
    Node*[512] hose_arm; // frame * 16 + slot -> arm node
    bool[32] hose_seen;
    // Inside a generated def (lambda/adapter): its performs may run after
    // the enclosing handle exits, so direct dispatch is off there.
    int gen_depth;
    // While an inline (direct) arm lowers: a tail `k(x)` is the value.
    bool hose_direct;
    // Memo for decl_may_perform: declaration -> answer (in-progress reads
    // as true, which only ever refuses an elision).
    Node*[128] mp_decl;
    bool[128] mp_val;
    int mp_n;
    int pe_n;
    // True while emit_end lowers a tail expression: an unknown-field miss
    // may cut the path with `trap` there (the edge is never emitted).
    bool field_tail;
    // C5 — tail self-recursion: while emit_fn lowers a parameter-join-
    // wrapped body, `tc_decl` names the function and `tc_join` its join
    // label; a direct self-call in tail position then lowers to `jump`
    // back to the head instead of `call`.
    bool tc_active;
    Node* tc_decl;
    char[96] tc_join;
    int tc_n;
    TyInfo[MAX_PARAMS] tc_ty;
    char* src_path;
    Node* fn_decl;
    Buf out;
    Buf gen; // generated defs (adapters, lambdas), appended after the fn loop
    Buf extb; // `extern def @name = "sym";` lines, appended after the fn loop
    Buf rod;  // `global @air4cs_N : i8 = "...\0" : i8;` c-string blobs (.rodata)
    int rod_n;
    // Scalarized parameters of the function being emitted: the binder, its
    // layout, and one Val per field (slot i*SC_MAX_FIELDS + j).
    bool[MAX_PARAMS] sc_on;
    Node*[MAX_PARAMS] sc_bind;
    AggInfo*[MAX_PARAMS] sc_agg;
    Val[128] sc_val;
    // Scalar locals: `let p = S { ... }` whose every use is a field read or a
    // by-value argument, so the value never needs a slot. sl_mark names the
    // candidate lets (whole program); sl_bind/sl_val are the lowered ones.
    Node*[64] sl_mark;
    int sl_mark_n;
    Node*[64] sl_bind;
    AggInfo*[64] sl_agg;
    Val[256] sl_val;
    int sl_n;
    Buf* cur;
    int depth;
    char* err;
    char[512] err_buf;
    Node* err_at;
    bool terminated;

    FnEnt* fns;
    int fn_n;
    // register_fn's reuse hit: the index of an existing entry that carries
    // the same C symbol AND arity as the declaration just registered.
    int fn_reuse;
    // Stable storage for mangled instantiation names.
    char[MAX_FNS * FN_POOL_STRIDE] fn_pool;
    usz fn_pool_n;
    // Active generic bindings while emitting one function body.
    char[16][MAX_TPS] tp_name;
    TyInfo[MAX_TPS] tp_ty;
    int tp_n;

    // Bitmask of generated software helpers (see emit_helpers).
    ulong hlp_mask;
    // Fill helpers a large array repeat calls: one per (element type, size).
    char[16][16] fill_ty;
    long[16] fill_es;
    int fill_n;
    int itm_mask; // interpolation helpers in use: 1=itoa, 2=scop, 4=ccop
    int lam_n; // generated lambda counter (unique across the module)
    char[64][128] gen_names; // adapters already generated
    int gen_n;
    char** gdef_names; // globals whose air4g_* defs were emitted; a heap
    int gdef_n;        // list because a module can hold thousands (linux
    int gdef_cap;      // has 912) and the old 96-slot array silently
                       // stopped marking, re-emitting duplicates
    int gcell_n;             // next runtime cell id

    // per-function state
    char[MAX_USED * USED_STRIDE] used_buf;
    int used_n;
    VarEnt[MAX_VARS] vars;
    int var_n;
    int scope;
    JoinEnt[MAX_JOINS] joins;
    int join_n;
    LoopEnt[MAX_LOOPS] loops;
    int loop_n;
    Region[MAX_REGIONS] regions;
    int region_n;
    int tmp_n;
    int cond_n;
    int lhs_n;
    int rhs_n;
    int label_n;
    int v_n;
    TyInfo res;
    int arity;
    char*[MAX_PARAMS] slot_src;
}

// The file a node was parsed from: nodes of an imported module carry that
// module's path, so a diagnostic names the file that holds the construct.
fn char* node_file(Node* at, char* entry_path)
{
    if (at != null && at.owner != null && at.owner.path != null) { return at.owner.path; }
    return entry_path;
}

fn void fail(Ctx* c, Node* at, char* msg)
{
    if (c.err != null) { return; }
    copy_str(&c.err_buf[0], 512, msg);
    c.err = &c.err_buf[0];
    c.err_at = at;
}

fn void emit_s(Ctx* c, char* s)
{
    buf_add(c.cur, s);
    usz i = 0;
    while (s[i] != 0)
    {
        if (s[i] == '{')
        {
            c.braces = c.braces + 1;
            if (c.braces >= 4096 && c.err == null)
            {
                fail(c, c.fn_decl, (char*)"control flow nests too deeply for AIR 4");
            }
        }
        else if (s[i] == '}') { c.braces = c.braces - 1; }
        i++;
    }
}

fn void emit_indent(Ctx* c)
{
    for (int i = 0; i < c.depth; i++) { emit_s(c, "  "); }
}

fn void emit_line(Ctx* c, char* s)
{
    emit_indent(c);
    emit_s(c, s);
    emit_s(c, "\n");
}

// ── fresh names ─────────────────────────────────────────────────────────────

fn char* used_at(Ctx* c, int i) { return &c.used_buf[(usz)i * USED_STRIDE]; }

fn bool name_taken(Ctx* c, char* nm)
{
    for (int i = 0; i < c.used_n; i++)
    {
        if (same(used_at(c, i), nm)) { return true; }
    }
    return false;
}

// The function whose lowering minted more than MAX_USED names: the message
// names it, since a body that size is a lowering blow-up to look at.
fn void fail_too_many_names(Ctx* c)
{
    char[200] tm;
    char* fnm = c.fn_decl != null ? c.names.text(c.fn_decl.name_id) : null;
    snprintf(&tm[0], 200, "too many names in function %s (lowering minted %d)", fnm != null ? fnm : "?", c.used_n);
    fail(c, c.fn_decl, &tm[0]);
}

fn void mark_name(Ctx* c, char* nm)
{
    if (c.used_n >= (int)MAX_USED) { fail_too_many_names(c); return; }
    copy_str(used_at(c, c.used_n), USED_STRIDE, nm);
    c.used_n++;
}

fn char* fresh(Ctx* c, char* preferred)
{
    char[96] tmp;
    if (preferred != null && preferred[0] != 0 && global_name(preferred))
    {
        copy_str(&tmp[0], 96, preferred);
        if (!name_taken(c, &tmp[0]))
        {
            mark_name(c, &tmp[0]);
            if (c.err != null) { return (char*)""; }
            return used_at(c, c.used_n - 1);
        }
        for (ulong n = 1; n < 4096; n++)
        {
            snprintf(&tmp[0], 96, "%s_%llu", preferred, n);
            if (!name_taken(c, &tmp[0]))
            {
                mark_name(c, &tmp[0]);
                if (c.err != null) { return (char*)""; }
                return used_at(c, c.used_n - 1);
            }
        }
    }
    // Unnamed temporaries get a generated name.
    return fresh_prefixed(c, "air4_tmp_", &c.tmp_n);
}

fn char* fresh_prefixed(Ctx* c, char* prefix, int* counter)
{
    char[96] tmp;
    for (;;)
    {
        snprintf(&tmp[0], 96, "%s%d", prefix, *counter);
        *counter = *counter + 1;
        if (!name_taken(c, &tmp[0]))
        {
            mark_name(c, &tmp[0]);
            if (c.err != null) { return (char*)""; }
            return used_at(c, c.used_n - 1);
        }
    }
}

// Reserves the next free `prefixN` string WITHOUT marking it taken. The name
// is only consumed when a later fresh() call adopts it, so a condition that
// turns out to need no comparison (a plain ident) leaks nothing and the
// counter still advances.
fn char* peek_prefixed(Ctx* c, char* prefix, int* counter)
{
    if (c.used_n >= (int)MAX_USED) { fail_too_many_names(c); return (char*)""; }
    char* slot = used_at(c, c.used_n);
    for (;;)
    {
        snprintf(slot, USED_STRIDE, "%s%d", prefix, *counter);
        *counter = *counter + 1;
        if (!name_taken(c, slot)) { return slot; }
    }
}

// ── variable scope ──────────────────────────────────────────────────────────

fn void reg_var(Ctx* c, char* src, Val v)
{
    if (src == null) { return; }
    if (c.var_n >= MAX_VARS) { fail(c, c.fn_decl, (char*)"too many bindings in function"); return; }
    c.vars[c.var_n].src = src;
    c.vars[c.var_n].v = v;
    c.vars[c.var_n].scope = c.scope;
    c.vars[c.var_n].alive = true;
    c.var_n++;
}

fn Val* lookup_var(Ctx* c, char* src)
{
    for (int i = c.var_n - 1; i >= 0; i--)
    {
        if (c.vars[i].alive && same(c.vars[i].src, src)) { return &c.vars[i].v; }
    }
    return null;
}

// ── regions ─────────────────────────────────────────────────────────────────

fn void close_open_joins(Ctx* c, int down_to)
{
    while (c.join_n > down_to)
    {
        c.join_n--;
        JoinEnt* j = &c.joins[c.join_n];
        emit_indent(c);
        emit_s(c, "}\n");
        emit_indent(c);
        emit_s(c, "in {\n");
        if (j.prod != null && j.prod.data != null) { emit_s(c, j.prod.data); }
        emit_indent(c);
        emit_s(c, "}\n");
        if (j.prod != null) { buf_free(j.prod); free(j.prod); j.prod = null; }
    }
}

fn void region_push(Ctx* c)
{
    if (c.region_n >= MAX_REGIONS) { fail(c, c.fn_decl, (char*)"control flow nested too deeply"); return; }
    Region* r = &c.regions[c.region_n];
    r.var_mark = (usz)c.var_n;
    r.join_mark = c.join_n;
    r.loop_mark = c.loop_n;
    r.scope = c.scope;
    r.cur = c.cur;
    r.depth = c.depth;
    r.terminated = c.terminated;
    c.region_n++;
    c.scope++;
    c.terminated = false;
}

fn void region_pop(Ctx* c)
{
    if (c.region_n == 0) { return; }
    c.region_n--;
    Region* r = &c.regions[c.region_n];
    c.cur = r.cur;
    close_open_joins(c, r.join_mark);
    c.var_n = (int)r.var_mark;
    c.scope = r.scope;
    c.loop_n = r.loop_mark;
    c.depth = r.depth;
    c.terminated = r.terminated;
}

// ── value coercion / unification ────────────────────────────────────────────

// Retag an integer literal as a float literal of `want`.  AIR's decimal
// literal syntax is UNSIGNED, so a negative value is emitted as
// `sub(0.0:T, |x|.0:T)` into a fresh binding.  Returns false on error.
fn bool lit_int_to_float(Ctx* c, Val* v, TyInfo want)
{
    long sv = (long)v.ival;
    if (want.sg && sv < 0)
    {
        ulong mag = (ulong)(-sv);
        char[64] mt;
        snprintf(&mt[0], 64, "%llu.0:%s", (ulong)mag, &want.air[0]);
        char* nm = fresh(c, null);
        if (c.err != null) { return false; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, nm);
        emit_s(c, " = sub(0.0:");
        emit_s(c, &want.air[0]);
        emit_s(c, ", ");
        emit_s(c, &mt[0]);
        emit_s(c, ");\n");
        *v = val_name(nm, want);
        return c.err == null;
    }
    snprintf(&v.name[0], 96, "%llu.0", (ulong)v.ival);
    v.ty = want;
    return true;
}

fn bool coerce(Ctx* c, Val* v, TyInfo want, Node* at)
{
    if (!want.set) { return true; }
    if (v.lit)
    {
        if (!v.width_set)
        {
            // An untyped integer literal adopts the context type; in a float
            // context it needs decimal TEXT, which val_str prints verbatim,
            // and AIR's decimal literal syntax is UNSIGNED: a negative one
            // becomes `sub(0.0:T, |x|.0:T)`.
            if (want.set && want.air[0] == 'f')
            {
                return lit_int_to_float(c, v, want);
            }
            v.ty = want;
            return true;
        }
        if (!same(&v.ty.air[0], &want.air[0]))
        {
            // Pride is untyped: an integer literal in a mismatched context
            // retags to the context type; val_str masks the value to that
            // width, which is the wrapping conversion the runtime performs.
            if (v.ty.set && v.ty.air[0] == 'i' && want.set && want.air[0] == 'i')
            {
                v.ty = want;
                return true;
            }
            // An integer literal in a float context is that exact value;
            // a decimal literal adapts between the float widths. A decimal
            // literal in an integer context has no integer value to take.
            if (v.ty.set && want.set && want.air[0] == 'f' &&
                (v.ty.air[0] == 'i' || v.ty.air[0] == 'f'))
            {
                // val_str prints a float literal's decimal TEXT; an integer
                // literal arrives with no text, so write one (splitting a
                // negative) before retagging or the edge prints as `:f64`.
                if (v.ty.air[0] == 'i')
                {
                    return lit_int_to_float(c, v, want);
                }
                v.ty = want;
                return true;
            }
            // Pride is untyped: a literal that cannot reach the context
            // type is a runtime type error.  Open the trap-join and hand the
            // caller a type-correct zero, the same path a mismatched
            // non-literal operand takes below.
            open_trap(c, at);
            if (c.err != null) { return false; }
            *v = val_lit(0, want, true);
            return true;
        }
        return true;
    }
    // Array -> slice decay (decision 8) — delegated to keep coerce's
    // frame small for deep call chains.
    {
        bool d_hnd = false;
        bool d_ok = coerce_array_to_slice(c, v, want, at, &d_hnd);
        if (d_hnd) { return d_ok; }
    }
    if (!v.ty.set || !same(&v.ty.air[0], &want.air[0]))
    {
        // A wider int in an i1 context converts through truthiness; the
        // shape mismatch is already reported as a warning by the frontend.
        if (v.ty.set && v.ty.air[0] == 'i' && v.ty.width > 1 &&
            want.set && want.air[0] == 'i' && want.width == 1)
        {
            *v = emit_ne0(c, *v, null);
            return c.err == null;
        }
        // An integer operand of a different width adapts the way a cast
        // would: the context picked the operand type, the value just has
        // to reach it (a narrow field load in a wide comparison).
        if (v.ty.set && v.ty.air[0] == 'i' && want.set && want.air[0] == 'i')
        {
            *v = fit_to(c, *v, want, null, at);
            return c.err == null;
        }
        // Pride is untyped: a value that cannot reach the operand type is
        // a runtime type error, not a compile failure. Open the trap-join
        // (the structure a bad call arity already gets) so the rest of the
        // block continues well formed in the unreachable continuation, and
        // hand the caller a type-correct zero.
        open_trap(c, at);
        if (c.err != null) { return false; }
        *v = val_lit(0, want, true);
        return true;
    }
    return true;
}

fn bool unify_vals(Ctx* c, Val* a, Val* b, TyInfo* out, Node* at)
{
    if (a.lit && !a.width_set && b.ty.set) { a.ty = b.ty; }
    if (b.lit && !b.width_set && a.ty.set) { b.ty = a.ty; }
    // A suffixed integer literal in a mismatched int context retags to the
    // context type — the same wrapping conversion coerce() performs.
    if (a.lit && b.ty.set && b.ty.air[0] == 'i' && a.ty.set &&
        a.ty.air[0] == 'i' && !same(&a.ty.air[0], &b.ty.air[0]))
    {
        a.ty = b.ty;
    }
    if (b.lit && a.ty.set && a.ty.air[0] == 'i' && b.ty.set &&
        b.ty.air[0] == 'i' && !same(&b.ty.air[0], &a.ty.air[0]))
    {
        b.ty = a.ty;
    }
    // A literal adapts between the float widths, and an integer literal
    // takes the float context — the same coercion coerce() performs.
    if (a.lit && b.ty.set && b.ty.air[0] == 'f' && a.ty.set &&
        (a.ty.air[0] == 'f' || a.ty.air[0] == 'i') && !same(&a.ty.air[0], &b.ty.air[0]))
    {
        a.ty = b.ty;
    }
    if (b.lit && a.ty.set && a.ty.air[0] == 'f' && b.ty.set &&
        (b.ty.air[0] == 'f' || b.ty.air[0] == 'i') && !same(&b.ty.air[0], &a.ty.air[0]))
    {
        b.ty = a.ty;
    }
    if (a.ty.set && b.ty.set)
    {
        if (!same(&a.ty.air[0], &b.ty.air[0]))
        {
            // Untyped: mismatched operands are a runtime type error — the
            // trap-join owns the rest of the block and both sides become
            // the zero of a common type for the unreachable continuation.
            open_trap(c, at);
            if (c.err != null) { return false; }
            *a = val_lit(0, ty_make((char*)"i64", 64, true), true);
            *b = val_lit(0, ty_make((char*)"i64", 64, true), true);
            a.name[0] = 0;
            b.name[0] = 0;
            *out = ty_make((char*)"i64", 64, true);
            out.set = true;
            return true;
        }
        if (a.lit && !b.lit) { *out = b.ty; }
        else { *out = a.ty; }
        out.set = true;
        return true;
    }
    if (a.ty.set) { b.ty = a.ty; *out = a.ty; return true; }
    if (b.ty.set) { a.ty = b.ty; *out = b.ty; return true; }
    a.ty = ty_default();
    b.ty = a.ty;
    *out = a.ty;
    return true;
}

// ── assigned-variable collection (join / loop carry) ────────────────────────

fn void collect_assigned(Ctx* c, Node* n, char** out, int* count, int cap)
{
    if (n == null || c.err != null) { return; }
    if (n.kind == Nk.N_STMT_ASSIGN || n.kind == Nk.N_STMT_COMPOUND_ASSIGN ||
        n.kind == Nk.N_EXPR_ASSIGN)
    {
        if (n.child_count >= 1 && n.children[0].kind == Nk.N_EXPR_IDENT)
        {
            char* src = c.names.text(n.children[0].name_id);
            if (src != null && lookup_var(c, src) != null)
            {
                for (int i = 0; i < *count; i++) { if (same(out[i], src)) { return; } }
                if (*count < cap) { out[*count] = src; *count = *count + 1; }
            }
        }
    }
    for (usz i = 0; i < n.child_count; i++) { collect_assigned(c, n.children[i], out, count, cap); }
}

// ── destinations ────────────────────────────────────────────────────────────

fn Dest dest_done() { Dest d; d.is_done = true; d.join_idx = -1; d.loop_idx = -1; return d; }
fn Dest dest_join(int idx) { Dest d; d.is_done = false; d.join_idx = idx; d.loop_idx = -1; return d; }
fn Dest dest_loop(int idx) { Dest d; d.is_done = false; d.join_idx = -1; d.loop_idx = idx; return d; }

fn void emit_edge(Ctx* c, Val v, Dest d, Node* at)
{
    if (c.err != null) { return; }
    char[160] vs;
    if (d.is_done)
    {
        if (!coerce(c, &v, c.res, at)) { return; }
        val_str(&v, &vs[0], 160);
        emit_indent(c);
        emit_s(c, "\xe2\x9f\xa8 ");
        emit_s(c, &vs[0]);
        emit_s(c, " | ^done\xe2\x9f\xa9\n");
        return;
    }
    if (d.loop_idx >= 0)
    {
        if (d.loop_idx >= c.loop_n) { fail(c, at, (char*)"continue outside a loop"); return; }
        LoopEnt* lp = &c.loops[d.loop_idx];
        // A rotated do-while re-tests its condition in a latch join, so
        // `continue` jumps there rather than back to the head — through the
        // join-edge path, which passes the latch's carried values.
        if (lp.has_latch)
        {
            emit_edge(c, v, dest_join(lp.latch_join), at);
            return;
        }
        emit_head_jump(c, lp, at, -1);
        return;
    }
    if (d.join_idx < 0 || d.join_idx >= c.join_n) { fail(c, at, (char*)"dangling continuation"); return; }
    JoinEnt* j = &c.joins[d.join_idx];
    if (j.nargs == 0)
    {
        emit_indent(c);
        emit_s(c, "jump ^");
        emit_s(c, &j.label[0]);
        emit_s(c, "();\n");
        return;
    }
    if (j.has_primary && j.nargs == 1)
    {
        if (!coerce(c, &v, j.pri_ty, at)) { return; }
        val_str(&v, &vs[0], 160);
        emit_indent(c);
        emit_s(c, "\xe2\x9f\xa8 ");
        emit_s(c, &vs[0]);
        emit_s(c, " | ^");
        emit_s(c, &j.label[0]);
        emit_s(c, "\xe2\x9f\xa9\n");
        return;
    }
    // Coerce every argument first: a conversion emits its `let` into the
    // stream, and that must land BEFORE `jump ^l(`, never inside its
    // argument list.
    char[64][160] pieces; // JoinEnt caps nargs at64
    for (int i = 0; i < j.nargs; i++)
    {
        if (j.arg_pri[i])
        {
            if (!coerce(c, &v, j.arg_ty[i], at)) { return; }
            val_str(&v, &pieces[i][0], 160);
        }
        else
        {
            Val* cv = lookup_var(c, j.arg_src[i]);
            if (cv == null) { fail(c, at, (char*)"carried variable left scope"); return; }
            Val tmp = *cv;
            if (!coerce(c, &tmp, j.arg_ty[i], at)) { return; }
            val_str(&tmp, &pieces[i][0], 160);
        }
    }
    emit_indent(c);
    emit_s(c, "jump ^");
    emit_s(c, &j.label[0]);
    emit_s(c, "(");
    for (int i = 0; i < j.nargs; i++)
    {
        if (i > 0) { emit_s(c, ", "); }
        emit_s(c, &pieces[i][0]);
    }
    emit_s(c, ");\n");
}

fn void emit_unit_to(Ctx* c, Dest d, Node* at)
{
    Val u = val_lit(0, ty_unit(), true);
    emit_edge(c, u, d, at);
}

// ── join opening ────────────────────────────────────────────────────────────

// `join ^l(params) { <continuation> } in { <producer> }`. The producer is
// lowered now into a side buffer; the continuation keeps flowing into the
// current buffer and the join is closed when the enclosing region ends.
// Parameter type for an edge: an unset-typed value (an uninitialized
// literal, e.g. `let mut s = 0` before any typed use) takes the function
// result type, falling back to i64.
fn TyInfo edge_ty(Ctx* c, TyInfo t)
{
    if (t.set) { return t; }
    if (c.res.set) { return c.res; }
    return ty_default();
}

fn int open_join(Ctx* c, Node* producer, char* pri_src, bool has_pri, TyInfo pri_ty)
{
    return open_join_prefixed(c, producer, pri_src, has_pri, pri_ty, (char*)"air4_j_");
}

// Same join, with a say in its label. C16's do-while latch uses
// `air4_latch_` so the emitted text says what the block is for.
fn int open_join_prefixed(Ctx* c, Node* producer, char* pri_src, bool has_pri, TyInfo pri_ty,
                          char* prefix)
{
    if (c.err != null) { return -1; }
    if (c.join_n >= MAX_JOINS) { fail(c, c.fn_decl, (char*)"too many joins in function"); return -1; }
    int idx = c.join_n;
    JoinEnt* j = &c.joins[idx];
    c.join_n++;
    j.prod = null;
    j.has_primary = has_pri;
    j.has_pri_src = pri_src != null;
    j.nargs = 0;
    j.pri_src[0] = 0;
    j.pri_ty = pri_ty;
    if (pri_src != null) { copy_str(&j.pri_src[0], 96, pri_src); }

    char* lbl = fresh_prefixed(c, prefix, &c.label_n);
    if (c.err != null) { c.join_n--; return -1; }
    copy_str(&j.label[0], 96, lbl);

    char*[64] carry;
    int carry_n = 0;
    collect_assigned(c, producer, &carry[0], &carry_n, 64);
    if (c.err != null) { c.join_n--; return -1; }

    int slot = 0;
    if (has_pri)
    {
        char* pn = fresh(c, pri_src);
        if (c.err != null) { c.join_n--; return -1; }
        j.arg_src[slot] = pri_src;
        j.arg_pri[slot] = true;
        j.arg_ty[slot] = edge_ty(c, pri_ty);
        j.arg_name[slot] = pn;
        slot++;
    }
    for (int i = 0; i < carry_n; i++)
    {
        if (has_pri && pri_src != null && same(carry[i], pri_src)) { continue; }
        Val* cur = lookup_var(c, carry[i]);
        if (cur == null) { continue; }
        char* pn = fresh(c, carry[i]);
        if (c.err != null) { c.join_n--; return -1; }
        j.arg_src[slot] = carry[i];
        j.arg_pri[slot] = false;
        j.arg_ty[slot] = edge_ty(c, cur.ty);
        j.arg_name[slot] = pn;
        slot++;
    }
    j.nargs = slot;

    // Header into the continuation buffer.
    emit_indent(c);
    emit_s(c, "join ^");
    emit_s(c, &j.label[0]);
    emit_s(c, "(");
    for (int i = 0; i < j.nargs; i++)
    {
        if (i > 0) { emit_s(c, ", "); }
        emit_s(c, "%");
        emit_s(c, j.arg_name[i]);
        emit_s(c, ": ");
        emit_s(c, &j.arg_ty[i].air[0]);
    }
    emit_s(c, ") {\n");
    c.depth++;

    // Producer into a side buffer.
    j.prod = (Buf*)malloc(256);
    if (j.prod == null) { fail(c, c.fn_decl, (char*)"out of memory"); c.join_n--; return -1; }
    buf_init(j.prod);
    Buf* main_buf = c.cur;
    int main_depth = c.depth;
    bool was_term = c.terminated;
    c.cur = j.prod;
    c.depth = main_depth;
    c.terminated = false;
    region_push(c);
    emit_end(c, producer, dest_join(idx));
    region_pop(c);
    c.cur = main_buf;
    c.depth = main_depth;
    c.terminated = was_term;

    // Register parameters for the continuation.
    for (int i = 0; i < j.nargs; i++)
    {
        if (j.arg_pri[i] && !j.has_pri_src) { continue; } // synthetic primary
        Val pv = val_name(j.arg_name[i], j.arg_ty[i]);
        reg_var(c, j.arg_src[i], pv);
    }
    if (c.err != null) { return -1; }
    return idx;
}

fn Val join_primary_val(Ctx* c, int idx)
{
    JoinEnt* j = &c.joins[idx];
    return val_name(j.arg_name[0], j.pri_ty);
}

// ── operator helpers ────────────────────────────────────────────────────────

fn char* air_arith_op(int op, bool* ok)
{
    *ok = true;
    switch ((Tk)op)
    {
        case Tk.TOKEN_PLUS:
        case Tk.TOKEN_PLUS_PERCENT:
        case Tk.TOKEN_PLUSEQ: return (char*)"add";
        case Tk.TOKEN_MINUS:
        case Tk.TOKEN_MINUS_PERCENT:
        case Tk.TOKEN_MINUSEQ: return (char*)"sub";
        case Tk.TOKEN_STAR:
        case Tk.TOKEN_STAR_PERCENT:
        case Tk.TOKEN_STAREQ: return (char*)"mul";
        // `/` and `%` are deliberately absent: the kernel has no integer
        // div/rem operation, so lower_binary routes them through the
        // software helpers (and fdiv for floats).
        default:
            *ok = false;
            return (char*)"";
    }
}

fn bool is_comparison(int op)
{
    Tk t = (Tk)op;
    return t == Tk.TOKEN_EQEQ || t == Tk.TOKEN_NEQ || t == Tk.TOKEN_LT ||
           t == Tk.TOKEN_LTEQ || t == Tk.TOKEN_GT || t == Tk.TOKEN_GTEQ ||
           t == Tk.TOKEN_LEQ_UNI || t == Tk.TOKEN_GEQ_UNI || t == Tk.TOKEN_NEQ_UNI;
}

fn Val emit_not_i1(Ctx* c, Val v, char* preferred)
{
    char* nm = fresh(c, preferred);
    if (c.err != null) { return v; }
    if (!v.ty.set) { v.ty = ty_i1(); }
    char[160] vs;
    val_str(&v, &vs[0], 160);
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, nm);
    emit_s(c, " = sub(1:i1, ");
    emit_s(c, &vs[0]);
    emit_s(c, ");\n");
    return val_name(nm, ty_i1());
}

fn Val emit_ne0(Ctx* c, Val v, char* preferred)
{
    if (!v.ty.set) { v.ty = ty_default(); }
    char* eqn = fresh(c, null);
    if (c.err != null) { return v; }
    char[160] vs;
    val_str(&v, &vs[0], 160);
    char[64] zero;
    snprintf(&zero[0], 64, "0:%s", &v.ty.air[0]);
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, eqn);
    emit_s(c, " = eq(");
    emit_s(c, &vs[0]);
    emit_s(c, ", ");
    emit_s(c, &zero[0]);
    emit_s(c, ");\n");
    return emit_not_i1(c, val_name(eqn, ty_i1()), preferred);
}

// eq / ne / lt / le / gt / ge over the unified operand type. Signed ordered
// comparisons emit slt; unsigned ordered comparisons emit ult.
fn Val emit_cmp(Ctx* c, int op, Val l, Val r, char* preferred, Node* at)
{
    TyInfo ot;
    if (!unify_vals(c, &l, &r, &ot, at)) { return val_lit(0, ty_i1(), true); }
    Tk t = (Tk)op;
    if (t == Tk.TOKEN_LEQ_UNI) { t = Tk.TOKEN_LTEQ; }
    else if (t == Tk.TOKEN_GEQ_UNI) { t = Tk.TOKEN_GTEQ; }
    else if (t == Tk.TOKEN_NEQ_UNI) { t = Tk.TOKEN_NEQ; }
    bool ordered = t == Tk.TOKEN_LT || t == Tk.TOKEN_LTEQ ||
                   t == Tk.TOKEN_GT || t == Tk.TOKEN_GTEQ;
    bool signed_cmp = ordered && ot.sg && ot.width > 1;
    // Float comparisons are IEEE operations in the kernel: no signedness
    // bias, no integer ordering, and NaN compares false.
    if (ot.set && ot.air[0] == 'f')
    {
        char[160] fls;
        char[160] frs;
        val_str(&l, &fls[0], 160);
        val_str(&r, &frs[0], 160);
        if (t == Tk.TOKEN_EQEQ || t == Tk.TOKEN_NEQ)
        {
            char* eqn = fresh(c, t == Tk.TOKEN_EQEQ ? preferred : null);
            if (c.err != null) { return val_lit(0, ty_i1(), true); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, eqn);
            emit_s(c, " = feq(");
            emit_s(c, &fls[0]);
            emit_s(c, ", ");
            emit_s(c, &frs[0]);
            emit_s(c, ");\n");
            Val feqv = val_name(eqn, ty_i1());
            if (t == Tk.TOKEN_EQEQ) { return feqv; }
            return emit_not_i1(c, feqv, preferred);
        }
        bool swap = t == Tk.TOKEN_GT || t == Tk.TOKEN_GTEQ;
        bool le = t == Tk.TOKEN_LTEQ || t == Tk.TOKEN_GTEQ;
        char[160] fa;
        char[160] fb;
        if (swap) { copy_str(&fa[0], 160, &frs[0]); copy_str(&fb[0], 160, &fls[0]); }
        else { copy_str(&fa[0], 160, &fls[0]); copy_str(&fb[0], 160, &frs[0]); }
        char* fcmpn = fresh(c, preferred);
        if (c.err != null) { return val_lit(0, ty_i1(), true); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, fcmpn);
        emit_s(c, le ? " = fle(" : " = flt(");
        emit_s(c, &fa[0]);
        emit_s(c, ", ");
        emit_s(c, &fb[0]);
        emit_s(c, ");\n");
        return val_name(fcmpn, ty_i1());
    }
    char[160] ls;
    char[160] rs;
    val_str(&l, &ls[0], 160);
    val_str(&r, &rs[0], 160);

    if (t == Tk.TOKEN_EQEQ || t == Tk.TOKEN_NEQ)
    {
        char* eqn = fresh(c, t == Tk.TOKEN_EQEQ ? preferred : null);
        if (c.err != null) { return val_lit(0, ty_i1(), true); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, eqn);
        emit_s(c, " = eq(");
        emit_s(c, &ls[0]);
        emit_s(c, ", ");
        emit_s(c, &rs[0]);
        emit_s(c, ");\n");
        Val eqv = val_name(eqn, ty_i1());
        if (t == Tk.TOKEN_EQEQ) { return eqv; }
        return emit_not_i1(c, eqv, preferred);
    }

    char[160] a;
    char[160] b;
    bool negated = false;
    if (t == Tk.TOKEN_LT) { copy_str(&a[0], 160, &ls[0]); copy_str(&b[0], 160, &rs[0]); }
    else if (t == Tk.TOKEN_GT) { copy_str(&a[0], 160, &rs[0]); copy_str(&b[0], 160, &ls[0]); }
    else if (t == Tk.TOKEN_LTEQ) { copy_str(&a[0], 160, &rs[0]); copy_str(&b[0], 160, &ls[0]); negated = true; }
    else { copy_str(&a[0], 160, &ls[0]); copy_str(&b[0], 160, &rs[0]); negated = true; }

    char* cmpn = fresh(c, negated ? null : preferred);
    if (c.err != null) { return val_lit(0, ty_i1(), true); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, cmpn);
    emit_s(c, signed_cmp ? " = slt(" : " = ult(");
    emit_s(c, &a[0]);
    emit_s(c, ", ");
    emit_s(c, &b[0]);
    emit_s(c, ");\n");
    Val cmpv = val_name(cmpn, ty_i1());
    if (!negated) { return cmpv; }
    return emit_not_i1(c, cmpv, preferred);
}

// ── shallow type inference (for unannotated control-flow bindings) ──────────

// Read a ty-fn node's signature: the result is the last non-effect-row
// child and the domain is everything before it — one tuple/unit/type child
// (the sig wrapper, unwrapped) or the flattened `fn(a, b)` list.
fn bool fn_arrow(Ctx* c, Node* tf, TyInfo* ps, int* np, TyInfo* ret)
{
    if (tf == null || tf.kind != Nk.N_TY_FN) { return false; }
    usz cc = tf.child_count;
    if (cc > 0 && tf.children[cc - 1] != null &&
        tf.children[cc - 1].kind == Nk.N_TY_EFFECT_ROW) { cc = cc - 1; }
    if (cc < 2) { return false; }
    *np = 0;
    usz ndom = cc - 1;
    if (ndom == 1)
    {
        Node* dom = tf.children[0];
        if (dom == null) { return false; }
        if (dom.kind == Nk.N_TY_UNIT) { }
        else if (dom.kind == Nk.N_TY_TUPLE)
        {
            for (usz i = 0; i < dom.child_count; i++)
            {
                if (dom.children[i] != null &&
                    dom.children[i].kind == Nk.N_TY_INFER && i + 1 == dom.child_count) { continue; }
                if (*np >= MAX_PARAMS) { return false; }
                if (ty_from_node(dom.children[i], c, &ps[*np]) != 0) { return false; }
                *np = *np + 1;
            }
        }
        else
        {
            if (ty_from_node(dom, c, &ps[0]) != 0) { return false; }
            *np = 1;
        }
    }
    else
    {
        for (usz i = 0; i < ndom; i++)
        {
            if (*np >= MAX_PARAMS) { return false; }
            if (ty_from_node(tf.children[i], c, &ps[*np]) != 0) { return false; }
            *np = *np + 1;
        }
    }
    if (ty_from_node(tf.children[cc - 1], c, ret) != 0) { return false; }
    return true;
}

// The signature a let-bound lambda was lowered with, read back from the
// lambda itself for a call site that has no arrow annotation: parameter
// annotations, then the same i64 defaulting, then the result (annotation,
// body inference, i64). False when a parameter is called (its function
// type would matter) or the lambda is multi-clause.
fn bool lambda_call_sig(Ctx* c, Node* lam, TyInfo* ps, int* np, TyInfo* ret)
{
    if (lam == null || lam.kind != Nk.N_EXPR_LAMBDA) { return false; }
    Node*[MAX_PARAMS] pats;
    Node*[MAX_PARAMS] tns;
    int npp = 0;
    Node* clause = null;
    Node* body = null;
    for (usz i = 0; i < lam.child_count; i++)
    {
        Node* ch = lam.children[i];
        if (ch == null) { continue; }
        if (ch.kind == Nk.N_DECL_PARAM)
        {
            if (npp >= MAX_PARAMS) { return false; }
            Node* pat = ch.child_count > 0 ? ch.children[0] : null;
            pats[npp] = pat;
            tns[npp] = ch.type_ann != null ? ch.type_ann : (pat != null ? pat.type_ann : null);
            npp = npp + 1;
        }
        else if (ch.kind == Nk.N_CLAUSE)
        {
            if (clause != null) { return false; }
            clause = ch;
        }
        else { body = ch; }
    }
    if (clause != null)
    {
        if (clause.child_count < 2) { return false; }
        if (clause.child_count >= 3 && clause.children[1].kind == Nk.N_GUARD) { return false; }
        Node* cp = clause.children[0];
        npp = 0;
        if (cp.kind == Nk.N_PAT_TUPLE)
        {
            for (usz i = 0; i < cp.child_count && npp < MAX_PARAMS; i++)
            {
                pats[npp] = cp.children[i];
                tns[npp] = cp.children[i] != null ? cp.children[i].type_ann : null;
                npp = npp + 1;
            }
        }
        else if (cp.kind == Nk.N_PAT_IDENT || cp.kind == Nk.N_PAT_WILDCARD)
        {
            pats[0] = cp;
            tns[0] = cp.kind == Nk.N_PAT_IDENT ? cp.type_ann : null;
            npp = 1;
        }
        else { return false; }
        body = clause.children[clause.child_count - 1];
    }
    if (body == null || npp > MAX_PARAMS) { return false; }
    *np = npp;
    for (int i = 0; i < npp; i++)
    {
        ps[i] = ty_unset();
        if (tns[i] != null && ty_from_node(tns[i], c, &ps[i]) == 0 && ps[i].set) { continue; }
        if (param_called(body, pats[i])) { return false; }
        ps[i] = ty_default();
    }
    *ret = ty_unset();
    if (lam.type_ann != null)
    {
        TyInfo t2 = ty_unset();
        if (ty_from_node(lam.type_ann, c, &t2) == 0) { *ret = t2; }
    }
    if (!ret.set) { *ret = infer_ty(c, body); }
    if (!ret.set) { *ret = ty_default(); }
    return true;
}

fn TyInfo infer_ty(Ctx* c, Node* e)
{
    if (e == null) { return ty_unset(); }
    switch (e.kind)
    {
        case Nk.N_EXPR_INT:
        {
            if (e.p.width != 0)
            {
                return ty_int_width((int)e.p.width, e.p.is_signed);
            }
            return ty_unset();
        }
        case Nk.N_EXPR_SIZEOF:
        case Nk.N_EXPR_ALIGNOF:
            // Layout queries are integers; the use site adapts (u64 ...).
            return ty_make((char*)"i64", 64, true);
        case Nk.N_EXPR_NULL:
            return ty_make((char*)"ptr", 1000, false);
        case Nk.N_EXPR_POISON:
            // Undefined until the context names its type.
            return ty_unset();
        case Nk.N_EXPR_FLOAT:
        {
            bool is32 = e.p.width == 32;
            return ty_make(is32 ? (char*)"f32" : (char*)"f64", is32 ? 32 : 64, true);
        }
        case Nk.N_EXPR_BOOL: return ty_i1();
        case Nk.N_EXPR_CHAR: return ty_make((char*)"i32", 32, false);
        case Nk.N_EXPR_STRING:
        case Nk.N_EXPR_INTERP:
        {
            AggInfo* sai = str_agg_of(c);
            if (sai == null) { return ty_unset(); }
            return ty_agg(c, sai);
        }
        case Nk.N_EXPR_LAMBDA:
        {
            AggInfo* fai = fn_agg_of(c, null);
            if (fai == null) { return ty_unset(); }
            return ty_agg(c, fai);
        }
        case Nk.N_EXPR_ARRAY:
        {
            bool rep = e.p.aux == 8;
            Node* first = null;
            long cnt = 0;
            if (rep)
            {
                if (e.child_count < 2) { return ty_unset(); }
                first = e.children[0];
                if (e.children[1] == null || e.children[1].kind != Nk.N_EXPR_INT) { return ty_unset(); }
                cnt = (long)e.children[1].p.ival;
            }
            else
            {
                if (e.child_count > 0) { first = e.children[0]; }
                cnt = (long)e.child_count;
            }
            TyInfo elem = ty_unset();
            if (first != null) { elem = infer_ty(c, first); }
            if (!elem.set || elem.width == 0) { elem = ty_make((char*)"i64", 64, true); }
            AggInfo* ai = agg_array_of(c, elem, cnt);
            if (ai == null) { return ty_unset(); }
            return ty_agg(c, ai);
        }
        case Nk.N_EXPR_INDEX:
        {
            if (e.child_count < 2) { return ty_unset(); }
            TyInfo bt = ty_unset();
            Node* b = e.children[0];
            Node* ann = b != null ? expr_type_ann(b) : null;
            if (ann != null) { ty_from_node(ann, c, &bt); }
            else if (b != null && b.kind == Nk.N_EXPR_IDENT)
            {
                char* src = c.names.text(b.name_id);
                Val* v = src != null ? lookup_var(c, src) : null;
                if (v != null) { bt = v.ty; }
            }
            else if (b != null && b.kind == Nk.N_EXPR_ARRAY) { bt = infer_ty(c, b); }
            else if (b != null && b.kind == Nk.N_EXPR_INDEX) { bt = infer_ty(c, b); }
            if (!bt.set || bt.agg == null) { return ty_unset(); }
            TyInfo et = ty_unset();
            if (bt.agg.arr) { et = bt.agg.f[0].ty; }
            else if (is_slice_ai(c, bt.agg) || is_str_ai(c, bt.agg)) { et = ty_ptr_elem_of(&bt); }
            else { return ty_unset(); }
            if (e.children[1] != null && e.children[1].kind == Nk.N_EXPR_RANGE)
            {
                AggInfo* sai = slice_agg_of(c);
                if (sai == null) { return ty_unset(); }
                TyInfo t = ty_ptr(c, et);
                t.agg = sai;
                return t;
            }
            return et;
        }
        case Nk.N_EXPR_UNIT: return ty_unit();
    case Nk.N_EXPR_RESUME:
        if (e.child_count > 0) { return infer_ty(c, e.children[0]); }
        return ty_unset();
    case Nk.N_EXPR_HANDLE:
        if (e.child_count > 0) { return infer_ty(c, e.children[0]); }
        return ty_unset();
    case Nk.N_EXPR_PERFORM:
    {
        Node* opn = perform_op_node(c, e);
        if (opn == null) { return ty_unset(); }
        TyInfo[MAX_PARAMS] aps;
        int anp = 0;
        TyInfo art = ty_unset();
        if (!eff_op_sig(c, opn, &aps[0], &anp, &art)) { return ty_unset(); }
        return art;
    }
        case Nk.N_EXPR_TUPLE:
        {
            if (e.type_ann != null)
            {
                TyInfo t = ty_unset();
                if (ty_from_node(e.type_ann, c, &t) == 0) { return t; }
            }
            // No annotation: infer the component types so a binding through
            // an `if`/`match` (whose primary type is inferred) still knows
            // the tuple's shape.  Components that do not infer stay unset
            // and the layout is rebuilt once they are lowered.
            if (e.child_count >= 1 && e.child_count <= 16 && c.agg_n < AGG_CAP)
            {
                TyInfo[16] cts;
                for (usz i = 0; i < e.child_count; i++)
                {
                    cts[i] = infer_ty(c, e.children[i]);
                    if (!cts[i].set) { return ty_unset(); }
                }
                AggInfo* ai = &c.agg_pool[c.agg_n];
                c.agg_n = c.agg_n + 1;
                ai.size = 0;
                ai.n = (int)e.child_count;
                ai.un = false;
                ai.tag_w = 0;
                ai.decl = null;
                long off = 0;
                for (int i = 0; i < (int)e.child_count; i++)
                {
                    ai.f[i].name_id = 0;
                    ai.f[i].off = off;
                    ai.f[i].ty = cts[i];
                    off = off + ty_size_of(&cts[i]);
                }
                ai.size = off;
                return ty_agg(c, ai);
            }
            return ty_unset();
        }
        case Nk.N_EXPR_STRUCT_LIT:
        {
            if (e.resolved != null &&
                (e.resolved.kind == Nk.N_DECL_STRUCT || e.resolved.kind == Nk.N_DECL_UNION))
            {
                TyInfo t = ty_unset();
                if (ty_from_node(e.resolved, c, &t) == 0) { return t; }
            }
            if (e.type_ann != null)
            {
                TyInfo t = ty_unset();
                if (ty_from_node(e.type_ann, c, &t) == 0) { return t; }
            }
            return ty_unset();
        }
        case Nk.N_EXPR_FIELD:
        {
            // The field's type comes from the base's layout; only an ident
            // base is inspected so inference never walks a nested tree.
            if (e.child_count >= 1 && e.children[0] != null &&
                e.children[0].kind == Nk.N_EXPR_IDENT)
            {
                TyInfo bt = infer_ty(c, e.children[0]);
                if (bt.set && bt.agg != null)
                {
                    for (int i = 0; i < bt.agg.n; i++)
                    {
                        if (e.name_id != 0 && bt.agg.f[i].name_id == e.name_id)
                        {
                            return bt.agg.f[i].ty;
                        }
                    }
                }
            }
            if (e.type_ann != null)
            {
                TyInfo t = ty_unset();
                if (ty_from_node(e.type_ann, c, &t) == 0) { return t; }
            }
            return ty_unset();
        }
        case Nk.N_EXPR_IDENT:
        {
            char* src = c.names.text(e.name_id);
            Val* v = src != null ? lookup_var(c, src) : null;
            if (v != null) { return v.ty; }
            return ty_unset();
        }
        case Nk.N_BLOCK:
        {
            if (e.child_count == 0) { return ty_unit(); }
            return infer_ty(c, e.children[e.child_count - 1]);
        }
        case Nk.N_EXPR_IF:
        {
            // An unannotated `if` value: try the branches in order until one
            // infers (the then-branch may bind fresh locals, the else-branch
            // may be the typed one).
            for (usz i = 1; i < e.child_count; i++)
            {
                TyInfo t = infer_ty(c, e.children[i]);
                if (t.set) { return t; }
            }
            return ty_unset();
        }
        case Nk.N_EXPR_MATCH:
        {
            if (e.child_count >= 2 && e.children[1].kind == Nk.N_MATCH_ARM)
            {
                Node* arm = e.children[1];
                if (arm.child_count >= 2) { return infer_ty(c, arm.children[arm.child_count - 1]); }
            }
            return ty_unset();
        }
        case Nk.N_EXPR_WHILE:
        case Nk.N_EXPR_FOR:
        case Nk.N_EXPR_LOOP:
            return ty_unit();
        case Nk.N_EXPR_CALL:
        {
            if (e.child_count >= 1 && e.children[0].kind == Nk.N_EXPR_IDENT)
            {
                char* nm = c.names.text(e.children[0].name_id);
                Node* cal = e.children[0];
                if (cal.resolved != null && cal.resolved.kind == Nk.N_DECL_FN)
                {
                    // The callee's binding names the declaration: two modules
                    // may each declare a function of this name.
                    return declared_res_of(c, cal.resolved);
                }
                else if (nm != null)
                {
                    for (int i = 0; i < c.fn_n; i++)
                    {
                        if (same(c.fns[i].name, nm)) { return c.fns[i].res; }
                    }
                }
            }
            return ty_unset();
        }
        case Nk.N_EXPR_BINARY:
        {
            if (e.child_count < 1) { return ty_unset(); }
            int bop = e.p.op;
            if (bop == (int)Tk.TOKEN_KW_AND) { bop = (int)Tk.TOKEN_AMPAMP; }
            else if (bop == (int)Tk.TOKEN_KW_OR) { bop = (int)Tk.TOKEN_PIPEPIPE; }
            if (is_comparison(bop) ||
                bop == (int)Tk.TOKEN_AMPAMP || bop == (int)Tk.TOKEN_PIPEPIPE)
            {
                return ty_i1();
            }
            // `a |> f` is `f(a)`: the pipe's type is the CALLEE's result —
            // taking the LHS instead made `(1,2) |> fn ...` infer as the
            // tuple's aggregate slot, and the def's body-wins rule then
            // adopted `ptr` as the return type (lambda-pipe bug,14b).
            if (bop == (int)Tk.TOKEN_PIPELINE && e.child_count >= 2)
            {
                Node* rn = e.children[1];
                if (rn != null && rn.kind == Nk.N_EXPR_LAMBDA)
                {
                    TyInfo[MAX_PARAMS] ps;
                    int np = 0;
                    TyInfo rt = ty_unset();
                    if (lambda_call_sig(c, rn, &ps[0], &np, &rt)) { return rt; }
                    return ty_unset();
                }
                if (rn != null && rn.kind == Nk.N_EXPR_IDENT)
                {
                    char* nm = c.names.text(rn.name_id);
                    if (nm != null)
                    {
                        for (int i = 0; i < c.fn_n; i++)
                        {
                            if (same(c.fns[i].name, nm)) { return c.fns[i].res; }
                        }
                        // A let-bound lambda's closure slot would need the
                        // source let's signature — fall through to unset
                        // rather than infer the closure pair itself.
                    }
                    return ty_unset();
                }
                return ty_unset();
            }
            TyInfo t = infer_ty(c, e.children[0]);
            if (!t.set && e.child_count >= 2) { t = infer_ty(c, e.children[1]); }
            return t;
        }
        case Nk.N_EXPR_UNARY:
        {
            if (e.child_count < 1) { return ty_unset(); }
            if ((Tk)e.p.op == Tk.TOKEN_BANG) { return ty_i1(); }
            return infer_ty(c, e.children[0]);
        }
        case Nk.N_EXPR_CAST:
        {
            TyInfo to = ty_unset();
            if (e.type_ann != null && ty_from_node(e.type_ann, c, &to) == 0) { return to; }
            return ty_unset();
        }
        case Nk.N_EXPR_ASSUME:
            if (e.p.aux == 1 && e.child_count > 0) { return infer_ty(c, e.children[0]); }
            return ty_i1();
        case Nk.N_EXPR_UNCHECKED:
        case Nk.N_EXPR_UNSAFE:
            if (e.child_count > 0) { return infer_ty(c, e.children[0]); }
            return ty_unset();
        default: return ty_unset();
    }
}

// ── expression lowering ─────────────────────────────────────────────────────

fn bool is_pure(Node* n)
{
    if (n == null) { return true; }
    switch (n.kind)
    {
        case Nk.N_EXPR_INT:
        case Nk.N_EXPR_FLOAT:
        case Nk.N_EXPR_BOOL:
        case Nk.N_EXPR_CHAR:
        case Nk.N_EXPR_UNIT:
        case Nk.N_EXPR_IDENT:
        case Nk.N_EXPR_UNARY:
        case Nk.N_EXPR_BINARY:
            return true;
        default:
            return false;
    }
}

// Emits an operation AIR's kernel lacks (div, rem, bitwise, variable
// shifts), lowering through the generated software helpers. `ot` is the
// unified operand type.
fn Val emit_ext_binop(Ctx* c, Tk op, Val l, Val r, char* preferred, TyInfo ot, Node* e)
{
    if (!ot.set) { ot = ty_default(); }
    // The generated helpers are integer-only: `%`, shifts and bitwise
    // operators on floats have no AIR 4 lowering.
    if (ot.air[0] == 'f')
    {
        // Pride is untyped: a shift/bitwise/remainder on a float has no
        // meaning, and the frontend already warned.  It is a runtime type
        // error, so the path traps exactly and the rest of the block stays
        // well formed in the unreachable continuation.
        open_trap(c, e);
        if (c.err != null) { return val_lit(0, ot, true); }
        return val_lit(0, ot, true);
    }
    char[96] hname;
    char[160] ls;
    char[160] rs;
    val_str(&l, &ls[0], 160);
    val_str(&r, &rs[0], 160);

    // Bitwise operators and shifts are kernel primitives (C3): & | ^
    // emit and/or/xor at every width incl. i1, << emits shl, and >> emits
    // sar on signed operands (arithmetic shift: floor division) or shr
    // on unsigned ones. Division and remainder still lower to helpers.
    if ((op == Tk.TOKEN_AMP || op == Tk.TOKEN_PIPE || op == Tk.TOKEN_XOR ||
         op == Tk.TOKEN_LSHIFT || op == Tk.TOKEN_RSHIFT) &&
        (ot.width == 1 || hlp_widx(ot) >= 0))
    {
        char* opn = (char*)"and";
        if (op == Tk.TOKEN_PIPE) { opn = (char*)"or"; }
        else if (op == Tk.TOKEN_XOR) { opn = (char*)"xor"; }
        else if (op == Tk.TOKEN_LSHIFT) { opn = (char*)"shl"; }
        else if (op == Tk.TOKEN_RSHIFT) { opn = ot.sg ? (char*)"sar" : (char*)"shr"; }
        char* nm = fresh(c, preferred);
        if (c.err != null) { return val_lit(0, ot, true); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, nm);
        emit_s(c, " = ");
        emit_s(c, opn);
        emit_s(c, "(");
        emit_s(c, &ls[0]);
        emit_s(c, ", ");
        emit_s(c, &rs[0]);
        emit_s(c, ");\n");
        return val_name(nm, ot);
    }


    int kind = -1;
    if (op == Tk.TOKEN_SLASH) { kind = ot.sg ? HLP_SDIV : HLP_UDIV; }
    else if (op == Tk.TOKEN_PERCENT) { kind = ot.sg ? HLP_SMOD : HLP_UMOD; }
    // & | ^ << >> never reach here: the native block above emits them.
    if (kind < 0 || hlp_widx(ot) < 0)
    {
        char[200] tm;
        snprintf(&tm[0], 200, "operator is not yet lowered to AIR 4: %s", pfront_lex::token_type_name(op));
        fail(c, e, &tm[0]);
        return val_lit(0, ty_default(), false);
    }
    hlp_use(c, kind, ot, &hname[0], 96);
    if (c.err != null) { return val_lit(0, ot, true); }
    char* nm = fresh(c, preferred);
    if (c.err != null) { return val_lit(0, ot, true); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, nm);
    emit_s(c, " = call @");
    emit_s(c, &hname[0]);
    emit_s(c, "(");
    emit_s(c, &ls[0]);
    emit_s(c, ", ");
    emit_s(c, &rs[0]);
    emit_s(c, ");\n");
    return val_name(nm, ot);
}

// The declared type node of an expression: a pattern-bound ident carries
// `*T` on the declaration it resolved to, other nodes annotate themselves.
fn Node* expr_type_ann(Node* e)
{
    if (e == null) { return null; }
    if (e.type_ann != null) { return e.type_ann; }
    if (e.kind == Nk.N_EXPR_IDENT && e.resolved != null) { return e.resolved.type_ann; }
    // A field access resolves to the field declaration; the field's annotation
    // is the access's type, so `p.field + n` and `p.field[i]` read it like an
    // annotated ident does.
    if (e.kind == Nk.N_EXPR_FIELD && e.resolved != null &&
        e.resolved.kind == Nk.N_DECL_FIELD) { return e.resolved.type_ann; }
    return null;
}

// The pointee type of a `*T` source annotation: what a `load` must name,
// since AIR's `ptr` carries none.
fn bool pointee_ty(Node* pty, Ctx* c, TyInfo* out)
{
    // The pointee of an expression: its own annotation, else what its binding
    // or producing call declares (`let d = p` and `let d = mk()` carry the
    // pointee of `p` and of `mk`'s result, so `d[0].len` reads the record).
    Node* src = pty;
    pty = expr_type_ann(pty);
    if (pty == null) { pty = arg_type_node(src, 0); }
    if (pty != null && pty.kind == Nk.N_TY_PTR && pty.child_count >= 1)
    {
        TyInfo elem = ty_unset();
        if (ty_from_node(pty.children[0], c, &elem) == 0 && elem.set) { *out = elem; return true; }
    }
    return false;
}

// `p + n` and the address inside `p[i]`: advance p by n elements. AIR's
// `addr` takes a byte offset, so the producer scales by the pointee here —
// the IR's `ptr` has no pointee to scale with.
fn Val lower_ptr_addr(Ctx* c, Node* pn, Node* in, char* preferred) @noinline
{
    TyInfo pty = ty_ptr(c, ty_unset());
    Val p = lower_val(c, pn, null, &pty);
    if (c.err != null) { return p; }
    TyInfo idef = ty_default();
    Val idx = lower_val(c, in, null, &idef);
    if (c.err != null) { return idx; }
    int scale = 1;
    TyInfo elem = ty_unset();
    if (!pointee_ty(pn, c, &elem)) { elem = ty_ptr_elem_of(&p.ty); }
    if (elem.set) { scale = (int)elem_bytes(&elem); }
    if (scale != 1)
    {
        char[160] is;
        val_str(&idx, &is[0], 160);
        char[96] sc;
        if (idx.ty.set) { snprintf(&sc[0], 96, "%d:%s", scale, &idx.ty.air[0]); }
        else { snprintf(&sc[0], 96, "%d:i64", scale); }
        char* mn = fresh(c, null);
        if (c.err != null) { return p; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, mn);
        emit_s(c, " = mul(");
        emit_s(c, &is[0]);
        emit_s(c, ", ");
        emit_s(c, &sc[0]);
        emit_s(c, ");\n");
        idx = val_name(mn, idx.ty.set ? idx.ty : ty_default());
    }
    char* qn = fresh(c, preferred);
    if (c.err != null) { return p; }
    char[160] ps;
    val_str(&p, &ps[0], 160);
    char[160] is2;
    val_str(&idx, &is2[0], 160);
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, qn);
    emit_s(c, " = addr(");
    emit_s(c, &ps[0]);
    emit_s(c, ", ");
    emit_s(c, &is2[0]);
    emit_s(c, ");\n");
    return val_name(qn, pty);
}

// The load half of `*p` and `p[i]`.
fn Val lower_ptr_load(Ctx* c, Val p, Node* pty_node, Node* e, char* preferred) @noinline
{
    TyInfo res = ty_unset();
    if (pty_node != null && !pointee_ty(pty_node, c, &res)) { res = ty_ptr_elem_of(&p.ty); }
    else if (pty_node == null) { res = ty_ptr_elem_of(&p.ty); }
    if (!res.set && e.type_ann != null)
    {
        TyInfo maybe = ty_unset();
        if (ty_from_node(e.type_ann, c, &maybe) == 0 && maybe.set &&
            !same(&maybe.air[0], "ptr")) { res = maybe; }
    }
    if (!res.set)
    {
        // The IR carries no pointee: with nothing narrower to go on, the
        // load is a byte (the bare `ptr` element type).
        res = ty_make((char*)"i8", 8, false);
    }
    if (res.agg != null)
    {
        // An aggregate lives in place: its value is the address of its slot,
        // so reading it names that address rather than loading a word.
        Val av = p;
        av.ty = ty_agg(c, res.agg);
        return av;
    }
    char* rname = fresh(c, preferred);
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    char[160] ps;
    val_str(&p, &ps[0], 160);
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, rname);
    emit_s(c, " = load(");
    emit_s(c, &ps[0]);
    emit_s(c, ") : ");
    emit_s(c, &res.air[0]);
    emit_s(c, ";\n");
    return val_name(rname, res);
}


// `&expr` — decision 2 v1: the AIR 4 kernel has no address-of op, only
// data-stack slots.  An address therefore has to name a slot that already
// exists: a local binding's aggregate value IS its slot pointer, and a
// scalar local is copied into a fresh one-word slot (the copy is the
// slot; the pointer never escapes the frame).  A non-local operand has no
// slot to take, so it is a located refusal rather than a new op.
// The address of element `base[idx]` for an array value (a slot pointer) or
// a pointer. Addresses are byte offsets from the base, scaled by the element's
// size, so the result points at the element in place. An aggregate element is
// returned in its slot-pointer form, the same as reading it.
fn Val place_addr_index(Ctx* c, Node* e, char* preferred) @noinline
{
    Node* base = e.children[0];
    Val bv = lower_val(c, base, null, null);
    if (c.err != null) { return bv; }
    TyInfo elem = ty_unset();
    long es = 1;
    bool array_base = bv.ty.set && bv.ty.agg != null && bv.ty.agg.arr;
    if (bv.ty.set && bv.ty.agg != null && bv.ty.agg.arr)
    {
        AggInfo* ai = bv.ty.agg;
        elem = ai.f[0].ty;
        if (ai.cnt > 0 && ai.size > 0) { es = ai.size / ai.cnt; }
        else if (elem.set) { es = elem_bytes(&elem); }
    }
    else if (bv.ty.set && same(&bv.ty.air[0], "ptr"))
    {
        elem = ty_ptr_elem_of(&bv.ty);
        if (!elem.set) { pointee_ty(base, c, &elem); }
        if (elem.set) { es = elem_bytes(&elem); }
    }
    else
    {
        fail(c, e, (char*)"address of an index needs an array or pointer base in AIR 4");
        return val_lit(0, ty_default(), false);
    }
    if (!elem.set) { fail(c, e, (char*)"address of an index needs a known element type in AIR 4"); return bv; }
    TyInfo idef = ty_make((char*)"i64", 64, true);
    Val idx = lower_val(c, e.children[1], null, &idef);
    if (c.err != null) { return idx; }
    if (!coerce(c, &idx, idef, e.children[1])) { return idx; }
    char[160] is;
    val_str(&idx, &is[0], 160);
    if (es != 1)
    {
        char* mn = fresh(c, null);
        if (c.err != null) { return bv; }
        char[96] sc;
        snprintf(&sc[0], 96, "%ld:i64", es);
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, mn);
        emit_s(c, " = mul(");
        emit_s(c, &is[0]);
        emit_s(c, ", ");
        emit_s(c, &sc[0]);
        emit_s(c, ");\n");
        snprintf(&is[0], 160, "%%%s", mn);
    }
    char[160] bs;
    val_str(&bv, &bs[0], 160);
    char* qn = fresh(c, preferred);
    if (c.err != null) { return bv; }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, qn);
    emit_s(c, " = addr(");
    emit_s(c, &bs[0]);
    emit_s(c, ", ");
    emit_s(c, &is[0]);
    emit_s(c, ");\n");
    if (elem.agg != null && array_base)
    {
        // An array of aggregates keeps each element as a slot pointer in its
        // cell (reads load the cell: agg_access). The address of the element
        // is that slot pointer, not the cell: `&arr[i]` must name the element.
        char* ev = fresh(c, null);
        if (c.err != null) { return bv; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, ev);
        emit_s(c, " = load(%");
        emit_s(c, qn);
        emit_s(c, ") : ptr;\n");
        return val_name(ev, ty_agg(c, elem.agg));
    }
    if (elem.agg != null) { return val_name(qn, ty_agg(c, elem.agg)); }
    return val_name(qn, ty_ptr(c, elem));
}

fn Val lower_ref(Ctx* c, Node* e, char* preferred) @noinline
{
    if (e.child_count < 1)
    {
        fail(c, e, (char*)"malformed ref");
        return val_lit(0, ty_default(), false);
    }
    Node* inner = e.children[0];
    if (inner.kind == Nk.N_EXPR_IDENT)
    {
        char* src = c.names.text(inner.name_id);
        Val* v = src != null ? lookup_var(c, src) : null;
        if (v == null)
        {
            // A module global's address is its runtime cell.
            Node* rg = inner.resolved;
            if (rg != null && (rg.kind == Nk.N_DECL_LET ||
                               rg.kind == Nk.N_DECL_CONST ||
                               rg.kind == Nk.N_DECL_STATIC))
            {
                TyInfo gty;
                char[160] rd;
                char[160] wr;
                char[160] ad;
                if (!global_accessors(c, rg, &gty, &rd[0], &wr[0], &ad[0], 160))
                {
                    return val_lit(0, ty_default(), false);
                }
                char* rname = fresh(c, preferred);
                if (c.err != null) { return val_lit(0, ty_default(), false); }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, rname);
                emit_s(c, " = call @");
                emit_s(c, &ad[0]);
                emit_s(c, "(\n    );\n");
                // The cell's type is the pointee: `*p = v` infers the store
                // type from `p = &g` when the annotation is absent.
                return val_name(rname, ty_ptr(c, gty));
            }
            // `&f` for a module function: its code address (a `ptr` the way
            // a function value is carried, decision 5).
            if (rg != null && rg.kind == Nk.N_DECL_FN)
            {
                FnEnt* cfe = fn_entry_for(c, rg);
                if (c.err != null) { return val_lit(0, ty_default(), false); }
                if (cfe == null) { return val_lit(0, ty_default(), false); }
                char* fpn = fresh(c, preferred);
                if (c.err != null) { return val_lit(0, ty_default(), false); }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, fpn);
                emit_s(c, " = fnptr(@");
                emit_s(c, cfe.name);
                emit_s(c, ") : ptr;\n");
                return val_name(fpn, ty_ptr(c, ty_unset()));
            }
            fail(c, e, (char*)"address-of needs a local binding in AIR 4");
            return val_lit(0, ty_default(), false);
        }
        // An aggregate binding already is its data-stack slot pointer.
        if (v.ty.set && v.ty.agg != null) { return *v; }
        Val bval = *v;
        if (!bval.ty.set) { bval.ty = ty_default(); }
        long fsz = ty_size_of(&bval.ty);
        if (fsz < 1) { fsz = 8; }
        Val slt = emit_stack_slot(c, fsz, preferred);
        if (c.err != null) { return slt; }
        char[160] ss;
        val_str(&slt, &ss[0], 160);
        char[160] vstxt;
        val_str(&bval, &vstxt[0], 160);
        char* sn = fresh(c, null);
        if (c.err != null) { return slt; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, sn);
        emit_s(c, " = store(");
        emit_s(c, &ss[0]);
        emit_s(c, ", ");
        emit_s(c, &vstxt[0]);
        emit_s(c, ");\n");
        slt.ty = ty_ptr(c, bval.ty);
        return slt;
    }
    // `&a[i]`: the element's own address, never a copy of it.
    if (inner.kind == Nk.N_EXPR_INDEX && inner.child_count >= 2)
    {
        return place_addr_index(c, inner, preferred);
    }
    // Any other operand: lower to a value; a slot pointer is the address,
    // a scalar is copied into one (same rule as a local).
    Val v = lower_val(c, inner, null, null);
    if (c.err != null) { return v; }
    if (v.ty.set && v.ty.air[0] == '%') { return v; }
    if (v.ty.set && (same(&v.ty.air[0], "ptr") || v.ty.agg != null)) { return v; }
    if (!v.ty.set) { v.ty = ty_default(); }
    long fsz = ty_size_of(&v.ty);
    if (fsz < 1) { fsz = 8; }
    Val slt = emit_stack_slot(c, fsz, preferred);
    if (c.err != null) { return slt; }
    char[160] ss;
    val_str(&slt, &ss[0], 160);
    char[160] vstxt;
    val_str(&v, &vstxt[0], 160);
    char* sn = fresh(c, null);
    if (c.err != null) { return slt; }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, sn);
    emit_s(c, " = store(");
    emit_s(c, &ss[0]);
    emit_s(c, ", ");
    emit_s(c, &vstxt[0]);
    emit_s(c, ");\n");
    slt.ty = ty_ptr(c, v.ty);
    return slt;
}

// `*p` loads through the pointer; the load names the pointee the source
// annotation carries, because the IR's `ptr` does not. Split out of
// lower_val so the deep-expression recursion keeps one small frame per level.
fn Val lower_deref(Ctx* c, Node* e, char* preferred) @noinline
{
    if (e.child_count < 1) { fail(c, e, (char*)"malformed deref"); return val_lit(0, ty_default(), false); }
    Node* pn = e.children[0];
    TyInfo want = ty_ptr(c, ty_unset());
    Val p = lower_val(c, pn, null, &want);
    if (c.err != null) { return p; }
    if (!p.ty.set || !same(&p.ty.air[0], "ptr"))
    {
        fail(c, e, (char*)"deref of a non-pointer");
        return val_lit(0, ty_default(), false);
    }
    Node* pty = expr_type_ann(pn);
    TyInfo res = ty_unset();
    if (pty == null || pty.kind != Nk.N_TY_PTR || !pointee_ty(pty, c, &res) || !res.set)
    {
        // A `ptr` annotation carries no pointee: the load is a word.
        TyInfo elem = ty_ptr_elem_of(&p.ty);
        if (elem.set && elem.width > 0) { res = elem; }
        else { res = ty_make((char*)"i8", 8, false); }
    }
    char[160] ps;
    val_str(&p, &ps[0], 160);
    char* rname = fresh(c, preferred);
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, rname);
    emit_s(c, " = load(");
    emit_s(c, &ps[0]);
    emit_s(c, ") : ");
    emit_s(c, &res.air[0]);
    emit_s(c, ";\n");
    return val_name(rname, res);
}

// `volatile *p` — an observable load (vload): the optimizer may not
// forward it from earlier state the way a plain load may be.
fn Val lower_volatile(Ctx* c, Node* e, char* preferred) @noinline
{
    if (e.child_count < 1) { fail(c, e, (char*)"malformed volatile"); return val_lit(0, ty_default(), false); }
    Node* inner = e.children[0];
    if (inner.kind != Nk.N_EXPR_DEREF || inner.child_count < 1)
    {
        fail(c, e, (char*)"volatile is only lowered through a pointer dereference");
        return val_lit(0, ty_default(), false);
    }
    Node* pn = inner.children[0];
    TyInfo want = ty_ptr(c, ty_unset());
    Val p = lower_val(c, pn, null, &want);
    if (c.err != null) { return p; }
    if (!p.ty.set || !same(&p.ty.air[0], "ptr"))
    {
        fail(c, e, (char*)"deref of a non-pointer");
        return val_lit(0, ty_default(), false);
    }
    Node* pty = expr_type_ann(pn);
    TyInfo res = ty_unset();
    if (pty == null || pty.kind != Nk.N_TY_PTR || !pointee_ty(pty, c, &res) || !res.set)
    {
        // A `ptr` annotation carries no pointee: the load is a word.
        TyInfo elem = ty_ptr_elem_of(&p.ty);
        if (elem.set && elem.width > 0) { res = elem; }
        else { res = ty_make((char*)"i8", 8, false); }
    }
    char[160] ps;
    val_str(&p, &ps[0], 160);
    char* rname = fresh(c, preferred);
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, rname);
    emit_s(c, " = vload(");
    emit_s(c, &ps[0]);
    emit_s(c, ") : ");
    emit_s(c, &res.air[0]);
    emit_s(c, ";\n");
    return val_name(rname, res);
}

// `p[i]` on a pointer is the load at the address `p + i`.
// Probe an expression for an array / slice / string type without
// lowering it (indices, literals, and typed names all resolve here).
fn bool agg_probe(Ctx* c, Node* n, TyInfo* out)
{
    if (n == null || c == null) { return false; }
    Node* ann = expr_type_ann(n);
    if (ann != null)
    {
        TyInfo t = ty_unset();
        if (ty_from_node(ann, c, &t) == 0 && t.set && t.agg != null) { *out = t; return true; }
    }
    if (n.kind == Nk.N_EXPR_IDENT)
    {
        char* src = c.names.text(n.name_id);
        Val* bv = src != null ? lookup_var(c, src) : null;
        if (bv != null && bv.ty.set && bv.ty.agg != null) { *out = bv.ty; return true; }
    }
    TyInfo t = infer_ty(c, n);
    if (t.set && t.agg != null) { *out = t; return true; }
    return false;
}

// Decision-8 element access: a range index builds a subslice; a single
// index reads (or stores) behind a bounds gate whose other path traps.
// `rhs` carries the stored value in store mode.
fn Val agg_access(Ctx* c, Val base, Node* idxn, Node* rhs, bool do_store, bool vol, char* preferred, Node* e)
{
    if (idxn == null) { fail(c, e, (char*)"index needs a target"); return val_lit(0, ty_default(), false); }
    AggInfo* ai = base.ty.set ? base.ty.agg : null;
    int kind = 0;
    if (ai != null && ai.arr) { kind = 1; }
    else if (is_slice_ai(c, ai)) { kind = 2; }
    else if (is_str_ai(c, ai)) { kind = 3; }
    if (kind == 0) { open_trap(c, e); return val_lit(0, ty_default(), false); }
    TyInfo elem = ty_unset();
    long es = 1;
    Val data = base;
    Val lenv = val_lit(0, ty_make((char*)"i64", 64, true), true);
    if (kind == 1)
    {
        elem = ai.f[0].ty;
        if (ai.cnt > 0 && ai.size > 0) { es = ai.size / ai.cnt; }
        else if (elem.set && elem.agg != null) { es = elem.agg.size; }
        else if (elem.set && elem.width > 0) { es = (long)(elem.width + 7) / 8; }
        lenv = val_lit((ulong)ai.cnt, ty_make((char*)"i64", 64, true), true);
    }
    else
    {
        elem = kind == 3 ? ty_make((char*)"i8", 8, false) : ty_ptr_elem_of(&base.ty);
        if (!elem.set || (elem.width == 0 && elem.agg == null)) { elem = kind == 3 ? ty_make((char*)"i8", 8, false) : ty_make((char*)"i8", 8, true); }
        if (elem.agg != null) { es = elem.agg.size; }
        else if (elem.width > 0) { es = (long)(elem.width + 7) / 8; }
        // {ptr, len} out of the slot.
        char* d0 = fresh(c, null);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        char[160] bs;
        val_str(&base, &bs[0], 160);
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, d0);
        emit_s(c, " = addr(");
        emit_s(c, &bs[0]);
        emit_s(c, ", 0:i64);\n");
        char* dv = fresh(c, null);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, dv);
        emit_s(c, " = load(%");
        emit_s(c, d0);
        emit_s(c, ") : ptr;\n");
        data = val_name(dv, ty_ptr(c, elem));
        char* l0 = fresh(c, null);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, l0);
        emit_s(c, " = addr(");
        emit_s(c, &bs[0]);
        emit_s(c, ", 8:i64);\n");
        char* lv = fresh(c, null);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, lv);
        emit_s(c, " = load(%");
        emit_s(c, l0);
        emit_s(c, ") : i64;\n");
        lenv = val_name(lv, ty_make((char*)"i64", 64, true));
    }
    // Range index -> subslice (lo..hi exclusive, ..= inclusive; an open
    // upper bound `lo..` runs to the length, and the parser's `..hi` /
    // `..` spellings carry a literal 0 lower bound already).
    if (idxn.kind == Nk.N_EXPR_RANGE && idxn.child_count >= 1)
    {
        TyInfo i64t = ty_make((char*)"i64", 64, true);
        Val lo = lower_val(c, idxn.children[0], null, &i64t);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        if (!coerce(c, &lo, i64t, idxn.children[0])) { return val_lit(0, ty_default(), false); }
        Val hi;
        if (idxn.child_count >= 2)
        {
            hi = lower_val(c, idxn.children[1], null, &i64t);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            if (!coerce(c, &hi, i64t, idxn.children[1])) { return val_lit(0, ty_default(), false); }
            if ((idxn.flags & pfront_core::NF_INCLUSIVE) != 0)
            {
                char[160] hs;
                val_str(&hi, &hs[0], 160);
                char* in = fresh(c, null);
                if (c.err != null) { return val_lit(0, ty_default(), false); }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, in);
                emit_s(c, " = add(");
                emit_s(c, &hs[0]);
                emit_s(c, ", 1:i64);\n");
                hi = val_name(in, i64t);
            }
        }
        else
        {
            // `lo..` — the open upper bound is the container's length.
            hi = lenv;
            if (!hi.ty.set) { hi.ty = i64t; }
        }
        AggInfo* sai = slice_agg_of(c);
        if (sai == null) { fail(c, e, (char*)"slice layout is not representable in AIR 4"); return val_lit(0, ty_default(), false); }
        Val sl = emit_stack_slot(c, 16, preferred);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        TyInfo sty = ty_ptr(c, elem);
        sty.agg = sai;
        sl.ty = sty;
        char[160] ss;
        val_str(&sl, &ss[0], 160);
        char[160] ds;
        val_str(&data, &ds[0], 160);
        char[160] los;
        val_str(&lo, &los[0], 160);
        char[160] his;
        val_str(&hi, &his[0], 160);
        char[160] offs;
        copy_str(&offs[0], 160, &los[0]);
        if (es != 1)
        {
            char* mn = fresh(c, null);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, mn);
            emit_s(c, " = mul(");
            emit_s(c, &los[0]);
            emit_s(c, ", ");
            {
                char[32] cb;
                snprintf(&cb[0], 32, "%d:i64", (int)es);
                emit_s(c, &cb[0]);
            }
            emit_s(c, ");\n");
            offs[0] = 0;
            append_str(&offs[0], 160, "%");
            append_str(&offs[0], 160, mn);
        }
        char* aon = fresh(c, null);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, aon);
        emit_s(c, " = addr(");
        emit_s(c, &ds[0]);
        emit_s(c, ", ");
        emit_s(c, &offs[0]);
        emit_s(c, ");\n");
        char* p0 = fresh(c, null);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, p0);
        emit_s(c, " = addr(");
        emit_s(c, &ss[0]);
        emit_s(c, ", 0:i64);\n");
        char* u0 = fresh(c, null);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, u0);
        emit_s(c, vol ? " = vstore(%" : " = store(%");
        emit_s(c, p0);
        emit_s(c, ", %");
        emit_s(c, aon);
        emit_s(c, ");\n");
        char* dn = fresh(c, null);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, dn);
        emit_s(c, " = sub(");
        emit_s(c, &his[0]);
        emit_s(c, ", ");
        emit_s(c, &los[0]);
        emit_s(c, ");\n");
        char* p1 = fresh(c, null);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, p1);
        emit_s(c, " = addr(");
        emit_s(c, &ss[0]);
        emit_s(c, ", 8:i64);\n");
        char* u1 = fresh(c, null);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, u1);
        emit_s(c, vol ? " = vstore(%" : " = store(%");
        emit_s(c, p1);
        emit_s(c, ", %");
        emit_s(c, dn);
        emit_s(c, ");\n");
        return sl;
    }
    // Single index.
    TyInfo i64t = ty_make((char*)"i64", 64, true);
    Val iv = lower_val(c, idxn, null, &i64t);
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    if (!coerce(c, &iv, i64t, idxn)) { return val_lit(0, ty_default(), false); }
    Val sc = iv;
    if (es != 1)
    {
        char[160] ivs;
        val_str(&iv, &ivs[0], 160);
        char* sn = fresh(c, null);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, sn);
        emit_s(c, " = mul(");
        emit_s(c, &ivs[0]);
        emit_s(c, ", ");
        {
            char[32] cb;
            snprintf(&cb[0], 32, "%d:i64", (int)es);
            emit_s(c, &cb[0]);
        }
        emit_s(c, ");\n");
        sc = val_name(sn, i64t);
    }
    // The bounds gate: a value join whose producer is `ok ? access : trap`.
    if (c.join_n >= MAX_JOINS) { fail(c, e, (char*)"too many joins in function"); return val_lit(0, ty_default(), false); }
    int jidx = c.join_n;
    c.join_n = c.join_n + 1;
    JoinEnt* j = &c.joins[jidx];
    j.prod = (Buf*)malloc(256);
    if (j.prod == null)
    {
        c.join_n = c.join_n - 1;
        fail(c, e, (char*)"out of memory");
        return val_lit(0, ty_default(), false);
    }
    buf_init(j.prod);
    j.has_primary = true;
    j.has_pri_src = false;
    j.nargs = 1;
    j.pri_ty = do_store ? i64t : elem;
    j.pri_src[0] = 0;
    char* lbl = fresh_prefixed(c, (char*)"air4_bd_", &c.label_n);
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    copy_str(&j.label[0], 96, lbl);
    char* pn = fresh(c, preferred);
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    j.arg_src[0] = null;
    j.arg_pri[0] = true;
    j.arg_ty[0] = j.pri_ty;
    j.arg_name[0] = pn;
    emit_indent(c);
    emit_s(c, "join ^");
    emit_s(c, &j.label[0]);
    emit_s(c, "(%");
    emit_s(c, pn);
    emit_s(c, ": ");
    emit_s(c, &j.pri_ty.air[0]);
    emit_s(c, ") {\n");
    c.depth = c.depth + 1;
    Buf* main_buf = c.cur;
    int main_depth = c.depth;
    bool was_term = c.terminated;
    c.cur = j.prod;
    c.depth = main_depth;
    c.terminated = false;
    region_push(c);
    {
        char[160] ivs;
        val_str(&iv, &ivs[0], 160);
        char[160] lvs;
        val_str(&lenv, &lvs[0], 160);
        char* okn = fresh(c, null);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, okn);
        emit_s(c, " = ult(");
        emit_s(c, &ivs[0]);
        emit_s(c, ", ");
        emit_s(c, &lvs[0]);
        emit_s(c, ");\n");
        emit_indent(c);
        emit_s(c, "if %");
        emit_s(c, okn);
        emit_s(c, " {\n");
        c.depth = c.depth + 1;
        // Isolate the then-branch: the access being gated (the store's RHS
        // or a nested index) can open ITS OWN join, and that join must
        // close inside this branch — before `} else {` — not at the
        // producer's outer region_pop (18_slice_views, P054).
        region_push(c);
        char* apn = fresh(c, null);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        char[160] dss;
        val_str(&data, &dss[0], 160);
        char[160] scs;
        val_str(&sc, &scs[0], 160);
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, apn);
        emit_s(c, " = addr(");
        emit_s(c, &dss[0]);
        emit_s(c, ", ");
        emit_s(c, &scs[0]);
        emit_s(c, ");\n");
        if (do_store)
        {
            Val sv = lower_val(c, rhs, null, elem.set ? &elem : null);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            if (!coerce(c, &sv, elem, rhs)) { return val_lit(0, ty_default(), false); }
            char* un = fresh(c, null);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            char[160] svs;
            val_str(&sv, &svs[0], 160);
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, un);
            emit_s(c, vol ? " = vstore(%" : " = store(%");
            emit_s(c, apn);
            emit_s(c, ", ");
            emit_s(c, &svs[0]);
            emit_s(c, ");\n");
            emit_indent(c);
            emit_s(c, "\xe2\x9f\xa8 0:i64 | ^");
            emit_s(c, &j.label[0]);
            emit_s(c, "\xe2\x9f\xa9\n");
        }
        else
        {
            char* rvn = fresh(c, null);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, rvn);
            emit_s(c, " = load(%");
            emit_s(c, apn);
            emit_s(c, ") : ");
            emit_s(c, &elem.air[0]);
            emit_s(c, ";\n");
            emit_indent(c);
            emit_s(c, "\xe2\x9f\xa8 %");
            emit_s(c, rvn);
            emit_s(c, " | ^");
            emit_s(c, &j.label[0]);
            emit_s(c, "\xe2\x9f\xa9\n");
        }
        region_pop(c);
        c.depth = c.depth - 1;
        emit_indent(c);
        emit_s(c, "} else {\n");
        c.depth = c.depth + 1;
        emit_indent(c);
        emit_s(c, "trap;\n");
        c.depth = c.depth - 1;
        emit_indent(c);
        emit_s(c, "}\n");
    }
    region_pop(c);
    c.cur = main_buf;
    c.depth = main_depth;
    c.terminated = was_term;
    if (do_store) { return val_lit(0, ty_default(), false); }
    return val_name(pn, elem);
}

fn Val lower_index(Ctx* c, Node* e, char* preferred) @noinline
{
    if (e.child_count < 2) { fail(c, e, (char*)"malformed index"); return val_lit(0, ty_default(), false); }
    Node* base = e.children[0];
    Node* bty = expr_type_ann(base);
    if (bty == null && base.kind == Nk.N_TY_PTR) { bty = base; }
    // Decision-8 paths: array, slice, and string bases (and chained
    // index bases) reach their data through the aggregate rule — a
    // scaled element access with a bounds gate, not a byte pointer.
    {
        TyInfo aggty = ty_unset();
        if (agg_probe(c, base, &aggty) && aggty.agg != null &&
            (aggty.agg.arr || is_slice_ai(c, aggty.agg) || is_str_ai(c, aggty.agg)))
        {
            Val ab = lower_val(c, base, preferred, null);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            if (ab.ty.set && ab.ty.agg == null && aggty.agg != null && same(&ab.ty.air[0], "ptr")) { ab.ty = aggty; }
            return agg_access(c, ab, e.children[1], null, false, false, preferred, e);
        }
    }
    bool is_ptr = bty != null && bty.kind == Nk.N_TY_PTR;
    if (!is_ptr && bty != null)
    {
        // A parameter annotation spelled as a name (`fn f : ptr -> i64`):
        // the type node is a name, not a `*T`; ask the type mapper whether
        // it is a pointer after all.
        TyInfo bt = ty_unset();
        if (ty_from_node(bty, c, &bt) == 0 && bt.set && same(&bt.air[0], "ptr")) { is_ptr = true; }
    }
    if (!is_ptr)
    {
        // No annotation on the base expression: its lowered value decides.
        // A pointer field (`r.buf` of `*RingBuf`) comes out of the field
        // load as a `ptr`.
        Val bv = lower_val(c, base, null, null);
        if (c.err != null) { return bv; }
        // An array value reached without an annotation (`q[0].used.ring`
        // through a pointer field) indexes through its layout, the same
        // way an annotated array base does; its layout is not a pointee.
        if (bv.ty.set && bv.ty.agg != null &&
            (bv.ty.agg.arr || is_slice_ai(c, bv.ty.agg) || is_str_ai(c, bv.ty.agg)))
        {
            return agg_access(c, bv, e.children[1], null, false, false, preferred, e);
        }
        if (bv.ty.set && same(&bv.ty.air[0], "ptr"))
        {
            TyInfo idef = ty_default();
            Val idx = lower_val(c, e.children[1], null, &idef);
            if (c.err != null) { return idx; }
            int scale = 1;
            TyInfo elem = ty_ptr_elem_of(&bv.ty);
            // A pointer carrying only its pointee LAYOUT (`let s = &T[i]`
            // with no recorded element type) indexes that aggregate: the
            // element is the layout itself, not a byte.
            if (!elem.set && bv.ty.agg != null) { elem = ty_agg(c, bv.ty.agg); }
            if (elem.set) { scale = (int)elem_bytes(&elem); }
            char[160] ps;
            val_str(&bv, &ps[0], 160);
            char[160] is;
            val_str(&idx, &is[0], 160);
            if (scale != 1)
            {
                char[96] sc;
                if (idx.ty.set) { snprintf(&sc[0], 96, "%d:%s", scale, &idx.ty.air[0]); }
                else { snprintf(&sc[0], 96, "%d:i64", scale); }
                char* mn = fresh(c, null);
                if (c.err != null) { return bv; }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, mn);
                emit_s(c, " = mul(");
                emit_s(c, &is[0]);
                emit_s(c, ", ");
                emit_s(c, &sc[0]);
                emit_s(c, ");\n");
                idx = val_name(mn, idx.ty.set ? idx.ty : ty_default());
                val_str(&idx, &is[0], 160);
            }
            char* qn = fresh(c, null);
            if (c.err != null) { return bv; }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, qn);
            emit_s(c, " = addr(");
            emit_s(c, &ps[0]);
            emit_s(c, ", ");
            emit_s(c, &is[0]);
            emit_s(c, ");\n");
            Val ap = val_name(qn, ty_ptr(c, elem.set ? elem : ty_make((char*)"i8", 8, false)));
            return lower_ptr_load(c, ap, null, e, preferred);
        }
        // Pride is untyped: indexing a non-pointer is a runtime type error
        // (the frontend warned).  Open the trap-join and hand the caller a
        // type-correct zero in the unreachable continuation.
        open_trap(c, e);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        return val_lit(0, ty_default(), false);
    }
    Val a = lower_ptr_addr(c, base, e.children[1], null);
    if (c.err != null) { return a; }
    return lower_ptr_load(c, a, base, e, preferred);
}

// True when any operand of a same-operator left spine is a pointer, in
// which case lower_binary's pointer-arithmetic head path must keep handling
// each level (the chain fold would skip it).  Only annotations and idents
// are inspected: inferring through nested operand trees is what blew the
// stack on deep expressions.
fn bool spine_has_ptr(Ctx* c, Node* e, int op)
{
    Node* cur = e;
    while (cur.kind == Nk.N_EXPR_BINARY && norm_binop(cur.p.op) == op)
    {
        Node*[2] xs2;
        xs2[0] = cur.children[0];
        xs2[1] = cur.children[1];
        for (int i = 0; i < 2; i++)
        {
            Node* t = expr_type_ann(xs2[i]);
            if (t != null && t.kind == Nk.N_TY_PTR) { return true; }
            if (xs2[i].kind == Nk.N_EXPR_IDENT)
            {
                TyInfo li = infer_ty(c, xs2[i]);
                if (li.set && same(&li.air[0], "ptr")) { return true; }
            }
        }
        cur = cur.children[0];
    }
    return false;
}

// The `and`/`or` keywords share their token with the bitwise operators
// after normalization; chain folding must compare operators the same way
// the entry of lower_binary does.
fn int norm_binop(int op)
{
    if (op == (int)Tk.TOKEN_KW_AND) { return (int)Tk.TOKEN_AMPAMP; }
    if (op == (int)Tk.TOKEN_KW_OR) { return (int)Tk.TOKEN_PIPEPIPE; }
    return op;
}

// Applies a binary operator to two already-lowered operands.  The nested
// path and the chain-folding path both land here, so a long chain emits
// exactly the bindings the nested tree would have produced.
fn Val apply_binary(Ctx* c, int op, Val l, Val r, char* preferred, Node* e)
{
    if (is_comparison(op))
    {
        return emit_cmp(c, op, l, r, preferred, e);
    }
    TyInfo ot;
    if (!unify_vals(c, &l, &r, &ot, e)) { return l; }
    bool ok;
    char* aop = air_arith_op(op, &ok);
    if (!ok)
    {
        // Float division is a kernel operation; the software helpers that
        // back `%`, shifts and the bitwise operators are integer-only.
        if (op == (int)Tk.TOKEN_SLASH && ot.set && ot.air[0] == 'f')
        {
            char* nm = fresh(c, preferred);
            if (c.err != null) { return l; }
            char[160] ls;
            char[160] rs;
            val_str(&l, &ls[0], 160);
            val_str(&r, &rs[0], 160);
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, nm);
            emit_s(c, " = fdiv(");
            emit_s(c, &ls[0]);
            emit_s(c, ", ");
            emit_s(c, &rs[0]);
            emit_s(c, ");\n");
            return val_name(nm, ot);
        }
        return emit_ext_binop(c, (Tk)op, l, r, preferred, ot, e);
    }
    char* nm = fresh(c, preferred);
    if (c.err != null) { return l; }
    char[160] ls;
    char[160] rs;
    val_str(&l, &ls[0], 160);
    val_str(&r, &rs[0], 160);
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, nm);
    emit_s(c, " = ");
    emit_s(c, aop);
    emit_s(c, "(");
    emit_s(c, &ls[0]);
    emit_s(c, ", ");
    emit_s(c, &rs[0]);
    emit_s(c, ");\n");
    return val_name(nm, ot);
}

// `a @ b` — tensor contraction over compile-time shapes. The parser
// desugars `Tensor<T; d...>` into nested fixed arrays, so each operand
// carries its shape in the AggInfo and the three shapes the language
// checks lower here: vector·vector (scalar), matrix·vector, and
// matrix·matrix. The contraction is unrolled straight-line (shapes are
// constants); anything with other ranks, non-scalar elements, mismatched
// inner dimensions, or too many products refuses honestly.
fn Val lower_tensor_at(Ctx* c, Node* e, char* preferred, TyInfo* exp)
{
    Node* ln = e.children[0];
    Node* rn = e.children[1];
    Val lv = lower_val(c, ln, null, null);
    if (c.err != null) { return lv; }
    Val rv = lower_val(c, rn, null, null);
    if (c.err != null) { return rv; }
    if (!lv.ty.set || lv.ty.agg == null || !rv.ty.set || rv.ty.agg == null)
    {
        fail(c, e, (char*)"tensor @ expects array-shaped operands");
        return val_lit(0, ty_default(), false);
    }
    AggInfo* la = lv.ty.agg;
    AggInfo* ra = rv.ty.agg;
    if (!la.arr || !ra.arr)
    {
        fail(c, e, (char*)"tensor @ expects array-shaped operands");
        return val_lit(0, ty_default(), false);
    }
    // Leaf element of an array layout: f[0] is the element (scalar, or a
    // nested array layout for rank >= 2).
    TyInfo elem = la.f[0].ty;
    while (elem.set && elem.agg != null && elem.agg.arr)
    {
        elem = elem.agg.f[0].ty;
    }
    if (!elem.set || elem.agg != null || elem.width <= 0 || (elem.width & 7) != 0)
    {
        fail(c, e, (char*)"tensor @ element type is not representable in AIR 4");
        return val_lit(0, ty_default(), false);
    }
    int esz = (elem.width + 7) / 8;
    // Ranks (a must be rank 1 or 2; b must be rank 1 or 2).
    bool a2 = la.f[0].ty.set && la.f[0].ty.agg != null && la.f[0].ty.agg.arr;
    bool b2 = ra.f[0].ty.set && ra.f[0].ty.agg != null && ra.f[0].ty.agg.arr;
    long rows = a2 ? la.cnt : 0;
    long inner = a2 ? la.f[0].ty.agg.cnt : la.cnt;
    // b rank 2: rows = outer count, cols = inner count; b rank 1: length.
    long rinner = ra.cnt;
    long cols = b2 ? ra.f[0].ty.agg.cnt : 0;
    if (inner <= 0 || rinner != inner)
    {
        fail(c, e, (char*)"tensor @ shape mismatch");
        return val_lit(0, ty_default(), false);
    }
    long ops;
    bool dot = !a2 && !b2;
    bool matvec = a2 && !b2;
    bool matmul = a2 && b2;
    if (dot) { ops = inner; }
    else if (matvec) { ops = rows * inner; }
    else if (matmul) { ops = rows * inner * cols; }
    else
    {
        fail(c, e, (char*)"tensor @ shape is not representable in AIR 4");
        return val_lit(0, ty_default(), false);
    }
    if (ops <= 0 || ops > 4096)
    {
        fail(c, e, (char*)"tensor @ is too large to unroll in AIR 4");
        return val_lit(0, ty_default(), false);
    }

    char[160] ls;
    char[160] rs;
    val_str(&lv, &ls[0], 160);
    val_str(&rv, &rs[0], 160);

    // Result layout: scalar (dot), vector (matvec), matrix (matmul).
    TyInfo rty;
    if (dot)
    {
        rty = elem;
    }
    else if (matvec)
    {
        AggInfo* ra1 = agg_array_of(c, elem, rows);
        if (ra1 == null) { fail(c, e, (char*)"tensor @ result layout failed"); return val_lit(0, ty_default(), false); }
        rty = ty_agg(c, ra1);
    }
    else
    {
        AggInfo* rin = agg_array_of(c, elem, cols);
        AggInfo* rout = rin != null ? agg_array_of(c, ty_agg(c, rin), rows) : null;
        if (rout == null) { fail(c, e, (char*)"tensor @ result layout failed"); return val_lit(0, ty_default(), false); }
        rty = ty_agg(c, rout);
    }

    char* slot = null;
    if (!dot)
    {
        slot = fresh(c, preferred);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        char[48] sb;
        snprintf(&sb[0], 48, "%d:i64", (int)(rty.agg.size));
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, slot);
        emit_s(c, " = stack(");
        emit_s(c, &sb[0]);
        emit_s(c, ") : ptr;\n");
    }

    // One address helper per load: `let %t = addr(%base, off:i64);`.
    // Returns null (and sets c.err) only on a fresh() failure.
    // Unrolled contraction: for each output element, one accumulator
    // fed by inner products.
    for (long oi = 0; oi < (dot ? 1 : rows); oi++)
    {
        long ocount = dot ? 1 : (matvec ? 1 : cols);
        for (long oj = 0; oj < ocount; oj++)
        {
            char* acc = null;
            for (long k = 0; k < inner; k++)
            {
                long aoff;
                long boff;
                if (dot)
                {
                    aoff = k * esz;
                    boff = k * esz;
                }
                else if (matvec)
                {
                    aoff = (oi * inner + k) * esz;
                    boff = k * esz;
                }
                else
                {
                    aoff = (oi * inner + k) * esz;
                    boff = (k * cols + oj) * esz;
                }
                char[32] o1;
                char[32] o2;
                snprintf(&o1[0], 32, "%d:i64", (int)aoff);
                snprintf(&o2[0], 32, "%d:i64", (int)boff);
                char* ap = fresh(c, null);
                if (c.err != null) { return val_lit(0, ty_default(), false); }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, ap);
                emit_s(c, " = addr(");
                emit_s(c, &ls[0]);
                emit_s(c, ", ");
                emit_s(c, &o1[0]);
                emit_s(c, ");\n");
                char* bp = fresh(c, null);
                if (c.err != null) { return val_lit(0, ty_default(), false); }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, bp);
                emit_s(c, " = addr(");
                emit_s(c, &rs[0]);
                emit_s(c, ", ");
                emit_s(c, &o2[0]);
                emit_s(c, ");\n");
                char* av = fresh(c, null);
                if (c.err != null) { return val_lit(0, ty_default(), false); }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, av);
                emit_s(c, " = load(%");
                emit_s(c, ap);
                emit_s(c, ") : ");
                emit_s(c, &elem.air[0]);
                emit_s(c, ";\n");
                char* bv = fresh(c, null);
                if (c.err != null) { return val_lit(0, ty_default(), false); }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, bv);
                emit_s(c, " = load(%");
                emit_s(c, bp);
                emit_s(c, ") : ");
                emit_s(c, &elem.air[0]);
                emit_s(c, ";\n");
                char* pr = fresh(c, null);
                if (c.err != null) { return val_lit(0, ty_default(), false); }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, pr);
                emit_s(c, " = mul(%");
                emit_s(c, av);
                emit_s(c, ", %");
                emit_s(c, bv);
                emit_s(c, ");\n");
                if (acc == null)
                {
                    acc = pr;
                }
                else
                {
                    char* sum = fresh(c, null);
                    if (c.err != null) { return val_lit(0, ty_default(), false); }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, sum);
                    emit_s(c, " = add(%");
                    emit_s(c, acc);
                    emit_s(c, ", %");
                    emit_s(c, pr);
                    emit_s(c, ");\n");
                    acc = sum;
                }
            }
            if (dot)
            {
                return val_name(acc, elem);
            }
            long ooff = matvec ? oi * esz : (oi * cols + oj) * esz;
            char[32] oo;
            snprintf(&oo[0], 32, "%d:i64", (int)ooff);
            char* op_ = fresh(c, null);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, op_);
            emit_s(c, " = addr(%");
            emit_s(c, slot);
            emit_s(c, ", ");
            emit_s(c, &oo[0]);
            emit_s(c, ");\n");
            char* st = fresh(c, null);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, st);
            emit_s(c, " = store(%");
            emit_s(c, op_);
            emit_s(c, ", %");
            emit_s(c, acc);
            emit_s(c, ");\n");
        }
    }
    Val out = val_name(slot, rty);
    if (exp != null && exp.set) { out = fit_to(c, out, *exp, preferred, e); }
    return out;
}

fn Val lower_binary(Ctx* c, Node* e, char* preferred, TyInfo* exp) @noinline
{
    if (e.child_count != 2) { fail(c, e, (char*)"binary operator arity"); return val_lit(0, ty_default(), false); }
    int op = e.p.op;
    if (op == (int)Tk.TOKEN_AT) { return lower_tensor_at(c, e, preferred, exp); }
    if (op == (int)Tk.TOKEN_KW_AND) { op = (int)Tk.TOKEN_AMPAMP; }
    else if (op == (int)Tk.TOKEN_KW_OR) { op = (int)Tk.TOKEN_PIPEPIPE; }
    Node* ln = e.children[0];
    Node* rn = e.children[1];

    // Left-nested chains — `n + n + ...`, `n |> f |> f |>` — recurse through
    // this function once per element and overflow the stack on the long
    // inputs the corpus contains.  Fold the spine as a loop: each step
    // applies the operator to the accumulated left value, building the same
    // tree bottom-up the recursion would have, so the emitted bindings are
    // unchanged.  Membership, short-circuit and pointer addition keep their
    // head paths and stay on the recursive route.
    if (ln.kind == Nk.N_EXPR_BINARY && norm_binop(ln.p.op) == op
        && op != (int)Tk.TOKEN_ELEMENT && op != (int)Tk.TOKEN_AMPAMP
        && op != (int)Tk.TOKEN_PIPEPIPE
        && (op != (int)Tk.TOKEN_PLUS || !spine_has_ptr(c, e, op)))
    {
        int chain = 0;
        Node* cur = e;
        while (cur.kind == Nk.N_EXPR_BINARY && norm_binop(cur.p.op) == op)
        {
            chain = chain + 1;
            cur = cur.children[0];
        }
        if (chain >= 2)
        {
            Node** levels = null;
            levels = (Node**)calloc((usz)chain, @sizeof(levels[0]));
            if (levels == null) { fail(c, e, (char*)"out of memory"); return val_lit(0, ty_default(), false); }
            cur = e;
            for (int i = 0; i < chain; i++)
            {
                levels[i] = cur;
                cur = cur.children[0];
            }
            // `cur` is the base operand; levels[chain-1] is the innermost
            // level, so the left fold runs from there outwards.
            Val acc = lower_val(c, cur, null, exp);
            if (c.err != null) { free(levels); return acc; }
            if (op == (int)Tk.TOKEN_PIPELINE)
            {
                for (int k = chain - 1; k >= 0; k--)
                {
                    // `a |> f` is `f(a)`: the value flows in as an ident, so
                    // materialise a literal accumulator into a binding first.
                    if (acc.lit)
                    {
                        char* bn = fresh(c, null);
                        if (c.err != null) { free(levels); return acc; }
                        char[160] bs;
                        val_str(&acc, &bs[0], 160);
                        emit_indent(c);
                        emit_s(c, "let %");
                        emit_s(c, bn);
                        emit_s(c, " = ");
                        emit_s(c, &bs[0]);
                        emit_s(c, ";\n");
                        acc = val_name(bn, acc.ty);
                    }
                    Node* fnn = levels[k].children[1];
                    Node** xs = null;
                    Node* cn = null;
                    Node* an = null;
                    xs = (Node**)calloc(2, @sizeof(xs[0]));
                    cn = (Node*)calloc(1, @sizeof(cn[0]));
                    an = (Node*)calloc(1, @sizeof(an[0]));
                    if (xs == null || cn == null || an == null)
                    {
                        free(xs); free(cn); free(an); free(levels);
                        fail(c, e, (char*)"out of memory");
                        return val_lit(0, ty_default(), false);
                    }
                    usz nl = 0;
                    while (acc.name[nl] != 0) { nl = nl + 1; }
                    // Guarantee the accumulator resolves: params are keyed by
                    // their source spelling and temporaries may not be bound
                    // at all, so register the value under its own name before
                    // the synthetic ident looks it up.
                    bool have = false;
                    for (int vi = c.var_n - 1; vi >= 0; vi--)
                    {
                        if (c.vars[vi].alive && same(c.vars[vi].src, &acc.name[0])) { have = true; break; }
                    }
                    if (!have)
                    {
                        reg_var(c, &acc.name[0], acc);
                        if (c.err != null) { free(levels); return acc; }
                    }
                    an.kind = Nk.N_EXPR_IDENT;
                    an.name_id = (int)c.names.intern(&acc.name[0], nl);
                    an.line = levels[k].line;
                    an.col = levels[k].col;
                    xs[0] = fnn;
                    xs[1] = an;
                    cn.kind = Nk.N_EXPR_CALL;
                    cn.child_count = 2;
                    cn.children = xs;
                    cn.line = levels[k].line;
                    cn.col = levels[k].col;
                    acc = lower_call(c, cn, k == 0 ? preferred : null, exp);
                    free(xs); free(cn); free(an);
                    if (c.err != null) { free(levels); return acc; }
                }
                free(levels);
                return acc;
            }
            for (int k = chain - 1; k >= 0; k--)
            {
                Val rv = lower_val(c, levels[k].children[1], null, acc.ty.set ? &acc.ty : exp);
                if (c.err != null) { free(levels); return rv; }
                acc = apply_binary(c, op, acc, rv, k == 0 ? preferred : null, levels[k]);
                if (c.err != null) { free(levels); return acc; }
            }
            free(levels);
            return acc;
        }
    }

    // `x ∈ set` — membership. A range right side `[lo, hi]` is the
    // inclusive test `lo <= x && x <= hi`; any other right side is the
    // singleton membership `x == set` (there are no first-class set
    // values, and `∈` sits at compare precedence).
    if (op == (int)Tk.TOKEN_ELEMENT)
    {
        Val vx = lower_val(c, ln, null, null);
        if (c.err != null) { return vx; }
        if (rn.kind == Nk.N_EXPR_RANGE && rn.child_count >= 2)
        {
            Val lov = lower_val(c, rn.children[0], null, null);
            if (c.err != null) { return lov; }
            Val hiv = lower_val(c, rn.children[1], null, null);
            if (c.err != null) { return hiv; }
            Val ge = emit_cmp(c, (int)Tk.TOKEN_GTEQ, vx, lov, null, e);
            if (c.err != null) { return ge; }
            Val le = emit_cmp(c, (int)Tk.TOKEN_LTEQ, vx, hiv, null, e);
            if (c.err != null) { return le; }
            char[160] gs;
            val_str(&ge, &gs[0], 160);
            char[160] ls2;
            val_str(&le, &ls2[0], 160);
            char* mn = fresh(c, preferred);
            if (c.err != null) { return ge; }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, mn);
            emit_s(c, " = mul(");
            emit_s(c, &gs[0]);
            emit_s(c, ", ");
            emit_s(c, &ls2[0]);
            emit_s(c, ");\n");
            return val_name(mn, ty_i1());
        }
        Val sv = lower_val(c, rn, null, null);
        if (c.err != null) { return sv; }
        return emit_cmp(c, (int)Tk.TOKEN_EQEQ, vx, sv, preferred, e);
    }

    // Pointer arithmetic: `p + n` advances by n elements and `n + p` is the
    // same address. Scaling to bytes happens inside lower_ptr_addr.
    Node* lty = expr_type_ann(ln);
    Node* rty = expr_type_ann(rn);
    bool lptr = lty != null && lty.kind == Nk.N_TY_PTR;
    bool rptr = rty != null && rty.kind == Nk.N_TY_PTR;
    // An unannotated `let q = p` carries its pointer type in the binding the
    // emitter registered — an O(1) lookup, and only for idents: inferring
    // through a nested operand tree would re-walk it at every level.
    if (!lptr && ln.kind == Nk.N_EXPR_IDENT)
    {
        TyInfo li = infer_ty(c, ln);
        // An aggregate value also carries air "ptr" (decision 4) — only a
        // real pointer participates in address arithmetic.
        lptr = li.set && same(&li.air[0], "ptr") && li.agg == null;
    }
    if (!rptr && rn.kind == Nk.N_EXPR_IDENT)
    {
        TyInfo ri = infer_ty(c, rn);
        rptr = ri.set && same(&ri.air[0], "ptr") && ri.agg == null;
    }
    if (op == (int)Tk.TOKEN_PLUS && (lptr || rptr))
    {
        return lower_ptr_addr(c, lptr ? ln : rn, lptr ? rn : ln, preferred);
    }

    // Short-circuit logical operators.
    if (op == (int)Tk.TOKEN_AMPAMP || op == (int)Tk.TOKEN_PIPEPIPE)
    {
        if (!is_pure(rn))
        {
            // Impure right operand: `l && r` is `if l then r else false`
            // and `l || r` is `if l then true else r`. The join machinery
            // delivers the value and `r` only runs when the outcome still
            // needs it, so a call or assignment on the right stays
            // short-circuit.
            Node** xs = null;
            Node* inn = null;
            Node* fb = null;
            xs = (Node**)calloc(3, @sizeof(xs[0]));
            inn = (Node*)calloc(1, @sizeof(inn[0]));
            fb = (Node*)calloc(1, @sizeof(fb[0]));
            if (xs == null || inn == null || fb == null)
            {
                free(xs); free(inn); free(fb);
                fail(c, e, (char*)"out of memory");
                return val_lit(0, ty_default(), false);
            }
            inn.kind = Nk.N_EXPR_IF;
            inn.children = xs;
            inn.child_count = 3;
            inn.line = e.line;
            inn.col = e.col;
            fb.kind = Nk.N_EXPR_BOOL;
            fb.line = e.line;
            fb.col = e.col;
            if (op == (int)Tk.TOKEN_AMPAMP)
            {
                xs[0] = ln; xs[1] = rn; xs[2] = fb;
                fb.p.ival = 0;
            }
            else
            {
                xs[0] = ln; xs[1] = fb; xs[2] = rn;
                fb.p.ival = 1;
            }
            return lower_val(c, inn, preferred, exp);
        }
        Val l = lower_val(c, ln, null, null);
        if (c.err != null) { return l; }
        if (l.ty.set && !same(&l.ty.air[0], "i1")) { l = emit_ne0(c, l, null); }
        else if (!l.ty.set) { l.ty = ty_i1(); }
        if (c.err != null) { return l; }
        if (is_pure(rn))
        {
            Val r = lower_val(c, rn, null, null);
            if (c.err != null) { return r; }
            if (r.ty.set && !same(&r.ty.air[0], "i1")) { r = emit_ne0(c, r, null); }
            else if (!r.ty.set) { r.ty = ty_i1(); }
            if (c.err != null) { return r; }
            char[160] ls;
            char[160] rs;
            val_str(&l, &ls[0], 160);
            val_str(&r, &rs[0], 160);
            if (op == (int)Tk.TOKEN_AMPAMP)
            {
                char* nm = fresh(c, preferred);
                if (c.err != null) { return l; }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, nm);
                emit_s(c, " = mul(");
                emit_s(c, &ls[0]);
                emit_s(c, ", ");
                emit_s(c, &rs[0]);
                emit_s(c, ");\n");
                return val_name(nm, ty_i1());
            }
            Val nl = emit_not_i1(c, l, null);
            Val nr = emit_not_i1(c, r, null);
            if (c.err != null) { return l; }
            char[160] nls;
            char[160] nrs;
            val_str(&nl, &nls[0], 160);
            val_str(&nr, &nrs[0], 160);
            char* mn = fresh(c, null);
            if (c.err != null) { return l; }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, mn);
            emit_s(c, " = mul(");
            emit_s(c, &nls[0]);
            emit_s(c, ", ");
            emit_s(c, &nrs[0]);
            emit_s(c, ");\n");
            return emit_not_i1(c, val_name(mn, ty_i1()), preferred);
        }
        // Impure right operand: the RHS must run conditionally. The join
        // producer is the whole `l && r` expression: branch on l, evaluate r
        // on the fall-through path.
        fail(c, e, (char*)"short-circuit with a call or assignment on the right is not yet lowered to AIR 4");
        return l;
    }

    // `a |> f` is `f(a)`.
    if (op == (int)Tk.TOKEN_PIPELINE)
    {
        Node* cn = null;
        Node** xs = null;
        cn = (Node*)calloc(1, @sizeof(cn[0]));
        xs = (Node**)calloc(2, @sizeof(xs[0]));
        if (cn == null || xs == null) { free(cn); free(xs); fail(c, e, (char*)"out of memory"); return val_lit(0, ty_default(), false); }
        xs[0] = rn;
        xs[1] = ln;
        cn.kind = Nk.N_EXPR_CALL;
        cn.child_count = 2;
        cn.children = xs;
        cn.line = e.line;
        cn.col = e.col;
        Val pv = lower_call(c, cn, preferred, exp);
        free(xs);
        free(cn);
        return pv;
    }

    Val l = lower_val(c, ln, null, exp);
    if (c.err != null) { return l; }
    Val r = lower_val(c, rn, null, l.ty.set ? &l.ty : exp);
    if (c.err != null) { return r; }
    return apply_binary(c, op, l, r, preferred, e);
}

fn Val lower_unary(Ctx* c, Node* e, char* preferred, TyInfo* exp) @noinline
{
    if (e.child_count != 1) { fail(c, e, (char*)"unary operator arity"); return val_lit(0, ty_default(), false); }
    Tk op = (Tk)e.p.op;
    if (op == Tk.TOKEN_PLUS) { return lower_val(c, e.children[0], preferred, exp); }
    // `!` yields bool whatever its context: the outer expectation (a cast
    // target, say) describes the result, not the operand, and widening the
    // operand first changed what `!` sees (`(!b) as u64` negated a u64).
    bool logical_not = op == Tk.TOKEN_BANG || op == Tk.TOKEN_NEGATION || op == Tk.TOKEN_KW_NOT;
    Val v = lower_val(c, e.children[0], null, logical_not ? null : exp);
    if (c.err != null) { return v; }
    if (op == Tk.TOKEN_MINUS)
    {
        if (!v.ty.set) { v.ty = ty_default(); }
        char* nm = fresh(c, preferred);
        if (c.err != null) { return v; }
        char[160] vs;
        val_str(&v, &vs[0], 160);
        char[64] zero;
        snprintf(&zero[0], 64, "0:%s", &v.ty.air[0]);
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, nm);
        emit_s(c, " = sub(");
        emit_s(c, &zero[0]);
        emit_s(c, ", ");
        emit_s(c, &vs[0]);
        emit_s(c, ");\n");
        return val_name(nm, v.ty);
    }
    if (op == Tk.TOKEN_BANG || op == Tk.TOKEN_NEGATION || op == Tk.TOKEN_KW_NOT)
    {
        if (v.ty.set && same(&v.ty.air[0], "i1")) { return emit_not_i1(c, v, preferred); }
        // Logical not of a non-bool: true exactly when the value is zero.
        if (!v.ty.set) { v.ty = ty_default(); }
        char* zn = fresh(c, preferred);
        if (c.err != null) { return v; }
        char[160] zvs;
        val_str(&v, &zvs[0], 160);
        char[64] zz;
        snprintf(&zz[0], 64, "0:%s", &v.ty.air[0]);
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, zn);
        emit_s(c, " = eq(");
        emit_s(c, &zvs[0]);
        emit_s(c, ", ");
        emit_s(c, &zz[0]);
        emit_s(c, ");\n");
        return val_name(zn, ty_i1());
    }
    if (op == Tk.TOKEN_TILDE)
    {
        if (!v.ty.set) { v.ty = ty_default(); }
        char* nm = fresh(c, preferred);
        if (c.err != null) { return v; }
        ulong mask = 0;
        if (v.ty.width == 1) { mask = 1; }
        else if (v.ty.width == 8) { mask = 255; }
        else if (v.ty.width == 16) { mask = 65535; }
        else if (v.ty.width == 32) { mask = 4294967295; }
        else { mask = 18446744073709551615; }
        char[160] vs;
        val_str(&v, &vs[0], 160);
        char[80] mp;
        snprintf(&mp[0], 80, "%llu:%s", mask, &v.ty.air[0]);
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, nm);
        emit_s(c, " = sub(");
        emit_s(c, &mp[0]);
        emit_s(c, ", ");
        emit_s(c, &vs[0]);
        emit_s(c, ");\n");
        return val_name(nm, v.ty);
    }
    {
        char[200] tm;
        snprintf(&tm[0], 200, "unary operator is not yet lowered to AIR 4: %s", pfront_lex::token_type_name((Tk)op));
        fail(c, e, &tm[0]);
    }
    return v;
}

// Model a runtime error (wrong arity, calling a non-function) as a trap
// that owns the rest of the block: the source after the call continues well
// formed inside the join's continuation, which is unreachable.
fn void open_trap(Ctx* c, Node* at)
{
    Node* t = null;
    t = (Node*)calloc(1, @sizeof(t[0]));
    if (t == null) { fail(c, at, (char*)"out of memory"); return; }
    t.kind = Nk.N_EXPR_TRAP;
    t.line = at.line;
    t.col = at.col;
    (void)open_join(c, t, null, false, ty_unset());
    free(t);
}

// e carries the argument positions; `callee` supplies the name/resolution
// (the callee ident for a plain call, the method node for a method/UFCS or
// module-qualified call); `arg0` is the index of the first VALUE argument.
// Beta-reduce a directly-called lambda (`E |> fn | t -> ...`, or a lambda
// in callee position): bind the clause's parameter pattern(s) to the
// argument values and lower the body in place — there is no closure to
// build. Multi-clause lambdas, guards, and parameters used as functions
// stay refused (they need the let-bound closure path).
fn Val lower_lambda_call(Ctx* c, Node* lam, Node* e, int arg0, char* preferred, TyInfo* exp)
{
    Node* clause = null;
    Node* body = null;
    Node*[MAX_PARAMS] ppat;   // one pattern per parameter
    int np = 0;
    for (usz i = 0; i < lam.child_count; i++)
    {
        Node* ch = lam.children[i];
        if (ch == null) { continue; }
        if (ch.kind == Nk.N_DECL_PARAM)
        {
            if (np >= MAX_PARAMS) { fail(c, lam, (char*)"lambda has too many parameters"); return val_lit(0, ty_default(), false); }
            ppat[np] = ch.child_count > 0 ? ch.children[0] : null;
            np = np + 1;
        }
        else if (ch.kind == Nk.N_CLAUSE)
        {
            if (clause != null) { fail(c, lam, (char*)"multi-clause lambda call is not lowered to AIR 4"); return val_lit(0, ty_default(), false); }
            clause = ch;
        }
        else { body = ch; }
    }
    if (clause != null)
    {
        if (clause.child_count < 2) { fail(c, lam, (char*)"malformed lambda clause"); return val_lit(0, ty_default(), false); }
        if (clause.child_count >= 3 && clause.children[1].kind == Nk.N_GUARD)
        {
            fail(c, lam, (char*)"guarded lambda call is not lowered to AIR 4");
            return val_lit(0, ty_default(), false);
        }
        Node* cp = clause.children[0];
        np = 0;
        if (cp.kind == Nk.N_PAT_TUPLE)
        {
            for (usz i = 0; i < cp.child_count && np < MAX_PARAMS; i++) { ppat[np] = cp.children[i]; np = np + 1; }
        }
        else
        {
            ppat[0] = cp;
            np = 1;
        }
        body = clause.children[clause.child_count - 1];
    }
    if (body == null) { fail(c, lam, (char*)"lambda without a body"); return val_lit(0, ty_default(), false); }
    int nargs = (int)e.child_count - arg0;
    if (nargs != np)
    {
        // Wrong arity is a runtime type error in the untyped model, the
        // same stance direct function calls take.
        open_trap(c, e);
        return val_lit(0, ty_default(), true);
    }
    region_push(c);
    for (int i = 0; i < np; i++)
    {
        Node* pat = ppat[i];
        if (pat == null || pat.kind != Nk.N_PAT_IDENT)
        {
            // Only simple binders beta-reduce; anything else (wildcards in
            // odd positions, nested refutable shapes) needs the closure path.
            if (pat != null && pat.kind == Nk.N_PAT_WILDCARD) { continue; }
            region_pop(c);
            fail(c, lam, (char*)"lambda parameter pattern is not lowered to AIR 4");
            return val_lit(0, ty_default(), false);
        }
        TyInfo want = ty_unset();
        Node* tn = pat.type_ann;
        if (tn != null && ty_from_node(tn, c, &want) != 0) { want = ty_unset(); }
        Val a = lower_val(c, e.children[i + arg0], null, want.set ? &want : null);
        if (c.err != null) { region_pop(c); return a; }
        if (want.set && !coerce(c, &a, want, e.children[i + arg0])) { region_pop(c); return val_lit(0, ty_default(), false); }
        char* srcn = c.names.text(pat.name_id);
        reg_var(c, srcn, a);
        if (c.err != null) { region_pop(c); return val_lit(0, ty_default(), false); }
    }
    Val bv = lower_val(c, body, preferred, exp);
    region_pop(c);
    return bv;
}

// ── interface methods: static impl calls and `dyn` vtable dispatch ──────────

// The method named `name` in an inherent `impl Type` block for `base`, or
// null. An interface impl (`impl Iface Type`) has the interface in child 0,
// so `children[0].resolved == base` excludes it.
fn Node* find_inherent_method_in(Node* n, Node* base, uint name, int depth)
{
    if (n == null || depth > 6) { return null; }
    if (n.kind == Nk.N_DECL_IMPL && n.child_count >= 1 && n.children[0] != null &&
        n.children[0].resolved == base)
    {
        for (usz j = 1; j < n.child_count; j++)
        {
            Node* m = n.children[j];
            if (m != null && m.kind == Nk.N_DECL_FN && m.name_id == name) { return m; }
        }
    }
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* r = find_inherent_method_in(n.children[i], base, name, depth + 1);
        if (r != null) { return r; }
    }
    return null;
}

// `recv.m(args)` where `m` is an inherent method of the receiver's type.
// This is the nominal case: it is tried before any free function of the
// same name, so a method never falls through to a same-named function.
fn FnEnt* inherent_method_ent(Ctx* c, Node* callee)
{
    Node* recv = callee.child_count >= 1 ? callee.children[0] : null;
    if (recv == null || c == null || c.root == null) { return null; }
    TyInfo rt = infer_ty(c, recv);
    if (c.err != null || !rt.set || rt.agg == null || rt.agg.decl == null) { return null; }
    Node* mf = find_inherent_method_in(c.root, rt.agg.decl, callee.name_id, 0);
    if (mf == null) { return null; }
    int nc = register_fn(c, mf, c.fns, c.fn_n);
    if (nc >= 0) { c.fn_n = nc; }
    for (int i = 0; i < c.fn_n; i++)
    {
        if (c.fns[i].decl == mf) { return &c.fns[i]; }
    }
    return null;
}

// The impl declaration for (interface, implementing type), or null.
fn Node* find_impl_in(Node* n, Node* iface, Node* base, int depth)
{
    if (n == null || depth > 6) { return null; }
    if (n.kind == Nk.N_DECL_IMPL && n.child_count >= 2 &&
        n.children[0] != null && n.children[0].resolved == iface &&
        n.children[1] != null && n.children[1].resolved == base)
    {
        return n;
    }
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* r = find_impl_in(n.children[i], iface, base, depth + 1);
        if (r != null) { return r; }
    }
    return null;
}

fn Node* find_impl(Ctx* c, Node* iface, Node* base)
{
    if (c == null || c.root == null) { return null; }
    return find_impl_in(c.root, iface, base, 0);
}

// An interface that declares the method and has an impl for `base`.
fn Node* find_iface_for(Ctx* c, Node* n, uint mname, Node* base, int depth)
{
    if (c == null || n == null || depth > 6) { return null; }
    if (n.kind == Nk.N_DECL_INTERFACE)
    {
        for (usz i = 0; i < n.child_count; i++)
        {
            Node* m = n.children[i];
            if (m != null && m.kind == Nk.N_DECL_FN && m.name_id == mname &&
                find_impl(c, n, base) != null)
            {
                return n;
            }
        }
    }
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* r = find_iface_for(c, n.children[i], mname, base, depth + 1);
        if (r != null) { return r; }
    }
    return null;
}

// Register an impl's method under a qualified AIR name: two impls may
// declare the same method name and the AIR module has one namespace.
fn FnEnt* register_impl_fn(Ctx* c, Node* mf, Node* iface, Node* base)
{
    int nc = register_fn(c, mf, c.fns, c.fn_n);
    if (nc >= 0) { c.fn_n = nc; }
    FnEnt* fe = null;
    for (int i = 0; i < c.fn_n; i++)
    {
        if (c.fns[i].decl == mf) { fe = &c.fns[i]; break; }
    }
    if (fe == null) { return null; }
    char* inm = c.names.text(iface.name_id);
    char* bnm = c.names.text(base.name_id);
    char* mnm = c.names.text(mf.name_id);
    if (inm == null || bnm == null || mnm == null) { return fe; }
    char[176] q;
    snprintf(&q[0], 176, "%s_%s_%s", inm, bnm, mnm);
    if (san_name(&q[0], 176, &q[0]))
    {
        usz ql = 0;
        while (ql < 176 && q[ql] != 0) { ql = ql + 1; }
        fe.name = c.names.text(c.names.intern(&q[0], ql));
    }
    return fe;
}

// The static aggregate type of a call-shaped expression, read from the
// callee's declared return type without lowering (an argument like
// `area(scale(q, 2))` must pick its impl from the inner call's result).
fn bool static_ret_ty(Ctx* c, Node* n, TyInfo* out)
{
    if (c == null || n == null) { return false; }
    Node* cal = null;
    if (n.kind == Nk.N_EXPR_CALL) { cal = n.child_count >= 1 ? n.children[0] : null; }
    else if (n.kind == Nk.N_EXPR_METHOD) { cal = n; }
    if (cal == null || cal.resolved == null) { return false; }
    Node* d = cal.resolved;
    if (d.kind != Nk.N_DECL_FN) { return false; }
    // A call whose callee is an interface method resolves its return type
    // through the impl the first argument picks — the interface's own
    // `Self` would read back as the dyn pair.
    if (d.parent != null && d.parent.kind == Nk.N_DECL_INTERFACE &&
        n.kind == Nk.N_EXPR_CALL && n.child_count >= 2)
    {
        TyInfo it = infer_ty(c, n.children[1]);
        if (c.err != null) { return false; }
        if (!it.set) { static_ret_ty(c, n.children[1], &it); }
        if (!it.set || it.agg == null || it.agg.decl == null) { return false; }
        Node* impl = find_impl(c, d.parent, it.agg.decl);
        if (impl == null) { return false; }
        Node* mf = null;
        for (usz i = 0; i < impl.child_count; i++)
        {
            Node* m = impl.children[i];
            if (m != null && m.kind == Nk.N_DECL_FN && m.name_id == d.name_id) { mf = m; break; }
        }
        if (mf == null) { return false; }
        d = mf;
    }
    for (int i = 0; i < c.fn_n; i++)
    {
        if (c.fns[i].decl == d)
        {
            *out = c.fns[i].res;
            return out.set;
        }
    }
    if (d.type_ann != null && d.type_ann.kind == Nk.N_TY_FN && d.type_ann.child_count >= 1)
    {
        Node* rt = d.type_ann.children[d.type_ann.child_count - 1];
        if (rt != null && ty_from_node(rt, c, out) == 0) { return out.set; }
    }
    return false;
}

// `recv.m(args)` on a static receiver whose type has an interface
// method: call the impl directly (the receiver is argument 0, or the
// first argument for the `Type.method(inst)` spelling).
fn FnEnt* static_impl_ent(Ctx* c, Node* e, Node* callee, int arg0)
{
    Node* recv = callee.child_count >= 1 ? callee.children[0] : null;
    if (recv == null) { return null; }
    Node* iface = null;
    Node* base_e = null;
    if (recv.kind == Nk.N_EXPR_IDENT && recv.resolved != null &&
        recv.resolved.kind == Nk.N_DECL_INTERFACE)
    {
        iface = recv.resolved;
        if (e.child_count <= (usz)arg0) { return null; }
        base_e = e.children[arg0];
    }
    else
    {
        TyInfo rt = infer_ty(c, recv);
        if (c.err != null || !rt.set || rt.agg == null || rt.agg.decl == null) { return null; }
        iface = find_iface_for(c, c.root, callee.name_id, rt.agg.decl, 0);
        if (iface == null) { return null; }
        base_e = recv;
    }
    TyInfo bt = infer_ty(c, base_e);
    if (c.err != null || !bt.set || bt.agg == null || bt.agg.decl == null) { return null; }
    Node* impl = find_impl(c, iface, bt.agg.decl);
    if (impl == null) { return null; }
    Node* mf = null;
    for (usz i = 0; i < impl.child_count; i++)
    {
        Node* m = impl.children[i];
        if (m != null && m.kind == Nk.N_DECL_FN && m.name_id == callee.name_id) { mf = m; break; }
    }
    if (mf == null) { return null; }
    return register_impl_fn(c, mf, iface, bt.agg.decl);
}

// `d.m(args)` on a `dyn` receiver: load {vtable, data} from the trait
// object, take the method's slot, and `calli` it — the receiver rides
// the env operand (env-first convention: the callee's first parameter
// is Self), the explicit argument list carries only the declared
// arguments after Self.
fn Val dyn_dispatch(Ctx* c, Node* e, Node* callee, int arg0, char* preferred, TyInfo* exp)
{
    Node* dynv = null;
    int base = arg0 + 1;
    if (callee.kind == Nk.N_EXPR_METHOD)
    {
        Node* recv = callee.child_count >= 1 ? callee.children[0] : null;
        if (recv == null) { fail(c, e, (char*)"malformed method call"); return val_lit(0, ty_default(), false); }
        if (recv.kind == Nk.N_EXPR_IDENT && recv.resolved != null &&
            recv.resolved.kind == Nk.N_DECL_INTERFACE)
        {
            // `Type.method(d, …)` — the dyn value is the first argument.
            if (e.child_count < 2) { fail(c, e, (char*)"dyn dispatch needs a receiver"); return val_lit(0, ty_default(), false); }
            dynv = e.children[1];
            base = 2;
        }
        else
        {
            dynv = recv;
            base = 1;
        }
    }
    else
    {
        // A bare call (`area(d)`): the first argument is the receiver.
        if (e.child_count <= (usz)arg0)
        {
            fail(c, e, (char*)"dyn dispatch needs a receiver");
            return val_lit(0, ty_default(), false);
        }
        dynv = e.children[arg0];
        base = arg0 + 1;
    }
    if (dynv == null) { fail(c, e, (char*)"dyn dispatch needs a receiver"); return val_lit(0, ty_default(), false); }
    TyInfo rt = infer_ty(c, dynv);
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    if (!rt.set || rt.agg == null || rt.agg.decl == null ||
        rt.agg.decl.kind != Nk.N_DECL_INTERFACE)
    {
        fail(c, e, (char*)"dyn dispatch needs a dyn-typed receiver");
        return val_lit(0, ty_default(), false);
    }
    Node* iface = rt.agg.decl;
    // Method slot: the running position among the interface's methods.
    int idx = -1;
    Node* mdecl = null;
    int slot = 0;
    for (usz i = 0; i < iface.child_count; i++)
    {
        Node* m = iface.children[i];
        if (m == null || m.kind != Nk.N_DECL_FN) { continue; }
        if (m.name_id == callee.name_id) { idx = slot; mdecl = m; break; }
        slot = slot + 1;
    }
    if (mdecl == null || idx < 0)
    {
        fail(c, e, (char*)"interface declares no such method");
        return val_lit(0, ty_default(), false);
    }
    TyInfo[MAX_PARAMS] mps;
    int mnp = 0;
    TyInfo mrt = ty_unset();
    if (mdecl.type_ann == null || !fn_arrow(c, mdecl.type_ann, &mps[0], &mnp, &mrt))
    {
        fail(c, e, (char*)"interface method signature is not representable in AIR 4");
        return val_lit(0, ty_default(), false);
    }
    int narg = (int)e.child_count - base;
    if (narg != mnp - 1)
    {
        // Wrong arity is a runtime type error in the untyped model.
        open_trap(c, e);
        return val_lit(0, mrt, true);
    }
    Val d = lower_val(c, dynv, null, null);
    if (c.err != null) { return d; }
    char[160] ds;
    val_str(&d, &ds[0], 160);
    char* vtn = fresh(c, null);
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, vtn);
    emit_s(c, " = load(");
    emit_s(c, &ds[0]);
    emit_s(c, ") : ptr;\n");
    char* dnn = fresh(c, null);
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    {
        char* aan = fresh(c, null);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, aan);
        emit_s(c, " = addr(");
        emit_s(c, &ds[0]);
        emit_s(c, ", 8:i64);\n");
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, dnn);
        emit_s(c, " = load(%");
        emit_s(c, aan);
        emit_s(c, ") : ptr;\n");
    }
    char* fpa = fresh(c, null);
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    {
        char[48] off;
        snprintf(&off[0], 48, "%d:i64", idx * 16);
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, fpa);
        emit_s(c, " = addr(%");
        emit_s(c, vtn);
        emit_s(c, ", ");
        emit_s(c, &off[0]);
        emit_s(c, ");\n");
    }
    char* fpn = fresh(c, null);
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, fpn);
    emit_s(c, " = load(%");
    emit_s(c, fpa);
    emit_s(c, ") : ptr;\n");
    hose_mark_tagged(c); // an indirect call may perform against our frames
    char* argz = (char*)calloc(1, 4096);
    if (argz == null) { fail(c, e, (char*)"out of memory"); return val_lit(0, ty_default(), false); }
    argz[0] = 0;
    for (int i = 0; i < narg; i++)
    {
        TyInfo want = mps[i + 1];
        Val a = lower_val(c, e.children[i + base], null, want.set ? &want : null);
        if (c.err != null) { free(argz); return a; }
        if (!coerce(c, &a, want, e.children[i + base])) { free(argz); return val_lit(0, ty_default(), false); }
        char[160] piece;
        val_str(&a, &piece[0], 160);
        if (i > 0) { append_str(argz, 4096, ", "); }
        append_str(argz, 4096, &piece[0]);
    }
    if (c.err != null) { free(argz); return val_lit(0, ty_default(), false); }
    char* rn = fresh(c, preferred);
    if (c.err != null) { free(argz); return val_lit(0, ty_default(), false); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, rn);
    emit_s(c, " = calli(%");
    emit_s(c, fpn);
    emit_s(c, ", %");
    emit_s(c, dnn);
    if (narg > 0) { emit_s(c, ", "); emit_s(c, argz); }
    emit_s(c, ") : ");
    emit_s(c, &mrt.air[0]);
    emit_s(c, ";\n");
    free(argz);
    return val_name(rn, mrt);
}

// `e as dyn I`: build the trait object — a stack vtable of {fnptr, env}
// pairs (one per interface method, resolved against the operand's
// static type) plus the {vtable, data} pair slot the dyn type names.
fn Val lower_dyn_cast(Ctx* c, Node* e, TyInfo to, char* preferred, TyInfo* exp)
{
    Node* iface = to.agg != null ? to.agg.decl : null;
    if (iface == null || e.child_count < 1)
    {
        fail(c, e, (char*)"malformed dyn cast");
        return val_lit(0, ty_default(), false);
    }
    Node* base_e = e.children[0];
    Val b = lower_val(c, base_e, null, null);
    if (c.err != null) { return b; }
    Node* base = null;
    if (b.ty.set && b.ty.agg != null && b.ty.agg.decl != null)
    {
        base = b.ty.agg.decl;
    }
    else if (b.ty.set && b.ty.ptr_elem != null && b.ty.ptr_elem.agg != null &&
             b.ty.ptr_elem.agg.decl != null)
    {
        // A pointer to a typed aggregate (`u as dyn Driver` where
        // `u : *Uart`): the object rides the pointer itself — the data
        // field stores the address, and aggregates are pointers in AIR.
        base = b.ty.ptr_elem.agg.decl;
    }
    else
    {
        fail(c, e, (char*)"dyn cast needs a typed aggregate operand");
        return val_lit(0, ty_default(), false);
    }
    Node* impl = find_impl(c, iface, base);
    if (impl == null)
    {
        char[64] inm;
        char[64] bnm;
        char* ip = c.names.text(iface.name_id);
        char* bp = c.names.text(base.name_id);
        copy_str(&inm[0], 64, ip != null ? ip : "?");
        copy_str(&bnm[0], 64, bp != null ? bp : "?");
        char[240] msg;
        snprintf(&msg[0], 240, "no impl of %s for %s in dyn cast", &inm[0], &bnm[0]);
        fail(c, e, &msg[0]);
        return val_lit(0, ty_default(), false);
    }
    // Count the interface's methods: one {fnptr, env} slot each.
    int nmt = 0;
    for (usz i = 0; i < iface.child_count; i++)
    {
        Node* m = iface.children[i];
        if (m != null && m.kind == Nk.N_DECL_FN) { nmt = nmt + 1; }
    }
    if (nmt == 0)
    {
        fail(c, e, (char*)"dyn cast on an interface with no methods");
        return val_lit(0, ty_default(), false);
    }
    Val vt = emit_stack_slot(c, (long)nmt * 16, null);
    if (c.err != null) { return vt; }
    char[160] vs;
    val_str(&vt, &vs[0], 160);
    int sl = 0;
    for (usz i = 0; i < iface.child_count; i++)
    {
        Node* m = iface.children[i];
        if (m == null || m.kind != Nk.N_DECL_FN) { continue; }
        Node* mf = null;
        for (usz j = 0; j < impl.child_count; j++)
        {
            Node* im = impl.children[j];
            if (im != null && im.kind == Nk.N_DECL_FN && im.name_id == m.name_id) { mf = im; break; }
        }
        if (mf == null)
        {
            char* mnm = c.names.text(m.name_id);
            char[240] msg;
            snprintf(&msg[0], 240, "impl is missing interface method %s",
                     mnm != null ? mnm : "?");
            fail(c, e, &msg[0]);
            return val_lit(0, ty_default(), false);
        }
        FnEnt* fe = register_impl_fn(c, mf, iface, base);
        if (fe == null)
        {
            if (c.err == null) { fail(c, e, (char*)"impl method could not be registered"); }
            return val_lit(0, ty_default(), false);
        }
        long off = (long)sl * 16;
        {
            char* pa = fresh(c, null);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            char[48] ob;
            snprintf(&ob[0], 48, "%ld:i64", off);
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, pa);
            emit_s(c, " = addr(");
            emit_s(c, &vs[0]);
            emit_s(c, ", ");
            emit_s(c, &ob[0]);
            emit_s(c, ");\n");
            char* fp = fresh(c, null);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, fp);
            emit_s(c, " = fnptr(@");
            emit_s(c, fe.name);
            emit_s(c, ") : ptr;\n");
            char* st = fresh(c, null);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, st);
            emit_s(c, " = store(%");
            emit_s(c, pa);
            emit_s(c, ", %");
            emit_s(c, fp);
            emit_s(c, ");\n");
        }
        {
            // The env field: static impls capture nothing (0 : ptr); a
            // closure impl will store its environment here.
            char* pa = fresh(c, null);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            char[48] ob;
            snprintf(&ob[0], 48, "%ld:i64", off + 8);
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, pa);
            emit_s(c, " = addr(");
            emit_s(c, &vs[0]);
            emit_s(c, ", ");
            emit_s(c, &ob[0]);
            emit_s(c, ");\n");
            char* st = fresh(c, null);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, st);
            emit_s(c, " = store(%");
            emit_s(c, pa);
            emit_s(c, ", 0:ptr);\n");
        }
        sl = sl + 1;
    }
    // The trait-object slot: {vtable, data}.
    Val slot = emit_stack_slot(c, 16, preferred);
    if (c.err != null) { return slot; }
    slot.ty = to;
    char[160] ss;
    val_str(&slot, &ss[0], 160);
    {
        char* p0 = fresh(c, null);
        if (c.err != null) { return slot; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, p0);
        emit_s(c, " = addr(");
        emit_s(c, &ss[0]);
        emit_s(c, ", 0:i64);\n");
        char* u0 = fresh(c, null);
        if (c.err != null) { return slot; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, u0);
        emit_s(c, " = store(%");
        emit_s(c, p0);
        emit_s(c, ", ");
        emit_s(c, &vs[0]);
        emit_s(c, ");\n");
    }
    {
        char* p1 = fresh(c, null);
        if (c.err != null) { return slot; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, p1);
        emit_s(c, " = addr(");
        emit_s(c, &ss[0]);
        emit_s(c, ", 8:i64);\n");
        char* u1 = fresh(c, null);
        if (c.err != null) { return slot; }
        char[160] bs;
        val_str(&b, &bs[0], 160);
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, u1);
        emit_s(c, " = store(%");
        emit_s(c, p1);
        emit_s(c, ", ");
        emit_s(c, &bs[0]);
        emit_s(c, ");\n");
    }
    return slot;
}

// A same-module function called with the arm's resume continuation as an
// argument (`handle ... | Ch.recv c k -> ... handler_fault_zero(k)`). A
// continuation is not a first-class value in AIR 4; the callee runs in place,
// its continuation parameter bound to the arm's own `k`, so `k(x)` inside it is
// the arm's resumption exactly as if written there. Only a single-clause
// function with simple parameter patterns is inlined.
fn Val lower_cont_inline(Ctx* c, Node* fd, Node* e, int arg0, char* preferred, TyInfo* exp)
{
    if (c.cont_inline_n >= 8) { fail(c, e, (char*)"continuation passed through too many nested calls"); return val_lit(0, ty_default(), false); }
    Node* clause = null;
    for (usz i = 0; i < fd.child_count; i++)
    {
        Node* ch = fd.children[i];
        if (ch == null || ch.kind == Nk.N_DECL_TYPEPARAM || ch.kind == Nk.N_DOC) { continue; }
        if (ch.kind != Nk.N_CLAUSE || clause != null)
        {
            fail(c, e, (char*)"continuation argument needs a single-clause function");
            return val_lit(0, ty_default(), false);
        }
        clause = ch;
    }
    if (clause == null || clause.child_count < 1)
    {
        fail(c, e, (char*)"continuation argument needs a function with a clause");
        return val_lit(0, ty_default(), false);
    }
    Node*[MAX_PARAMS] ppat;
    int np = 0;
    if (clause.child_count >= 2)
    {
        Node* cp = clause.children[0];
        if (clause.child_count >= 3 && clause.children[1].kind == Nk.N_GUARD)
        {
            fail(c, e, (char*)"guarded continuation callee is not lowered to AIR 4");
            return val_lit(0, ty_default(), false);
        }
        if (cp.kind == Nk.N_PAT_TUPLE)
        {
            for (usz i = 0; i < cp.child_count && np < MAX_PARAMS; i++) { ppat[np] = cp.children[i]; np = np + 1; }
        }
        else
        {
            ppat[0] = cp;
            np = 1;
        }
    }
    Node* body = clause.children[clause.child_count - 1];
    int nargs = (int)e.child_count - arg0;
    if (nargs != np)
    {
        fail(c, e, (char*)"continuation call arity does not match the callee");
        return val_lit(0, ty_default(), false);
    }
    Node* outer_k = c.k_pat;
    Node* inner_k = null;
    region_push(c);
    for (int i = 0; i < np; i++)
    {
        Node* pat = ppat[i];
        Node* arg = e.children[i + arg0];
        bool passes_k = arg != null && arg.kind == Nk.N_EXPR_IDENT && outer_k != null && arg.resolved == outer_k;
        if (passes_k)
        {
            if (pat == null || pat.kind != Nk.N_PAT_IDENT) { region_pop(c); fail(c, e, (char*)"continuation parameter must be a simple name"); return val_lit(0, ty_default(), false); }
            inner_k = pat;
            continue;
        }
        if (pat == null || pat.kind == Nk.N_PAT_WILDCARD) { continue; }
        if (pat.kind != Nk.N_PAT_IDENT)
        {
            region_pop(c);
            fail(c, e, (char*)"continuation callee parameter pattern is not lowered to AIR 4");
            return val_lit(0, ty_default(), false);
        }
        TyInfo want = ty_unset();
        Node* tn = pat.type_ann;
        if (tn != null && ty_from_node(tn, c, &want) != 0) { want = ty_unset(); }
        Val a = lower_val(c, arg, null, want.set ? &want : null);
        if (c.err != null) { region_pop(c); return a; }
        if (want.set && !coerce(c, &a, want, arg)) { region_pop(c); return val_lit(0, ty_default(), false); }
        reg_var(c, c.names.text(pat.name_id), a);
        if (c.err != null) { region_pop(c); return val_lit(0, ty_default(), false); }
    }
    c.cont_inline_n = c.cont_inline_n + 1;
    c.k_pat = inner_k;
    // A statement body is straight-line code: its leading statements go into
    // the current stream and only its tail produces the value. Lowering the
    // whole block as a value would open a join around statements that never
    // reach it, and the continuation would land after the join's close.
    Val bv;
    if (body.kind == Nk.N_BLOCK && body.child_count >= 1)
    {
        usz nb = body.child_count;
        for (usz bi = 0; bi + 1 < nb && c.err == null; bi++)
        {
            Node* st = body.children[bi];
            if (classify(st) != 0)
            {
                fail(c, st, (char*)"control flow in an inlined continuation body is not lowered to AIR 4");
                break;
            }
            emit_stmt(c, st);
            if (c.terminated) { break; }
        }
        bv = (c.err != null) ? val_lit(0, ty_default(), false) : lower_val(c, body.children[nb - 1], preferred, exp);
    }
    else
    {
        bv = lower_val(c, body, preferred, exp);
    }
    c.k_pat = outer_k;
    c.cont_inline_n = c.cont_inline_n - 1;
    region_pop(c);
    return bv;
}

fn Val lower_call_args(Ctx* c, Node* e, Node* callee, int arg0, char* preferred, TyInfo* exp) @noinline
{
    if (callee == null || e.child_count < (usz)arg0)
    {
        fail(c, e, (char*)"only direct calls to same-module functions are lowered");
        return val_lit(0, ty_default(), false);
    }
    // The arm's resume continuation: a tail `k(x)` is the resumption value
    // itself — the arm returns it and the perform site receives it.
    if (c.k_pat != null && callee.kind == Nk.N_EXPR_IDENT &&
        callee.resolved == c.k_pat)
    {
        int narg = (int)e.child_count - arg0;
        Val kv;
        if (narg == 0)
        {
            // `k ()` — the unit argument parses as no child at all; the
            // resumption value is unit.
            kv = val_lit(0, ty_unit(), false);
        }
        else if (narg == 1)
        {
            kv = lower_val(c, e.children[arg0], preferred, c.res.set ? &c.res : exp);
            if (c.err != null) { return kv; }
            // An inline (direct) arm never suspends: the tail resume value
            // IS the perform's result — hand it straight back.
            if (c.hose_direct)
            {
                if (c.res.set) { (void)coerce(c, &kv, c.res, e.children[arg0]); }
                return kv;
            }
            return emit_resume(c, kv, c.res.set ? c.res : kv.ty, e.children[arg0]);
        }
        else
        {
            fail(c, e, (char*)"resume continuation takes exactly one argument");
            return val_lit(0, ty_default(), false);
        }
        if (c.hose_direct)
        {
            if (c.res.set) { (void)coerce(c, &kv, c.res, e); }
            return kv;
        }
        return emit_resume(c, kv, c.res.set ? c.res : kv.ty, e);
    }
    // A lambda in callee position (`E |> fn | t -> ...`): beta-reduce.
    if (callee.kind == Nk.N_EXPR_LAMBDA)
    {
        return lower_lambda_call(c, callee, e, arg0, preferred, exp);
    }
    // A same-module function handed the arm's continuation: run it in place.
    if (c.k_pat != null && callee.resolved != null && callee.resolved.kind == Nk.N_DECL_FN)
    {
        for (usz i = (usz)arg0; i < e.child_count; i++)
        {
            Node* a = e.children[i];
            if (a != null && a.kind == Nk.N_EXPR_IDENT && a.resolved == c.k_pat)
            {
                if (decl_has_scal(c, callee.resolved))
                {
                    fail(c, e, (char*)"a by-value aggregate parameter cannot reach an arm continuation yet");
                    return val_lit(0, ty_default(), false);
                }
                return lower_cont_inline(c, callee.resolved, e, arg0, preferred, exp);
            }
        }
    }
    // Calling a literal (`("nope")()`) is a runtime type error — trap.
    {
        Nk ck = callee.kind;
        if (ck == Nk.N_EXPR_INT || ck == Nk.N_EXPR_BOOL || ck == Nk.N_EXPR_CHAR ||
            ck == Nk.N_EXPR_FLOAT || ck == Nk.N_EXPR_STRING ||
            ck == Nk.N_EXPR_INTERP || ck == Nk.N_EXPR_BYTES ||
            ck == Nk.N_EXPR_NULL)
        {
            open_trap(c, e);
            return val_lit(0, ty_default(), true);
        }
    }
    char* nm = c.names.text(callee.name_id);
    // `Meters(n)` — a newtype constructor is transparent over its payload.
    if (callee.resolved != null && callee.resolved.kind == Nk.N_DECL_NEWTYPE)
    {
        if ((int)e.child_count - arg0 != 1)
        {
            fail(c, e, (char*)"newtype constructor takes exactly one argument");
            return val_lit(0, ty_default(), false);
        }
        return lower_val(c, e.children[arg0], preferred, exp);
    }
    // `E.A(x)` — an enum constructor: a payload enum builds the slot
    // (tag + payload words), a tag-only enum is the variant index.
    {
        Node* vd = callee.resolved;
        Node* edecl = null;
        if (vd == null || vd.kind != Nk.N_DECL_VARIANT)
        {
            if (callee.kind == Nk.N_EXPR_METHOD && callee.child_count >= 1)
            {
                Node* rv = callee.children[0];
                Node* ed = rv != null && rv.kind == Nk.N_EXPR_IDENT ? rv.resolved : null;
                if (ed != null && ed.kind == Nk.N_DECL_ENUM)
                {
                    edecl = ed;
                    for (usz i = 0; i < ed.child_count; i++)
                    {
                        Node* v = ed.children[i];
                        if (v != null && v.kind == Nk.N_DECL_VARIANT &&
                            v.name_id == callee.name_id) { vd = v; break; }
                    }
                }
            }
        }
        else if (vd.parent != null && vd.parent.kind == Nk.N_DECL_ENUM)
        {
            // An unqualified constructor (`A(1)` in an `E` context): the
            // variant's parent is its enum declaration.
            edecl = vd.parent;
        }
        if (vd != null && vd.kind == Nk.N_DECL_VARIANT && edecl != null)
        {
            long ord;
            if (!variant_ord(vd, &ord))
            {
                fail(c, e, (char*)"variant outside its enum");
                return val_lit(0, ty_default(), false);
            }
            AggInfo* ai = agg_build_decl(c, edecl);
            if (ai == null) { return val_lit(0, ty_default(), false); }
            if (ai.n == 0)
            {
                // Tag-only: the index itself.
                if ((int)e.child_count - arg0 != 0)
                {
                    open_trap(c, e);
                    return val_lit(0, ty_default(), true);
                }
                return val_lit((ulong)ord, ty_make((char*)"i32", 32, true), false);
            }
            TyInfo et = ty_agg(c, ai);
            Val slot = emit_stack_slot(c, (long)ai.size, preferred);
            if (c.err != null) { return slot; }
            slot.ty = et;
            char[160] ss;
            val_str(&slot, &ss[0], 160);
            // tag
            {
                char* on = fresh(c, null);
                if (c.err != null) { return slot; }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, on);
                emit_s(c, " = addr(");
                emit_s(c, &ss[0]);
                emit_s(c, ", 0:i64);\n");
                char* vn = fresh(c, null);
                if (c.err != null) { return slot; }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, vn);
                emit_s(c, " = store(%");
                emit_s(c, on);
                emit_s(c, ", ");
                char[32] tl;
                snprintf(&tl[0], 32, "%d:i64", (int)ord);
                emit_s(c, &tl[0]);
                emit_s(c, ");\n");
            }
            // payload words
            int fi = -1;
            for (int k = 0; k < ai.n; k++)
            {
                if (ai.f[k].name_id == vd.name_id) { fi = k; break; }
            }
            if (fi >= 0)
            {
                AggField* af = &ai.f[fi];
                int nargs = (int)e.child_count - arg0;
                if (af.ty.agg != null)
                {
                    AggInfo* pa = af.ty.agg;
                    for (int w = 0; w < nargs && w < pa.n; w++)
                    {
                        TyInfo wt = pa.f[w].ty;
                        Val a = lower_val(c, e.children[arg0 + w], null, &wt);
                        if (c.err != null) { return a; }
                        if (!coerce(c, &a, wt, e.children[arg0 + w])) { return a; }
                        char[32] ob;
                        snprintf(&ob[0], 32, "%d", (int)(af.off + pa.f[w].off));
                        char* on = fresh(c, null);
                        if (c.err != null) { return slot; }
                        emit_indent(c);
                        emit_s(c, "let %");
                        emit_s(c, on);
                        emit_s(c, " = addr(");
                        emit_s(c, &ss[0]);
                        emit_s(c, ", ");
                        emit_s(c, &ob[0]);
                        emit_s(c, ":i64);\n");
                        char[160] vs;
                        val_str(&a, &vs[0], 160);
                        char* un = fresh(c, null);
                        if (c.err != null) { return slot; }
                        emit_indent(c);
                        emit_s(c, "let %");
                        emit_s(c, un);
                        emit_s(c, " = store(%");
                        emit_s(c, on);
                        emit_s(c, ", ");
                        emit_s(c, &vs[0]);
                        emit_s(c, ");\n");
                    }
                }
                else if (nargs >= 1)
                {
                    TyInfo wt = af.ty;
                    Val a = lower_val(c, e.children[arg0], null, &wt);
                    if (c.err != null) { return a; }
                    if (!coerce(c, &a, wt, e.children[arg0])) { return a; }
                    char[32] ob;
                    snprintf(&ob[0], 32, "%d", (int)af.off);
                    char* on = fresh(c, null);
                    if (c.err != null) { return slot; }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, on);
                    emit_s(c, " = addr(");
                    emit_s(c, &ss[0]);
                    emit_s(c, ", ");
                    emit_s(c, &ob[0]);
                    emit_s(c, ":i64);\n");
                    char[160] vs;
                    val_str(&a, &vs[0], 160);
                    char* un = fresh(c, null);
                    if (c.err != null) { return slot; }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, un);
                    emit_s(c, " = store(%");
                    emit_s(c, on);
                    emit_s(c, ", ");
                    emit_s(c, &vs[0]);
                    emit_s(c, ");\n");
                }
            }
            return slot;
        }
    }
    FnEnt* fe = null;
    // Interface methods bind here: a `dyn` receiver dispatches through
    // its vtable, a static receiver calls the impl directly (m03 c1/c2/c5).
    if (fe == null && callee.kind == Nk.N_EXPR_METHOD)
    {
        Node* mrecv = callee.child_count >= 1 ? callee.children[0] : null;
        bool dynr = false;
        if (mrecv != null)
        {
            if (mrecv.kind == Nk.N_EXPR_IDENT && mrecv.resolved != null &&
                mrecv.resolved.kind == Nk.N_DECL_INTERFACE)
            {
                // `Type.method(...)`: dyn only if the first argument is.
                if (e.child_count >= 2)
                {
                    TyInfo at0 = infer_ty(c, e.children[1]);
                    if (c.err != null) { return val_lit(0, ty_default(), false); }
                    dynr = at0.set && at0.agg != null && at0.agg.decl != null &&
                           at0.agg.decl.kind == Nk.N_DECL_INTERFACE;
                }
            }
            else
            {
                TyInfo rt0 = infer_ty(c, mrecv);
                if (c.err != null) { return val_lit(0, ty_default(), false); }
                dynr = rt0.set && rt0.agg != null && rt0.agg.decl != null &&
                       rt0.agg.decl.kind == Nk.N_DECL_INTERFACE;
            }
        }
        if (dynr)
        {
            return dyn_dispatch(c, e, callee, arg0, preferred, exp);
        }
        fe = static_impl_ent(c, e, callee, arg0);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
    }
    // A bare call to an interface method (`area(b)`): the first argument's
    // static type picks the impl — the same rule the method spelling uses.
    if (fe == null && callee.kind == Nk.N_EXPR_IDENT && callee.resolved != null &&
        callee.resolved.kind == Nk.N_DECL_FN &&
        callee.resolved.parent != null &&
        callee.resolved.parent.kind == Nk.N_DECL_INTERFACE &&
        e.child_count > (usz)arg0)
    {
        TyInfo at0 = infer_ty(c, e.children[arg0]);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        if (!at0.set) { static_ret_ty(c, e.children[arg0], &at0); }
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        if (at0.set && at0.agg != null && at0.agg.decl != null &&
            at0.agg.decl.kind == Nk.N_DECL_INTERFACE)
        {
            // The first argument is `dyn`: it is the receiver, dispatched
            // through its vtable.
            return dyn_dispatch(c, e, callee, arg0, preferred, exp);
        }
        if (at0.set && at0.agg != null && at0.agg.decl != null)
        {
            Node* iface = callee.resolved.parent;
            Node* impl = find_impl(c, iface, at0.agg.decl);
            if (impl != null)
            {
                Node* mf = null;
                for (usz i = 0; i < impl.child_count; i++)
                {
                    Node* m = impl.children[i];
                    if (m != null && m.kind == Nk.N_DECL_FN &&
                        m.name_id == callee.resolved.name_id) { mf = m; break; }
                }
                if (mf != null)
                {
                    fe = register_impl_fn(c, mf, iface, at0.agg.decl);
                    if (c.err != null) { return val_lit(0, ty_default(), false); }
                }
            }
        }
    }
    // Nominal inherent methods come before any same-named function.
    if (fe == null && callee.kind == Nk.N_EXPR_METHOD)
    {
        fe = inherent_method_ent(c, callee);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
    }
    // A same-named registered function binds only when the interface
    // paths above did not: an impl method must not be shadowed by an
    // earlier registration of the bare method name (an import stub).
    if (fe == null && nm != null && (callee.resolved == null || callee.resolved.kind != Nk.N_DECL_FN))
    {
        for (int i = 0; i < c.fn_n; i++)
        {
            if (same(c.fns[i].name, nm)) { fe = &c.fns[i]; break; }
        }
    }
    if (fe == null && callee.resolved != null && callee.resolved.kind == Nk.N_DECL_FN)
    {
        if (decl_is_generic(callee.resolved))
        {
            fe = instantiate_generic(c, e, callee.resolved, arg0, exp);
            if (fe == null) { return val_lit(0, ty_default(), false); }
        }
        else if (decl_is_extern(callee.resolved))
        {
            // An import: register the signature for the call and queue its
            // `extern def` line (symbol from `#[extern("sym")]`).
            int nc = register_fn(c, callee.resolved, c.fns, c.fn_n);
            if (nc >= 0) { c.fn_n = nc; }
            for (int i = 0; i < c.fn_n; i++)
            {
                if (c.fns[i].decl == callee.resolved) { fe = &c.fns[i]; break; }
            }
            if (fe == null && c.fn_reuse >= 0 && c.fn_reuse < c.fn_n)
            {
                fe = &c.fns[c.fn_reuse];
            }
            if (fe == null)
            {
                fail(c, e, (char*)"extern function could not be registered");
                return val_lit(0, ty_default(), false);
            }
            register_extern(c, fe);
        }
        else
        {
            // Imported callee: register it now; the emit loop in emit() picks
            // up every function appended to c.fns as it grows.
            int nc = register_fn(c, callee.resolved, c.fns, c.fn_n);
            if (nc >= 0) { c.fn_n = nc; }
            for (int i = 0; i < c.fn_n; i++)
            {
                if (c.fns[i].decl == callee.resolved) { fe = &c.fns[i]; break; }
            }
        }
    }
    if (fe == null)
    {
        // A call through a function value (decision 5): the callee's arrow
        // type carries the signature, the closure slot carries {fn, env},
        // and `calli` invokes it env-first.
        Node* rs0 = callee.resolved;
        bool extern0 = rs0 != null && rs0.kind == Nk.N_DECL_EXTERN_FN;
        if (!extern0)
        {
            TyInfo ct = ty_unset();
            Node* ctn = expr_type_ann(callee);
            if (ctn != null && ctn.kind == Nk.N_TY_FN)
            {
                TyInfo t2 = ty_unset();
                if (ty_from_node(ctn, c, &t2) == 0) { ct = t2; }
            }
            if (!ct.set && callee.kind == Nk.N_EXPR_IDENT)
            {
                char* cn2 = c.names.text(callee.name_id);
                Val* fv2 = cn2 != null ? lookup_var(c, cn2) : null;
                if (fv2 != null) { ct = fv2.ty; }
            }
            Node* arn = null;
            if (ctn != null && ctn.kind == Nk.N_TY_FN) { arn = ctn; }
            else if (ct.set && ct.agg != null && ct.agg.decl != null &&
                     ct.agg.decl.kind == Nk.N_TY_FN) { arn = ct.agg.decl; }
            bool lam_sig_ok = false;
            TyInfo[MAX_PARAMS] lps;
            int lnp = 0;
            TyInfo lrt = ty_unset();
            if (arn == null && callee.kind == Nk.N_EXPR_IDENT && rs0 != null)
            {
                // Identifiers resolve to their binding pattern; the LET is
                // its parent for `let f = fn …`.
                Node* letr = rs0;
                if (letr.kind == Nk.N_PAT_IDENT && letr.parent != null &&
                    letr.parent.kind == Nk.N_DECL_LET) { letr = letr.parent; }
                if (letr.kind == Nk.N_DECL_LET && letr.child_count >= 2 &&
                    letr.children[1] != null &&
                    letr.children[1].kind == Nk.N_EXPR_LAMBDA)
                {
                    lam_sig_ok = lambda_call_sig(c, letr.children[1], &lps[0], &lnp, &lrt);
                }
            }
            if (arn != null || lam_sig_ok)
            {
                TyInfo[MAX_PARAMS] ps;
                int np2 = 0;
                TyInfo rt = ty_unset();
                bool sig_ok = false;
                if (arn != null) { sig_ok = fn_arrow(c, arn, &ps[0], &np2, &rt); }
                else
                {
                    for (int i = 0; i < lnp; i++) { ps[i] = lps[i]; }
                    np2 = lnp;
                    rt = lrt;
                    sig_ok = true;
                }
                if (sig_ok)
                {
                    TyInfo cexp = ty_unset();
                    if (arn != null) { cexp = ty_agg(c, fn_agg_of(c, arn)); }
                    Val cv = lower_val(c, callee, null, cexp.set ? &cexp : null);
                    if (c.err != null) { return cv; }
                    int nargs2 = (int)e.child_count - arg0;
                    if (!cv.ty.set || cv.lit || cv.ty.agg == null || nargs2 != np2)
                    {
                        // Not a callable closure (or wrong arity): a runtime
                        // type error in the untyped model.
                        open_trap(c, e);
                        return val_lit(0, rt, true);
                    }
                    char[160] cvs;
                    val_str(&cv, &cvs[0], 160);
                    char* fpn = fresh(c, null);
                    if (c.err != null) { return val_lit(0, rt, false); }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, fpn);
                    emit_s(c, " = load(");
                    emit_s(c, &cvs[0]);
                    emit_s(c, ") : ptr;\n");
                    char* ean = fresh(c, null);
                    if (c.err != null) { return val_lit(0, rt, false); }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, ean);
                    emit_s(c, " = addr(");
                    emit_s(c, &cvs[0]);
                    emit_s(c, ", 8:i64);\n");
                    char* epn = fresh(c, null);
                    if (c.err != null) { return val_lit(0, rt, false); }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, epn);
                    emit_s(c, " = load(%");
                    emit_s(c, ean);
                    emit_s(c, ") : ptr;\n");
                    hose_mark_tagged(c); // an indirect call may perform against our frames
                    char* argz = (char*)calloc(1, 4096);
                    if (argz == null) { fail(c, e, (char*)"out of memory"); return val_lit(0, rt, false); }
                    argz[0] = 0;
                    for (int i = 0; i < np2; i++)
                    {
                        TyInfo want = ps[i];
                        Val a = lower_val(c, e.children[i + arg0], null, want.set ? &want : null);
                        if (c.err != null) { free(argz); return a; }
                        if (!coerce(c, &a, want, e.children[i + arg0])) { free(argz); return a; }
                        char[160] piece;
                        val_str(&a, &piece[0], 160);
                        if (i > 0) { append_str(argz, 4096, ", "); }
                        append_str(argz, 4096, &piece[0]);
                    }
                    if (c.err != null) { free(argz); return val_lit(0, rt, false); }
                    char* rn = fresh(c, preferred);
                    if (c.err != null) { free(argz); return val_lit(0, rt, false); }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, rn);
                    emit_s(c, " = calli(%");
                    emit_s(c, fpn);
                    emit_s(c, ", %");
                    emit_s(c, epn);
                    if (np2 > 0) { emit_s(c, ", "); }
                    emit_s(c, argz);
                    emit_s(c, ") : ");
                    emit_s(c, &rt.air[0]);
                    emit_s(c, ";\n");
                    free(argz);
                    return val_name(rn, rt);
                }
            }
        }
        Node* rs = callee.resolved;
        if (rs != null && rs.kind == Nk.N_DECL_EXTERN_FN)
        {
            int nc = register_fn(c, rs, c.fns, c.fn_n);
            if (nc >= 0) { c.fn_n = nc; }
            FnEnt* fe2 = null;
            for (int i = 0; i < c.fn_n; i++)
            {
                if (c.fns[i].decl == rs) { fe2 = &c.fns[i]; break; }
            }
            if (fe2 == null && c.fn_reuse >= 0 && c.fn_reuse < c.fn_n)
            {
                fe2 = &c.fns[c.fn_reuse];
            }
            if (fe2 == null)
            {
                fail(c, e, (char*)"extern function could not be registered");
                return val_lit(0, ty_default(), false);
            }
            register_extern(c, fe2);
            fe = fe2;
        }
        if (rs != null && (rs.kind == Nk.N_EXPR_LAMBDA ||
                           (rs.kind == Nk.N_DECL_LET && rs.child_count >= 2 &&
                            rs.children[1].kind == Nk.N_EXPR_LAMBDA)))
        {
            fail(c, e, (char*)"calls through function values are not yet lowered to AIR 4");
            return val_lit(0, ty_default(), false);
        }
        // Known non-function value (or unresolved target): a runtime type
        // error — trap.
        open_trap(c, e);
        return val_lit(0, ty_default(), true);
    }
    int nargs = (int)e.child_count - arg0;
    if (nargs != fe.arity && !(fe.variadic && nargs >= fe.arity))
    {
        // Calling with the wrong arity is a runtime type error in the
        // untyped model; the frontend already warned.
        open_trap(c, e);
        return val_lit(0, fe.res, true);
    }
    // The argument buffer is heap-allocated: a nested call recurses here
    // once per level, and a 4 KiB stack frame per level overflowed before
    // the MAX_NEST bound could report the refusal.
    if (decl_may_perform(c, fe.decl)) { hose_mark_tagged(c); }
    char* args = (char*)calloc(1, 4096);
    if (args == null) { fail(c, e, (char*)"out of memory"); return val_lit(0, ty_default(), false); }
    args[0] = 0;
    if (fe.eff)
    {
        char* hpn2 = hp_var(c, e);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        append_str(&args[0], 4096, "%");
        append_str(&args[0], 4096, hpn2);
        if (nargs > 0) { append_str(&args[0], 4096, ", "); }
    }
    int np = 0;   // operands written so far (a scalarized argument writes several)
    for (int i = 0; i < nargs; i++)
    {
        if (fe.scal[i])
        {
            if (!scal_call_args(c, fe, i, e.children[i + arg0], args, &np)) { free(args); return val_lit(0, ty_default(), false); }
            continue;
        }
        TyInfo want = fe.param_ty[i];
        Val a = lower_val(c, e.children[i + arg0], null, want.set ? &want : null);
        if (c.err != null) { free(args); return a; }
        if (!coerce(c, &a, want, e.children[i + arg0])) { free(args); return a; }
        char[160] piece;
        val_str(&a, &piece[0], 160);
        if (np > 0) { append_str(args, 4096, ", "); }
        append_str(args, 4096, &piece[0]);
        np = np + 1;
    }
    if (c.err != null) { free(args); return val_lit(0, ty_default(), false); }
    char* rname = fresh(c, preferred);
    if (c.err != null) { free(args); return val_lit(0, ty_default(), false); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, rname);
    emit_s(c, " = call @");
    emit_s(c, fe.name);
    emit_s(c, "(");
    emit_s(c, args);
    emit_s(c, ");\n");
    free(args);
    return val_name(rname, fe.res);
}

fn Val lower_call(Ctx* c, Node* e, char* preferred, TyInfo* exp) @noinline
{
    if (e.child_count < 1)
    {
        fail(c, e, (char*)"only direct calls to same-module functions are lowered");
        return val_lit(0, ty_default(), false);
    }
    // The callee shape (literal → trap, ident → fn, path → fn) is decided
    // inside lower_call_args.
    return lower_call_args(c, e, e.children[0], 1, preferred, exp);
}

// ── pattern tests ───────────────────────────────────────────────────────────

// Returns true when a boolean test was emitted into *out; false for
// unconditional patterns (wildcard / plain ident — the caller binds those).
fn bool pat_test(Ctx* c, Node* pat, Val sv, Val* out)
{
    if (c.err != null) { return false; }
    switch (pat.kind)
    {
        case Nk.N_PAT_WILDCARD:
            return false;
        case Nk.N_PAT_IDENT:
            return false;
        case Nk.N_PAT_LITERAL:
        {
            if (pat.child_count < 1) { fail(c, pat, (char*)"empty literal pattern"); return false; }
            Node* lit = pat.children[0];
            Val lv;
            if (lit.kind == Nk.N_EXPR_INT)
            {
                TyInfo t = ty_unset();
                if (lit.p.width != 0)
                {
                    t = ty_int_width((int)lit.p.width, lit.p.is_signed);
                }
                else if (sv.ty.set) { t = sv.ty; }
                else { t = ty_default(); }
                lv = val_lit(lit.p.ival, t, lit.p.width != 0);
            }
            else if (lit.kind == Nk.N_EXPR_BOOL) { lv = val_lit(lit.p.ival, ty_i1(), true); }
            else if (lit.kind == Nk.N_EXPR_CHAR) { lv = val_lit(lit.p.ival, ty_make((char*)"i32", 32, false), true); }
            else if (lit.kind == Nk.N_EXPR_NULL) { lv = val_lit(0, ty_make((char*)"ptr", 1000, false), false); }
            else { fail(c, pat, (char*)"unsupported literal pattern"); return false; }
            *out = emit_cmp(c, (int)Tk.TOKEN_EQEQ, sv, lv, null, pat);
            return !c.err;
        }
        case Nk.N_PAT_VARIANT:
        {
            if (pat.child_count < 1) { fail(c, pat, (char*)"empty variant pattern"); return false; }
            Node* pres = pat.resolved;
            if (pres == null && pat.children[0] != null) { pres = pat.children[0].resolved; }
            if (pres != null && pres.kind == Nk.N_DECL_NEWTYPE)
            {
                // `Meters(d)` over a newtype is irrefutable — it always
                // matches; the payload binding happens in bind_clause /
                // bind_pat_idents.
                return false;
            }
            Node* pn = pat.children[0];
            Node* vd = pn != null ? pn.resolved : null;
            if (vd == null || vd.kind != Nk.N_DECL_VARIANT) { vd = pat.resolved; }
            long ord;
            if (!variant_ord(vd, &ord))
            {
                fail(c, pat, (char*)"unresolved variant pattern");
                return false;
            }
            if (sv.ty.set && sv.ty.agg != null)
            {
                // A payload enum's value is its slot: the tag names the
                // active variant (payload binding happens in the binder).
                int tw = sv.ty.agg.tag_w > 0 ? sv.ty.agg.tag_w : 4;
                TyInfo tt = tw == 8 ? ty_make((char*)"i64", 64, true)
                                    : ty_make((char*)"i32", 32, true);
                char[160] ss;
                val_str(&sv, &ss[0], 160);
                char* tn = fresh(c, null);
                if (c.err != null) { return false; }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, tn);
                emit_s(c, " = addr(");
                emit_s(c, &ss[0]);
                emit_s(c, ", 0:i64);\n");
                char* tv = fresh(c, null);
                if (c.err != null) { return false; }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, tv);
                emit_s(c, " = load(%");
                emit_s(c, tn);
                emit_s(c, ") : ");
                emit_s(c, &tt.air[0]);
                emit_s(c, ";\n");
                *out = emit_cmp(c, (int)Tk.TOKEN_EQEQ, val_name(tv, tt),
                                val_lit((ulong)ord, tt, true), null, pat);
                return !c.err;
            }
            TyInfo vt = sv.ty.set ? sv.ty : ty_make((char*)"i32", 32, true);
            Val lv = val_lit((ulong)ord, vt, false);
            *out = emit_cmp(c, (int)Tk.TOKEN_EQEQ, sv, lv, null, pat);
            return !c.err;
        }
        case Nk.N_PAT_RANGE:
        {
            if (pat.child_count < 2) { fail(c, pat, (char*)"empty range pattern"); return false; }
            Node* lo = pat.children[0];
            Node* hi = pat.children[1];
            if (lo.kind != Nk.N_PAT_LITERAL || hi.kind != Nk.N_PAT_LITERAL ||
                lo.child_count < 1 || hi.child_count < 1)
            {
                fail(c, pat, (char*)"range pattern bounds must be literals");
                return false;
            }
            Node* lon = lo.children[0];
            Node* hin = hi.children[0];
            if (lon.kind != Nk.N_EXPR_INT || hin.kind != Nk.N_EXPR_INT)
            {
                fail(c, pat, (char*)"range pattern bounds must be integers");
                return false;
            }
            TyInfo t;
            if (sv.ty.set) { t = sv.ty; }
            else { t = ty_default(); }
            Val lov = val_lit(lon.p.ival, t, lon.p.width != 0);
            Val hiv = val_lit(hin.p.ival, t, hin.p.width != 0);
            Val ge = emit_cmp(c, (int)Tk.TOKEN_GTEQ, sv, lov, null, pat);
            if (c.err != null) { return false; }
            Val le;
            if ((pat.flags & pfront_core::NF_INCLUSIVE) != 0)
            {
                le = emit_cmp(c, (int)Tk.TOKEN_LTEQ, sv, hiv, null, pat);
            }
            else
            {
                le = emit_cmp(c, (int)Tk.TOKEN_LT, sv, hiv, null, pat);
            }
            if (c.err != null) { return false; }
            char[160] gs;
            char[160] ls2;
            val_str(&ge, &gs[0], 160);
            val_str(&le, &ls2[0], 160);
            char* nm = fresh(c, null);
            if (c.err != null) { return false; }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, nm);
            emit_s(c, " = mul(");
            emit_s(c, &gs[0]);
            emit_s(c, ", ");
            emit_s(c, &ls2[0]);
            emit_s(c, ");\n");
            *out = val_name(nm, ty_i1());
            return true;
        }
        case Nk.N_PAT_TUPLE:
        {
            // Irrefutable when every component is; a refutable component
            // is tested against its slot in the tuple's layout.
            if (pat.child_count == 0) { return false; }
            if (!sv.ty.set || sv.ty.agg == null)
            {
                fail(c, pat, (char*)"tuple pattern needs an aggregate scrutinee");
                return false;
            }
            AggInfo* ai = sv.ty.agg;
            bool have = false;
            Val acc;
            char[160] ss;
            val_str(&sv, &ss[0], 160);
            for (usz i = 0; i < pat.child_count && i < (usz)ai.n; i++)
            {
                Node* sub = pat.children[i];
                if (sub == null) { continue; }
                if (sub.kind == Nk.N_PAT_IDENT || sub.kind == Nk.N_PAT_WILDCARD) { continue; }
                char[32] ob;
                snprintf(&ob[0], 32, "%d", (int)ai.f[i].off);
                char* on = fresh(c, null);
                if (c.err != null) { return false; }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, on);
                emit_s(c, " = addr(");
                emit_s(c, &ss[0]);
                emit_s(c, ", ");
                emit_s(c, &ob[0]);
                emit_s(c, ":i64);\n");
                char* cn = fresh(c, null);
                if (c.err != null) { return false; }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, cn);
                emit_s(c, " = load(%");
                emit_s(c, on);
                emit_s(c, ") : ");
                emit_s(c, &ai.f[i].ty.air[0]);
                emit_s(c, ";\n");
                Val cv = val_name(cn, ai.f[i].ty);
                Val t;
                bool had = pat_test(c, sub, cv, &t);
                if (c.err != null) { return false; }
                if (!had) { continue; }
                if (!have) { acc = t; have = true; }
                else
                {
                    char[160] as;
                    char[160] bs;
                    val_str(&acc, &as[0], 160);
                    val_str(&t, &bs[0], 160);
                    char* mn = fresh(c, null);
                    if (c.err != null) { return false; }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, mn);
                    emit_s(c, " = mul(");
                    emit_s(c, &as[0]);
                    emit_s(c, ", ");
                    emit_s(c, &bs[0]);
                    emit_s(c, ");\n");
                    acc = val_name(mn, ty_i1());
                }
            }
            *out = acc;
            return have;
        }
        case Nk.N_PAT_STRUCT:
        {
            // A union pattern tests the tag (decision 4: tag + payload); a
            // struct pattern is irrefutable — the frontend already linted
            // unknown fields, and the binder handles the miss.
            TyInfo st = ty_unset();
            if (pat.type_ann != null) { ty_from_node(pat.type_ann, c, &st); }
            if (!st.set && sv.ty.set) { st = sv.ty; }
            AggInfo* ai = st.agg != null ? st.agg : (sv.ty.set ? sv.ty.agg : null);
            if (ai == null)
            {
                fail(c, pat, (char*)"struct pattern needs an aggregate scrutinee");
                return false;
            }
            if (!ai.un) { return false; }
            Node* pf = null;
            for (usz i = 0; i < pat.child_count; i++)
            {
                Node* f = pat.children[i];
                if (f != null && f.kind == Nk.N_PAT_FIELD) { pf = f; break; }
            }
            if (pf == null)
            {
                fail(c, pat, (char*)"tagged pattern names no variant");
                return false;
            }
            // The ordinal is the declaration's order: a tag-only variant
            // has no payload field in the layout, but it still has a tag.
            int ord = -1;
            if (ai.tag_w == 8 && ai.decl != null)
            {
                for (usz i = 0; i < ai.decl.child_count; i++)
                {
                    Node* v = ai.decl.children[i];
                    if (v != null && v.kind == Nk.N_DECL_VARIANT && v.name_id == pf.name_id)
                    {
                        long o;
                        if (variant_ord(v, &o)) { ord = (int)o; }
                        break;
                    }
                }
            }
            else
            {
                for (int k = 0; k < ai.n; k++)
                {
                    if (pf.name_id != 0 && ai.f[k].name_id == pf.name_id) { ord = k; break; }
                }
            }
            if (ord < 0)
            {
                fail(c, pat, (char*)"union pattern names no variant");
                return false;
            }
            int tw = ai.tag_w > 0 ? ai.tag_w : 4;
            TyInfo tt = tw == 8 ? ty_make((char*)"i64", 64, true)
                                : ty_make((char*)"i32", 32, true);
            char[160] ss;
            val_str(&sv, &ss[0], 160);
            char* tn = fresh(c, null);
            if (c.err != null) { return false; }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, tn);
            emit_s(c, " = addr(");
            emit_s(c, &ss[0]);
            emit_s(c, ", 0:i64);\n");
            char* tv = fresh(c, null);
            if (c.err != null) { return false; }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, tv);
            emit_s(c, " = load(%");
            emit_s(c, tn);
            emit_s(c, ") : ");
            emit_s(c, &tt.air[0]);
            emit_s(c, ";\n");
            *out = emit_cmp(c, (int)Tk.TOKEN_EQEQ, val_name(tv, tt),
                            val_lit((ulong)ord, tt, true), null, pat);
            return !c.err;
        }
        case Nk.N_PAT_OR:
        {
            Val acc;
            bool have = false;
            for (usz i = 0; i < pat.child_count; i++)
            {
                Node* alt = pat.children[i];
                if (alt.kind == Nk.N_PAT_IDENT || alt.kind == Nk.N_PAT_WILDCARD)
                {
                    fail(c, alt, (char*)"binding or-patterns are not yet lowered to AIR 4");
                    return false;
                }
                Val t;
                bool had = pat_test(c, alt, sv, &t);
                if (c.err != null) { return false; }
                if (!had)
                {
                    *out = val_lit(1, ty_i1(), true);
                    return true;
                }
                if (!have) { acc = t; have = true; }
                else
                {
                    Val na = emit_not_i1(c, acc, null);
                    Val nt = emit_not_i1(c, t, null);
                    if (c.err != null) { return false; }
                    char[160] as;
                    char[160] bs;
                    val_str(&na, &as[0], 160);
                    val_str(&nt, &bs[0], 160);
                    char* mn = fresh(c, null);
                    if (c.err != null) { return false; }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, mn);
                    emit_s(c, " = mul(");
                    emit_s(c, &as[0]);
                    emit_s(c, ", ");
                    emit_s(c, &bs[0]);
                    emit_s(c, ");\n");
                    acc = emit_not_i1(c, val_name(mn, ty_i1()), null);
                    if (c.err != null) { return false; }
                }
            }
            if (!have) { fail(c, pat, (char*)"empty or-pattern"); return false; }
            *out = acc;
            return true;
        }
        default:
            {
                char[200] tm;
                snprintf(&tm[0], 200, "pattern kind is not yet lowered to AIR 4: %s", pfront_core::kind_name(pat.kind));
                fail(c, pat, &tm[0]);
            }
            return false;
    }
}

fn void bind_pat_idents(Ctx* c, Node* pat, Val sv)
{
    if (pat.kind == Nk.N_PAT_IDENT)
    {
        char* src = c.names.text(pat.name_id);
        reg_var(c, src, sv);
        return;
    }
    // Or-pattern `A | B`: the arm body sees one binding per name, and the
    // source requires every alternative to bind the same names at the same
    // payload type.  The enum slot puts every variant's payload at the same
    // offset, so binding from each alternative in turn names the word that
    // the test that matched selected.
    if (pat.kind == Nk.N_PAT_OR)
    {
        for (usz i = 0; i < pat.child_count; i++)
        {
            Node* alt = pat.children[i];
            if (alt == null) { continue; }
            if (alt.kind == Nk.N_PAT_IDENT || alt.kind == Nk.N_PAT_WILDCARD) { continue; }
            bind_pat_idents(c, alt, sv);
            if (c.err != null) { return; }
        }
        return;
    }
    // Constructor pattern — the value is already the payload (newtype ctor
    // lowering unwraps), so bind the payload pattern against it directly.
    if (pat.kind == Nk.N_PAT_VARIANT)
    {
        if (pat.child_count <= 1) { return; }
        if (sv.ty.set && sv.ty.agg != null)
        {
            // A payload enum's slot: project the active variant's payload
            // (one word, or a packed multi-word region) and bind against it.
            Node* pn0 = pat.children[0];
            Node* vd = pn0 != null ? pn0.resolved : null;
            if (vd == null || vd.kind != Nk.N_DECL_VARIANT) { vd = pat.resolved; }
            int fi = -1;
            if (vd != null)
            {
                AggInfo* ai = sv.ty.agg;
                for (int k = 0; k < ai.n; k++)
                {
                    if (ai.f[k].name_id == vd.name_id) { fi = k; break; }
                }
                if (fi < 0 && ai.decl != null)
                {
                    // Fall back to the declaration's variant name match.
                    for (int k = 0; k < ai.n; k++)
                    {
                        if (vd.name_id != 0 && ai.f[k].name_id == vd.name_id) { fi = k; break; }
                    }
                }
            }
            if (fi < 0) { return; } // tag-only variant: nothing to bind
            AggField* af = &sv.ty.agg.f[fi];
            char[160] ss;
            val_str(&sv, &ss[0], 160);
            if (af.ty.agg != null)
            {
                // Multi-word payload region: each child takes its word.
                AggInfo* pa = af.ty.agg;
                for (usz i = 1; i < pat.child_count && (i - 1) < (usz)pa.n; i++)
                {
                    Node* sub = pat.children[i];
                    if (sub == null) { continue; }
                    char[32] ob;
                    snprintf(&ob[0], 32, "%d", (int)(af.off + pa.f[i - 1].off));
                    char* on = fresh(c, null);
                    if (c.err != null) { return; }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, on);
                    emit_s(c, " = addr(");
                    emit_s(c, &ss[0]);
                    emit_s(c, ", ");
                    emit_s(c, &ob[0]);
                    emit_s(c, ":i64);\n");
                    char* cn = fresh(c, null);
                    if (c.err != null) { return; }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, cn);
                    emit_s(c, " = load(%");
                    emit_s(c, on);
                    emit_s(c, ") : ");
                    emit_s(c, &pa.f[i - 1].ty.air[0]);
                    emit_s(c, ";\n");
                    bind_pat_idents(c, sub, val_name(cn, pa.f[i - 1].ty));
                    if (c.err != null) { return; }
                }
                return;
            }
            // Single-word payload.
            char[32] ob;
            snprintf(&ob[0], 32, "%d", (int)af.off);
            char* on = fresh(c, null);
            if (c.err != null) { return; }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, on);
            emit_s(c, " = addr(");
            emit_s(c, &ss[0]);
            emit_s(c, ", ");
            emit_s(c, &ob[0]);
            emit_s(c, ":i64);\n");
            char* cn = fresh(c, null);
            if (c.err != null) { return; }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, cn);
            emit_s(c, " = load(%");
            emit_s(c, on);
            emit_s(c, ") : ");
            emit_s(c, &af.ty.air[0]);
            emit_s(c, ";\n");
            Val pv = val_name(cn, af.ty);
            for (usz i = 1; i < pat.child_count; i++)
            {
                Node* sub = pat.children[i];
                if (sub != null) { bind_pat_idents(c, sub, pv); }
                if (c.err != null) { return; }
            }
            return;
        }
        // A newtype's parameter value IS its payload: bind directly.
        Node* pres0 = pat.resolved;
        if (pres0 == null && pat.child_count > 0 && pat.children[0] != null)
        {
            pres0 = pat.children[0].resolved;
        }
        if (pres0 != null && pres0.kind == Nk.N_DECL_NEWTYPE)
        {
            for (usz i = 1; i < pat.child_count; i++)
            {
                Node* k = pat.children[i];
                if (k != null && k.kind == Nk.N_PAT_IDENT) { bind_pat_idents(c, k, sv); }
            }
            return;
        }
        // A tag-only enum's scrutinee carries no payload: the arm is dead
        // when the tag differs, so bind the payload names to zero rather
        // than to the tag itself (keeps the dead branch well-typed).
        for (usz i = 1; i < pat.child_count; i++)
        {
            Node* k = pat.children[i];
            if (k != null && k.kind == Nk.N_PAT_IDENT)
            {
                char* src = c.names.text(k.name_id);
                if (src != null) { reg_var(c, src, val_lit(0, ty_default(), false)); }
            }
        }
        return;
    }
    if (pat.kind == Nk.N_PAT_TUPLE)
    {
        if (!sv.ty.set || sv.ty.agg == null) { return; }
        AggInfo* ai = sv.ty.agg;
        char[160] ss;
        val_str(&sv, &ss[0], 160);
        for (usz i = 0; i < pat.child_count && i < (usz)ai.n; i++)
        {
            Node* sub = pat.children[i];
            if (sub == null) { continue; }
            char[32] ob;
            snprintf(&ob[0], 32, "%d", (int)ai.f[i].off);
            char* on = fresh(c, null);
            if (c.err != null) { return; }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, on);
            emit_s(c, " = addr(");
            emit_s(c, &ss[0]);
            emit_s(c, ", ");
            emit_s(c, &ob[0]);
            emit_s(c, ":i64);\n");
            char* cn = fresh(c, null);
            if (c.err != null) { return; }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, cn);
            emit_s(c, " = load(%");
            emit_s(c, on);
            emit_s(c, ") : ");
            emit_s(c, &ai.f[i].ty.air[0]);
            emit_s(c, ";\n");
            bind_pat_idents(c, sub, val_name(cn, ai.f[i].ty));
            if (c.err != null) { return; }
        }
        return;
    }
    if (pat.kind == Nk.N_PAT_STRUCT)
    {
        TyInfo st = ty_unset();
        if (pat.type_ann != null) { ty_from_node(pat.type_ann, c, &st); }
        if (!st.set && sv.ty.set) { st = sv.ty; }
        AggInfo* ai = st.agg != null ? st.agg : (sv.ty.set ? sv.ty.agg : null);
        if (ai == null) { return; }
        char[160] ss;
        val_str(&sv, &ss[0], 160);
        for (usz i = 0; i < pat.child_count; i++)
        {
            Node* f = pat.children[i];
            if (f == null || f.kind != Nk.N_PAT_FIELD) { continue; }
            Node* sub = f.child_count > 0 ? f.children[0] : null;
            int fi = -1;
            for (int k = 0; k < ai.n; k++)
            {
                if (f.name_id != 0 && ai.f[k].name_id == f.name_id) { fi = k; break; }
            }
            if (fi < 0)
            {
                // The frontend linted the unknown field; bind the name to
                // the zero of the default type so the body still lowers.
                if (sub != null && sub.kind == Nk.N_PAT_IDENT)
                {
                    char* src = c.names.text(sub.name_id);
                    if (src != null) { reg_var(c, src, val_lit(0, ty_default(), false)); }
                }
                continue;
            }
            char[32] ob;
            snprintf(&ob[0], 32, "%d", (int)ai.f[fi].off);
            char* on = fresh(c, null);
            if (c.err != null) { return; }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, on);
            emit_s(c, " = addr(");
            emit_s(c, &ss[0]);
            emit_s(c, ", ");
            emit_s(c, &ob[0]);
            emit_s(c, ":i64);\n");
            char* cn = fresh(c, null);
            if (c.err != null) { return; }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, cn);
            emit_s(c, " = load(%");
            emit_s(c, on);
            emit_s(c, ") : ");
            emit_s(c, &ai.f[fi].ty.air[0]);
            emit_s(c, ";\n");
            if (sub != null) { bind_pat_idents(c, sub, val_name(cn, ai.f[fi].ty)); }
            if (c.err != null) { return; }
        }
        return;
    }
}

// ── dense match dispatch ────────────────────────────────────────────────────

// The single integer a pattern pins the scrutinee to, when it pins exactly one.
fn bool pat_pin(Node* pat, long* out)
{
    if (pat == null || pat.kind != Nk.N_PAT_LITERAL || pat.child_count < 1) { return false; }
    Node* lit = pat.children[0];
    if (lit == null) { return false; }
    if (lit.kind != Nk.N_EXPR_INT && lit.kind != Nk.N_EXPR_CHAR) { return false; }
    // A width-annotated literal (`5u8`) converts the comparison; that is a
    // typed test, not a dense ordinal, so it keeps the linear chain.
    if (lit.p.width != 0) { return false; }
    *out = (long)lit.p.ival;
    return true;
}

// C9: a run of arms pinned to the consecutive values base..base+n-1 does not
// need one equality test per arm — the value IS the arm ordinal, so a balanced
// binary search reaches the arm in ceil(log2 n) compares (3 for 8 arms instead
// of up to 8) and costs n-1 splits instead of n equalities.
//
// Only a guard-free run of untyped integer/char literal arms qualifies: ranges,
// guards, wildcards and variant patterns do not name one value each, so they
// are not part of the run. A run only ever becomes a PREFIX of the search:
// the arms before it must be exactly the values it claims (so the run's
// ordinals really are the values), and the arms after it — a `_` default, a
// range, anything — stay on the linear chain in the search's miss branch. That
// keeps first-match-wins intact: values inside the span can only match the run
// (each is one arm's exact value), and everything else falls through.
fn int match_dense_run(Node* m, long* base)
{
    if (m == null || m.child_count < 5) { return 0; } // scrutinee + 4 arms
    int count = (int)m.child_count - 1;
    long first = 0;
    int n = 0;
    for (int i = 0; i < count; i++)
    {
        Node* arm = m.children[i + 1];
        if (arm == null || arm.kind != Nk.N_MATCH_ARM || arm.child_count != 2) { break; }
        long v;
        if (!pat_pin(arm.children[0], &v)) { break; }
        if (n == 0) { first = v; }
        else if (v != first + (long)n) { break; }
        n++;
    }
    if (n < 4) { return 0; }
    *base = first;
    return n;
}

// The search proper: `%off` is `sv - base`, already known to be < n, so the
// leaves below are the arms and no bound test is needed anywhere.
fn void emit_dense_search(Ctx* c, Node* m, int i, int j, char* off, TyInfo t, Dest d)
{
    if (c.err != null) { return; }
    if (j - i == 1)
    {
        Node* arm = m.children[i + 1];
        region_push(c);
        if (c.err != null) { region_pop(c); return; }
        emit_end(c, arm.children[1], d);
        region_pop(c);
        return;
    }
    int mid = i + (j - i) / 2;
    Val piv = val_lit((ulong)mid, t, true);
    Val split = emit_cmp(c, (int)Tk.TOKEN_LT, val_name(off, t), piv, null, m.children[mid + 1]);
    if (c.err != null) { return; }
    char[160] ss;
    val_str(&split, &ss[0], 160);
    emit_indent(c);
    emit_s(c, "if ");
    emit_s(c, &ss[0]);
    emit_s(c, " {\n");
    c.depth++;
    emit_dense_search(c, m, i, mid, off, t, d);
    c.depth--;
    emit_indent(c);
    emit_s(c, "} else {\n");
    c.depth++;
    emit_dense_search(c, m, mid, j, off, t, d);
    c.depth--;
    emit_indent(c);
    emit_s(c, "}\n");
    c.terminated = true;
}

fn void emit_match_dense(Ctx* c, Node* m, int n, long base, Val sv, Dest d)
{
    if (c.err != null) { return; }
    int count = (int)m.child_count - 1;
    TyInfo t = sv.ty.set ? sv.ty : ty_default();
    Val basev = val_lit((ulong)base, t, true);
    Val nv = val_lit((ulong)n, t, true);
    char[160] svs;
    char[160] bs;
    char[160] ns;
    val_str(&sv, &svs[0], 160);
    val_str(&basev, &bs[0], 160);
    val_str(&nv, &ns[0], 160);
    char* off = fresh(c, null);
    if (c.err != null) { return; }
    char* in = fresh(c, null);
    if (c.err != null) { return; }
    // One span test replaces every out-of-range arm test: `ult` on the offset
    // is false for values below base (the subtraction wraps to a huge width
    // value) and for values above the last arm.
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, off);
    emit_s(c, " = sub(");
    emit_s(c, &svs[0]);
    emit_s(c, ", ");
    emit_s(c, &bs[0]);
    emit_s(c, ");\n");
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, in);
    emit_s(c, " = ult(%");
    emit_s(c, off);
    emit_s(c, ", ");
    emit_s(c, &ns[0]);
    emit_s(c, ");\n");
    emit_indent(c);
    emit_s(c, "if %");
    emit_s(c, in);
    emit_s(c, " {\n");
    c.depth++;
    emit_dense_search(c, m, 0, n, off, t, d);
    c.depth--;
    emit_indent(c);
    emit_s(c, "} else {\n");
    c.depth++;
    if (n == count)
    {
        emit_line(c, "trap;");
    }
    else
    {
        emit_match_arms(c, m, n, sv, d);
    }
    c.depth--;
    emit_indent(c);
    emit_s(c, "}\n");
    c.terminated = true;
}

// ── match ───────────────────────────────────────────────────────────────────

fn void emit_match_arms(Ctx* c, Node* m, int idx, Val sv, Dest d)
{
    if (c.err != null) { return; }
    if (idx == 0)
    {
        long base;
        int dense_n = match_dense_run(m, &base);
        if (dense_n != 0)
        {
            emit_match_dense(c, m, dense_n, base, sv, d);
            return;
        }
    }
    int count = (int)m.child_count - 1;
    if (idx >= count)
    {
        emit_line(c, "trap;");
        c.terminated = true;
        return;
    }
    Node* arm = m.children[idx + 1];
    if (arm.kind != Nk.N_MATCH_ARM || arm.child_count < 2)
    {
        fail(c, arm, (char*)"unsupported match arm shape");
        return;
    }
    Node* pat = arm.children[0];
    Node* guard = null;
    Node* body = arm.children[arm.child_count - 1];
    if (arm.child_count >= 3 && arm.children[1].kind == Nk.N_GUARD)
    {
        guard = arm.children[1];
        body = arm.children[2];
    }

    region_push(c);
    if (c.err != null) { region_pop(c); return; }

    Val test;
    bool has_test = pat_test(c, pat, sv, &test);
    if (c.err != null) { region_pop(c); return; }

    if (!has_test)
    {
        bind_pat_idents(c, pat, sv);
        if (guard == null)
        {
            emit_end(c, body, d);
            region_pop(c);
            return;
        }
        Val g = lower_val(c, guard.children[0], null, null);
        if (c.err != null) { region_pop(c); return; }
        if (g.ty.set && !same(&g.ty.air[0], "i1")) { g = emit_ne0(c, g, null); }
        else if (!g.ty.set) { g.ty = ty_i1(); }
        if (c.err != null) { region_pop(c); return; }
        char[160] gs;
        val_str(&g, &gs[0], 160);
        emit_indent(c);
        emit_s(c, "if ");
        emit_s(c, &gs[0]);
        emit_s(c, " {\n");
        c.depth++;
        {
            int rn_g = c.region_n;
            region_push(c);
            emit_end(c, body, d);
            if (c.region_n > rn_g) { region_pop(c); }
        }
        c.depth--;
        emit_indent(c);
        emit_s(c, "} else {\n");
        c.depth++;
        emit_match_arms(c, m, idx + 1, sv, d);
        c.depth--;
        emit_indent(c);
        emit_s(c, "}\n");
        region_pop(c);
        return;
    }

    char[160] ts;
    val_str(&test, &ts[0], 160);
    emit_indent(c);
    emit_s(c, "if ");
    emit_s(c, &ts[0]);
    emit_s(c, " {\n");
    c.depth++;
    {
    int rn_m = c.region_n;
    region_push(c);
    bind_pat_idents(c, pat, sv);
    if (guard != null)
    {
        Val g = lower_val(c, guard.children[0], null, null);
        if (c.err != null)
        {
            c.depth--;
            emit_indent(c);
            emit_s(c, "} else {\n");
            c.depth--;
            emit_indent(c);
            emit_s(c, "}\n");
            region_pop(c);
            return;
        }
        if (g.ty.set && !same(&g.ty.air[0], "i1")) { g = emit_ne0(c, g, null); }
        else if (!g.ty.set) { g.ty = ty_i1(); }
        char[160] gs;
        val_str(&g, &gs[0], 160);
        emit_indent(c);
        emit_s(c, "if ");
        emit_s(c, &gs[0]);
        emit_s(c, " {\n");
        c.depth++;
        {
            int rn_g = c.region_n;
            region_push(c);
            emit_end(c, body, d);
            if (c.region_n > rn_g) { region_pop(c); }
        }
        c.depth--;
        emit_indent(c);
        emit_s(c, "} else {\n");
        c.depth++;
        emit_match_arms(c, m, idx + 1, sv, d);
        c.depth--;
        emit_indent(c);
        emit_s(c, "}\n");
        c.depth--;
        emit_indent(c);
        emit_s(c, "} else {\n");
        c.depth++;
        emit_match_arms(c, m, idx + 1, sv, d);
        c.depth--;
        emit_indent(c);
        emit_s(c, "}\n");
        region_pop(c);
        return;
    }
    emit_end(c, body, d);
    if (c.region_n > rn_m) { region_pop(c); }
    }
    c.depth--;
    emit_indent(c);
    emit_s(c, "} else {\n");
    c.depth++;
    emit_match_arms(c, m, idx + 1, sv, d);
    c.depth--;
    emit_indent(c);
    emit_s(c, "}\n");
    region_pop(c);
}

// ── loops ───────────────────────────────────────────────────────────────────

// Emit `jump ^head(current values of p_src..., [phase:i1])`.
// Coerce every argument first: a conversion — or a decision-2 trap-join
// for a mismatched carry — emits into the stream, and that must land
// BEFORE `jump ^head(`, never inside its argument list (the same rule
// emit_edge follows for join jumps). `phase < 0` omits the bit (plain
// while); do-while passes 1 for the body and 0 for the condition.
fn void emit_loop_args(Ctx* c, LoopEnt* lp, Node* at, int phase)
{
    char[65][160] pieces; // nparams = carries(<=64) + the binder/index
    for (int i = 0; i < lp.nparams; i++)
    {
        Val* cv = lookup_var(c, lp.p_src[i]);
        if (cv == null) { fail(c, at, (char*)"loop variable left scope"); return; }
        Val ev = *cv;
        if (!coerce(c, &ev, lp.p_ty[i], at)) { return; }
        val_str(&ev, &pieces[i][0], 160);
    }
    emit_indent(c);
    emit_s(c, "jump ^");
    emit_s(c, &lp.head[0]);
    emit_s(c, "(");
    for (int i = 0; i < lp.nparams; i++)
    {
        if (i > 0) { emit_s(c, ", "); }
        emit_s(c, &pieces[i][0]);
    }
    if (phase >= 0)
    {
        if (lp.nparams > 0) { emit_s(c, ", "); }
        emit_s(c, phase != 0 ? "1:i1" : "0:i1");
    }
    emit_s(c, ");\n");
}

fn void emit_head_jump(Ctx* c, LoopEnt* lp, Node* at, int phase)
{
    emit_loop_args(c, lp, at, phase);
}

// while / do-while. `d` is where the loop exits (break targets it too).
fn void emit_while(Ctx* c, Node* e, Dest d)
{
    if (c.braces >= 4096) { fail(c, e, (char*)"control flow nests too deeply for AIR 4"); return; }
    if (e.child_count < 2) { fail(c, e, (char*)"malformed while"); return; }
    Node* cond = e.children[0];
    Node* body = e.children[1];
    bool posttest = (e.flags & pfront_core::NF_POSTTEST) != 0;

    char*[64] carry;
    int carry_n = 0;
    collect_assigned(c, e, &carry[0], &carry_n, 64);
    if (c.err != null) { return; }

    char* head = fresh_prefixed(c, "air4_loop_", &c.label_n);
    if (c.err != null) { return; }

    // Allocate carry parameter names up front so header and edges agree.
    char*[64] pnames;
    TyInfo[64] ptys;
    for (int i = 0; i < carry_n; i++)
    {
        Val* cv = lookup_var(c, carry[i]);
        if (cv == null) { fail(c, e, (char*)"loop carry left scope"); return; }
        ptys[i] = edge_ty(c, cv.ty);
        pnames[i] = fresh(c, carry[i]);
        if (c.err != null) { return; }
    }
    // C16: a do-while is emitted ROTATED. Its head block runs the body and
    // ends in a latch join that re-tests the condition and jumps back to the
    // head, so an iteration pays one branch (the condition). The old shape
    // carried a phase bit through the loop and paid two branches per
    // iteration — the phase test, then the condition — to save one block.
    // The latch is entered by the body's fall-through and by `continue`,
    // which is exactly what the phase bit meant (re-test before the next
    // iteration). A latch with a single entry is threaded away by the
    // optimizer's cut elimination, which leaves the canonical rotated loop.

    emit_indent(c);
    emit_s(c, "join ^");
    emit_s(c, head);
    emit_s(c, "(");
    for (int i = 0; i < carry_n; i++)
    {
        if (i > 0) { emit_s(c, ", "); }
        emit_s(c, "%");
        emit_s(c, pnames[i]);
        emit_s(c, ": ");
        emit_s(c, &ptys[i].air[0]);
    }
    emit_s(c, ") {\n");
    c.depth++;

    region_push(c);
    if (c.err != null) { c.depth--; region_pop(c); return; }
    for (int i = 0; i < carry_n; i++) { reg_var(c, carry[i], val_name(pnames[i], ptys[i])); }
    if (c.err != null) { c.depth--; region_pop(c); return; }

    if (c.loop_n >= MAX_LOOPS) { fail(c, e, (char*)"loops nested too deeply"); c.depth--; region_pop(c); return; }
    int lidx = c.loop_n;
    c.loop_n++;
    LoopEnt* lp = &c.loops[lidx];
    copy_str(&lp.head[0], 96, head);
    lp.exit = d;
    lp.nparams = carry_n;
    lp.has_binder = false;
    lp.has_latch = false; // set below, once the latch join has an index
    for (int i = 0; i < carry_n; i++)
    {
        lp.p_src[i] = carry[i];
        Val* cv = lookup_var(c, carry[i]);
        lp.p_ty[i] = edge_ty(c, cv != null ? cv.ty : ty_unset());
    }

    if (!posttest)
    {
        Val cv = lower_val(c, cond, peek_prefixed(c, "air4_cond_", &c.cond_n), null);
        if (c.err != null) { c.depth--; region_pop(c); return; }
        if (cv.ty.set && !same(&cv.ty.air[0], "i1")) { cv = emit_ne0(c, cv, null); }
        else if (!cv.ty.set) { cv.ty = ty_i1(); }
        if (c.err != null) { c.depth--; region_pop(c); return; }
        char[160] cs;
        val_str(&cv, &cs[0], 160);
        emit_indent(c);
        emit_s(c, "if ");
        emit_s(c, &cs[0]);
        emit_s(c, " {\n");
        c.depth++;
        {
            int rn_w = c.region_n;
            region_push(c);
            emit_end(c, body, dest_loop(lidx));
            if (c.region_n > rn_w) { region_pop(c); }
        }
        c.depth--;
        emit_indent(c);
        emit_s(c, "} else {\n");
        c.depth++;
        emit_unit_to(c, d, e);
        c.depth--;
        emit_indent(c);
        emit_s(c, "}\n");
    }
    else
    {
        // Rotated do-while: the head block holds one command, the latch join.
        // Its entry block is the body; its body is the condition, which jumps
        // back to the head or leaves. `continue` targets the same latch
        // (lp.has_latch) — that is what the phase bit used to encode, minus
        // the extra branch every iteration paid for it.
        //
        // The latch carries the values the body assigns, and open_join rebinds
        // them for the continuation: a condition that read the head's
        // parameters instead would test the value from BEFORE the body ran
        // (`do { x = x - 1 } while x > 0` is not `while x > 0` over the old x).
        // open_join claims c.join_n as its index, so it is known in advance.
        lp.has_latch = true;
        lp.latch_join = c.join_n;
        if (open_join_prefixed(c, body, null, false, ty_unset(), (char*)"air4_latch_") !=
            lp.latch_join)
        {
            if (c.err == null) { fail(c, e, (char*)"latch join went missing"); }
            lp.has_latch = false;
            c.depth--;
            region_pop(c);
            return;
        }
        {
            Val cv = lower_val(c, cond, peek_prefixed(c, "air4_cond_", &c.cond_n), null);
            if (c.err != null) { c.depth--; region_pop(c); return; }
            if (cv.ty.set && !same(&cv.ty.air[0], "i1")) { cv = emit_ne0(c, cv, null); }
            else if (!cv.ty.set) { cv.ty = ty_i1(); }
            if (c.err != null) { c.depth--; region_pop(c); return; }
            char[160] cs;
            val_str(&cv, &cs[0], 160);
            emit_indent(c);
            emit_s(c, "if ");
            emit_s(c, &cs[0]);
            emit_s(c, " {\n");
            c.depth++;
            emit_head_jump(c, lp, e, -1);
            c.depth--;
            emit_indent(c);
            emit_s(c, "} else {\n");
            c.depth++;
            emit_unit_to(c, d, e);
            c.depth--;
            emit_indent(c);
            emit_s(c, "}\n");
        }
        c.depth--;
    }

    region_pop(c);
    c.depth--;
    emit_indent(c);
    emit_s(c, "}\n");
    emit_indent(c);
    emit_s(c, "in {\n");
    c.depth++;
    // Initial edge: current outer values of the carried variables. A
    // do-while enters its head like any other loop — the body runs first
    // because the head block IS the body.
    emit_loop_args(c, lp, e, -1);
    c.depth--;
    emit_indent(c);
    emit_s(c, "}\n");
}

// for i in lo..hi { body }  (..= inclusive)
fn void emit_for(Ctx* c, Node* e, Dest d)
{
    if (c.braces >= 4096) { fail(c, e, (char*)"control flow nests too deeply for AIR 4"); return; }
    if (e.child_count < 3) { fail(c, e, (char*)"malformed for"); return; }
    Node* pat = e.children[0];
    Node* range = e.children[1];
    Node* body = e.children[2];
    if (pat.kind != Nk.N_PAT_IDENT) { fail(c, pat, (char*)"for binder must be a plain name"); return; }
    // `for x in iterable` over an array / slice / string walks elements
    // (decision 8); any other non-range iterable is a runtime type error.
    int iter_kind = 0;
    TyInfo iter_ty = ty_unset();
    if (range.kind != Nk.N_EXPR_RANGE || range.child_count < 2)
    {
        if (agg_probe(c, range, &iter_ty) && iter_ty.agg != null)
        {
            if (iter_ty.agg.arr) { iter_kind = 1; }
            else if (is_slice_ai(c, iter_ty.agg)) { iter_kind = 2; }
            else if (is_str_ai(c, iter_ty.agg)) { iter_kind = 3; }
        }
        if (iter_kind == 0)
        {
            open_trap(c, e);
            if (c.err != null) { return; }
            emit_indent(c);
            emit_s(c, "trap;\n");
            return;
        }
    }
    char* binder = c.names.text(pat.name_id);
    if (binder == null || !global_name(binder)) { fail(c, pat, (char*)"unsupported for binder"); return; }

    char*[64] carry;
    int carry_n = 0;
    collect_assigned(c, e, &carry[0], &carry_n, 64);
    if (c.err != null) { return; }

    TyInfo i64t8 = ty_make((char*)"i64", 64, true);
    Val lo = val_lit(0, i64t8, true);
    Val hi = val_lit(0, i64t8, true);
    Val it_base = val_lit(0, i64t8, true);
    TyInfo it_elem = ty_unset();
    long it_es = 1;
    if (iter_kind == 0)
    {
        lo = lower_val(c, range.children[0], fresh_prefixed(c, "air4_flo_", &c.label_n), null);
        if (c.err != null) { return; }
        TyInfo lo_ty = lo.ty;
        hi = lower_val(c, range.children[1], fresh_prefixed(c, "air4_fhi_", &c.label_n), lo_ty.set ? &lo_ty : null);
        if (c.err != null) { return; }
    }
    else
    {
        // Loop-invariant bounds: 0 .. count (array) or 0 .. len (slice /
        // string, loaded from the {ptr, len} slot).
        lo = val_lit(0, i64t8, true);
        Val bv = lower_val(c, range, null, null);
        if (c.err != null) { return; }
        if (iter_kind == 1)
        {
            AggInfo* ai = iter_ty.agg;
            it_elem = ai.f[0].ty;
            if (ai.cnt > 0 && ai.size > 0) { it_es = ai.size / ai.cnt; }
            else if (it_elem.set && it_elem.agg != null) { it_es = it_elem.agg.size; }
            else if (it_elem.set && it_elem.width > 0) { it_es = (long)(it_elem.width + 7) / 8; }
            hi = val_lit((ulong)ai.cnt, i64t8, true);
            it_base = bv;
        }
        else
        {
            it_elem = iter_kind == 3 ? ty_make((char*)"i8", 8, false) : ty_ptr_elem_of(&bv.ty);
            if (!it_elem.set || (it_elem.width == 0 && it_elem.agg == null)) { it_elem = iter_kind == 3 ? ty_make((char*)"i8", 8, false) : ty_make((char*)"i8", 8, true); }
            if (it_elem.agg != null) { it_es = it_elem.agg.size; }
            else if (it_elem.width > 0) { it_es = (long)(it_elem.width + 7) / 8; }
            char[160] bvs;
            val_str(&bv, &bvs[0], 160);
            char* d0 = fresh(c, null);
            if (c.err != null) { return; }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, d0);
            emit_s(c, " = addr(");
            emit_s(c, &bvs[0]);
            emit_s(c, ", 0:i64);\n");
            char* dv = fresh(c, null);
            if (c.err != null) { return; }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, dv);
            emit_s(c, " = load(%");
            emit_s(c, d0);
            emit_s(c, ") : ptr;\n");
            it_base = val_name(dv, ty_ptr(c, it_elem));
            char* l0 = fresh(c, null);
            if (c.err != null) { return; }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, l0);
            emit_s(c, " = addr(");
            emit_s(c, &bvs[0]);
            emit_s(c, ", 8:i64);\n");
            char* lvn = fresh(c, null);
            if (c.err != null) { return; }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, lvn);
            emit_s(c, " = load(%");
            emit_s(c, l0);
            emit_s(c, ") : i64;\n");
            hi = val_name(lvn, i64t8);
        }
    }
    TyInfo it;
    if (!unify_vals(c, &lo, &hi, &it, range)) { return; }

    char* head = fresh_prefixed(c, "air4_loop_", &c.label_n);
    if (c.err != null) { return; }

    char*[64] pnames;
    TyInfo[64] ptys;
    char* bp;
    if (iter_kind != 0 && !name_taken(c, binder))
    {
        // The join parameter below is the loop INDEX while the source
        // binder names the ELEMENT bound inside the body. When the
        // binder's spelling is still free, fresh() hands it to the index
        // and the element's reg_var is then shadowed by the index's —
        // the binder reads back as the i64 index, and `p.x` over an
        // array-of-structs element refuses with no aggregate. Reserve
        // the element's name first so the index falls back to binder_1.
        mark_name(c, binder);
        if (c.err != null) { return; }
        bp = fresh(c, binder);
    }
    else
    {
        bp = fresh(c, binder);
    }
    if (c.err != null) { return; }
    for (int i = 0; i < carry_n; i++)
    {
        Val* cv = lookup_var(c, carry[i]);
        if (cv == null) { fail(c, e, (char*)"loop carry left scope"); return; }
        ptys[i] = edge_ty(c, cv.ty);
        pnames[i] = fresh(c, carry[i]);
        if (c.err != null) { return; }
    }

    emit_indent(c);
    emit_s(c, "join ^");
    emit_s(c, head);
    emit_s(c, "(");
    emit_s(c, "%");
    emit_s(c, bp);
    emit_s(c, ": ");
    emit_s(c, &it.air[0]);
    for (int i = 0; i < carry_n; i++)
    {
        emit_s(c, ", %");
        emit_s(c, pnames[i]);
        emit_s(c, ": ");
        emit_s(c, &ptys[i].air[0]);
    }
    emit_s(c, ") {\n");
    c.depth++;

    region_push(c);
    if (c.err != null) { c.depth--; region_pop(c); return; }
    if (iter_kind == 0)
    {
        reg_var(c, binder, val_name(bp, it));
    }
    else
    {
        // The source binder names the ELEMENT; the loop index stays in
        // %bp for the back-edge (the loop test keeps it in bounds).
        char[160] ibs;
        val_str(&it_base, &ibs[0], 160);
        char[160] bps;
        Val bpv = val_name(bp, it);
        val_str(&bpv, &bps[0], 160);
        char[160] eoffs;
        copy_str(&eoffs[0], 160, &bps[0]);
        if (it_es != 1)
        {
            char* mn = fresh(c, null);
            if (c.err != null) { c.depth--; region_pop(c); return; }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, mn);
            emit_s(c, " = mul(");
            emit_s(c, &bps[0]);
            emit_s(c, ", ");
            {
                char[32] cb;
                snprintf(&cb[0], 32, "%d:i64", (int)it_es);
                emit_s(c, &cb[0]);
            }
            emit_s(c, ");\n");
            eoffs[0] = 0;
            append_str(&eoffs[0], 160, "%");
            append_str(&eoffs[0], 160, mn);
        }
        char* el_a = fresh(c, null);
        if (c.err != null) { c.depth--; region_pop(c); return; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, el_a);
        emit_s(c, " = addr(");
        emit_s(c, &ibs[0]);
        emit_s(c, ", ");
        emit_s(c, &eoffs[0]);
        emit_s(c, ");\n");
        char* el_v = fresh(c, null);
        if (c.err != null) { c.depth--; region_pop(c); return; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, el_v);
        emit_s(c, " = load(%");
        emit_s(c, el_a);
        emit_s(c, ") : ");
        emit_s(c, &it_elem.air[0]);
        emit_s(c, ";\n");
        reg_var(c, binder, val_name(el_v, it_elem));
        // The back-edge pushes the index, not the element.
        reg_var(c, bp, val_name(bp, it));
    }
    for (int i = 0; i < carry_n; i++) { reg_var(c, carry[i], val_name(pnames[i], ptys[i])); }
    if (c.err != null) { c.depth--; region_pop(c); return; }

    if (c.loop_n >= MAX_LOOPS) { fail(c, e, (char*)"loops nested too deeply"); c.depth--; region_pop(c); return; }
    int lidx = c.loop_n;
    c.loop_n++;
    LoopEnt* lp = &c.loops[lidx];
    copy_str(&lp.head[0], 96, head);
    lp.exit = d;
    lp.nparams = carry_n + 1;
    lp.has_binder = true;
    // The loop table is flat in Ctx and reused across functions: a `for`
    // carries no latch, but a previous do-while's entry at the same index
    // would otherwise leak `has_latch` here and send `continue` to a join
    // this header does not declare.
    lp.has_latch = false;
    lp.p_ty[0] = edge_ty(c, it);
    lp.p_src[0] = iter_kind == 0 ? binder : bp;
    for (int i = 0; i < carry_n; i++)
    {
        lp.p_src[i + 1] = carry[i];
        Val* cv = lookup_var(c, carry[i]);
        lp.p_ty[i + 1] = edge_ty(c, cv != null ? cv.ty : ty_unset());
    }

    bool inclusive = (range.flags & pfront_core::NF_INCLUSIVE) != 0;
    Val bv = val_name(bp, it);
    Val test = emit_cmp(c, inclusive ? (int)Tk.TOKEN_LTEQ : (int)Tk.TOKEN_LT,
                        bv, hi, peek_prefixed(c, "air4_cond_", &c.cond_n), e);
    if (c.err != null) { c.depth--; region_pop(c); return; }
    char[160] ts;
    val_str(&test, &ts[0], 160);
    emit_indent(c);
    emit_s(c, "if ");
    emit_s(c, &ts[0]);
    emit_s(c, " {\n");
    c.depth++;
    {
        int rn_f = c.region_n;
        region_push(c);
        emit_end(c, body, dest_loop(lidx));
        if (c.region_n > rn_f) { region_pop(c); }
    }
    c.depth--;
    emit_indent(c);
    emit_s(c, "} else {\n");
    c.depth++;
    emit_unit_to(c, d, e);
    c.depth--;
    emit_indent(c);
    emit_s(c, "}\n");

    region_pop(c);
    c.depth--;
    emit_indent(c);
    emit_s(c, "}\n");
    emit_indent(c);
    emit_s(c, "in {\n");
    c.depth++;
    char[65][160] epieces; // index + carries(<=64)
    {
        Val ev = lo;
        if (!coerce(c, &ev, lp.p_ty[0], e)) { return; }
        val_str(&ev, &epieces[0][0], 160);
    }
    for (int i = 0; i < carry_n; i++)
    {
        Val* cv = lookup_var(c, carry[i]);
        if (cv == null) { fail(c, e, (char*)"loop carry left scope"); return; }
        Val ev = *cv;
        if (!coerce(c, &ev, lp.p_ty[i + 1], e)) { return; }
        val_str(&ev, &epieces[i + 1][0], 160);
    }
    // Coercions above may have opened a conversion or trap-join; the jump
    // text starts only once every argument is a plain string (the rule
    // emit_edge states for join jumps).
    emit_indent(c);
    emit_s(c, "jump ^");
    emit_s(c, head);
    emit_s(c, "(");
    for (int i = 0; i <= carry_n; i++)
    {
        if (i > 0) { emit_s(c, ", "); }
        emit_s(c, &epieces[i][0]);
    }
    emit_s(c, ");\n");
    c.depth--;
    emit_indent(c);
    emit_s(c, "}\n");
}

// loop { body } — exits only through break.
fn void emit_loop(Ctx* c, Node* e, Dest d)
{
    if (c.braces >= 4096) { fail(c, e, (char*)"control flow nests too deeply for AIR 4"); return; }
    Node* body = e.child_count >= 1 ? e.children[0] : null;
    if (body == null) { fail(c, e, (char*)"malformed loop"); return; }

    char*[64] carry;
    int carry_n = 0;
    collect_assigned(c, e, &carry[0], &carry_n, 64);
    if (c.err != null) { return; }

    char* head = fresh_prefixed(c, "air4_loop_", &c.label_n);
    if (c.err != null) { return; }

    char*[64] pnames;
    TyInfo[64] ptys;
    for (int i = 0; i < carry_n; i++)
    {
        Val* cv = lookup_var(c, carry[i]);
        if (cv == null) { fail(c, e, (char*)"loop carry left scope"); return; }
        ptys[i] = edge_ty(c, cv.ty);
        pnames[i] = fresh(c, carry[i]);
        if (c.err != null) { return; }
    }

    emit_indent(c);
    emit_s(c, "join ^");
    emit_s(c, head);
    emit_s(c, "(");
    for (int i = 0; i < carry_n; i++)
    {
        if (i > 0) { emit_s(c, ", "); }
        emit_s(c, "%");
        emit_s(c, pnames[i]);
        emit_s(c, ": ");
        emit_s(c, &ptys[i].air[0]);
    }
    emit_s(c, ") {\n");
    c.depth++;

    region_push(c);
    if (c.err != null) { c.depth--; region_pop(c); return; }
    for (int i = 0; i < carry_n; i++) { reg_var(c, carry[i], val_name(pnames[i], ptys[i])); }
    if (c.err != null) { c.depth--; region_pop(c); return; }

    if (c.loop_n >= MAX_LOOPS) { fail(c, e, (char*)"loops nested too deeply"); c.depth--; region_pop(c); return; }
    int lidx = c.loop_n;
    c.loop_n++;
    LoopEnt* lp = &c.loops[lidx];
    copy_str(&lp.head[0], 96, head);
    lp.exit = d;
    lp.nparams = carry_n;
    lp.has_binder = false;
    lp.has_latch = false;   // same flat-table reuse as emit_for
    for (int i = 0; i < carry_n; i++)
    {
        lp.p_src[i] = carry[i];
        Val* cv = lookup_var(c, carry[i]);
        lp.p_ty[i] = edge_ty(c, cv != null ? cv.ty : ty_unset());
    }

    emit_end(c, body, dest_loop(lidx));

    region_pop(c);
    c.depth--;
    emit_indent(c);
    emit_s(c, "}\n");
    emit_indent(c);
    emit_s(c, "in {\n");
    c.depth++;
    emit_indent(c);
    emit_s(c, "jump ^");
    emit_s(c, head);
    emit_s(c, "(");
    for (int i = 0; i < carry_n; i++)
    {
        Val* cv = lookup_var(c, carry[i]);
        if (cv == null) { fail(c, e, (char*)"loop carry left scope"); return; }
        if (i > 0) { emit_s(c, ", "); }
        Val ev = *cv;
        if (!coerce(c, &ev, lp.p_ty[i], e)) { return; }
        char[160] piece;
        val_str(&ev, &piece[0], 160);
        emit_s(c, &piece[0]);
    }
    emit_s(c, ");\n");
    c.depth--;
    emit_indent(c);
    emit_s(c, "}\n");
}

// 0 = linear statement, 1 = control flow needing a merge join when mid-block,
// 2 = terminator (return / break / continue / trap).
fn int classify(Node* n)
{
    if (n == null) { return 0; }
    switch (n.kind)
    {
        case Nk.N_STMT_RETURN:
        case Nk.N_STMT_BREAK:
        case Nk.N_STMT_CONTINUE:
        case Nk.N_EXPR_TRAP:
        case Nk.N_EXPR_UNREACHABLE:
            return 2;
        case Nk.N_EXPR_IF:
        case Nk.N_EXPR_MATCH:
        case Nk.N_EXPR_WHILE:
        case Nk.N_EXPR_FOR:
        case Nk.N_EXPR_LOOP:
        case Nk.N_EXPR_ASSERT:
        case Nk.N_BLOCK:
            return 1;
        default:
            return 0;
    }
}

// Lower a block's children. With tail=true the block ends by transferring to
// d; with tail=false (do-while bodies) it falls through.
fn void emit_block(Ctx* c, Node* block, Dest d, bool tail)
{
    if (c.err != null) { return; }
    if (c.braces >= 4096) { fail(c, block, (char*)"control flow nests too deeply for AIR 4"); return; }
    region_push(c);
    if (c.err != null) { return; }
    usz n = block.child_count;
    if (n == 0)
    {
        if (tail) { emit_unit_to(c, d, block); c.terminated = true; }
        bool t = c.terminated;
        region_pop(c);
        c.terminated = t;
        return;
    }
    for (usz i = 0; i < n; i++)
    {        if (c.err != null || c.terminated) { break; }
        Node* child = block.children[i];
        bool last = (i + 1 == n);
        int k = classify(child);
        if (k == 2)
        {
            emit_end(c, child, d);
        }
        else if (last && tail)
        {
            emit_end(c, child, d);
        }
        else if (k == 1)
        {
            // The merge join re-establishes the flow either way: with
            // tail=true it carries the block's value, with tail=false
            // (do-while bodies) it carries the assignments and the
            // fall-through continues inside the join.
            open_join(c, child, null, false, ty_unset());
        }
        else
        {
            emit_stmt(c, child);
        }
    }
    if (tail && !c.terminated && c.err == null)
    {
        emit_unit_to(c, d, block);
        c.terminated = true;
    }
    bool t = c.terminated;
    region_pop(c);
    c.terminated = t;
}

// C5 pre-scan: does `n` (under declaration `decl`) contain a direct
// self-call in tail position? Tail contexts are a block's last child, if
// arms, match-arm bodies and `return` operands; patterns, guards, loop
// bodies, operand positions and nested lambdas/defs are not tail and are
// not descended into. A false positive only costs a join that AIR's
// single-entry inlining rewrites away; a false negative keeps the call.
fn bool tail_self_call(Node* n, Node* decl, bool tail)
{
    if (n == null || n.kind == Nk.N_EXPR_LAMBDA) { return false; }
    if (n.kind == Nk.N_EXPR_CALL)
    {
        return tail && n.child_count >= 1 && n.children[0].resolved == decl;
    }
    switch (n.kind)
    {
        case Nk.N_BLOCK:
        {
            int cnt = (int)n.child_count;
            for (int i = 0; i + 1 < cnt; i++)
            {
                if (tail_self_call(n.children[i], decl, false)) { return true; }
            }
            return cnt > 0 && tail_self_call(n.children[cnt - 1], decl, tail);
        }
        case Nk.N_EXPR_IF:
        {
            if (n.child_count < 2) { return false; }
            if (tail_self_call(n.children[0], decl, false)) { return true; }
            for (usz i = 1; i < n.child_count; i++)
            {
                if (tail_self_call(n.children[i], decl, tail)) { return true; }
            }
            return false;
        }
        case Nk.N_EXPR_MATCH:
        {
            if (n.child_count < 2) { return false; }
            if (tail_self_call(n.children[0], decl, false)) { return true; }
            for (usz i = 1; i < n.child_count; i++)
            {
                Node* arm = n.children[i];
                if (arm.kind != Nk.N_MATCH_ARM || arm.child_count < 2) { continue; }
                if (tail_self_call(arm.children[arm.child_count - 1], decl, tail)) { return true; }
            }
            return false;
        }
        case Nk.N_STMT_RETURN:
            return n.child_count >= 1 && tail_self_call(n.children[0], decl, true);
        case Nk.N_STMT_EXPR:
            return n.child_count >= 1 && tail_self_call(n.children[0], decl, tail);
        case Nk.N_CLAUSE:
        {
            // `| pat [guard] -> body`: only the body is a tail context.
            if (n.child_count < 1) { return false; }
            return tail_self_call(n.children[n.child_count - 1], decl, tail);
        }
        case Nk.N_DECL_FN:
        {
            for (usz i = 0; i < n.child_count; i++)
            {
                Node* ch = n.children[i];
                if (ch.kind == Nk.N_DECL_TYPEPARAM || ch.kind == Nk.N_DOC) { continue; }
                if (tail_self_call(ch, decl, true)) { return true; }
            }
            return false;
        }
        default:
            return false;
    }
}

// C5: lower a direct self-call in tail position to `jump` back to the
// function's parameter join, turning the recursion into a loop. Returns
// true when the jump was emitted — the caller then skips the call edge;
// false falls through to the ordinary call lowering.
fn bool try_tail_self_jump(Ctx* c, Node* e)
{
    if (!c.tc_active || c.err != null || e == null) { return false; }
    if (e.kind != Nk.N_EXPR_CALL || e.child_count < 1) { return false; }
    if (c.fn_decl != c.tc_decl || e.children[0].resolved != c.tc_decl) { return false; }
    int nargs = (int)e.child_count - 1;
    if (nargs != c.tc_n) { return false; }
    char[MAX_PARAMS][160] pieces;
    for (int i = 0; i < nargs; i++)
    {
        TyInfo want = c.tc_ty[i];
        Node* an = e.children[i + 1];
        Val a = lower_val(c, an, null, want.set ? &want : null);
        if (c.err != null) { return true; } // lowering failed: err stands
        if (!coerce(c, &a, want, an)) { return true; }
        val_str(&a, &pieces[i][0], 160);
    }
    emit_indent(c);
    emit_s(c, "jump ^");
    emit_s(c, &c.tc_join[0]);
    emit_s(c, "(");
    for (int i = 0; i < nargs; i++)
    {
        if (i > 0) { emit_s(c, ", "); }
        emit_s(c, &pieces[i][0]);
    }
    emit_s(c, ");\n");
    c.terminated = true;
    return true;
}

// Emit `e` so that its value or termination reaches `d`.
fn void emit_end(Ctx* c, Node* e, Dest d)
{
    if (c.err != null || e == null) { return; }
    switch (e.kind)
    {
        case Nk.N_EXPR_INT:
        case Nk.N_EXPR_FLOAT:
        case Nk.N_EXPR_BOOL:
        case Nk.N_EXPR_CHAR:
        case Nk.N_EXPR_STRING:
        case Nk.N_EXPR_INTERP:
        case Nk.N_EXPR_LAMBDA:
        case Nk.N_EXPR_PERFORM:
        case Nk.N_EXPR_HANDLE:
        case Nk.N_EXPR_RESUME:
        case Nk.N_EXPR_UNIT:
        case Nk.N_EXPR_IDENT:
        case Nk.N_EXPR_TRANSMUTE:
        case Nk.N_EXPR_BINARY:
        case Nk.N_EXPR_UNARY:
        case Nk.N_EXPR_CALL:
        case Nk.N_EXPR_METHOD:
        case Nk.N_EXPR_CAST:
        case Nk.N_EXPR_ASSUME:
        case Nk.N_EXPR_UNCHECKED:
        case Nk.N_EXPR_UNSAFE:
        case Nk.N_EXPR_REF:
        case Nk.N_EXPR_DEREF:
        case Nk.N_EXPR_OFFSETOF:
        case Nk.N_EXPR_TUPLE:
        case Nk.N_EXPR_STRUCT_LIT:
        case Nk.N_EXPR_ARRAY:
        case Nk.N_EXPR_ALLOC:
        case Nk.N_EXPR_FREE:
        {
            // C5: a self-call reaching the function exit jumps back to
            // the parameter join instead of calling.
            if (d.is_done && try_tail_self_jump(c, e)) { return; }
            // A dereference of something positively known not to be a
            // pointer is undefined behaviour (the frontend warns at the
            // source location); AIR cuts the path with `trap`.
            Node* de = e.child_count > 0 ? e.children[0] : null;
            TyInfo dt = ty_unset();
            if (de != null)
            {
                Node* dty = expr_type_ann(de);
                if (dty != null) { ty_from_node(dty, c, &dt); }
                else if (de.kind == Nk.N_EXPR_IDENT) { dt = infer_ty(c, de); }
            }
            if (e.kind == Nk.N_EXPR_DEREF && de != null && dt.set && !same(&dt.air[0], "ptr"))
            {
                emit_line(c, "trap;");
                c.terminated = true;
                return;
            }
            TyInfo* rexp = null;
            if ((e.kind == Nk.N_EXPR_STRING || e.kind == Nk.N_EXPR_INTERP ||
                 e.kind == Nk.N_EXPR_LAMBDA ||
                 e.kind == Nk.N_EXPR_ARRAY ||
                 e.kind == Nk.N_EXPR_TUPLE) && c.res.set) { rexp = &c.res; }
            Val v = lower_val(c, e, null, rexp);
            if (c.err != null) { return; }
            emit_edge(c, v, d, e);
            c.terminated = true;
            return;
        }
        case Nk.N_EXPR_FIELD:
        {
            // A tail field access may cut an unknown-field miss with
            // `trap` instead of refusing: the frontend already linted the
            // miss, and no edge follows the terminator.
            c.field_tail = true;
            Val v = lower_val(c, e, null, null);
            c.field_tail = false;
            if (c.err != null) { return; }
            if (c.terminated) { return; }
            emit_edge(c, v, d, e);
            c.terminated = true;
            return;
        }
        case Nk.N_EXPR_WITH:
        {
            // `with r = resource <body>`: bind the resource and evaluate
            // the body with it in scope. The source spells any cleanup as
            // its own statements, so the lowering is a plain binding.
            if (e.child_count < 3) { fail(c, e, (char*)"malformed with"); return; }
            Node* wpat = e.children[0];
            Node* wres = e.children[1];
            Node* wbody = e.children[2];
            if (wpat.kind != Nk.N_PAT_IDENT) { fail(c, e, (char*)"unsupported with binder"); return; }
            char* wnm = c.names.text(wpat.name_id);
            if (wnm == null || !global_name(wnm)) { fail(c, e, (char*)"unsupported with binder"); return; }
            TyInfo wexp;
            TyInfo* wexpp = null;
            if (wpat.type_ann != null && ty_from_node(wpat.type_ann, c, &wexp) == 0) { wexpp = &wexp; }
            Val wv = lower_val(c, wres, wnm, wexpp);
            if (c.err != null) { return; }
            reg_var(c, wnm, wv);
            if (c.err != null) { return; }
            emit_end(c, wbody, d);
            return;
        }
        case Nk.N_EXPR_INDEX:
        case Nk.N_EXPR_SIZEOF:
        case Nk.N_EXPR_ALIGNOF:
        case Nk.N_EXPR_NULL:
        case Nk.N_EXPR_SYSCALL:
        case Nk.N_EXPR_FENCE:
        case Nk.N_EXPR_ATOMIC:
        case Nk.N_EXPR_QUOTE:
        case Nk.N_EXPR_SPLICE:
        case Nk.N_EXPR_EVAL:
        case Nk.N_EXPR_REIFY:
        case Nk.N_EXPR_COMPTIME:
        case Nk.N_DECL_FN:
        case Nk.N_EXPR_POISON:
        {
            Val v = lower_val(c, e, null, null);
            if (c.err != null) { return; }
            emit_edge(c, v, d, e);
            c.terminated = true;
            return;
        }
        case Nk.N_EXPR_IF:
        {
            if (c.braces >= 4096) { fail(c, e, (char*)"control flow nests too deeply for AIR 4"); return; }
            if (e.child_count < 2) { fail(c, e, (char*)"malformed if"); return; }
            Node* cond = e.children[0];
            Node* then_b = e.children[1];
            Node* else_b = e.child_count >= 3 ? e.children[2] : null;
            Val cv = lower_val(c, cond, peek_prefixed(c, "air4_cond_", &c.cond_n), null);
            if (c.err != null) { return; }
            if (cv.ty.set && !same(&cv.ty.air[0], "i1")) { cv = emit_ne0(c, cv, null); }
            else if (!cv.ty.set) { cv.ty = ty_i1(); }
            if (c.err != null) { return; }
            char[160] cs;
            val_str(&cv, &cs[0], 160);
            emit_indent(c);
            emit_s(c, "if ");
            emit_s(c, &cs[0]);
            emit_s(c, " {\n");
            c.depth++;
            {
                int rn_ifa = c.region_n;
                region_push(c);
                emit_end(c, then_b, d);
                if (c.region_n > rn_ifa) { region_pop(c); }
            }
            c.depth--;
            emit_indent(c);
            emit_s(c, "} else {\n");
            c.depth++;
            {
                int rn_ifb = c.region_n;
                region_push(c);
                if (else_b != null) { emit_end(c, else_b, d); }
                else { emit_unit_to(c, d, e); }
                if (c.region_n > rn_ifb) { region_pop(c); }
            }
            c.depth--;
            emit_indent(c);
            emit_s(c, "}\n");
            c.terminated = true;
            return;
        }
        case Nk.N_EXPR_MATCH:
        {
            if (e.child_count < 2) { fail(c, e, (char*)"malformed match"); return; }
            Val sv = lower_val(c, e.children[0], null, null);
            if (c.err != null) { return; }
            emit_match_arms(c, e, 0, sv, d);
            c.terminated = true;
            return;
        }
        case Nk.N_EXPR_WHILE:
            emit_while(c, e, d);
            c.terminated = true;
            return;
        case Nk.N_EXPR_FOR:
            emit_for(c, e, d);
            c.terminated = true;
            return;
        case Nk.N_EXPR_LOOP:
            emit_loop(c, e, d);
            c.terminated = true;
            return;
        case Nk.N_EXPR_ASSERT:
        {
            if (c.braces >= 4096) { fail(c, e, (char*)"control flow nests too deeply for AIR 4"); return; }
            if (e.child_count < 1) { fail(c, e, (char*)"malformed assert"); return; }
            Val cv = lower_val(c, e.children[0], peek_prefixed(c, "air4_cond_", &c.cond_n), null);
            if (c.err != null) { return; }
            if (cv.ty.set && !same(&cv.ty.air[0], "i1")) { cv = emit_ne0(c, cv, null); }
            else if (!cv.ty.set) { cv.ty = ty_i1(); }
            if (c.err != null) { return; }
            char[160] cs;
            val_str(&cv, &cs[0], 160);
            emit_indent(c);
            emit_s(c, "if ");
            emit_s(c, &cs[0]);
            emit_s(c, " {\n");
            c.depth++;
            emit_unit_to(c, d, e);
            c.depth--;
            emit_indent(c);
            emit_s(c, "} else {\n");
            c.depth++;
            emit_line(c, "trap;");
            c.depth--;
            emit_indent(c);
            emit_s(c, "}\n");
            c.terminated = true;
            return;
        }
        case Nk.N_EXPR_TRAP:
        case Nk.N_EXPR_UNREACHABLE:
            emit_line(c, "trap;");
            c.terminated = true;
            return;
        case Nk.N_BLOCK:
            emit_block(c, e, d, true);
            c.terminated = true;
            return;
        case Nk.N_STMT_EXPR:
            if (e.child_count < 1) { fail(c, e, (char*)"malformed statement"); return; }
            emit_end(c, e.children[0], d);
            return;
        case Nk.N_STMT_RETURN:
        {
            // C5: `return self(x)` is the same tail jump as a tail-expr call.
            if (e.child_count >= 1 && try_tail_self_jump(c, e.children[0]))
            { c.terminated = true; return; }
            if (e.child_count >= 1)
            {
                TyInfo rt = c.res;
                Val v = lower_val(c, e.children[0], null, rt.set ? &rt : null);
                if (c.err != null) { return; }
                emit_edge(c, v, dest_done(), e);
            }
            else
            {
                emit_unit_to(c, dest_done(), e);
            }
            c.terminated = true;
            return;
        }
        case Nk.N_STMT_BREAK:
        {
            if (c.loop_n == 0) { fail(c, e, (char*)"break outside a loop"); return; }
            Val u = val_lit(0, ty_unit(), true);
            emit_edge(c, u, c.loops[c.loop_n - 1].exit, e);
            c.terminated = true;
            return;
        }
        case Nk.N_STMT_CONTINUE:
        {
            if (c.loop_n == 0) { fail(c, e, (char*)"continue outside a loop"); return; }
            Val u = val_lit(0, ty_unit(), true);
            emit_edge(c, u, dest_loop(c.loop_n - 1), e);
            c.terminated = true;
            return;
        }
        case Nk.N_DECL_LET:
        case Nk.N_STMT_ASSIGN:
        case Nk.N_EXPR_ASSIGN:
        case Nk.N_STMT_COMPOUND_ASSIGN:
            emit_stmt(c, e);
            if (c.err != null) { return; }
            emit_unit_to(c, d, e);
            c.terminated = true;
            return;
        case Nk.N_EXPR_UB:
            // `ub! "..."` marks undefined behavior; AIR 4's trap cuts the
            // path exactly and no value is produced.
            emit_line(c, "trap;");
            c.terminated = true;
            return;
        case Nk.N_EXPR_ASM:
            // Asm in tail position: lower it for its effects, then hand the
            // block its unit value.
            (void)lower_val(c, e, null, null);
            if (c.err != null) { return; }
            emit_unit_to(c, d, e);
            c.terminated = true;
            return;
        default:
            char[200] tm;
            snprintf(&tm[0], 200, "expression is not yet lowered to AIR 4: %s", pfront_core::kind_name(e.kind));
            fail(c, e, &tm[0]);
            return;
    }
}

// Linear statement: no control transfer of its own.
// `*p = v` is a store through the pointer; the pointee the source annotation
// carries tells the value's type, since the IR's `ptr` does not. Split out of
// emit_stmt so nested control flow keeps one small frame per level.
fn void emit_store_deref(Ctx* c, Node* e, bool vol)
{
    Node* d = e.children[0];
    if (d.child_count < 1)
    {
        fail(c, e, (char*)"malformed deref assignment");
        return;
    }
    Node* pe = d.children[0];
    TyInfo want = ty_ptr(c, ty_unset());
    Val p = lower_val(c, pe, null, &want);
    if (c.err != null) { return; }
    TyInfo pt = ty_unset();
    if (!pointee_ty(pe, c, &pt)) { pt = ty_ptr_elem_of(&p.ty); }
    if (!pt.set)
    {
        fail(c, e, (char*)"store pointee type is not inferable from the source");
        return;
    }
    Val v = lower_val(c, e.children[1], null, &pt);
    if (c.err != null) { return; }
    char* un = fresh(c, null);
    if (c.err != null) { return; }
    char[160] ps;
    val_str(&p, &ps[0], 160);
    char[160] vs;
    val_str(&v, &vs[0], 160);
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, un);
    emit_s(c, vol ? " = vstore(" : " = store(");
    emit_s(c, &ps[0]);
    emit_s(c, ", ");
    emit_s(c, &vs[0]);
    emit_s(c, ");\n");
}

// `p[i] = v` is the store at the address `p + i` (scaled like the load).
fn void emit_store_index(Ctx* c, Node* e, bool vol)
{
    Node* idx = e.children[0];
    if (idx.child_count < 2)
    {
        fail(c, e, (char*)"malformed index assignment");
        return;
    }
    Node* base = idx.children[0];
    Node* bty = expr_type_ann(base);
    // Decision-8 targets: array / slice / string element stores ride the
    // aggregate rule (bounds-gated, element-scaled).
    {
        TyInfo aggty = ty_unset();
        if (agg_probe(c, base, &aggty) && aggty.agg != null &&
            (aggty.agg.arr || is_slice_ai(c, aggty.agg) || is_str_ai(c, aggty.agg)))
        {
            Val ab = lower_val(c, base, null, null);
            if (c.err != null) { return; }
            if (ab.ty.set && ab.ty.agg == null && aggty.agg != null && same(&ab.ty.air[0], "ptr")) { ab.ty = aggty; }
            agg_access(c, ab, idx.children[1], e.children[1], true, vol, null, e);
            return;
        }
    }
    bool is_ptr = bty != null && bty.kind == Nk.N_TY_PTR;
    if (!is_ptr && bty != null)
    {
        TyInfo bt = ty_unset();
        if (ty_from_node(bty, c, &bt) == 0 && bt.set && same(&bt.air[0], "ptr")) { is_ptr = true; }
    }
    if (!is_ptr)
    {
        Val bv = lower_val(c, base, null, null);
        if (c.err != null) { return; }
        if (!bv.ty.set || !same(&bv.ty.air[0], "ptr"))
        {
            // Indexing a non-pointer for assignment is a runtime type error;
            // trap and let the rest of the block lower in the unreachable
            // continuation.
            open_trap(c, e);
            return;
        }
        TyInfo elem = ty_ptr_elem_of(&bv.ty);
        if (!elem.set) { elem = ty_make((char*)"i8", 8, false); }
        Val v = lower_val(c, e.children[1], null, &elem);
        if (c.err != null) { return; }
        TyInfo idef = ty_default();
        Val iv = lower_val(c, idx.children[1], null, &idef);
        if (c.err != null) { return; }
        int scale = 1;
        if (elem.set) { scale = (int)elem_bytes(&elem); }
        char[160] ps;
        val_str(&bv, &ps[0], 160);
        char[160] is;
        val_str(&iv, &is[0], 160);
        if (scale != 1)
        {
            char[96] sc;
            if (iv.ty.set) { snprintf(&sc[0], 96, "%d:%s", scale, &iv.ty.air[0]); }
            else { snprintf(&sc[0], 96, "%d:i64", scale); }
            char* mn = fresh(c, null);
            if (c.err != null) { return; }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, mn);
            emit_s(c, " = mul(");
            emit_s(c, &is[0]);
            emit_s(c, ", ");
            emit_s(c, &sc[0]);
            emit_s(c, ");\n");
            iv = val_name(mn, iv.ty.set ? iv.ty : ty_default());
            val_str(&iv, &is[0], 160);
        }
        char* anm = fresh(c, null);
        if (c.err != null) { return; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, anm);
        emit_s(c, " = addr(");
        emit_s(c, &ps[0]);
        emit_s(c, ", ");
        emit_s(c, &is[0]);
        emit_s(c, ");\n");
        char[160] vs;
        val_str(&v, &vs[0], 160);
        char* un = fresh(c, null);
        if (c.err != null) { return; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, un);
        emit_s(c, vol ? " = vstore(%" : " = store(%");
        emit_s(c, anm);
        emit_s(c, ", ");
        emit_s(c, &vs[0]);
        emit_s(c, ");\n");
        return;
    }
    TyInfo pt = ty_unset();
    if (!pointee_ty(base, c, &pt) && base.kind == Nk.N_EXPR_IDENT)
    {
        // No annotation, but the bound pointer may carry its pointee
        // (`let p = &g` — lower_ref tags the address with the cell type).
        char* bsrc = c.names.text(base.name_id);
        Val* bv = bsrc != null ? lookup_var(c, bsrc) : null;
        if (bv != null) { pt = ty_ptr_elem_of(&bv.ty); }
    }
    if (!pt.set)
    {
        fail(c, e, (char*)"store pointee type is not inferable from the source");
        return;
    }
    Val v = lower_val(c, e.children[1], null, &pt);
    if (c.err != null) { return; }
    Val a = lower_ptr_addr(c, base, idx.children[1], null);
    if (c.err != null) { return; }
    char* un = fresh(c, null);
    if (c.err != null) { return; }
    char[160] as;
    val_str(&a, &as[0], 160);
    char[160] vs;
    val_str(&v, &vs[0], 160);
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, un);
    emit_s(c, vol ? " = vstore(" : " = store(");
    emit_s(c, &as[0]);
    emit_s(c, ", ");
    emit_s(c, &vs[0]);
    emit_s(c, ");\n");
}

// Byte size of a lowered type for slot layout.
fn long ty_size_of(TyInfo* t)
{
    if (t == null || !t.set) { return 8; }
    if (t.agg != null) { return t.agg.size; }
    long prim = agg_prim_size(&t.air[0]);
    if (prim >= 0) { return prim; }
    return 8;
}

// Reserves a data-stack slot and returns its pointer (decision 4: aggregate
// values live in slots).  `stack` is an ordered binding, so the reservation
// rides the state chain like every other binding.
fn Val emit_stack_slot(Ctx* c, long size, char* preferred)
{
    char* nm = fresh(c, preferred);
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    char[32] sb;
    snprintf(&sb[0], 32, "%d", (int)size);
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, nm);
    emit_s(c, " = stack(");
    emit_s(c, &sb[0]);
    emit_s(c, ":i64) : ptr;\n");
    return val_name(nm, ty_ptr(c, ty_unset()));
}

// `base.field = value` — the store at the field's packed offset.
fn void emit_store_field(Ctx* c, Node* e)
{
    Node* fld = e.children[0];
    if (fld.kind != Nk.N_EXPR_FIELD || fld.child_count < 1)
    {
        fail(c, e, (char*)"malformed field assignment");
        return;
    }
    Val bv = lower_val(c, fld.children[0], null, null);
    if (c.err != null) { return; }
    AggInfo* ai = null;
    if (bv.ty.set)
    {
        if (bv.ty.agg != null) { ai = bv.ty.agg; }
        else if (bv.ty.ptr_elem != null && bv.ty.ptr_elem.agg != null)
        {
            ai = bv.ty.ptr_elem.agg;
        }
        else
        {
            TyInfo elem = ty_unset();
            if (pointee_ty(fld.children[0], c, &elem) && elem.agg != null)
            {
                ai = elem.agg;
            }
        }
    }
    if (ai == null)
    {
        fail(c, e, (char*)"field store needs an aggregate value");
        return;
    }
    int fi = -1;
    if (fld.p.aux == 1)
    {
        fi = (int)fld.p.ival;
        if (fi < 0 || fi >= ai.n) { fi = -1; }
    }
    else
    {
        for (int i = 0; i < ai.n; i++)
        {
            if (fld.name_id != 0 && ai.f[i].name_id == fld.name_id) { fi = i; break; }
        }
    }
    if (fi < 0) { fail(c, fld, (char*)"aggregate field not found in layout"); return; }
    // A literal aggregate base (`0 as *Chunk`) still names a pointer; the
    // store through it is emitted as-is (a null base faults at run time).
    TyInfo ft = ai.f[fi].ty;
    Val v = lower_val(c, e.children[1], null, ft.set ? &ft : null);
    if (c.err != null) { return; }
    if (!ft.set && v.ty.set) { ai.f[fi].ty = v.ty; }
    char[160] bs;
    val_str(&bv, &bs[0], 160);
    char[32] ob;
    snprintf(&ob[0], 32, "%d", (int)ai.f[fi].off);
    char* on = fresh(c, null);
    if (c.err != null) { return; }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, on);
    emit_s(c, " = addr(");
    emit_s(c, &bs[0]);
    emit_s(c, ", ");
    emit_s(c, &ob[0]);
    emit_s(c, ":i64);\n");
    char* un = fresh(c, null);
    if (c.err != null) { return; }
    char[160] vs;
    val_str(&v, &vs[0], 160);
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, un);
    emit_s(c, " = store(%");
    emit_s(c, on);
    emit_s(c, ", ");
    emit_s(c, &vs[0]);
    emit_s(c, ");\n");
}

fn void emit_stmt(Ctx* c, Node* e)
{
    if (c.err != null || e == null) { return; }
    switch (e.kind)
    {
        case Nk.N_STMT_DEFER:
        {
            // v1 covers `defer free(...)`: over data-stack slots the free
            // is a no-op, so the deferred body emits nothing.
            if (e.child_count >= 1)
            {
                Node* b = e.children[0];
                bool isfree = b != null && b.kind == Nk.N_EXPR_FREE;
                if (!isfree && b != null && b.kind == Nk.N_EXPR_CALL && b.name_id != 0)
                {
                    char* bn = c.names.text(b.name_id);
                    isfree = bn != null && same(bn, "free");
                }
                if (isfree) { return; }
            }
            // Anything else: AIR 4 has no scope-exit edge, and refusing the
            // whole function would lose the whole body.  A deferred pure
            // statement cannot be observed; a deferred body that could
            // mutate (a call, an assignment, a nested block — c17's
            // `defer { x = 7; }`) is a trap in the unreachable continuation
            // (the same model a runtime type error uses) so a non-terminating
            // defer body can never silently run at the wrong point.  The
            // value logic is checked where it is; only its placement is
            // unmodelled.
            if (e.child_count < 1) { return; }
            Node* b = e.children[0];
            if (b != null && (b.kind == Nk.N_EXPR_CALL || b.kind == Nk.N_EXPR_METHOD))
            {
                open_trap(c, e);
                return;
            }
            if (b != null && is_pure(b)) { return; }
            open_trap(c, e);
            return;
        }
        case Nk.N_DECL_LET:
        {
            if (e.child_count >= 2 && e.children[0].kind == Nk.N_PAT_WILDCARD)
            {
                // `let _ : T = init` — the initializer runs for its effects;
                // the value is discarded.
                TyInfo wt = ty_unset();
                if (e.type_ann != null) { ty_from_node(e.type_ann, c, &wt); }
                Val wv = lower_val(c, e.children[1], null, wt.set ? &wt : null);
                if (c.err != null) { return; }
                if (wt.set && wv.ty.set) { fit_to(c, wv, wt, null, e); }
                return;
            }
            if (e.child_count < 2 ||
                (e.children[0].kind != Nk.N_PAT_IDENT &&
                 e.children[0].kind != Nk.N_PAT_TUPLE))
            {
                fail(c, e, (char*)"only plain `let name = ...` bindings are lowered");
                return;
            }
            Node* pat = e.children[0];
            Node* init = e.children[1];
            if (pat.kind == Nk.N_PAT_TUPLE)
            {
                // `let (a, b) = tuple_value` — each binder reads its
                // component out of the aggregate slot.
                Val iv = lower_val(c, init, null, null);
                if (c.err != null) { return; }
                if (!iv.ty.set || iv.ty.agg == null)
                {
                    fail(c, pat, (char*)"tuple binding needs an aggregate value");
                    return;
                }
                if (iv.lit)
                {
                    fail(c, pat, (char*)"tuple binding through a literal aggregate");
                    return;
                }
                AggInfo* ai = iv.ty.agg;
                char[160] is;
                val_str(&iv, &is[0], 160);
                if ((int)pat.child_count > ai.n)
                {
                    fail(c, pat, (char*)"tuple binding has more components than the value");
                    return;
                }
                for (usz i = 0; i < pat.child_count; i++)
                {
                    Node* cp = pat.children[i];
                    if (cp == null) { continue; }
                    if (cp.kind == Nk.N_PAT_WILDCARD) { continue; }
                    if (cp.kind != Nk.N_PAT_IDENT)
                    {
                        fail(c, pat, (char*)"only plain binders in a tuple binding");
                        return;
                    }
                    char* csrc = c.names.text(cp.name_id);
                    if (csrc == null || !global_name(csrc))
                    {
                        fail(c, cp, (char*)"unsupported tuple binding name");
                        return;
                    }
                    char[32] ob;
                    snprintf(&ob[0], 32, "%d", (int)ai.f[i].off);
                    char* on = fresh(c, null);
                    if (c.err != null) { return; }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, on);
                    emit_s(c, " = addr(");
                    emit_s(c, &is[0]);
                    emit_s(c, ", ");
                    emit_s(c, &ob[0]);
                    emit_s(c, ":i64);\n");
                    char* vn = fresh(c, csrc);
                    if (c.err != null) { return; }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, vn);
                    emit_s(c, " = load(%");
                    emit_s(c, on);
                    emit_s(c, ") : ");
                    emit_s(c, &ai.f[i].ty.air[0]);
                    emit_s(c, ";\n");
                    reg_var(c, csrc, val_name(vn, ai.f[i].ty));
                    if (c.err != null) { return; }
                }
                return;
            }
            char* src = c.names.text(pat.name_id);
            if (src == null || !global_name(src)) { fail(c, pat, (char*)"unsupported let binding"); return; }
            if (sl_try_let(c, e, pat, init)) { return; }
            TyInfo exp;
            int rc = ty_from_node(pat.type_ann, c, &exp);
            if (rc == 2)
            {
                // Pride is untyped: an annotation that names a type AIR 4
                // does not model (a rewrite-system handle, a function
                // value) is a hint the binding does without; the
                // initializer's own type is the value's type.
                rc = 1;
            }
            TyInfo* expp = rc == 0 ? &exp : null;
            Val v = lower_val(c, init, src, expp);
            if (c.err != null) { return; }
            // An unannotated binding of a pointer keeps the pointee its
            // initializer names: `let d = p` / `let d = mk()` index and
            // project through `d` exactly as through `p` or `mk()`.
            if (v.ty.set && v.ty.air[0] == 'p' && v.ty.ptr_elem == null)
            {
                TyInfo pel = ty_unset();
                if (pointee_ty(init, c, &pel)) { v.ty = ty_ptr(c, pel); }
            }
            reg_var(c, src, v);
            return;
        }
        case Nk.N_STMT_ASSIGN:
        case Nk.N_EXPR_ASSIGN:
        {
            if (e.child_count < 2)
            {
                fail(c, e, (char*)"only assignment to plain locals is lowered");
                return;
            }
            if (e.children[0].kind == Nk.N_EXPR_DEREF)
            {
                emit_store_deref(c, e, false);
                return;
            }
            if (e.children[0].kind == Nk.N_EXPR_VOLATILE)
            {
                // `volatile *p = v` — an observable write (vstore).
                Node* vi = e.children[0];
                if (vi.child_count >= 1 && vi.children[0].kind == Nk.N_EXPR_INDEX)
                {
                    // `volatile a[i] = v` — the element store is observable
                    // too; retarget like the deref case does.
                    Node* tmpi = e.children[0];
                    e.children[0] = vi.children[0];
                    emit_store_index(c, e, true);
                    e.children[0] = tmpi;
                    return;
                }
                if (vi.child_count < 1 || vi.children[0].kind != Nk.N_EXPR_DEREF)
                {
                    fail(c, e, (char*)"volatile assignment needs a pointer dereference");
                    return;
                }
                Node* inner = vi.children[0];
                if (inner.child_count < 1)
                {
                    fail(c, e, (char*)"malformed deref assignment");
                    return;
                }
                // Retarget: emit_store_deref reads children[0] as the deref.
                Node* tmp = e.children[0];
                e.children[0] = inner;
                emit_store_deref(c, e, true);
                e.children[0] = tmp;
                return;
            }
            if (e.children[0].kind == Nk.N_EXPR_INDEX)
            {
                emit_store_index(c, e, false);
                return;
            }
            if (e.children[0].kind == Nk.N_EXPR_FIELD)
            {
                emit_store_field(c, e);
                return;
            }
            if (e.children[0].kind != Nk.N_EXPR_IDENT)
            {
                fail(c, e, (char*)"only assignment to plain locals is lowered");
                return;
            }
            char* src = c.names.text(e.children[0].name_id);
            if (src == null) { fail(c, e, (char*)"unsupported assignment target"); return; }
            Val* cur = lookup_var(c, src);
            if (cur == null)
            {
                // A module global: store through its accessor def.
                Node* gs = e.children[0].resolved;
                if (gs != null && (gs.kind == Nk.N_DECL_LET ||
                                   gs.kind == Nk.N_DECL_STATIC))
                {
                    TyInfo gty;
                    char[160] rd;
                    char[160] wr;
                    char[160] ad;
                    if (!global_accessors(c, gs, &gty, &rd[0], &wr[0], &ad[0], 160)) { return; }
                    if (gty.agg != null)
                    {
                        // An aggregate assignment copies field by field: the
                        // RHS is its slot pointer, the cell comes from the
                        // addr accessor, and `addr` + `load`/`store` name
                        // each field at its packed offset — the same
                        // spelling the field read and emit_store_field use.
                        // wr does not exist for an aggregate (a byte copy has
                        // no AIR 4 op), and a per-field load before its store
                        // keeps a self-assignment (`g = f(g)`) a no-op.
                        Val av = lower_val(c, e.children[1], src, gty.set ? &gty : null);
                        if (c.err != null) { return; }
                        AggInfo* ai = gty.agg;
                        char[160] vs;
                        val_str(&av, &vs[0], 160);
                        char* cn = fresh(c, null);
                        if (c.err != null) { return; }
                        emit_indent(c);
                        emit_s(c, "let %");
                        emit_s(c, cn);
                        emit_s(c, " = call @");
                        emit_s(c, &ad[0]);
                        emit_s(c, "(\n    );\n");
                        for (int k = 0; k < ai.n; k++)
                        {
                            TyInfo fty = ai.f[k].ty;
                            if (!fty.set)
                            {
                                fail(c, e, (char*)"aggregate field type is not representable in AIR 4");
                                return;
                            }
                            char[32] ob;
                            snprintf(&ob[0], 32, "%d", (int)ai.f[k].off);
                            char* sv = fresh(c, null);
                            if (c.err != null) { return; }
                            emit_indent(c);
                            emit_s(c, "let %");
                            emit_s(c, sv);
                            emit_s(c, " = addr(");
                            emit_s(c, &vs[0]);
                            emit_s(c, ", ");
                            emit_s(c, &ob[0]);
                            emit_s(c, ":i64);\n");
                            char* lv = fresh(c, null);
                            if (c.err != null) { return; }
                            emit_indent(c);
                            emit_s(c, "let %");
                            emit_s(c, lv);
                            emit_s(c, " = load(%");
                            emit_s(c, sv);
                            emit_s(c, ") : ");
                            emit_s(c, &fty.air[0]);
                            emit_s(c, ";\n");
                            char* dp = fresh(c, null);
                            if (c.err != null) { return; }
                            emit_indent(c);
                            emit_s(c, "let %");
                            emit_s(c, dp);
                            emit_s(c, " = addr(%");
                            emit_s(c, cn);
                            emit_s(c, ", ");
                            emit_s(c, &ob[0]);
                            emit_s(c, ":i64);\n");
                            char* st = fresh(c, null);
                            if (c.err != null) { return; }
                            emit_indent(c);
                            emit_s(c, "let %");
                            emit_s(c, st);
                            emit_s(c, " = store(%");
                            emit_s(c, dp);
                            emit_s(c, ", %");
                            emit_s(c, lv);
                            emit_s(c, ");\n");
                        }
                        return;
                    }
                    Val v = lower_val(c, e.children[1], src, gty.set ? &gty : null);
                    if (c.err != null) { return; }
                    // The RHS may be narrower than the cell (`k[0]` is a u8
                    // element assigned to a u64 global): the wr import takes
                    // the global's own type, so widen before the call or the
                    // checker reports `expected i64, got i8`.
                    if (gty.set && !coerce(c, &v, gty, e.children[1])) { return; }
                    char[160] vs;
                    val_str(&v, &vs[0], 160);
                    char* un = fresh(c, null);
                    if (c.err != null) { return; }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, un);
                    emit_s(c, " = call @");
                    emit_s(c, &wr[0]);
                    emit_s(c, "(");
                    emit_s(c, &vs[0]);
                    emit_s(c, ");\n");
                    return;
                }
                fail(c, e, (char*)"unsupported assignment target");
                return;
            }
            TyInfo exp;
            bool has_exp = cur.ty.set;
            if (has_exp) { exp = cur.ty; }
            Val v = lower_val(c, e.children[1], src, has_exp ? &exp : null);
            if (c.err != null) { return; }
            reg_var(c, src, v);
            return;
        }
        case Nk.N_STMT_COMPOUND_ASSIGN:
        {
            if (e.child_count >= 2 && e.children[0].kind == Nk.N_EXPR_FIELD)
            {
                // `x.field += v` — read the field, apply, store it back.
                Node* fld = e.children[0];
                Val bv = lower_val(c, fld.children[0], null, null);
                if (c.err != null) { return; }
                AggInfo* ai = null;
                if (bv.ty.set)
                {
                    if (bv.ty.agg != null) { ai = bv.ty.agg; }
                    else if (bv.ty.ptr_elem != null && bv.ty.ptr_elem.agg != null)
                    {
                        ai = bv.ty.ptr_elem.agg;
                    }
                    else
                    {
                        TyInfo elem = ty_unset();
                        if (pointee_ty(fld.children[0], c, &elem) && elem.agg != null)
                        {
                            ai = elem.agg;
                        }
                    }
                }
                if (ai == null) { fail(c, e, (char*)"field store needs an aggregate value"); return; }
                int fi = -1;
                if (fld.p.aux == 1)
                {
                    fi = (int)fld.p.ival;
                    if (fi < 0 || fi >= ai.n) { fi = -1; }
                }
                else
                {
                    for (int i = 0; i < ai.n; i++)
                    {
                        if (fld.name_id != 0 && ai.f[i].name_id == fld.name_id) { fi = i; break; }
                    }
                }
                if (fi < 0) { fail(c, fld, (char*)"aggregate field not found in layout"); return; }
                TyInfo ft = ai.f[fi].ty;
                char[160] bs;
                val_str(&bv, &bs[0], 160);
                char[32] ob;
                snprintf(&ob[0], 32, "%d", (int)ai.f[fi].off);
                char* on = fresh(c, null);
                if (c.err != null) { return; }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, on);
                emit_s(c, " = addr(");
                emit_s(c, &bs[0]);
                emit_s(c, ", ");
                emit_s(c, &ob[0]);
                emit_s(c, ":i64);\n");
                char* cn = fresh(c, null);
                if (c.err != null) { return; }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, cn);
                emit_s(c, " = load(%");
                emit_s(c, on);
                emit_s(c, ") : ");
                emit_s(c, ft.set ? &ft.air[0] : (char*)"i64");
                emit_s(c, ";\n");
                Val lhs = val_name(cn, ft);
                TyInfo want = lhs.ty;
                Val rhs = lower_val(c, e.children[1], null, want.set ? &want : null);
                if (c.err != null) { return; }
                TyInfo ot;
                if (!unify_vals(c, &lhs, &rhs, &ot, e)) { return; }
                char* aop;
                bool ok;
                aop = air_arith_op(e.p.op, &ok);
                if (!ok) { fail(c, e, (char*)"compound operator is not yet lowered to AIR 4"); return; }
                char* nm = fresh(c, null);
                if (c.err != null) { return; }
                char[160] ls;
                char[160] rs;
                val_str(&lhs, &ls[0], 160);
                val_str(&rhs, &rs[0], 160);
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, nm);
                emit_s(c, " = ");
                emit_s(c, aop);
                emit_s(c, "(");
                emit_s(c, &ls[0]);
                emit_s(c, ", ");
                emit_s(c, &rs[0]);
                emit_s(c, ");\n");
                char* un = fresh(c, null);
                if (c.err != null) { return; }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, un);
                emit_s(c, " = store(%");
                emit_s(c, on);
                emit_s(c, ", %");
                emit_s(c, nm);
                emit_s(c, ");\n");
                return;
            }
            if (e.child_count < 2 || e.children[0].kind != Nk.N_EXPR_IDENT)
            {
                fail(c, e, (char*)"only compound assignment to plain locals is lowered");
                return;
            }
            char* src = c.names.text(e.children[0].name_id);
            Val* cur = lookup_var(c, src);
            if (cur == null)
            {
                // A module global: read, apply, store through the defs.
                Node* gs = e.children[0].resolved;
                if (gs != null && (gs.kind == Nk.N_DECL_LET ||
                                   gs.kind == Nk.N_DECL_STATIC))
                {
                    TyInfo gty;
                    char[160] rd;
                    char[160] wr;
                    char[160] ad;
                    if (!global_accessors(c, gs, &gty, &rd[0], &wr[0], &ad[0], 160)) { return; }
                    char* crn = fresh(c, null);
                    if (c.err != null) { return; }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, crn);
                    emit_s(c, " = call @");
                    emit_s(c, &rd[0]);
                    emit_s(c, "();\n");
                    Val lhs = val_name(crn, gty);
                    TyInfo want = lhs.ty;
                    Val rhs = lower_val(c, e.children[1], null, want.set ? &want : null);
                    if (c.err != null) { return; }
                    TyInfo ot;
                    if (!unify_vals(c, &lhs, &rhs, &ot, e)) { return; }
                    char* aop;
                    bool ok;
                    aop = air_arith_op(e.p.op, &ok);
                    if (!ok) { fail(c, e, (char*)"compound operator is not yet lowered to AIR 4"); return; }
                    char* nm = fresh(c, src);
                    if (c.err != null) { return; }
                    char[160] ls;
                    char[160] rs;
                    val_str(&lhs, &ls[0], 160);
                    val_str(&rhs, &rs[0], 160);
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, nm);
                    emit_s(c, " = ");
                    emit_s(c, aop);
                    emit_s(c, "(");
                    emit_s(c, &ls[0]);
                    emit_s(c, ", ");
                    emit_s(c, &rs[0]);
                    emit_s(c, ");\n");
                    Val nv = val_name(nm, ot);
                    char[160] nvs;
                    val_str(&nv, &nvs[0], 160);
                    char* un = fresh(c, null);
                    if (c.err != null) { return; }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, un);
                    emit_s(c, " = call @");
                    emit_s(c, &wr[0]);
                    emit_s(c, "(");
                    emit_s(c, &nvs[0]);
                    emit_s(c, ");\n");
                    return;
                }
                fail(c, e, (char*)"compound assignment to an unknown binding");
                return;
            }
            Val lhs = *cur;
            TyInfo want = lhs.ty;
            Val rhs = lower_val(c, e.children[1], null, want.set ? &want : null);
            if (c.err != null) { return; }
            TyInfo ot;
            if (!unify_vals(c, &lhs, &rhs, &ot, e)) { return; }
            char* aop;
            bool ok;
            aop = air_arith_op(e.p.op, &ok);
            if (!ok) { fail(c, e, (char*)"compound operator is not yet lowered to AIR 4"); return; }
            char* nm = fresh(c, src);
            if (c.err != null) { return; }
            char[160] ls;
            char[160] rs;
            val_str(&lhs, &ls[0], 160);
            val_str(&rhs, &rs[0], 160);
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, nm);
            emit_s(c, " = ");
            emit_s(c, aop);
            emit_s(c, "(");
            emit_s(c, &ls[0]);
            emit_s(c, ", ");
            emit_s(c, &rs[0]);
            emit_s(c, ");\n");
            reg_var(c, src, val_name(nm, ot));
            return;
        }
        default:
        {
            // Expression used for its effects; the value is discarded.
            (void)lower_val(c, e, null, null);
            return;
        }
    }
}

// Fit an already-lowered value to the context type the way N_EXPR_CAST
// does: same width and family retags, otherwise the kernel conversion
// (`trunc`/`sext`/`zext`, float family moves).
fn Val fit_to(Ctx* c, Val v, TyInfo to, char* preferred, Node* e)
{
    if (!to.set || !v.ty.set) { return v; }
    bool vfloat = v.ty.air[0] == 'f';
    bool tfloat = to.air[0] == 'f';
    if (v.ty.width == to.width && vfloat == tfloat) { v.ty = to; return v; }
    if (!vfloat && !tfloat &&
        (same(&v.ty.air[0], "ptr") || same(&to.air[0], "ptr")))
    {
        // Aggregate and pointer values are already `ptr`; nothing to fit.
        if (same(&v.ty.air[0], "ptr") && same(&to.air[0], "ptr")) { v.ty = to; return v; }
        // A pointer and an integer cannot reach each other in the AIR 4
        // kernel (decision 2 defers ptr<->int conversions): the untyped
        // model cuts the path with a runtime trap instead of refusing.
        open_trap(c, e);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        return val_lit(0, to, true);
    }
    char[16] cop;
    if (vfloat || tfloat)
    {
        if (vfloat && tfloat)
        {
            if (to.width > v.ty.width) { copy_str(&cop[0], 16, "fpext"); }
            else { copy_str(&cop[0], 16, "fptrunc"); }
        }
        else if (vfloat)
        {
            if (to.sg) { copy_str(&cop[0], 16, "fptosi"); }
            else { copy_str(&cop[0], 16, "fptoui"); }
        }
        else
        {
            if (v.ty.sg) { copy_str(&cop[0], 16, "sitofp"); }
            else { copy_str(&cop[0], 16, "uitofp"); }
        }
    }
    else if (to.width < v.ty.width) { copy_str(&cop[0], 16, "trunc"); }
    else if (v.ty.sg) { copy_str(&cop[0], 16, "sext"); }
    else { copy_str(&cop[0], 16, "zext"); }
    char* rname = fresh(c, preferred);
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    char[160] vs;
    val_str(&v, &vs[0], 160);
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, rname);
    emit_s(c, " = ");
    emit_s(c, &cop[0]);
    emit_s(c, "(");
    emit_s(c, &vs[0]);
    emit_s(c, ") : ");
    emit_s(c, &to.air[0]);
    emit_s(c, ";\n");
    return val_name(rname, to);
}

// Interpolation (decision 7): chunks and dynamic pieces append to a
// 4096-byte data-stack buffer through a runtime cursor. Literal chunks
// store statically decoded bytes; integers format as decimal through
// @air4_itoa; a `str` value byte-copies its (ptr, len) pair through
// @air4_scop; a raw `*u8` copies to the NUL through @air4_ccop. The
// result's shape follows the expected type like a string literal: a
// `str` context (or none) gets the (ptr, len) pair slot, a raw pointer
// context gets the NUL-terminated buffer alone. The buffer size is a v1
// limit (the legacy lowerer bounds-guards dynamic pieces; overlong
// dynamic output would run past the slot).
fn Val lower_interp(Ctx* c, Node* e, char* preferred, TyInfo* exp) @noinline
{
    AggInfo* sai = str_agg_of(c);
    TyInfo fty = ty_unset();
    bool fat = true;
    if (exp != null && exp.set) { fat = exp.agg != null && exp.agg == sai; }
    if (sai != null) { fty = ty_agg(c, sai); }
    TyInfo rty = fat ? fty : ty_ptr(c, ty_make((char*)"i8", 8, false));
    Val buf = emit_stack_slot(c, 4096, preferred);
    if (c.err != null) { return buf; }
    char[160] bs;
    val_str(&buf, &bs[0], 160);
    Val cur = emit_stack_slot(c, 8, null);
    if (c.err != null) { return cur; }
    char[160] cs;
    val_str(&cur, &cs[0], 160);
    {
        char* z0 = fresh(c, null);
        if (c.err != null) { return val_lit(0, rty, true); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, z0);
        emit_s(c, " = store(");
        emit_s(c, &cs[0]);
        emit_s(c, ", 0:i64);\n");
    }
    TyInfo i64t = ty_make((char*)"i64", 64, true);
    for (usz i = 0; i < e.child_count; i++)
    {
        Node* ch = e.children[i];
        if (ch == null) { continue; }
        char* c0 = fresh(c, null);
        if (c.err != null) { return val_lit(0, rty, true); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, c0);
        emit_s(c, " = load(");
        emit_s(c, &cs[0]);
        emit_s(c, ") : i64;\n");
        char[160] c0s;
        c0s[0] = '%';
        copy_str(&c0s[1], 159, c0);
        if (ch.kind == Nk.N_EXPR_STRING)
        {
            usz sl = ch.p.sptr == null ? 0 : (usz)ch.p.slen;
            if (sl > 0 && ch.p.sptr[sl - 1] == '"') { sl = sl - 1; }
            char[1024] dec;
            usz dl = 0;
            if (sl > 0) { dl = a4_lit_decode(ch.p.sptr, sl, &dec[0]); }
            if (dl >= 1024)
            {
                fail(c, ch, (char*)"interpolation chunk too long for AIR 4 lowering");
                return val_lit(0, rty, false);
            }
            if (dl == 0) { continue; }
            long off = 0;
            while (off < (long)dl)
            {
                long rem = (long)dl - off;
                int w = 8;
                if (rem < 8) { w = rem >= 4 ? 4 : (rem >= 2 ? 2 : 1); }
                ulong pv = 0;
                for (int k = 0; k < w; k++)
                {
                    ulong b = (ulong)(uint)(char)dec[off + k];
                    pv = pv | ((b & 0xFFu) << (8 * k));
                }
                char[160] ap;
                if (off == 0)
                {
                    snprintf(&ap[0], 160, "addr(%s, %s)", &bs[0], &c0s[0]);
                }
                else
                {
                    char[32] ob;
                    snprintf(&ob[0], 32, "%d", (int)off);
                    char* tn = fresh(c, null);
                    if (c.err != null) { return val_lit(0, rty, true); }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, tn);
                    emit_s(c, " = add(");
                    emit_s(c, &c0s[0]);
                    emit_s(c, ", ");
                    emit_s(c, &ob[0]);
                    emit_s(c, ":i64);\n");
                    snprintf(&ap[0], 160, "addr(%s, %%%s)", &bs[0], tn);
                }
                char[64] lit;
                snprintf(&lit[0], 64, "%llu:i%d", pv, w * 8);
                char* apn = fresh(c, null);
                if (c.err != null) { return val_lit(0, rty, true); }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, apn);
                emit_s(c, " = ");
                emit_s(c, &ap[0]);
                emit_s(c, ";\n");
                char* sn = fresh(c, null);
                if (c.err != null) { return val_lit(0, rty, true); }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, sn);
                emit_s(c, " = store(%");
                emit_s(c, apn);
                emit_s(c, ", ");
                emit_s(c, &lit[0]);
                emit_s(c, ");\n");
                off = off + w;
            }
            char[32] dlit;
            snprintf(&dlit[0], 32, "%d:i64", (int)dl);
            char* an = fresh(c, null);
            if (c.err != null) { return val_lit(0, rty, true); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, an);
            emit_s(c, " = add(");
            emit_s(c, &c0s[0]);
            emit_s(c, ", ");
            emit_s(c, &dlit[0]);
            emit_s(c, ");\n");
            char* un = fresh(c, null);
            if (c.err != null) { return val_lit(0, rty, true); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, un);
            emit_s(c, " = store(");
            emit_s(c, &cs[0]);
            emit_s(c, ", %");
            emit_s(c, an);
            emit_s(c, ");\n");
            continue;
        }
        Val v = lower_val(c, ch, null, null);
        if (c.err != null) { return v; }
        char[160] vs;
        val_str(&v, &vs[0], 160);
        char* wn = fresh(c, null);
        if (c.err != null) { return val_lit(0, rty, true); }
        if (v.ty.set && v.ty.agg != null && sai != null && v.ty.agg == sai)
        {
            // A `str` value: bytes at offset 0, length at offset 8.
            itm_use(c, ITM_SCOP);
            char* spn = fresh(c, null);
            if (c.err != null) { return val_lit(0, rty, true); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, spn);
            emit_s(c, " = load(");
            emit_s(c, &vs[0]);
            emit_s(c, ") : ptr;\n");
            char* lpn = fresh(c, null);
            if (c.err != null) { return val_lit(0, rty, true); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, lpn);
            emit_s(c, " = addr(");
            emit_s(c, &vs[0]);
            emit_s(c, ", 8:i64);\n");
            char* sln = fresh(c, null);
            if (c.err != null) { return val_lit(0, rty, true); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, sln);
            emit_s(c, " = load(%");
            emit_s(c, lpn);
            emit_s(c, ") : i64;\n");
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, wn);
            emit_s(c, " = call @air4_scop(%");
            emit_s(c, spn);
            emit_s(c, ", %");
            emit_s(c, sln);
            emit_s(c, ", ");
            emit_s(c, &bs[0]);
            emit_s(c, ", ");
            emit_s(c, &c0s[0]);
            emit_s(c, ");\n");
        }
        else if (v.ty.set && same(&v.ty.air[0], "ptr") && v.ty.agg == null)
        {
            // A raw `*u8`: copy to the NUL.
            itm_use(c, ITM_CCOP);
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, wn);
            emit_s(c, " = call @air4_ccop(");
            emit_s(c, &vs[0]);
            emit_s(c, ", ");
            emit_s(c, &bs[0]);
            emit_s(c, ", ");
            emit_s(c, &c0s[0]);
            emit_s(c, ");\n");
        }
        else
        {
            // An integer (or anything the untyped model can reach i64):
            // decimal through the itoa helper; an irreconcilable piece is
            // a runtime type error (coerce's trap-join).
            if (!coerce(c, &v, i64t, ch)) { return val_lit(0, rty, true); }
            val_str(&v, &vs[0], 160);
            itm_use(c, ITM_ITOA);
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, wn);
            emit_s(c, " = call @air4_itoa(");
            emit_s(c, &vs[0]);
            emit_s(c, ", ");
            emit_s(c, &bs[0]);
            emit_s(c, ", ");
            emit_s(c, &c0s[0]);
            emit_s(c, ");\n");
        }
        char* an = fresh(c, null);
        if (c.err != null) { return val_lit(0, rty, true); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, an);
        emit_s(c, " = add(");
        emit_s(c, &c0s[0]);
        emit_s(c, ", %");
        emit_s(c, wn);
        emit_s(c, ");\n");
        char* un = fresh(c, null);
        if (c.err != null) { return val_lit(0, rty, true); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, un);
        emit_s(c, " = store(");
        emit_s(c, &cs[0]);
        emit_s(c, ", %");
        emit_s(c, an);
        emit_s(c, ");\n");
    }
    // Final cursor: the byte length; NUL-terminate for raw consumers.
    char* cfn = fresh(c, null);
    if (c.err != null) { return val_lit(0, rty, true); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, cfn);
    emit_s(c, " = load(");
    emit_s(c, &cs[0]);
    emit_s(c, ") : i64;\n");
    char[160] cfs;
    cfs[0] = '%';
    copy_str(&cfs[1], 159, cfn);
    char* npn = fresh(c, null);
    if (c.err != null) { return val_lit(0, rty, true); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, npn);
    emit_s(c, " = addr(");
    emit_s(c, &bs[0]);
    emit_s(c, ", ");
    emit_s(c, &cfs[0]);
    emit_s(c, ");\n");
    {
        char* un = fresh(c, null);
        if (c.err != null) { return val_lit(0, rty, true); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, un);
        emit_s(c, " = store(%");
        emit_s(c, npn);
        emit_s(c, ", 0:i8);\n");
    }
    if (!fat)
    {
        buf.ty = ty_ptr(c, ty_make((char*)"i8", 8, false));
        return buf;
    }
    if (sai == null) { return buf; }
    Val slot = emit_stack_slot(c, 16, preferred);
    if (c.err != null) { return slot; }
    char[160] ss;
    val_str(&slot, &ss[0], 160);
    char* p1 = fresh(c, null);
    if (c.err != null) { return val_lit(0, rty, true); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, p1);
    emit_s(c, " = store(");
    emit_s(c, &ss[0]);
    emit_s(c, ", ");
    emit_s(c, &bs[0]);
    emit_s(c, ");\n");
    char* la = fresh(c, null);
    if (c.err != null) { return val_lit(0, rty, true); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, la);
    emit_s(c, " = addr(");
    emit_s(c, &ss[0]);
    emit_s(c, ", 8:i64);\n");
    char* p2 = fresh(c, null);
    if (c.err != null) { return val_lit(0, rty, true); }
    char[160] lap;
    lap[0] = '%';
    copy_str(&lap[1], 159, la);
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, p2);
    emit_s(c, " = store(");
    emit_s(c, &lap[0]);
    emit_s(c, ", ");
    emit_s(c, &cfs[0]);
    emit_s(c, ");\n");
    slot.ty = ty_agg(c, sai);
    return slot;
}

// ── function values (decision 5) ────────────────────────────────────────────

struct Cap
{
    Node* decl;
    char* src;
    Val v;
    TyInfo ty;
    long off;
}

fn bool decl_inside(Node* d, Node* top)
{
    Node* p = d;
    while (p != null)
    {
        if (p == top) { return true; }
        p = p.parent;
    }
    return false;
}

// Idents in the lambda body that resolve to bindings of the enclosing
// function: those are the environment's fields.
fn void cap_walk(Ctx* c, Node* n, Node* lam, Cap* caps, int* nc)
{
    if (n == null || c.err != null) { return; }
    if (n.kind == Nk.N_EXPR_IDENT && n.resolved != null &&
        !decl_inside(n.resolved, lam))
    {
        char* src = c.names.text(n.name_id);
        Val* v = src != null ? lookup_var(c, src) : null;
        if (v != null && v.ty.set)
        {
            bool have = false;
            for (int i = 0; i < *nc; i++)
            {
                if (caps[i].decl == n.resolved) { have = true; break; }
            }
            if (!have)
            {
                if (*nc >= 16)
                {
                    fail(c, n, (char*)"more than 16 captured variables in one closure");
                    return;
                }
                caps[*nc].decl = n.resolved;
                caps[*nc].src = src;
                caps[*nc].v = *v;
                caps[*nc].ty = v.ty;
                caps[*nc].off = 0;
                *nc = *nc + 1;
            }
        }
    }
    for (usz i = 0; i < n.child_count; i++)
    {
        cap_walk(c, n.children[i], lam, caps, nc);
        if (c.err != null) { return; }
    }
}

// Capture offsets inside an environment block: 8-byte-aligned fields in
// walk order. Shared by the fill site (handle) and the load site (arm
// def) so both sides agree on the layout.
fn void cap_layout(Cap* caps, int nc, long* total)
{
    long t = 0;
    for (int i = 0; i < nc; i++)
    {
        caps[i].off = t;
        long csz = ty_size_of(&caps[i].ty);
        t = t + ((csz + 7) / 8) * 8;
    }
    if (t <= 0) { t = 8; }
    *total = t;
}

// A parameter used in callee position needs its real function type; an
// i64 default there would be a lie, so the lambda refuses instead.
fn bool param_called(Node* body, Node* pat)
{
    if (body == null || pat == null || pat.kind != Nk.N_PAT_IDENT) { return false; }
    if (body.kind == Nk.N_EXPR_CALL && body.child_count > 0 &&
        body.children[0] != null && body.children[0].resolved == pat) { return true; }
    for (usz i = 0; i < body.child_count; i++)
    {
        if (param_called(body.children[i], pat)) { return true; }
    }
    return false;
}

fn bool gen_seen(Ctx* c, char* nm)
{
    for (int i = 0; i < c.gen_n; i++)
    {
        if (same(&c.gen_names[i][0], nm)) { return true; }
    }
    return false;
}

fn void gen_mark(Ctx* c, char* nm)
{
    if (c.gen_n >= 64) { return; }
    copy_str(&c.gen_names[c.gen_n][0], 128, nm);
    c.gen_n = c.gen_n + 1;
}

fn bool gdef_seen(Ctx* c, char* nm)
{
    for (int i = 0; i < c.gdef_n; i++)
    {
        if (same(c.gdef_names[i], nm)) { return true; }
    }
    return false;
}

fn void gdef_mark(Ctx* c, char* nm)
{
    if (c.gdef_n >= c.gdef_cap)
    {
        int ncap = c.gdef_cap == 0 ? 128 : c.gdef_cap * 2;
        char** nn = (char**)realloc(c.gdef_names, (usz)ncap * char*::size);
        if (nn == null) { return; } // no room: behave like the old overflow
        c.gdef_names = nn;
        c.gdef_cap = ncap;
    }
    char* slot = (char*)malloc(96);
    if (slot == null) { return; }
    copy_str(slot, 96, nm);
    c.gdef_names[c.gdef_n] = slot;
    c.gdef_n = c.gdef_n + 1;
}

// `@<fn>.clo(%env: ptr, %a0: T, ...) -> R`: the adapter a top-level
// function gets when it becomes a value — it ignores the environment and
// calls the target directly, so every closure shares the (env, args...)
// calling convention.
fn void emit_adapter(Ctx* c, FnEnt* fe, char* adn)
{
    Buf lb;
    buf_init(&lb);
    Buf* scur = c.cur;
    c.cur = &lb;
    int sd = c.depth;
    c.depth = 0;
    c.gen_depth = c.gen_depth + 1; // a generated def: performs may outlive handles
    emit_s(c, "  def @");
    emit_s(c, adn);
    emit_s(c, "(%env: ptr");
    for (int i = 0; i < fe.arity; i++)
    {
        char[32] pn;
        snprintf(&pn[0], 32, ", %%a%d: ", i);
        emit_s(c, &pn[0]);
        emit_s(c, &fe.param_ty[i].air[0]);
    }
    emit_s(c, ") -> ");
    emit_s(c, &fe.res.air[0]);
    emit_s(c, " as ^done {\n");
    c.depth = 1;
    if (fe.eff)
    {
        // An effectful target takes the handler stack as its first
        // parameter; the closure's env field carries the handler context
        // captured when the value was created (to_closure stores it).
        emit_s(c, "    let %ehp = load(%env) : ptr;\n");
    }
    emit_s(c, "    let %r = call @");
    emit_s(c, fe.name);
    emit_s(c, "(");
    if (fe.eff) { emit_s(c, "%ehp"); if (fe.arity > 0) { emit_s(c, ", "); } }
    for (int i = 0; i < fe.arity; i++)
    {
        char[32] pn;
        if (i > 0) { snprintf(&pn[0], 32, ", %%a%d", i); }
        else { snprintf(&pn[0], 32, "%%a%d", i); }
        emit_s(c, &pn[0]);
    }
    emit_s(c, ");\n");
    emit_s(c, "    \xe2\x9f\xa8 %r | ^done\xe2\x9f\xa9\n");
    c.depth = 0;
    emit_s(c, "  }\n");
    c.gen_depth = c.gen_depth - 1;
    c.cur = scur;
    c.depth = sd;
    buf_add(&c.gen, lb.data);
    buf_free(&lb);
}

// A top-level function used as a value: its adapter plus a dummy
// environment, packed into a {fn, env} data-stack slot.
fn Val to_closure(Ctx* c, FnEnt* fe, char* preferred, TyInfo* exp, Node* at)
{
    if (fe == null)
    {
        fail(c, at, (char*)"function value has no target");
        return val_lit(0, ty_default(), false);
    }
    char[160] adn;
    snprintf(&adn[0], 160, "%s.clo", fe.name);
    if (!gen_seen(c, &adn[0]))
    {
        gen_mark(c, &adn[0]);
        emit_adapter(c, fe, &adn[0]);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
    }
    Val slot = emit_stack_slot(c, 16, preferred);
    if (c.err != null) { return slot; }
    if (exp != null && exp.set && exp.agg != null) { slot.ty = *exp; }
    else
    {
        AggInfo* fai = fn_agg_of(c, null);
        if (fai == null) { return slot; }
        slot.ty = ty_agg(c, fai);
    }
    char[160] ss;
    val_str(&slot, &ss[0], 160);
    char* p0 = fresh(c, null);
    if (c.err != null) { return slot; }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, p0);
    emit_s(c, " = addr(");
    emit_s(c, &ss[0]);
    emit_s(c, ", 0:i64);\n");
    char* fpn = fresh(c, null);
    if (c.err != null) { return slot; }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, fpn);
    emit_s(c, " = fnptr(@");
    emit_s(c, &adn[0]);
    emit_s(c, ") : ptr;\n");
    char* u1 = fresh(c, null);
    if (c.err != null) { return slot; }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, u1);
    emit_s(c, " = store(%");
    emit_s(c, p0);
    emit_s(c, ", %");
    emit_s(c, fpn);
    emit_s(c, ");\n");
    char* p1 = fresh(c, null);
    if (c.err != null) { return slot; }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, p1);
    emit_s(c, " = addr(");
    emit_s(c, &ss[0]);
    emit_s(c, ", 8:i64);\n");
    if (fe.eff)
    {
        // The env field IS the handler stack the value was created under —
        // the adapter loads it as the target's %ehp first parameter. Stored
        // directly: AIR 4 has no copy instruction (a `let %a = %b` rename is
        // rejected by the checker as a value alone).
        char* hpn = hp_var(c, at);
        if (c.err != null) { return slot; }
        char* u2 = fresh(c, null);
        if (c.err != null) { return slot; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, u2);
        emit_s(c, " = store(%");
        emit_s(c, p1);
        emit_s(c, ", %");
        emit_s(c, hpn);
        emit_s(c, ");\n");
        return slot;
    }
    char* env = fresh(c, null);
    if (c.err != null) { return slot; }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, env);
    emit_s(c, " = stack(1:i64) : ptr;\n");
    char* u2 = fresh(c, null);
    if (c.err != null) { return slot; }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, u2);
    emit_s(c, " = store(%");
    emit_s(c, p1);
    emit_s(c, ", %");
    emit_s(c, env);
    emit_s(c, ");\n");
    return slot;
}

// A lambda lowers to its own generated def (env-first, like the adapters)
// plus a {fn, env} slot. Captures live in a data-stack environment when
// the lambda does not escape its creating function; an escaping capturing
// lambda needs a heap box and is refused until externs land.
fn Val lower_lambda(Ctx* c, Node* e, char* preferred, TyInfo* exp) @noinline
{
    TyInfo rty = ty_unset();
    {
        AggInfo* fai = fn_agg_of(c, null);
        if (fai != null) { rty = ty_agg(c, fai); }
    }
    // Signature: the expected arrow first (its agg carries the ty-fn node),
    // then the lambda's own annotations.
    TyInfo[MAX_PARAMS] ps;
    int np = 0;
    TyInfo lrt = ty_unset();
    bool have = false;
    if (exp != null && exp.set && exp.agg != null &&
        exp.agg.decl != null && exp.agg.decl.kind == Nk.N_TY_FN)
    {
        have = fn_arrow(c, exp.agg.decl, &ps[0], &np, &lrt);
        if (!have) { np = 0; lrt = ty_unset(); }
    }
    if (e.type_ann != null)
    {
        TyInfo rt2 = ty_unset();
        if (ty_from_node(e.type_ann, c, &rt2) == 0) { lrt = rt2; }
    }
    // Structure: one clause (or DECL_PARAM list) plus the body.
    Node*[MAX_PARAMS] pats;
    Node*[MAX_PARAMS] tns;
    int npp = 0;
    Node* clause = null;
    Node* body = null;
    for (usz i = 0; i < e.child_count; i++)
    {
        Node* ch = e.children[i];
        if (ch == null) { continue; }
        if (ch.kind == Nk.N_DECL_PARAM)
        {
            if (npp >= MAX_PARAMS) { break; }
            Node* pat = ch.child_count > 0 ? ch.children[0] : null;
            pats[npp] = pat;
            tns[npp] = ch.type_ann != null ? ch.type_ann : (pat != null ? pat.type_ann : null);
            npp = npp + 1;
        }
        else if (ch.kind == Nk.N_CLAUSE)
        {
            if (clause != null)
            {
                fail(c, e, (char*)"multi-clause lambdas are not yet lowered to AIR 4");
                return val_lit(0, rty, false);
            }
            clause = ch;
        }
        else { body = ch; }
    }
    if (clause != null)
    {
        if (clause.child_count < 2)
        {
            fail(c, e, (char*)"lambda without a body");
            return val_lit(0, rty, false);
        }
        if (clause.child_count >= 3 && clause.children[1].kind == Nk.N_GUARD)
        {
            fail(c, e, (char*)"lambda guards are not yet lowered to AIR 4");
            return val_lit(0, rty, false);
        }
        Node* cp = clause.children[0];
        npp = 0;
        if (cp.kind == Nk.N_PAT_TUPLE)
        {
            for (usz i = 0; i < cp.child_count && npp < MAX_PARAMS; i++)
            {
                pats[npp] = cp.children[i];
                tns[npp] = cp.children[i] != null ? cp.children[i].type_ann : null;
                npp = npp + 1;
            }
        }
        else if (cp.kind == Nk.N_PAT_IDENT || cp.kind == Nk.N_PAT_WILDCARD)
        {
            pats[0] = cp;
            tns[0] = cp.kind == Nk.N_PAT_IDENT ? cp.type_ann : null;
            npp = 1;
        }
        else
        {
            fail(c, cp, (char*)"unsupported lambda parameter pattern");
            return val_lit(0, rty, false);
        }
        body = clause.children[clause.child_count - 1];
    }
    if (body == null)
    {
        fail(c, e, (char*)"lambda without a body");
        return val_lit(0, rty, false);
    }
    // Fill missing parameter types from the lambda's own annotations; an
    // untyped parameter defaults to i64 the way Pride's numeric unification
    // vars do — unless the body calls it, where the function type matters.
    if (!have) { np = npp; }
    for (int i = 0; i < np; i++)
    {
        if (ps[i].set) { continue; }
        Node* tn = i < npp ? tns[i] : null;
        if (tn != null && ty_from_node(tn, c, &ps[i]) == 0 && ps[i].set) { continue; }
        if (i < npp && param_called(body, pats[i]))
        {
            fail(c, e, (char*)"lambda parameter needs a type");
            return val_lit(0, rty, false);
        }
        ps[i] = ty_default();
    }
    if (np != npp)
    {
        fail(c, e, (char*)"lambda parameters do not match its function type");
        return val_lit(0, rty, false);
    }
    if (!lrt.set) { lrt = infer_ty(c, body); }
    if (!lrt.set) { lrt = ty_default(); }
    if (exp != null && exp.set && exp.agg != null) { rty = *exp; }

    // Captures: bindings of the creating function the body reads.
    Cap[16] caps;
    int nc = 0;
    cap_walk(c, e, e, &caps[0], &nc);
    if (c.err != null) { return val_lit(0, rty, false); }
    Val envv = val_lit(0, ty_ptr(c, ty_unset()), true);
    bool has_env = nc > 0;
    if (has_env)
    {
        Node* par = e.parent;
        bool direct = par != null && par.kind == Nk.N_EXPR_CALL;
        bool noesc = (e.flags & pfront_core::NF_NOESCAPE) != 0;
        long total = 0;
        for (int i = 0; i < nc; i++)
        {
            caps[i].off = total;
            long csz = ty_size_of(&caps[i].ty);
            total = total + ((csz + 7) / 8) * 8;
        }
        if (total <= 0) { total = 8; }
        if (!direct && !noesc)
        {
            // An escaping closure owns a heap box for its environment
            // (legacy `heap_box`: `call malloc(size)`, owned by the closure;
            // the reader is the same either way — only the allocation site
            // differs). malloc is an extern import, so this needs 11a.
            TyInfo[1] mpt;
            mpt[0] = ty_default();
            FnEnt* mfe = import_ent(c, e, (char*)"malloc", 1, &mpt[0], ty_ptr(c, ty_unset()));
            if (mfe == null) { return val_lit(0, rty, false); }
            char* mn = fresh(c, null);
            if (c.err != null) { return val_lit(0, rty, false); }
            char[32] szb;
            snprintf(&szb[0], 32, "%ld:i64", total);
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, mn);
            emit_s(c, " = call @malloc(");
            emit_s(c, &szb[0]);
            emit_s(c, ");\n");
            envv = val_name(mn, ty_ptr(c, ty_unset()));
        }
        else
        {
            envv = emit_stack_slot(c, total, null);
        }
        if (c.err != null) { return val_lit(0, rty, false); }
        char[160] es;
        val_str(&envv, &es[0], 160);
        for (int i = 0; i < nc; i++)
        {
            char[64] ob;
            snprintf(&ob[0], 64, "%d", (int)caps[i].off);
            char* an = fresh(c, null);
            if (c.err != null) { return val_lit(0, rty, false); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, an);
            emit_s(c, " = addr(");
            emit_s(c, &es[0]);
            emit_s(c, ", ");
            emit_s(c, &ob[0]);
            emit_s(c, ":i64);\n");
            char* vn = fresh(c, null);
            if (c.err != null) { return val_lit(0, rty, false); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, vn);
            emit_s(c, " = store(%");
            emit_s(c, an);
            emit_s(c, ", ");
            char[160] vs;
            val_str(&caps[i].v, &vs[0], 160);
            emit_s(c, &vs[0]);
            emit_s(c, ");\n");
        }
    }

    // The generated def: its own buffer so a nested lambda appends after
    // this one completes instead of interleaving with its body.
    c.lam_n = c.lam_n + 1;
    char[192] lnm;
    {
        char[96] fnm;
        fnm[0] = 0;
        if (c.fn_decl != null && c.fn_decl.name_id != 0)
        {
            char* t = c.names.text(c.fn_decl.name_id);
            if (t != null) { copy_str(&fnm[0], 96, t); }
        }
        if (fnm[0] == 0) { copy_str(&fnm[0], 96, "fn"); }
        snprintf(&lnm[0], 192, "%s.lam%d", &fnm[0], (int)c.lam_n);
    }
    Buf lb;
    buf_init(&lb);
    Buf* scur = c.cur;
    c.cur = &lb;
    int sd = c.depth;
    c.depth = 0;
    c.gen_depth = c.gen_depth + 1; // a generated def: performs may outlive handles
    bool sterm = c.terminated;
    TyInfo sres = c.res;
    Node* sfn = c.fn_decl;
    int sarity = c.arity;
    int svarn = c.var_n;
    int sscope = c.scope;
    int sjoin = c.join_n;
    int sloop = c.loop_n;
    int sreg = c.region_n;
    c.terminated = false;
    c.res = lrt;
    c.fn_decl = e;
    c.arity = np;
    emit_s(c, "  def @");
    emit_s(c, &lnm[0]);
    emit_s(c, "(%env: ptr");
    for (int i = 0; i < np; i++)
    {
        char[32] pn;
        snprintf(&pn[0], 32, ", %%a%d: ", i);
        emit_s(c, &pn[0]);
        emit_s(c, &ps[i].air[0]);
    }
    emit_s(c, ") -> ");
    emit_s(c, &lrt.air[0]);
    emit_s(c, " as ^done {\n");
    c.depth = 1;
    if (has_env)
    {
        for (int i = 0; i < nc; i++)
        {
            char[64] ob;
            snprintf(&ob[0], 64, "%d", (int)caps[i].off);
            char[32] cn;
            snprintf(&cn[0], 32, "ec%d", i);
            char* an = fresh(c, &cn[0]);
            if (c.err != null) { break; }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, an);
            emit_s(c, " = addr(%env, ");
            emit_s(c, &ob[0]);
            emit_s(c, ":i64);\n");
            char[32] vn0;
            snprintf(&vn0[0], 32, "ev%d", i);
            char* vn = fresh(c, &vn0[0]);
            if (c.err != null) { break; }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, vn);
            emit_s(c, " = load(%");
            emit_s(c, an);
            emit_s(c, ") : ");
            emit_s(c, &caps[i].ty.air[0]);
            emit_s(c, ";\n");
            reg_var(c, caps[i].src, val_name(vn, caps[i].ty));
        }
    }
    for (int i = 0; i < np; i++)
    {
        char[32] pn;
        snprintf(&pn[0], 32, "a%d", i);
        Val pv = val_name(&pn[0], ps[i]);
        Node* pat = i < npp ? pats[i] : null;
        if (pat == null || pat.kind == Nk.N_PAT_WILDCARD) { continue; }
        if (pat.kind == Nk.N_PAT_IDENT)
        {
            char* src = c.names.text(pat.name_id);
            reg_var(c, src, pv);
        }
        else { bind_pat_idents(c, pat, pv); }
        if (c.err != null) { break; }
    }
    if (c.err == null)
    {
        region_push(c);
        emit_end(c, body, dest_done());
        region_pop(c);
    }
    if (c.err == null)
    {
        c.depth = 0;
        emit_s(c, "  }\n");
    }
    c.cur = scur;
    c.depth = sd;
    c.terminated = sterm;
    c.res = sres;
    c.fn_decl = sfn;
    c.arity = sarity;
    c.var_n = svarn;
    c.scope = sscope;
    c.join_n = sjoin;
    c.loop_n = sloop;
    c.region_n = sreg;
    c.gen_depth = c.gen_depth - 1;
    if (c.err != null) { buf_free(&lb); return val_lit(0, rty, false); }
    buf_add(&c.gen, lb.data);
    buf_free(&lb);

    // The closure slot: {fnptr, env}.
    Val slot = emit_stack_slot(c, 16, preferred);
    if (c.err != null) { return slot; }
    slot.ty = rty;
    char[160] ss;
    val_str(&slot, &ss[0], 160);
    char* p0 = fresh(c, null);
    if (c.err != null) { return slot; }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, p0);
    emit_s(c, " = addr(");
    emit_s(c, &ss[0]);
    emit_s(c, ", 0:i64);\n");
    char* fpn = fresh(c, null);
    if (c.err != null) { return slot; }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, fpn);
    emit_s(c, " = fnptr(@");
    emit_s(c, &lnm[0]);
    emit_s(c, ") : ptr;\n");
    char* u1 = fresh(c, null);
    if (c.err != null) { return slot; }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, u1);
    emit_s(c, " = store(%");
    emit_s(c, p0);
    emit_s(c, ", %");
    emit_s(c, fpn);
    emit_s(c, ");\n");
    char* p1 = fresh(c, null);
    if (c.err != null) { return slot; }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, p1);
    emit_s(c, " = addr(");
    emit_s(c, &ss[0]);
    emit_s(c, ", 8:i64);\n");
    if (has_env)
    {
        char* u2 = fresh(c, null);
        if (c.err != null) { return slot; }
        char[160] es;
        val_str(&envv, &es[0], 160);
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, u2);
        emit_s(c, " = store(%");
        emit_s(c, p1);
        emit_s(c, ", ");
        emit_s(c, &es[0]);
        emit_s(c, ");\n");
    }
    else
    {
        char* env2 = fresh(c, null);
        if (c.err != null) { return slot; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, env2);
        emit_s(c, " = stack(1:i64) : ptr;\n");
        char* u2 = fresh(c, null);
        if (c.err != null) { return slot; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, u2);
        emit_s(c, " = store(%");
        emit_s(c, p1);
        emit_s(c, ", %");
        emit_s(c, env2);
        emit_s(c, ");\n");
    }
    return slot;
}

// ── effects (decision 6): a runtime handler stack ──────────────────────────
//
// Every function with an effect row takes a handler-stack pointer (the
// `$hp` binding). A `handle` builds a frame on its data stack — {parent,
// depth, count} then {id, fn, env} entries — and rebinds `$hp` for the
// body. A `perform` walks the chain (depth counts frames) and calls the
// arm carrying its operation id; the arm's return IS the resumption value,
// so a tail `resume(x)` / `k(x)` is identity. An empty chain traps: an
// unhandled effect is a runtime type error.

fn void eff_join_hdr(Ctx* c, char* lbl, char* params)
{
    emit_indent(c);
    emit_s(c, "join ^");
    emit_s(c, lbl);
    emit_s(c, "(");
    emit_s(c, params);
    emit_s(c, ") {\n");
    c.depth = c.depth + 1;
}

fn void eff_join_entry(Ctx* c, char* entry)
{
    c.depth = c.depth - 1;
    emit_indent(c);
    emit_s(c, "} in {\n");
    c.depth = c.depth + 1;
    emit_indent(c);
    emit_s(c, entry);
    c.depth = c.depth - 1;
    emit_indent(c);
    emit_s(c, "}\n");
}

// ── The HOSE wire protocol (rung 15b, `wire_effects`) ──────────────────────
// perform / handle / resume lower onto runtime/pride_hose.c's __pride_*
// entry points (docs/specs/RUNTIME_ABI.md §4a). Every value that crosses
// the boundary travels BOXED — a pointer to its storage — because AIR 4
// has no ptr <-> integer conversion (decision 2); the arm reads its
// arguments back with `load` at their own type. The fixed-max call form
// pads to the extern's declared arity (scratch boxes / zero tags); the C
// side reads only the counts.

// let %<fresh> = call @<sym>(<args>); — a call's result type comes from
// the declaration, so an AIR 4 call binding carries no annotation.
fn char* emit_hose_call(Ctx* c, char* sym, char* args)
{
    char* n = fresh(c, null);
    if (c.err != null) { return (char*)""; }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, n);
    emit_s(c, " = call @");
    emit_s(c, sym);
    emit_s(c, "(");
    emit_s(c, args);
    emit_s(c, ");\n");
    return n;
}

// let %<fresh> = stack(<sz>:i64) : ptr; — the box a value travels in.
fn char* emit_hose_box(Ctx* c, long bsz)
{
    char* n = fresh(c, null);
    if (c.err != null) { return (char*)""; }
    char[32] sb;
    snprintf(&sb[0], 32, "%ld", bsz);
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, n);
    emit_s(c, " = stack(");
    emit_s(c, &sb[0]);
    emit_s(c, ":i64) : ptr;\n");
    return n;
}

// let %<fresh> = store(%<box>, <val>);
fn void emit_hose_store(Ctx* c, char* box, char* vs)
{
    char* n = fresh(c, null);
    if (c.err != null) { return; }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, n);
    emit_s(c, " = store(%");
    emit_s(c, box);
    emit_s(c, ", ");
    emit_s(c, vs);
    emit_s(c, ");\n");
}

// let %<fresh> = load(%<box>) : <ty>; — the return trip.
fn char* emit_hose_load(Ctx* c, char* box, TyInfo t)
{
    char* n = fresh(c, null);
    if (c.err != null) { return (char*)""; }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, n);
    emit_s(c, " = load(%");
    emit_s(c, box);
    emit_s(c, ") : ");
    emit_s(c, &t.air[0]);
    emit_s(c, ";\n");
    return n;
}

// A box holds one AIR value; every representable type fits 8 bytes
// (aggregates travel as their ptr).
fn long hose_box_size(TyInfo* t)
{
    long bsz = ty_size_of(t);
    if (bsz < 8) { bsz = 8; }
    return bsz;
}

// The §4a extern shapes — one fixed declaration per symbol, registered
// on first use. push: (fid, nops,16 op tags); perform: (op_id, nargs,
//8 slots); arm args come back as boxes.
fn FnEnt* hose_push_ent(Ctx* c, Node* at)
{
    TyInfo[18] p;
    for (int i = 0; i < 18; i++) { p[i] = ty_default(); }
    return import_ent(c, at, "__pride_push_handler", 18, &p[0], ty_default());
}

fn FnEnt* hose_perform_ent(Ctx* c, Node* at)
{
    TyInfo[10] p;
    p[0] = ty_default();
    p[1] = ty_default();
    for (int i = 0; i < 8; i++) { p[2 + i] = ty_ptr(c, ty_unset()); }
    return import_ent(c, at, "__pride_perform", 10, &p[0], ty_ptr(c, ty_unset()));
}

fn FnEnt* hose_arm_arg_ent(Ctx* c, Node* at)
{
    TyInfo[1] p;
    p[0] = ty_default();
    return import_ent(c, at, "__pride_get_arm_arg", 1, &p[0], ty_ptr(c, ty_unset()));
}

fn FnEnt* hose_resume_ent(Ctx* c, Node* at)
{
    TyInfo[1] p;
    p[0] = ty_ptr(c, ty_unset());
    return import_ent(c, at, "__pride_resume", 1, &p[0], ty_ptr(c, ty_unset()));
}

fn FnEnt* hose_void_ent(Ctx* c, Node* at, char* sym)
{
    // pop_handler / complete: the C side returns void; AIR needs a result
    // type, so the declaration reads the (unused) register as ptr.
    return import_ent(c, at, sym, 0, null, ty_ptr(c, ty_unset()));
}

// `resume v` on the wire: box the value, hand it to the engine, and
// produce the (unreachable) result the arm's continuation would carry —
// resume restores the suspended computation and never returns.
fn Val emit_resume(Ctx* c, Val v, TyInfo want, Node* at)
{
    TyInfo wt = ty_unset();
    if (want.set) { wt = want; }
    else if (v.ty.set) { wt = v.ty; }
    else { wt = ty_default(); }
    if (!coerce(c, &v, wt, at)) { return val_lit(0, wt, false); }
    char* bx = emit_hose_box(c, hose_box_size(&wt));
    if (c.err != null) { return val_lit(0, wt, false); }
    char[192] vs;
    val_str(&v, &vs[0], 192);
    emit_hose_store(c, bx, &vs[0]);
    if (c.err != null) { return val_lit(0, wt, false); }
    if (hose_resume_ent(c, at) == null) { return val_lit(0, wt, false); }
    char[160] ra;
    snprintf(&ra[0], 160, "%%%s", bx);
    char* rr = emit_hose_call(c, "__pride_resume", &ra[0]);
    if (c.err != null) { return val_lit(0, wt, false); }
    char* vn = emit_hose_load(c, rr, wt);
    if (c.err != null) { return val_lit(0, wt, false); }
    return val_name(vn, wt);
}

// `perform E.op(args)` on the wire: box the arguments, call
// __pride_perform(op_id, nargs, slots…), unbox the resumption value the
// arm handed back.
fn Val wire_perform(Ctx* c, Node* e, char* effnm, char* opnm, int arg0,
                    char* preferred, TyInfo* exp)
{
    Node* op = find_effect_op(c, effnm, opnm);
    if (op == null)
    {
        fail(c, e, (char*)"perform of an unknown effect operation");
        return val_lit(0, ty_default(), false);
    }
    TyInfo[MAX_PARAMS] ps;
    int np = 0;
    TyInfo ret = ty_unset();
    if (!eff_op_sig(c, op, &ps[0], &np, &ret))
    {
        fail(c, e, (char*)"effect operation signature is not representable in AIR 4");
        return val_lit(0, ty_default(), false);
    }
    int opid = op_id_of(c, effnm, opnm);
    if (opid < 0)
    {
        fail(c, e, (char*)"too many effect operations");
        return val_lit(0, ty_default(), false);
    }
    int nargs = (int)e.child_count - arg0;
    if (nargs != np)
    {
        open_trap(c, e);
        return val_lit(0, ret, true);
    }
    if (np > 8)
    {
        fail(c, e, (char*)"effect operation has more than 8 arguments");
        return val_lit(0, ty_default(), false);
    }
    // Direct dispatch (rung 27): the innermost active frame whose tags
    // contain this op — lexically inside its body, not inside a generated
    // def or an arm — inlines the arm at the perform site. No chain walk,
    // no re-entry: the arm's tail resume IS the perform's value.
    int dframe = -1;
    int dslot = -1;
    if (c.gen_depth == 0 && !c.hose_direct)
    {
        for (int i = c.hose_n - 1; i >= 0 && dframe < 0; i--)
        {
            for (int k = 0; k < c.hose_tag_n[i]; k++)
            {
                if (c.hose_tag[i * 16 + k] == opid) { dframe = i; dslot = k; }
            }
        }
    }
    if (dframe >= 0)
    {
        Node* arm = c.hose_arm[dframe * 16 + dslot];
        if (arm == null) { fail(c, e, (char*)"handler arm lost"); return val_lit(0, ty_default(), false); }
        Node*[MAX_PARAMS + 1] bind;
        int nb = arm_binders(arm, &bind[0], MAX_PARAMS + 1);
        arm_rewindow(&bind[0], &nb, np);
        if (nb < 0 || (nb != np && nb != np + 1))
        {
            fail(c, arm, (char*)"handler arm arity does not match the operation");
            return val_lit(0, ty_default(), false);
        }
        Node* abody = arm.child_count > 0 ? arm.children[arm.child_count - 1] : null;
        if (abody == null)
        {
            fail(c, arm, (char*)"handler arm without a body");
            return val_lit(0, ty_default(), false);
        }
        int sarity2 = c.arity;
        Node* sk2 = c.k_pat;
        TyInfo sres2 = c.res;
        bool sd2 = c.hose_direct;
        c.arity = np;
        c.k_pat = (nb == np + 1) ? bind[np] : null;
        c.res = ret;
        c.hose_direct = true;
        region_push(c);
        for (int k = 0; k < np; k++)
        {
            Node* b = bind[k];
            if (b == null || b.kind != Nk.N_PAT_IDENT) { continue; }
            TyInfo want = ps[k];
            Val a = lower_val(c, e.children[k + arg0], null, want.set ? &want : null);
            if (c.err == null && !coerce(c, &a, want, e.children[k + arg0])) { }
            if (c.err != null) { region_pop(c); c.arity = sarity2; c.k_pat = sk2; c.res = sres2; c.hose_direct = sd2; return val_lit(0, ty_default(), false); }
            reg_var(c, c.names.text(b.name_id), a);
            if (c.err != null) { region_pop(c); c.arity = sarity2; c.k_pat = sk2; c.res = sres2; c.hose_direct = sd2; return val_lit(0, ty_default(), false); }
        }
        Val av = lower_val(c, abody, preferred, ret.set ? &ret : exp);
        region_pop(c);
        c.arity = sarity2;
        c.k_pat = sk2;
        c.res = sres2;
        c.hose_direct = sd2;
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        if (ret.set) { (void)coerce(c, &av, ret, abody); }
        return av;
    }
    // Runtime walk: mark exactly the innermost frame whose tags match —
    // the walk consults that frame and stops; frames it skips (or outer
    // matches it never reaches) need not exist for this perform.
    for (int m = c.hose_n - 1; m >= 0; m--)
    {
        int k;
        for (k = 0; k < c.hose_tag_n[m]; k++)
        {
            if (c.hose_tag[m * 16 + k] == opid) { break; }
        }
        if (k < c.hose_tag_n[m]) { c.hose_seen[m] = true; break; }
    }
    if (hose_perform_ent(c, e) == null) { return val_lit(0, ty_default(), false); }
    char* pad = emit_hose_box(c, 8);
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    char[4096] slots;
    slots[0] = 0;
    for (int i = 0; i < 8; i++)
    {
        if (i > 0) { append_str(&slots[0], 4096, ", "); }
        if (i < np)
        {
            TyInfo want = ps[i];
            Val a = lower_val(c, e.children[i + arg0], null, want.set ? &want : null);
            if (c.err != null) { return val_lit(0, ret, false); }
            if (!coerce(c, &a, want, e.children[i + arg0])) { return val_lit(0, ret, false); }
            char* bx = emit_hose_box(c, hose_box_size(&want));
            if (c.err != null) { return val_lit(0, ret, false); }
            char[192] vs;
            val_str(&a, &vs[0], 192);
            emit_hose_store(c, bx, &vs[0]);
            if (c.err != null) { return val_lit(0, ret, false); }
            append_str(&slots[0], 4096, "%");
            append_str(&slots[0], 4096, bx);
        }
        else
        {
            append_str(&slots[0], 4096, "%");
            append_str(&slots[0], 4096, pad);
        }
    }
    char[4352] fargs;
    snprintf(&fargs[0], 4352, "%d:i64, %d:i64, %s", opid, nargs, &slots[0]);
    char* res = emit_hose_call(c, "__pride_perform", &fargs[0]);
    if (c.err != null) { return val_lit(0, ret, false); }
    char* vn = emit_hose_load(c, res, ret);
    if (c.err != null) { return val_lit(0, ret, false); }
    return val_name(vn, ret);
}

fn Val lower_perform(Ctx* c, Node* e, char* preferred, TyInfo* exp)
{
    if (e.child_count < 1)
    {
        fail(c, e, (char*)"malformed perform");
        return val_lit(0, ty_default(), false);
    }
    Node* path = e.children[0];
    char[64] effnm;
    char[64] opname;
    effnm[0] = 0;
    opname[0] = 0;
    if (path != null && path.child_count >= 2)
    {
        char* a = c.names.text(path.children[0].name_id);
        char* b = c.names.text(path.children[1].name_id);
        if (a != null) { copy_str(&effnm[0], 64, a); }
        if (b != null) { copy_str(&opname[0], 64, b); }
    }
    if (effnm[0] == 0 || opname[0] == 0)
    {
        fail(c, e, (char*)"perform of an unknown effect operation");
        return val_lit(0, ty_default(), false);
    }
    return wire_perform(c, e, &effnm[0], &opname[0], 1, preferred, exp);
}

// `State.get()` — a method whose receiver is an effect declaration.
fn Val lower_perform_method(Ctx* c, Node* e, char* preferred, TyInfo* exp)
{
    Node* recv = e.children[0];
    char* effnm = c.names.text(recv.name_id);
    char* opnm = c.names.text(e.name_id);
    if (effnm == null || opnm == null)
    {
        fail(c, e, (char*)"perform of an unknown effect operation");
        return val_lit(0, ty_default(), false);
    }
    return wire_perform(c, e, effnm, opnm, 1, preferred, exp);
}

// `resume x` — hand the value to the engine; the arm's continuation is
// abandoned (resume restores the suspended computation and never returns),
// so the binding it produces exists only to keep the arm well typed.
fn Val lower_resume(Ctx* c, Node* e, char* preferred, TyInfo* exp)
{
    if (e.child_count < 1)
    {
        fail(c, e, (char*)"resume without a value");
        return val_lit(0, ty_default(), false);
    }
    TyInfo want = ty_unset();
    if (exp != null && exp.set) { want = *exp; }
    else if (c.res.set) { want = c.res; }
    Val v = lower_val(c, e.children[0], preferred, want.set ? &want : null);
    if (c.err != null) { return v; }
    // An inline (direct) arm never suspends: the resume value IS the
    // perform's result — hand it straight back.
    if (c.hose_direct) { return v; }
    return emit_resume(c, v, want, e.children[0]);
}

// Collect an arm's binder patterns (op arguments + optional continuation).
// Returns the binder count, or -1 on a shape the v1 lowering refuses.
fn int arm_binders(Node* arm, Node** out, int cap)
{
    int nb = 0;
    for (usz i = 1; i + 1 < arm.child_count; i++)
    {
        Node* b = arm.children[i];
        if (b == null) { continue; }
        if (b.kind == Nk.N_PAT_TUPLE)
        {
            for (usz k = 0; k < b.child_count; k++)
            {
                Node* sub = b.children[k];
                if (sub == null) { continue; }
                if (sub.kind == Nk.N_PAT_IDENT || sub.kind == Nk.N_PAT_WILDCARD)
                {
                    if (nb >= cap) { return -1; }
                    out[nb] = sub;
                    nb = nb + 1;
                }
            }
        }
        else if (b.kind == Nk.N_PAT_IDENT || b.kind == Nk.N_PAT_WILDCARD)
        {
            if (nb >= cap) { return -1; }
            out[nb] = b;
            nb = nb + 1;
        }
        else { return -1; }
    }
    return nb;
}

// An arm may carry extra binders the operation has no slot for (fx01
// writes `St.get u k` for a parameterless get; the front end accepts
// it and the body never reads the dummy). Keep the last np+1 binders —
// the np params immediately before k, then k itself.
fn void arm_rewindow(Node** bind, int* pnb, int np)
{
    int nb = *pnb;
    if (nb < 0 || nb <= np + 1) { return; }
    int drop = nb - (np + 1);
    for (int i = 0; i < np + 1; i++) { bind[i] = bind[i + drop]; }
    *pnb = np + 1;
}

// `handle body | arms` — build the frame, rebind `$hp`, lower the body.
// `| return(x) -> e` — a return arm: its first pattern is the bare
// `return` marker and it names no effect operation (legacy Low.is_ret_arm).
fn bool is_ret_arm(Ctx* c, Node* arm)
{
    if (arm == null || arm.kind != Nk.N_HANDLER_ARM) { return false; }
    for (usz i = 0; i < arm.child_count; i++)
    {
        Node* ch = arm.children[i];
        if (ch != null && ch.kind == Nk.N_MODULE_PATH) { return false; }
    }
    for (usz i = 0; i < arm.child_count; i++)
    {
        Node* ch = arm.children[i];
        if (ch == null) { continue; }
        if (pfront_core::is_pattern(ch.kind))
        {
            if (ch.kind != Nk.N_PAT_IDENT) { return false; }
            char* t = c.names.text(ch.name_id);
            return t != null && same(t, "return");
        }
        return false;
    }
    return false;
}

// The value pattern and body of a return arm (legacy Low.ret_arm_parts).
fn void ret_arm_parts(Node* arm, Node** pat, Node** body)
{
    *pat = null;
    *body = null;
    bool first = true;
    for (usz i = 0; i < arm.child_count; i++)
    {
        Node* ch = arm.children[i];
        if (ch == null) { continue; }
        if (pfront_core::is_pattern(ch.kind))
        {
            if (first) { first = false; continue; }   // the `return` marker
            if (*pat == null) { *pat = ch; }
            continue;
        }
        *body = ch;
    }
}

// `handle body | arms` on the wire (rung 15b): push a handler frame,
// dispatch on the engine's re-entry, run the body or an arm inline, and
// hand the result to the value join. `| return(x) -> e` maps the finished
// computation's value after the frame is popped (legacy Low.handle: the
// return arm runs outside the handler).
fn Val lower_handle(Ctx* c, Node* e, char* preferred, TyInfo* exp)
{
    if (e.child_count < 2)
    {
        fail(c, e, (char*)"handle without arms");
        return val_lit(0, ty_default(), false);
    }
    Node* body = e.children[0];
    Node*[16] arms;
    int narr = 0;
    Node* retarm = null;
    int[16] opids;
    for (usz i = 1; i < e.child_count; i++)
    {
        Node* a = e.children[i];
        if (a == null || a.kind != Nk.N_HANDLER_ARM)
        {
            fail(c, e, (char*)"unsupported handle arm");
            return val_lit(0, ty_default(), false);
        }
        if (is_ret_arm(c, a))
        {
            if (retarm != null)
            {
                fail(c, a, (char*)"two return arms in one handler");
                return val_lit(0, ty_default(), false);
            }
            retarm = a;
            continue;
        }
        if (narr >= 16)
        {
            fail(c, e, (char*)"more than16 handler arms");
            return val_lit(0, ty_default(), false);
        }
        // Resolve the arm now so bad arms fail before any emission.
        Node* path = a.child_count > 0 ? a.children[0] : null;
        char[64] effnm;
        char[64] opname;
        effnm[0] = 0;
        opname[0] = 0;
        if (path != null && path.child_count >= 2)
        {
            char* x = c.names.text(path.children[0].name_id);
            char* y = c.names.text(path.children[1].name_id);
            if (x != null) { copy_str(&effnm[0], 64, x); }
            if (y != null) { copy_str(&opname[0], 64, y); }
        }
        if (effnm[0] == 0 || opname[0] == 0)
        {
            fail(c, a, (char*)"handler arm is neither an effect operation nor a return arm");
            return val_lit(0, ty_default(), false);
        }
        // The resolver binds the arm's operation path to the declaration (an
        // effect may live in another module); the name search is the fallback.
        Node* op = null;
        if (path != null && path.child_count >= 2 && path.children[1] != null &&
            path.children[1].resolved != null && path.children[1].resolved.kind == Nk.N_DECL_EFFECT_OP)
        {
            op = path.children[1].resolved;
        }
        if (op == null) { op = find_effect_op(c, &effnm[0], &opname[0]); }
        if (op == null)
        {
            fail(c, a, (char*)"handler arm for an unknown effect operation");
            return val_lit(0, ty_default(), false);
        }
        TyInfo[MAX_PARAMS] aps;
        int anp = 0;
        TyInfo art = ty_unset();
        if (!eff_op_sig(c, op, &aps[0], &anp, &art))
        {
            fail(c, a, (char*)"effect operation signature is not representable in AIR 4");
            return val_lit(0, ty_default(), false);
        }
        Node*[MAX_PARAMS + 1] bind;
        int nb = arm_binders(a, &bind[0], MAX_PARAMS + 1);
        arm_rewindow(&bind[0], &nb, anp);
        if (nb < 0 || (nb != anp && nb != anp + 1))
        {
            fail(c, a, (char*)"handler arm arity does not match the operation");
            return val_lit(0, ty_default(), false);
        }
        int opid = op_id_of(c, &effnm[0], &opname[0]);
        if (opid < 0)
        {
            fail(c, e, (char*)"too many effect operations");
            return val_lit(0, ty_default(), false);
        }
        opids[narr] = opid;
        arms[narr] = a;
        narr = narr + 1;
    }

    // Reserve the value join's label first: the body buffer ends with a
    // jump to it.
    if (c.join_n >= MAX_JOINS)
    {
        fail(c, c.fn_decl, (char*)"too many joins in function");
        return val_lit(0, ty_default(), false);
    }
    char* lbl = fresh_prefixed(c, (char*)"air4_hj_", &c.label_n);
    if (c.err != null) { return val_lit(0, ty_default(), false); }

    // Rung 27 — open this handle's body window: performs and effectful
    // calls inside it decide whether the frame is ever consulted.
    if (c.hose_n >= 32)
    {
        fail(c, e, (char*)"handler nesting too deep");
        return val_lit(0, ty_default(), false);
    }
    int hfi = c.hose_n;
    c.hose_tag_n[hfi] = narr;
    for (int i = 0; i < narr; i++)
    {
        c.hose_tag[hfi * 16 + i] = opids[i];
        c.hose_arm[hfi * 16 + i] = arms[i];
    }
    c.hose_seen[hfi] = false;
    c.hose_n = c.hose_n + 1;
    bool elide = false;

    // Pre-lower the body AND everything that consumes its value into one
    // buffer: the post-body code (coerce, complete, return arm, the jump
    // to the value join) must sit inside the K of any join the body opens,
    // so it is written before those joins close. (Manual state save like
    // the old arm defs.)
    Buf bb;
    buf_init(&bb);
    Buf* scur = c.cur;
    int sd = c.depth;
    bool sterm = c.terminated;
    TyInfo sres = c.res;
    Node* sfn = c.fn_decl;
    int sarity = c.arity;
    int svarn = c.var_n;
    int sscope = c.scope;
    int sjoin = c.join_n;
    int sloop = c.loop_n;
    int sreg = c.region_n;
    Node* sk = c.k_pat;
    c.cur = &bb;
    c.depth = 0;
    c.terminated = false;
    c.k_pat = null;
    region_push(c);
    Val bv = lower_val(c, body, preferred, exp);

    // The handle's value type is the body's (pfront_infer: handle
    // evaluates to the type of its body); an expected type wins.
    TyInfo ht = ty_unset();
    if (c.err == null)
    {
        if (exp != null && exp.set) { ht = *exp; }
        else if (bv.ty.set) { ht = bv.ty; }
        else { ht = ty_default(); }
        if (!coerce(c, &bv, ht, body)) { }
    }
    // Rung 27 — the body consulted none of the tags: the frame is dead.
    // No complete pops it (none was pushed), and the join producer below
    // skips push and dispatch entirely.
    if (c.err == null) { elide = !c.hose_seen[hfi]; }
    // complete pops the frame before the return arm maps the value —
    // legacy IR_HANDLER_COMPLETE runs the arm outside the handler.
    if (c.err == null && !elide && hose_void_ent(c, e, (char*)"__pride_complete") == null) { }
    if (c.err == null)
    {
        if (!elide)
        {
            char* cp = emit_hose_call(c, "__pride_complete", "");
        }
        if (c.err == null && retarm != null)
        {
            Node* rp = null;
            Node* rb = null;
            ret_arm_parts(retarm, &rp, &rb);
            if (rb == null)
            {
                fail(c, retarm, (char*)"return arm without a body");
            }
            else
            {
                if (rp != null)
                {
                    bind_pat_idents(c, rp, bv);
                }
                if (c.err == null)
                {
                    Val rv = lower_val(c, rb, preferred, ht.set ? &ht : null);
                    if (c.err == null)
                    {
                        (void)coerce(c, &rv, ht, rb);
                        bv = rv;
                    }
                }
            }
        }
        if (c.err == null)
        {
            emit_indent(c);
            emit_s(c, "\xe2\x9f\xa8 ");
            {
                char[160] bvs;
                val_str(&bv, &bvs[0], 160);
                emit_s(c, &bvs[0]);
            }
            emit_s(c, " | ^");
            emit_s(c, lbl);
            emit_s(c, "\xe2\x9f\xa9\n");
        }
    }
    c.hose_n = hfi; // close the body window (the retarm lowers inside it)
    region_pop(c);
    c.cur = scur;
    c.depth = sd;
    c.terminated = sterm;
    c.res = sres;
    c.fn_decl = sfn;
    c.arity = sarity;
    c.var_n = svarn;
    c.scope = sscope;
    c.join_n = sjoin;
    c.loop_n = sloop;
    c.region_n = sreg;
    c.k_pat = sk;
    if (c.err != null) { buf_free(&bb); return val_lit(0, ty_default(), false); }

    // The value join: header in the main stream, the dispatch walk in the
    // producer — the shape an if-expression's join uses. The label itself
    // was reserved before the body was lowered.
    int jidx = c.join_n;
    c.join_n = c.join_n + 1;
    JoinEnt* j = &c.joins[jidx];
    j.prod = (Buf*)malloc(256);
    if (j.prod == null)
    {
        c.join_n = c.join_n - 1;
        buf_free(&bb);
        fail(c, c.fn_decl, (char*)"out of memory");
        return val_lit(0, ty_default(), false);
    }
    buf_init(j.prod);
    j.has_primary = true;
    j.has_pri_src = false;
    j.nargs = 1;
    j.pri_ty = ht;
    j.pri_src[0] = 0;
    copy_str(&j.label[0], 96, lbl);
    char* pn = fresh(c, preferred);
    if (c.err != null) { buf_free(&bb); return val_lit(0, ty_default(), false); }
    j.arg_src[0] = null;
    j.arg_pri[0] = true;
    j.arg_ty[0] = ht;
    j.arg_name[0] = pn;
    {
        char[192] ph;
        snprintf(&ph[0], 192, "%%%s: %s", pn, &ht.air[0]);
        eff_join_hdr(c, &j.label[0], &ph[0]);
    }

    Buf* main_buf = c.cur;
    int main_depth = c.depth;
    bool was_term = c.terminated;
    c.cur = j.prod;
    c.depth = main_depth;
    c.terminated = false;
    region_push(c);

    if (elide)
    {
        // Dead frame: the body buffer IS the producer — no push, no
        // re-entry dispatch, no arm imports.
        emit_s(c, bb.data);
        buf_free(&bb);
        bb.data = null;
        region_pop(c);
        c.cur = main_buf;
        c.depth = main_depth;
        c.terminated = was_term;
        return val_name(pn, ht);
    }

    // __pride_push_handler(fid, nops, tags…) — tags are op_id+1: the
    // engine matches a performed op against ops[k] == op_id + 1, and the
    // re-entry returns that same value to this site (0 = run the body).
    if (hose_push_ent(c, e) == null) { return val_lit(0, ty_default(), false); }
    if (hose_arm_arg_ent(c, e) == null) { return val_lit(0, ty_default(), false); }
    if (hose_void_ent(c, e, (char*)"__pride_complete") == null) { return val_lit(0, ty_default(), false); }
    int fid = c.label_n;
    c.label_n = c.label_n + 1;
    char[640] pargs;
    {
        int off = snprintf(&pargs[0], 640, "%d:i64, %d:i64", fid, narr);
        for (int i = 0; i < narr && off > 0 && off < 630; i++)
        {
            off = off + snprintf(&pargs[0] + off, (usz)(640 - off), ", %d:i64", opids[i] + 1);
        }
        for (int i = narr; i < 16 && off > 0 && off < 630; i++)
        {
            off = off + snprintf(&pargs[0] + off, (usz)(640 - off), ", 0:i64");
        }
    }
    char* hp = emit_hose_call(c, "__pride_push_handler", &pargs[0]);
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    char* zn = fresh(c, null);
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, zn);
    emit_s(c, " = eq(%");
    emit_s(c, hp);
    emit_s(c, ", 0:i64);\n");
    emit_indent(c);
    emit_s(c, "if %");
    emit_s(c, zn);
    emit_s(c, " {\n");
    c.depth = c.depth + 1;

    // ── the body branch: the buffer already holds the computation, the
    // frame teardown, the return arm and the jump to the value join.
    emit_s(c, bb.data);
    buf_free(&bb);
    bb.data = null;
    c.depth = c.depth - 1;
    emit_indent(c);
    emit_s(c, "} else {\n");
    c.depth = c.depth + 1;

    // ── dispatch: eq-chain over op_id+1; the last arm takes the final
    // else unconditionally (the engine only re-enters with a listed tag).
    if (narr == 0)
    {
        emit_indent(c);
        emit_s(c, "trap;\n");
    }
    for (int i = 0; i < narr; i++)
    {
        if (i < narr - 1)
        {
            char* cn = fresh(c, null);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, cn);
            emit_s(c, " = eq(%");
            emit_s(c, hp);
            emit_s(c, ", ");
            {
                char[32] cb;
                snprintf(&cb[0], 32, "%d:i64);\n", i + 1);
                emit_s(c, &cb[0]);
            }
            emit_indent(c);
            emit_s(c, "if %");
            emit_s(c, cn);
            emit_s(c, " {\n");
            c.depth = c.depth + 1;
        }

        // ── one arm, inline: bind the op arguments from the frame's
        // boxes, lower the body, tear the frame down, join the value.
        Node* arm = arms[i];
        region_push(c);
        {
            Node* path = arm.child_count > 0 ? arm.children[0] : null;
            char[64] effnm;
            char[64] opname;
            copy_str(&effnm[0], 64, c.names.text(path.children[0].name_id));
            copy_str(&opname[0], 64, c.names.text(path.children[1].name_id));
            Node* op = find_effect_op(c, &effnm[0], &opname[0]);
            TyInfo[MAX_PARAMS] aps;
            int anp = 0;
            TyInfo art = ty_unset();
            if (op == null || !eff_op_sig(c, op, &aps[0], &anp, &art))
            {
                fail(c, arm, (char*)"effect operation signature is not representable in AIR 4");
                return val_lit(0, ty_default(), false);
            }
            Node*[MAX_PARAMS + 1] bind;
            int nb = arm_binders(arm, &bind[0], MAX_PARAMS + 1);
            arm_rewindow(&bind[0], &nb, anp);
            if (nb < 0 || (nb != anp && nb != anp + 1))
            {
                fail(c, arm, (char*)"handler arm arity does not match the operation");
                return val_lit(0, ty_default(), false);
            }
            int sarity2 = c.arity;
            Node* sk2 = c.k_pat;
            TyInfo sres2 = c.res;
            c.arity = anp;
            c.k_pat = (nb == anp + 1) ? bind[anp] : null;
            c.res = art;
            for (int k = 0; k < anp; k++)
            {
                Node* b = bind[k];
                if (b == null || b.kind != Nk.N_PAT_IDENT) { continue; }
                char[32] ka;
                snprintf(&ka[0], 32, "%d:i64", k);
                char* g = emit_hose_call(c, "__pride_get_arm_arg", &ka[0]);
                if (c.err != null) { return val_lit(0, ty_default(), false); }
                char* vn = emit_hose_load(c, g, aps[k]);
                if (c.err != null) { return val_lit(0, ty_default(), false); }
                char* srcn = c.names.text(b.name_id);
                reg_var(c, srcn, val_name(vn, aps[k]));
                if (c.err != null) { return val_lit(0, ty_default(), false); }
            }
            if (c.k_pat != null && c.k_pat.kind == Nk.N_PAT_IDENT)
            {
                char* ksrc = c.names.text(c.k_pat.name_id);
                reg_var(c, ksrc, val_name((char*)"$k", ty_unset()));
            }
            Node* abody = arm.child_count > 0 ? arm.children[arm.child_count - 1] : null;
            if (abody == null)
            {
                fail(c, arm, (char*)"handler arm without a body");
                return val_lit(0, ty_default(), false);
            }
            Val av = lower_val(c, abody, null, art.set ? &art : null);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            // The arm's value IS the perform's result: hand it back by
            // resuming the suspended perform site (legacy: the arm-def's
            // return flowed into the perform's join, so the body's
            // continuation ran with it). Resume never returns, so the trap
            // below is this branch's unreachable terminator — the frame
            // stays up; `complete` pops it when the computation finishes.
            (void)emit_resume(c, av, art, abody);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            emit_indent(c);
            emit_s(c, "trap;\n");
            c.arity = sarity2;
            c.k_pat = sk2;
            c.res = sres2;
        }
        region_pop(c);

        if (i < narr - 1)
        {
            c.depth = c.depth - 1;
            emit_indent(c);
            emit_s(c, "} else {\n");
            c.depth = c.depth + 1;
        }
    }
    // Close the eq-chain braces (one per conditional) and the push branch.
    for (int i = 0; i < (narr > 0 ? narr - 1 : 0); i++)
    {
        c.depth = c.depth - 1;
        emit_indent(c);
        emit_s(c, "}\n");
    }
    c.depth = c.depth - 1;
    emit_indent(c);
    emit_s(c, "}\n");

    region_pop(c);
    c.cur = main_buf;
    c.depth = main_depth;
    c.terminated = was_term;
    return val_name(pn, ht);

}


// Bounded by stack: one level is lower_val + lower_val_inner + lower_call_args
// frames.  Measured on x12_deep_rewrite with stack probes: ~41 KiB per level
// (lower_val_inner ~28.7 KiB + lower_call_args ~11.1 KiB + the rest), so the
// old 64 levels stayed inside the default 8 MiB stack -- but that leaves the
// 700-deep chains as refusals.  At 800 levels the chain needs ~33 MiB, so
// pfront_main raises the soft stack limit to 64 MiB at startup (clamped by
// the hard limit) before any lowering runs; guard and stack must move
// together, never one alone.  Past the bound the source is a located
// refusal, never a SIGSEGV.
const int MAX_NEST = 800;

// `lower_val` is a depth-bounded wrapper around `lower_val_inner`: a
// 380-deep `wrap(wrap(...))` chain recursed through lower_call_args with a
// several-KiB frame per level and died by SIGSEGV instead of refusing.
// Past the bound the source is a located refusal and no file is written.
// Find (or create) a synthetic extern import: `extern def @sym(params) ->
// res;` is queued once, and the FnEnt carries the call's signature. Used by
// the machine operations AIR 4 has no instruction for (syscall, fence,
// atomics) — check-only until the runtime ABI maps the symbols.
fn FnEnt* import_ent(Ctx* c, Node* at, char* sym, int arity, TyInfo* ptys, TyInfo res) @noinline
{
    FnEnt* fe = null;
    for (int i = 0; i < c.fn_n; i++)
    {
        if (c.fns[i].ext && same(c.fns[i].name, sym)) { fe = &c.fns[i]; break; }
    }
    if (fe == null)
    {
        if (c.fn_n >= (int)MAX_FNS || c.fn_pool_n >= MAX_FNS)
        { fail(c, at, (char*)"too many functions"); return null; }
        char* nm = &c.fn_pool[c.fn_pool_n * FN_POOL_STRIDE];
        c.fn_pool_n = c.fn_pool_n + 1;
        copy_str(nm, FN_POOL_STRIDE, sym);
        FnEnt* ne = &c.fns[c.fn_n];
        ne.decl = null; // synthetic import — no source declaration
        ne.name = nm;
        ne.pub = false;
        for (int k = 0; k < MAX_PARAMS; k++) { ne.scal[k] = false; ne.scal_bind[k] = null; }
        ne.eff = false;
        ne.res = res;
        ne.arity = arity;
        for (int k = 0; k < MAX_PARAMS; k++)
        {
            ne.param_ty[k] = k < arity ? ptys[k] : ty_unset();
            ne.param_src[k] = null;
        }
        ne.tp_n = 0;
        ne.ext = true;
        ne.ext_line = false;
        ne.variadic = false;
        c.fn_n = c.fn_n + 1;
        fe = ne;
    }
    if (!fe.ext_line) { register_extern(c, fe); }
    return fe;
}

// An extern global has no initializer to copy: the C symbol IS the
// storage. Declare it once as `extern global @sym : T;` and build the
// accessor family directly on gptr(@sym) — no runtime cell, no init
// fragment, and the address is the linker's symbol.
fn bool emit_extern_global(Ctx* c, Node* g, TyInfo gty, char* rd, char* wr, char* ad, char* nm)
{
    char[176] sym;
    copy_str(&sym[0], 176, nm);
    usz esl = 0;
    char* esp = pfront_core::ext_sym_of(g, &esl);
    if (esp == null)
    {
        // A leading `#extern("sym")` on a let is recorded in the attribute
        // side table (grab_attr routes it there), not in the ext registry.
        for (usz k = 0; ; k++)
        {
            char* an = null; usz anl = 0; char* aa = null; usz aal = 0; bool ais = false;
            if (!pfront_core::attr_at(g, k, &an, &anl, &aa, &aal, &ais)) { break; }
            if (ais && aa != null && pfront_core::span_eq(an, anl, (char*)"extern", 6))
            {
                esp = aa; esl = aal; break;
            }
        }
    }
    if (esp != null && esl > 0 && esl < 176)
    {
        for (usz i = 0; i < esl; i++) { sym[i] = esp[i]; }
        sym[esl] = 0;
    }
    char[176] sann;
    if (!san_name(&sann[0], 176, &sym[0])) { fail(c, g, (char*)"unsupported global name"); return false; }
    gdef_mark(c, rd);

    Buf lb;
    buf_init(&lb);
    Buf* scur = c.cur;
    int sdep = c.depth;
    TyInfo sres = c.res;
    c.cur = &lb;
    c.depth = 1;

    emit_s(c, "extern global @");
    emit_s(c, &sann[0]);
    emit_s(c, " : ");
    emit_s(c, &gty.air[0]);
    emit_s(c, ";\n");

    bool is_agg = gty.agg != null;

    // ── rd ──
    c.res = gty;
    emit_s(c, "def @");
    emit_s(c, rd);
    emit_s(c, "() -> ");
    emit_s(c, &gty.air[0]);
    emit_s(c, " as ^done {\n");
    char* p1 = fresh(c, (char*)"gadr");
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, p1);
    emit_s(c, " = gptr(@");
    emit_s(c, &sann[0]);
    emit_s(c, ") : ptr;\n");
    if (is_agg)
    {
        emit_edge(c, val_name(p1, gty), dest_done(), g);
    }
    else
    {
        char* v1 = fresh(c, (char*)"gval");
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, v1);
        emit_s(c, " = load(%");
        emit_s(c, p1);
        emit_s(c, ") : ");
        emit_s(c, &gty.air[0]);
        emit_s(c, ";\n");
        emit_edge(c, val_name(v1, gty), dest_done(), g);
    }
    emit_s(c, "}\n");

    // ── wr (scalars only; an aggregate write would need a byte copy AIR 4
    // has no op for — the write site refuses those) ──
    if (!is_agg)
    {
        c.res = ty_make((char*)"i8", 8, false);
        emit_s(c, "def @");
        emit_s(c, wr);
        emit_s(c, "(%p0: ");
        emit_s(c, &gty.air[0]);
        emit_s(c, ") -> i8 as ^done {\n");
        char* p2 = fresh(c, (char*)"gadr");
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, p2);
        emit_s(c, " = gptr(@");
        emit_s(c, &sann[0]);
        emit_s(c, ") : ptr;\n");
        char* s1 = fresh(c, (char*)"gstor");
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, s1);
        emit_s(c, " = store(%");
        emit_s(c, p2);
        emit_s(c, ", %p0);\n");
        emit_edge(c, val_lit(0, ty_make((char*)"i8", 8, false), false), dest_done(), g);
        emit_s(c, "}\n");
    }

    // ── addr ──
    c.res = ty_ptr(c, ty_unset());
    emit_s(c, "def @");
    emit_s(c, ad);
    emit_s(c, "() -> ptr as ^done {\n");
    char* p3 = fresh(c, (char*)"gadr");
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, p3);
    emit_s(c, " = gptr(@");
    emit_s(c, &sann[0]);
    emit_s(c, ") : ptr;\n");
    emit_edge(c, val_name(p3, ty_ptr(c, ty_unset())), dest_done(), g);
    emit_s(c, "}\n");

    c.cur = scur;
    c.depth = sdep;
    c.res = sres;
    buf_add(&c.gen, lb.data);
    buf_free(&lb);
    return c.err == null;
}

// Emit (once) the three accessor defs for a module global. A defined
// global keeps the runtime-cell design: every def calls
// `pride_gcell_init(id, src, sz)`, which copies the initializer into a
// freshly allocated cell on first use and returns it (later calls ignore
// `src`). rd loads a scalar — or returns the cell itself for an aggregate,
// because an aggregate value IS its slot pointer. wr stores a scalar; addr
// returns the cell. The names embed the source global so every reader,
// writer and address-of shares one symbol family. An extern global takes
// the gptr path in emit_extern_global above.
fn bool emit_global_defs(Ctx* c, Node* g, TyInfo gty, char* rd, char* wr, char* ad)
{
    if (gdef_seen(c, rd)) { return true; }
    char* nm = c.names.text(g.name_id);
    if (nm == null || nm[0] == 0) { fail(c, g, (char*)"global without a name"); return false; }
    // The initializer is the last expression child: `let x : T = e` is
    // [pat, e] while `const C : T = e` / `static S : T = e` carry [e].
    Node* init = null;
    for (usz i = g.child_count; i > 0; i--)
    {
        Node* ch = g.children[i - 1];
        if (ch != null && pfront_core::is_expr(ch.kind)) { init = ch; break; }
    }
    if (init == null)
    {
        if (!decl_is_extern(g)) { fail(c, g, (char*)"global without an initializer"); return false; }
        return emit_extern_global(c, g, gty, rd, wr, ad, nm);
    }
    long csz = ty_size_of(&gty);
    if (csz < 1) { csz = 8; }
    bool is_agg = gty.agg != null;

    // The initializer, lowered once into a fragment embedded in each def.
    Buf frag;
    buf_init(&frag);
    char[160] src;
    src[0] = 0;
    region_push(c);
    c.cur = &frag;
    c.depth = 1;
    Val iv = lower_val(c, init, (char*)"ginit", gty.set ? &gty : null);
    if (c.err == null)
    {
        if (iv.ty.set && iv.ty.agg != null)
        {
            // An aggregate's value already is its slot — use it as the copy
            // source directly; no scalar round-trip through a fresh slot.
            val_str(&iv, &src[0], 160);
        }
        else
        {
            Val slot = emit_stack_slot(c, csz, (char*)"ginit");
            if (c.err == null)
            {
                char[160] ss;
                val_str(&slot, &ss[0], 160);
                char[160] vs;
                val_str(&iv, &vs[0], 160);
                char* sn = fresh(c, null);
                if (c.err == null)
                {
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, sn);
                    emit_s(c, " = store(");
                    emit_s(c, &ss[0]);
                    emit_s(c, ", ");
                    emit_s(c, &vs[0]);
                    emit_s(c, ");\n");
                    copy_str(&src[0], 160, &ss[0]);
                }
            }
        }
    }
    bool frag_ok = c.err == null;
    region_pop(c);
    if (!frag_ok || c.err != null) { buf_free(&frag); return false; }

    int gid = c.gcell_n;
    c.gcell_n = c.gcell_n + 1;

    // The runtime helper every def shares.
    TyInfo[3] pt;
    pt[0] = ty_default();
    pt[1] = ty_ptr(c, ty_unset());
    pt[2] = ty_default();
    if (import_ent(c, g, (char*)"pride_gcell_init", 3, &pt[0], ty_ptr(c, ty_unset())) == null)
    {
        buf_free(&frag);
        return false;
    }

    gdef_mark(c, rd);

    Buf lb;
    buf_init(&lb);
    Buf* scur = c.cur;
    int sdep = c.depth;
    TyInfo sres = c.res;
    c.cur = &lb;
    c.depth = 1;
    char[64] ids;
    snprintf(&ids[0], 64, "%d:i64", gid);

    // ── rd ──
    c.res = gty;
    emit_s(c, "def @");
    emit_s(c, rd);
    emit_s(c, "() -> ");
    emit_s(c, &gty.air[0]);
    emit_s(c, " as ^done {\n");
    if (frag.data != null) { emit_s(c, frag.data); }
    char* cell1 = fresh(c, (char*)"gcell");
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, cell1);
    emit_s(c, " = call @pride_gcell_init(");
    emit_s(c, &ids[0]);
    emit_s(c, ", ");
    emit_s(c, &src[0]);
    emit_s(c, ", ");
    char[32] szs;
    snprintf(&szs[0], 32, "%ld:i64", csz);
    emit_s(c, &szs[0]);
    emit_s(c, ");\n");
    if (is_agg)
    {
        emit_edge(c, val_name(cell1, gty), dest_done(), g);
    }
    else
    {
        char* v1 = fresh(c, (char*)"gval");
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, v1);
        emit_s(c, " = load(%");
        emit_s(c, cell1);
        emit_s(c, ") : ");
        emit_s(c, &gty.air[0]);
        emit_s(c, ";\n");
        emit_edge(c, val_name(v1, gty), dest_done(), g);
    }
    emit_s(c, "}\n");

    // ── wr (scalars only; an aggregate write would need a byte copy AIR 4
    // has no op for — the write site refuses those) ──
    if (!is_agg)
    {
        c.res = ty_make((char*)"i8", 8, false);
        emit_s(c, "def @");
        emit_s(c, wr);
        emit_s(c, "(%p0: ");
        emit_s(c, &gty.air[0]);
        emit_s(c, ") -> i8 as ^done {\n");
        if (frag.data != null) { emit_s(c, frag.data); }
        char* cell2 = fresh(c, (char*)"gcell");
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, cell2);
        emit_s(c, " = call @pride_gcell_init(");
        emit_s(c, &ids[0]);
        emit_s(c, ", ");
        emit_s(c, &src[0]);
        emit_s(c, ", ");
        emit_s(c, &szs[0]);
        emit_s(c, ");\n");
        char* s1 = fresh(c, (char*)"gstor");
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, s1);
        emit_s(c, " = store(%");
        emit_s(c, cell2);
        emit_s(c, ", %p0);\n");
        emit_edge(c, val_lit(0, ty_make((char*)"i8", 8, false), false), dest_done(), g);
        emit_s(c, "}\n");
    }

    // ── addr ──
    c.res = ty_ptr(c, ty_unset());
    emit_s(c, "def @");
    emit_s(c, ad);
    emit_s(c, "() -> ptr as ^done {\n");
    if (frag.data != null) { emit_s(c, frag.data); }
    char* cell3 = fresh(c, (char*)"gcell");
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, cell3);
    emit_s(c, " = call @pride_gcell_init(");
    emit_s(c, &ids[0]);
    emit_s(c, ", ");
    emit_s(c, &src[0]);
    emit_s(c, ", ");
    emit_s(c, &szs[0]);
    emit_s(c, ");\n");
    emit_edge(c, val_name(cell3, ty_ptr(c, ty_unset())), dest_done(), g);
    emit_s(c, "}\n");

    c.cur = scur;
    c.depth = sdep;
    c.res = sres;
    buf_add(&c.gen, lb.data);
    buf_free(&lb);
    buf_free(&frag);
    return c.err == null;
}

// A module global's accessor family (rd / wr / addr): the names embed the
// source global so every reader, writer and address-of shares one symbol
// family, and the defs themselves are emitted once on first use.
fn bool global_accessors(Ctx* c, Node* g, TyInfo* gty, char* rd, char* wr, char* ad, usz cap)
{
    char* nm = c.names.text(g.name_id);
    if (nm == null || nm[0] == 0)
    {
        fail(c, g, (char*)"global without a name");
        return false;
    }
    // `let mut x : T = ...` carries T on the pattern; an untyped global
    // takes the default width the way an untyped `let` does. A type that
    // does not lower is a refusal, never an empty annotation in the text.
    *gty = ty_default();
    Node* tn = g.type_ann;
    if (tn == null && g.child_count >= 1 && g.children[0] != null)
    {
        tn = g.children[0].type_ann;
    }
    if (tn != null)
    {
        int tr = ty_from_node(tn, c, gty);
        if (tr != 0 || !gty.set)
        {
            char[160] tmsg;
            int k0 = tn.child_count > 0 && tn.children[0] != null ? (int)tn.children[0].kind : -1;
            int k1 = tn.child_count > 1 && tn.children[1] != null ? (int)tn.children[1].kind : -1;
            snprintf(&tmsg[0], 160, "global type is not representable in AIR 4 (type node kind %d, code %d, children %d/%d)", (int)tn.kind, tr, k0, k1);
            fail(c, g, &tmsg[0]);
            return false;
        }
    }
    snprintf(rd, cap, "air4g_%s_rd", nm);
    snprintf(wr, cap, "air4g_%s_wr", nm);
    snprintf(ad, cap, "air4g_%s_addr", nm);
    return emit_global_defs(c, g, *gty, rd, wr, ad);
}

// `syscall(nr, a…)` — one extern import per operand count:
// `extern def @syscall_<n>(i64 x n) -> i64;`. AIR 4 has no syscall
// instruction, so the call resolves against that import (the runtime
// mapping is docs/specs/RUNTIME_ABI.md §2, providers runtime/pride_abi.c).
// Operands are checked as
// i64 and the result is i64, matching legacy Low (expr with want t_i64).
fn Val lower_syscall(Ctx* c, Node* e, char* preferred) @noinline
{
    int n = (int)e.child_count;
    if (n < 1 || n > 7) { fail(c, e, (char*)"syscall needs 1 to 7 operands"); return val_lit(0, ty_default(), false); }
    char[24] snm;
    snprintf(&snm[0], 24, "syscall_%d", n);
    TyInfo i64t = ty_default();
    TyInfo[MAX_PARAMS] ptys;
    for (int k = 0; k < MAX_PARAMS; k++) { ptys[k] = i64t; }
    FnEnt* fe = import_ent(c, e, &snm[0], n, &ptys[0], i64t);
    if (fe == null) { return val_lit(0, ty_default(), false); }
    // Heap-allocated: an operand may be a nested call, and a 4 KiB frame
    // per level overflows before MAX_NEST can report it (see x12).
    char* args = (char*)calloc(1, 4096);
    if (args == null) { fail(c, e, (char*)"out of memory"); return val_lit(0, ty_default(), false); }
    args[0] = 0;
    for (int i = 0; i < n; i++)
    {
        TyInfo want = fe.param_ty[i];
        Val a = lower_val(c, e.children[i], null, want.set ? &want : null);
        if (c.err != null) { free(args); return a; }
        if (!coerce(c, &a, want, e.children[i])) { free(args); return a; }
        char[160] piece;
        val_str(&a, &piece[0], 160);
        if (i > 0) { append_str(args, 4096, ", "); }
        append_str(args, 4096, &piece[0]);
    }
    char* rname = fresh(c, preferred);
    if (c.err != null) { free(args); return val_lit(0, ty_default(), false); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, rname);
    emit_s(c, " = call @");
    emit_s(c, fe.name);
    emit_s(c, "(");
    emit_s(c, args);
    emit_s(c, ");\n");
    free(args);
    return val_name(rname, fe.res);
}

// `fence [order]` — a memory barrier with no AIR 4 instruction: an import
// `extern def @fence(%p0: i64) -> i8;` carrying the order (default seq_cst,
// the parse already filled n.p.ival), result unit. Mirrors legacy I_FENCE.
fn Val lower_fence(Ctx* c, Node* e, char* preferred) @noinline
{
    long ord = (long)e.p.ival;
    if (ord < 1 || ord > 4) { fail(c, e, (char*)"a fence needs at least acquire ordering"); return val_lit(0, ty_unit(), false); }
    TyInfo i64t = ty_default();
    TyInfo[MAX_PARAMS] ptys;
    for (int k = 0; k < MAX_PARAMS; k++) { ptys[k] = i64t; }
    FnEnt* fe = import_ent(c, e, (char*)"fence", 1, &ptys[0], ty_unit());
    if (fe == null) { return val_lit(0, ty_unit(), false); }
    char* args = (char*)calloc(1, 4096);
    if (args == null) { fail(c, e, (char*)"out of memory"); return val_lit(0, ty_unit(), false); }
    args[0] = 0;
    char[32] ob;
    snprintf(&ob[0], 32, "%ld:i64", ord);
    append_str(args, 4096, &ob[0]);
    char* rname = fresh(c, preferred);
    if (c.err != null) { free(args); return val_lit(0, ty_unit(), false); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, rname);
    emit_s(c, " = call @");
    emit_s(c, fe.name);
    emit_s(c, "(");
    emit_s(c, args);
    emit_s(c, ");\n");
    free(args);
    return val_name(rname, fe.res);
}

// `atomic_OP [order] (ptr, …)` — the atomic family as imports named
// `atomic_<op>_<elem>` (e.g. `@atomic_add_i64`): load is (ptr, ord) -> el,
// store is (ptr, val, ord) -> unit, the RMWs are (ptr, val, ord) -> el and
// cmpxchg is (ptr, cmp, new, ord) -> el — the legacy operand and order
// rules (Low.atomic_) apply verbatim.
fn Val lower_atomic(Ctx* c, Node* e, char* preferred) @noinline
{
    int op = (int)e.p.op;
    long ord = (long)e.p.ival;
    int want_ops = (op == 0) ? 1 : (op == 13 ? 3 : 2);
    if ((int)e.child_count != want_ops)
    { fail(c, e, (char*)"wrong number of operands for an atomic operation"); return val_lit(0, ty_default(), false); }
    if (op == 0 && (ord == 2 || ord == 3))
    { fail(c, e, (char*)"an atomic load cannot be release or acq_rel"); return val_lit(0, ty_default(), false); }
    if (op == 1 && (ord == 1 || ord == 3))
    { fail(c, e, (char*)"an atomic store cannot be acquire or acq_rel"); return val_lit(0, ty_default(), false); }
    // The pointee type: an integer of at most 64 bits (legacy rule).
    TyInfo pty = infer_ty(c, e.children[0]);
    TyInfo el = ty_ptr_elem_of(&pty);
    if (!el.set || el.width < 1 || el.width > 64 || el.air[0] == 'f')
    { fail(c, e, (char*)"an atomic operation needs a pointer to an integer of at most 64 bits"); return val_lit(0, ty_default(), false); }
    char* opname;
    switch (op)
    {
        case 0: opname = (char*)"load"; break;
        case 1: opname = (char*)"store"; break;
        case 2: opname = (char*)"xchg"; break;
        case 3: opname = (char*)"add"; break;
        case 4: opname = (char*)"sub"; break;
        case 5: opname = (char*)"and"; break;
        case 6: opname = (char*)"or"; break;
        case 7: opname = (char*)"xor"; break;
        case 8: opname = (char*)"nand"; break;
        case 9: opname = (char*)"max"; break;
        case 10: opname = (char*)"min"; break;
        case 11: opname = (char*)"umax"; break;
        case 12: opname = (char*)"umin"; break;
        default: opname = (char*)"cmpxchg"; break;
    }
    char[48] sym;
    snprintf(&sym[0], 48, "atomic_%s_%s", opname, &el.air[0]);
    // signature: ptr + values + ord
    int nar = 2 + (op == 0 ? 0 : (op == 13 ? 2 : 1)); // ptr, values, ord
    TyInfo[MAX_PARAMS] ptys;
    for (int k = 0; k < MAX_PARAMS; k++) { ptys[k] = ty_unset(); }
    TyInfo ptrt = ty_make((char*)"ptr", 1000, false);
    ptys[0] = ptrt;
    for (int k = 1; k < nar - 1; k++) { ptys[k] = el; }
    ptys[nar - 1] = ty_default(); // order
    TyInfo res = (op == 1) ? ty_unit() : el;
    FnEnt* fe = import_ent(c, e, &sym[0], nar, &ptys[0], res);
    if (fe == null) { return val_lit(0, res, false); }
    char* args = (char*)calloc(1, 4096);
    if (args == null) { fail(c, e, (char*)"out of memory"); return val_lit(0, res, false); }
    args[0] = 0;
    for (int i = 0; i < (int)e.child_count; i++)
    {
        TyInfo want = (i == 0) ? ptrt : el;
        Val a = lower_val(c, e.children[i], null, &want);
        if (c.err != null) { free(args); return a; }
        if (!coerce(c, &a, want, e.children[i])) { free(args); return a; }
        char[160] piece;
        val_str(&a, &piece[0], 160);
        if (i > 0) { append_str(args, 4096, ", "); }
        append_str(args, 4096, &piece[0]);
    }
    {
        char[32] ob;
        snprintf(&ob[0], 32, ", %ld:i64", ord);
        append_str(args, 4096, &ob[0]);
    }
    char* rname = fresh(c, preferred);
    if (c.err != null) { free(args); return val_lit(0, res, false); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, rname);
    emit_s(c, " = call @");
    emit_s(c, fe.name);
    emit_s(c, "(");
    emit_s(c, args);
    emit_s(c, ");\n");
    free(args);
    return val_name(rname, fe.res);
}

// The result type of a code value: for `splice e` / `eval e` the quoted
// computation's return type — the body's inferred type through quote/splice
// chains (legacy lam_sig / hint walk the same way), defaulting like every
// untyped slot.
fn TyInfo quote_ret_ty(Ctx* c, Node* e)
{
    if (e == null || e.child_count == 0) { return ty_unset(); }
    Node* body = e.children[e.child_count - 1];
    if (body == null) { return ty_unset(); }
    TyInfo t = infer_ty(c, body);
    if (t.set) { return t; }
    if (body.kind == Nk.N_EXPR_QUOTE || body.kind == Nk.N_EXPR_SPLICE ||
        body.kind == Nk.N_EXPR_EVAL)
    { return quote_ret_ty(c, body); }
    return ty_unset();
}

// `splice e` / `eval e` — code is a delayed computation, so running it calls
// it: lower the code value and invoke {fn, env} with `calli` (env-first),
// exactly like a call through a function value with zero arguments.
fn Val lower_splice(Ctx* c, Node* e, char* preferred, TyInfo* exp) @noinline
{
    if (e.child_count == 0) { fail(c, e, (char*)"splice without code"); return val_lit(0, ty_default(), false); }
    Node* code = e.children[0];
    Val cv = lower_val(c, code, null, null);
    if (c.err != null) { return cv; }
    TyInfo rt = ty_unset();
    if (exp != null && exp.set) { rt = *exp; }
    else
    {
        Node* ann = expr_type_ann(code);
        if (ann != null && ann.kind == Nk.N_TY_FN)
        {
            TyInfo[MAX_PARAMS] ps;
            int np = 0;
            TyInfo lrt = ty_unset();
            if (fn_arrow(c, ann, &ps[0], &np, &lrt) && np == 0 && lrt.set) { rt = lrt; }
        }
        if (!rt.set) { rt = quote_ret_ty(c, code); }
    }
    if (!rt.set) { rt = ty_default(); }
    if (!cv.ty.set || cv.lit || cv.ty.agg == null)
    {
        // Not code: a cross-stage embedding — `stage 1 { splice x }` injects
        // x's current value into the fragment (modal beta), so the splice is
        // the value itself. Only a closure is invoked.
        return cv;
    }
    char[160] cvs;
    val_str(&cv, &cvs[0], 160);
    char* fpn = fresh(c, null);
    if (c.err != null) { return val_lit(0, rt, false); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, fpn);
    emit_s(c, " = load(");
    emit_s(c, &cvs[0]);
    emit_s(c, ") : ptr;\n");
    char* ean = fresh(c, null);
    if (c.err != null) { return val_lit(0, rt, false); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, ean);
    emit_s(c, " = addr(");
    emit_s(c, &cvs[0]);
    emit_s(c, ", 8:i64);\n");
    char* epn = fresh(c, null);
    if (c.err != null) { return val_lit(0, rt, false); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, epn);
    emit_s(c, " = load(%");
    emit_s(c, ean);
    emit_s(c, ") : ptr;\n");
    char* rn = fresh(c, preferred);
    if (c.err != null) { return val_lit(0, rt, false); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, rn);
    emit_s(c, " = calli(%");
    emit_s(c, fpn);
    emit_s(c, ", %");
    emit_s(c, epn);
    emit_s(c, ") : ");
    emit_s(c, &rt.air[0]);
    emit_s(c, ";\n");
    return val_name(rn, rt);
}

fn Val lower_val(Ctx* c, Node* e, char* preferred, TyInfo* exp) @noinline
{
    if (c.err != null || e == null) { return val_lit(0, ty_default(), false); }
    if (c.depth >= MAX_NEST)
    {
        fail(c, e, (char*)"expression nests too deeply for AIR 4");
        return val_lit(0, ty_default(), false);
    }
    c.depth++;
    Val r = lower_val_inner(c, e, preferred, exp);
    c.depth--;
    return r;
}

// `.len` / `.ptr` on an array value (decision 8): the count is part of
// the type; the pointer IS the value. Returns *handled = true with the
// result in *out when the field applies.
fn Val field_array_access(Ctx* c, Node* e, char* preferred, TyInfo* exp, bool* handled)
{
    *handled = false;
    if (e == null || e.child_count < 1) { return val_lit(0, ty_default(), false); }
    char* fnm = e.name_id != 0 ? c.names.text(e.name_id) : null;
    if (fnm == null || (!same(fnm, (char*)"len") && !same(fnm, (char*)"ptr")))
    {
        return val_lit(0, ty_default(), false);
    }
    TyInfo aty = ty_unset();
    if (!agg_probe(c, e.children[0], &aty) || aty.agg == null || !aty.agg.arr)
    {
        return val_lit(0, ty_default(), false);
    }
    Val bv = lower_val(c, e.children[0], preferred, null);
    if (c.err != null) { *handled = true; return bv; }
    if (same(fnm, (char*)"ptr"))
    {
        TyInfo pt = ty_ptr(c, aty.agg.f[0].ty);
        if (!coerce(c, &bv, pt, e.children[0])) { *handled = true; return bv; }
        *handled = true;
        return bv;
    }
    TyInfo it8 = ty_make((char*)"i64", 64, true);
    Val lv = val_lit((ulong)aty.agg.cnt, it8, true);
    if (exp != null && exp.set)
    {
        if (!coerce(c, &lv, *exp, e)) { *handled = true; return lv; }
    }
    *handled = true;
    return lv;
}

// Array -> slice decay (decision 8): the slice wants a {ptr, len} pair
// slot, so wrap the array's data pointer and element count. A separate
// @noinline helper: coerce runs per argument in deep call chains and
// x12's MAX_NEST budget counts coerce's frame every level.
fn bool coerce_array_to_slice(Ctx* c, Val* v, TyInfo want, Node* e, bool* handled) @noinline
{
    *handled = false;
    if (v == null || !v.ty.set || v.ty.agg == null || !v.ty.agg.arr ||
        !want.set || want.agg == null || !is_slice_ai(c, want.agg))
    {
        return false;
    }
    *handled = true;

        AggInfo* ai = v.ty.agg;
        Val sl = emit_stack_slot(c, 16, null);
        if (c.err != null) { return false; }
        sl.ty = want;
        char[160] ss;
        val_str(&sl, &ss[0], 160);
        char[160] vs;
        val_str(v, &vs[0], 160);
        char* p0 = fresh(c, null);
        if (c.err != null) { return false; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, p0);
        emit_s(c, " = addr(");
        emit_s(c, &ss[0]);
        emit_s(c, ", 0:i64);\n");
        char* u0 = fresh(c, null);
        if (c.err != null) { return false; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, u0);
        emit_s(c, " = store(%");
        emit_s(c, p0);
        emit_s(c, ", ");
        emit_s(c, &vs[0]);
        emit_s(c, ");\n");
        char* p1 = fresh(c, null);
        if (c.err != null) { return false; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, p1);
        emit_s(c, " = addr(");
        emit_s(c, &ss[0]);
        emit_s(c, ", 8:i64);\n");
        char* u1 = fresh(c, null);
        if (c.err != null) { return false; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, u1);
        emit_s(c, " = store(%");
        emit_s(c, p1);
        emit_s(c, ", ");
        {
            char[32] cb;
            snprintf(&cb[0], 32, "%d:i64", ai.cnt);
            emit_s(c, &cb[0]);
        }
        emit_s(c, ");\n");
    return true;
}

// Array literal (decision 8): a stack slot of inline elements. With an
// array expectation the length is part of the type and a mismatch is a
// runtime type error (trap-join); without one the element type is taken
// from the expectation's element, the first element, or i64.
// An array-repeat element that may be lowered more than once: a literal, a
// name, an operator over those, or a struct literal of them. Anything else
// (a call, an assignment) could run more than once, so it is refused.
fn bool repeat_pure(Node* n)
{
    if (n == null) { return false; }
    switch (n.kind)
    {
        case Nk.N_EXPR_INT:
        case Nk.N_EXPR_FLOAT:
        case Nk.N_EXPR_BOOL:
        case Nk.N_EXPR_CHAR:
        case Nk.N_EXPR_UNIT:
        case Nk.N_EXPR_IDENT:
            return true;
        case Nk.N_EXPR_UNARY:
        case Nk.N_EXPR_BINARY:
        case Nk.N_EXPR_NULL:
        case Nk.N_EXPR_STRUCT_LIT:
        case Nk.N_EXPR_FIELD_INIT:
        case Nk.N_EXPR_ARRAY:
            for (usz k = 0; k < (usz)n.child_count; k++)
            {
                if (!repeat_pure(n.children[k])) { return false; }
            }
            return true;
        default:
            return false;
    }
}

fn Val lower_array_lit(Ctx* c, Node* e, char* preferred, TyInfo* exp) @noinline
{
    bool rep = e.p.aux == 8; // pfront_parse::ARRAY_REPEAT
    long cnt = 0;
    Node* repv = null;
    if (rep)
    {
        if (e.child_count < 2) { fail(c, e, "malformed array repeat"); return val_lit(0, ty_default(), false); }
        repv = e.children[0];
        Node* repc = e.children[1];
        if (repc == null || repc.kind != Nk.N_EXPR_INT) { fail(c, e, "array repeat count must be a constant"); return val_lit(0, ty_default(), false); }
        cnt = (long)repc.p.ival;
    }
    else { cnt = (long)e.child_count; }
    TyInfo elem = ty_unset();
    AggInfo* ai = null;
    if (exp != null && exp.set && exp.agg != null && exp.agg.arr)
    {
        if ((long)exp.agg.cnt != cnt)
        {
            open_trap(c, e);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            return val_lit(0, *exp, true);
        }
        elem = exp.agg.f[0].ty;
        ai = exp.agg;
    }
    else
    {
        Node* first = rep ? repv : (e.child_count > 0 ? e.children[0] : null);
        if (first != null)
        {
            elem = infer_ty(c, first);
            if (!elem.set || elem.width == 0) { elem = ty_make((char*)"i64", 64, true); }
        }
        else { elem = ty_make((char*)"i64", 64, true); }
        ai = agg_array_of(c, elem, cnt);
        if (ai == null) { fail(c, e, "array literal is not representable in AIR 4"); return val_lit(0, ty_default(), false); }
    }
    long es = 1;
    if (elem.agg != null) { es = elem.agg.size; }
    else if (elem.width > 0) { es = (long)(elem.width + 7) / 8; }
    Val slot = emit_stack_slot(c, ai.size, preferred);
    if (c.err != null) { return slot; }
    slot.ty = ty_agg(c, ai);
    char[160] ss;
    val_str(&slot, &ss[0], 160);
    if (rep)
    {
        // An aggregate element is a slot pointer in each cell. Storing one
        // lowered value into every cell made all the elements alias one
        // object (`[Slot {..}; 4]` shared a single Slot), so each element
        // lowers its own copy. Lowering repeats the expression, so only a
        // side-effect-free element qualifies.
        if (elem.agg != null && !repeat_pure(repv))
        {
            fail(c, e, (char*)"array repeat of an aggregate needs a side-effect-free element");
            return val_lit(0, ty_default(), false);
        }
        Val ev = lower_val(c, repv, null, elem.set ? &elem : null);
        if (c.err != null) { return ev; }
        if (!coerce(c, &ev, elem, repv)) { return ev; }
        char[160] evs;
        val_str(&ev, &evs[0], 160);
        if (cnt > 8 && elem.agg == null && elem.set && elem.width > 0)
        {
            // A large repeat of a scalar is a loop, not one store per element
            // (65536 names for a 32768-entry table): the fill helper walks it.
            char[40] fname;
            fill_use(c, elem, es, &fname[0], 40);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            char* fz = fresh(c, null);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            char[48] fb;
            snprintf(&fb[0], 48, "%ld:i64", cnt * es);
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, fz);
            emit_s(c, " = call @");
            emit_s(c, &fname[0]);
            emit_s(c, "(");
            emit_s(c, &ss[0]);
            emit_s(c, ", ");
            emit_s(c, &fb[0]);
            emit_s(c, ", ");
            emit_s(c, &evs[0]);
            emit_s(c, ");\n");
            return slot;
        }
        for (long i = 0; i < cnt; i++)
        {
            if (elem.agg != null && i > 0)
            {
                ev = lower_val(c, repv, null, &elem);
                if (c.err != null) { return ev; }
                if (!coerce(c, &ev, elem, repv)) { return ev; }
                val_str(&ev, &evs[0], 160);
            }
            char* ap = fresh(c, null);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, ap);
            emit_s(c, " = addr(");
            emit_s(c, &ss[0]);
            emit_s(c, ", ");
            {
                char[48] cb;
                snprintf(&cb[0], 48, "%d:i64", (int)(i * es));
                emit_s(c, &cb[0]);
            }
            emit_s(c, ");\n");
            char* up = fresh(c, null);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, up);
            emit_s(c, " = store(%");
            emit_s(c, ap);
            emit_s(c, ", ");
            emit_s(c, &evs[0]);
            emit_s(c, ");\n");
        }
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        return slot;
    }
    for (long i = 0; i < cnt; i++)
    {
        Val ev = lower_val(c, e.children[i], null, elem.set ? &elem : null);
        if (c.err != null) { return ev; }
        if (!coerce(c, &ev, elem, e.children[i])) { return ev; }
        char* ap = fresh(c, null);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, ap);
        emit_s(c, " = addr(");
        emit_s(c, &ss[0]);
        emit_s(c, ", ");
        {
            char[48] cb;
            snprintf(&cb[0], 48, "%d:i64", (int)(i * es));
            emit_s(c, &cb[0]);
        }
        emit_s(c, ");\n");
        char* up = fresh(c, null);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, up);
        emit_s(c, " = store(%");
        emit_s(c, ap);
        emit_s(c, ", ");
        {
            char[160] evs;
            val_str(&ev, &evs[0], 160);
            emit_s(c, &evs[0]);
        }
        emit_s(c, ");\n");
    }
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    return slot;
}

// The source text of a string literal between its quotes.
fn usz lit_raw(Node* strn, char* buf, usz cap)
{
    buf[0] = 0;
    if (strn == null || strn.kind != Nk.N_EXPR_STRING || strn.p.sptr == null) { return 0; }
    char* sp = strn.p.sptr;
    usz sl = (usz)strn.p.slen;
    if (sl >= 2 && sp[0] == '"') { sp = sp + 1; sl = sl - 2; }
    usz n = 0;
    for (usz i = 0; i < sl && n + 1 < cap; i++) { buf[n] = sp[i]; n = n + 1; }
    buf[n] = 0;
    return n;
}

// `asm { "template" : outputs : inputs : clobbers }` — inline assembly as a
// statement (N_EXPR_ASM). AIR carries it as one binding:
//   let %r0, %r1 = asm "template", "outputs : inputs [: clobbers]", (operands) : T;
// The constraint string is rebuilt from the PIE groups in GCC operand order;
// an output constraint starting with `+` takes its incoming value as an
// operand first (output order), inputs follow. Each result rebinds its
// output local — fresh() suffixes a taken name, so the operand list keeps
// reading the old binding. A clobber-only asm still needs one result name
// and a type; the unused i8 result rides the barrier, which never drops it.
fn Val lower_asm(Ctx* c, Node* e, char* preferred, TyInfo* exp)
{
    Node* tpl = null;
    int ntpl = 0;
    Node*[32] ocons;
    Node*[32] oexp;
    Node*[32] icons;
    Node*[32] iexp;
    int no = 0;
    int ni = 0;
    int nc = 0;
    int pending = 0; // 1 = last string was an output, 2 = input, 3 = clobber
    for (usz i = 0; i < e.child_count; i++)
    {
        Node* ch = e.children[i];
        if (ch == null) { continue; }
        if (ch.kind == Nk.N_EXPR_STRING)
        {
            int g = (int)ch.p.aux;
            if (g == 0) { tpl = ch; ntpl = ntpl + 1; pending = 0; continue; }
            if (g == 1 && no < 32) { ocons[no] = ch; oexp[no] = null; no = no + 1; pending = 1; continue; }
            if (g == 2 && ni < 32) { icons[ni] = ch; iexp[ni] = null; ni = ni + 1; pending = 2; continue; }
            if (g == 3) { nc = nc + 1; pending = 3; continue; }
            fail(c, e, (char*)"too many asm operand groups");
            return val_lit(0, ty_default(), false);
        }
        if (pending == 1 && no > 0 && oexp[no - 1] == null) { oexp[no - 1] = ch; pending = 0; continue; }
        if (pending == 2 && ni > 0 && iexp[ni - 1] == null) { iexp[ni - 1] = ch; pending = 0; continue; }
        if (pending == 3) { pending = 0; continue; } // a clobber takes no operand
        fail(c, e, (char*)"malformed asm operands");
        return val_lit(0, ty_default(), false);
    }
    if (tpl == null || ntpl != 1)
    {
        fail(c, e, (char*)"asm needs exactly one template string");
        return val_lit(0, ty_default(), false);
    }

    // Template: decode the PIE escapes, re-encode for the AIR lexer.
    char[600] tdec;
    usz tdl = a4_lit_decode(tpl.p.sptr, (usz)tpl.p.slen, &tdec[0]);
    if (tdl >= 600)
    {
        fail(c, e, (char*)"asm template too long for AIR 4 lowering");
        return val_lit(0, ty_default(), false);
    }
    char[1200] tenc;
    int tn = 0;
    for (usz i = 0; i < tdl && tn + 6 < 1199; i++)
    {
        char tc = tdec[i];
        if (tc == '"' || tc == '\\')
        {
            tenc[tn] = '\\'; tn = tn + 1;
            tenc[tn] = tc; tn = tn + 1;
        }
        else if (tc == '\n') { tenc[tn] = '\\'; tn = tn + 1; tenc[tn] = 'n'; tn = tn + 1; }
        else if (tc == '\t') { tenc[tn] = '\\'; tn = tn + 1; tenc[tn] = 't'; tn = tn + 1; }
        else if (tc == '\r') { tenc[tn] = '\\'; tn = tn + 1; tenc[tn] = 'r'; tn = tn + 1; }
        else { tenc[tn] = tc; tn = tn + 1; }
    }
    tenc[tn] = 0;

    // Constraints: `outs : ins [: clobbers]`, empty fields written empty.
    char[300] fouts;
    int fo = 0;
    fouts[0] = 0;
    char[300] fins;
    int fi = 0;
    fins[0] = 0;
    char[200] fclo;
    int fc = 0;
    fclo[0] = 0;
    char[320] scratch;
    for (int i = 0; i < no; i++)
    {
        if (i > 0 && fo < 298) { fouts[fo] = ','; fo = fo + 1; }
        usz nl = lit_raw(ocons[i], &scratch[0], 320);
        for (usz k = 0; k < nl && fo < 299; k++) { fouts[fo] = scratch[k]; fo = fo + 1; }
        fouts[fo] = 0;
    }
    for (int i = 0; i < ni; i++)
    {
        if (i > 0 && fi < 298) { fins[fi] = ','; fi = fi + 1; }
        usz nl = lit_raw(icons[i], &scratch[0], 320);
        for (usz k = 0; k < nl && fi < 299; k++) { fins[fi] = scratch[k]; fi = fi + 1; }
        fins[fi] = 0;
    }
    // Clobber entries ride as plain strings (aux 3); collect their text.
    int ci = 0;
    for (usz i = 0; i < e.child_count; i++)
    {
        Node* ch = e.children[i];
        if (ch == null || ch.kind != Nk.N_EXPR_STRING || (int)ch.p.aux != 3) { continue; }
        if (ci > 0 && fc < 198) { fclo[fc] = ','; fc = fc + 1; }
        usz nl = lit_raw(ch, &scratch[0], 320);
        for (usz k = 0; k < nl && fc < 199; k++) { fclo[fc] = scratch[k]; fc = fc + 1; }
        fclo[fc] = 0;
        ci = ci + 1;
    }
    char[800] cons;
    int cn = 0;
    cons[0] = 0;
    {
        char*[3] parts;
        int[3] plen;
        int np = 0;
        parts[np] = &fouts[0]; plen[np] = fo; np = np + 1;
        if (ni > 0 || nc > 0) { parts[np] = &fins[0]; plen[np] = fi; np = np + 1; }
        if (nc > 0) { parts[np] = &fclo[0]; plen[np] = fc; np = np + 1; }
        for (int pi = 0; pi < np; pi++)
        {
            if (pi > 0)
            {
                cons[cn] = ' '; cn = cn + 1;
                cons[cn] = ':'; cn = cn + 1;
                cons[cn] = ' '; cn = cn + 1;
            }
            for (int k = 0; k < plen[pi] && cn < 799; k++) { cons[cn] = parts[pi][k]; cn = cn + 1; }
            cons[cn] = 0;
        }
    }

    // Operands: '+' outputs first (output order), then inputs. The asm's
    // result type comes from the first typed output (spec: every result
    // shares T); with no outputs the context type, else unit.
    char[1024] ops;
    int on = 0;
    ops[0] = 0;
    TyInfo t = ty_unset();
    char*[32] rsrc;
    for (int i = 0; i < no; i++)
    {
        Node* oe = oexp[i];
        if (oe == null)
        {
            fail(c, e, (char*)"asm output constraint needs an operand");
            return val_lit(0, ty_default(), false);
        }
        if (oe.kind != Nk.N_EXPR_IDENT)
        {
            fail(c, e, (char*)"asm output must name a local");
            return val_lit(0, ty_default(), false);
        }
        char* osrc = c.names.text(oe.name_id);
        rsrc[i] = osrc;
        Val* ov = osrc != null ? lookup_var(c, osrc) : null;
        if (ov == null)
        {
            fail(c, oe, (char*)"asm output local is not bound");
            return val_lit(0, ty_default(), false);
        }
        if (!t.set && ov.ty.set) { t = ov.ty; }
        char[20] cbuf;
        usz cnl = lit_raw(ocons[i], &cbuf[0], 20);
        if (cnl > 0 && cbuf[0] == '+')
        {
            // A read-write output feeds its incoming value as an operand.
            Val iv = lower_val(c, oe, null, ov.ty.set ? &ov.ty : null);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            char[160] vs;
            val_str(&iv, &vs[0], 160);
            if (on > 0 && on < 1022) { ops[on] = ','; on = on + 1; ops[on] = ' '; on = on + 1; }
            for (char* q = &vs[0]; *q != 0 && on < 1023; q++) { ops[on] = *q; on = on + 1; }
            ops[on] = 0;
        }
    }
    for (int i = 0; i < ni; i++)
    {
        Node* ie = iexp[i];
        if (ie == null)
        {
            fail(c, e, (char*)"asm input constraint needs an operand");
            return val_lit(0, ty_default(), false);
        }
        Val iv = lower_val(c, ie, null, null);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        char[160] vs;
        val_str(&iv, &vs[0], 160);
        if (on > 0 && on < 1022) { ops[on] = ','; on = on + 1; ops[on] = ' '; on = on + 1; }
        for (char* q = &vs[0]; *q != 0 && on < 1023; q++) { ops[on] = *q; on = on + 1; }
        ops[on] = 0;
    }
    if (!t.set && exp != null && exp.set) { t = *exp; }
    if (!t.set) { t = ty_unit(); }

    // Emit: one binding, one result per output (a clobber-only asm gets a
    // single unused result — the grammar needs at least one name).
    int nres = no > 0 ? no : 1;
    char*[32] rn;
    for (int i = 0; i < nres; i++)
    {
        char* pref = null;
        if (i < no && rsrc[i] != null) { pref = rsrc[i]; }
        else if (i == 0) { pref = preferred; }
        rn[i] = fresh(c, pref);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
    }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, rn[0]);
    for (int i = 1; i < nres; i++)
    {
        emit_s(c, ", %");
        emit_s(c, rn[i]);
    }
    emit_s(c, " = asm \"");
    emit_s(c, &tenc[0]);
    emit_s(c, "\", \"");
    emit_s(c, &cons[0]);
    emit_s(c, "\", (");
    emit_s(c, &ops[0]);
    emit_s(c, ") : ");
    emit_s(c, &t.air[0]);
    emit_s(c, ";\n");
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    for (int i = 0; i < no; i++)
    {
        if (rsrc[i] != null) { reg_var(c, rsrc[i], val_name(rn[i], t)); }
    }
    return val_lit(0, ty_unit(), true);
}

// The FnEnt for a resolved function declaration, registering it (and an
// extern, which reaches a value site the same way a local fn does) when the
// function has not been seen yet. Null for a generic or an unlowerable fn.
fn FnEnt* fn_entry_for(Ctx* c, Node* rs)
{
    for (int i = 0; i < c.fn_n; i++)
    {
        if (c.fns[i].decl == rs) { return &c.fns[i]; }
    }
    if (decl_is_generic(rs)) { return null; }
    int nc = register_fn(c, rs, c.fns, c.fn_n);
    if (nc >= 0) { c.fn_n = nc; }
    for (int i = 0; i < c.fn_n; i++)
    {
        if (c.fns[i].decl == rs) { return &c.fns[i]; }
    }
    return null;
}

// A function named through a module qualifier used as a VALUE (`&sched.on_tick`):
// the same lowering as a bare reference to the function. A zero-arity fn is
// called; any other becomes its closure.
fn Val lower_qualified_fn_value(Ctx* c, Node* e, Node* rs, char* preferred, TyInfo* exp)
{
    FnEnt* fe = fn_entry_for(c, rs);
    if (fe == null)
    {
        fail(c, e, (char*)"qualified function reference is not lowered (generic or unregistered)");
        return val_lit(0, ty_default(), false);
    }
    if (fe.ext) { register_extern(c, fe); }
    if (fe.arity == 0)
    {
        if (decl_may_perform(c, fe.decl)) { hose_mark_tagged(c); }
        char* rname = fresh(c, preferred);
        if (c.err != null) { return val_lit(0, ty_default(), false); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, rname);
        emit_s(c, " = call @");
        emit_s(c, fe.name);
        emit_s(c, "(");
        emit_s(c, ");\n");
        return val_name(rname, fe.res);
    }
    return to_closure(c, fe, preferred, exp, e);
}

// A `c"..."` literal: its bytes and a NUL terminator as a read-only byte blob
// (`global @air4cs_N : i8 = "...\0" : i8;`, one i8 cell per byte), and the
// pointer to it (`gptr`). The blob is emitted once per literal, so a pointer to
// it is valid for the whole program.
fn Val cstr_blob(Ctx* c, char* dec, usz dl, char* preferred)
{
    int k = c.rod_n;
    c.rod_n = c.rod_n + 1;
    char[64] nm;
    snprintf(&nm[0], 64, "air4cs_%d", k);
    buf_add(&c.rod, "global @");
    buf_add(&c.rod, &nm[0]);
    buf_add(&c.rod, " : i8 = \"");
    for (usz i = 0; i < dl; i++)
    {
        char ch0 = dec[i];
        char[3] one;
        one[0] = ch0; one[1] = 0; one[2] = 0;
        if (ch0 == '"') { one[0] = '\\'; one[1] = '"'; }
        else if (ch0 == '\\') { one[0] = '\\'; one[1] = '\\'; }
        else if (ch0 == '\n') { one[0] = '\\'; one[1] = 'n'; }
        else if (ch0 == '\t') { one[0] = '\\'; one[1] = 't'; }
        else if (ch0 == '\r') { one[0] = '\\'; one[1] = 'r'; }
        else if (ch0 == 0) { one[0] = '\\'; one[1] = '0'; }
        buf_add(&c.rod, &one[0]);
    }
    buf_add(&c.rod, "\\0\" : i8;\n");
    char* gn = fresh(c, preferred);
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, gn);
    emit_s(c, " = gptr(@");
    emit_s(c, &nm[0]);
    emit_s(c, ") : ptr;\n");
    return val_name(gn, ty_ptr(c, ty_make((char*)"i8", 8, false)));
}

// One conversion binding `let %r = OP(%v) : TO;` (trunc, zext, sext, bitcast).
// Used for pointer/integer casts, which compose a bitcast with width changes.
fn Val emit_conv_val(Ctx* c, Val v, char* op, TyInfo to, char* preferred)
{
    char* rname = fresh(c, preferred);
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    char[160] vs;
    val_str(&v, &vs[0], 160);
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, rname);
    emit_s(c, " = ");
    emit_s(c, op);
    emit_s(c, "(");
    emit_s(c, &vs[0]);
    emit_s(c, ") : ");
    emit_s(c, &to.air[0]);
    emit_s(c, ";\n");
    return val_name(rname, to);
}

fn Val lower_val_inner(Ctx* c, Node* e, char* preferred, TyInfo* exp) @noinline
{
    if (c.err != null || e == null) { return val_lit(0, ty_default(), false); }
    switch (e.kind)
    {
        case Nk.N_EXPR_INT:
        {
            if (e.p.width == 0)
            {
                TyInfo t = ty_unset();
                if (exp != null && exp.set) { t = *exp; }
                return val_lit(e.p.ival, t, false);
            }
            return val_lit(e.p.ival, ty_int_width((int)e.p.width, e.p.is_signed), true);
        }
        case Nk.N_EXPR_FLOAT:
        {
            // The decimal text rides along verbatim: AIR literals are plain
            // decimals and the checker parses them back exactly. An explicit
            // or default float context adapts the literal to it; an integer
            // context has no value a decimal can take.
            bool is32 = e.p.width == 32;
            TyInfo t = ty_make(is32 ? (char*)"f32" : (char*)"f64", is32 ? 32 : 64, true);
            if (exp != null && exp.set)
            {
                // In a float context the literal adapts to it.  In an integer
                // context the source is a runtime type error (Pride is untyped
                // and the frontend already warned); keep the decimal type and
                // let coerce() open the trap-join, the same shape a mismatched
                // non-literal operand gets.
                if (exp.air[0] == 'f') { t = *exp; }
            }
            Val fv;
            fv.lit = true;
            fv.width_set = true;
            fv.ival = 0;
            fv.name[0] = 0;
            // A folded negative decimal arrives as the text `-1.5`; the AIR
            // literal syntax is unsigned, so a leading sign is a refusal to
            // print.  Emit `sub(0:f64, 1.5:f64)` instead.
            if (e.p.sptr != null && e.p.slen > 1 && e.p.slen < 95 && e.p.sptr[0] == '-')
            {
                Val posv;
                posv.lit = true;
                posv.width_set = true;
                posv.ival = 0;
                posv.name[0] = 0;
                usz len = e.p.slen - 1;
                for (usz i = 0; i < len; i++) { posv.name[i] = e.p.sptr[i + 1]; }
                posv.name[len] = 0;
                posv.ty = t;
                char[160] ps;
                val_str(&posv, &ps[0], 160);
                char* nm = fresh(c, preferred);
                if (c.err != null) { return val_lit(0, t, true); }
                char[64] zero;
                snprintf(&zero[0], 64, "0:%s", &t.air[0]);
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, nm);
                emit_s(c, " = sub(");
                emit_s(c, &zero[0]);
                emit_s(c, ", ");
                emit_s(c, &ps[0]);
                emit_s(c, ");\n");
                return val_name(nm, t);
            }
            bool text_ok = e.p.sptr != null && e.p.slen > 0 && e.p.slen < 95;
            if (text_ok)
            {
                usz len = e.p.slen;
                for (usz i = 0; i < len; i++) { fv.name[i] = e.p.sptr[i]; }
                // The source may spell the width on the literal (`0.0f64`);
                // AIR takes the width from the binding's type annotation, and
                // a suffixed decimal confuses the checker's version lexer.
                if (len > 3 &&
                    ((fv.name[len - 3] == 'f') &&
                     ((fv.name[len - 2] == '6' && fv.name[len - 1] == '4') ||
                      (fv.name[len - 2] == '3' && fv.name[len - 1] == '2'))))
                {
                    len = len - 3;
                }
                fv.name[len] = 0;
                // An exponent form (`1.7976931348623157e308`) is not AIR's
                // spelling: the number lexer reads `x.y` and then refuses the
                // letter after it (L005, "expected a version"). Format the
                // value instead; a magnitude too wide for Val.name takes the
                // bitcast path the no-text branch already uses.
                for (usz i = 0; i < len; i++)
                {
                    if (fv.name[i] == 'e' || fv.name[i] == 'E') { text_ok = false; break; }
                }
            }
            if (!text_ok)
            {
                // No source text: format the value.  AIR's decimal literal
                // syntax is UNSIGNED, so a negative value (`~1.5` folds to
                // fval=-1.5 with no text) emits `sub(0.0:T, |x|.0:T)`.
                double av = e.p.fval;
                // Format into a wide buffer first: C3's snprintf bounds-trips
                // on the would-be length, and DBL_MAX needs 309 integer
                // digits — past Val.name's 96. When the decimal form cannot
                // fit, emit the exact bit pattern through bitcast instead
                // (an f32 value never overflows: 3.4e38 is ~55 chars).
                char[512] big;
                int nwb = snprintf(&big[0], 512, "%.15f", av);
                if (nwb >= 96 && t.width == 64)
                {
                    ulong bits = f64_bits(av);
                    char[80] blit;
                    snprintf(&blit[0], 80, "%lu:i64", bits);
                    char* bnm = fresh(c, preferred);
                    if (c.err != null) { return val_lit(0, t, true); }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, bnm);
                    emit_s(c, " = bitcast(");
                    emit_s(c, &blit[0]);
                    emit_s(c, ") : ");
                    emit_s(c, &t.air[0]);
                    emit_s(c, ";\n");
                    return val_name(bnm, t);
                }
                // Negative zero slips past the sign test (`-0.0 < 0.0` is
                // false) while "%.15f" still prints the sign, which would put
                // an inline `-0.0` in the output and trip L012 (AIR literals
                // are unsigned). `sub(0, 0)` cannot carry the sign either --
                // 1/-0.0 must stay -inf -- so emit the sign bit directly.
                if (av == 0.0 && f64_bits(av) != 0)
                {
                    char[80] zbits;
                    if (t.width == 32)
                    {
                        uint z32 = 2147483648u;
                        snprintf(&zbits[0], 80, "%u:i32", z32);
                    }
                    else
                    {
                        ulong z64 = 0x8000000000000000;
                        snprintf(&zbits[0], 80, "%lu:i64", z64);
                    }
                    char* znm = fresh(c, preferred);
                    if (c.err != null) { return val_lit(0, t, true); }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, znm);
                    emit_s(c, " = bitcast(");
                    emit_s(c, &zbits[0]);
                    emit_s(c, ") : ");
                    emit_s(c, &t.air[0]);
                    emit_s(c, ";\n");
                    return val_name(znm, t);
                }
                bool neg = av < 0.0;
                if (neg) { av = -av; }
                int nw = snprintf(&fv.name[0], 96, "%.15f", av);
                int k = nw > 0 ? nw : 0;
                while (k > 1 && fv.name[k - 1] == '0' && fv.name[k - 2] != '.')
                {
                    fv.name[k - 1] = 0;
                    k = k - 1;
                }
                if (neg)
                {
                    fv.ty = t;
                    char[160] ps;
                    val_str(&fv, &ps[0], 160);
                    char* nm = fresh(c, preferred);
                    if (c.err != null) { return val_lit(0, t, true); }
                    char[64] zero;
                    snprintf(&zero[0], 64, "0:%s", &t.air[0]);
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, nm);
                    emit_s(c, " = sub(");
                    emit_s(c, &zero[0]);
                    emit_s(c, ", ");
                    emit_s(c, &ps[0]);
                    emit_s(c, ");\n");
                    return val_name(nm, t);
                }
            }
            fv.ty = t;
            return fv;
        }
        case Nk.N_EXPR_STRING:
        {
            // Decision 7: a string lowers to its byte data on the data stack
            // plus a (ptr, len) pair. The shape follows the expected type:
            // a `str` context (or no context) gets the pair slot; a raw
            // pointer context gets the byte pointer alone.
            usz sl = e.p.sptr == null ? 0 : (usz)e.p.slen;
            char* dec = (char*)calloc(1, 1024);
            if (dec == null) { fail(c, e, (char*)"out of memory"); return val_lit(0, ty_default(), false); }
            usz dl = 0;
            if (sl > 0) { dl = a4_lit_decode(e.p.sptr, sl, dec); }
            if (e.p.aux == 4)
            {
                // `c"..."` is a NUL-terminated read-only constant, not a slot.
                Val cv = cstr_blob(c, dec, dl, preferred);
                free(dec);
                return cv;
            }
            // Pointer contexts and every C string get a NUL terminator: C
            // reads to the first zero byte, and a raw pointer carries no
            // length. Without it `puts("hi")` read past the five bytes.
            // The bytes live in this frame's stack slot, so a pointer to
            // them is valid for the rest of the function, not beyond it.
            bool cfat = true;
            if (e.p.aux == 4) { cfat = false; }
            else if (exp != null && exp.set)
            {
                AggInfo* sai0 = str_agg_of(c);
                cfat = exp.agg != null && exp.agg == sai0;
            }
            if (!cfat && dl < 1024) { dec[dl] = 0; dl = dl + 1; }
            if (dl >= 1024)
            {
                free(dec);
                fail(c, e, (char*)"string literal too long for AIR 4 lowering");
                return val_lit(0, ty_default(), false);
            }
            long blen = (long)dl;
            if (blen < 1) { blen = 1; }
            Val buf = emit_stack_slot(c, blen, preferred);
            if (c.err != null) { return buf; }
            char[160] bs;
            val_str(&buf, &bs[0], 160);
            long off = 0;
            while (off < (long)dl)
            {
                long rem = (long)dl - off;
                int w = 8;
                if (rem < 8) { w = rem >= 4 ? 4 : (rem >= 2 ? 2 : 1); }
                ulong pv = 0;
                for (int k = 0; k < w; k++)
                {
                    ulong b = (ulong)(uint)(char)dec[off + k];
                    pv = pv | ((b & 0xFFu) << (8 * k));
                }
                char[160] ap;
                if (off == 0)
                {
                    copy_str(&ap[0], 160, &bs[0]);
                }
                else
                {
                    char[32] ob;
                    snprintf(&ob[0], 32, "%d", (int)off);
                    char* on = fresh(c, null);
                    if (c.err != null) { return val_lit(0, ty_default(), false); }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, on);
                    emit_s(c, " = addr(");
                    emit_s(c, &bs[0]);
                    emit_s(c, ", ");
                    emit_s(c, &ob[0]);
                    emit_s(c, ":i64);\n");
                    ap[0] = '%';
                    copy_str(&ap[1], 159, on);
                }
                char[64] lit;
                snprintf(&lit[0], 64, "%llu:i%d", pv, w * 8);
                char* sn = fresh(c, null);
                if (c.err != null) { return val_lit(0, ty_default(), false); }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, sn);
                emit_s(c, " = store(");
                emit_s(c, &ap[0]);
                emit_s(c, ", ");
                emit_s(c, &lit[0]);
                emit_s(c, ");\n");
                off = off + w;
            }
            bool fat = cfat;
            if (!fat)
            {
                buf.ty = ty_ptr(c, ty_make((char*)"i8", 8, false));
                return buf;
            }
            Val slot = emit_stack_slot(c, 16, preferred);
            if (c.err != null) { return slot; }
            char[160] ss;
            val_str(&slot, &ss[0], 160);
            char* p1 = fresh(c, null);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, p1);
            emit_s(c, " = store(");
            emit_s(c, &ss[0]);
            emit_s(c, ", ");
            emit_s(c, &bs[0]);
            emit_s(c, ");\n");
            char* la = fresh(c, null);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, la);
            emit_s(c, " = addr(");
            emit_s(c, &ss[0]);
            emit_s(c, ", 8:i64);\n");
            char[64] llit;
            snprintf(&llit[0], 64, "%llu:i64", (ulong)dl);
            char* p2 = fresh(c, null);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            char[160] lap;
            lap[0] = '%';
            copy_str(&lap[1], 159, la);
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, p2);
            emit_s(c, " = store(");
            emit_s(c, &lap[0]);
            emit_s(c, ", ");
            emit_s(c, &llit[0]);
            emit_s(c, ");\n");
            slot.ty = ty_agg(c, str_agg_of(c));
            return slot;
        }
        case Nk.N_EXPR_PERFORM:
            return lower_perform(c, e, preferred, exp);
        case Nk.N_EXPR_HANDLE:
            return lower_handle(c, e, preferred, exp);
        case Nk.N_EXPR_RESUME:
            return lower_resume(c, e, preferred, exp);
        case Nk.N_EXPR_LAMBDA:
            return lower_lambda(c, e, preferred, exp);
        case Nk.N_EXPR_QUOTE:
            // `quote e` / `~Tree e` / `stage N e` is the delayed computation
            // `fn () -> T { e }` (legacy: Low lowers a quote as a lambda).
            // The children line up: any box-environment row comes first and
            // the quoted body is last, which is the child lower_lambda picks.
            return lower_lambda(c, e, preferred, exp);
        case Nk.N_EXPR_SPLICE:
        case Nk.N_EXPR_EVAL:
            return lower_splice(c, e, preferred, exp);
        case Nk.N_EXPR_REIFY:
            // `reify e` turns a value into its representation; for ground
            // values the representation is the value itself (the legacy
            // backend never supported the staging primitives either — they
            // are free variables there, legacy/specs/AIR.md).
            if (e.child_count == 0) { fail(c, e, (char*)"reify without a value"); return val_lit(0, ty_default(), false); }
            return lower_val(c, e.children[0], preferred, exp);
        case Nk.N_EXPR_COMPTIME:
            // `comptime e` marks e for evaluation at compile time; the
            // marker has no runtime meaning (legacy lowers it to the
            // ACMD_COMPTIME marker), so AIR 4 lowers the value itself.
            if (e.child_count == 0) { return val_lit(0, ty_unit(), true); }
            return lower_val(c, e.children[0], preferred, exp);
        case Nk.N_DECL_FN:
            // A `rewrite` rule set in expression position (`let r : Rewrite =
            // rewrite | …`): a synthetic fn with clauses and no signature.
            // The TRS pass applies every rule before lowering (always on),
            // and a Rewrite value exists at compile time only — there is no
            // runtime representation (legacy skips the decl AND the binding).
            // The dead zero gives the `let` an RHS; nothing can reference it.
            if ((e.flags & pfront_core::NF_SYNTHETIC) != 0 && e.type_ann == null)
            { return val_lit(0, ty_default(), false); }
            fail(c, e, (char*)"expression is not yet lowered to AIR 4: fn");
            return val_lit(0, ty_default(), false);
        case Nk.N_EXPR_INTERP:
            return lower_interp(c, e, preferred, exp);
        case Nk.N_EXPR_BOOL:
            return val_lit(e.p.ival, ty_i1(), true);
        case Nk.N_EXPR_CHAR:
            return val_lit(e.p.ival, ty_make((char*)"i32", 32, false), true);
        case Nk.N_EXPR_UNIT:
            return val_lit(0, ty_unit(), true);
        case Nk.N_EXPR_IDENT:
        {
            if (e.resolved != null && e.resolved.kind == Nk.N_DECL_VARIANT)
            {
                long ord;
                if (variant_ord(e.resolved, &ord))
                {
                    if (exp != null && exp.set && exp.agg != null)
                    {
                        // The context wants the enum's slot: materialise it
                        // with the tag stored (payload stays zeroed).
                        Val slot = emit_stack_slot(c, (long)exp.agg.size, preferred);
                        if (c.err != null) { return slot; }
                        slot.ty = *exp;
                        char[160] ss;
                        val_str(&slot, &ss[0], 160);
                        char* on = fresh(c, null);
                        if (c.err != null) { return slot; }
                        emit_indent(c);
                        emit_s(c, "let %");
                        emit_s(c, on);
                        emit_s(c, " = addr(");
                        emit_s(c, &ss[0]);
                        emit_s(c, ", 0:i64);\n");
                        char* vn = fresh(c, null);
                        if (c.err != null) { return slot; }
                        emit_indent(c);
                        emit_s(c, "let %");
                        emit_s(c, vn);
                        emit_s(c, " = store(%");
                        emit_s(c, on);
                        emit_s(c, ", ");
                        char[32] tl;
                        snprintf(&tl[0], 32, "%d:i64", (int)ord);
                        emit_s(c, &tl[0]);
                        emit_s(c, ");\n");
                        return slot;
                    }
                    TyInfo vt = exp != null && exp.set ? *exp : ty_make((char*)"i32", 32, true);
                    return val_lit((ulong)ord, vt, false);
                }
                fail(c, e, (char*)"variant outside its enum");
                return val_lit(0, ty_default(), false);
            }
            char* src = c.names.text(e.name_id);
            Val* v = src != null ? lookup_var(c, src) : null;
            if (v == null)
            {
                // A bare reference to a zero-argument function — a fn
                // constant like `fn K : u64 = ...` — is a call to it.
                Node* rs = e.resolved;
                FnEnt* fe = null;
                if (rs != null && rs.kind == Nk.N_DECL_FN)
                {
                    for (int i = 0; i < c.fn_n; i++)
                    {
                        if (c.fns[i].decl == rs) { fe = &c.fns[i]; break; }
                    }
                    // An extern reaches a value site the same way a local
                    // fn does (`apply(labs, ..)`, `labs as ptr`): register
                    // it so to_closure can adapt it; F8's extern entry
                    // carries the symbol and the variadic flag.
                    if (fe == null && !decl_is_generic(rs))
                    {
                        int nc = register_fn(c, rs, c.fns, c.fn_n);
                        if (nc >= 0) { c.fn_n = nc; }
                        for (int i = 0; i < c.fn_n; i++)
                        {
                            if (c.fns[i].decl == rs) { fe = &c.fns[i]; break; }
                        }
                    }
                }
                // The adapter or zero-arity call below references the
                // symbol; make sure its `extern def` header is emitted
                // (idempotent — call sites set ext_line first).
                if (fe != null && fe.ext) { register_extern(c, fe); }
                if (fe != null && fe.arity == 0)
                {
                    if (decl_may_perform(c, fe.decl)) { hose_mark_tagged(c); }
                    char* rname = fresh(c, preferred);
                    if (c.err != null) { return val_lit(0, ty_default(), false); }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, rname);
                    emit_s(c, " = call @");
                    emit_s(c, fe.name);
                    emit_s(c, "(");
                    if (fe.eff)
                    {
                        char* hpn3 = hp_var(c, e);
                        if (c.err != null) { return val_lit(0, ty_default(), false); }
                        emit_s(c, "%");
                        emit_s(c, hpn3);
                    }
                    emit_s(c, ");\n");
                    return val_name(rname, fe.res);
                }
                if (fe != null) { return to_closure(c, fe, preferred, exp, e); }
                // A module global: read through its accessor def.
                if (rs != null && (rs.kind == Nk.N_DECL_LET ||
                                   rs.kind == Nk.N_DECL_CONST ||
                                   rs.kind == Nk.N_DECL_STATIC))
                {
                    TyInfo gty;
                    char[160] rd;
                    char[160] wr;
                    char[160] ad;
                    if (!global_accessors(c, rs, &gty, &rd[0], &wr[0], &ad[0], 160))
                    {
                        return val_lit(0, ty_default(), false);
                    }
                    char* rname = fresh(c, preferred);
                    if (c.err != null) { return val_lit(0, ty_default(), false); }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, rname);
                    emit_s(c, " = call @");
                    emit_s(c, &rd[0]);
                    emit_s(c, "(\n");
                    emit_s(c, "    );\n");
                    return val_name(rname, gty);
                }
                fail(c, e, (char*)"identifier is not a local binding (globals and imports are not yet lowered)");
                return val_lit(0, ty_default(), false);
            }
            if (v.name[0] == '$')
            {
                fail(c, e, (char*)"resume continuation used outside its call");
                return val_lit(0, ty_default(), false);
            }
            return *v;
        }
        case Nk.N_EXPR_FIELD:
        {
            // `p.x` on a scalarized by-value parameter: the field's value.
            if (e.child_count >= 1 && e.children[0] != null &&
                e.children[0].kind == Nk.N_EXPR_IDENT && e.children[0].resolved != null)
            {
                int sslot = sc_slot_of(c, e.children[0].resolved);
                if (sslot >= 0)
                {
                    return scal_field_read(c, e, c.sc_agg[sslot], &c.sc_val[sslot * SC_MAX_FIELDS], preferred, exp);
                }
                int lslot = sl_find(c, e.children[0].resolved);
                if (lslot >= 0)
                {
                    return scal_field_read(c, e, c.sl_agg[lslot], &c.sl_val[lslot * SC_MAX_FIELDS], preferred, exp);
                }
            }
            // `mod.fn` used as a value (`&sched.on_tick`): a function, not a field.
            if (e.resolved != null && e.resolved.kind == Nk.N_DECL_FN)
            {
                return lower_qualified_fn_value(c, e, e.resolved, preferred, exp);
            }
            // `.len` / `.ptr` on an array value (decision 8) — in a
            // helper: lower_val_inner's frame feeds the MAX_NEST deep-call
            // budget, and these locals made x12 overflow before the guard.
            bool f_hnd = false;
            Val f_v = field_array_access(c, e, preferred, exp, &f_hnd);
            if (f_hnd) { return f_v; }
            // `Color.Red` (and a resolver-bound chain): a qualified variant
            // reference is the variant's integer tag.
            Node* vd = e.resolved;
            if (vd == null || vd.kind != Nk.N_DECL_VARIANT)
            {
                vd = null;
                if (e.child_count > 0 && e.children[0] != null &&
                    e.children[0].resolved != null &&
                    e.children[0].resolved.kind == Nk.N_DECL_ENUM)
                {
                    Node* en = e.children[0].resolved;
                    char* fname = c.names.text(e.name_id);
                    for (usz i = 0; i < en.child_count && fname != null; i++)
                    {
                        Node* v = en.children[i];
                        if (v != null && v.kind == Nk.N_DECL_VARIANT &&
                            v.name_id == e.name_id)
                        {
                            vd = v;
                            break;
                        }
                    }
                }
            }
            if (vd != null && vd.kind == Nk.N_DECL_VARIANT)
            {
                long ord;
                if (variant_ord(vd, &ord))
                {
                    TyInfo vt = exp != null && exp.set ? *exp : ty_make((char*)"i32", 32, true);
                    return val_lit((ulong)ord, vt, false);
                }
            }
            // A module-qualified global (`syscalls.NR_CLOSE`): the
            // resolver bound the whole chain to the const itself, and the
            // module head has no declaration to lower as a value — read the
            // global through its accessor exactly like the bare-ident path.
            Node* qg = e.resolved;
            if (qg != null && (qg.kind == Nk.N_DECL_LET ||
                               qg.kind == Nk.N_DECL_CONST ||
                               qg.kind == Nk.N_DECL_STATIC))
            {
                TyInfo gty;
                char[160] rd;
                char[160] wr;
                char[160] ad;
                if (!global_accessors(c, qg, &gty, &rd[0], &wr[0], &ad[0], 160))
                {
                    return val_lit(0, ty_default(), false);
                }
                char* rname = fresh(c, preferred);
                if (c.err != null) { return val_lit(0, ty_default(), false); }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, rname);
                emit_s(c, " = call @");
                emit_s(c, &rd[0]);
                emit_s(c, "(\n    );\n");
                // The global keeps its own type, as the bare-ident path does:
                // fitting it to the expectation narrowed `(cdefs.HDR + p) as
                // u16` to i16 against a u64 `p`, and the mismatch opened a
                // join whose producer lost the operand (trap at runtime).
                return val_name(rname, gty);
            }
            // An aggregate field read: the base lowers to its slot pointer
            // (a `ptr` base points straight at the object), then `addr` +
            // `load` name the field at its packed offset.
            if (e.child_count >= 1)
            {
                Val bv = lower_val(c, e.children[0], null, null);
                if (c.err != null) { return bv; }
                AggInfo* ai = null;
                // A literal base is legal here: an integer-to-pointer cast
                // lowers to a trap join whose continuation carries a null
                // literal of the TARGET pointer type, and the field read
                // belongs to that (unreachable) continuation. The pointee
                // layout rides the literal's type exactly as it rides a
                // name's; refusing the lit was what kept the stdlib files
                // that cast `(base as i64 + off) as *T` from emitting at all.
                if (bv.ty.set)
                {
                    if (bv.ty.agg != null) { ai = bv.ty.agg; }
                    else if (bv.ty.ptr_elem != null && bv.ty.ptr_elem.agg != null)
                    {
                        // A `ptr` base points straight at the object; its
                        // pointee layout rides the pointer type.
                        ai = bv.ty.ptr_elem.agg;
                    }
                    else
                    {
                        // Recover the pointee layout from the base's annotation.
                        TyInfo elem = ty_unset();
                        if (pointee_ty(e.children[0], c, &elem) && elem.agg != null)
                        {
                            ai = elem.agg;
                        }
                    }
                }
                if (ai != null)
                {
                    int fi = -1;
                    if (e.p.aux == 1)
                    {
                        // A tuple projection (`p.0`): the parser stores the
                        // component index in the payload, not a name.
                        fi = (int)e.p.ival;
                        if (fi < 0 || fi >= ai.n) { fi = -1; }
                    }
                    else
                    {
                        for (int i = 0; i < ai.n; i++)
                        {
                            if (e.name_id != 0 && ai.f[i].name_id == e.name_id) { fi = i; break; }
                        }
                    }
                    if (fi >= 0)
                    {
                        char[160] bs;
                        val_str(&bv, &bs[0], 160);
                        char[32] ob;
                        snprintf(&ob[0], 32, "%d", (int)ai.f[fi].off);
                        char* on = fresh(c, null);
                        if (c.err != null) { return bv; }
                        emit_indent(c);
                        emit_s(c, "let %");
                        emit_s(c, on);
                        emit_s(c, " = addr(");
                        emit_s(c, &bs[0]);
                        emit_s(c, ", ");
                        emit_s(c, &ob[0]);
                        emit_s(c, ":i64);\n");
                        char* vn = fresh(c, preferred);
                        if (c.err != null) { return bv; }
                        emit_indent(c);
                        emit_s(c, "let %");
                        emit_s(c, vn);
                        emit_s(c, " = load(%");
                        emit_s(c, on);
                        emit_s(c, ") : ");
                        TyInfo lty = ai.f[fi].ty;
                        if (!lty.set && exp != null && exp.set) { lty = *exp; }
                        if (!lty.set)
                        {
                            fail(c, e, (char*)"field type is not inferable in AIR 4");
                            return bv;
                        }
                        emit_s(c, &lty.air[0]);
                        emit_s(c, ";\n");
                        Val rv = val_name(vn, lty);
                        if (exp != null && exp.set) { rv = fit_to(c, rv, *exp, preferred, e); }
                        return rv;
                    }
                }
            }
            if (c.field_tail)
            {
                // The base's instructions are already out; cut the path.
                emit_indent(c);
                emit_s(c, "trap;\n");
                c.terminated = true;
                return val_lit(0, exp != null && exp.set ? *exp : ty_default(), false);
            }
            {
                char[240] fmsg;
                int bk = e.child_count > 0 && e.children[0] != null ? (int)e.children[0].kind : -1;
                int bres = e.child_count > 0 && e.children[0] != null && e.children[0].resolved != null ? (int)e.children[0].resolved.kind : -1;
                snprintf(&fmsg[0], 240, "field access is not yet lowered to AIR 4 (aggregates need elaboration; base kind %d resolved %d)", bk, bres);
                fail(c, e, &fmsg[0]);
            }
            return val_lit(0, ty_default(), false);
        }
        case Nk.N_EXPR_TUPLE:
        {
            // A tuple value is its data-stack slot (decision 4): lower each
            // component, reserve the slot, and store them at packed offsets.
            int n = (int)e.child_count;
            // The slot cap tracks the wide-constructs test (20-element
            // tuples; the old 16-slot arrays silently refused them once the
            // lambda-pipe path started actually lowering the operand).
            if (n < 1 || n > 20)
            {
                fail(c, e, (char*)"tuple literal arity not supported for a slot");
                return val_lit(0, ty_default(), false);
            }
            TyInfo at = ty_unset();
            bool have_ty = e.type_ann != null && ty_from_node(e.type_ann, c, &at) == 0 &&
                           at.agg != null;
            if (!have_ty && exp != null && exp.set && exp.agg != null)
            {
                // No annotation on the literal, but the context knows the
                // tuple type (a return or assignment position): the
                // component types come from there, so a literal component
                // like `0` prints with its width instead of bare.
                at = *exp;
                have_ty = true;
            }
            Val[20] cs;
            long[20] offs;
            long total = 0;
            for (int i = 0; i < n; i++)
            {
                TyInfo* want = null;
                if (have_ty && i < at.agg.n) { want = &at.agg.f[i].ty; }
                cs[i] = lower_val(c, e.children[i], null, want);
                if (c.err != null) { return cs[i]; }
                offs[i] = total;
                total = total + ty_size_of(&cs[i].ty);
            }
            if (!have_ty)
            {
                // No annotation: derive the layout from the lowered
                // components so later field reads agree with the stores.
                if (c.agg_n >= AGG_CAP) { fail(c, e, (char*)"too many aggregate layouts"); return val_lit(0, ty_default(), false); }
                AggInfo* ai = &c.agg_pool[c.agg_n];
                c.agg_n = c.agg_n + 1;
                ai.size = 0;
                ai.n = n;
                for (int i = 0; i < n; i++)
                {
                    ai.f[i].name_id = 0;
                    ai.f[i].off = offs[i];
                    ai.f[i].ty = cs[i].ty;
                }
                ai.size = total;
                at = ty_agg(c, ai);
            }
            Val slot = emit_stack_slot(c, at.agg.size, preferred);
            if (c.err != null) { return slot; }
            slot.ty = at;
            char[160] ss;
            val_str(&slot, &ss[0], 160);
            for (int i = 0; i < n; i++)
            {
                if (cs[i].ty.set && cs[i].ty.agg == null && ty_size_of(&cs[i].ty) == 0) { continue; }
                char[32] ob;
                snprintf(&ob[0], 32, "%d", (int)offs[i]);
                char* on = fresh(c, null);
                if (c.err != null) { return slot; }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, on);
                emit_s(c, " = addr(");
                emit_s(c, &ss[0]);
                emit_s(c, ", ");
                emit_s(c, &ob[0]);
                emit_s(c, ":i64);\n");
                char[160] vs;
                val_str(&cs[i], &vs[0], 160);
                char* un = fresh(c, null);
                if (c.err != null) { return slot; }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, un);
                emit_s(c, " = store(%");
                emit_s(c, on);
                emit_s(c, ", ");
                emit_s(c, &vs[0]);
                emit_s(c, ");\n");
            }
            return slot;
        }
        case Nk.N_EXPR_STRUCT_LIT:
        {
            // children[0] is the type (a full literal) or the base value (an
            // update `c { field: v }`); the rest are field initialisers.
            if (e.child_count < 1) { fail(c, e, (char*)"malformed struct literal"); return val_lit(0, ty_default(), false); }
            AggInfo* ai = null;
            bool is_update = false;
            if (e.resolved != null &&
                (e.resolved.kind == Nk.N_DECL_STRUCT || e.resolved.kind == Nk.N_DECL_UNION))
            {
                ai = agg_build_decl(c, e.resolved);
            }
            else
            {
                is_update = true;
            }
            Val base;
            bool has_base = false;
            if (is_update)
            {
                base = lower_val(c, e.children[0], null, null);
                if (c.err != null) { return base; }
                if (!base.ty.set || base.ty.agg == null)
                {
                    fail(c, e, (char*)"struct update needs an aggregate base");
                    return val_lit(0, ty_default(), false);
                }
                ai = base.ty.agg;
                has_base = true;
            }
            if (ai == null) { fail(c, e, (char*)"struct literal type not representable"); return val_lit(0, ty_default(), false); }
            Val slot = emit_stack_slot(c, ai.size, preferred);
            if (c.err != null) { return slot; }
            slot.ty = ty_agg(c, ai);
            char[160] ss;
            val_str(&slot, &ss[0], 160);
            if (has_base)
            {
                // Copy the base slot field by field, then apply overrides.
                char[160] bss;
                val_str(&base, &bss[0], 160);
                for (int i = 0; i < ai.n; i++)
                {
                    char[32] ob;
                    snprintf(&ob[0], 32, "%d", (int)ai.f[i].off);
                    char* so = fresh(c, null);
                    char* lo = fresh(c, null);
                    if (c.err != null) { return slot; }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, so);
                    emit_s(c, " = addr(");
                    emit_s(c, &bss[0]);
                    emit_s(c, ", ");
                    emit_s(c, &ob[0]);
                    emit_s(c, ":i64);\n");
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, lo);
                    emit_s(c, " = addr(");
                    emit_s(c, &ss[0]);
                    emit_s(c, ", ");
                    emit_s(c, &ob[0]);
                    emit_s(c, ":i64);\n");
                    char* ln = fresh(c, null);
                    if (c.err != null) { return slot; }
                    char[32] wb;
                    snprintf(&wb[0], 32, "%d", (int)ty_size_of(&ai.f[i].ty));
                    // load the source field, store it into the destination
                    char* lv = fresh(c, null);
                    if (c.err != null) { return slot; }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, lv);
                    emit_s(c, " = load(%");
                    emit_s(c, so);
                    emit_s(c, ") : ");
                    emit_s(c, &ai.f[i].ty.air[0]);
                    emit_s(c, ";\n");
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, ln);
                    emit_s(c, " = store(%");
                    emit_s(c, lo);
                    emit_s(c, ", %");
                    emit_s(c, lv);
                    emit_s(c, ");\n");
                }
            }
            for (usz i = 1; i < e.child_count; i++)
            {
                Node* fi = e.children[i];
                if (fi == null || fi.kind != Nk.N_EXPR_FIELD_INIT || fi.child_count < 1) { continue; }
                int fidx = -1;
                for (int k = 0; k < ai.n; k++)
                {
                    if (fi.name_id != 0 && ai.f[k].name_id == fi.name_id) { fidx = k; break; }
                }
                if (fidx < 0)
                {
                    // An unknown field name: there is no offset to store to.
                    // The literal's value is left as the zero-filled slot
                    // (the frontend already reported the field error where
                    // it can), never a wrong field write.
                    continue;
                }
                TyInfo ft = ai.f[fidx].ty;
                Val v = lower_val(c, fi.children[0], null, ft.set ? &ft : null);
                if (c.err != null) { return slot; }
                if (!ft.set && v.ty.set)
                {
                    // Backfill: a generic field (`val : T`) has no type
                    // until a construction supplies one.
                    ai.f[fidx].ty = v.ty;
                }
                char[32] ob;
                snprintf(&ob[0], 32, "%d", (int)ai.f[fidx].off);
                char* on = fresh(c, null);
                if (c.err != null) { return slot; }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, on);
                emit_s(c, " = addr(");
                emit_s(c, &ss[0]);
                emit_s(c, ", ");
                emit_s(c, &ob[0]);
                emit_s(c, ":i64);\n");
                char[160] vs;
                val_str(&v, &vs[0], 160);
                char* un = fresh(c, null);
                if (c.err != null) { return slot; }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, un);
                emit_s(c, " = store(%");
                emit_s(c, on);
                emit_s(c, ", ");
                emit_s(c, &vs[0]);
                emit_s(c, ");\n");
            }
            return slot;
        }
        case Nk.N_EXPR_TRANSMUTE:
        {
            // `transmute(e, T)` reinterprets the bits — `bitcast` in AIR.
            if (e.child_count < 1) { fail(c, e, (char*)"malformed transmute"); return val_lit(0, ty_default(), false); }
            TyInfo to = ty_unset();
            Node* tann = e.type_ann != null ? e.type_ann : (exp != null && exp.set ? null : null);
            if (e.type_ann != null)
            {
                if (ty_from_node(e.type_ann, c, &to) != 0)
                {
                    fail(c, e, (char*)"transmute target is not representable in AIR 4");
                    return val_lit(0, ty_default(), false);
                }
            }
            else if (exp != null && exp.set) { to = *exp; }
            // `| x -> transmute(x)` sits in return position: the enclosing
            // function's result type is the target.
            else if (c.res.set) { to = c.res; }
            else
            {
                fail(c, e, (char*)"transmute needs a target type");
                return val_lit(0, ty_default(), false);
            }
            (void)tann;
            Val tv = lower_val(c, e.children[0], preferred, to.set ? &to : exp);
            if (c.err != null) { return tv; }
            if (!tv.ty.set) { tv.ty = to; }
            char* rname = fresh(c, preferred);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            char[160] vs;
            val_str(&tv, &vs[0], 160);
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, rname);
            emit_s(c, " = bitcast(");
            emit_s(c, &vs[0]);
            emit_s(c, ") : ");
            emit_s(c, &to.air[0]);
            emit_s(c, ";\n");
            return val_name(rname, to);
        }
        case Nk.N_EXPR_CAST:
        {
            // air_low: literals take the target type directly; everything
            // else keeps its own type. The AIR 4 kernel has no conversion
            // operations, so only casts that do not change the AIR type
            // (u32 -> i32, enum tags, literal retags) can lower.
            if (e.child_count < 1) { fail(c, e, (char*)"malformed cast"); return val_lit(0, ty_default(), false); }
            TyInfo to = ty_unset();
            if (e.type_ann != null)
            {
                if (ty_from_node(e.type_ann, c, &to) != 0)
                {
                    char[160] td;
                    char[240] tm;
                    ty_desc(e.type_ann, c.names, &td[0], 160);
                    snprintf(&tm[0], 240, "cast target is not representable in AIR 4: %s", &td[0]);
                    fail(c, e, &tm[0]);
                    return val_lit(0, ty_default(), false);
                }
            }
            // `e as dyn I` builds the trait object: a {vtable, data} pair
            // whose vtable is this cast's (interface, static type) impl
            // table and whose data pointer is the operand's slot.
            if (to.set && to.agg != null && to.agg.decl != null &&
                to.agg.decl.kind == Nk.N_DECL_INTERFACE)
            {
                return lower_dyn_cast(c, e, to, preferred, exp);
            }
            Node* c0 = e.children[0];
            bool lit0 = c0.kind == Nk.N_EXPR_INT || c0.kind == Nk.N_EXPR_BOOL ||
                        c0.kind == Nk.N_EXPR_CHAR || c0.kind == Nk.N_EXPR_FLOAT;
            if (lit0 && to.set)
            {
                return lower_val(c, c0, preferred, &to);
            }
            // A pointer target is not an expectation for the operand: the
            // operand keeps its own type (`(base + off) as *u64` adds two
            // integers). Lowering it under a ptr expectation dropped both
            // operands (add(0, 0)). Literals still take the target above.
            TyInfo* opexp = to.set && !same(&to.air[0], "ptr") ? &to : exp;
            Val v = lower_val(c, c0, preferred, opexp);
            if (c.err != null || !to.set) { return v; }
            if (!v.ty.set) { v.ty = to; return v; }
            if (same(&v.ty.air[0], &to.air[0])) { v.ty = to; return v; }
            if (v.lit)
            {
                // Untyped or wider-context literal: retag to the target.
                if (!lit0) { v.ty = to; return v; }
                return lower_val(c, c0, preferred, &to);
            }
            // Width change: AIR 4 has explicit conversions. The float
            // families pick their own operations; among integers the AIR
            // type is an iN bitvector with no signedness, so the source
            // type picks sign vs zero extension; narrowing keeps the low
            // bits. Equal widths retag only within one family — i64 -> f64
            // is a numeric conversion, not the same bits.
            if (!v.ty.set) { v.ty = to; return v; }
            bool vfloat = v.ty.air[0] == 'f';
            bool tfloat = to.air[0] == 'f';
            if (v.ty.width == to.width && vfloat == tfloat) { v.ty = to; return v; }
            // Pointer <-> integer casts are `bitcast` to or from i64, with
            // a width change for narrower integers. A pointer-to-pointer
            // cast (including aggregates, which are also `ptr`) is a retag.
            if (!vfloat && !tfloat &&
                (same(&v.ty.air[0], "ptr") || same(&to.air[0], "ptr")))
            {
                if (same(&v.ty.air[0], "ptr") && same(&to.air[0], "ptr"))
                {
                    v.ty = to;
                    return v;
                }
                // AIR 4 converts a pointer only to or from i64 (`bitcast`);
                // narrower integers compose a width change around it.
                TyInfo i64t = ty_make((char*)"i64", 64, false);
                if (same(&v.ty.air[0], "ptr"))
                {
                    Val w = emit_conv_val(c, v, (char*)"bitcast", i64t, preferred);
                    if (c.err != null || to.width == 64) { w.ty = to; return w; }
                    return emit_conv_val(c, w, (char*)"trunc", to, preferred);
                }
                Val w = v;
                if (v.ty.width < 64)
                {
                    char* ext = v.ty.sg ? (char*)"sext" : (char*)"zext";
                    w = emit_conv_val(c, v, ext, i64t, preferred);
                    if (c.err != null) { return w; }
                }
                return emit_conv_val(c, w, (char*)"bitcast", to, preferred);
            }
            char[16] cop;
            if (vfloat || tfloat)
            {
                if (vfloat && tfloat)
                {
                    if (to.width > v.ty.width) { copy_str(&cop[0], 16, "fpext"); }
                    else { copy_str(&cop[0], 16, "fptrunc"); }
                }
                else if (vfloat)
                {
                    if (to.sg) { copy_str(&cop[0], 16, "fptosi"); }
                    else { copy_str(&cop[0], 16, "fptoui"); }
                }
                else
                {
                    if (v.ty.sg) { copy_str(&cop[0], 16, "sitofp"); }
                    else { copy_str(&cop[0], 16, "uitofp"); }
                }
            }
            else if (to.width < v.ty.width) { copy_str(&cop[0], 16, "trunc"); }
            else if (v.ty.sg) { copy_str(&cop[0], 16, "sext"); }
            else { copy_str(&cop[0], 16, "zext"); }
            char* rname = fresh(c, preferred);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            char[160] vs;
            val_str(&v, &vs[0], 160);
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, rname);
            emit_s(c, " = ");
            emit_s(c, &cop[0]);
            emit_s(c, "(");
            emit_s(c, &vs[0]);
            emit_s(c, ") : ");
            emit_s(c, &to.air[0]);
            emit_s(c, ";\n");
            return val_name(rname, to);
        }
        case Nk.N_EXPR_ASSUME:
        {
            // `freeze e` (p.aux == 1) passes the operand through;
            // `assume`/`invariant` yield the bool condition — a false
            // promise is UB, so the condition value itself is the result.
            if (e.child_count < 1) { fail(c, e, (char*)"malformed assume"); return val_lit(0, ty_default(), false); }
            if (e.p.aux == 1) { return lower_val(c, e.children[0], preferred, exp); }
            TyInfo i1 = ty_i1();
            TyInfo* want = exp != null && exp.set ? exp : &i1;
            return lower_val(c, e.children[0], preferred, want);
        }
        case Nk.N_EXPR_UNCHECKED:
        case Nk.N_EXPR_UNSAFE:
            // Bounds/UB checks are suppressed; the AIR 4 path has no memory
            // checks to suppress, so the wrapper is its operand.
            if (e.child_count < 1) { fail(c, e, (char*)"malformed unchecked"); return val_lit(0, ty_default(), false); }
            return lower_val(c, e.children[0], preferred, exp);
        case Nk.N_EXPR_BINARY:
            return lower_binary(c, e, preferred, exp);
        case Nk.N_EXPR_UNARY:
            return lower_unary(c, e, preferred, exp);
        case Nk.N_EXPR_CALL:
            return lower_call(c, e, preferred, exp);
        case Nk.N_EXPR_METHOD:
        {
            // `recv.m(args)` is `m(recv, args)`; a module-path receiver
            // (`mod.fn(args)`) and a type receiver (`Type.m(inst)`) drop the
            // receiver — the same rule the AIR 3.1 lowerer uses.
            if (e.child_count < 1) { fail(c, e, (char*)"malformed method call"); return val_lit(0, ty_default(), false); }
            Node* recv = e.children[0];
            // `E.op(args)` with the effect as receiver is a perform.
            if (recv.resolved != null && recv.resolved.kind == Nk.N_DECL_EFFECT)
            {
                return lower_perform_method(c, e, preferred, exp);
            }
            bool qualified = recv.resolved != null &&
                (recv.resolved.kind == Nk.N_PROGRAM || recv.resolved.kind == Nk.N_MODULE);
            bool ty_recv = recv.kind == Nk.N_EXPR_IDENT && recv.resolved != null &&
                (recv.resolved.kind == Nk.N_DECL_STRUCT || recv.resolved.kind == Nk.N_DECL_TYPE ||
                 recv.resolved.kind == Nk.N_DECL_ENUM || recv.resolved.kind == Nk.N_DECL_UNION ||
                 recv.resolved.kind == Nk.N_DECL_INTERFACE);
            int arg0 = (qualified || ty_recv) ? 1 : 0;
            return lower_call_args(c, e, e, arg0, preferred, exp);
        }
        case Nk.N_EXPR_IF:
        case Nk.N_EXPR_MATCH:
        case Nk.N_EXPR_WHILE:
        case Nk.N_EXPR_FOR:
        case Nk.N_EXPR_LOOP:
        case Nk.N_EXPR_ASSERT:
        case Nk.N_EXPR_WITH:
        case Nk.N_BLOCK:
        {
            TyInfo pri = ty_unset();
            if (exp != null && exp.set) { pri = *exp; }
            else { pri = infer_ty(c, e); }
            if (!pri.set) { pri = ty_default(); }
            char* psrc = preferred;
            if (psrc != null && psrc[0] == 0) { psrc = null; }
            int idx = open_join(c, e, psrc, true, pri);
            if (c.err != null || idx < 0) { return val_lit(0, pri, true); }
            return join_primary_val(c, idx);
        }
        case Nk.N_EXPR_ALLOC:
        {
            // `alloc T` reserves the object's bytes on the data stack
            // (decision 2, v1): the slot lives until the function returns,
            // so no heap call is needed. The pointee rides the pointer type
            // so `p[i]` scales by the element.
            Node* aty = e.type_ann;
            if (aty == null && e.child_count >= 1) { aty = e.children[0]; }
            if (aty == null)
            {
                fail(c, e, (char*)"alloc needs a type");
                return val_lit(0, ty_default(), false);
            }
            TyInfo elem = ty_unset();
            if (aty.kind == Nk.N_TY_ARRAY && aty.child_count >= 1)
            {
                ty_from_node(aty.children[0], c, &elem);
            }
            else
            {
                ty_from_node(aty, c, &elem);
            }
            Val slot;
            if (aty.kind == Nk.N_TY_ARRAY && aty.child_count >= 2)
            {
                Node* ec = aty.children[0];
                Node* cnt = aty.children[1];
                long es = agg_size(c, ec);
                if (cnt != null && cnt.kind == Nk.N_EXPR_INT)
                {
                    slot = emit_stack_slot(c, es * (long)cnt.p.ival, preferred);
                }
                else
                {
                    // A dynamic count: `stack(mul(count, elem_size))`.
                    TyInfo ity = ty_make((char*)"i64", 64, true);
                    Val cv = lower_val(c, cnt, null, &ity);
                    if (c.err != null) { return cv; }
                    if (!coerce(c, &cv, ity, cnt)) { return cv; }
                    char[160] cs;
                    val_str(&cv, &cs[0], 160);
                    char* szn = fresh(c, null);
                    if (c.err != null) { return val_lit(0, ty_default(), false); }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, szn);
                    emit_s(c, " = mul(");
                    emit_s(c, &cs[0]);
                    emit_s(c, ", ");
                    char[32] eb;
                    snprintf(&eb[0], 32, "%d:i64", (int)es);
                    emit_s(c, &eb[0]);
                    emit_s(c, ");\n");
                    char* pn = fresh(c, preferred);
                    if (c.err != null) { return val_lit(0, ty_default(), false); }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, pn);
                    emit_s(c, " = stack(%");
                    emit_s(c, szn);
                    emit_s(c, ") : ptr;\n");
                    slot = val_name(pn, ty_ptr(c, elem));
                    if (c.err != null) { return slot; }
                    return slot;
                }
            }
            else
            {
                slot = emit_stack_slot(c, agg_size(c, aty), preferred);
            }
            if (c.err != null) { return slot; }
            slot.ty = ty_ptr(c, elem);
            if (c.err != null) { return slot; }
            return slot;
        }
        case Nk.N_EXPR_FREE:
        {
            // Data-stack slots live until the function returns (decision 2
            // v1): `free` is a no-op. The argument is a pure value in the
            // corpus, so nothing is emitted for it either.
            return val_lit(0, ty_unit(), true);
        }
        case Nk.N_EXPR_REF:
            return lower_ref(c, e, preferred);
        case Nk.N_EXPR_DEREF:
            return lower_deref(c, e, preferred);
        case Nk.N_EXPR_VOLATILE:
            return lower_volatile(c, e, preferred);
        case Nk.N_EXPR_ARRAY:
            return lower_array_lit(c, e, preferred, exp);
        case Nk.N_EXPR_INDEX:
            return lower_index(c, e, preferred);
        case Nk.N_EXPR_OFFSETOF:
        {
            // `offset_of(T, field)`: the packed byte offset of the field in the
            // record's slot layout -- the same offset rule `base.field` reads.
            // The result is the expected integer type (i64 in practice).
            int off = -1;
            if (e.type_ann != null && e.name_id != 0)
            {
                AggInfo* ai = null;
                if (e.type_ann.kind == Nk.N_DECL_STRUCT || e.type_ann.kind == Nk.N_DECL_UNION)
                {
                    ai = agg_build_decl(c, e.type_ann);
                }
                else if (e.type_ann.resolved != null &&
                         (e.type_ann.resolved.kind == Nk.N_DECL_STRUCT ||
                          e.type_ann.resolved.kind == Nk.N_DECL_UNION))
                {
                    ai = agg_build_decl(c, e.type_ann.resolved);
                }
                else if (e.type_ann.kind == Nk.N_TY_TUPLE)
                {
                    ai = agg_build_tuple(c, e.type_ann);
                }
                if (ai != null)
                {
                    for (int i = 0; i < ai.n; i++)
                    {
                        if (ai.f[i].name_id == e.name_id) { off = (int)ai.f[i].off; break; }
                    }
                }
            }
            if (off < 0)
            {
                fail(c, e, (char*)"offset_of field is not in the type's layout");
                return val_lit(0, ty_default(), false);
            }
            TyInfo t = ty_unset();
            if (exp != null && exp.set) { t = *exp; }
            return val_lit((ulong)off, t, false);
        }
        case Nk.N_EXPR_SIZEOF:
        case Nk.N_EXPR_ALIGNOF:
        {
            // `sizeof(T)` / `alignof(T)`: the measured type rides in
            // type_ann (the parser stores the operand type there) and the
            // frontend's layout functions give the same answer any const
            // fold would. The integer adapts to the clause context (u64).
            // Sizes come from the same layout the loads and stores use
            // (agg_size), so `sizeof(T)` and the offsets of T's fields agree.
            // Alignment is the natural rule on that size: 1, 2, 4 or 8.
            long s = agg_size(c, e.type_ann);
            if (e.kind == Nk.N_EXPR_ALIGNOF)
            {
                s = s <= 1 ? 1 : (s <= 2 ? 2 : (s <= 4 ? 4 : 8));
            }
            TyInfo t = ty_unset();
            if (exp != null && exp.set) { t = *exp; }
            return val_lit((ulong)s, t, false);
        }
        case Nk.N_EXPR_NULL:
        {
            // `null` is the zero pointer: `0 : ptr` (AIR has no null op;
            // the checker accepts an int literal at pointer width).
            return val_lit(0, ty_make((char*)"ptr", 1000, false), false);
        }
        case Nk.N_EXPR_UNREACHABLE:
        {
            // `unreachable` as a value: the path traps exactly, so the
            // binding that consumes it is in an unreachable continuation —
            // open the trap-join and hand the caller a zero of its type.
            open_trap(c, e);
            if (c.err != null) { return val_lit(0, ty_default(), false); }
            TyInfo t = ty_unset();
            if (exp != null && exp.set) { t = *exp; }
            return val_lit(0, t, false);
        }
        case Nk.N_EXPR_SYSCALL:
        {
            return lower_syscall(c, e, preferred);
        }
        case Nk.N_EXPR_FENCE:
        {
            return lower_fence(c, e, preferred);
        }
        case Nk.N_EXPR_ATOMIC:
        {
            return lower_atomic(c, e, preferred);
        }
        case Nk.N_EXPR_POISON:
        {
            // An undefined value is any value of its type (spec §14:
            // poison is UB only when USED, and a use admits any result),
            // so it lowers to the zero of its (context) type.
            TyInfo t = ty_unset();
            if (exp != null && exp.set) { t = *exp; }
            else if (e.type_ann != null && ty_from_node(e.type_ann, c, &t) != 0) { t = ty_unset(); }
            // With neither context nor annotation take the default width —
            // an untagged literal would not be an AIR value at all.
            if (!t.set) { t = ty_default(); }
            return val_lit(0, t, false);
        }
        case Nk.N_EXPR_ASM:
            return lower_asm(c, e, preferred, exp);
        default:
            char[200] tm;
            snprintf(&tm[0], 200, "expression is not yet lowered to AIR 4: %s", pfront_core::kind_name(e.kind));
            fail(c, e, &tm[0]);
            return val_lit(0, ty_default(), false);
    }
}

fn void bind_clause(Ctx* c, Node* pat)
{
    if (c.arity == 1 && pat.kind == Nk.N_PAT_IDENT)
    {
        char* src = c.names.text(pat.name_id);
        Val* pv = lookup_var(c, c.slot_src[0]);
        if (src != null && pv != null) { reg_var(c, src, *pv); }
        return;
    }
    // A single parameter matched as a whole aggregate (`P { x }`, or a
    // tuple-typed parameter under its own pattern): the slot is the value.
    if (c.arity == 1 &&
        (pat.kind == Nk.N_PAT_STRUCT || pat.kind == Nk.N_PAT_TUPLE))
    {
        Val* pv = lookup_var(c, c.slot_src[0]);
        if (pv != null) { bind_pat_idents(c, pat, *pv); }
        return;
    }
    if (pat.kind == Nk.N_PAT_TUPLE)
    {
        for (usz i = 0; i < pat.child_count && i < (usz)c.arity; i++)
        {
            Node* sp = pat.children[i];
            if (sp == null) { continue; }
            Val* pv = lookup_var(c, c.slot_src[i]);
            if (pv == null) { continue; }
            if (sp.kind == Nk.N_PAT_IDENT)
            {
                char* src = c.names.text(sp.name_id);
                if (src != null) { reg_var(c, src, *pv); }
            }
            else
            {
                // Nested constructor pattern (`(Dollars(a), Dollars(b))`).
                bind_pat_idents(c, sp, *pv);
            }
        }
        return;
    }
    // `Meters(d)`: the single parameter's value IS the payload; a payload
    // enum's parameter is the slot, which the binder projects.
    if (c.arity == 1 && pat.kind == Nk.N_PAT_VARIANT)
    {
        Val* pv = lookup_var(c, c.slot_src[0]);
        if (pv != null) { bind_pat_idents(c, pat, *pv); }
    }
}

// The parameter-list form `fn f(a: T) -> R { ... }` stores its parameters as
// N_DECL_PARAM children and its body as an N_BLOCK; type_ann holds only the
// result. The clause form `fn f : (T) -> R | pat -> body` stores the whole
// signature in type_ann. Both are legal Pfront; legacy lowering serves both.
fn Node* fn_block_body(Node* decl)
{
    if (decl == null) { return null; }
    for (usz i = 0; i < decl.child_count; i++)
    {
        Node* ch = decl.children[i];
        if (ch != null && ch.kind == Nk.N_BLOCK) { return ch; }
    }
    return null;
}

fn Node* fn_param_child(Node* decl, int want)
{
    int pi = 0;
    if (decl == null) { return null; }
    for (usz i = 0; i < decl.child_count; i++)
    {
        Node* ch = decl.children[i];
        if (ch == null || ch.kind != Nk.N_DECL_PARAM) { continue; }
        if (pi == want) { return ch; }
        pi = pi + 1;
    }
    return null;
}

fn void emit_clauses(Ctx* c, Node* fn_decl, int idx, Dest d)
{
    if (c.err != null) { return; }
    usz count = fn_decl.child_count;
    while (idx < (int)count && fn_decl.children[idx] != null &&
           (fn_decl.children[idx].kind == Nk.N_DECL_TYPEPARAM ||
            fn_decl.children[idx].kind == Nk.N_DOC))
    {
        idx = idx + 1;
    }
    if (idx >= (int)count) { emit_line(c, "trap;"); c.terminated = true; return; }
    Node* clause = fn_decl.children[idx];
    if (clause.kind != Nk.N_CLAUSE || clause.child_count < 1)
    {
        fail(c, clause, (char*)"unsupported clause shape");
        return;
    }
    if (clause.child_count == 1)
    {
        // Patternless body (`fn K : u64 = expr`): no parameter test — the
        // expression is the whole clause.
        region_push(c);
        emit_end(c, clause.children[0], d);
        region_pop(c);
        return;
    }
    Node* pat = clause.children[0];
    Node* guard = null;
    Node* body = clause.children[clause.child_count - 1];
    if (clause.child_count >= 3 && clause.children[1].kind == Nk.N_GUARD)
    {
        guard = clause.children[1];
        body = clause.children[2];
    }

    region_push(c);
    if (c.err != null) { region_pop(c); return; }

    Val test;
    bool has_test = false;
    if (c.arity == 0)
    {
        // `| _ ->` over a parameterless signature is the catch-all: it
        // always matches, exactly like the empty tuple pattern, so it
        // needs no test (bind_clause binds nothing for a wildcard).
        bool catchall = pat.kind == Nk.N_PAT_WILDCARD;
        if (!catchall && (pat.kind != Nk.N_PAT_TUPLE || pat.child_count != 0))
        {
            fail(c, pat, (char*)"clause pattern does not match the parameter list");
            region_pop(c);
            return;
        }
    }
    else if (c.arity == 1)
    {
        if (pat.kind == Nk.N_PAT_TUPLE)
        {
            fail(c, pat, (char*)"unexpected tuple pattern for a single parameter");
            region_pop(c);
            return;
        }
        if (c.sc_on[0])
        {
            // scalarized by-value parameter: a plain binder, nothing to test
            has_test = false;
        }
        else
        {
        Val* pv = lookup_var(c, c.slot_src[0]);
        if (pv == null) { fail(c, clause, (char*)"parameter not bound"); region_pop(c); return; }
        Val pvv = *pv;
        has_test = pat_test(c, pat, pvv, &test);
        if (c.err != null) { region_pop(c); return; }
        }
    }
    else if (pat.kind == Nk.N_PAT_WILDCARD)
    {
        // `| _ ->` over a spread parameter list: the catch-all always
        // matches, so it emits its body with no per-slot test (and
        // binds nothing — bind_clause leaves a wildcard alone).
        has_test = false;
    }
    else
    {
        if (pat.kind != Nk.N_PAT_TUPLE || (int)pat.child_count != c.arity)
        {
            fail(c, pat, (char*)"clause pattern does not match the parameter list");
            region_pop(c);
            return;
        }
        bool have = false;
        Val acc;
        for (int i = 0; i < c.arity; i++)
        {
            if (c.sc_on[i]) { continue; }   // scalarized: a plain binder, no test
            Val* pv = lookup_var(c, c.slot_src[i]);
            if (pv == null) { fail(c, clause, (char*)"parameter not bound"); region_pop(c); return; }
            Val pvv = *pv;
            Val t;
            bool had = pat_test(c, pat.children[i], pvv, &t);
            if (c.err != null) { region_pop(c); return; }
            if (had)
            {
                if (!have) { acc = t; have = true; }
                else
                {
                    char[160] as;
                    char[160] bs;
                    val_str(&acc, &as[0], 160);
                    val_str(&t, &bs[0], 160);
                    char* mn = fresh(c, null);
                    if (c.err != null) { region_pop(c); return; }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, mn);
                    emit_s(c, " = mul(");
                    emit_s(c, &as[0]);
                    emit_s(c, ", ");
                    emit_s(c, &bs[0]);
                    emit_s(c, ");\n");
                    acc = val_name(mn, ty_i1());
                }
            }
        }
        has_test = have;
        test = acc;
    }

    // Bind the clause's pattern binders BEFORE the guard: a guard reads the
    // pattern's payload binders (`| Num(v) if v > ...`), which only exist
    // once the pattern is bound. Binding early is safe — the payload
    // projection reads the enum slot's bits (discarded when the tag test
    // fails), later clauses re-bind their own names, and the clause's
    // region reverts everything.
    bind_clause(c, pat);
    if (c.err != null) { region_pop(c); return; }

    Val gval;
    bool has_guard = false;
    if (guard != null)
    {
        has_guard = true;
        gval = lower_val(c, guard.children[0], null, null);
        if (c.err != null) { region_pop(c); return; }
        if (gval.ty.set && !same(&gval.ty.air[0], "i1")) { gval = emit_ne0(c, gval, null); }
        else if (!gval.ty.set) { gval.ty = ty_i1(); }
        if (c.err != null) { region_pop(c); return; }
    }

    if (has_test && has_guard)
    {
        char[160] as;
        char[160] bs;
        val_str(&test, &as[0], 160);
        val_str(&gval, &bs[0], 160);
        char* mn = fresh(c, null);
        if (c.err != null) { region_pop(c); return; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, mn);
        emit_s(c, " = mul(");
        emit_s(c, &as[0]);
        emit_s(c, ", ");
        emit_s(c, &bs[0]);
        emit_s(c, ");\n");
        test = val_name(mn, ty_i1());
        has_guard = false;
    }

    if (!has_test && !has_guard)
    {
        emit_end(c, body, d);
        region_pop(c);
        return;
    }

    Val condv = has_test ? test : gval;
    char[160] cs;
    val_str(&condv, &cs[0], 160);
    emit_indent(c);
    emit_s(c, "if ");
    emit_s(c, &cs[0]);
    emit_s(c, " {\n");
    c.depth++;
    {
    int rn_c = c.region_n;
    region_push(c);
    emit_end(c, body, d);
    if (c.region_n > rn_c) { region_pop(c); }
    }
    c.depth--;
    emit_indent(c);
    emit_s(c, "} else {\n");
    c.depth++;
    emit_clauses(c, fn_decl, idx + 1, d);
    c.depth--;
    emit_indent(c);
    emit_s(c, "}\n");
    region_pop(c);
}

// ── By-value scalar parameters (non-pub aggregates) ───────────────────────
// A non-`pub` function's aggregate parameter whose fields are all scalar travels
// as one AIR parameter per field instead of a slot pointer. The callee names
// its fields directly; a call passes a struct literal's field values as they
// are, and otherwise loads each field from the caller's slot.
//
// Eligibility is decided on the whole program, so every use is known:
//   - the function is not `pub` (the published ABI keeps `ptr`), a single
//     clause, non-generic, not extern,
//     not effectful, not variadic, not tail self-recursive;
//   - the parameter is named by a plain binder and its layout has 1..4
//     scalar fields;
//   - every use of the binder is a field READ (`p.x`, not an assignment
//     target, `&p.x`, or a method receiver);
//   - the function is only ever called directly, never named as a value.
// Anything else keeps the pointer convention.

struct ScScan
{
    FnEnt* fe;
    Node*[MAX_PARAMS] bind;
    bool[MAX_PARAMS] ok;
    bool fn_ok;
}

fn bool sc_has_typeparams(Node* decl)
{
    for (usz i = 0; i < decl.child_count; i++)
    {
        Node* ch = decl.children[i];
        if (ch != null && ch.kind == Nk.N_DECL_TYPEPARAM) { return true; }
    }
    return false;
}

// Layout check: a record or tuple of 1..4 fields, each a scalar (no nested
// aggregate, no array).
fn bool sc_fields_ok(AggInfo* ai)
{
    if (ai == null || ai.arr || ai.n < 1 || ai.n > SC_MAX_FIELDS) { return false; }
    // Named structs only: slices, strs and tuples are synthetic layouts with
    // no declaration; slices keep the (ptr, extent) convention (RUNTIME_ABI 2a).
    if (ai.decl == null || ai.decl.kind != Nk.N_DECL_STRUCT) { return false; }
    for (int j = 0; j < ai.n; j++)
    {
        if (!ai.f[j].ty.set || ai.f[j].ty.agg != null || ai.f[j].ty.air[0] == 0) { return false; }
    }
    return true;
}

// The binder the body names parameter k by, or null when the clause does not
// bind it by a plain identifier (wildcard, nested pattern, guard, several
// clauses).
fn Node* sc_binder_of(FnEnt* fe, int k)
{
    if (fe.decl == null || fe.arity < 1) { return null; }
    Node* cl = null;
    int ncl = 0;
    for (usz ci = 0; ci < fe.decl.child_count; ci++)
    {
        Node* ch = fe.decl.children[ci];
        if (ch != null && ch.kind == Nk.N_CLAUSE) { ncl++; cl = ch; }
    }
    if (ncl != 1 || cl.child_count != 2) { return null; }
    Node* p = cl.children[0];
    if (p == null) { return null; }
    if (fe.arity == 1 && p.kind != Nk.N_PAT_TUPLE)
    {
        return p.kind == Nk.N_PAT_IDENT ? p : null;
    }
    if (p.kind == Nk.N_PAT_TUPLE && (int)p.child_count == fe.arity)
    {
        Node* b = p.children[k];
        return (b != null && b.kind == Nk.N_PAT_IDENT) ? b : null;
    }
    return null;
}

// A use inside a lambda is lowered in the enclosing function's name space
// and must not see its scalarized binders; such uses keep the slot path.
fn bool sc_in_lambda(Node* n)
{
    for (Node* p = n; p != null; p = p.parent)
    {
        if (p.kind == Nk.N_EXPR_LAMBDA) { return true; }
    }
    return false;
}

// Field view of a struct declaration, read without building a layout: the
// pre-pass runs outside any monomorphization, and a layout built there would
// be cached for the declaration.
fn int sl_decl_field_count(Node* decl)
{
    int cnt = 0;
    for (usz i = 0; i < decl.child_count; i++)
    {
        Node* f = decl.children[i];
        if (f != null && f.kind == Nk.N_DECL_FIELD) { cnt = cnt + 1; }
    }
    return cnt;
}

fn bool sl_decl_has_field(Node* decl, uint name_id)
{
    if (name_id == 0) { return false; }
    for (usz i = 0; i < decl.child_count; i++)
    {
        Node* f = decl.children[i];
        if (f != null && f.kind == Nk.N_DECL_FIELD && f.name_id == name_id) { return true; }
    }
    return false;
}

// Decl-based twin of sc_field_use_ok: `f` reads a named field of `decl`.
fn bool sl_field_use_ok(Node* f, Node* id, Node* decl)
{
    if (f == null || f.kind != Nk.N_EXPR_FIELD || f.child_count < 1 || f.children[0] != id) { return false; }
    if (sc_in_lambda(f)) { return false; }
    if (f.resolved != null && f.resolved.kind != Nk.N_DECL_FIELD) { return false; }
    if (f.p.aux == 1 || !sl_decl_has_field(decl, f.name_id)) { return false; }
    Node* up = f.parent;
    if (up != null)
    {
        if ((up.kind == Nk.N_EXPR_ASSIGN || up.kind == Nk.N_STMT_ASSIGN) &&
            up.child_count > 0 && up.children[0] == f) { return false; }
        if (up.kind == Nk.N_EXPR_REF) { return false; }
        if (up.kind == Nk.N_EXPR_METHOD && up.child_count > 0 && up.children[0] == f) { return false; }
    }
    return true;
}

// `id` is the base of `f`, and `f` reads a field (not written, not borrowed).
fn bool sc_field_use_ok(Node* f, Node* id, AggInfo* ai)
{
    if (f == null || f.kind != Nk.N_EXPR_FIELD || f.child_count < 1 || f.children[0] != id) { return false; }
    if (sc_in_lambda(f)) { return false; }
    if (f.resolved != null && f.resolved.kind != Nk.N_DECL_FIELD) { return false; }
    int fi = -1;
    if (f.p.aux == 1) { fi = (int)f.p.ival; }
    else
    {
        for (int j = 0; j < ai.n; j++)
        {
            if (f.name_id != 0 && ai.f[j].name_id == f.name_id) { fi = j; break; }
        }
    }
    if (fi < 0 || fi >= ai.n) { return false; }
    Node* up = f.parent;
    if (up != null)
    {
        if ((up.kind == Nk.N_EXPR_ASSIGN || up.kind == Nk.N_STMT_ASSIGN) &&
            up.child_count > 0 && up.children[0] == f) { return false; }
        if (up.kind == Nk.N_EXPR_REF) { return false; }
        if (up.kind == Nk.N_EXPR_METHOD && up.child_count > 0 && up.children[0] == f) { return false; }
    }
    return true;
}

fn void sc_check_ref(ScScan* s, Node* n)
{
    Node* par = n.parent;
    for (int k = 0; k < s.fe.arity; k++)
    {
        if (s.bind[k] != null && n.resolved == s.bind[k])
        {
            if (n.kind != Nk.N_EXPR_IDENT || !sc_field_use_ok(par, n, s.fe.param_ty[k].agg)) { s.ok[k] = false; }
        }
    }
    if (s.fe.decl != null && n.resolved == s.fe.decl)
    {
        bool callee = par != null && par.kind == Nk.N_EXPR_CALL && par.child_count > 0 && par.children[0] == n;
        if (!callee) { s.fn_ok = false; }
    }
}

fn void sc_scan(ScScan* s, Node* n, int depth)
{
    if (n == null) { return; }
    if (depth > 20000) { s.fn_ok = false; return; }
    if (n.resolved != null && !pfront_core::is_pattern(n.kind)) { sc_check_ref(s, n); }
    for (usz i = 0; i < n.child_count; i++) { sc_scan(s, n.children[i], depth + 1); }
}

fn void sc_analyse_all(FnEnt* fns, int n, Node* root, Node** imports, usz import_n)
{
    for (int i = 0; i < n; i++)
    {
        FnEnt* fe = &fns[i];
        for (int k = 0; k < MAX_PARAMS; k++) { fe.scal[k] = false; fe.scal_bind[k] = null; }
        if (fe.pub || fe.ext || fe.eff || fe.variadic || fe.arity < 1 || fe.decl == null) { continue; }
        if (sc_has_typeparams(fe.decl) || decl_is_extern(fe.decl)) { continue; }
        if (tail_self_call(fe.decl, fe.decl, true)) { continue; }
        ScScan s;
        s.fe = fe;
        s.fn_ok = true;
        bool has_any = false;
        for (int k = 0; k < MAX_PARAMS; k++) { s.bind[k] = null; s.ok[k] = false; }
        for (int k = 0; k < fe.arity; k++)
        {
            if (!sc_fields_ok(fe.param_ty[k].agg)) { continue; }
            Node* b = sc_binder_of(fe, k);
            if (b == null) { continue; }
            s.bind[k] = b;
            s.ok[k] = true;
            has_any = true;
        }
        if (!has_any) { continue; }
        sc_scan(&s, root, 0);
        for (usz r = 0; r < import_n; r++) { sc_scan(&s, imports[r], 0); }
        if (!s.fn_ok) { continue; }
        for (int k = 0; k < fe.arity; k++)
        {
            if (s.bind[k] != null && s.ok[k])
            {
                fe.scal[k] = true;
                fe.scal_bind[k] = s.bind[k];
            }
        }
    }
}

// Whether any function declared by `d` takes a scalarized parameter.
fn bool decl_has_scal(Ctx* c, Node* d)
{
    for (int i = 0; i < c.fn_n; i++)
    {
        if (c.fns[i].decl == d)
        {
            for (int k = 0; k < c.fns[i].arity; k++) { if (c.fns[i].scal[k]) { return true; } }
            return false;
        }
    }
    return false;
}

// The parameter slot a binder names in the function being emitted, or -1.
fn int sc_slot_of(Ctx* c, Node* b)
{
    if (b == null) { return -1; }
    for (int i = 0; i < c.arity && i < MAX_PARAMS; i++)
    {
        if (c.sc_on[i] && c.sc_bind[i] == b) { return i; }
    }
    return -1;
}

// `p.x` on a scalarized parameter: the field's own value, no slot involved.

// A full struct literal of layout `ai`: a named type, every field initialised
// exactly once, and nothing else (no update base).
fn bool sc_lit_ok(AggInfo* ai, Node* lit)
{
    if (ai == null || lit == null || lit.kind != Nk.N_EXPR_STRUCT_LIT) { return false; }
    if (lit.resolved == null || lit.resolved.kind != Nk.N_DECL_STRUCT) { return false; }
    if (lit.child_count != (usz)ai.n + 1) { return false; }
    bool[SC_MAX_FIELDS] have;
    for (int j = 0; j < SC_MAX_FIELDS; j++) { have[j] = false; }
    for (usz k = 1; k < lit.child_count; k++)
    {
        Node* fi = lit.children[k];
        if (fi == null || fi.kind != Nk.N_EXPR_FIELD_INIT || fi.child_count < 1) { return false; }
        int fidx = -1;
        for (int j = 0; j < ai.n; j++)
        {
            if (fi.name_id != 0 && ai.f[j].name_id == fi.name_id) { fidx = j; break; }
        }
        if (fidx < 0 || have[fidx]) { return false; }
        have[fidx] = true;
    }
    return true;
}

// Lowers a checked literal's initialisers in source order into fv (by field).
fn bool sc_lit_lower(Ctx* c, AggInfo* ai, Node* lit, Val* fv) @noinline
{
    for (usz k = 1; k < lit.child_count; k++)
    {
        Node* fi = lit.children[k];
        int fidx = -1;
        for (int j = 0; j < ai.n; j++)
        {
            if (ai.f[j].name_id == fi.name_id) { fidx = j; break; }
        }
        TyInfo ft = ai.f[fidx].ty;
        Val v = lower_val(c, fi.children[0], null, &ft);
        if (c.err != null) { return false; }
        if (!coerce(c, &v, ft, fi.children[0])) { return false; }
        fv[fidx] = v;
    }
    return true;
}

// Index of the scalar local a binder names (latest lowering wins), or -1.
fn int sl_find(Ctx* c, Node* b)
{
    if (b == null) { return -1; }
    for (int i = c.sl_n - 1; i >= 0; i--)
    {
        if (c.sl_bind[i] == b) { return i; }
    }
    return -1;
}

fn bool sl_marked(Ctx* c, Node* let)
{
    for (int i = 0; i < c.sl_mark_n; i++) { if (c.sl_mark[i] == let) { return true; } }
    return false;
}

// `p.x` for a scalarized binder whose field values are `vals`.
fn Val scal_field_read(Ctx* c, Node* e, AggInfo* ai, Val* vals, char* preferred, TyInfo* exp) @noinline
{
    int fi = -1;
    if (e.p.aux == 1) { fi = (int)e.p.ival; }
    else
    {
        for (int j = 0; j < ai.n; j++)
        {
            if (e.name_id != 0 && ai.f[j].name_id == e.name_id) { fi = j; break; }
        }
    }
    if (fi < 0 || fi >= ai.n || fi >= SC_MAX_FIELDS)
    {
        fail(c, e, (char*)"scalar field not found");
        return val_lit(0, ty_default(), false);
    }
    Val v = vals[fi];
    if (exp != null && exp.set) { v = fit_to(c, v, *exp, preferred, e); }
    return v;
}

// One by-value argument: its fields go into `args` as separate operands,
// counted by *np. A struct literal naming every field passes the field values
// it was built from; any other aggregate is read field by field from its slot.
fn bool scal_call_args(Ctx* c, FnEnt* fe, int i, Node* argn, char* args, int* np) @noinline
{
    AggInfo* ai = fe.param_ty[i].agg;
    if (ai == null || argn == null) { fail(c, argn, (char*)"by-value argument has no layout"); return false; }
    // A scalar local of this layout: its field values are already in hand.
    int ls = argn.kind == Nk.N_EXPR_IDENT ? sl_find(c, argn.resolved) : -1;
    if (ls >= 0 && c.sl_agg[ls].decl == ai.decl && c.sl_agg[ls].n == ai.n)
    {
        for (int j = 0; j < ai.n; j++)
        {
            Val v = c.sl_val[ls * SC_MAX_FIELDS + j];
            if (!coerce(c, &v, ai.f[j].ty, argn)) { return false; }
            char[160] piece;
            val_str(&v, &piece[0], 160);
            if (*np > 0) { append_str(args, 4096, ", "); }
            append_str(args, 4096, &piece[0]);
            *np = *np + 1;
        }
        return true;
    }
    // Shape check first: lowering a literal emits code, so a fallback after
    // partial lowering would duplicate its effects.
    bool lit = sc_lit_ok(ai, argn);
    if (lit)
    {
        Val[SC_MAX_FIELDS] fv;
        if (!sc_lit_lower(c, ai, argn, &fv[0])) { return false; }
        for (int j = 0; j < ai.n; j++)
        {
            char[160] piece;
            val_str(&fv[j], &piece[0], 160);
            if (*np > 0) { append_str(args, 4096, ", "); }
            append_str(args, 4096, &piece[0]);
            *np = *np + 1;
        }
        return true;
    }
    TyInfo want = fe.param_ty[i];
    Val a = lower_val(c, argn, null, want.set ? &want : null);
    if (c.err != null) { return false; }
    if (!coerce(c, &a, want, argn)) { return false; }
    char[160] bs;
    val_str(&a, &bs[0], 160);
    for (int j = 0; j < ai.n; j++)
    {
        char[32] ob;
        snprintf(&ob[0], 32, "%ld", (long)ai.f[j].off);
        char* on = fresh(c, null);
        if (c.err != null) { return false; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, on);
        emit_s(c, " = addr(");
        emit_s(c, &bs[0]);
        emit_s(c, ", ");
        emit_s(c, &ob[0]);
        emit_s(c, ":i64);\n");
        char* vn = fresh(c, null);
        if (c.err != null) { return false; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, vn);
        emit_s(c, " = load(%");
        emit_s(c, on);
        emit_s(c, ") : ");
        emit_s(c, &ai.f[j].ty.air[0]);
        emit_s(c, ";\n");
        Val fvv = val_name(vn, ai.f[j].ty);
        char[160] piece;
        val_str(&fvv, &piece[0], 160);
        if (*np > 0) { append_str(args, 4096, ", "); }
        append_str(args, 4096, &piece[0]);
        *np = *np + 1;
    }
    return true;
}

// `let p = S { ... }` as scalar locals: the field values are kept, no slot.
fn bool sl_try_let(Ctx* c, Node* e, Node* pat, Node* init) @noinline
{
    if (!sl_marked(c, e)) { return false; }
    if (init == null || init.kind != Nk.N_EXPR_STRUCT_LIT || init.resolved == null) { return false; }
    if (c.sl_n >= 64) { return false; }
    AggInfo* ai = agg_build_decl(c, init.resolved);
    if (!sc_fields_ok(ai) || !sc_lit_ok(ai, init)) { return false; }
    Val[SC_MAX_FIELDS] fv;
    if (!sc_lit_lower(c, ai, init, &fv[0])) { return false; }
    int slot = c.sl_n;
    c.sl_n = c.sl_n + 1;
    c.sl_bind[slot] = pat;
    c.sl_agg[slot] = ai;
    for (int j = 0; j < ai.n; j++) { c.sl_val[slot * SC_MAX_FIELDS + j] = fv[j]; }
    return true;
}

// The function a call-shaped node names, when it is a direct call.
fn FnEnt* sl_callee_ent(Ctx* c, Node* call)
{
    if (call == null || call.kind != Nk.N_EXPR_CALL || call.child_count < 1) { return null; }
    Node* d = call.children[0] != null ? call.children[0].resolved : null;
    if (d == null) { return null; }
    for (int i = 0; i < c.fn_n; i++)
    {
        if (c.fns[i].decl == d) { return &c.fns[i]; }
    }
    return null;
}

// Pre-pass over the whole program. A let is a scalar-local candidate when it
// is an immutable plain binder of a full struct literal, and each use of the
// binder is either a field read or a by-value argument to a scalarized
// parameter of the same layout. Lowering can still decline (sl_try_let).
fn void sl_scan_uses(Ctx* c, Node* decl, Node* pat, int nf, Node* n, bool* ok, int depth)
{
    if (n == null || !*ok) { return; }
    if (depth > 20000) { *ok = false; return; }
    if (n.resolved == pat && !pfront_core::is_pattern(n.kind))
    {
        Node* par = n.parent;
        bool use_ok = false;
        if (n.kind == Nk.N_EXPR_IDENT && par != null && !sc_in_lambda(n))
        {
            if (par.kind == Nk.N_EXPR_FIELD && sl_field_use_ok(par, n, decl)) { use_ok = true; }
            else if (par.kind == Nk.N_EXPR_CALL && par.child_count > 1)
            {
                FnEnt* fe = sl_callee_ent(c, par);
                if (fe != null)
                {
                    for (usz ai_i = 1; ai_i < par.child_count; ai_i++)
                    {
                        if (par.children[ai_i] != n) { continue; }
                        int pi = (int)ai_i - 1;
                        if (pi < fe.arity && fe.scal[pi] && fe.param_ty[pi].agg != null &&
                            fe.param_ty[pi].agg.decl == decl && fe.param_ty[pi].agg.n == nf)
                        {
                            use_ok = true;
                        }
                    }
                }
            }
        }
        if (!use_ok) { *ok = false; return; }
    }
    for (usz i = 0; i < n.child_count; i++) { sl_scan_uses(c, decl, pat, nf, n.children[i], ok, depth + 1); }
}

fn void sl_collect_lets(Ctx* c, Node* n, Node* root, int depth)
{
    if (n == null || depth > 20000) { return; }
    if (n.kind == Nk.N_DECL_LET && n.child_count >= 2 && c.sl_mark_n < 64)
    {
        Node* pat = n.children[0];
        Node* init = n.children[1];
        bool cand = pat != null && pat.kind == Nk.N_PAT_IDENT && init != null &&
                    init.kind == Nk.N_EXPR_STRUCT_LIT && init.resolved != null &&
                    init.resolved.kind == Nk.N_DECL_STRUCT && (n.flags & pfront_core::NF_MUT) == 0 &&
                    (pat.flags & pfront_core::NF_MUT) == 0;
        if (cand)
        {
            // full literal: one initialiser per declared field, each naming a
            // distinct field
            Node* decl = init.resolved;
            int nf = sl_decl_field_count(decl);
            bool shape = nf >= 1 && nf <= SC_MAX_FIELDS && init.child_count == (usz)nf + 1;
            for (usz k = 1; shape && k < init.child_count; k++)
            {
                Node* fi = init.children[k];
                if (fi == null || fi.kind != Nk.N_EXPR_FIELD_INIT || fi.child_count < 1 ||
                    !sl_decl_has_field(decl, fi.name_id)) { shape = false; }
            }
            for (usz a = 1; shape && a < init.child_count; a++)
            {
                for (usz b = a + 1; shape && b < init.child_count; b++)
                {
                    if (init.children[a].name_id == init.children[b].name_id) { shape = false; }
                }
            }
            if (shape)
            {
                bool ok = true;
                sl_scan_uses(c, decl, pat, nf, root, &ok, 0);
                if (ok) { c.sl_mark[c.sl_mark_n] = n; c.sl_mark_n = c.sl_mark_n + 1; }
            }
        }
    }
    for (usz i = 0; i < n.child_count; i++) { sl_collect_lets(c, n.children[i], root, depth + 1); }
}

fn void sl_analyse_all(Ctx* c, Node* root, Node** imports, usz import_n)
{
    c.sl_mark_n = 0;
    sl_collect_lets(c, root, root, 0);
    for (usz r = 0; r < import_n; r++) { sl_collect_lets(c, imports[r], imports[r], 0); }
}

fn void emit_fn(Ctx* c, FnEnt* fe)
{
    if (fe.ext) { return; } // import: `extern def` line already queued in c.extb
    c.fn_decl = fe.decl;
    c.res = fe.res;
    c.arity = fe.arity;
    c.tp_n = fe.tp_n;
    for (int i = 0; i < fe.tp_n; i++)
    {
        copy_str(&c.tp_name[i][0], 16, &fe.tp_name[i][0]);
        c.tp_ty[i] = fe.tp_ty[i];
    }
    c.used_n = 0;
    c.var_n = 0;
    c.scope = 0;
    c.join_n = 0;
    c.loop_n = 0;
    c.region_n = 0;
    c.tmp_n = 0;
    c.cond_n = 0;
    c.lhs_n = 0;
    c.rhs_n = 0;
    c.label_n = 0;
    c.v_n = 0;
    c.terminated = false;
    c.tc_active = false;

    // Determine the source name of each parameter slot.
    bool[MAX_PARAMS] synth;
    for (int i = 0; i < fe.arity; i++)
    {
        synth[i] = false;
        c.slot_src[i] = null;
        for (usz ci = 0; ci < fe.decl.child_count; ci++)
        {
            Node* cl = fe.decl.children[ci];
            if (cl.kind != Nk.N_CLAUSE || cl.child_count < 1) { continue; }
            Node* p = cl.children[0];
            Node* slotpat = null;
            if (fe.arity == 1 && p.kind != Nk.N_PAT_TUPLE) { slotpat = p; }
            else if (p.kind == Nk.N_PAT_TUPLE && (int)p.child_count == fe.arity) { slotpat = p.children[i]; }
            if (slotpat != null && slotpat.kind == Nk.N_PAT_IDENT)
            {
                c.slot_src[i] = c.names.text(slotpat.name_id);
                break;
            }
        }
        if (c.slot_src[i] == null)
        {
            // parameter-list form: the source name lives on the N_DECL_PARAM.
            Node* pc = fn_param_child(fe.decl, i);
            if (pc != null && pc.name_id != 0)
            {
                char* pn0 = c.names.text(pc.name_id);
                if (pn0 != null && pn0[0] != 0) { c.slot_src[i] = pn0; }
            }
        }
        if (c.slot_src[i] == null)
        {
            char[32] sn;
            snprintf(&sn[0], 32, "air4_p%d", i);
            char* pn = fresh(c, &sn[0]);
            if (c.err != null) { return; }
            c.slot_src[i] = pn;
            synth[i] = true;
        }
    }

    char*[MAX_PARAMS] pnames;
    for (int i = 0; i < MAX_PARAMS; i++) { c.sc_on[i] = false; c.sc_bind[i] = null; c.sc_agg[i] = null; }
    c.sl_n = 0;
    for (int i = 0; i < fe.arity; i++)
    {
        if (fe.scal[i])
        {
            // one parameter per field: the names are the body's field values
            AggInfo* sai = fe.param_ty[i].agg;
            pnames[i] = null;
            c.sc_on[i] = true;
            c.sc_bind[i] = fe.scal_bind[i];
            c.sc_agg[i] = sai;
            for (int j = 0; j < sai.n && j < SC_MAX_FIELDS; j++)
            {
                char* fnm = fresh(c, c.slot_src[i]);
                if (c.err != null) { return; }
                c.sc_val[i * SC_MAX_FIELDS + j] = val_name(fnm, sai.f[j].ty);
            }
            continue;
        }
        if (synth[i]) { pnames[i] = c.slot_src[i]; }
        else
        {
            pnames[i] = fresh(c, c.slot_src[i]);
            if (c.err != null) { return; }
        }
    }

    char* hpn = null;
    if (fe.eff)
    {
        hpn = fresh(c, (char*)"ehp");
        if (c.err != null) { return; }
    }

    for (int i = 0; i < fe.arity; i++)
    {
        if (fe.scal[i]) { continue; }   // bound by field, see scal_field_read
        reg_var(c, c.slot_src[i], val_name(pnames[i], fe.param_ty[i]));
    }
    if (fe.eff) { reg_var(c, "$hp", val_name(hpn, ty_ptr(c, ty_unset()))); }
    if (c.err != null) { return; }

    emit_s(c, "  ");
    if (fe.pub) { emit_s(c, "pub "); }
    emit_s(c, "def @");
    emit_s(c, fe.name);
    emit_s(c, "(");
    if (fe.eff)
    {
        emit_s(c, "%");
        emit_s(c, hpn);
        emit_s(c, ": ptr");
    }
    int hdr_n = fe.eff ? 1 : 0;
    for (int i = 0; i < fe.arity; i++)
    {
        if (fe.scal[i])
        {
            int sfn = fe.param_ty[i].agg.n;
            for (int j = 0; j < sfn && j < SC_MAX_FIELDS; j++)
            {
                Val* fv = &c.sc_val[i * SC_MAX_FIELDS + j];
                if (hdr_n > 0) { emit_s(c, ", "); }
                emit_s(c, "%");
                emit_s(c, &fv.name[0]);
                emit_s(c, ": ");
                emit_s(c, &fv.ty.air[0]);
                hdr_n++;
            }
            continue;
        }
        if (hdr_n > 0) { emit_s(c, ", "); }
        hdr_n++;
        emit_s(c, "%");
        emit_s(c, pnames[i]);
        emit_s(c, ": ");
        emit_s(c, &fe.param_ty[i].air[0]);
    }
    if (fe.variadic)
    {
        if (fe.arity > 0 || fe.eff) { emit_s(c, ", "); }
        emit_s(c, "...");
    }
    emit_s(c, ") -> ");
    emit_s(c, &fe.res.air[0]);
    emit_s(c, " as ^done {\n");
    c.depth = 1;

    // C5 — tail self-recursion: wrap the body in a join over the
    // parameters so a direct self tail-call lowers to `jump` back to the
    // head (a loop) instead of `call` (re-entrant stack growth). An
    // effect-taking fn threads an implicit env parameter and a variadic
    // cannot re-enter through a fixed join — both keep the call; so does
    // a body with no tail self-call (the wrap would be dead).
    bool tc = !fe.eff && !fe.variadic && tail_self_call(fe.decl, fe.decl, true);
    char*[MAX_PARAMS] tc_pn;
    if (tc)
    {
        char* lbl = fresh_prefixed(c, (char*)"air4_tc_", &c.label_n);
        if (c.err != null) { return; }
        copy_str(&c.tc_join[0], 96, lbl);
        c.tc_decl = fe.decl;
        c.tc_n = (int)fe.arity;
        emit_indent(c);
        emit_s(c, "join ^");
        emit_s(c, lbl);
        emit_s(c, "(");
        for (int i = 0; i < (int)fe.arity; i++)
        {
            if (i > 0) { emit_s(c, ", "); }
            tc_pn[i] = fresh(c, c.slot_src[i]);
            if (c.err != null) { return; }
            c.tc_ty[i] = edge_ty(c, fe.param_ty[i]);
            emit_s(c, "%");
            emit_s(c, tc_pn[i]);
            emit_s(c, ": ");
            emit_s(c, &c.tc_ty[i].air[0]);
        }
        emit_s(c, ") {\n");
        c.depth = 2;
        region_push(c);
        for (int i = 0; i < (int)fe.arity; i++)
        {
            reg_var(c, c.slot_src[i], val_name(tc_pn[i], c.tc_ty[i]));
            if (c.err != null) { region_pop(c); return; }
        }
        c.tc_active = true;
    }

    region_push(c);
    {
        Node* fblk = fn_block_body(fe.decl);
        if (fblk != null) { emit_block(c, fblk, dest_done(), true); }
        else { emit_clauses(c, fe.decl, 0, dest_done()); }
    }
    region_pop(c);
    if (c.err != null)
    {
        if (tc) { c.tc_active = false; region_pop(c); }
        return;
    }

    if (tc)
    {
        c.tc_active = false;
        region_pop(c);
        c.depth = 1;
        emit_indent(c);
        emit_s(c, "}\n");
        emit_indent(c);
        emit_s(c, "in {\n");
        c.depth = 2;
        emit_indent(c);
        emit_s(c, "jump ^");
        emit_s(c, &c.tc_join[0]);
        emit_s(c, "(");
        for (int i = 0; i < (int)fe.arity; i++)
        {
            if (i > 0) { emit_s(c, ", "); }
            Val* pv = lookup_var(c, c.slot_src[i]);
            if (pv == null) { fail(c, fe.decl, (char*)"parameter left scope"); return; }
            Val pvc = *pv;
            if (!coerce(c, &pvc, c.tc_ty[i], fe.decl)) { return; }
            char[160] piece;
            val_str(&pvc, &piece[0], 160);
            emit_s(c, &piece[0]);
        }
        emit_s(c, ");\n");
        c.depth = 1;
        emit_indent(c);
        emit_s(c, "}\n");
    }

    c.depth = 0;
    emit_s(c, "  }\n");
}

// Registers one function declaration into fns[count]. Returns the new
// count, or -1 with c.err set. Shared by the entry module's top-level scan
// and by imported callees discovered lazily through resolved identifiers.
fn bool type_is_forall(Node* t)
{
    if (t == null) { return false; }
    if (t.kind == Nk.N_TY_FORALL) { return true; }
    for (usz i = 0; i < t.child_count; i++)
    {
        if (type_is_forall(t.children[i])) { return true; }
    }
    return false;
}

fn bool decl_is_generic(Node* ch)
{
    if (ch == null) { return false; }
    for (usz i = 0; i < ch.child_count; i++)
    {
        if (ch.children[i] != null && ch.children[i].kind == Nk.N_DECL_TYPEPARAM) { return true; }
    }
    // `fn id : ∀ A . A -> A` keeps the quantifier inside the signature.
    if (type_is_forall(ch.type_ann)) { return true; }
    return false;
}

// Does this type mention one of the declaration's generic parameters?
fn bool type_mentions_typaram(Node* t, Node* decl)
{
    if (t == null || decl == null) { return false; }
    if (t.kind == Nk.N_TY_NAME)
    {
        for (usz i = 0; i < decl.child_count; i++)
        {
            Node* tp = decl.children[i];
            if (tp != null && tp.kind == Nk.N_DECL_TYPEPARAM && tp.name_id == t.name_id)
            {
                return true;
            }
        }
    }
    for (usz i = 0; i < t.child_count; i++)
    {
        if (type_mentions_typaram(t.children[i], decl)) { return true; }
    }
    return false;
}

// Bind a parameter's typarams by matching its type SHAPE against the
// argument's type annotation (tuple / fn / applied-generic structures);
// plain typaram leaves bind to the aligned sub-type. Flat `bname` is
// MAX_TPS x 16 bytes; returns false when the shapes do not align.
// The declared result type node of a function declaration, or null.
fn Node* fn_result_node(Node* decl)
{
    Node* ts = decl.type_ann;
    if (ts == null || ts.kind != Nk.N_TY_FN || ts.child_count < 2) { return null; }
    Node* r = ts.children[1];
    if (r == null || r.kind != Nk.N_TY_CONSTRAINT || r.child_count != 1) { return null; }
    return r.children[0];
}

// The declared result of the function `decl`, for type inference: the registered
// entry when there is one, else the result written in its signature. This never
// registers the function, so a self-recursive body cannot re-enter registration.
fn TyInfo declared_res_of(Ctx* c, Node* decl)
{
    for (int i = 0; i < c.fn_n; i++)
    {
        if (c.fns[i].decl == decl) { return c.fns[i].res; }
    }
    Node* rn = fn_result_node(decl);
    if (rn == null && decl.type_ann != null && decl.type_ann.kind != Nk.N_TY_FN) { rn = decl.type_ann; }
    if (rn != null)
    {
        TyInfo t = ty_unset();
        if (ty_from_node(rn, c, &t) == 0) { return t; }
    }
    return ty_unset();
}

// The type node an argument expression carries. It is read from the
// expression's own annotation, else from the declaration it names (an
// annotated binding, or the initializer of an unannotated `let`), else from
// the declared result of the call that produced it. So an argument bound as
// `let w = cap_mint(..)` gives its type to a generic parameter the same way
// an annotated one does: the generic is inferred from a declaration, not
// from the spelling of the call site.
// The declared type of field `name` in the struct a type node names, looking
// through pointers. A field reached through an index (`win[0].rcap`) carries
// no resolved declaration, so its type comes from the base's annotation.
fn Node* field_type_node_of(Node* ty, uint name, int depth)
{
    if (ty == null || depth > 8) { return null; }
    if (ty.kind == Nk.N_TY_PTR)
    {
        return ty.child_count >= 1 ? field_type_node_of(ty.children[0], name, depth + 1) : null;
    }
    if (ty.kind == Nk.N_TY_CONSTRAINT && ty.child_count == 1)
    {
        return field_type_node_of(ty.children[0], name, depth + 1);
    }
    Node* sd = ty.kind == Nk.N_DECL_STRUCT ? ty : ty.resolved;
    if (sd == null || sd.kind != Nk.N_DECL_STRUCT) { return null; }
    for (usz i = 0; i < sd.child_count; i++)
    {
        Node* f = sd.children[i];
        if (f != null && f.kind == Nk.N_DECL_FIELD && f.name_id == name) { return f.type_ann; }
    }
    return null;
}

// The element type a pointer, array, or slice type node names (`s[i]`).
fn Node* elem_type_node_of(Node* ty)
{
    if (ty == null || ty.child_count < 1) { return null; }
    if (ty.kind == Nk.N_TY_PTR || ty.kind == Nk.N_TY_ARRAY || ty.kind == Nk.N_TY_SLICE)
    {
        return ty.children[0];
    }
    return null;
}

fn Node* arg_type_node(Node* e, int depth)
{
    if (e == null || depth > 8) { return null; }
    if (e.type_ann != null) { return e.type_ann; }
    if (e.kind == Nk.N_EXPR_IDENT && e.resolved != null)
    {
        Node* d = e.resolved;
        if (d.type_ann != null) { return d.type_ann; }
        // A module static or let-global carries its annotation on the
        // pattern child (`static mut X : T = ...`), as global_accessors reads it.
        if ((d.kind == Nk.N_DECL_STATIC || d.kind == Nk.N_DECL_LET || d.kind == Nk.N_DECL_CONST) &&
            d.child_count >= 1 && d.children[0] != null && d.children[0].type_ann != null)
        {
            return d.children[0].type_ann;
        }
        // A `let` binds through its pattern: the name resolves to the
        // pattern binder, whose parent is the `let` carrying the initializer.
        // A parameter binds through its pattern too; its annotation sits on
        // the parameter declaration (`fn f : (*T) -> ...`).
        if (d.parent != null && d.parent.kind == Nk.N_DECL_PARAM && d.parent.type_ann != null)
        {
            return d.parent.type_ann;
        }
        Node* lt = d;
        if (d.kind != Nk.N_DECL_LET && d.parent != null && d.parent.kind == Nk.N_DECL_LET) { lt = d.parent; }
        if (lt.kind == Nk.N_DECL_LET && lt.child_count >= 2) { return arg_type_node(lt.children[1], depth + 1); }
        return null;
    }
    if (e.kind == Nk.N_EXPR_FIELD && e.resolved != null && e.resolved.kind == Nk.N_DECL_FIELD)
    {
        return e.resolved.type_ann;
    }
    if (e.kind == Nk.N_EXPR_FIELD && e.resolved == null && e.child_count >= 1)
    {
        Node* bt = arg_type_node(e.children[0], depth + 1);
        Node* ft = field_type_node_of(bt, e.name_id, 0);
        if (ft != null) { return ft; }
    }
    if (e.kind == Nk.N_EXPR_INDEX && e.child_count >= 1)
    {
        return elem_type_node_of(arg_type_node(e.children[0], depth + 1));
    }
    if (e.kind == Nk.N_EXPR_CALL && e.child_count >= 1 && e.children[0] != null &&
        e.children[0].resolved != null && e.children[0].resolved.kind == Nk.N_DECL_FN)
    {
        return fn_result_node(e.children[0].resolved);
    }
    return null;
}

// Bind every type parameter `pt` names, erased, unless it is already bound.
fn bool bind_erased_names(Ctx* c, Node* pt, Node* decl, char* bname, TyInfo* bty, int* nb)
{
    if (pt == null) { return true; }
    if (pt.kind == Nk.N_TY_NAME && pt.resolved != null && pt.resolved.kind == Nk.N_DECL_TYPEPARAM)
    {
        char* tnm = c.names.text(pt.name_id);
        if (tnm == null) { return false; }
        for (int k = 0; k < *nb; k++)
        {
            if (same(bname + k * 16, tnm)) { return true; }
        }
        if (*nb >= MAX_TPS) { return false; }
        copy_str(bname + (*nb) * 16, 16, tnm);
        bty[*nb] = ty_unset();
        *nb = *nb + 1;
        return true;
    }
    for (usz i = 0; i < pt.child_count; i++)
    {
        if (!bind_erased_names(c, pt.children[i], decl, bname, bty, nb)) { return false; }
    }
    return true;
}

fn bool bind_typaram_shape(Ctx* c, Node* pt, Node* at, Node* decl, char* bname, TyInfo* bty, int* nb)
{
    if (pt == null) { return true; }
    if (at == null) { return false; }
    // `A ! [..r]` wraps the result in a constraint node: match through it.
    if (pt.kind == Nk.N_TY_CONSTRAINT)
    {
        Node* pu = pt.child_count >= 1 ? pt.children[0] : null;
        Node* au = at;
        if (au.kind == Nk.N_TY_CONSTRAINT && au.child_count >= 1) { au = au.children[0]; }
        return bind_typaram_shape(c, pu, au, decl, bname, bty, nb);
    }
    if (pt.kind == Nk.N_TY_NAME && pt.resolved != null &&
        pt.resolved.kind == Nk.N_DECL_TYPEPARAM)
    {
        // An argument with no AIR value form (a capability row such as
        // `Mem ∩ Read`) binds ERASED: the parameter is known to the type level
        // only. A layout that never reads it (`Cap<R>`'s fields) is unaffected;
        // a value of the parameter's type reports the gap at the use.
        TyInfo v = ty_unset();
        if (ty_from_node(at, c, &v) != 0 || !v.set) { v = ty_unset(); }
        char* tnm = c.names.text(pt.name_id);
        for (int k = 0; k < *nb; k++)
        {
            if (same(bname + k * 16, tnm))
            {
                return same(&bty[k].air[0], &v.air[0]);
            }
        }
        if (*nb >= MAX_TPS) { return false; }
        copy_str(bname + (*nb) * 16, 16, tnm);
        bty[*nb] = v;
        *nb = *nb + 1;
        return true;
    }
    // A set-algebra row over a parameter (`R ∩ Write`, `¬R`) cannot be solved
    // for R from one argument. R names no layout, so the parameters it mentions
    // bind erased; a value of their type still reports the gap at its use.
    if (pt.kind == Nk.N_TY_INTERSECT || pt.kind == Nk.N_TY_UNION || pt.kind == Nk.N_TY_NEGATION)
    {
        if (!type_mentions_typaram(pt, decl)) { return true; }
        return bind_erased_names(c, pt, decl, bname, bty, nb);
    }
    // `*Cap<R>` against `*Cap<Read>`: the pointee is matched structurally.
    if (pt.kind == Nk.N_TY_PTR)
    {
        if (at.kind != Nk.N_TY_PTR || pt.child_count < 1 || at.child_count < 1) { return false; }
        return bind_typaram_shape(c, pt.children[0], at.children[0], decl, bname, bty, nb);
    }
    if (pt.kind == Nk.N_TY_TUPLE)
    {
        if (at.kind != Nk.N_TY_TUPLE || at.child_count != pt.child_count) { return false; }
        for (usz i = 0; i < pt.child_count; i++)
        {
            if (type_mentions_typaram(pt.children[i], decl) &&
                !bind_typaram_shape(c, pt.children[i], at.children[i], decl, bname, bty, nb))
            {
                return false;
            }
        }
        return true;
    }
    if (pt.kind == Nk.N_TY_FN)
    {
        if (at.kind != Nk.N_TY_FN) { return false; }
        for (usz i = 0; i < pt.child_count && i < 2; i++)
        {
            Node* pc = pt.children[i];
            Node* ac = i < at.child_count ? at.children[i] : null;
            if (type_mentions_typaram(pc, decl) &&
                !bind_typaram_shape(c, pc, ac, decl, bname, bty, nb))
            {
                return false;
            }
        }
        return true;
    }
    if (pt.kind == Nk.N_TY_GENERIC)
    {
        if (at.kind != Nk.N_TY_GENERIC || at.child_count != pt.child_count) { return false; }
        Node* pb = pt.children[0];
        Node* ab = at.children[0];
        if (pb == null || ab == null || pb.resolved == null || pb.resolved != ab.resolved) { return false; }
        for (usz i = 1; i < pt.child_count; i++)
        {
            if (type_mentions_typaram(pt.children[i], decl) &&
                !bind_typaram_shape(c, pt.children[i], at.children[i], decl, bname, bty, nb))
            {
                return false;
            }
        }
        return true;
    }
    return false;
}

// Build (or reuse) the monomorphized FnEnt for `decl` at the call's
// argument types. Returns null with c.err set on failure.
fn FnEnt* instantiate_generic(Ctx* c, Node* call, Node* decl, int arg0, TyInfo* exp)
{
    if (decl.type_ann == null || decl.type_ann.kind != Nk.N_TY_FN ||
        decl.type_ann.child_count < 2)
    {
        fail(c, decl, (char*)"function needs an explicit (params) -> result signature");
        return null;
    }
    Node* input = decl.type_ann.children[0];
    Node* constr = decl.type_ann.children[1];

    Node*[MAX_PARAMS] ptn;
    int arity;
    if (input.kind == Nk.N_TY_UNIT)
    {
        arity = 0;
    }
    else if (input.kind == Nk.N_TY_TUPLE)
    {
        Node* fp = first_clause_pat(decl);
        if (fp != null && fp.kind == Nk.N_PAT_TUPLE)
        {
            arity = (int)fp.child_count;
            if (arity > MAX_PARAMS) { fail(c, decl, (char*)"too many parameters"); return null; }
            if (arity != (int)input.child_count)
            {
                fail(c, fp, (char*)"clause pattern does not match the parameter list");
                return null;
            }
            for (int k = 0; k < arity; k++) { ptn[k] = input.children[k]; }
        }
        else
        {
            arity = 1;
            ptn[0] = input;
        }
    }
    else
    {
        arity = 1;
        ptn[0] = input;
    }
    for (int k = 0; k < arity; k++)
    {
        while (ptn[k] != null && ptn[k].kind == Nk.N_TY_CONSTRAINT && ptn[k].child_count == 1)
        {
            ptn[k] = ptn[k].children[0];
        }
    }
    while (constr != null && constr.kind == Nk.N_TY_CONSTRAINT && constr.child_count == 1)
    {
        constr = constr.children[0];
    }

    int nargs = (int)call.child_count - arg0;
    if (nargs < 0) { nargs = 0; }

    // Bind each generic parameter from the corresponding argument type.
    char[16][MAX_TPS] bname;
    TyInfo[MAX_TPS] bty;
    int nb = 0;
    for (int i = 0; i < arity; i++)
    {
        Node* pt = ptn[i];
        if (pt == null || pt.kind != Nk.N_TY_NAME ||
            pt.resolved == null || pt.resolved.kind != Nk.N_DECL_TYPEPARAM)
        {
            if (type_mentions_typaram(pt, decl))
            {
                if (i >= nargs)
                {
                    fail(c, call, (char*)"cannot infer generic parameter from the call");
                    return null;
                }
                Node* argnd = call.children[i + arg0];
                Node* ppt = pt;
                // `&e` against `*T`: the pointee `T` is matched against `e`.
                if (ppt != null && ppt.kind == Nk.N_TY_PTR && ppt.child_count >= 1 &&
                    argnd != null && argnd.kind == Nk.N_EXPR_REF && argnd.child_count >= 1)
                {
                    ppt = ppt.children[0];
                    argnd = argnd.children[0];
                }
                Node* argty = arg_type_node(argnd, 0);
                // A bare fn-value ident (`twice(inc_log, 10)`) carries its
                // type on the declaration, not on the reference.
                if (argty == null && argnd != null && argnd.kind == Nk.N_EXPR_IDENT &&
                    argnd.resolved != null &&
                    (argnd.resolved.kind == Nk.N_DECL_FN ||
                     argnd.resolved.kind == Nk.N_DECL_TYPE))
                {
                    argty = argnd.resolved.type_ann;
                }
                if (argty == null ||
                    !bind_typaram_shape(c, ppt, argty, decl, &bname[0][0], &bty[0], &nb))
                {
                    fail(c, call, (char*)"cannot infer generic parameter from the call");
                    return null;
                }
                continue;
            }
            continue;
        }
        char* tnm = c.names.text(pt.name_id);
        if (tnm == null) { fail(c, decl, (char*)"unnamed generic parameter"); return null; }
        TyInfo at;
        if (i < nargs) { at = infer_ty(c, call.children[i + arg0]); }
        else { at = ty_unset(); }
        int bi = -1;
        for (int k = 0; k < nb; k++)
        {
            if (same(&bname[k][0], tnm)) { bi = k; break; }
        }
        if (!at.set)
        {
            // An untyped literal in a slot the shape already bound takes the
            // slot's type (the struct's application decides the width), then
            // the result annotation, then the i64 default.
            if (bi >= 0) { at = bty[bi]; }
            else if (i == 0 && exp != null && exp.set) { at = *exp; }
            else { at = ty_default(); }
        }
        if (bi >= 0)
        {
            if (!same(&bty[bi].air[0], &at.air[0]))
            {
                fail(c, call, (char*)"generic parameter bound at two different types");
                return null;
            }
        }
        else
        {
            if (nb >= MAX_TPS) { fail(c, decl, (char*)"too many generic parameters"); return null; }
            copy_str(&bname[nb][0], 16, tnm);
            bty[nb] = at;
            nb++;
        }
    }

    // Resolve the parameter and result types through those bindings.
    // The tp table may already hold an enclosing instantiation's entries:
    // append, and restore the count afterwards.
    int tp_mark = c.tp_n;
    for (int k = 0; k < nb; k++)
    {
        if (c.tp_n >= MAX_TPS) { break; }
        copy_str(&c.tp_name[c.tp_n][0], 16, &bname[k][0]);
        c.tp_ty[c.tp_n] = bty[k];
        c.tp_n = c.tp_n + 1;
    }
    TyInfo[MAX_PARAMS] pty;
    for (int i = 0; i < arity; i++)
    {
        Node* pt = ptn[i];
        bool is_tp = pt != null && pt.kind == Nk.N_TY_NAME &&
                     pt.resolved != null && pt.resolved.kind == Nk.N_DECL_TYPEPARAM;
        if (is_tp)
        {
            char* tnm = c.names.text(pt.name_id);
            int bi = -1;
            for (int k = 0; k < nb; k++)
            {
                if (tnm != null && same(&bname[k][0], tnm)) { bi = k; break; }
            }
            if (bi < 0) { fail(c, call, (char*)"cannot infer generic parameter from the call"); return null; }
            pty[i] = bty[bi];
        }
        else
        {
            if (ty_from_node(pt, c, &pty[i]) != 0)
            {
                char[160] td;
                char[240] tm;
                ty_desc(pt, c.names, &td[0], 160);
                snprintf(&tm[0], 240, "parameter type is not representable in AIR 4: %s", &td[0]);
                fail(c, decl, &tm[0]);
                return null;
            }
        }
    }

    TyInfo res;
    bool constr_tp = constr != null && constr.kind == Nk.N_TY_NAME &&
                     constr.resolved != null && constr.resolved.kind == Nk.N_DECL_TYPEPARAM;
    if (constr_tp)
    {
        char* tnm = c.names.text(constr.name_id);
        int bi = -1;
        for (int k = 0; k < nb; k++)
        {
            if (tnm != null && same(&bname[k][0], tnm)) { bi = k; break; }
        }
        if (bi < 0) { fail(c, call, (char*)"cannot infer generic parameter from the call"); return null; }
        res = bty[bi];
    }
    else
    {
        // A result that names a bound parameter (`Cap<R ∩ ¬Write>`) resolves
        // through the bindings just pushed on the type-parameter table: the
        // table is restored only after the result is built.
        if (ty_from_node(constr, c, &res) != 0)
        {
            char[160] td;
            char[240] tm;
            ty_desc(constr, c.names, &td[0], 160);
            snprintf(&tm[0], 240, "result type is not representable in AIR 4: %s", &td[0]);
            fail(c, decl, &tm[0]);
            return null;
        }
    }

    c.tp_n = tp_mark;

    // Mangled name: base + bound type names, in declaration order.
    char* base = c.names.text(decl.name_id);
    if (base == null || !global_name(base)) { fail(c, decl, (char*)"unsupported function name"); return null; }
    char[128] mn;
    copy_str(&mn[0], 128, base);
    for (usz i = 0; i < decl.child_count; i++)
    {
        Node* tp = decl.children[i];
        if (tp == null || tp.kind != Nk.N_DECL_TYPEPARAM) { continue; }
        char* tnm = c.names.text(tp.name_id);
        int bi = -1;
        for (int k = 0; k < nb; k++)
        {
            if (tnm != null && same(&bname[k][0], tnm)) { bi = k; break; }
        }
        if (bi < 0) { fail(c, call, (char*)"cannot infer generic parameter from the call"); return null; }
        char[48] seg;
        snprintf(&seg[0], 48, "_%s", &bty[bi].air[0]);
        cat_str(&mn[0], 128, &seg[0]);
    }

    for (int i = 0; i < c.fn_n; i++)
    {
        if (same(c.fns[i].name, &mn[0]))
        {
            if (c.fns[i].decl == decl) { return &c.fns[i]; }
            fail(c, decl, (char*)"duplicate function name");
            return null;
        }
    }
    if (c.fn_n >= (int)MAX_FNS) { fail(c, decl, (char*)"too many functions"); return null; }
    if (decl.child_count == 0) { fail(c, decl, (char*)"function has no clauses"); return null; }
    for (usz ci = 0; ci < decl.child_count; ci++)
    {
        Node* cl = decl.children[ci];
        if (cl.kind == Nk.N_DECL_TYPEPARAM || cl.kind == Nk.N_DOC) { continue; }
        if (cl.kind != Nk.N_CLAUSE || cl.child_count < 2 || cl.child_count > 3 ||
            (cl.child_count == 3 && cl.children[1].kind != Nk.N_GUARD))
        {
            fail(c, cl, (char*)"unsupported clause shape");
            return null;
        }
    }

    if (c.fn_pool_n >= MAX_FNS) { fail(c, decl, (char*)"too many functions"); return null; }
    char* nm = &c.fn_pool[c.fn_pool_n * FN_POOL_STRIDE];
    c.fn_pool_n = c.fn_pool_n + 1;
    copy_str(nm, FN_POOL_STRIDE, &mn[0]);

    FnEnt* fe = &c.fns[c.fn_n];
    fe.decl = decl;
    fe.name = nm;
    fe.pub = (decl.flags & pfront_core::NF_PUB) != 0;
    for (int k = 0; k < MAX_PARAMS; k++) { fe.scal[k] = false; fe.scal_bind[k] = null; }
    fe.eff = decl_eff(decl);
    fe.res = res;
    fe.arity = arity;
    fe.variadic = false;
    for (int k = 0; k < arity; k++)
    {
        fe.param_ty[k] = pty[k];
        fe.param_src[k] = null;
    }
    fe.tp_n = 0;
    for (usz i = 0; i < decl.child_count && fe.tp_n < MAX_TPS; i++)
    {
        Node* tp = decl.children[i];
        if (tp == null || tp.kind != Nk.N_DECL_TYPEPARAM) { continue; }
        char* tnm = c.names.text(tp.name_id);
        int bi = -1;
        for (int k = 0; k < nb; k++)
        {
            if (tnm != null && same(&bname[k][0], tnm)) { bi = k; break; }
        }
        if (bi < 0) { fail(c, call, (char*)"cannot infer generic parameter from the call"); return null; }
        copy_str(&fe.tp_name[fe.tp_n][0], 16, tnm);
        fe.tp_ty[fe.tp_n] = bty[bi];
        fe.tp_n = fe.tp_n + 1;
    }
    c.fn_n = c.fn_n + 1;
    return fe;
}

// The effect-op declaration a `perform E.op(...)` names.
fn Node* perform_op_node(Ctx* c, Node* e)
{
    if (e == null || e.kind != Nk.N_EXPR_PERFORM || e.child_count < 1) { return null; }
    Node* path = e.children[0];
    if (path == null) { return null; }
    char[64] eff;
    char[64] opn;
    eff[0] = 0;
    opn[0] = 0;
    if (path.kind == Nk.N_EXPR_PATH || path.name_id != 0)
    {
        // module-path: two path-seg children.
        if (path.child_count >= 2 &&
            path.children[0] != null && path.children[1] != null)
        {
            char* a = c.names.text(path.children[0].name_id);
            char* b = c.names.text(path.children[1].name_id);
            if (a != null) { copy_str(&eff[0], 64, a); }
            if (b != null) { copy_str(&opn[0], 64, b); }
        }
    }
    if (eff[0] == 0 || opn[0] == 0) { return null; }
    return find_effect_op(c, &eff[0], &opn[0]);
}

// A declaration whose type carries an effect row (`fn f : T -> R ! [E]`).
fn bool decl_eff(Node* ch)
{
    if (ch == null || ch.type_ann == null || ch.type_ann.kind != Nk.N_TY_FN) { return false; }
    usz cc = ch.type_ann.child_count;
    return cc >= 1 && ch.type_ann.children[cc - 1] != null &&
           ch.type_ann.children[cc - 1].kind == Nk.N_TY_EFFECT_ROW;
}

// `E.op` from a perform/handler path: the effect declaration then the op.
fn Node* find_effect_op(Ctx* c, char* effnm, char* opnm)
{
    if (c == null || c.root == null || effnm == null || opnm == null) { return null; }
    // An effect declared in another module of the program lives under that
    // module's node, so the search covers the program's modules as well.
    for (usz i = 0; i < c.root.child_count; i++)
    {
        Node* top = c.root.children[i];
        if (top == null) { continue; }
        if (top.kind == Nk.N_MODULE)
        {
            for (usz m = 0; m < top.child_count; m++)
            {
                Node* hit = effect_op_in(c, top.children[m], effnm, opnm);
                if (hit != null) { return hit; }
            }
            continue;
        }
        Node* hit = effect_op_in(c, top, effnm, opnm);
        if (hit != null) { return hit; }
    }
    // Effects declared in an imported module live under that module's own
    // N_MODULE root, which the entry tree does not contain.
    for (usz i = 0; i < c.import_n; i++)
    {
        Node* mod = c.imports[i];
        if (mod == null) { continue; }
        for (usz m = 0; m < mod.child_count; m++)
        {
            Node* hit = effect_op_in(c, mod.children[m], effnm, opnm);
            if (hit != null) { return hit; }
        }
    }
    return null;
}

// The operation `opnm` of the effect `effnm` declared as `ch`, or null.
fn Node* effect_op_in(Ctx* c, Node* ch, char* effnm, char* opnm)
{
    if (ch == null || ch.kind != Nk.N_DECL_EFFECT) { return null; }
    char* en = c.names.text(ch.name_id);
    if (en == null || !same(en, effnm)) { return null; }
    for (usz j = 0; j < ch.child_count; j++)
    {
        Node* op = ch.children[j];
        if (op == null || op.kind != Nk.N_DECL_EFFECT_OP) { continue; }
        char* on = c.names.text(op.name_id);
        if (on != null && same(on, opnm)) { return op; }
    }
    return null;
}

// An effect-op declaration is a two-node arrow: [domain, result].
fn bool eff_op_sig(Ctx* c, Node* op, TyInfo* ps, int* np, TyInfo* ret)
{
    if (op == null || op.kind != Nk.N_DECL_EFFECT_OP || op.child_count < 2) { return false; }
    Node* dom = op.children[0];
    *np = 0;
    if (dom != null && dom.kind == Nk.N_TY_UNIT) { }
    else if (dom != null && dom.kind == Nk.N_TY_TUPLE)
    {
        for (usz i = 0; i < dom.child_count; i++)
        {
            if (*np >= MAX_PARAMS) { return false; }
            if (ty_from_node(dom.children[i], c, &ps[*np]) != 0) { return false; }
            *np = *np + 1;
        }
    }
    else
    {
        if (ty_from_node(dom, c, &ps[0]) != 0) { return false; }
        *np = 1;
    }
    return ty_from_node(op.children[1], c, ret) == 0;
}

// One integer id per (effect, operation) for the whole file — perform and
// handle sites agree on it through the key.
fn int op_id_of(Ctx* c, char* effnm, char* opnm)
{
    char[128] key;
    snprintf(&key[0], 128, "%s.%s", effnm, opnm);
    for (int i = 0; i < c.op_n; i++)
    {
        if (same(&c.op_keys[i][0], &key[0])) { return i; }
    }
    if (c.op_n >= 64) { return -1; }
    copy_str(&c.op_keys[c.op_n][0], 64, &key[0]);
    c.op_n = c.op_n + 1;
    return c.op_n - 1;
}

// Rung 27 — an indirect or effectful call may run code whose performs
// walk the thread-local chain: no active tagged frame can be elided.
fn void hose_mark_tagged(Ctx* c)
{
    for (int i = 0; i < c.hose_n; i++)
    {
        if (c.hose_tag_n[i] > 0) { c.hose_seen[i] = true; }
    }
}

// Can this declaration's evaluation perform (transitively)? AST scan with
// a memo: a `perform` anywhere in the body, an indirect or method call
// (unknown target), or a direct callee that can. In-progress reads as
// true — that only ever refuses an elision. (Defined after its recursive
// partner; C3 resolves same-module calls across definitions.)
fn bool scan_may_perform(Ctx* c, Node* n)
{
    if (n == null) { return false; }
    if (n.kind == Nk.N_EXPR_PERFORM) { return true; }
    if (n.kind == Nk.N_EXPR_METHOD) { return true; } // lowers to slot calli
    if (n.kind == Nk.N_EXPR_CALL && n.child_count >= 1)
    {
        Node* tgt = n.children[0];
        if (tgt != null && tgt.resolved != null && tgt.resolved.kind == Nk.N_DECL_FN)
        {
            if (decl_may_perform(c, tgt.resolved)) { return true; }
        }
        else if (tgt == null || tgt.resolved == null ||
                 (tgt.kind != Nk.N_EXPR_IDENT && tgt.kind != Nk.N_EXPR_PATH))
        {
            return true; // indirect: assume the target can perform
        }
    }
    for (usz i = 0; i < n.child_count; i++)
    {
        if (scan_may_perform(c, n.children[i])) { return true; }
    }
    return false;
}

fn bool decl_may_perform(Ctx* c, Node* decl)
{
    if (decl == null) { return false; }
    for (int i = 0; i < c.mp_n; i++)
    {
        if (c.mp_decl[i] == decl) { return c.mp_val[i]; }
    }
    if (c.mp_n >= 128) { return true; } // memo full: conservative
    int slot = c.mp_n;
    c.mp_n = c.mp_n + 1;
    c.mp_decl[slot] = decl;
    c.mp_val[slot] = true; // in-progress: conservative
    bool found = scan_may_perform(c, decl);
    c.mp_val[slot] = found;
    return found;
}

// The current handler-stack pointer: the `$hp` binding when one exists,
// otherwise a fresh depth-0 root frame (every perform against it traps).
fn char* hp_var(Ctx* c, Node* at)
{
    // Every effectful call and closure creation funnels here, and a
    // callee's perform walks the thread-local chain.
    hose_mark_tagged(c);
    Val* v = lookup_var(c, "$hp");
    if (v != null && v.ty.set) { return &v.name[0]; }
    Val root = emit_stack_slot(c, 24, null);
    if (c.err != null) { return null; }
    char[160] rs;
    val_str(&root, &rs[0], 160);
    char* d8 = fresh(c, null);
    if (c.err != null) { return null; }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, d8);
    emit_s(c, " = addr(");
    emit_s(c, &rs[0]);
    emit_s(c, ", 8:i64);\n");
    char* u8 = fresh(c, null);
    if (c.err != null) { return null; }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, u8);
    emit_s(c, " = store(%");
    emit_s(c, d8);
    emit_s(c, ", 0:i64);\n");
    char* d16 = fresh(c, null);
    if (c.err != null) { return null; }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, d16);
    emit_s(c, " = addr(");
    emit_s(c, &rs[0]);
    emit_s(c, ", 16:i64);\n");
    char* u16 = fresh(c, null);
    if (c.err != null) { return null; }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, u16);
    emit_s(c, " = store(%");
    emit_s(c, d16);
    emit_s(c, ", 0:i64);\n");
    reg_var(c, "$hp", root);
    Val* pv = lookup_var(c, "$hp");
    if (pv == null)
    {
        fail(c, at, (char*)"handler-stack root is not bound");
        return null;
    }
    return &pv.name[0];
}

fn int register_fn(Ctx* c, Node* ch, FnEnt* fns, int count)
{
    c.fn_reuse = -1;
    // A `rewrite` block parses as a synthetic N_DECL_FN whose children are
    // rules, not code — the TRS pass applies them before lowering, so the
    // legacy path skips the decl entirely (air_lower.decl_fn: "the skip is
    // the honest output"). Mirror it here; AIR 4 has no rule declarations.
    if ((ch.flags & pfront_core::NF_SYNTHETIC) != 0 && ch.type_ann == null)
    {
        return count;
    }
    // Generic declarations are monomorphized per call site (see
    // instantiate_generic); the schema itself has no AIR 4 signature.
    if (decl_is_generic(ch)) { return count; }
    // Same declaration reached twice (an imported callee that is also
    // referenced from several sites) is already registered.
    for (int i = 0; i < count; i++)
    {
        if (fns[i].decl == ch) { return count; }
    }
        if (count >= (int)MAX_FNS) { fail(c, ch, (char*)"too many functions"); return -1; }
        char* src_nm = c.names.text(ch.name_id);
        // Anonymous declarations (`pgen ...`) carry no signature and are
        // dropped by the legacy lowering too — skip them entirely.
        if (src_nm == null || src_nm[0] == 0) { return count; }
        char[176] nbuf;
        // Unicode or otherwise invalid names are ASCII-escaped.
        if (!san_name(&nbuf[0], 176, src_nm))
        {
            fail(c, ch, (char*)"unsupported function name");
            return -1;
        }
        // An extern import is named by its C symbol (`#extern("sym")`): AIR
        // has no strings, so the symbol IS the global. A second declaration
        // of the same symbol is the same import — reuse the entry.
        if (decl_is_extern(ch))
        {
            usz esl0 = 0;
            char* esp0 = pfront_core::ext_sym_of(ch, &esl0);
            if (esp0 != null && esl0 > 0 && esl0 < 176)
            {
                char[176] sb0;
                for (usz i = 0; i < esl0; i++) { sb0[i] = esp0[i]; }
                sb0[esl0] = 0;
                if (san_name(&sb0[0], 176, &sb0[0])) { copy_str(&nbuf[0], 176, &sb0[0]); }
            }
            // The shape of an extern's signature, needed BEFORE the dedup:
            // one C symbol can back several source shapes (glibc's variadic
            // `syscall` behind syscall0..syscall6), and each shape needs its
            // own AIR def — runtime/pride_abi.c provides syscall_1..7 under
            // exactly those names.
            int ext_arity = -1;
            {
                Node* sigx = ch.type_ann;
                if (sigx != null && sigx.kind == Nk.N_TY_FN && sigx.child_count >= 1)
                {
                    Node* inx = sigx.children[0];
                    ext_arity = 0;
                    if (inx != null && inx.kind == Nk.N_TY_TUPLE) { ext_arity = (int)inx.child_count; }
                    else if (inx != null && inx.kind != Nk.N_TY_UNIT) { ext_arity = 1; }
                }
            }
            bool sym_clash = false;
            for (int i = 0; i < count; i++)
            {
                if (fns[i].ext && same(fns[i].name, &nbuf[0]))
                {
                    if (ext_arity >= 0 && fns[i].arity == ext_arity)
                    {
                        // Identical import: reuse the entry (the caller
                        // picks it up through c.fn_reuse — its decl-loop
                        // matches THIS declaration, not the one that
                        // created the entry).
                        c.fn_reuse = i;
                        return count;
                    }
                    // Same symbol, different shape — not the same import.
                    sym_clash = true;
                    break;
                }
            }
            if (sym_clash && ext_arity >= 0)
            {
                char[176] alt;
                snprintf(&alt[0], 176, "%s_%d", &nbuf[0], ext_arity);
                copy_str(&nbuf[0], 176, &alt[0]);
            }
        }
        // Redefinitions are legal in Pfront; give each a unique AIR name.
        for (int i = 0; i < count; i++)
        {
            if (same(fns[i].name, &nbuf[0]))
            {
                char[192] alt;
                snprintf(&alt[0], 192, "%s_%d", &nbuf[0], i + 1);
                copy_str(&nbuf[0], 176, &alt[0]);
                i = -1;
            }
        }
        // Persist in fn_pool — nbuf is a stack local.
        if (c.fn_pool_n >= MAX_FNS) { fail(c, ch, (char*)"too many functions"); return -1; }
        char* nm = &c.fn_pool[c.fn_pool_n * FN_POOL_STRIDE];
        c.fn_pool_n = c.fn_pool_n + 1;
        copy_str(nm, FN_POOL_STRIDE, &nbuf[0]);
        // Two signature shapes: the clause form declares the whole ty-fn
        // (`fn f : (T) -> R | pat -> body`); the parameter-list form keeps
        // N_DECL_PARAM children plus an N_BLOCK body and type_ann holds only
        // the result (`fn f(a: T) -> R { ... }`). Both are legal Pfront and
        // both lower through legacy — serve both here.
        bool param_list = false;
        if (ch.type_ann == null)
        {
            fail(c, ch, (char*)"function needs an explicit (params) -> result signature");
            return -1;
        }
        if (ch.type_ann.kind != Nk.N_TY_FN)
        {
            for (usz pi = 0; pi < ch.child_count; pi++)
            {
                if (ch.children[pi] != null && ch.children[pi].kind == Nk.N_DECL_PARAM)
                {
                    param_list = true;
                    break;
                }
            }
            // `fn f() -> R { ... }` has no parameter children at all; an
            // extern (`extern fn f() -> R`) has no body either — both are
            // parameter lists (arity zero when there are no params).
            if (!param_list && (fn_block_body(ch) != null || decl_is_extern(ch)))
            { param_list = true; }
            if (!param_list)
            {
                fail(c, ch, (char*)"function needs an explicit (params) -> result signature");
                return -1;
            }
        }
        else if (ch.type_ann.child_count != 1 && ch.type_ann.child_count != 2 &&
                 !(ch.type_ann.child_count == 3 && ch.type_ann.children[2].kind == Nk.N_TY_EFFECT_ROW))
        {
            fail(c, ch, (char*)"function needs an explicit (params) -> result signature");
            return -1;
        }
        TyInfo res;
        int arity;
        bool variadic = false;
        TyInfo[MAX_PARAMS] ptys;
        if (param_list)
        {
            if (ty_from_node(ch.type_ann, c, &res) != 0)
            {
                char[160] td;
                char[240] tm;
                ty_desc(ch.type_ann, c.names, &td[0], 160);
                snprintf(&tm[0], 240, "result type is not representable in AIR 4: %s", &td[0]);
                fail(c, ch, &tm[0]);
                return -1;
            }
            if (fn_block_body(ch) == null && !decl_is_extern(ch))
            { fail(c, ch, (char*)"function has no clauses"); return -1; }
            arity = 0;
            for (usz pi = 0; pi < ch.child_count; pi++)
            {
                Node* pc = ch.children[pi];
                if (pc == null || pc.kind != Nk.N_DECL_PARAM) { continue; }
                if ((pc.flags & pfront_core::NF_VARIADIC) != 0)
                {
                    // `...` is not a parameter: arity counts the fixed
                    // prefix, and the def/extern line prints it after.
                    variadic = true;
                    continue;
                }
                if (arity >= MAX_PARAMS) { fail(c, ch, (char*)"too many parameters"); return -1; }
                Node* pty = pc.type_ann;
                if (pty == null && pc.child_count >= 1 &&
                    pc.children[0] != null && pc.children[0].kind == Nk.N_PAT_IDENT)
                {
                    pty = pc.children[0].type_ann;
                }
                if (pty == null)
                {
                    // Pride's annotations are advisory; an untyped parameter
                    // takes the same i64 default the value paths use.
                    ptys[arity] = ty_default();
                }
                else if (ty_from_node(pty, c, &ptys[arity]) != 0)
                {
                    char[160] td;
                    char[240] tm;
                    ty_desc(pty, c.names, &td[0], 160);
                    char* dnm = c.names.text(ch.name_id);
                    snprintf(&tm[0], 240, "parameter type is not representable in AIR 4: %s (in %s)", &td[0], dnm != null ? dnm : "?");
                    fail(c, ch, &tm[0]);
                    return -1;
                }
                arity = arity + 1;
            }
        }
        else
        {
        Node* constr;
        if (ch.type_ann.child_count == 1)
        {
            // `fn K : u64 = expr` — result-only signature: zero parameters,
            // no input node; the single patternless clause is the body.
            constr = ch.type_ann.children[0];
            arity = 0;
            if (ty_from_node(constr, c, &res) != 0)
            {
                char[160] td;
                char[240] tm;
                ty_desc(constr, c.names, &td[0], 160);
                snprintf(&tm[0], 240, "result type is not representable in AIR 4: %s", &td[0]);
                fail(c, ch, &tm[0]);
                return -1;
            }
        }
        else
        {
        Node* input = ch.type_ann.children[0];
        constr = ch.type_ann.children[1];
        if (ty_from_node(constr, c, &res) != 0)
        {
            char[160] td;
            char[240] tm;
            ty_desc(constr, c.names, &td[0], 160);
            snprintf(&tm[0], 240, "result type is not representable in AIR 4: %s", &td[0]);
            fail(c, ch, &tm[0]);
            return -1;
        }
        if (input.kind == Nk.N_TY_UNIT)
        {
            arity = 0;
        }
        else if (input.kind == Nk.N_TY_INFER)
        {
            // `fn f : ... -> R` — a bare trailing ellipsis domain.
            arity = 0;
            variadic = true;
        }
        else if (input.kind == Nk.N_TY_NAME)
        {
            arity = 1;
            if (ty_from_node(input, c, &ptys[0]) != 0)
            {
                char[160] td;
                char[240] tm;
                ty_desc(input, c.names, &td[0], 160);
                snprintf(&tm[0], 240, "parameter type is not representable in AIR 4: %s", &td[0]);
                fail(c, ch, &tm[0]);
                return -1;
            }
        }
        else if (input.kind != Nk.N_TY_TUPLE)
        {
            arity = 1;
            if (ty_from_node(input, c, &ptys[0]) != 0)
            {
                char[160] td;
                char[240] tm;
                ty_desc(input, c.names, &td[0], 160);
                snprintf(&tm[0], 240, "parameter type is not representable in AIR 4: %s", &td[0]);
                fail(c, ch, &tm[0]);
                return -1;
            }
        }
        else if (input.kind == Nk.N_TY_TUPLE)
        {
            Node* fp = first_clause_pat(ch);
            if (fp == null && decl_is_extern(ch))
            {
                // A bodyless extern has no clause pattern to spread, but its
                // call sites still pass the parameters individually:
                // `fn fiber_spawn : (ptr, ptr) -> ptr #extern(...)` is a
                // two-parameter import. Expanding the signature tuple keeps
                // nargs == arity at every call site; treating it as one
                // tuple parameter made every multi-argument extern call a
                // wrong-arity trap (the call vanished behind a trap join).
                bool ext_var = input.child_count > 0 &&
                    input.children[input.child_count - 1] != null &&
                    input.children[input.child_count - 1].kind == Nk.N_TY_INFER;
                arity = (int)input.child_count - (ext_var ? 1 : 0);
                if (ext_var) { variadic = true; }
                if (arity > MAX_PARAMS) { fail(c, ch, (char*)"too many parameters"); return -1; }
                for (int k = 0; k < arity; k++)
                {
                    if (ty_from_node(input.children[k], c, &ptys[k]) != 0)
                    {
                        char[160] td;
                        char[240] tm;
                        ty_desc(input.children[k], c.names, &td[0], 160);
                        snprintf(&tm[0], 240, "parameter type is not representable in AIR 4: %s", &td[0]);
                        fail(c, ch, &tm[0]);
                        return -1;
                    }
                }
            }
            else if (fp != null && fp.kind == Nk.N_PAT_TUPLE)
            {
                // Tuple pattern over a tuple-typed signature = spread params:
                // `fn add : (i32, i32) -> i32 | (a, b) -> ...`.
                arity = (int)fp.child_count;
                if (arity > MAX_PARAMS) { fail(c, ch, (char*)"too many parameters"); return -1; }
                if (arity != (int)input.child_count)
                {
                    fail(c, fp, (char*)"clause pattern does not match the parameter list");
                    return -1;
                }
                for (int k = 0; k < arity; k++)
                {
                    if (ty_from_node(input.children[k], c, &ptys[k]) != 0)
                    {
                        char[160] td;
                        char[240] tm;
                        ty_desc(input.children[k], c.names, &td[0], 160);
                        snprintf(&tm[0], 240, "parameter type is not representable in AIR 4: %s", &td[0]);
                        fail(c, ch, &tm[0]);
                        return -1;
                    }
                }
            }
            else
            {
                // A single binder over the whole tuple is one parameter; tuples
                // are not representable, so this refuses with the tuple type.
                arity = 1;
                if (ty_from_node(input, c, &ptys[0]) != 0)
                {
                    char[160] td;
                    char[240] tm;
                    ty_desc(input, c.names, &td[0], 160);
                    snprintf(&tm[0], 240, "parameter type is not representable in AIR 4: %s", &td[0]);
                    fail(c, ch, &tm[0]);
                    return -1;
                }
            }
        }
        else
        {
            fail(c, ch, (char*)"unsupported parameter type list");
            return -1;
        }
        }
        }
        if (!param_list)
        {
        if (ch.child_count == 0 && !decl_is_extern(ch))
        { fail(c, ch, (char*)"function has no clauses"); return -1; }
        for (usz ci = 0; ci < ch.child_count; ci++)
        {
            Node* cl = ch.children[ci];
            // A `---` doc comment attaches as the decl's first child; it
            // carries no runtime shape.
            if (cl.kind == Nk.N_DOC) { continue; }
            if (cl.kind != Nk.N_CLAUSE || !(cl.child_count == 1 || cl.child_count == 2 ||
                (cl.child_count == 3 && cl.children[1].kind == Nk.N_GUARD)))
            {
                fail(c, cl, (char*)"unsupported clause shape");
                return -1;
            }
        }
        }
        // Pride's annotations are advisory. When every clause body
        // disagrees with the declared result type, the body wins: AIR
        // needs the cut and the signature to agree, and the frontend
        // already warned. This runs at REGISTRATION, before any caller or
        // def is emitted — deciding it during def emission left earlier
        // call sites typed against the old result.
        {
            TyInfo body_ty = ty_unset();
            bool disagree = false;
            for (usz ci = 0; ci < ch.child_count && !disagree; ci++)
            {
                Node* cl = ch.children[ci];
                if (cl.kind != Nk.N_CLAUSE || cl.child_count < 1) { continue; }
                TyInfo t = infer_ty(c, cl.children[cl.child_count - 1]);
                if (!t.set) { continue; }
                if (!body_ty.set) { body_ty = t; }
                else if (!same(&body_ty.air[0], &t.air[0])) { disagree = true; }
            }
            Node* fblk = fn_block_body(ch);
            if (fblk != null && !body_ty.set)
            {
                // parameter-list form: the block is the whole body.
                TyInfo t = infer_ty(c, fblk);
                if (t.set) { body_ty = t; }
            }
            // A folded float expression can arrive as an integer literal
            // (`~1.5` folds to `int -1i64`); an integer body never
            // overrides a declared float result — the literal adapts to
            // the float context.
            bool int_body_float_res = res.set && res.air[0] == 'f' &&
                                      body_ty.air[0] == 'i';
            // An aggregate result is laid out by its declaration; a body's
            // scalar guess (an unlowered literal or call) never replaces it.
            bool agg_res = res.set && (res.agg != null || body_ty.agg != null);
            if (body_ty.set && !disagree && res.set && !agg_res &&
                !same(&body_ty.air[0], &res.air[0]) && !int_body_float_res)
            {
                res = body_ty;
            }
        }
        fns[count].decl = ch;
        fns[count].name = nm;
        fns[count].pub = (ch.flags & pfront_core::NF_PUB) != 0;
        fns[count].res = res;
        fns[count].arity = arity;
        fns[count].eff = decl_eff(ch);
        fns[count].ext = decl_is_extern(ch);
        fns[count].ext_line = false;
        fns[count].variadic = variadic;
        for (int k = 0; k < arity; k++)
        {
            fns[count].param_ty[k] = ptys[k];
            fns[count].param_src[k] = null;
        }
        count++;
    return count;
}

fn void collect_tydecls(Ctx* c, Node* n)
{
    if (c == null || n == null) { return; }
    if (n.kind == Nk.N_DECL_STRUCT || n.kind == Nk.N_DECL_UNION ||
        n.kind == Nk.N_DECL_ENUM || n.kind == Nk.N_DECL_TYPE ||
        n.kind == Nk.N_DECL_NEWTYPE)
    {
        if (c.tydecl_n < 512) { c.tydecl_node[c.tydecl_n] = n; c.tydecl_n++; }
    }
    if (n.kind == Nk.N_PROGRAM || n.kind == Nk.N_MODULE || n.kind == Nk.N_BLOCK)
    {
        for (usz i = 0; i < n.child_count; i++) { collect_tydecls(c, n.children[i]); }
        return;
    }
    if (false)
    {
        for (usz i = 0; i < n.child_count; i++) { collect_tydecls(c, n.children[i]); }
    }
}

// True for a declaration with no body to lower: `extern fn f : ...` and a
// bodyless `fn f : ... #[extern("sym")]`.  Such a declaration is not a
// lowering gap in itself -- only a *call* to it is refused.
fn bool decl_is_extern(Node* d)
{
    if (d == null) { return false; }
    if (d.kind == Nk.N_DECL_EXTERN_FN) { return true; }
    if ((d.flags & pfront_core::NF_EXTERN) != 0) { return true; }
    if (fn_block_body(d) != null) { return false; }
    for (usz i = 0; i < d.child_count; i++)
    {
        if (d.children[i] != null && d.children[i].kind == Nk.N_CLAUSE) { return false; }
    }
    return true;
}

// Queue `extern def @name(params) -> result;` for a registered import —
// once. The AIR global is the import's C symbol (register_fn named it so);
// the checker resolves calls against this signature.
fn void register_extern(Ctx* c, FnEnt* fe)
{
    if (c == null || fe == null || c.err != null) { return; }
    if (fe.ext_line) { return; }
    fe.ext_line = true;
    char[96] head;
    snprintf(&head[0], 96, "extern def @%s(", fe.name);
    buf_add(&c.extb, &head[0]);
    int pk = 0;
    if (fe.eff)
    {
        buf_add(&c.extb, "%ehp: ptr");
        pk = 1;
    }
    for (int k = 0; k < fe.arity; k++)
    {
        if (k > 0 || pk > 0) { buf_add(&c.extb, ", "); }
        char[16] pn;
        snprintf(&pn[0], 16, "%%p%d: ", k);
        buf_add(&c.extb, &pn[0]);
        buf_add(&c.extb, &fe.param_ty[k].air[0]);
    }
    if (fe.variadic)
    {
        if (fe.arity > 0 || pk > 0) { buf_add(&c.extb, ", "); }
        buf_add(&c.extb, "...");
    }
    buf_add(&c.extb, ") -> ");
    buf_add(&c.extb, &fe.res.air[0]);
    buf_add(&c.extb, ";\n");
}

fn int scan_program(Ctx* c, Node* root, FnEnt* fns)
{
    int count = 0;
    for (usz i = 0; i < root.child_count; i++)
    {
        Node* ch = root.children[i];
        if (ch.kind == Nk.N_MODULE || ch.kind == Nk.N_USE ||
            ch.kind == Nk.N_USE_ITEM || ch.kind == Nk.N_DOC) { continue; }
        if (ch.kind != Nk.N_DECL_FN && ch.kind != Nk.N_DECL_EXTERN_FN)
        {
            // const / static / type declarations carry no AIR 4 construct of
            // their own: their values are already folded into function
            // bodies by lowering time, so they are skipped.
            continue;
        }
        if (decl_is_extern(ch))
        {
            // `extern fn f : ...` / `fn f : ... #[extern("sym")]` has no
            // body: it is not a lowering target.  A call to it is refused
            // where it is lowered, with its own message.
            continue;
        }
        int nc = register_fn(c, ch, fns, count);
        if (nc < 0) { return -1; }
        count = nc;
    }
    return count;
}

// ── software helpers for the operations AIR's kernel lacks ─────────────────
// AIR 4's core is add/sub/mul/eq/ult/slt/and/or/xor/shl/sar/shr. Division
// and remainder lower to generated helper functions built from that kernel
// (repeated subtraction), emitted once per width on demand.

const int HLP_UDIV = 0;
const int HLP_UMOD = 1;
const int HLP_SDIV = 2;
const int HLP_SMOD = 3;
const int HLP_KINDS = 4;

const int ITM_ITOA = 0;
const int ITM_SCOP = 1;
const int ITM_CCOP = 2;

fn int hlp_widx(TyInfo t)
{
    if (t.width == 8) { return 0; }
    if (t.width == 16) { return 1; }
    if (t.width == 32) { return 2; }
    if (t.width == 64) { return 3; }
    return -1;
}

fn char* hlp_kind_name(int kind)
{
    switch (kind)
    {
        case HLP_UDIV: return (char*)"udiv";
        case HLP_UMOD: return (char*)"umod";
        case HLP_SDIV: return (char*)"sdiv";
        case HLP_SMOD: return (char*)"smod";
        default:       return (char*)"udiv";
    }
}

fn void hlp_name(char* out, usz cap, int kind, int widx)
{
    int width = 8;
    if (widx == 1) { width = 16; }
    else if (widx == 2) { width = 32; }
    else if (widx == 3) { width = 64; }
    snprintf(out, cap, "air4_%s_i%d", hlp_kind_name(kind), width);
}

// Marks helper (kind, type) as needed; returns its function name.
fn char* hlp_use(Ctx* c, int kind, TyInfo t, char* out, usz cap)
{
    int w = hlp_widx(t);
    if (w < 0) { fail(c, c.fn_decl, (char*)"unsupported operand width for helper"); out[0] = 0; return out; }
    c.hlp_mask = c.hlp_mask | (1UL << (kind * 4 + w));
    // Helpers whose generated bodies call other helpers textually.
    if (kind == HLP_SDIV) { c.hlp_mask = c.hlp_mask | (1UL << (HLP_UDIV * 4 + w)); }
    if (kind == HLP_SMOD) { c.hlp_mask = c.hlp_mask | (1UL << (HLP_UMOD * 4 + w)); }
    hlp_name(out, cap, kind, w);
    return out;
}

// Request an interpolation helper for emission; itoa also needs the
// integer helpers its generated body calls (umod/udiv; the sign test
// is a native sar since C3).
fn void itm_use(Ctx* c, int kind)
{
    c.itm_mask = c.itm_mask | (1 << kind);
    if (kind == ITM_ITOA)
    {
        TyInfo i64t = ty_make((char*)"i64", 64, true);
        char[96] tmp;
        hlp_use(c, HLP_UMOD, i64t, &tmp[0], 96);
        hlp_use(c, HLP_UDIV, i64t, &tmp[0], 96);
    }
}

fn void hlps(Ctx* c, char* s)
{
    emit_indent(c);
    emit_s(c, s);
    emit_s(c, "\n");
}

fn void emit_helper_def(Ctx* c, int kind, int widx)
{
    char[96] nm;
    hlp_name(&nm[0], 96, kind, widx);
    char[8] ty;
    ulong half = 128;
    if (widx == 1) { copy_str(&ty[0], 8, "i16"); half = 32768; }
    else if (widx == 2) { copy_str(&ty[0], 8, "i32"); half = 2147483648; }
    else if (widx == 3) { copy_str(&ty[0], 8, "i64"); half = 9223372036854775808; }
    else { copy_str(&ty[0], 8, "i8"); }
    char[40] ty_s;
    char[40] half_s;
    char[40] two_s;
    char[40] one_s;
    char[40] zero_s;
    char[40] neg1_s;
    snprintf(&ty_s[0], 40, "%s", &ty[0]);
    snprintf(&half_s[0], 40, "%llu:%s", half, &ty[0]);
    snprintf(&two_s[0], 40, "2:%s", &ty[0]);
    snprintf(&one_s[0], 40, "1:%s", &ty[0]);
    snprintf(&zero_s[0], 40, "0:%s", &ty[0]);
    snprintf(&neg1_s[0], 40, "1:i1");
    char[64] udivn;
    char[64] umodn;
    char[64] sdivn;
    hlp_name(&udivn[0], 64, HLP_UDIV, widx);
    hlp_name(&umodn[0], 64, HLP_UMOD, widx);
    hlp_name(&sdivn[0], 64, HLP_SDIV, widx);
    char[160] b;
    char[96] l;

    hlps(c, (char*)"");
    snprintf(&b[0], 160, "def @%s(%%a: %s, %%b: %s) -> %s as ^done {", &nm[0], &ty_s[0], &ty_s[0], &ty_s[0]);
    hlps(c, &b[0]);

    if (kind == HLP_UDIV || kind == HLP_UMOD || kind == HLP_SDIV || kind == HLP_SMOD)
    {
        bool is_div = (kind == HLP_UDIV || kind == HLP_SDIV);
        bool is_signed = (kind == HLP_SDIV || kind == HLP_SMOD);
        char[64] inner;
        if (is_signed) { hlp_name(&inner[0], 64, is_div ? HLP_UDIV : HLP_UMOD, widx); }
        else { copy_str(&inner[0], 64, &nm[0]); }

        snprintf(&b[0], 160, "  let %%bz = eq(%%b, %s);", &zero_s[0]);
        hlps(c, &b[0]);
        hlps(c, "  if %bz {");
        hlps(c, "    trap;");
        hlps(c, "  } else {");
        if (!is_signed)
        {
            // Unsigned division, dispatched on the quotient's size.
            //   - a < 8b (quotient < 8): bounded subtraction, at most 8 steps.
            //   - otherwise: doubling. Phase one doubles the divisor while the
            //     double still fits and does not pass the dividend (k doublings,
            //     about log2(a/b) steps); phase two walks back down subtracting
            //     each power that fits. Steps follow the quotient's size, not the
            //     operand width.
            // The dispatch test forms b*8 only when it fits (b's top 3 bits 0).
            int wb = 8;
            if (widx == 1) { wb = 16; }
            else if (widx == 2) { wb = 32; }
            else if (widx == 3) { wb = 64; }
            char* tyn = &ty_s[0];
            char[200] lb;
            // Small-quotient loop (outermost join; the dispatch jumps here).
            snprintf(&lb[0], 200, "    join ^ks(%%sr: %s, %%sq: %s) {", tyn, tyn); hlps(c, &lb[0]);
            hlps(c, "      let %slt = ult(%sr, %b);");
            hlps(c, "      if %slt {");
            snprintf(&lb[0], 200, "        \xe2\x9f\xa8 %s | ^done\xe2\x9f\xa9", is_div ? "%sq" : "%sr"); hlps(c, &lb[0]);
            hlps(c, "      } else {");
            snprintf(&lb[0], 200, "        let %%sr1 = sub(%%sr, %%b);"); hlps(c, &lb[0]);
            snprintf(&lb[0], 200, "        let %%sq1 = add(%%sq, 1:%s);", tyn); hlps(c, &lb[0]);
            hlps(c, "        jump ^ks(%sr1, %sq1);");
            hlps(c, "      }");
            hlps(c, "    } in {");
            // Phase two.
            snprintf(&lb[0], 200, "    join ^kd(%%r: %s, %%q: %s, %%sh: %s, %%i: %s) {", tyn, tyn, tyn, tyn); hlps(c, &lb[0]);
            hlps(c, "      let %lt = ult(%r, %sh);");
            hlps(c, "      let %rs = sub(%r, %sh);");
            hlps(c, "      let %r2 = select(%lt, %r, %rs);");
            snprintf(&lb[0], 200, "      let %%bit = shl(1:%s, %%i);", tyn); hlps(c, &lb[0]);
            hlps(c, "      let %qs = or(%q, %bit);");
            hlps(c, "      let %q2 = select(%lt, %q, %qs);");
            snprintf(&lb[0], 200, "      let %%sh2 = shr(%%sh, 1:%s);", tyn); hlps(c, &lb[0]);
            snprintf(&lb[0], 200, "      let %%last = eq(%%i, 0:%s);", tyn); hlps(c, &lb[0]);
            hlps(c, "      if %last {");
            snprintf(&lb[0], 200, "        \xe2\x9f\xa8 %s | ^done\xe2\x9f\xa9", is_div ? "%q2" : "%r2"); hlps(c, &lb[0]);
            hlps(c, "      } else {");
            snprintf(&lb[0], 200, "        let %%i2 = sub(%%i, 1:%s);", tyn); hlps(c, &lb[0]);
            hlps(c, "        jump ^kd(%r2, %q2, %sh2, %i2);");
            hlps(c, "      }");
            hlps(c, "    } in {");
            // Phase one.
            snprintf(&lb[0], 200, "    join ^ka(%%as: %s, %%ak: %s) {", tyn, tyn); hlps(c, &lb[0]);
            snprintf(&lb[0], 200, "      let %%top = shr(%%as, %d:%s);", wb - 1, tyn); hlps(c, &lb[0]);
            snprintf(&lb[0], 200, "      let %%topz = eq(%%top, 0:%s);", tyn); hlps(c, &lb[0]);
            snprintf(&lb[0], 200, "      let %%d2 = shl(%%as, 1:%s);", tyn); hlps(c, &lb[0]);
            hlps(c, "      let %over = ult(%a, %d2);");
            hlps(c, "      let %nov = sub(1:i1, %over);");
            hlps(c, "      let %go = and(%topz, %nov);");
            hlps(c, "      if %go {");
            snprintf(&lb[0], 200, "        let %%k2 = add(%%ak, 1:%s);", tyn); hlps(c, &lb[0]);
            hlps(c, "        jump ^ka(%d2, %k2);");
            hlps(c, "      } else {");
            snprintf(&lb[0], 200, "        jump ^kd(%%a, 0:%s, %%as, %%ak);", tyn); hlps(c, &lb[0]);
            hlps(c, "      }");
            hlps(c, "    } in {");
            // Dispatch: a < 8b (and 8b formed without overflow) takes the small loop.
            snprintf(&lb[0], 200, "      let %%eb8 = shl(%%b, 3:%s);", tyn); hlps(c, &lb[0]);
            snprintf(&lb[0], 200, "      let %%ebt = shr(%%b, %d:%s);", wb - 3, tyn); hlps(c, &lb[0]);
            snprintf(&lb[0], 200, "      let %%ebz = eq(%%ebt, 0:%s);", tyn); hlps(c, &lb[0]);
            hlps(c, "      let %ebl = ult(%a, %eb8);");
            hlps(c, "      let %esmall = and(%ebz, %ebl);");
            hlps(c, "      if %esmall {");
            snprintf(&lb[0], 200, "        jump ^ks(%%a, 0:%s);", tyn); hlps(c, &lb[0]);
            hlps(c, "      } else {");
            snprintf(&lb[0], 200, "        jump ^ka(%%b, 0:%s);", tyn); hlps(c, &lb[0]);
            hlps(c, "      }");
            hlps(c, "    }");
            hlps(c, "    }");
            hlps(c, "    }");
        }
        else if (is_div)
        {
            snprintf(&b[0], 160, "    let %%as = add(%%a, %s);\n    let %%an = ult(%%as, %s);", &half_s[0], &half_s[0]);
            hlps(c, &b[0]);
            snprintf(&b[0], 160, "    let %%bs = add(%%b, %s);\n    let %%bn = ult(%%bs, %s);", &half_s[0], &half_s[0]);
            hlps(c, &b[0]);
            snprintf(&b[0], 160, "    let %%aa = sub(0:%s, %%a);", &ty_s[0]); hlps(c, &b[0]);
            snprintf(&b[0], 160, "    let %%bb = sub(0:%s, %%b);", &ty_s[0]); hlps(c, &b[0]);
            snprintf(&b[0], 160, "    join ^sa(%%ua: %s) {", &ty_s[0]);
            hlps(c, &b[0]);
            snprintf(&b[0], 160, "      join ^sb(%%ub: %s) {", &ty_s[0]);
            hlps(c, &b[0]);
            hlps(c, "        let %eqn = eq(%an, %bn);");
            hlps(c, "        let %neg = sub(1:i1, %eqn);");
            snprintf(&b[0], 160, "        let %%uq = call @%s(%%ua, %%ub);", &inner[0]);
            hlps(c, &b[0]);
            snprintf(&b[0], 160, "        let %%sq = sub(0:%s, %%uq);", &ty_s[0]); hlps(c, &b[0]);
            hlps(c, "        if %neg {");
            hlps(c, "          \xe2\x9f\xa8 %sq | ^done\xe2\x9f\xa9");
            hlps(c, "        } else {");
            hlps(c, "          \xe2\x9f\xa8 %uq | ^done\xe2\x9f\xa9");
            hlps(c, "        }");
            hlps(c, "      } in {");
            hlps(c, "        if %bn { jump ^sb(%bb); } else { jump ^sb(%b); }");
            hlps(c, "      }");
            hlps(c, "    } in {");
            hlps(c, "      if %an { jump ^sa(%aa); } else { jump ^sa(%a); }");
            hlps(c, "    }");
        }
        else
        {
            snprintf(&b[0], 160, "    let %%as = add(%%a, %s);\n    let %%an = ult(%%as, %s);", &half_s[0], &half_s[0]);
            hlps(c, &b[0]);
            snprintf(&b[0], 160, "    let %%bs = add(%%b, %s);\n    let %%bn = ult(%%bs, %s);", &half_s[0], &half_s[0]);
            hlps(c, &b[0]);
            snprintf(&b[0], 160, "    let %%aa = sub(0:%s, %%a);", &ty_s[0]); hlps(c, &b[0]);
            snprintf(&b[0], 160, "    let %%bb = sub(0:%s, %%b);", &ty_s[0]); hlps(c, &b[0]);
            snprintf(&b[0], 160, "    join ^sa(%%ua: %s) {", &ty_s[0]);
            hlps(c, &b[0]);
            snprintf(&b[0], 160, "      join ^sb(%%ub: %s) {", &ty_s[0]);
            hlps(c, &b[0]);
            snprintf(&b[0], 160, "        let %%ur = call @%s(%%ua, %%ub);", &inner[0]);
            hlps(c, &b[0]);
            snprintf(&b[0], 160, "        let %%sr = sub(0:%s, %%ur);", &ty_s[0]); hlps(c, &b[0]);
            hlps(c, "        if %an {");
            hlps(c, "          \xe2\x9f\xa8 %sr | ^done\xe2\x9f\xa9");
            hlps(c, "        } else {");
            hlps(c, "          \xe2\x9f\xa8 %ur | ^done\xe2\x9f\xa9");
            hlps(c, "        }");
            hlps(c, "      } in {");
            hlps(c, "        if %bn { jump ^sb(%bb); } else { jump ^sb(%b); }");
            hlps(c, "      }");
            hlps(c, "    } in {");
            hlps(c, "      if %an { jump ^sa(%aa); } else { jump ^sa(%a); }");
            hlps(c, "    }");
        }
        hlps(c, "  }");
        hlps(c, "}");
        return;
    }

}

fn void emit_itoa_def(Ctx* c)
{
    hlps(c, (char*)"");
    hlps(c, (char*)"def @air4_itoa(%v: i64, %buf: ptr, %at: i64) -> i64 as ^done {");
    hlps(c, (char*)"  let %sc = stack(24:i64) : ptr;");
    hlps(c, (char*)"  let %s63 = sar(%v, 63:i64);");
    hlps(c, (char*)"  let %neg = eq(%s63, 18446744073709551615:i64);");
    hlps(c, (char*)"  let %mag = sub(0:i64, %v);");
    hlps(c, (char*)"  let %dst = addr(%buf, %at);");
    hlps(c, (char*)"  join ^c(%j: i64, %n: i64, %ln: i64, %sg: i64) {");
    hlps(c, (char*)"    let %de = eq(%j, %n);");
    hlps(c, (char*)"    if %de {");
    hlps(c, (char*)"      \xe2\x9f\xa8 %ln | ^done\xe2\x9f\xa9");
    hlps(c, (char*)"    } else {");
    hlps(c, (char*)"      let %nm1 = sub(%n, 1:i64);");
    hlps(c, (char*)"      let %rv = sub(%nm1, %j);");
    hlps(c, (char*)"      let %dp = add(%sg, %rv);");
    hlps(c, (char*)"      let %sp = addr(%sc, %j);");
    hlps(c, (char*)"      let %by = load(%sp) : i8;");
    hlps(c, (char*)"      let %pp = addr(%dst, %dp);");
    hlps(c, (char*)"      let %u1 = store(%pp, %by);");
    hlps(c, (char*)"      let %j2 = add(%j, 1:i64);");
    hlps(c, (char*)"      jump ^c(%j2, %n, %ln, %sg);");
    hlps(c, (char*)"    }");
    hlps(c, (char*)"  } in {");
    hlps(c, (char*)"    join ^k(%m: i64, %i: i64) {");
    hlps(c, (char*)"      let %z = eq(%m, 0:i64);");
    hlps(c, (char*)"      if %z {");
    hlps(c, (char*)"        let %ez = eq(%i, 0:i64);");
    hlps(c, (char*)"        if %ez {");
    hlps(c, (char*)"          let %zp = addr(%sc, 0:i64);");
    hlps(c, (char*)"          let %u2 = store(%zp, 48:i8);");
    hlps(c, (char*)"          jump ^c(1:i64, 1:i64, 1:i64, 0:i64);");
    hlps(c, (char*)"        } else {");
    hlps(c, (char*)"          let %ng = zext(%neg) : i64;");
    hlps(c, (char*)"          let %ln2 = add(%i, %ng);");
    hlps(c, (char*)"          if %neg {");
    hlps(c, (char*)"            let %u3 = store(%dst, 45:i8);");
    hlps(c, (char*)"            jump ^c(0:i64, %i, %ln2, %ng);");
    hlps(c, (char*)"          } else {");
    hlps(c, (char*)"            jump ^c(0:i64, %i, %ln2, 0:i64);");
    hlps(c, (char*)"          }");
    hlps(c, (char*)"        }");
    hlps(c, (char*)"      } else {");
    hlps(c, (char*)"        let %dv = call @air4_umod_i64(%m, 10:i64);");
    hlps(c, (char*)"        let %ch = add(%dv, 48:i64);");
    hlps(c, (char*)"        let %c8 = trunc(%ch) : i8;");
    hlps(c, (char*)"        let %sp2 = addr(%sc, %i);");
    hlps(c, (char*)"        let %u4 = store(%sp2, %c8);");
    hlps(c, (char*)"        let %m2 = call @air4_udiv_i64(%m, 10:i64);");
    hlps(c, (char*)"        let %i2 = add(%i, 1:i64);");
    hlps(c, (char*)"        jump ^k(%m2, %i2);");
    hlps(c, (char*)"      }");
    hlps(c, (char*)"    } in {");
    hlps(c, (char*)"      jump ^k(%mag, 0:i64);");
    hlps(c, (char*)"    }");
    hlps(c, (char*)"  }");
    hlps(c, (char*)"}");
}

fn void emit_scop_def(Ctx* c)
{
    hlps(c, (char*)"");
    hlps(c, (char*)"def @air4_scop(%src: ptr, %n: i64, %dst: ptr, %at: i64) -> i64 as ^done {");
    hlps(c, (char*)"  let %d0 = addr(%dst, %at);");
    hlps(c, (char*)"  join ^c(%j: i64) {");
    hlps(c, (char*)"    let %de = eq(%j, %n);");
    hlps(c, (char*)"    if %de {");
    hlps(c, (char*)"      \xe2\x9f\xa8 %n | ^done\xe2\x9f\xa9");
    hlps(c, (char*)"    } else {");
    hlps(c, (char*)"      let %sp = addr(%src, %j);");
    hlps(c, (char*)"      let %by = load(%sp) : i8;");
    hlps(c, (char*)"      let %dp = addr(%d0, %j);");
    hlps(c, (char*)"      let %u1 = store(%dp, %by);");
    hlps(c, (char*)"      let %j2 = add(%j, 1:i64);");
    hlps(c, (char*)"      jump ^c(%j2);");
    hlps(c, (char*)"    }");
    hlps(c, (char*)"  } in {");
    hlps(c, (char*)"    jump ^c(0:i64);");
    hlps(c, (char*)"  }");
    hlps(c, (char*)"}");
}

fn void emit_ccop_def(Ctx* c)
{
    hlps(c, (char*)"");
    hlps(c, (char*)"def @air4_ccop(%src: ptr, %dst: ptr, %at: i64) -> i64 as ^done {");
    hlps(c, (char*)"  let %d0 = addr(%dst, %at);");
    hlps(c, (char*)"  join ^c(%j: i64) {");
    hlps(c, (char*)"    let %sp = addr(%src, %j);");
    hlps(c, (char*)"    let %by = load(%sp) : i8;");
    hlps(c, (char*)"    let %z = eq(%by, 0:i8);");
    hlps(c, (char*)"    if %z {");
    hlps(c, (char*)"      \xe2\x9f\xa8 %j | ^done\xe2\x9f\xa9");
    hlps(c, (char*)"    } else {");
    hlps(c, (char*)"      let %dp = addr(%d0, %j);");
    hlps(c, (char*)"      let %u1 = store(%dp, %by);");
    hlps(c, (char*)"      let %j2 = add(%j, 1:i64);");
    hlps(c, (char*)"      jump ^c(%j2);");
    hlps(c, (char*)"    }");
    hlps(c, (char*)"  } in {");
    hlps(c, (char*)"    jump ^c(0:i64);");
    hlps(c, (char*)"  }");
    hlps(c, (char*)"}");
}

fn void emit_interp_defs(Ctx* c)
{
    if ((c.itm_mask & 1) != 0) { emit_itoa_def(c); }
    if ((c.itm_mask & 2) != 0) { emit_scop_def(c); }
    if ((c.itm_mask & 4) != 0) { emit_ccop_def(c); }
}

// Names the fill helper for a scalar element type and size, and records it so
// the module carries its definition once.
fn void fill_use(Ctx* c, TyInfo elem, long es, char* out, usz cap)
{
    snprintf(out, cap, "air4_fill_%s_%ld", &elem.air[0], es);
    for (int i = 0; i < c.fill_n; i++)
    {
        if (same(&c.fill_ty[i][0], &elem.air[0]) && c.fill_es[i] == es) { return; }
    }
    if (c.fill_n >= 16) { fail(c, c.fn_decl, (char*)"too many repeat element types"); return; }
    copy_str(&c.fill_ty[c.fill_n][0], 16, &elem.air[0]);
    c.fill_es[c.fill_n] = es;
    c.fill_n = c.fill_n + 1;
}

// `def @air4_fill_<ty>_<es>(%p, %n, %v) -> i64`: store %v at every es bytes of
// the %n-byte run at %p, and return %n. A join loop, like the division helpers.
fn void emit_fill_helpers(Ctx* c)
{
    for (int i = 0; i < c.fill_n; i++)
    {
        char* ty = &c.fill_ty[i][0];
        long es = c.fill_es[i];
        char[160] b;
        hlps(c, (char*)"");
        snprintf(&b[0], 160, "def @air4_fill_%s_%ld(%%p: ptr, %%n: i64, %%v: %s) -> i64 as ^done {", ty, es, ty);
        hlps(c, &b[0]);
        hlps(c, "  join ^k(%i: i64) {");
        hlps(c, "    let %lt = ult(%i, %n);");
        hlps(c, "    if %lt {");
        hlps(c, "      let %a = addr(%p, %i);");
        hlps(c, "      let %st = store(%a, %v);");
        snprintf(&b[0], 160, "      let %%ni = add(%%i, %ld:i64);", es);
        hlps(c, &b[0]);
        hlps(c, "      jump ^k(%ni);");
        hlps(c, "    } else {");
        hlps(c, "      \xe2\x9f\xa8 %n | ^done\xe2\x9f\xa9");
        hlps(c, "    }");
        hlps(c, "  } in {");
        hlps(c, "    jump ^k(0:i64);");
        hlps(c, "  }");
        hlps(c, "}");
    }
}

fn void emit_helpers(Ctx* c)
{
    for (int kind = 0; kind < HLP_KINDS; kind++)
    {
        for (int w = 0; w < 4; w++)
        {
            ulong bit = 1UL << (kind * 4 + w);
            if ((c.hlp_mask & bit) != 0) { emit_helper_def(c, kind, w); }
        }
    }
}

fn int emit(Node* root, pfront_core::Interner* names, char* source_path, char* output_path,
            Node** imports, usz import_n)
{
    if (root == null || root.kind != Nk.N_PROGRAM)
    {
        if (output_path != null) { (void)remove(output_path); }
        printf("air4: %s: unsupported source; no AIR 4 file written\n", source_path);
        return 1;
    }
    Ctx* c = null;
    c = (Ctx*)calloc(1, @sizeof(c[0]));
    if (c == null)
    {
        printf("air4: out of memory; no AIR 4 file written\n");
        return 1;
    }
    c.names = names;
    c.root = root;
    c.imports = imports;
    c.import_n = import_n;
    c.src_path = source_path;
    c.depth = 0;
    c.err = null;
    c.err_at = null;
    c.terminated = false;

    collect_tydecls(c, root);
    // Struct/enum layouts declared in an imported module are needed to lower
    // field access on values of those types.
    for (usz i = 0; i < import_n; i++) { collect_tydecls(c, imports[i]); }
    FnEnt[MAX_FNS] fns;
    int n = scan_program(c, root, &fns[0]);
    if (n < 0 || c.err != null)
    {
        Node* at = c.err_at != null ? c.err_at : root;
        printf("air4: %s:%d:%d: AIR 4 lowering: %s; no AIR 4 file written\n",
               node_file(at, source_path), at.line, at.col, c.err != null ? c.err : (char*)"unsupported source");
        if (output_path != null) { (void)remove(output_path); }
        free(c);
        return 1;
    }
    c.fns = &fns[0];
    c.fn_n = n;
    sc_analyse_all(&fns[0], n, root, imports, import_n);
    sl_analyse_all(c, root, imports, import_n);

    g_emit_text_oom = false;
    buf_init(&c.out);
    buf_init(&c.gen);
    buf_init(&c.extb);
    buf_init(&c.rod);
    c.cur = &c.out;
    emit_s(c, "air 4.0;\nmodule @Pfront {\n");
    for (int i = 0; i < c.fn_n && c.err == null; i++) { emit_fn(c, &c.fns[i]); }
    if (c.err == null && c.gen.data != null && c.gen.len > 0)
    {
        buf_add(&c.out, c.gen.data);
    }
    if (c.err == null && c.extb.data != null && c.extb.len > 0)
    {
        buf_add(&c.out, c.extb.data);
    }
    if (c.err == null && c.rod.data != null && c.rod.len > 0)
    {
        buf_add(&c.out, c.rod.data);
    }
    if (c.err == null) { emit_helpers(c); emit_fill_helpers(c); emit_interp_defs(c); emit_s(c, "}\n"); }
    if (c.err == null && g_emit_text_oom) { fail(c, root, (char*)"out of memory while building AIR text"); }
    if (c.err != null)
    {
        Node* at = c.err_at != null ? c.err_at : root;
        printf("air4: %s:%d:%d: AIR 4 lowering: %s; no AIR 4 file written\n",
               node_file(at, source_path), at.line, at.col, c.err);
        if (output_path != null) { (void)remove(output_path); }
        buf_free(&c.out);
        free(c);
        return 1;
    }
    if (output_path == null)
    {
        printf("air4: output path is required\n");
        buf_free(&c.out);
        free(c);
        return 1;
    }

    char[4112] tmp;
    copy_str(&tmp[0], 4112, output_path);
    append_str(&tmp[0], 4112, ".tmp");
    (void)remove(&tmp[0]);
    void* f = fopen(&tmp[0], "w");
    if (f == null)
    {
        (void)remove(output_path);
        printf("air4: cannot open temporary output file; no AIR 4 file written\n");
        buf_free(&c.out);
        free(c);
        return 1;
    }
    if (c.out.data != null && c.out.len > 0) { (void)fputs(c.out.data, f); }
    int cerr = fclose(f);
    if (cerr != 0 || rename(&tmp[0], output_path) != 0)
    {
        (void)remove(&tmp[0]);
        (void)remove(output_path);
        printf("air4: failed to write complete output; no AIR 4 file published\n");
        buf_free(&c.out);
        free(c);
        return 1;
    }
    printf("air4: %d function(s) lowered -> %s\n", n, output_path);
    buf_free(&c.out);
    free(c);
    return 0;
}
