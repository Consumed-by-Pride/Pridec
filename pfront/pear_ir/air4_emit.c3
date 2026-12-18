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

// Expression-lowering recursion budget (see `lower_val`): a located refusal
// beats a C-stack overflow on pathological nesting.
const int MAX_NEST = 4096;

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

fn void buf_init(Buf* b)
{
    b.cap = 4096;
    b.data = (char*)malloc(b.cap);
    b.len = 0;
    if (b.data != null) { b.data[0] = 0; }
}

fn bool buf_room(Buf* b, usz n)
{
    if (b.data == null) { return false; }
    if (b.len + n + 1 <= b.cap) { return true; }
    usz cap = b.cap;
    while (b.len + n + 1 > cap) { cap = cap * 2; }
    char* nd = (char*)realloc(b.data, cap);
    if (nd == null) { return false; }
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
// alongside the bitvector so signed comparisons can be biased onto ult.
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
struct AggInfo
{
    long size;
    int n;
    AggField[64] f;
    Node* enum_decl; // non-null: layout of a payload enum (field 0 is the tag)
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

fn TyInfo ty_default() { return ty_make((char*)"i64", 64, true); }
fn TyInfo ty_i1() { return ty_make((char*)"i1", 1, false); }
fn TyInfo ty_unit() { return ty_make((char*)"i8", 8, false); }

// 0 ok, 1 unset (defaultable), 2 unsupported.
// True when an enum declaration carries payload fields — such an enum is a
// tagged aggregate (an i64 tag word followed by the widest variant's payload),
// not a plain integer tag.
fn bool enum_has_payload(Node* en)
{
    if (en == null || en.kind != Nk.N_DECL_ENUM) { return false; }
    for (usz i = 0; i < en.child_count; i++)
    {
        Node* v = en.children[i];
        if (v == null || v.kind != Nk.N_DECL_VARIANT) { continue; }
        for (usz j = 0; j < v.child_count; j++)
        {
            Node* pc = v.children[j];
            if (pc != null && pfront_core::is_type(pc.kind)) { return true; }
        }
    }
    return false;
}

// The payload fields of one variant, in declaration order.
fn int variant_field_count(Node* vd)
{
    if (vd == null || vd.kind != Nk.N_DECL_VARIANT) { return 0; }
    int n = 0;
    for (usz j = 0; j < vd.child_count; j++)
    {
        Node* pc = vd.children[j];
        if (pc != null && pfront_core::is_type(pc.kind)) { n = n + 1; }
    }
    return n;
}

fn Node* variant_field_node(Node* vd, int want)
{
    int k = 0;
    for (usz j = 0; j < vd.child_count; j++)
    {
        Node* pc = vd.children[j];
        if (pc == null || !pfront_core::is_type(pc.kind)) { continue; }
        if (k == want) { return pc; }
        k = k + 1;
    }
    return null;
}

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
        if (decl != null && decl.kind == Nk.N_DECL_ENUM && enum_has_payload(decl))
        {
            long total = 8;
            for (usz i = 0; i < decl.child_count; i++)
            {
                Node* v = decl.children[i];
                if (v == null || v.kind != Nk.N_DECL_VARIANT) { continue; }
                for (usz j = 0; j < v.child_count; j++)
                {
                    Node* pc = v.children[j];
                    if (pc == null || !pfront_core::is_type(pc.kind)) { continue; }
                    bool self_ref = pc.resolved == decl ||
                                    (pc.child_count > 0 && pc.children[0] != null &&
                                     pc.children[0].resolved == decl);
                    long fs = self_ref ? 8 : agg_size(c, pc);
                    if (fs <= 0) { fs = 8; }
                    total = total + fs;
                }
            }
            return total;
        }
        if (decl != null && (decl.kind == Nk.N_DECL_STRUCT || decl.kind == Nk.N_DECL_UNION))
        {
            // A struct packs its fields in sequence; a C union overlays every
            // member at offset 0, so its size is the widest member's.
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
    if (c.agg_n >= 512) { return null; }
    AggInfo* ai = &c.agg_pool[c.agg_n];
    c.agg_n = c.agg_n + 1;
    ai.size = 0;
    ai.n = 0;
    ai.enum_decl = null;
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

// Builds (or reuses) the layout record for a payload enum: field 0 is the
// i64 tag at offset 0, then each variant's payload fields at their own fixed
// packed offsets (sections laid end to end) so a variant's payload offset does
// not depend on which variant is active.  A payload field whose type is the
// enum itself is one pointer word (recursive payload is boxed by the legacy
// lowerer too; here the value is the slot pointer, already an address).
fn AggInfo* agg_build_enum(Ctx* c, Node* decl)
{
    if (c == null || decl == null) { return null; }
    for (int i = 0; i < c.agg_map_n; i++)
    {
        if (c.agg_map_decl[i] == decl) { return c.agg_map_ai[i]; }
    }
    if (c.agg_n >= 512 || c.agg_map_n >= 512) { return null; }
    AggInfo* ai = &c.agg_pool[c.agg_n];
    c.agg_n = c.agg_n + 1;
    c.agg_map_decl[c.agg_map_n] = decl;
    c.agg_map_ai[c.agg_map_n] = ai;
    c.agg_map_n = c.agg_map_n + 1;
    ai.size = 8;
    ai.n = 0;
    ai.enum_decl = decl;
    AggField* tf = &ai.f[ai.n];
    tf.name_id = 0;
    tf.off = 0;
    tf.ty = ty_make((char*)"i64", 64, true);
    ai.n = ai.n + 1;
    for (usz i = 0; i < decl.child_count && ai.n < 64; i++)
    {
        Node* v = decl.children[i];
        if (v == null || v.kind != Nk.N_DECL_VARIANT) { continue; }
        for (usz j = 0; j < v.child_count && ai.n < 64; j++)
        {
            Node* pc = v.children[j];
            if (pc == null || !pfront_core::is_type(pc.kind)) { continue; }
            // A payload field whose type is the enum being laid out is stored
            // as one pointer word: by-value recursion has no finite layout.
            bool self_ref = pc.resolved == decl ||
                            (pc.child_count > 0 && pc.children[0] != null &&
                             pc.children[0].resolved == decl);
            long fsz = self_ref ? 8 : agg_size(c, pc);
            if (fsz <= 0) { fsz = 8; }
            AggField* af = &ai.f[ai.n];
            af.name_id = 0;
            af.off = ai.size;
            if (self_ref) { af.ty = ty_make((char*)"ptr", 1000, false); }
            else
            {
                af.ty = ty_unset();
                if (ty_from_node(pc, c, &af.ty) != 0) { af.ty = ty_make((char*)"i64", 64, true); }
            }
            ai.size = ai.size + fsz;
            ai.n = ai.n + 1;
        }
    }
    return ai;
}

// The byte offset of payload field `want` of variant `vd` in the enum layout.
// Field 0 is the tag; payload fields follow in declaration order across the
// enum's variants.
fn long enum_payload_off(Ctx* c, Node* en, Node* vd, int want)
{
    AggInfo* ai = agg_build_enum(c, en);
    if (ai == null || want < 0) { return -1; }
    int k = 1;
    for (usz i = 0; i < en.child_count; i++)
    {
        Node* v = en.children[i];
        if (v == null || v.kind != Nk.N_DECL_VARIANT) { continue; }
        int nf = variant_field_count(v);
        if (v == vd)
        {
            if (want >= nf) { return -1; }
            int idx = k + want;
            return idx < ai.n ? ai.f[idx].off : -1;
        }
        k = k + nf;
    }
    return -1;
}

// The payload field type node of variant `vd`, index `want`.
fn Node* enum_payload_ty_node(Node* vd, int want)
{
    return variant_field_node(vd, want);
}

// Resolves the payload-enum variant a call or method node constructs, if any.
// Returns the variant declaration and sets *en to its enum.
fn Node* enum_ctor_variant(Ctx* c, Node* callee, Node** en_out)
{
    Node* vd = null;
    Node* en = null;
    if (callee.resolved != null && callee.resolved.kind == Nk.N_DECL_VARIANT)
    {
        vd = callee.resolved;
        en = vd.parent;
    }
    else if (callee.kind == Nk.N_EXPR_METHOD && callee.child_count > 0 &&
             callee.children[0] != null && callee.children[0].resolved != null &&
             callee.children[0].resolved.kind == Nk.N_DECL_ENUM)
    {
        en = callee.children[0].resolved;
        char* vn = c.names.text(callee.name_id);
        if (vn != null)
        {
            for (usz i = 0; i < en.child_count; i++)
            {
                Node* v = en.children[i];
                if (v != null && v.kind == Nk.N_DECL_VARIANT && v.name_id == callee.name_id)
                {
                    vd = v;
                    break;
                }
            }
        }
    }
    if (vd == null || en == null || en.kind != Nk.N_DECL_ENUM) { return null; }
    if (!enum_has_payload(en)) { return null; }
    *en_out = en;
    return vd;
}

// A payload-enum variant used as a VALUE (`E.B`, `B`): its slot holds the tag
// word and zero payload words.  The slot size follows the enum layout so a
// match on the reference reads the tag consistently.
fn Val lower_enum_variant_ref(Ctx* c, Node* at, Node* vd, char* preferred, TyInfo* exp)
{
    Node* en = vd != null ? vd.parent : null;
    if (en == null || en.kind != Nk.N_DECL_ENUM) { return val_lit(0, ty_default(), false); }
    AggInfo* ai = agg_build_enum(c, en);
    long ord;
    if (ai == null || !variant_ord(vd, &ord))
    {
        fail(c, at, (char*)"variant outside its enum");
        return val_lit(0, ty_default(), false);
    }
    Val slot = emit_stack_slot(c, ai.size, preferred);
    if (c.err != null) { return slot; }
    slot.ty = ty_agg(c, ai);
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
    char* un = fresh(c, null);
    if (c.err != null) { return slot; }
    char[64] tv;
    snprintf(&tv[0], 64, "%d:i64", (int)ord);
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, un);
    emit_s(c, " = store(%");
    emit_s(c, on);
    emit_s(c, ", ");
    emit_s(c, &tv[0]);
    emit_s(c, ");\n");
    (void)exp;
    return slot;
}

// `E.A(1, 2)` — builds the tagged aggregate slot: the i64 tag at offset 0 and
// each payload value at its fixed offset in the enum's layout.
fn Val lower_enum_ctor(Ctx* c, Node* e, Node* vd, Node* en, int arg0, char* preferred)
{
    AggInfo* ai = agg_build_enum(c, en);
    if (ai == null) { fail(c, e, (char*)"enum type could not be laid out"); return val_lit(0, ty_default(), false); }
    long ord;
    if (!variant_ord(vd, &ord)) { fail(c, e, (char*)"unresolved variant constructor"); return val_lit(0, ty_default(), false); }
    int nf = variant_field_count(vd);
    int nargs = (int)e.child_count - arg0;
    if (nargs != nf)
    {
        // Wrong payload arity is a runtime type error in the untyped model.
        open_trap(c, e);
        return val_lit(0, ai ? ty_agg(c, ai) : ty_default(), true);
    }
    Val slot = emit_stack_slot(c, ai.size, preferred);
    if (c.err != null) { return slot; }
    slot.ty = ty_agg(c, ai);
    char[160] ss;
    val_str(&slot, &ss[0], 160);
    // Tag word at offset 0.
    {
        char* on = fresh(c, null);
        if (c.err != null) { return slot; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, on);
        emit_s(c, " = addr(");
        emit_s(c, &ss[0]);
        emit_s(c, ", 0:i64);\n");
        char* un = fresh(c, null);
        if (c.err != null) { return slot; }
        char[64] tv;
        snprintf(&tv[0], 64, "%d:i64", (int)ord);
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, un);
        emit_s(c, " = store(%");
        emit_s(c, on);
        emit_s(c, ", ");
        emit_s(c, &tv[0]);
        emit_s(c, ");\n");
    }
    for (int i = 0; i < nf; i++)
    {
        Node* tn = enum_payload_ty_node(vd, i);
        TyInfo ft = ty_unset();
        bool self_ref = tn != null &&
                        (tn.resolved == en ||
                         (tn.child_count > 0 && tn.children[0] != null &&
                          tn.children[0].resolved == en));
        if (self_ref) { ft = ty_make((char*)"ptr", 1000, false); }
        else if (tn != null) { (void)ty_from_node(tn, c, &ft); }
        Val a = lower_val(c, e.children[arg0 + i], null, ft.set ? &ft : null);
        if (c.err != null) { return slot; }
        if (ft.set && !self_ref && !coerce(c, &a, ft, e.children[arg0 + i]))
        {
            return slot;
        }
        long off = enum_payload_off(c, en, vd, i);
        if (off < 0) { fail(c, e, (char*)"enum payload field is not in the layout"); return slot; }
        char[32] ob;
        snprintf(&ob[0], 32, "%d", (int)off);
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
    return slot;
}

// Builds (or reuses) the layout record for a struct or union declaration.
fn AggInfo* agg_build_decl(Ctx* c, Node* decl)
{
    if (c == null || decl == null) { return null; }
    if (decl.kind == Nk.N_DECL_ENUM) { return agg_build_enum(c, decl); }
    for (int i = 0; i < c.agg_map_n; i++)
    {
        if (c.agg_map_decl[i] == decl) { return c.agg_map_ai[i]; }
    }
    if (c.agg_n >= 512 || c.agg_map_n >= 512) { return null; }
    AggInfo* ai = &c.agg_pool[c.agg_n];
    c.agg_n = c.agg_n + 1;
    c.agg_map_decl[c.agg_map_n] = decl;
    c.agg_map_ai[c.agg_map_n] = ai;
    c.agg_map_n = c.agg_map_n + 1;
    ai.size = 0;
    ai.n = 0;
    ai.enum_decl = null;
    bool is_union = decl.kind == Nk.N_DECL_UNION;
    for (usz i = 0; i < decl.child_count && ai.n < 64; i++)
    {
        Node* f = decl.children[i];
        if (f == null || f.kind != Nk.N_DECL_FIELD) { continue; }
        AggField* af = &ai.f[ai.n];
        af.name_id = f.name_id;
        af.off = is_union ? 0 : ai.size;
        af.ty = ty_unset();
        ty_from_node(f.type_ann, c, &af.ty);
        long fs = agg_size(c, f.type_ann);
        if (is_union) { if (fs > ai.size) { ai.size = fs; } }
        else { ai.size = ai.size + fs; }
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

// `mod.Type`: the resolver binds the path's `resolved` to the declaration.
// A record path is a slot type like any other; a type alias follows its base;
// a plain enum is the integer tag.  Anything else is not representable.
fn int ty_from_path(Node* type, Ctx* c, TyInfo* out)
{
    if (type.resolved == null) { return 2; }
    Node* r = type.resolved;
    Node* base = r.type_ann;
    if (base == null && r.child_count > 0 && r.kind != Nk.N_DECL_FN && r.kind != Nk.N_DECL_STRUCT && r.kind != Nk.N_DECL_UNION)
    {
        base = r.children[0];
    }
    if (r.kind == Nk.N_DECL_STRUCT || r.kind == Nk.N_DECL_UNION)
    {
        AggInfo* ai = agg_build_decl(c, r);
        if (ai == null) { return 2; }
        *out = ty_agg(c, ai);
        return 0;
    }
    if (r.kind == Nk.N_DECL_TYPE || r.kind == Nk.N_DECL_NEWTYPE)
    {
        if (base != null) { return ty_from_node(base, c, out); }
        return 2;
    }
    if (r.kind == Nk.N_DECL_ENUM)
    {
        if (enum_has_payload(r))
        {
            // A payload enum is a tagged aggregate slot (tag + payloads).
            AggInfo* ai = agg_build_enum(c, r);
            if (ai == null) { return 2; }
            *out = ty_agg(c, ai);
            return 0;
        }
        *out = ty_make((char*)"i32", 32, true);
        return 0;
    }
    return 2;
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
    if (type.kind == Nk.N_DECL_STRUCT || type.kind == Nk.N_DECL_UNION)
    {
        AggInfo* ai = agg_build_decl(c, type);
        if (ai == null) { return 2; }
        *out = ty_agg(c, ai);
        return 0;
    }
    // A set-theoretic union annotation (`i32 ∪ i64`, `Num ∪ (i8 ∪ i16)`):
    // every member shares the value representation, so the widest
    // representable member is the runtime type.  An intersection narrows to
    // its narrowest representable member (a value of `A ∩ B` is both).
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
            if (m.agg == null && best.agg == null)
            {
                if (want_wide ? (m.width > best.width) : (m.width < best.width)) { best = m; }
            }
        }
        if (!best.set) { return 2; }
        *out = best;
        return 0;
    }
    // `¬A` (set complement): the only representable member is the
    // complement's own representation, so the operand's type stands in.
    if (type.kind == Nk.N_TY_NEGATION)
    {
        if (type.child_count != 1) { return 2; }
        return ty_from_node(type.children[0], c, out);
    }
    if (type.kind == Nk.N_TY_PATH) { return ty_from_path(type, c, out); }
    if (type.kind != Nk.N_TY_NAME) { return 2; }
    // A generic parameter resolves through the active instantiation.
    if (c != null && c.tp_n > 0)
    {
        char* tnm = c.names.text(type.name_id);
        if (tnm != null)
        {
            for (int i = 0; i < c.tp_n; i++)
            {
                if (same(&c.tp_name[i][0], tnm)) { *out = c.tp_ty[i]; return 0; }
            }
        }
    }
    // A name bound straight to a record declaration is that record's slot.
    if (type.resolved != null &&
        (type.resolved.kind == Nk.N_DECL_STRUCT || type.resolved.kind == Nk.N_DECL_UNION))
    {
        AggInfo* ai = agg_build_decl(c, type.resolved);
        if (ai == null) { return 2; }
        *out = ty_agg(c, ai);
        return 0;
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
    // The bare `ptr` builtin is the opaque pointer; the pointee is unknown.
    if (same(nm, "ptr")) { *out = ty_make((char*)"ptr", 1000, false); return 0; }
    // Plain enums are integer-backed (tagged by declaration index, like the
    // AIR 3.1 lowerer); enums with payload variants are aggregates.
    if (type.resolved != null && type.resolved.kind == Nk.N_DECL_ENUM)
    {
        Node* en = type.resolved;
        if (enum_has_payload(en))
        {
            AggInfo* ai = agg_build_enum(c, en);
            if (ai == null) { return 2; }
            *out = ty_agg(c, ai);
            return 0;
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
        else { snprintf(&tmp[0], 128, "%llu", iv); }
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
const int MAX_TPS = 8;
const usz FN_POOL_STRIDE = 96;
const int MAX_PARAMS = 32;

struct FnEnt
{
    Node* decl;
    char* name;
    bool pub;
    TyInfo res;
    int arity;
    TyInfo[MAX_PARAMS] param_ty;
    char*[MAX_PARAMS] param_src;
    // Monomorphization bindings for a generic declaration.
    char[MAX_TPS][16] tp_name;
    TyInfo[MAX_TPS] tp_ty;
    int tp_n;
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
    bool posttest;      // do-while: the join carries a phase bit (see emit_while)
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
    int nest;       /* expression-lowering recursion depth (bounded: a 700-deep `|>` chain overflowed the C stack) */

    pfront_core::Interner* names;
    // Pointee records for `ptr` types (see ty_ptr); heap-side, so the emitter
    // frame cost of remembering a pointee is one pointer.
    PtrElem[1024] pe_pool;
    AggInfo[512] agg_pool;
    int agg_n;
    // Record declarations already laid out, so a recursive field
    // (`next : *ListNode`) reuses the layout instead of rebuilding it —
    // rebuilding recursed until the pool starved and later functions
    // lost their pointee.
    Node*[512] agg_map_decl;
    AggInfo*[512] agg_map_ai;
    int agg_map_n;
    int pe_n;
    // True while emit_end lowers a tail expression: an unknown-field miss
    // may cut the path with `trap` there (the edge is never emitted).
    bool field_tail;
    char* src_path;
    Node* fn_decl;
    Buf out;
    Buf* cur;
    int depth;
    char* err;
    char[512] err_buf;
    Node* err_at;
    bool terminated;

    FnEnt* fns;
    int fn_n;
    // Stable storage for mangled instantiation names.
    char[MAX_FNS * FN_POOL_STRIDE] fn_pool;
    usz fn_pool_n;
    // Active generic bindings while emitting one function body.
    char[MAX_TPS][16] tp_name;
    TyInfo[MAX_TPS] tp_ty;
    int tp_n;

    // Bitmask of generated software helpers (see emit_helpers).
    ulong hlp_mask;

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

fn void mark_name(Ctx* c, char* nm)
{
    if (c.used_n >= (int)MAX_USED) { fail(c, c.fn_decl, (char*)"too many locals in function"); return; }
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
    if (c.used_n >= (int)MAX_USED) { fail(c, c.fn_decl, (char*)"too many locals in function"); return (char*)""; }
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

fn bool coerce(Ctx* c, Val* v, TyInfo want, Node* at)
{
    if (!want.set) { return true; }
    if (v.lit)
    {
        if (!v.width_set) { v.ty = want; return true; }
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
                v.ty = want;
                return true;
            }
            fail(c, at, (char*)"literal width does not match the AIR 4 value type");
            return false;
        }
        return true;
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
        // An operand of a different numeric type adapts the way a cast
        // would: the context picked the operand type, the value just has
        // to reach it (a narrow field load in a wide comparison, or an
        // integer where a float was wanted).
        if (v.ty.set && want.set &&
            (v.ty.air[0] == 'i' || v.ty.air[0] == 'f') &&
            (want.air[0] == 'i' || want.air[0] == 'f'))
        {
            *v = fit_to(c, *v, want, null, at);
            return c.err == null;
        }
        char[240] tm;
        snprintf(&tm[0], 240, "value type does not match the AIR 4 operand type: have %s want %s",
                 v.ty.set ? &v.ty.air[0] : (char*)"unset", &want.air[0]);
        fail(c, at, &tm[0]);
        return false;
    }
    return true;
}

// Emit an explicit width conversion of `v` to `to` (AIR 4 `trunc`/`sext`/
// `zext`). Returns the converted value; a literal is retagged, a same-width
// value is returned as-is, and an unset type is given `to`. On refusal sets
// c.err and returns `v` unchanged.
fn Val emit_conv(Ctx* c, Val v, TyInfo to, Node* at)
{
    if (!to.set) { return v; }
    if (!v.ty.set) { v.ty = to; return v; }
    if (same(&v.ty.air[0], &to.air[0])) { v.ty = to; return v; }
    if (v.ty.air[0] != 'i' || to.air[0] != 'i')
    {
        fail(c, at, (char*)"conversion between non-integer AIR 4 types");
        return v;
    }
    if (v.lit)
    {
        v.ty = to;
        return v;
    }
    char[16] cop;
    if (to.width < v.ty.width) { copy_str(&cop[0], 16, "trunc"); }
    else if (v.ty.sg) { copy_str(&cop[0], 16, "sext"); }
    else { copy_str(&cop[0], 16, "zext"); }
    char* rname = fresh(c, null);
    if (c.err != null) { return v; }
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

// Convert `v` to `to` with the AIR 4 primitive conversion operations: the
// same conversions `fit_to` emits, split out so operand unification can
// convert a narrower operand of a mixed-width operator.  A pointer against a
// scalar is refused (the IR has no such cast) and sets c.err.
fn Val val_widen(Ctx* c, Val v, TyInfo to, Node* at)
{
    if (!to.set || !v.ty.set) { return v; }
    bool vfloat = v.ty.air[0] == 'f';
    bool tfloat = to.air[0] == 'f';
    if (v.ty.width == to.width && vfloat == tfloat) { v.ty = to; return v; }
    if (!vfloat && !tfloat &&
        (same(&v.ty.air[0], "ptr") || same(&to.air[0], "ptr")))
    {
        if (same(&v.ty.air[0], "ptr") && same(&to.air[0], "ptr")) { v.ty = to; return v; }
        fail(c, at, (char*)"pointer <-> integer casts are not yet lowered to AIR 4");
        return v;
    }
    if (v.lit && !vfloat == !tfloat) { v.ty = to; return v; }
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
    char* rname = fresh(c, null);
    if (c.err != null) { return v; }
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
            // Mixed widths (`i32 + i64`, `f64 < i32`): the wider operand is
            // the result, and the narrower one is converted with the same
            // primitive conversion an explicit `as` emits.  A pointer against
            // an integer stays unlowered — the IR has no such cast.
            if (same(&a.ty.air[0], "ptr") || same(&b.ty.air[0], "ptr"))
            {
                fail(c, at, (char*)"operands have different AIR 4 widths");
                return false;
            }
            bool take_b = b.ty.air[0] == 'f' && a.ty.air[0] != 'f';
            if (!take_b && !(a.ty.air[0] == 'f' && b.ty.air[0] != 'f'))
            {
                take_b = b.ty.width > a.ty.width;
            }
            if (take_b)
            {
                *a = val_widen(c, *a, b.ty, at);
                if (c.err != null) { return false; }
                *out = b.ty;
            }
            else
            {
                *b = val_widen(c, *b, a.ty, at);
                if (c.err != null) { return false; }
                *out = a.ty;
            }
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
        emit_head_jump(c, &c.loops[d.loop_idx], at, c.loops[d.loop_idx].posttest ? 0 : -1);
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
    emit_indent(c);
    emit_s(c, "jump ^");
    emit_s(c, &j.label[0]);
    emit_s(c, "(");
    bool first = true;
    for (int i = 0; i < j.nargs; i++)
    {
        char[160] piece;
        if (j.arg_pri[i])
        {
            if (!coerce(c, &v, j.arg_ty[i], at)) { return; }
            val_str(&v, &piece[0], 160);
        }
        else
        {
            Val* cv = lookup_var(c, j.arg_src[i]);
            if (cv == null) { fail(c, at, (char*)"carried variable left scope"); return; }
            Val tmp = *cv;
            if (!coerce(c, &tmp, j.arg_ty[i], at)) { return; }
            val_str(&tmp, &piece[0], 160);
        }
        if (!first) { emit_s(c, ", "); }
        emit_s(c, &piece[0]);
        first = false;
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

    char* lbl = fresh_prefixed(c, "air4_j_", &c.label_n);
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

fn Val emit_bias(Ctx* c, Val v, char* prefix, int* counter)
{
    char* nm = fresh_prefixed(c, prefix, counter);
    if (c.err != null) { return v; }
    ulong half = 0;
    if (v.ty.width == 8) { half = 128; }
    else if (v.ty.width == 16) { half = 32768; }
    else if (v.ty.width == 32) { half = 2147483648; }
    else if (v.ty.width == 64) { half = 9223372036854775808; }
    char[160] vs;
    val_str(&v, &vs[0], 160);
    char[80] bias;
    snprintf(&bias[0], 80, "%llu:%s", half, &v.ty.air[0]);
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, nm);
    emit_s(c, " = add(");
    emit_s(c, &vs[0]);
    emit_s(c, ", ");
    emit_s(c, &bias[0]);
    emit_s(c, ");\n");
    return val_name(nm, v.ty);
}

// eq / ne / lt / le / gt / ge over the unified operand type. Signed ordered
// comparisons bias both operands by 2^(N-1) and use unsigned ult.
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
    if (signed_cmp)
    {
        l = emit_bias(c, l, "air4_lhs_bias_", &c.lhs_n);
        r = emit_bias(c, r, "air4_rhs_bias_", &c.rhs_n);
        if (c.err != null) { return val_lit(0, ty_i1(), true); }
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

    char* ultn = fresh(c, negated ? null : preferred);
    if (c.err != null) { return val_lit(0, ty_i1(), true); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, ultn);
    emit_s(c, " = ult(");
    emit_s(c, &a[0]);
    emit_s(c, ", ");
    emit_s(c, &b[0]);
    emit_s(c, ");\n");
    Val ultv = val_name(ultn, ty_i1());
    if (!negated) { return ultv; }
    return emit_not_i1(c, ultv, preferred);
}

// ── shallow type inference (for unannotated control-flow bindings) ──────────

fn TyInfo infer_ty(Ctx* c, Node* e)
{
    if (e == null) { return ty_unset(); }
    switch (e.kind)
    {
        case Nk.N_EXPR_INT:
        {
            if (e.p.width != 0)
            {
                char[8] w;
                snprintf(&w[0], 8, "i%d", (int)e.p.width);
                return ty_make(&w[0], (int)e.p.width, e.p.is_signed);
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
        case Nk.N_EXPR_UNIT: return ty_unit();
        case Nk.N_EXPR_TUPLE:
        {
            if (e.type_ann != null)
            {
                TyInfo t = ty_unset();
                if (ty_from_node(e.type_ann, c, &t) == 0) { return t; }
            }
            // No annotation: derive the slot layout from the components so an
            // `if` whose arms are tuples joins on a tuple slot instead of an
            // i64 default (which then refused the arm's pointer value).
            if (e.child_count >= 1 && e.child_count <= 16 && c.agg_n < 512)
            {
                // A component whose type cannot be inferred yet (a binder the
                // block just introduced) is left unset: the slot layout is
                // still an aggregate, so a join can carry the arm's slot.
                TyInfo[16] cts;
                long total = 0;
                for (usz i = 0; i < e.child_count; i++)
                {
                    cts[i] = infer_ty(c, e.children[i]);
                    if (!cts[i].set) { cts[i] = ty_default(); }
                    total = total + ty_size_of(&cts[i]);
                }
                AggInfo* ai = &c.agg_pool[c.agg_n];
                c.agg_n = c.agg_n + 1;
                ai.size = total;
                ai.n = (int)e.child_count;
                ai.enum_decl = null;
                long off = 0;
                for (usz i = 0; i < e.child_count; i++)
                {
                    ai.f[i].name_id = 0;
                    ai.f[i].off = off;
                    ai.f[i].ty = cts[i];
                    off = off + ty_size_of(&cts[i]);
                }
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
            if (e.child_count >= 2) { return infer_ty(c, e.children[1]); }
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
                Node* callee = e.children[0];
                char* nm = c.names.text(callee.name_id);
                if (nm != null)
                {
                    for (int i = 0; i < c.fn_n; i++)
                    {
                        if (same(c.fns[i].name, nm)) { return c.fns[i].res; }
                    }
                }
                // A nested call to a GENERIC function (e.g. `id(id(n))`): the
                // callee is registered under its monomorphized name, not the
                // schema name. Instantiate now so the enclosing generic binds
                // its type parameter to the concrete result instead of the
                // i64 default (the outer `id`'s instantiation probes this
                // call's type through infer_ty).
                if (callee.resolved != null && callee.resolved.kind == Nk.N_DECL_FN &&
                    decl_is_generic(callee.resolved))
                {
                    FnEnt* g = instantiate_generic(c, e, callee.resolved, 1, null);
                    if (g != null) { return g.res; }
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
        case Nk.N_EXPR_REF:
        {
            if (e.child_count < 1) { return ty_unset(); }
            TyInfo inner = infer_ty(c, e.children[0]);
            if (!inner.set) { return ty_unset(); }
            return ty_ptr(c, inner);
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
        fail(c, e, (char*)"operator is not defined for floats");
        return val_lit(0, ot, true);
    }
    char[96] hname;
    char[160] ls;
    char[160] rs;
    val_str(&l, &ls[0], 160);
    val_str(&r, &rs[0], 160);

    // i1 bitwise have closed forms in the kernel.
    if (ot.width == 1 && (op == Tk.TOKEN_AMP || op == Tk.TOKEN_PIPE || op == Tk.TOKEN_XOR))
    {
        if (op == Tk.TOKEN_AMP)
        {
            char* nm = fresh(c, preferred);
            if (c.err != null) { return val_lit(0, ot, true); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, nm);
            emit_s(c, " = mul(");
            emit_s(c, &ls[0]);
            emit_s(c, ", ");
            emit_s(c, &rs[0]);
            emit_s(c, ");\n");
            return val_name(nm, ot);
        }
        if (op == Tk.TOKEN_PIPE)
        {
            Val nl = emit_not_i1(c, l, null);
            Val nr = emit_not_i1(c, r, null);
            if (c.err != null) { return val_lit(0, ot, true); }
            char[160] nls;
            char[160] nrs;
            val_str(&nl, &nls[0], 160);
            val_str(&nr, &nrs[0], 160);
            char* mn = fresh(c, null);
            if (c.err != null) { return val_lit(0, ot, true); }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, mn);
            emit_s(c, " = mul(");
            emit_s(c, &nls[0]);
            emit_s(c, ", ");
            emit_s(c, &nrs[0]);
            emit_s(c, ");\n");
            return emit_not_i1(c, val_name(mn, ot), preferred);
        }
        // xor on i1 is addition modulo 2.
        char* nm = fresh(c, preferred);
        if (c.err != null) { return val_lit(0, ot, true); }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, nm);
        emit_s(c, " = add(");
        emit_s(c, &ls[0]);
        emit_s(c, ", ");
        emit_s(c, &rs[0]);
        emit_s(c, ");\n");
        return val_name(nm, ot);
    }

    // A literal shift amount folds to a multiply (left) or a division by a
    // power of two (right).
    if ((op == Tk.TOKEN_LSHIFT || op == Tk.TOKEN_RSHIFT) &&
        e.children[1].kind == Nk.N_EXPR_INT)
    {
        ulong k = e.children[1].p.ival;
        if (k >= (ulong)ot.width)
        {
            char* nm = fresh(c, preferred);
            if (c.err != null) { return val_lit(0, ot, true); }
            char[48] z;
            snprintf(&z[0], 48, "0:%s", &ot.air[0]);
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, nm);
            emit_s(c, " = mul(");
            emit_s(c, &ls[0]);
            emit_s(c, ", ");
            emit_s(c, &z[0]);
            emit_s(c, ");\n");
            return val_name(nm, ot);
        }
        ulong m = 1UL << k;
        if (op == Tk.TOKEN_LSHIFT)
        {
            char* nm = fresh(c, preferred);
            if (c.err != null) { return val_lit(0, ot, true); }
            char[64] mv;
            snprintf(&mv[0], 64, "%llu:%s", m, &ot.air[0]);
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, nm);
            emit_s(c, " = mul(");
            emit_s(c, &ls[0]);
            emit_s(c, ", ");
            emit_s(c, &mv[0]);
            emit_s(c, ");\n");
            return val_name(nm, ot);
        }
        int kind = ot.sg ? HLP_SDIV : HLP_UDIV;
        hlp_use(c, kind, ot, &hname[0], 96);
        if (c.err != null) { return val_lit(0, ot, true); }
        char* nm = fresh(c, preferred);
        if (c.err != null) { return val_lit(0, ot, true); }
        char[64] mv;
        snprintf(&mv[0], 64, "%llu:%s", m, &ot.air[0]);
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, nm);
        emit_s(c, " = call @");
        emit_s(c, &hname[0]);
        emit_s(c, "(");
        emit_s(c, &ls[0]);
        emit_s(c, ", ");
        emit_s(c, &mv[0]);
        emit_s(c, ");\n");
        return val_name(nm, ot);
    }

    int kind = -1;
    if (op == Tk.TOKEN_SLASH) { kind = ot.sg ? HLP_SDIV : HLP_UDIV; }
    else if (op == Tk.TOKEN_PERCENT) { kind = ot.sg ? HLP_SMOD : HLP_UMOD; }
    else if (op == Tk.TOKEN_AMP) { kind = HLP_AND; }
    else if (op == Tk.TOKEN_PIPE) { kind = HLP_OR; }
    else if (op == Tk.TOKEN_XOR) { kind = HLP_XOR; }
    else if (op == Tk.TOKEN_LSHIFT) { kind = HLP_SHL; }
    else if (op == Tk.TOKEN_RSHIFT) { kind = ot.sg ? HLP_SHRS : HLP_SHRU; }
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
    pty = expr_type_ann(pty);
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
fn Val lower_ptr_addr(Ctx* c, Node* pn, Node* in, char* preferred)
{
    TyInfo pty = ty_ptr(c, ty_unset());
    Val p = lower_val(c, pn, null, &pty);
    if (c.err != null) { return p; }
    return lower_ptr_addr_val(c, pn, p, in, preferred);
}

// The address half of `p[i]` given the already-lowered pointer value `p`.
fn Val lower_ptr_addr_val(Ctx* c, Node* pn, Val p, Node* in, char* preferred)
{
    TyInfo pty = ty_ptr(c, ty_unset());
    TyInfo idef = ty_default();
    Val idx = lower_val(c, in, null, &idef);
    if (c.err != null) { return idx; }
    int scale = 1;
    TyInfo elem = ty_unset();
    if (!pointee_ty(pn, c, &elem)) { elem = ty_ptr_elem_of(&p.ty); }
    if (elem.set && elem.width > 0) { scale = (elem.width + 7) / 8; }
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
fn Val lower_ptr_load(Ctx* c, Val p, Node* pty_node, Node* e, char* preferred)
{
    TyInfo res = ty_unset();
    if (!pointee_ty(pty_node, c, &res)) { res = ty_ptr_elem_of(&p.ty); }
    // The untyped `ptr` is `ptr(u8)` in the legacy model: indexing it reads a
    // byte (AIR 3.1's lowerer emits `load : u8` for the same source).
    if (!res.set && p.ty.set && same(&p.ty.air[0], "ptr")) { res = ty_make((char*)"i8", 8, false); }
    if (!res.set && e.type_ann != null)
    {
        TyInfo maybe = ty_unset();
        if (ty_from_node(e.type_ann, c, &maybe) == 0 && maybe.set &&
            !same(&maybe.air[0], "ptr")) { res = maybe; }
    }
    if (!res.set)
    {
        fail(c, e, (char*)"deref result type is not inferable from the source");
        return val_lit(0, ty_default(), false);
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

// `&x` / `&mut x`: the address of a value.  An aggregate value already IS
// its data-stack slot pointer, so it is returned as-is; a scalar gets a fresh
// one-word slot holding the value.  AIR's `ptr` carries no pointee, so the
// result type remembers the operand type for a following `*p`.
fn Val lower_ref(Ctx* c, Node* e, char* preferred) @noinline
{
    if (e.child_count < 1) { fail(c, e, (char*)"malformed reference"); return val_lit(0, ty_default(), false); }
    Node* inner = e.children[0];
    Val v = lower_val(c, inner, null, null);
    if (c.err != null) { return v; }
    if (v.ty.set && v.ty.agg != null)
    {
        // An aggregate value is already its slot pointer.
        TyInfo pinfo = ty_ptr(c, v.ty);
        v.ty = pinfo;
        return v;
    }
    TyInfo vt = v.ty;
    if (!vt.set) { vt = ty_default(); }
    long fsz = ty_size_of(&vt);
    if (fsz <= 0) { fsz = 8; }
    Val slot = emit_stack_slot(c, fsz, preferred);
    if (c.err != null) { return slot; }
    char[160] ss;
    val_str(&slot, &ss[0], 160);
    char[160] vs;
    val_str(&v, &vs[0], 160);
    char* un = fresh(c, null);
    if (c.err != null) { return slot; }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, un);
    emit_s(c, " = store(");
    emit_s(c, &ss[0]);
    emit_s(c, ", ");
    emit_s(c, &vs[0]);
    emit_s(c, ");\n");
    Val out = slot;
    out.ty = ty_ptr(c, vt);
    return out;
}

// `*p` loads through the pointer; the load names the pointee the source
// annotation carries, because the IR's `ptr` does not. Split out of
// lower_val so the deep-expression recursion keeps one small frame per level.
fn Val lower_deref(Ctx* c, Node* e, char* preferred)
{
    if (e.child_count < 1) { fail(c, e, (char*)"malformed deref"); return val_lit(0, ty_default(), false); }
    Node* pe = e.children[0];
    TyInfo want = ty_ptr(c, ty_unset());
    Val p = lower_val(c, pe, null, &want);
    if (c.err != null) { return p; }
    if (!p.ty.set || !same(&p.ty.air[0], "ptr"))
    {
        fail(c, e, (char*)"deref of a non-pointer");
        return val_lit(0, ty_default(), false);
    }
    return lower_ptr_load(c, p, pe, e, preferred);
}

// `p[i]` on a pointer is the load at the address `p + i`.
fn Val lower_index(Ctx* c, Node* e, char* preferred)
{
    if (e.child_count < 2) { fail(c, e, (char*)"malformed index"); return val_lit(0, ty_default(), false); }
    Node* base = e.children[0];
    // A bare `ptr` annotation is a pointer too (the IR carries no pointee):
    // decide from the lowered value so `p[0u32]` works for both `*T` and `ptr`.
    TyInfo want = ty_ptr(c, ty_unset());
    Val bv = lower_val(c, base, null, &want);
    if (c.err != null) { return bv; }
    if (!bv.ty.set || !same(&bv.ty.air[0], "ptr"))
    {
        fail(c, e, (char*)"index is not yet lowered to AIR 4: only pointers");
        return val_lit(0, ty_default(), false);
    }
    Val a = lower_ptr_addr_val(c, base, bv, e.children[1], null);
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
    // air_low coerces a shift COUNT to the value's type; AIR 4 helpers take
    // both operands at one width, so make the conversion explicit. Pointer
    // values (`p + i` -> addr above) are not integer shifts and are left alone.
    bool int_shift = (op == (int)Tk.TOKEN_LSHIFT || op == (int)Tk.TOKEN_RSHIFT) &&
                     l.ty.set && r.ty.set &&
                     l.ty.air[0] == 'i' && r.ty.air[0] == 'i';
    if (int_shift && !same(&l.ty.air[0], &r.ty.air[0]))
    {
        r = emit_conv(c, r, l.ty, e);
        if (c.err != null) { return l; }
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

fn Val lower_binary(Ctx* c, Node* e, char* preferred, TyInfo* exp) @noinline
{
    if (e.child_count != 2) { fail(c, e, (char*)"binary operator arity"); return val_lit(0, ty_default(), false); }
    int op = e.p.op;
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
        lptr = li.set && same(&li.air[0], "ptr");
    }
    if (!rptr && rn.kind == Nk.N_EXPR_IDENT)
    {
        TyInfo ri = infer_ty(c, rn);
        rptr = ri.set && same(&ri.air[0], "ptr");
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
    Val v = lower_val(c, e.children[0], null, exp);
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
        return emit_ne0(c, v, preferred);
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
fn Val lower_call_args(Ctx* c, Node* e, Node* callee, int arg0, char* preferred, TyInfo* exp) @noinline
{
    if (callee == null || e.child_count < (usz)arg0)
    {
        fail(c, e, (char*)"only direct calls to same-module functions are lowered");
        return val_lit(0, ty_default(), false);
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
    // `E.A(1, 2)` / `A(1)` — a payload-enum constructor builds a tagged slot.
    {
        Node* ctor_en = null;
        Node* ctor_vd = enum_ctor_variant(c, callee, &ctor_en);
        if (ctor_vd != null)
        {
            return lower_enum_ctor(c, e, ctor_vd, ctor_en, arg0, preferred);
        }
    }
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
    FnEnt* fe = null;
    if (nm != null)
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
        else
        {
            // Imported callee: register it now; the emit loop in emit() picks
            // up every function appended to c.fns as it grows.
            int nc = register_fn(c, callee.resolved, c.fns, c.fn_n);
            if (nc >= 0) { c.fn_n = nc; }
            for (int i = 0; i < c.fn_n; i++)
            {
                if (same(c.fns[i].name, nm)) { fe = &c.fns[i]; break; }
            }
        }
    }
    if (fe == null)
    {
        Node* rs = callee.resolved;
        if (decl_is_extern(rs))
        {
            fail(c, e, (char*)"extern function calls are not yet lowered to AIR 4");
            return val_lit(0, ty_default(), false);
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
    if (nargs != fe.arity)
    {
        // Calling with the wrong arity is a runtime type error in the
        // untyped model; the frontend already warned.
        open_trap(c, e);
        return val_lit(0, fe.res, true);
    }
    // The argument buffer is heap-allocated: the emitter recurses through
    // `lower_call_args` once per nested call, so a 4 KiB frame per level
    // overflows the C stack on a deep `wrap(wrap(...))` source.
    char* args = (char*)calloc(1, 4096);
    if (args == null) { fail(c, e, (char*)"out of memory"); return val_lit(0, ty_default(), false); }
    args[0] = 0;
    for (int i = 0; i < nargs; i++)
    {
        TyInfo want = fe.param_ty[i];
        Val a = lower_val(c, e.children[i + arg0], null, want.set ? &want : null);
        if (c.err != null) { free(args); return a; }
        if (!coerce(c, &a, want, e.children[i + arg0])) { free(args); return a; }
        char[160] piece;
        val_str(&a, &piece[0], 160);
        if (i > 0) { append_str(args, 4096, ", "); }
        append_str(args, 4096, &piece[0]);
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
// Loads component `fi` out of the aggregate slot `sv` (decision 4: an
// aggregate value IS its data-stack slot).  Shared by the struct and tuple
// pattern lowerings, where a pattern reads a field before testing or binding.
fn Val slot_comp_val(Ctx* c, Val sv, AggInfo* ai, int fi, Node* at)
{
    if (fi < 0 || fi >= ai.n)
    {
        fail(c, at, (char*)"pattern component is not in the aggregate layout");
        return val_lit(0, ty_default(), false);
    }
    char[160] ss;
    val_str(&sv, &ss[0], 160);
    char[32] ob;
    snprintf(&ob[0], 32, "%d", (int)ai.f[fi].off);
    char* on = fresh(c, null);
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, on);
    emit_s(c, " = addr(");
    emit_s(c, &ss[0]);
    emit_s(c, ", ");
    emit_s(c, &ob[0]);
    emit_s(c, ":i64);\n");
    char* vn = fresh(c, null);
    if (c.err != null) { return val_lit(0, ty_default(), false); }
    emit_indent(c);
    emit_s(c, "let %");
    emit_s(c, vn);
    emit_s(c, " = load(%");
    emit_s(c, on);
    emit_s(c, ") : ");
    emit_s(c, &ai.f[fi].ty.air[0]);
    emit_s(c, ";\n");
    return val_name(vn, ai.f[fi].ty);
}

// The variant declaration a `{ NAME ... }` pattern field names inside a
// payload enum's layout (the legacy `{ A: a }` / `{ B }` spelling).
fn Node* enum_variant_by_name(Ctx* c, Node* en, uint name_id)
{
    if (en == null || en.kind != Nk.N_DECL_ENUM || name_id == 0) { return null; }
    for (usz i = 0; i < en.child_count; i++)
    {
        Node* v = en.children[i];
        if (v != null && v.kind == Nk.N_DECL_VARIANT && v.name_id == name_id) { return v; }
    }
    (void)c;
    return null;
}

// `{ A: a }` / `{ B }` read against a payload-enum slot: the named variant
// supplies the tag test; a payload sub-pattern that tests something loads the
// variant's payload word and tests it too.
fn bool pat_test_enum_struct(Ctx* c, Node* pat, Val sv, Val* out) @noinline
{
    AggInfo* ai = sv.ty.set ? sv.ty.agg : null;
    if (ai == null || ai.enum_decl == null)
    {
        fail(c, pat, (char*)"enum struct pattern needs a payload-enum scrutinee");
        return false;
    }
    Node* en = ai.enum_decl;
    bool have = false;
    Val acc;
    for (usz i = 0; i < pat.child_count; i++)
    {
        Node* f = pat.children[i];
        if (f == null || f.kind != Nk.N_PAT_FIELD) { continue; }
        Node* vd = enum_variant_by_name(c, en, f.name_id);
        if (vd == null)
        {
            fail(c, f, (char*)"enum struct pattern names no variant of the scrutinee's enum");
            return false;
        }
        long ord;
        if (!variant_ord(vd, &ord)) { fail(c, f, (char*)"unresolved variant pattern"); return false; }
        char[160] ss;
        val_str(&sv, &ss[0], 160);
        char* on = fresh(c, null);
        if (c.err != null) { return false; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, on);
        emit_s(c, " = addr(");
        emit_s(c, &ss[0]);
        emit_s(c, ", 0:i64);\n");
        char* tn = fresh(c, null);
        if (c.err != null) { return false; }
        emit_indent(c);
        emit_s(c, "let %");
        emit_s(c, tn);
        emit_s(c, " = load(%");
        emit_s(c, on);
        emit_s(c, ") : i64;\n");
        Val tagv = val_name(tn, ty_make((char*)"i64", 64, true));
        Val lv = val_lit((ulong)ord, ty_make((char*)"i64", 64, true), false);
        Val t = emit_cmp(c, (int)Tk.TOKEN_EQEQ, tagv, lv, null, pat);
        if (c.err != null) { return false; }
        // A payload sub-pattern that is more than a binder tests the payload.
        if (f.child_count > 0 && f.children[0] != null)
        {
            Node* sub = f.children[0];
            if (sub.kind != Nk.N_PAT_IDENT && sub.kind != Nk.N_PAT_WILDCARD &&
                variant_field_count(vd) > 0)
            {
                Node* ptn = enum_payload_ty_node(vd, 0);
                TyInfo ft = ty_unset();
                if (ptn != null) { (void)ty_from_node(ptn, c, &ft); }
                if (!ft.set) { ft = ty_default(); }
                long off = enum_payload_off(c, en, vd, 0);
                if (off < 0)
                {
                    fail(c, sub, (char*)"variant payload field is not in the layout");
                    return false;
                }
                char[32] ob;
                snprintf(&ob[0], 32, "%d", (int)off);
                char* po = fresh(c, null);
                if (c.err != null) { return false; }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, po);
                emit_s(c, " = addr(");
                emit_s(c, &ss[0]);
                emit_s(c, ", ");
                emit_s(c, &ob[0]);
                emit_s(c, ":i64);\n");
                char* pv = fresh(c, null);
                if (c.err != null) { return false; }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, pv);
                emit_s(c, " = load(%");
                emit_s(c, po);
                emit_s(c, ") : ");
                emit_s(c, &ft.air[0]);
                emit_s(c, ";\n");
                Val fv = val_name(pv, ft);
                Val st;
                bool had = pat_test(c, sub, fv, &st);
                if (c.err != null) { return false; }
                if (had)
                {
                    char[160] as;
                    char[160] bs;
                    val_str(&t, &as[0], 160);
                    val_str(&st, &bs[0], 160);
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
                    t = val_name(mn, ty_i1());
                }
            }
        }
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
    if (!have)
    {
        fail(c, pat, (char*)"enum struct pattern names no variant");
        return false;
    }
    *out = acc;
    return true;
}

// A pattern against an aggregate slot: `{ x: 0, y }` on a record, `(a, 0)` on
// a tuple.  A plain binder or wildcard always matches, so it contributes no
// test; anything else loads the component and tests it recursively.
fn bool pat_test_agg(Ctx* c, Node* pat, Val sv, Val* out) @noinline
{
    if (!sv.ty.set || sv.ty.agg == null)
    {
        fail(c, pat, (char*)"pattern needs an aggregate scrutinee");
        return false;
    }
    AggInfo* ai = sv.ty.agg;
    bool have = false;
    Val acc;
    for (usz i = 0; i < pat.child_count; i++)
    {
        Node* f = pat.children[i];
        if (f == null) { continue; }
        int fi = -1;
        Node* sub = null;
        if (pat.kind == Nk.N_PAT_STRUCT)
        {
            if (f.kind != Nk.N_PAT_FIELD) { continue; }
            for (int k = 0; k < ai.n; k++)
            {
                if (f.name_id != 0 && ai.f[k].name_id == f.name_id) { fi = k; break; }
            }
            if (fi < 0)
            {
                fail(c, f, (char*)"struct pattern names a field not in the layout");
                return false;
            }
            if (f.child_count < 1) { continue; }
            sub = f.children[0];
        }
        else
        {
            fi = (int)i;
            if (fi >= ai.n)
            {
                fail(c, pat, (char*)"tuple pattern has more components than the value");
                return false;
            }
            sub = f;
        }
        if (sub == null || sub.kind == Nk.N_PAT_IDENT || sub.kind == Nk.N_PAT_WILDCARD) { continue; }
        Val fv = slot_comp_val(c, sv, ai, fi, sub);
        if (c.err != null) { return false; }
        Val t;
        bool had = pat_test(c, sub, fv, &t);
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
    if (!have) { return false; }
    *out = acc;
    return true;
}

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
                    char[8] w;
                    snprintf(&w[0], 8, "i%d", (int)lit.p.width);
                    t = ty_make(&w[0], (int)lit.p.width, lit.p.is_signed);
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
            // A payload-enum scrutinee is a tagged slot: the test compares the
            // tag word at offset 0, and the payload binders are loaded in
            // bind_pat_idents (the sub-patterns are its payload fields).
            if (sv.ty.set && sv.ty.agg != null)
            {
                int nf = variant_field_count(vd);
                if ((int)pat.child_count - 1 > nf)
                {
                    fail(c, pat, (char*)"variant pattern has more binders than the payload has fields");
                    return false;
                }
                char[160] ss;
                val_str(&sv, &ss[0], 160);
                char* on = fresh(c, null);
                if (c.err != null) { return false; }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, on);
                emit_s(c, " = addr(");
                emit_s(c, &ss[0]);
                emit_s(c, ", 0:i64);\n");
                char* tn = fresh(c, null);
                if (c.err != null) { return false; }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, tn);
                emit_s(c, " = load(%");
                emit_s(c, on);
                emit_s(c, ") : i64;\n");
                Val tagv = val_name(tn, ty_make((char*)"i64", 64, true));
                Val lv = val_lit((ulong)ord, ty_make((char*)"i64", 64, true), false);
                Val t = emit_cmp(c, (int)Tk.TOKEN_EQEQ, tagv, lv, null, pat);
                if (c.err != null) { return false; }
                // A nested payload sub-pattern that is more than a binder also
                // tests: load the payload word at the variant field's offset and
                // conjoin its test, so `Circle(0i64)` does not match Circle(1).
                Node* en = vd.parent;
                for (int i = 0; i < nf && (usz)(i + 1) < pat.child_count; i++)
                {
                    Node* sub = pat.children[i + 1];
                    if (sub == null || sub.kind == Nk.N_PAT_IDENT ||
                        sub.kind == Nk.N_PAT_WILDCARD) { continue; }
                    Node* ptn = enum_payload_ty_node(vd, i);
                    TyInfo ft = ty_unset();
                    if (ptn != null) { (void)ty_from_node(ptn, c, &ft); }
                    if (!ft.set) { ft = ty_default(); }
                    long off = enum_payload_off(c, en, vd, i);
                    if (off < 0)
                    {
                        fail(c, sub, (char*)"variant payload field is not in the layout");
                        return false;
                    }
                    char[32] ob;
                    snprintf(&ob[0], 32, "%d", (int)off);
                    char* po = fresh(c, null);
                    if (c.err != null) { return false; }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, po);
                    emit_s(c, " = addr(");
                    emit_s(c, &ss[0]);
                    emit_s(c, ", ");
                    emit_s(c, &ob[0]);
                    emit_s(c, ":i64);\n");
                    char* pv = fresh(c, null);
                    if (c.err != null) { return false; }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, pv);
                    emit_s(c, " = load(%");
                    emit_s(c, po);
                    emit_s(c, ") : ");
                    emit_s(c, &ft.air[0]);
                    emit_s(c, ";\n");
                    Val fv = val_name(pv, ft);
                    Val st;
                    bool had = pat_test(c, sub, fv, &st);
                    if (c.err != null) { return false; }
                    if (had)
                    {
                        char[160] as;
                        char[160] bs;
                        val_str(&t, &as[0], 160);
                        val_str(&st, &bs[0], 160);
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
                        t = val_name(mn, ty_i1());
                    }
                }
                *out = t;
                return true;
            }
            if (pat.child_count > 1)
            {
                fail(c, pat, (char*)"enum payload patterns are not yet lowered to AIR 4");
                return false;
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
        case Nk.N_PAT_STRUCT:
            if (sv.lit)
            {
                fail(c, pat, (char*)"struct pattern through a literal aggregate");
                return false;
            }
            if (sv.ty.set && sv.ty.agg != null && sv.ty.agg.enum_decl != null)
            {
                return pat_test_enum_struct(c, pat, sv, out);
            }
            return pat_test_agg(c, pat, sv, out);
        case Nk.N_PAT_TUPLE:
            if (pat.child_count == 0) { return false; }
            if (sv.lit)
            {
                fail(c, pat, (char*)"tuple pattern through a literal aggregate");
                return false;
            }
            return pat_test_agg(c, pat, sv, out);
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
    // `{ x, y: v }` / `P { x }` record pattern and `(a, b)` tuple pattern over
    // an aggregate slot: each plain binder names one component's value.
    if (pat.kind == Nk.N_PAT_STRUCT && sv.ty.set && sv.ty.agg != null &&
        sv.ty.agg.enum_decl != null)
    {
        Node* en = sv.ty.agg.enum_decl;
        for (usz i = 0; i < pat.child_count; i++)
        {
            Node* f = pat.children[i];
            if (f == null || f.kind != Nk.N_PAT_FIELD || f.child_count < 1 || f.children[0] == null) { continue; }
            Node* vd = enum_variant_by_name(c, en, f.name_id);
            if (vd == null || variant_field_count(vd) <= 0) { continue; }
            Node* sub = f.children[0];
            if (sub.kind != Nk.N_PAT_IDENT) { continue; }
            char* src = c.names.text(sub.name_id);
            if (src == null) { continue; }
            Node* ptn = enum_payload_ty_node(vd, 0);
            TyInfo ft = ty_unset();
            if (ptn != null) { (void)ty_from_node(ptn, c, &ft); }
            if (!ft.set) { ft = ty_default(); }
            long off = enum_payload_off(c, en, vd, 0);
            if (off < 0) { continue; }
            char[160] ss;
            val_str(&sv, &ss[0], 160);
            char[32] ob;
            snprintf(&ob[0], 32, "%d", (int)off);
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
            char* vn = fresh(c, null);
            if (c.err != null) { return; }
            emit_indent(c);
            emit_s(c, "let %");
            emit_s(c, vn);
            emit_s(c, " = load(%");
            emit_s(c, on);
            emit_s(c, ") : ");
            emit_s(c, &ft.air[0]);
            emit_s(c, ";\n");
            reg_var(c, src, val_name(vn, ft));
        }
        return;
    }
    if ((pat.kind == Nk.N_PAT_STRUCT || pat.kind == Nk.N_PAT_TUPLE) &&
        sv.ty.set && sv.ty.agg != null)
    {
        AggInfo* ai = sv.ty.agg;
        for (usz i = 0; i < pat.child_count; i++)
        {
            Node* f = pat.children[i];
            if (f == null) { continue; }
            int fi = -1;
            Node* sub = null;
            if (pat.kind == Nk.N_PAT_STRUCT)
            {
                if (f.kind != Nk.N_PAT_FIELD) { continue; }
                for (int k = 0; k < ai.n; k++)
                {
                    if (f.name_id != 0 && ai.f[k].name_id == f.name_id) { fi = k; break; }
                }
                if (fi < 0 || f.child_count < 1) { continue; }
                sub = f.children[0];
            }
            else
            {
                fi = (int)i;
                if (fi >= ai.n) { continue; }
                sub = f;
            }
            if (sub == null) { continue; }
            if (sub.kind == Nk.N_PAT_IDENT)
            {
                char* src = c.names.text(sub.name_id);
                if (src == null) { continue; }
                Val fv = slot_comp_val(c, sv, ai, fi, sub);
                if (c.err != null) { return; }
                reg_var(c, src, fv);
            }
            else if (sub.kind == Nk.N_PAT_STRUCT || sub.kind == Nk.N_PAT_TUPLE)
            {
                fail(c, sub, (char*)"nested bare patterns are not yet lowered to AIR 4");
                return;
            }
        }
        return;
    }
    // Constructor pattern — the value is already the payload (newtype ctor
    // lowering unwraps), so bind the payload pattern against it directly.
    // Over a payload-enum slot, each payload binder loads the word at the
    // variant field's fixed offset.
    if (pat.kind == Nk.N_PAT_VARIANT)
    {
        Node* pn = pat.child_count > 0 ? pat.children[0] : null;
        Node* vd = pn != null ? pn.resolved : null;
        if (vd == null || vd.kind != Nk.N_DECL_VARIANT) { vd = pat.resolved; }
        bool agg_sv = sv.ty.set && sv.ty.agg != null && vd != null &&
                      vd.kind == Nk.N_DECL_VARIANT && enum_has_payload(vd.parent);
        if (agg_sv)
        {
            Node* en = vd.parent;
            int nf = variant_field_count(vd);
            for (int i = 0; i < nf && (usz)(i + 1) < pat.child_count; i++)
            {
                Node* k = pat.children[i + 1];
                if (k == null || k.kind != Nk.N_PAT_IDENT) { continue; }
                char* src = c.names.text(k.name_id);
                if (src == null) { continue; }
                Node* tn = enum_payload_ty_node(vd, i);
                bool self_ref = tn != null &&
                                (tn.resolved == en ||
                                 (tn.child_count > 0 && tn.children[0] != null &&
                                  tn.children[0].resolved == en));
                TyInfo ft = ty_unset();
                if (self_ref) { ft = ty_make((char*)"ptr", 1000, false); }
                else if (tn != null) { (void)ty_from_node(tn, c, &ft); }
                if (!ft.set) { ft = ty_default(); }
                long off = enum_payload_off(c, en, vd, i);
                if (off < 0) { continue; }
                char[160] ss;
                val_str(&sv, &ss[0], 160);
                char[32] ob;
                snprintf(&ob[0], 32, "%d", (int)off);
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
                char* vn = fresh(c, null);
                if (c.err != null) { return; }
                emit_indent(c);
                emit_s(c, "let %");
                emit_s(c, vn);
                emit_s(c, " = load(%");
                emit_s(c, on);
                emit_s(c, ") : ");
                emit_s(c, &ft.air[0]);
                emit_s(c, ";\n");
                reg_var(c, src, val_name(vn, ft));
            }
            return;
        }
        for (usz i = 1; i < pat.child_count; i++)
        {
            Node* k = pat.children[i];
            if (k != null && k.kind == Nk.N_PAT_IDENT)
            {
                bind_pat_idents(c, k, sv);
            }
        }
    }
}

// ── match ───────────────────────────────────────────────────────────────────

fn void emit_match_arms(Ctx* c, Node* m, int idx, Val sv, Dest d)
{
    if (c.err != null) { return; }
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

// Emit `jump ^head(current values of p_src...)`.
// Emit `(carry..., [phase:i1])` — the argument list of a jump to the loop
// join. `phase < 0` omits the bit (plain while); do-while passes 1 for the
// body and 0 for the condition.
fn void emit_loop_args(Ctx* c, LoopEnt* lp, Node* at, int phase)
{
    emit_s(c, "(");
    for (int i = 0; i < lp.nparams; i++)
    {
        Val* cv = lookup_var(c, lp.p_src[i]);
        if (cv == null) { fail(c, at, (char*)"loop variable left scope"); return; }
        if (i > 0) { emit_s(c, ", "); }
        Val ev = *cv;
        if (!coerce(c, &ev, lp.p_ty[i], at)) { return; }
        char[160] piece;
        val_str(&ev, &piece[0], 160);
        emit_s(c, &piece[0]);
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
    emit_indent(c);
    emit_s(c, "jump ^");
    emit_s(c, &lp.head[0]);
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
    // do-while adds one phase bit to the join: 1 = body, 0 = condition.
    char* phname = null;
    if (posttest)
    {
        phname = fresh(c, (char*)"ph");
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
    if (posttest)
    {
        if (carry_n > 0) { emit_s(c, ", "); }
        emit_s(c, "%");
        emit_s(c, phname);
        emit_s(c, ": i1");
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
    lp.posttest = posttest;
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
        // do-while: the join carries a phase bit — phase 1 runs the body,
        // phase 0 runs the condition. Entry and the back-edge arrive at
        // phase 1 (body first); `continue` arrives at phase 0, so it
        // re-tests the condition before the next iteration.
        emit_indent(c);
        emit_s(c, "if ");
        emit_s(c, "%");
        emit_s(c, phname);
        emit_s(c, " {\n");
        c.depth++;
        {
            int rn_b = c.region_n;
            region_push(c);
            // The body's tail edge falls into the condition: phase 0.
            if (body.kind == Nk.N_BLOCK) { emit_block(c, body, dest_loop(lidx), true); }
            else
            {
                int k = classify(body);
                if (k == 2) { emit_end(c, body, dest_done()); }
                else if (k == 1)
                {
                    open_join(c, body, null, false, ty_unset());
                    emit_unit_to(c, dest_loop(lidx), body);
                }
                else
                {
                    emit_stmt(c, body);
                    emit_unit_to(c, dest_loop(lidx), body);
                }
            }
            if (c.region_n > rn_b) { region_pop(c); }
        }
        c.depth--;
        if (c.err != null) { c.depth--; region_pop(c); return; }
        emit_indent(c);
        emit_s(c, "} else {\n");
        c.depth++;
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
            emit_head_jump(c, lp, e, 1);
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
        emit_indent(c);
        emit_s(c, "}\n");
    }

    region_pop(c);
    c.depth--;
    emit_indent(c);
    emit_s(c, "}\n");
    emit_indent(c);
    emit_s(c, "in {\n");
    c.depth++;
    // Initial edge: current outer values of the carried variables; a
    // do-while enters at phase 1 (the body runs before the condition).
    emit_indent(c);
    emit_s(c, "jump ^");
    emit_s(c, head);
    emit_loop_args(c, lp, e, posttest ? 1 : -1);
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
    if (range.kind != Nk.N_EXPR_RANGE || range.child_count < 2) { fail(c, range, (char*)"for requires a range"); return; }
    char* binder = c.names.text(pat.name_id);
    if (binder == null || !global_name(binder)) { fail(c, pat, (char*)"unsupported for binder"); return; }

    char*[64] carry;
    int carry_n = 0;
    collect_assigned(c, e, &carry[0], &carry_n, 64);
    if (c.err != null) { return; }

    Val lo = lower_val(c, range.children[0], fresh_prefixed(c, "air4_flo_", &c.label_n), null);
    if (c.err != null) { return; }
    TyInfo lo_ty = lo.ty;
    Val hi = lower_val(c, range.children[1], fresh_prefixed(c, "air4_fhi_", &c.label_n), lo_ty.set ? &lo_ty : null);
    if (c.err != null) { return; }
    TyInfo it;
    if (!unify_vals(c, &lo, &hi, &it, range)) { return; }

    char* head = fresh_prefixed(c, "air4_loop_", &c.label_n);
    if (c.err != null) { return; }

    char*[64] pnames;
    TyInfo[64] ptys;
    char* bp = fresh(c, binder);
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
    reg_var(c, binder, val_name(bp, it));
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
    lp.p_ty[0] = edge_ty(c, it);
    lp.p_src[0] = binder;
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
    emit_indent(c);
    emit_s(c, "jump ^");
    emit_s(c, head);
    emit_s(c, "(");
    {
        Val ev = lo;
        if (!coerce(c, &ev, lp.p_ty[0], e)) { return; }
        char[160] piece;
        val_str(&ev, &piece[0], 160);
        emit_s(c, &piece[0]);
    }
    for (int i = 0; i < carry_n; i++)
    {
        Val* cv = lookup_var(c, carry[i]);
        if (cv == null) { fail(c, e, (char*)"loop carry left scope"); return; }
        emit_s(c, ", ");
        Val ev = *cv;
        if (!coerce(c, &ev, lp.p_ty[i + 1], e)) { return; }
        char[160] piece;
        val_str(&ev, &piece[0], 160);
        emit_s(c, &piece[0]);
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
    {
        if (c.err != null || c.terminated) { break; }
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
        case Nk.N_EXPR_DEREF:
        case Nk.N_EXPR_REF:
        case Nk.N_EXPR_TUPLE:
        case Nk.N_EXPR_STRUCT_LIT:
        {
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
            Val v = lower_val(c, e, null, null);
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
        case Nk.N_EXPR_OFFSETOF:
        case Nk.N_EXPR_NULL:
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
fn void emit_store_deref(Ctx* c, Node* e)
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
    emit_s(c, " = store(");
    emit_s(c, &ps[0]);
    emit_s(c, ", ");
    emit_s(c, &vs[0]);
    emit_s(c, ");\n");
}

// `p[i] = v` is the store at the address `p + i` (scaled like the load).
fn void emit_store_index(Ctx* c, Node* e)
{
    Node* idx = e.children[0];
    if (idx.child_count < 2)
    {
        fail(c, e, (char*)"malformed index assignment");
        return;
    }
    Node* base = idx.children[0];
    TyInfo want = ty_ptr(c, ty_unset());
    Val bv = lower_val(c, base, null, &want);
    if (c.err != null) { return; }
    if (!bv.ty.set || !same(&bv.ty.air[0], "ptr"))
    {
        fail(c, e, (char*)"index is not yet lowered to AIR 4: only pointers");
        return;
    }
    TyInfo pt = ty_unset();
    if (!pointee_ty(base, c, &pt)) { pt = ty_ptr_elem_of(&bv.ty); }
    if (!pt.set) { pt = ty_make((char*)"i8", 8, false); }
    Val v = lower_val(c, e.children[1], null, &pt);
    if (c.err != null) { return; }
    Val a = lower_ptr_addr_val(c, base, bv, idx.children[1], null);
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
    emit_s(c, " = store(");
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
    TyInfo ft = ai.f[fi].ty;
    Val v = lower_val(c, e.children[1], null, ft.set ? &ft : null);
    if (c.err != null) { return; }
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

// The type annotation of a `let`: a binder pattern carries it on the
// pattern, a wildcard discard carries it on the let node.
fn Node* pat_type_ann(Node* let_decl)
{
    if (let_decl == null) { return null; }
    if (let_decl.child_count >= 1 && let_decl.children[0] != null &&
        let_decl.children[0].type_ann != null) { return let_decl.children[0].type_ann; }
    return let_decl.type_ann;
}

fn void emit_stmt(Ctx* c, Node* e)
{
    if (c.err != null || e == null) { return; }
    switch (e.kind)
    {
        case Nk.N_DECL_LET:
        {
            // `let _ : T = e` is a discard: lower the initialiser for its
            // effects at the annotated type, bind nothing.
            if (e.child_count >= 2 && e.children[0].kind == Nk.N_PAT_WILDCARD)
            {
                TyInfo w = ty_unset();
                Node* wt = pat_type_ann(e);
                bool typed = false;
                if (wt != null)
                {
                    int rcw = ty_from_node(wt, c, &w);
                    if (rcw == 2)
                    {
                        char[160] td;
                        char[240] tm;
                        ty_desc(wt, c.names, &td[0], 160);
                        snprintf(&tm[0], 240, "let type is not representable in AIR 4: %s", &td[0]);
                        fail(c, e, &tm[0]);
                        return;
                    }
                    typed = rcw == 0;
                }
                (void)lower_val(c, e.children[1], null, typed ? &w : null);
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
                    if (cp != null && cp.kind == Nk.N_PAT_WILDCARD) { continue; }
                    if (cp == null || cp.kind != Nk.N_PAT_IDENT)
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
                    TyInfo lty = ai.f[i].ty;
                    if (!lty.set) { lty = ty_default(); }
                    emit_s(c, " = load(%");
                    emit_s(c, on);
                    emit_s(c, ") : ");
                    emit_s(c, &lty.air[0]);
                    emit_s(c, ";\n");
                    reg_var(c, csrc, val_name(vn, lty));
                    if (c.err != null) { return; }
                }
                return;
            }
            char* src = c.names.text(pat.name_id);
            if (src == null || !global_name(src)) { fail(c, pat, (char*)"unsupported let binding"); return; }
            TyInfo exp;
            int rc = ty_from_node(pat.type_ann, c, &exp);
            if (rc == 2)
            {
                char[160] td;
                char[240] tm;
                ty_desc(pat.type_ann, c.names, &td[0], 160);
                snprintf(&tm[0], 240, "let type is not representable in AIR 4: %s", &td[0]);
                fail(c, pat, &tm[0]);
                return;
            }
            TyInfo* expp = rc == 0 ? &exp : null;
            Val v = lower_val(c, init, src, expp);
            if (c.err != null) { return; }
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
                emit_store_deref(c, e);
                return;
            }
            if (e.children[0].kind == Nk.N_EXPR_INDEX)
            {
                emit_store_index(c, e);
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
            TyInfo exp;
            bool has_exp = cur != null && cur.ty.set;
            if (has_exp) { exp = cur.ty; }
            Val v = lower_val(c, e.children[1], src, has_exp ? &exp : null);
            if (c.err != null) { return; }
            reg_var(c, src, v);
            return;
        }
        case Nk.N_STMT_COMPOUND_ASSIGN:
        {
            if (e.child_count < 2 || e.children[0].kind != Nk.N_EXPR_IDENT)
            {
                fail(c, e, (char*)"only compound assignment to plain locals is lowered");
                return;
            }
            char* src = c.names.text(e.children[0].name_id);
            Val* cur = lookup_var(c, src);
            if (cur == null) { fail(c, e, (char*)"compound assignment to an unknown binding"); return; }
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
            Val res = val_name(nm, ot);
            // A widened operand must not change the local's own type.
            if (want.set) { res = val_widen(c, res, want, e); }
            if (c.err != null) { return; }
            reg_var(c, src, res);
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
        fail(c, e, (char*)"pointer <-> integer casts are not yet lowered to AIR 4");
        return val_lit(0, ty_default(), false);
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

fn Val lower_tuple_lit(Ctx* c, Node* e, char* preferred, TyInfo* exp) @noinline
{
    // A tuple value is its data-stack slot (decision 4): lower each
    // component, reserve the slot, and store them at packed offsets.
    int n = (int)e.child_count;
    if (n < 1 || n > 16)
    {
        fail(c, e, (char*)"tuple literal arity not supported for a slot");
        return val_lit(0, ty_default(), false);
    }
    TyInfo at = ty_unset();
    bool have_ty = e.type_ann != null && ty_from_node(e.type_ann, c, &at) == 0 &&
                   at.agg != null;
    Val[16] cs;
    long[16] offs;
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
        if (c.agg_n >= 512) { fail(c, e, (char*)"too many aggregate layouts"); return val_lit(0, ty_default(), false); }
        AggInfo* ai = &c.agg_pool[c.agg_n];
        c.agg_n = c.agg_n + 1;
        ai.size = 0;
        ai.n = n;
        ai.enum_decl = null;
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

fn Val lower_struct_lit(Ctx* c, Node* e, char* preferred, TyInfo* exp) @noinline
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
    // A generic struct's layout is built from its declaration, where the
    // field type is still a type parameter (unset here).  Instantiate a
    // per-literal layout from the initialiser values so reads through this
    // value carry the concrete field types (`Box { val: n }.val` is i32).
    bool generic_layout = false;
    for (int i = 0; i < ai.n; i++) { if (!ai.f[i].ty.set) { generic_layout = true; } }
    if (generic_layout && !has_base && c.agg_n < 512)
    {
        AggInfo* inst = &c.agg_pool[c.agg_n];
        c.agg_n = c.agg_n + 1;
        inst.size = ai.size;
        inst.n = ai.n;
        inst.enum_decl = null;
        for (int i = 0; i < ai.n; i++) { inst.f[i] = ai.f[i]; }
        for (usz i = 1; i < e.child_count; i++)
        {
            Node* fi = e.children[i];
            if (fi == null || fi.kind != Nk.N_EXPR_FIELD_INIT || fi.child_count < 1) { continue; }
            for (int k = 0; k < inst.n; k++)
            {
                if (fi.name_id != 0 && inst.f[k].name_id == fi.name_id && !inst.f[k].ty.set)
                {
                    TyInfo vt = infer_ty(c, fi.children[0]);
                    if (vt.set) { inst.f[k].ty = vt; }
                    break;
                }
            }
        }
        ai = inst;
    }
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
        if (fidx < 0) { fail(c, fi, (char*)"struct literal field not in layout"); return slot; }
        TyInfo ft = ai.f[fidx].ty;
        Val v = lower_val(c, fi.children[0], null, ft.set ? &ft : null);
        if (c.err != null) { return slot; }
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

fn Val lower_transmute_expr(Ctx* c, Node* e, char* preferred, TyInfo* exp) @noinline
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

fn Val lower_cast_expr(Ctx* c, Node* e, char* preferred, TyInfo* exp) @noinline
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
    Node* c0 = e.children[0];
    bool lit0 = c0.kind == Nk.N_EXPR_INT || c0.kind == Nk.N_EXPR_BOOL ||
                c0.kind == Nk.N_EXPR_CHAR || c0.kind == Nk.N_EXPR_FLOAT;
    if (lit0 && to.set)
    {
        return lower_val(c, c0, preferred, &to);
    }
    Val v = lower_val(c, c0, preferred, to.set ? &to : exp);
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
    // Pointer <-> integer casts are a deferred pointer feature: the
    // kernel has no conversion for them, so they refuse instead of
    // pretending a trunc/zext can cross the families.
    if (!vfloat && !tfloat &&
        (same(&v.ty.air[0], "ptr") || same(&to.air[0], "ptr")))
    {
        fail(c, e, (char*)"pointer <-> integer casts are not yet lowered to AIR 4");
        return val_lit(0, ty_default(), false);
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

fn Val lower_val_inner(Ctx* c, Node* e, char* preferred, TyInfo* exp) @noinline
{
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
            char[8] w;
            snprintf(&w[0], 8, "i%d", (int)e.p.width);
            return val_lit(e.p.ival, ty_make(&w[0], (int)e.p.width, e.p.is_signed), true);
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
                if (exp.air[0] == 'f') { t = *exp; }
                else
                {
                    fail(c, e, (char*)"decimal literal needs a float width");
                    return val_lit(0, ty_default(), false);
                }
            }
            Val fv;
            fv.lit = true;
            fv.width_set = true;
            fv.ival = 0;
            fv.name[0] = 0;
            if (e.p.sptr != null && e.p.slen > 0 && e.p.slen < 95)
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
            }
            else
            {
                int nw = snprintf(&fv.name[0], 96, "%.15f", e.p.fval);
                int k = nw > 0 ? nw : 0;
                while (k > 1 && fv.name[k - 1] == '0' && fv.name[k - 2] != '.')
                {
                    fv.name[k - 1] = 0;
                    k = k - 1;
                }
            }
            fv.ty = t;
            return fv;
        }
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
                if (e.resolved.parent != null && enum_has_payload(e.resolved.parent))
                {
                    return lower_enum_variant_ref(c, e, e.resolved, preferred, exp);
                }
                long ord;
                if (variant_ord(e.resolved, &ord))
                {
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
                if (fe != null && fe.arity == 0)
                {
                    char* rname = fresh(c, preferred);
                    if (c.err != null) { return val_lit(0, ty_default(), false); }
                    emit_indent(c);
                    emit_s(c, "let %");
                    emit_s(c, rname);
                    emit_s(c, " = call @");
                    emit_s(c, fe.name);
                    emit_s(c, "();\n");
                    return val_name(rname, fe.res);
                }
                if (fe != null)
                {
                    fail(c, e, (char*)"function values are not yet lowered to AIR 4");
                    return val_lit(0, ty_default(), false);
                }
                fail(c, e, (char*)"identifier is not a local binding (globals and imports are not yet lowered)");
                return val_lit(0, ty_default(), false);
            }
            return *v;
        }
        case Nk.N_EXPR_FIELD:
        {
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
                if (vd.parent != null && enum_has_payload(vd.parent))
                {
                    return lower_enum_variant_ref(c, e, vd, preferred, exp);
                }
                long ord;
                if (variant_ord(vd, &ord))
                {
                    TyInfo vt = exp != null && exp.set ? *exp : ty_make((char*)"i32", 32, true);
                    return val_lit((ulong)ord, vt, false);
                }
            }
            // An aggregate field read: the base lowers to its slot pointer
            // (a `ptr` base points straight at the object), then `addr` +
            // `load` name the field at its packed offset.
            if (e.child_count >= 1)
            {
                Val bv = lower_val(c, e.children[0], null, null);
                if (c.err != null) { return bv; }
                AggInfo* ai = null;
                if (bv.ty.set && !bv.lit)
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
                        emit_s(c, &ai.f[fi].ty.air[0]);
                        emit_s(c, ";\n");
                        Val rv = val_name(vn, ai.f[fi].ty);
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
            fail(c, e, (char*)"field access is not yet lowered to AIR 4 (aggregates need elaboration)");
            return val_lit(0, ty_default(), false);
        }
        case Nk.N_EXPR_TUPLE:
            return lower_tuple_lit(c, e, preferred, exp);
        case Nk.N_EXPR_STRUCT_LIT:
            return lower_struct_lit(c, e, preferred, exp);
        case Nk.N_EXPR_TRANSMUTE:
            return lower_transmute_expr(c, e, preferred, exp);
        case Nk.N_EXPR_CAST:
            return lower_cast_expr(c, e, preferred, exp);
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
            bool qualified = recv.resolved != null &&
                (recv.resolved.kind == Nk.N_PROGRAM || recv.resolved.kind == Nk.N_MODULE);
            bool ty_recv = recv.kind == Nk.N_EXPR_IDENT && recv.resolved != null &&
                (recv.resolved.kind == Nk.N_DECL_STRUCT || recv.resolved.kind == Nk.N_DECL_TYPE ||
                 recv.resolved.kind == Nk.N_DECL_ENUM || recv.resolved.kind == Nk.N_DECL_UNION);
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
        case Nk.N_EXPR_DEREF:
            return lower_deref(c, e, preferred);
        case Nk.N_EXPR_REF:
            return lower_ref(c, e, preferred);
        case Nk.N_EXPR_INDEX:
            return lower_index(c, e, preferred);
        case Nk.N_EXPR_OFFSETOF:
        {
            // `offset_of(T, field)`: the packed byte offset of the field in the
            // record's slot layout — the same offset rule `base.field` reads.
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
            long s;
            if (e.kind == Nk.N_EXPR_SIZEOF) { s = pfront_constfold::size_of_type(e.type_ann); }
            else { s = pfront_constfold::align_of_type(e.type_ann); }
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
        case Nk.N_EXPR_POISON:
        {
            // An undefined value is any value of its type (spec §14:
            // poison is UB only when USED, and a use admits any result),
            // so it lowers to the zero of its (context) type.
            TyInfo t = ty_unset();
            if (exp != null && exp.set) { t = *exp; }
            else if (e.type_ann != null && ty_from_node(e.type_ann, c, &t) != 0) { t = ty_unset(); }
            return val_lit(0, t, false);
        }
        default:
            char[200] tm;
            snprintf(&tm[0], 200, "expression is not yet lowered to AIR 4: %s", pfront_core::kind_name(e.kind));
            fail(c, e, &tm[0]);
            return val_lit(0, ty_default(), false);
    }
}


// Expression lowering recurses through the AST on the C stack: `lower_val`
// -> `lower_binary` -> `lower_call_args` (a 4 KiB args buffer per frame) ->
// `lower_val`. The parser's MAX_DEPTH (400) admits a 700-deep `|>` chain
// (tests/pfront/fuzz/grammar/s02_0700.pie), which overflowed the C stack and
// died by SIGSEGV without a diagnostic. The nesting budget turns that into a
// located refusal, the same shape as every other AIR 4 gap.
fn Val lower_val(Ctx* c, Node* e, char* preferred, TyInfo* exp) @noinline
{
    if (c.err != null || e == null) { return val_lit(0, ty_default(), false); }
    if (c.nest >= MAX_NEST) { fail(c, e, (char*)"expression nests too deeply for AIR 4"); return val_lit(0, ty_default(), false); }
    c.nest++;
    Val v = lower_val_inner(c, e, preferred, exp);
    c.nest--;
    return v;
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
    // `Meters(d)` / `Circle(r)` / `T(a, b)`: bind the payload names.  For a
    // newtype the value IS the payload; for a payload-enum slot each binder
    // loads the word at its variant field's fixed offset (bind_pat_idents
    // dispatches on the value's type).
    if (c.arity == 1 && pat.kind == Nk.N_PAT_VARIANT)
    {
        Val* pv = lookup_var(c, c.slot_src[0]);
        if (pv != null) { bind_pat_idents(c, pat, *pv); }
        return;
    }
    // `{ x: v }` / `P { x }` over the single parameter's struct or union slot,
    // and `(a, b)` over a tuple parameter.
    if (c.arity == 1 && (pat.kind == Nk.N_PAT_STRUCT || pat.kind == Nk.N_PAT_TUPLE))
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
           fn_decl.children[idx].kind == Nk.N_DECL_TYPEPARAM)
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
        if (pat.kind != Nk.N_PAT_TUPLE || pat.child_count != 0)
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
        Val* pv = lookup_var(c, c.slot_src[0]);
        if (pv == null) { fail(c, clause, (char*)"parameter not bound"); region_pop(c); return; }
        Val pvv = *pv;
        has_test = pat_test(c, pat, pvv, &test);
        if (c.err != null) { region_pop(c); return; }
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
        bind_clause(c, pat);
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
    bind_clause(c, pat);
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

fn void emit_fn(Ctx* c, FnEnt* fe)
{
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
    for (int i = 0; i < fe.arity; i++)
    {
        if (synth[i]) { pnames[i] = c.slot_src[i]; }
        else
        {
            pnames[i] = fresh(c, c.slot_src[i]);
            if (c.err != null) { return; }
        }
    }

    for (int i = 0; i < fe.arity; i++)
    {
        reg_var(c, c.slot_src[i], val_name(pnames[i], fe.param_ty[i]));
    }
    if (c.err != null) { return; }

    // Pride's annotations are advisory. When every clause body disagrees
    // with the declared result type, the body wins: AIR needs the cut and
    // the signature to agree, and the frontend already warned.
    {
        TyInfo body_ty = ty_unset();
        bool disagree = false;
        for (usz ci = 0; ci < fe.decl.child_count && !disagree; ci++)
        {
            Node* cl = fe.decl.children[ci];
            if (cl.kind != Nk.N_CLAUSE || cl.child_count < 1) { continue; }
            TyInfo t = infer_ty(c, cl.children[cl.child_count - 1]);
            if (!t.set) { continue; }
            if (!body_ty.set) { body_ty = t; }
            else if (!same(&body_ty.air[0], &t.air[0])) { disagree = true; }
        }
        Node* fblk = fn_block_body(fe.decl);
        if (fblk != null && !body_ty.set)
        {
            // parameter-list form: the block is the whole body.
            TyInfo t = infer_ty(c, fblk);
            if (t.set) { body_ty = t; }
        }
        if (body_ty.set && !disagree && fe.res.set && !same(&body_ty.air[0], &fe.res.air[0]))
        {
            fe.res = body_ty;
            c.res = body_ty;
        }
    }

    emit_s(c, "  ");
    if (fe.pub) { emit_s(c, "pub "); }
    emit_s(c, "def @");
    emit_s(c, fe.name);
    emit_s(c, "(");
    for (int i = 0; i < fe.arity; i++)
    {
        if (i > 0) { emit_s(c, ", "); }
        emit_s(c, "%");
        emit_s(c, pnames[i]);
        emit_s(c, ": ");
        emit_s(c, &fe.param_ty[i].air[0]);
    }
    emit_s(c, ") -> ");
    emit_s(c, &fe.res.air[0]);
    emit_s(c, " as ^done {\n");
    c.depth = 1;

    region_push(c);
    {
        Node* fblk = fn_block_body(fe.decl);
        if (fblk != null) { emit_block(c, fblk, dest_done(), true); }
        else { emit_clauses(c, fe.decl, 0, dest_done()); }
    }
    region_pop(c);
    if (c.err != null) { return; }

    c.depth = 0;
    emit_s(c, "  }\n");
}

// Registers one function declaration into fns[count]. Returns the new
// count, or -1 with c.err set. Shared by the entry module's top-level scan
// and by imported callees discovered lazily through resolved identifiers.
fn bool decl_is_generic(Node* ch)
{
    if (ch == null) { return false; }
    for (usz i = 0; i < ch.child_count; i++)
    {
        if (ch.children[i] != null && ch.children[i].kind == Nk.N_DECL_TYPEPARAM) { return true; }
    }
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
    char[MAX_TPS][16] bname;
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
                fail(c, call, (char*)"unsupported generic parameter shape (only plain type parameters are lowered)");
                return null;
            }
            continue;
        }
        char* tnm = c.names.text(pt.name_id);
        if (tnm == null) { fail(c, decl, (char*)"unnamed generic parameter"); return null; }
        TyInfo at;
        if (i < nargs) { at = infer_ty(c, call.children[i + arg0]); }
        else { at = ty_unset(); }
        if (!at.set)
        {
            if (i == 0 && exp != null && exp.set) { at = *exp; }
            else { at = ty_default(); }
        }
        int bi = -1;
        for (int k = 0; k < nb; k++)
        {
            if (same(&bname[k][0], tnm)) { bi = k; break; }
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
    else if (type_mentions_typaram(constr, decl))
    {
        fail(c, call, (char*)"cannot infer generic parameter from the call");
        return null;
    }
    else
    {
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
        if (cl.kind == Nk.N_DECL_TYPEPARAM) { continue; }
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
    fe.res = res;
    fe.arity = arity;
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

// An `#extern("sym")` / `#[extern("sym")]` binding is an FFI declaration, not
// a definition: AIR 4 has no extern form, so the declaration itself is not
// emitted (a call to it is refused at the call site).
fn bool decl_is_extern(Node* d)
{
    if (d == null) { return false; }
    if (d.kind == Nk.N_DECL_EXTERN_FN) { return true; }
    if ((d.flags & pfront_core::NF_EXTERN) != 0) { return true; }
    usz esl = 0;
    if (pfront_core::ext_sym_of(d, &esl) != null) { return true; }
    char* nm; usz nl; char* arg; usz al; bool isstr;
    for (usz k = 0; pfront_core::attr_at(d, k, &nm, &nl, &arg, &al, &isstr); k++)
    {
        if (nl == 6 && nm[0] == 'e' && nm[1] == 'x' && nm[2] == 't' && nm[3] == 'e' &&
            nm[4] == 'r' && nm[5] == 'n') { return true; }
    }
    return false;
}

fn int register_fn(Ctx* c, Node* ch, FnEnt* fns, int count)
{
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
    // An `#extern` declaration is an FFI binding, not a definition: it has
    // no clauses and AIR 4 has no extern form, so it is not emitted.  A file
    // that only declares externs still lowers; a call to one is refused at
    // the call site below.
    if (decl_is_extern(ch)) { return count; }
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
            // `fn f() -> R { ... }` has no parameter children at all.
            if (!param_list && fn_block_body(ch) != null) { param_list = true; }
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
            if (fn_block_body(ch) == null) { fail(c, ch, (char*)"function has no clauses"); return -1; }
            arity = 0;
            for (usz pi = 0; pi < ch.child_count; pi++)
            {
                Node* pc = ch.children[pi];
                if (pc == null || pc.kind != Nk.N_DECL_PARAM) { continue; }
                if ((pc.flags & pfront_core::NF_VARIADIC) != 0)
                {
                    fail(c, pc, (char*)"unsupported parameter type list");
                    return -1;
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
                    snprintf(&tm[0], 240, "parameter type is not representable in AIR 4: %s", &td[0]);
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
            if (fp != null && fp.kind == Nk.N_PAT_TUPLE)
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
        if (ch.child_count == 0) { fail(c, ch, (char*)"function has no clauses"); return -1; }
        for (usz ci = 0; ci < ch.child_count; ci++)
        {
            Node* cl = ch.children[ci];
            if (cl.kind != Nk.N_CLAUSE || !(cl.child_count == 1 || cl.child_count == 2 ||
                (cl.child_count == 3 && cl.children[1].kind == Nk.N_GUARD)))
            {
                fail(c, cl, (char*)"unsupported clause shape");
                return -1;
            }
        }
        }
        fns[count].decl = ch;
        fns[count].name = nm;
        fns[count].pub = (ch.flags & pfront_core::NF_PUB) != 0;
        fns[count].res = res;
        fns[count].arity = arity;
        for (int k = 0; k < arity; k++)
        {
            fns[count].param_ty[k] = ptys[k];
            fns[count].param_src[k] = null;
        }
        count++;
    return count;
}

fn int scan_program(Ctx* c, Node* root, FnEnt* fns)
{
    int count = 0;
    for (usz i = 0; i < root.child_count; i++)
    {
        Node* ch = root.children[i];
        if (ch.kind == Nk.N_MODULE || ch.kind == Nk.N_USE ||
            ch.kind == Nk.N_USE_ITEM || ch.kind == Nk.N_DOC) { continue; }
        if (ch.kind != Nk.N_DECL_FN)
        {
            // const / static / type / extern declarations carry no AIR 4
            // construct of their own: their values are already folded into
            // function bodies by lowering time, so they are skipped.
            continue;
        }
        int nc = register_fn(c, ch, fns, count);
        if (nc < 0) { return -1; }
        count = nc;
    }
    return count;
}

// ── software helpers for the operations AIR's kernel lacks ─────────────────
// AIR 4's core has only add/sub/mul/eq/ult. Divisions, remainder, bitwise
// operations and variable shifts lower to generated helper functions built
// from that kernel (repeated subtraction / bit iteration), emitted once per
// width on demand.

const int HLP_UDIV = 0;
const int HLP_UMOD = 1;
const int HLP_SDIV = 2;
const int HLP_SMOD = 3;
const int HLP_AND  = 4;
const int HLP_OR   = 5;
const int HLP_XOR  = 6;
const int HLP_SHL  = 7;
const int HLP_SHRU = 8;
const int HLP_SHRS = 9;
const int HLP_KINDS = 10;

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
        case HLP_AND:  return (char*)"and";
        case HLP_OR:   return (char*)"or";
        case HLP_XOR:  return (char*)"xor";
        case HLP_SHL:  return (char*)"shl";
        case HLP_SHRU: return (char*)"shru";
        default:       return (char*)"shrs";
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
    if (kind == HLP_AND || kind == HLP_OR || kind == HLP_XOR)
    {
        c.hlp_mask = c.hlp_mask | (1UL << (HLP_UMOD * 4 + w));
        c.hlp_mask = c.hlp_mask | (1UL << (HLP_UDIV * 4 + w));
    }
    hlp_name(out, cap, kind, w);
    return out;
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
        if (!is_signed && is_div)
        {
            snprintf(&b[0], 160, "    join ^k(%%q: %s, %%r: %s) {", &ty_s[0], &ty_s[0]);
            hlps(c, &b[0]);
            hlps(c, "      let %lt = ult(%r, %b);");
            hlps(c, "      if %lt {");
            hlps(c, "        \xe2\x9f\xa8 %q | ^done\xe2\x9f\xa9");
            hlps(c, "      } else {");
            snprintf(&b[0], 160, "        let %%nq = add(%%q, %s);", &one_s[0]);
            hlps(c, &b[0]);
            hlps(c, "        let %nr = sub(%r, %b);");
            hlps(c, "        jump ^k(%nq, %nr);");
            hlps(c, "      }");
            hlps(c, "    } in {");
            snprintf(&b[0], 160, "      jump ^k(%s, %%a);", &zero_s[0]);
            hlps(c, &b[0]);
            hlps(c, "    }");
        }
        else if (!is_signed)
        {
            snprintf(&b[0], 160, "    join ^k(%%r: %s) {", &ty_s[0]);
            hlps(c, &b[0]);
            hlps(c, "      let %lt = ult(%r, %b);");
            hlps(c, "      if %lt {");
            hlps(c, "        \xe2\x9f\xa8 %r | ^done\xe2\x9f\xa9");
            hlps(c, "      } else {");
            hlps(c, "        let %nr = sub(%r, %b);");
            hlps(c, "        jump ^k(%nr);");
            hlps(c, "      }");
            hlps(c, "    } in {");
            hlps(c, "      jump ^k(%a);");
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

    if (kind == HLP_AND || kind == HLP_OR || kind == HLP_XOR)
    {
        snprintf(&b[0], 160, "    join ^k(%%x: %s, %%y: %s, %%acc: %s, %%p: %s) {", &ty_s[0], &ty_s[0], &ty_s[0], &ty_s[0]);
        hlps(c, &b[0]);
        snprintf(&b[0], 160, "      let %%pz = eq(%%p, %s);", &zero_s[0]);
        hlps(c, &b[0]);
        hlps(c, "      if %pz {");
        hlps(c, "        \xe2\x9f\xa8 %acc | ^done\xe2\x9f\xa9");
        hlps(c, "      } else {");
        snprintf(&b[0], 160, "        let %%xm = call @%s(%%x, %s);", &umodn[0], &two_s[0]);
        hlps(c, &b[0]);
        snprintf(&b[0], 160, "        let %%ym = call @%s(%%y, %s);", &umodn[0], &two_s[0]);
        hlps(c, &b[0]);
        snprintf(&b[0], 160, "        let %%xd = call @%s(%%x, %s);", &udivn[0], &two_s[0]);
        hlps(c, &b[0]);
        snprintf(&b[0], 160, "        let %%yd = call @%s(%%y, %s);", &udivn[0], &two_s[0]);
        hlps(c, &b[0]);
        if (kind == HLP_AND)
        {
            hlps(c, "        let %bit = mul(%xm, %ym);");
        }
        else if (kind == HLP_OR)
        {
            hlps(c, "        let %xy = mul(%xm, %ym);");
            snprintf(&b[0], 160, "        let %%xr = add(%%xm, %%ym);\n        let %%bit = sub(%%xr, %%xy);"); hlps(c, &b[0]);
        }
        else
        {
            hlps(c, "        let %xy = mul(%xm, %ym);");
            snprintf(&b[0], 160, "        let %%xy2 = mul(%%xy, %s);", &two_s[0]);
            hlps(c, &b[0]);
            snprintf(&b[0], 160, "        let %%xr = add(%%xm, %%ym);\n        let %%bit = sub(%%xr, %%xy2);"); hlps(c, &b[0]);
        }
        hlps(c, "        let %bp = mul(%bit, %p);");
        hlps(c, "        let %na = add(%acc, %bp);");
        snprintf(&b[0], 160, "        let %%np = mul(%%p, %s);", &two_s[0]);
        hlps(c, &b[0]);
        hlps(c, "        jump ^k(%xd, %yd, %na, %np);");
        hlps(c, "      }");
        hlps(c, "    } in {");
        snprintf(&b[0], 160, "      jump ^k(%%a, %%b, %s, %s);", &zero_s[0], &one_s[0]);
        hlps(c, &b[0]);
        hlps(c, "    }");
        hlps(c, "}");
        return;
    }

    if (kind == HLP_SHL || kind == HLP_SHRU || kind == HLP_SHRS)
    {
        snprintf(&b[0], 160, "    join ^k(%%r: %s, %%i: %s) {", &ty_s[0], &ty_s[0]);
        hlps(c, &b[0]);
        hlps(c, "      let %lt = ult(%i, %b);");
        hlps(c, "      if %lt {");
        if (kind == HLP_SHL)
        {
            hlps(c, "        let %nr = add(%r, %r);");
        }
        else
        {
            char[64] dvn;
            hlp_name(&dvn[0], 64, kind == HLP_SHRU ? HLP_UDIV : HLP_SDIV, widx);
            snprintf(&b[0], 160, "        let %%nr = call @%s(%%r, %s);", &dvn[0], &two_s[0]);
            hlps(c, &b[0]);
        }
        snprintf(&b[0], 160, "        let %%ni = add(%%i, %s);", &one_s[0]);
        hlps(c, &b[0]);
        hlps(c, "        jump ^k(%nr, %ni);");
        hlps(c, "      } else {");
        hlps(c, "        \xe2\x9f\xa8 %r | ^done\xe2\x9f\xa9");
        hlps(c, "      }");
        hlps(c, "    } in {");
        snprintf(&b[0], 160, "      jump ^k(%%a, %s);", &zero_s[0]);
        hlps(c, &b[0]);
        hlps(c, "    }");
        hlps(c, "}");
        return;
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

fn int emit(Node* root, pfront_core::Interner* names, char* source_path, char* output_path)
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
    c.src_path = source_path;
    c.depth = 0;
    c.err = null;
    c.err_at = null;
    c.terminated = false;

    FnEnt[MAX_FNS] fns;
    int n = scan_program(c, root, &fns[0]);
    if (n < 0 || c.err != null)
    {
        Node* at = c.err_at != null ? c.err_at : root;
        printf("air4: %s:%d:%d: AIR 4 lowering: %s; no AIR 4 file written\n",
               source_path, at.line, at.col, c.err != null ? c.err : (char*)"unsupported source");
        if (output_path != null) { (void)remove(output_path); }
        free(c);
        return 1;
    }
    c.fns = &fns[0];
    c.fn_n = n;

    buf_init(&c.out);
    c.cur = &c.out;
    emit_s(c, "air 4.0;\nmodule @Pfront {\n");
    for (int i = 0; i < c.fn_n && c.err == null; i++) { emit_fn(c, &c.fns[i]); }
    if (c.err == null) { emit_helpers(c); emit_s(c, "}\n"); }
    if (c.err != null)
    {
        Node* at = c.err_at != null ? c.err_at : root;
        printf("air4: %s:%d:%d: AIR 4 lowering: %s; no AIR 4 file written\n",
               source_path, at.line, at.col, c.err);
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
