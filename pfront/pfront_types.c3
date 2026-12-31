// ============================================================================
// pfront_types.c3 — type representation, unification, inference (part 8)
// ----------------------------------------------------------------------------
// The front end had `type_slot` on every node and nothing to put in it. This
// module supplies the missing half: a real type universe with structural
// identity, Hindley-Milner style unification over a union-find substitution,
// and a bidirectional checker that fills `type_slot`.
//
// Design points that matter:
//
//   * TYPES ARE INTERNED. Structural identity means `(i64, i64) -> bool` built
//     in two places is one TypeId, so equality is an integer compare and the
//     occurs check is cheap. This is what keeps inference near-linear.
//
//   * UNION-FIND WITH PATH COMPRESSION for type variables. Naive substitution
//     lists degrade to quadratic on long chains; the stdlib has functions with
//     dozens of intermediate bindings, so this is not academic.
//
//   * OCCURS CHECK. Without it `t = t -> u` builds a cyclic type and every
//     later traversal hangs. It is the difference between a compiler that
//     reports an error and one that never terminates.
//
//   * LEVEL-BASED GENERALISATION (Rémy's algorithm). Rather than scanning the
//     whole environment for free variables at every `let`, each variable
//     carries the binding level at which it was created; a variable is
//     generalisable exactly when its level exceeds the current one. O(1)
//     instead of O(env).
//
//   * INTEGER LITERAL DEFAULTING. `0` is polymorphic until context fixes it;
//     unresolved numeric variables default to i64 at the end, like Rust/OCaml.
//
//   * SET TYPES ARE FIRST-CLASS TypeIds. Union/intersection/negation survive
//     mapping instead of degrading to their first source operand. Bounded
//     subtype, overlap, emptiness, and join operations feed bidirectional
//     inference; unresolved cases remain conservative.
// ============================================================================

module pfront_types;



import pfront_lex;
import pfront_typetrail;
import pfront_core;

alias Tk   = pfront_lex::TokenType;
alias Node = pfront_core::PNode;
alias Nk   = pfront_core::NodeKind;

extern fn void* malloc(usz size);
extern fn void* calloc(usz count, usz size);
extern fn void  free(void* ptr);
extern fn int   printf(char* fmt, ...);

const usz MAX_TYPES      = 65536;
const usz MAX_TYPARAM_VARS = 256;
// Wide enough for a TY_RECORD to carry 80 (label, type) field pairs in-node:
// the widest struct in the corpus has 70 fields (101_records_wide), the
// widest stdlib struct 30 (Statx). TypeTable must be able to represent every
// record TypeStore could, or the record certificate's materialization would
// silently truncate. Nodes are 4x larger now; the table stays heap-allocated.
const usz MAX_TYPE_ARGS  = 160;
const usz TYPE_HASH_SIZE = 16384;
const int NO_TYPE        = 0;
// Declared as builtin TYPES by the resolver, but compile-time-only or an alias
// with no representation of its own. Each gets a synthetic declaration so the
// type is a NAMED type rather than an unconstrained variable.
const usz OPAQUE_DECL_COUNT = 3;
const int OPAQUE_REWRITE    = 0;
const int OPAQUE_RULE       = 1;
const int OPAQUE_RUNE       = 2;

// ── Type universe ───────────────────────────────────────────────────────────
enum TyKind : int
{
    TY_ERROR,        // propagates without cascading further diagnostics
    TY_UNIT,
    TY_BOOL,
    TY_INT,          // width + signedness in `bits` / `is_signed`
    TY_FLOAT,
    TY_CHAR,
    TY_STRING,
    TY_PTR,
    TY_REF,
    TY_SLICE,
    TY_ARRAY,        // elem + fixed length
    TY_TUPLE,
    TY_FN,
    TY_NAMED,        // struct / enum / newtype, identified by its decl
    TY_VAR,          // unification variable
    TY_NEVER,        // uninhabited: the type of `unreachable`
    TY_TOP,          // all values: the type-level identity for intersection
    TY_UNION,
    TY_INTERSECT,
    TY_NEGATION,
    /*
     CMTT modal necessity: `□ τ` / `code τ` (stage in `length`).
     `args[0]` is the payload τ — the type produced when the code value
     is evaluated or run. A box `box[Γ] e` has type `□_{Γ}^{L} τ`, whose
     payload captures the environment Γ through the free variables of e.
     `TY_CODE` is deliberately a first-class type node so `infer` can
     synthesise it for `<e>` / `quote e` and `subtype` can relate code
     types covariantly in their payload.
    */
    TY_CODE,
    TY_OPTION,       // the optional type `t?`; args[0] is the payload
    TY_MU,           // a recursive type μx.t; args[0] is the body
    TY_MUVAR,        // a de Bruijn recursion variable inside a μ body (theory_mu); index in length
    TY_RECORD,       // a structural record atom; rows[] holds the fields
}

// A type node. `args` indexes back into the table, so the whole universe is a
// flat array — no pointer chasing, and TypeId is stable across reallocation.
// Effect rows (Phase 2 item 1). A written row `! [IO, Alloc, ..r]` is interned
// once per distinct content; a function type names its row by a 1-based index
// into `TypeTable.eff_rows` (0 = no row written). Labels are sorted by name id,
// so one set written in two orders is one row. `! []` (an explicit empty row)
// is a row, distinct from no row at all.
const usz MAX_EFF_ROWS   = 1024;
const usz MAX_EFF_LABELS = 16;

struct EffRow
{
    uint[MAX_EFF_LABELS] labels;
    usz  count;
    bool open;     // the row ends in a tail variable (`..r`)
}

struct TyNode
{
    TyKind kind;
    int    bits;         // integer/float width
    bool   is_signed;
    bool   is_mut;       // for ptr/ref
    ulong  length;       // array length
    Node*  decl;         // TY_NAMED: the declaration
    uint   name_id;
    int[MAX_TYPE_ARGS] args;
    usz    arg_count;
    int    eff;          // TY_FN: 1-based index into eff_rows, 0 = no row written

    // TY_VAR only.
    int    link;         // union-find parent (NO_TYPE if this is a root)
    int    level;        // binding level, for generalisation
    bool   is_numeric;   // constrained to integers (literal defaulting)
    bool   is_int_lit;   // came from an unsuffixed integer literal: never a float
    bool   is_tparam;    // a generic type parameter (`T` in `fn f<T>`) mapped here
    uint   var_id;
}

struct TypeTable
{
    TyNode[MAX_TYPES] nodes;
    usz               count;

    // Structural hash-consing buckets.
    int[TYPE_HASH_SIZE] buckets;

    // Interned effect rows (see EffRow).
    EffRow[MAX_EFF_ROWS] eff_rows;
    usz                  eff_count;
    int[MAX_TYPES]      next_in_bucket;

    // Cached primitives.
    int t_error;
    int t_unit;
    int t_bool;
    int t_char;
    int t_string;
    int t_never;
    int t_top;
    // The type `null` names: the null pointer, i.e. ptr(never) -- a pointer
    // that contains no addressable value. `null` is registered as a builtin
    // TYPE in the resolver (spec 13.1: `T ∩ ¬null`), but primitive_of never
    // mapped it, so `T ∩ ¬null` became `T ∩ ¬?t` and nothing could prove
    // disjointness. ptr(never) needs no new TyKind: TY_PTR, TY_NEVER,
    // disjoint and subtype all already handle it correctly.
    int t_null;
    int t_i8; int t_i16; int t_i32; int t_i64;
    int t_u8; int t_u16; int t_u32; int t_u64;
    int t_i128; int t_u128;
    /*
     Names the resolver declares as builtin TYPES but that denote
     compile-time-only things with no runtime representation: Rewrite, Rule
     (spec 16) and rune (a u32 codepoint, intended as an alias).

     Mapping them to a fresh unification variable made them WILDCARDS:
     `let r : Rewrite = 42` was accepted with ZERO mismatches, and nothing
     could prove disjointness against them. They get a synthetic declaration so
     TY_NAMED can name them -- `decl` is never null for a named type, which four
     other modules rely on -- while staying distinct from every concrete type,
     so `Rewrite` no longer accepts an i64.

     Storage is a calloc'd table, created on first use and never freed: exactly
     one such table exists per process, and it is the same lifetime as the
     interned type universe that points into it. DO NOT use a stack frame here;
     the whole point of this bug class is that a buffer died while a type still
     pointed at it.
    */
    Node* opaque_decls;   // OPAQUE_DECL_COUNT entries, or null until first use
    int t_f32; int t_f64;

    /*
     The undo log, when one is attached. pfront_typetrail.c3 records the writes
     below so a failed or speculative unification can be rewound; without it the
     table only moves forward, which leaves a type bound by an obligation that
     was REPORTED AS FAILED. Null means no trail is attached and nothing is
     recorded -- the table stays usable, it just cannot be rolled back.
    */
    void* trail;

    uint next_var_id;
    int  current_level;
    usz  vars_created;
    usz  unifications;
    usz  occurs_failures;
}

fn uint ty_hash(TyKind k, int bits, bool sg, ulong len, Node* decl, int* args, usz n, int eff)
{
    uint h = 2166136261u;
    h = (h ^ (uint)(int)k) * 16777619u;
    h = (h ^ (uint)bits) * 16777619u;
    h = (h ^ (sg ? 1u : 0u)) * 16777619u;
    h = (h ^ (uint)(len & 0xFFFFFFFFu)) * 16777619u;
    h = (h ^ (uint)((ulong)decl & 0xFFFFFFFFu)) * 16777619u;
    for (usz i = 0; i < n; i++) { h = (h ^ (uint)args[i]) * 16777619u; }
    h = (h ^ (uint)eff) * 16777619u;
    return h;
}

fn void TypeTable.init(TypeTable* t)
{
    t.count = 1;              // index 0 is reserved as "no type"
    t.eff_count = 0;
    for (usz i = 0; i < TYPE_HASH_SIZE; i++) { t.buckets[i] = 0; }
    t.next_var_id = 1;
    t.current_level = 0;
    t.vars_created = 0;
    t.unifications = 0;
    t.occurs_failures = 0;

    t.t_error  = t.mk_simple(TyKind.TY_ERROR);
    t.t_unit   = t.mk_simple(TyKind.TY_UNIT);
    t.t_bool   = t.mk_simple(TyKind.TY_BOOL);
    t.t_char   = t.mk_simple(TyKind.TY_CHAR);
    t.t_string = t.mk_simple(TyKind.TY_STRING);
    t.t_never  = t.mk_simple(TyKind.TY_NEVER);
    t.t_top    = t.mk_simple(TyKind.TY_TOP);
    t.t_null   = t.mk_ptr(t.t_never, false);   // the null pointer: no addressable value
    t.t_i8  = t.mk_int(8, true);   t.t_u8  = t.mk_int(8, false);
    t.t_i16 = t.mk_int(16, true);  t.t_u16 = t.mk_int(16, false);
    t.t_i32 = t.mk_int(32, true);  t.t_u32 = t.mk_int(32, false);
    t.t_i64 = t.mk_int(64, true);  t.t_u64 = t.mk_int(64, false);
    t.t_i128 = t.mk_int(128, true); t.t_u128 = t.mk_int(128, false);
    t.opaque_decls = null;   // allocated on first use by TypeTable.opaque_decl
    t.t_f32 = t.mk_float(32);      t.t_f64 = t.mk_float(64);
}

// Hash-cons: return an existing structurally identical type, or append one.
fn int TypeTable.intern(TypeTable* t, TyKind k, int bits, bool sg, bool mut_,
                        ulong len, Node* decl, uint name_id, int* args, usz n)
{
    return t.intern_eff(k, bits, sg, mut_, len, decl, name_id, args, n, 0);
}

fn int TypeTable.intern_eff(TypeTable* t, TyKind k, int bits, bool sg, bool mut_,
                            ulong len, Node* decl, uint name_id, int* args, usz n, int eff)
{
    uint h = ty_hash(k, bits, sg, len, decl, args, n, eff);
    usz b = (usz)(h & (uint)(TYPE_HASH_SIZE - 1));
    int cur = t.buckets[b];
    while (cur != 0)
    {
        TyNode* c = &t.nodes[cur];
        if (c.kind == k && c.bits == bits && c.is_signed == sg && c.is_mut == mut_
            && c.length == len && c.decl == decl && c.arg_count == n && c.eff == eff)
        {
            bool same = true;
            for (usz i = 0; i < n; i++) { if (c.args[i] != args[i]) { same = false; break; } }
            if (same) { return cur; }
        }
        cur = t.next_in_bucket[cur];
    }
    if (t.count >= MAX_TYPES) { return t.t_error; }
    int id = (int)t.count;
    t.count = t.count + 1;
    TyNode* nn = &t.nodes[id];
    nn.kind = k;
    nn.bits = bits;
    nn.is_signed = sg;
    nn.is_mut = mut_;
    nn.length = len;
    nn.decl = decl;
    nn.name_id = name_id;
    nn.arg_count = n < MAX_TYPE_ARGS ? n : MAX_TYPE_ARGS;
    for (usz i = 0; i < nn.arg_count; i++) { nn.args[i] = args[i]; }
    nn.link = NO_TYPE;
    nn.eff = eff;
    nn.level = 0;
    nn.is_numeric = false;
    nn.is_int_lit = false;
    nn.is_tparam = false;
    nn.var_id = 0;
    t.next_in_bucket[id] = t.buckets[b];
    t.buckets[b] = id;
    return id;
}

fn int TypeTable.mk_simple(TypeTable* t, TyKind k)
{
    return t.intern(k, 0, false, false, 0, null, 0, null, 0);
}

fn int TypeTable.mk_int(TypeTable* t, int bits, bool sg)
{
    return t.intern(TyKind.TY_INT, bits, sg, false, 0, null, 0, null, 0);
}

fn int TypeTable.mk_float(TypeTable* t, int bits)
{
    return t.intern(TyKind.TY_FLOAT, bits, true, false, 0, null, 0, null, 0);
}

fn int TypeTable.mk_ptr(TypeTable* t, int inner, bool mut_)
{
    int[1] a;
    a[0] = inner;
    return t.intern(TyKind.TY_PTR, 0, false, mut_, 0, null, 0, &a[0], 1);
}

fn int TypeTable.mk_ref(TypeTable* t, int inner, bool mut_)
{
    int[1] a;
    a[0] = inner;
    return t.intern(TyKind.TY_REF, 0, false, mut_, 0, null, 0, &a[0], 1);
}

fn int TypeTable.mk_slice(TypeTable* t, int inner)
{
    int[1] a;
    a[0] = inner;
    return t.intern(TyKind.TY_SLICE, 0, false, false, 0, null, 0, &a[0], 1);
}

fn int TypeTable.mk_array(TypeTable* t, int inner, ulong len)
{
    int[1] a;
    a[0] = inner;
    return t.intern(TyKind.TY_ARRAY, 0, false, false, len, null, 0, &a[0], 1);
}

fn int TypeTable.mk_tuple(TypeTable* t, int* elems, usz n)
{
    if (n == 0) { return t.t_unit; }
    return t.intern(TyKind.TY_TUPLE, 0, false, false, 0, null, 0, elems, n);
}

// Function type: args[0..n-1] are parameters, args[n] is the result.
fn int TypeTable.mk_fn(TypeTable* t, int* params, usz n, int ret)
{
    return t.mk_fn_eff(params, n, ret, 0);
}

// A function type with its written effect row (0 = none). See EffRow.
fn int TypeTable.mk_fn_eff(TypeTable* t, int* params, usz n, int ret, int eff)
{
    int[MAX_TYPE_ARGS] a;
    usz k = 0;
    for (usz i = 0; i < n && k + 1 < MAX_TYPE_ARGS; i++) { a[k] = params[i]; k = k + 1; }
    a[k] = ret;
    k = k + 1;
    return t.intern_eff(TyKind.TY_FN, 0, false, false, 0, null, 0, &a[0], k, eff);
}

// Interns an effect row: labels in any order, `open` for a `..r` tail. Returns
// the 1-based index, or 0 when the row cannot be represented (more than
// MAX_EFF_LABELS labels, or the table is full). 0 is NOT a pure row: it means
// the row is unknown to the type table, and a later consumer must not read it
// as `! []`.
fn int TypeTable.intern_row(TypeTable* t, uint* labels, usz n, bool open)
{
    if (n > MAX_EFF_LABELS) { return 0; }
    uint[MAX_EFF_LABELS] s;
    for (usz i = 0; i < n; i++) { s[i] = labels[i]; }
    for (usz i = 1; i < n; i++)
    {
        uint key = s[i];
        usz j = i;
        while (j > 0 && s[j - 1] > key)
        {
            s[j] = s[j - 1];
            j = j - 1;
        }
        s[j] = key;
    }
    usz m = 0;
    for (usz i = 0; i < n; i++)
    {
        if (m == 0 || s[m - 1] != s[i]) { s[m] = s[i]; m = m + 1; }
    }
    for (usz r = 0; r < t.eff_count; r++)
    {
        EffRow* e = &t.eff_rows[r];
        if (e.count != m || e.open != open) { continue; }
        bool same = true;
        for (usz i = 0; i < m; i++) { if (e.labels[i] != s[i]) { same = false; break; } }
        if (same) { return (int)(r + 1); }
    }
    if (t.eff_count >= MAX_EFF_ROWS) { return 0; }
    EffRow* ne = &t.eff_rows[t.eff_count];
    ne.count = m;
    ne.open = open;
    for (usz i = 0; i < m; i++) { ne.labels[i] = s[i]; }
    t.eff_count = t.eff_count + 1;
    return (int)t.eff_count;
}

// Effect-row flow (Phase 2 item 1, slice 2). A function VALUE whose row performs
// an effect the EXPECTED function type does not list is an escape: the value
// was written to perform effects its consumer was promised it would not. This is
// the check that unification cannot make, because unify ignores `eff` (a row is
// identity on the function node, not part of its shape), so it runs only where
// two function types have already been matched by shape.
//
// Decided only when both rows are written and closed. A row that is absent (0)
// is unknown, not `! []`. An open row (`..r`) can absorb or perform anything, so
// containment is not decidable there and the check says nothing. Only the top
// level of the function type is compared; nested function types are not.
fn bool TypeTable.row_escapes(TypeTable* t, int actual, int expected)
{
    int a = t.find(actual);
    int e = t.find(expected);
    if (t.nodes[a].kind != TyKind.TY_FN || t.nodes[e].kind != TyKind.TY_FN) { return false; }
    if (t.nodes[a].arg_count != t.nodes[e].arg_count) { return false; }
    int ra = t.nodes[a].eff;
    int re = t.nodes[e].eff;
    if (ra <= 0 || re <= 0) { return false; }
    if ((usz)ra > t.eff_count || (usz)re > t.eff_count) { return false; }
    EffRow* have = &t.eff_rows[ra - 1];
    EffRow* need = &t.eff_rows[re - 1];
    if (have.open || need.open) { return false; }
    for (usz i = 0; i < have.count; i++)
    {
        bool listed = false;
        for (usz j = 0; j < need.count; j++)
        {
            if (need.labels[j] == have.labels[i]) { listed = true; break; }
        }
        if (!listed) { return true; }
    }
    return false;
}

// The effect row a written N_TY_EFFECT_ROW node names, interned. This is the
// one place a row's labels are read from the AST: the function-type mapper and
// the declaration typing both call it, so a row cannot mean one thing in a
// type and another on its declaration. Labels are name ids; `..r` is the open
// tail. Returns 0 when the row cannot be represented (see intern_row).
// Domain children of an N_TY_FN: its siblings other than the return constraint
// and the effect row.
fn usz fn_domain_count(Node* ty)
{
    usz n = 0;
    for (usz i = 0; i < ty.child_count; i++)
    {
        Node* c = ty.children[i];
        if (c == null || c.kind == Nk.N_TY_CONSTRAINT || c.kind == Nk.N_TY_EFFECT_ROW) { continue; }
        n = n + 1;
    }
    return n;
}

fn int TypeTable.row_of_node(TypeTable* t, Node* row)
{
    uint[MAX_EFF_LABELS] labs;
    usz nl = 0;
    bool tail = false;
    bool over = false;
    for (usz k = 0; k < row.child_count; k++)
    {
        Node* el = row.children[k];
        if (el == null || el.kind != Nk.N_TY_EFFECT_ELEM) { continue; }
        if (el.p.aux == 1) { tail = true; continue; }
        if (nl >= MAX_EFF_LABELS) { over = true; break; }
        labs[nl] = el.name_id;
        nl = nl + 1;
    }
    // A bare `..` (an anonymous open tail) sets the flag WITHOUT adding a
    // tail element, so the flag — not the element — is what marks the row
    // open. Reading only the element made `! [IO, ..]` a closed row, and the
    // signature check then rejected a body performing exactly the effects the
    // author left open.
    if ((row.flags & pfront_core::NF_OPEN_ROW) != 0) { tail = true; }
    return t.intern_row(&labs[0], over ? MAX_EFF_LABELS + 1 : nl, tail);
}

// Modal code type `□^stage τ`. `stage` lives in `length` because `bits`
// is reserved for integer/float widths in the hash-consing key and both
// fields participate in equality; using `length` keeps stage distinct
// from any scalar width.
fn int TypeTable.mk_code(TypeTable* t, int payload, int stage)
{
    int[1] a;
    a[0] = payload;
    return t.intern(TyKind.TY_CODE, 0, false, false, (ulong)stage, null, 0, &a[0], 1);
}

fn int TypeTable.mk_named(TypeTable* t, Node* decl, uint name_id)
{
    return t.intern(TyKind.TY_NAMED, 0, false, false, 0, decl, name_id, null, 0);
}

// Optional types, Stage 2 of the TypeTable subtype plan. `t?` carries its
// payload in `args[0]`; the engine's `TypeStore.mk_option` is unary too.
fn int TypeTable.mk_option(TypeTable* t, int payload)
{
    int[1] a;
    a[0] = payload;
    return t.intern(TyKind.TY_OPTION, 0, false, false, 0, null, 0, &a[0], 1);
}

// Recursive types, Stage 2. `μx.t` carries its body in `args[0]`; `length`
// records the bind depth so distinct binders do not hash-cons together.
// The subtype engine treats μ and μ-variables as opaque atoms (see
// theory_subtype_tt.c3), so no folding happens here.
fn int TypeTable.mk_mu(TypeTable* t, int body, ulong bind_depth)
{
    int[1] a;
    a[0] = body;
    return t.intern(TyKind.TY_MU, 0, false, false, bind_depth, null, 0, &a[0], 1);
}

// A de Bruijn recursion variable inside a μ body: index `idx` counts binders
// from the occurrence outward (0 = innermost). Interned by index alone, which
// is sound for de Bruijn terms -- a node's indices are relative to its own
// binders, so two syntactically equal fragments are the same template where
// they are shared. These nodes are theory_mu's working syntax: they never
// enter solver queries or diagnostics, and the flat relation answers only
// identity for them (see the subtype/disjoint cases below).
fn int TypeTable.mk_muv(TypeTable* t, int idx)
{
    return t.intern(TyKind.TY_MUVAR, 0, false, false, (ulong)(idx < 0 ? 0 : idx), null, 0, null, 0);
}

// Structural record atoms, Stage 2. A record's fields are stored as
// `(label, type)` pairs in `args`: `args[2i]` is the label's name id and
// `args[2i+1]` the field's type. Fields are sorted by label and duplicate
// labels keep the FIRST type written, mirroring the engine's
// `TypeStore.mk_record`; two records written in different field orders
// therefore hash-cons to one node. `count` is capped at MAX_TYPE_ARGS/2
// (80 fields) by the args array.
fn int TypeTable.mk_record(TypeTable* t, int* labels, int* types, usz count)
{
    usz cap = MAX_TYPE_ARGS / 2;
    usz n = count < cap ? count : cap;
    // Sort field indices by label with an insertion sort: n <= 80.
    int[MAX_TYPE_ARGS / 2] sorted;
    for (usz i = 0; i < n; i++) { sorted[i] = (int)i; }
    for (usz i = 1; i < n; i++)
    {
        int key = sorted[i];
        int key_label = labels[key];
        usz j = i;
        while (j > 0 && labels[sorted[j - 1]] > key_label)
        {
            sorted[j] = sorted[j - 1];
            j = j - 1;
        }
        sorted[j] = key;
    }
    int[MAX_TYPE_ARGS] args;
    usz kept = 0;
    for (usz i = 0; i < n; i++)
    {
        int idx = sorted[i];
        if (i > 0 && labels[idx] == labels[sorted[i - 1]]) { continue; }
        args[kept * 2]     = labels[idx];
        args[kept * 2 + 1] = types[idx];
        kept = kept + 1;
    }
    return t.intern(TyKind.TY_RECORD, 0, false, false, 0, null, 0, &args[0], kept * 2);
}

// True when no unification variable is reachable from `id`. A structural row
// whose field types are not ground is not given field arguments: its
// declaration still names it, and the args would otherwise pin a generic
// parameter's per-function variable into the identity of a shared declaration.
fn bool TypeTable.is_ground(TypeTable* t, int id, int depth)
{
    if (depth > 64) { return false; }
    int root = t.find(id);
    TyNode* n = &t.nodes[root];
    if (n.kind == TyKind.TY_VAR) { return false; }
    for (usz i = 0; i < n.arg_count; i++)
    {
        if (!t.is_ground(n.args[i], depth + 1)) { return false; }
    }
    return true;
}

// Flatten nested instances of the same set operator before interning. The
// caller supplies fixed-capacity storage; MAX_TYPE_ARGS + 1 is the overflow
// sentinel, so a too-wide source expression becomes TY_ERROR rather than a
// silently truncated approximation.
fn usz TypeTable.flatten_set(TypeTable* t, TyKind op, int id, int* out,
                             usz count, int depth)
{
    if (depth > 64 || count > MAX_TYPE_ARGS) { return MAX_TYPE_ARGS + 1; }
    int root = t.find(id);
    TyNode* n = &t.nodes[root];
    if (n.kind == op)
    {
        for (usz i = 0; i < n.arg_count; i++)
        {
            count = t.flatten_set(op, n.args[i], out, count, depth + 1);
            if (count > MAX_TYPE_ARGS) { return count; }
        }
        return count;
    }
    if (count >= MAX_TYPE_ARGS) { return MAX_TYPE_ARGS + 1; }
    out[count] = root;
    return count + 1;
}

fn int TypeTable.mk_set(TypeTable* t, TyKind op, int* members, usz count)
{
    if (op != TyKind.TY_UNION && op != TyKind.TY_INTERSECT) { return t.t_error; }
    int[MAX_TYPE_ARGS] flat;
    usz n = 0;
    for (usz i = 0; i < count; i++)
    {
        n = t.flatten_set(op, members[i], &flat[0], n, 0);
        if (n > MAX_TYPE_ARGS) { return t.t_error; }
    }

    int[MAX_TYPE_ARGS] normalized;
    usz used = 0;
    for (usz i = 0; i < n; i++)
    {
        int id = t.find(flat[i]);
        if (t.nodes[id].kind == TyKind.TY_ERROR) { return t.t_error; }
        if (op == TyKind.TY_UNION)
        {
            if (id == t.t_never) { continue; }
            if (id == t.t_top) { return t.t_top; }
        }
        else
        {
            if (id == t.t_never) { return t.t_never; }
            if (id == t.t_top) { continue; }
        }
        bool duplicate = false;
        for (usz j = 0; j < used; j++)
        {
            if (normalized[j] == id) { duplicate = true; break; }
        }
        if (!duplicate) { normalized[used++] = id; }
    }

    // Canonical order makes commutative unions/intersections hash-cons to the
    // same TypeId, independent of source operand order.
    for (usz i = 1; i < used; i++)
    {
        int key = normalized[i];
        usz j = i;
        while (j > 0 && normalized[j - 1] > key)
        {
            normalized[j] = normalized[j - 1];
            j--;
        }
        normalized[j] = key;
    }
    if (used == 0) { return op == TyKind.TY_UNION ? t.t_never : t.t_top; }
    if (used == 1) { return normalized[0]; }
    return t.intern(op, 0, false, false, 0, null, 0, &normalized[0], used);
}

fn int TypeTable.mk_union(TypeTable* t, int* members, usz count)
{
    return t.mk_set(TyKind.TY_UNION, members, count);
}

fn int TypeTable.mk_intersect(TypeTable* t, int* members, usz count)
{
    return t.mk_set(TyKind.TY_INTERSECT, members, count);
}

fn int TypeTable.mk_negation(TypeTable* t, int inner)
{
    int root = t.find(inner);
    if (root == t.t_top) { return t.t_never; }
    if (root == t.t_never) { return t.t_top; }
    if (t.nodes[root].kind == TyKind.TY_NEGATION && t.nodes[root].arg_count == 1)
    {
        return t.nodes[root].args[0];
    }
    int[1] arg;
    arg[0] = root;
    return t.intern(TyKind.TY_NEGATION, 0, false, false, 0, null, 0, &arg[0], 1);
}

// Type variables are NOT hash-consed: each must be distinct.
// A variable for an unsuffixed integer literal. Unlike the numeric family (which
// also covers negation and arithmetic, where a float is legitimate), it never
// binds to a float: `let mut x = 1; x = 2.5` is refused.
fn int TypeTable.fresh_int_lit_var(TypeTable* t)
{
    int v = t.fresh_var(true);
    if (v != t.t_error) { t.nodes[(usz)v].is_int_lit = true; }
    return v;
}

fn int TypeTable.fresh_var(TypeTable* t, bool numeric)
{
    if (t.count >= MAX_TYPES) { return t.t_error; }
    int id = (int)t.count;
    t.count = t.count + 1;
    TyNode* n = &t.nodes[id];
    n.kind = TyKind.TY_VAR;
    n.bits = 0;
    n.is_signed = false;
    n.is_mut = false;
    n.length = 0;
    n.decl = null;
    n.name_id = 0;
    n.arg_count = 0;
    n.link = NO_TYPE;
    n.level = t.current_level;
    n.is_numeric = numeric;
    n.is_int_lit = false;
    n.is_tparam = false;
    n.var_id = t.next_var_id;
    t.next_var_id = t.next_var_id + 1;
    t.vars_created = t.vars_created + 1;
    t.next_in_bucket[id] = 0;
    return id;
}

// ── Instantiating a polymorphic type per call ───────────────────────────────
//
// `TypeMapper.map` maps a type-parameter node (`T` in `fn id<T>`) to a fresh
// variable ONCE and caches it per node, so every call site of `id` compares
// against the same variable: the first call binds T = i64 and `id("hi")` is
// then reported as "i64 is not str". A type parameter is a schema, not a type;
// each call must get its own copy. `subst_tparams` walks a type and replaces
// every variable marked `is_tparam` with a fresh one, preserving the shape.
// The `from`/`to` pairs are supplied by the caller so a parameter recurring in
// both argument and result position (`T -> T`) maps to ONE variable per call.
fn int TypeTable.subst_tparams(TypeTable* t, int id, int* from, int* to,
                               usz* n, int depth)
{
    if (depth > 64 || id == NO_TYPE) { return id; }
    /*
     A type parameter must be recognised BEFORE `find` follows its link: once
     any family member is checked (`fn add1<T> : T -> T | x -> x + 1` binds
     T to i64), `find` returns i64 and the parameter has vanished -- the
     signature is then instantiated to a concrete `(i64) -> i64` shared by
     every call, which is the same leak this function exists to stop.
     The raw node keeps its TY_VAR kind and is_tparam flag after binding, so
     test it first; only non-parameters get union-find resolution.
    */
    TyNode* raw = &t.nodes[id];
    if (raw.kind == TyKind.TY_VAR && raw.is_tparam)
    {
        for (usz i = 0; i < *n; i++) { if (from[i] == id) { return to[i]; } }
        int nv = t.fresh_var(raw.is_numeric);
        if (nv == NO_TYPE) { return t.t_error; }
        if (*n < MAX_TYPE_ARGS)
        {
            from[*n] = id;
            to[*n] = nv;
            *n = *n + 1;
        }
        return nv;
    }
    int r = t.find(id);
    TyNode* n0 = &t.nodes[r];
    if (n0.kind == TyKind.TY_VAR) { return r; }
    if (n0.arg_count == 0) { return r; }
    int[MAX_TYPE_ARGS] a;
    usz ac = n0.arg_count < MAX_TYPE_ARGS ? n0.arg_count : MAX_TYPE_ARGS;
    for (usz i = 0; i < ac; i++)
    {
        a[i] = t.subst_tparams(n0.args[i], from, to, n, depth + 1);
    }
    // A function type keeps its written effect row through substitution. Plain
    // `intern` writes eff = 0, which erased the row of every instantiated
    // signature (so a parameter `(i64 -> () ! [])` was seen as row-less at the
    // call site).
    if (n0.kind == TyKind.TY_FN)
    {
        return t.intern_eff(n0.kind, n0.bits, n0.is_signed, n0.is_mut, n0.length,
                            n0.decl, n0.name_id, &a[0], ac, n0.eff);
    }
    return t.intern(n0.kind, n0.bits, n0.is_signed, n0.is_mut, n0.length,
                    n0.decl, n0.name_id, &a[0], ac);
}

// Fresh copy of a callee signature for one call: no type parameter survives,
// sharing becomes per-call.
fn int TypeTable.instantiate_fn(TypeTable* t, int fn_ty, int depth)
{
    int[MAX_TYPE_ARGS] from;
    int[MAX_TYPE_ARGS] to;
    usz n = 0;
    return t.subst_tparams(fn_ty, &from[0], &to[0], &n, depth);
}

// ── The single write point for `link` ───────────────────────────────────────
//
// Every union-find write goes through here, including path compression. There
// were five separate `link = ` assignments before this; a trail that hooks only
// some of them rewinds to a state the table never had, which is worse than not
// rewinding at all.
fn void TypeTable.set_link(TypeTable* t, int ty, int new_link)
{
    if (ty <= 0 || (usz)ty >= t.count) { return; }
    int old = t.nodes[(usz)ty].link;
    if (old == new_link) { return; }
    if (t.trail != null)
    {
        void* vp0 = t.trail;
        pfront_typetrail::TypeTrail* tr = (pfront_typetrail::TypeTrail*)vp0;
        tr.note_link(ty, old);
    }
    t.nodes[(usz)ty].link = new_link;
}

// ── Union-find with path compression ────────────────────────────────────────
fn int TypeTable.find(TypeTable* t, int id)
{
    if (id <= 0 || (usz)id >= t.count) { return t.t_error; }
    int root = id;
    int guard = 0;
    while (t.nodes[root].kind == TyKind.TY_VAR
        && t.nodes[root].link != NO_TYPE
        && guard < 4096)
    {
        root = t.nodes[root].link;
        guard = guard + 1;
    }
    // Compress: point every node on the path straight at the root.
    int cur = id;
    while (t.nodes[cur].kind == TyKind.TY_VAR
        && t.nodes[cur].link != NO_TYPE
        && cur != root)
    {
        int nxt = t.nodes[cur].link;
        t.set_link(cur, root);
        cur = nxt;
    }
    return root;
}

fn bool TypeTable.is_var(TypeTable* t, int id)
{
    int r = t.find(id);
    return t.nodes[r].kind == TyKind.TY_VAR;
}

// ── Occurs check ────────────────────────────────────────────────────────────
// Does variable `v` appear inside `ty`? Binding v := ty when it does would
// create an infinite type. Also lowers levels, which is how Rémy's
// generalisation stays correct without an environment scan.
fn bool TypeTable.occurs(TypeTable* t, int v, int ty, int depth)
{
    if (depth > 512) { return true; }   // pathological: refuse rather than hang
    int r = t.find(ty);
    if (r == v) { return true; }
    TyNode* n = &t.nodes[r];
    if (n.kind == TyKind.TY_VAR)
    {
        int vl = t.nodes[v].level;
        if (n.level > vl) { n.level = vl; }
        return false;
    }
    for (usz i = 0; i < n.arg_count; i++)
    {
        if (t.occurs(v, n.args[i], depth + 1)) { return true; }
    }
    return false;
}

// ── Unification ─────────────────────────────────────────────────────────────
enum UnifyResult : int
{
    UNIFY_OK,
    UNIFY_MISMATCH,
    UNIFY_OCCURS,
    UNIFY_ARITY,
    UNIFY_DEPTH
}

fn UnifyResult TypeTable.unify(TypeTable* t, int a, int b, int depth)
{
    if (depth > 256) { return UnifyResult.UNIFY_DEPTH; }
    t.unifications = t.unifications + 1;
    int ra = t.find(a);
    int rb = t.find(b);
    if (ra == rb) { return UnifyResult.UNIFY_OK; }

    TyNode* na = &t.nodes[ra];
    TyNode* nb = &t.nodes[rb];

    // Errors absorb: never cascade a second diagnostic from a bad type.
    if (na.kind == TyKind.TY_ERROR || nb.kind == TyKind.TY_ERROR) { return UnifyResult.UNIFY_OK; }

    /*
     `never` is a SUBTYPE of everything -- an expression that diverges may sit
     where any type is expected. That is a one-directional fact, but this is
     UNIFY, which is symmetric: treating `never` as an equivalence made
     `i64 <: never` succeed, so a function declared to return the empty type
     accepted a body that returns an i64. The obligation solver tries unify
     before subtype, so its wrong yes overrode the algebra's correct no, and the
     mismatch was then suppressed rather than reported.

     `never` binds only to a VARIABLE (it may be what the variable is). Against
     a concrete type it must fall through to subtype(), where `never <: T` is
     handled on the left and `T <: never` is correctly refused.
    */
    if (na.kind == TyKind.TY_NEVER)
    {
        return nb.kind == TyKind.TY_VAR ? UnifyResult.UNIFY_OK : UnifyResult.UNIFY_MISMATCH;
    }
    if (nb.kind == TyKind.TY_NEVER)
    {
        return na.kind == TyKind.TY_VAR ? UnifyResult.UNIFY_OK : UnifyResult.UNIFY_MISMATCH;
    }

    if (na.kind == TyKind.TY_VAR && nb.kind == TyKind.TY_VAR)
    {
        // Numeric-ness is contagious; keep the lower level.
        if (na.is_int_lit && !nb.is_int_lit)
        {
            if (t.trail != null)
            {
                void* vpi = t.trail;
                pfront_typetrail::TypeTrail* tri = (pfront_typetrail::TypeTrail*)vpi;
                tri.note_intlit(rb, nb.is_int_lit);
            }
            nb.is_int_lit = true;
        }
        if (nb.is_int_lit && !na.is_int_lit)
        {
            if (t.trail != null)
            {
                void* vpj = t.trail;
                pfront_typetrail::TypeTrail* trj = (pfront_typetrail::TypeTrail*)vpj;
                trj.note_intlit(ra, na.is_int_lit);
            }
            na.is_int_lit = true;
        }
        if (na.is_numeric)
        {
            if (t.trail != null && !nb.is_numeric)
            {
                void* vpn1 = t.trail;
                pfront_typetrail::TypeTrail* trn1 = (pfront_typetrail::TypeTrail*)vpn1;
                trn1.note_numeric(rb, nb.is_numeric);
            }
            nb.is_numeric = true;
        }
        if (nb.is_numeric)
        {
            if (t.trail != null && !na.is_numeric)
            {
                void* vpn2 = t.trail;
                pfront_typetrail::TypeTrail* trn2 = (pfront_typetrail::TypeTrail*)vpn2;
                trn2.note_numeric(ra, na.is_numeric);
            }
            na.is_numeric = true;
        }
        if (na.level < nb.level) { nb.level = na.level; } else { na.level = nb.level; }
        t.set_link(ra, rb);
        return UnifyResult.UNIFY_OK;
    }

    if (na.kind == TyKind.TY_VAR)
    {
        if (t.occurs(ra, rb, 0)) { t.occurs_failures = t.occurs_failures + 1; return UnifyResult.UNIFY_OCCURS; }
        if (na.is_numeric && !t.is_numeric_type(rb)) { return UnifyResult.UNIFY_MISMATCH; }
        if (na.is_int_lit && !t.is_int_lit_target(rb)) { return UnifyResult.UNIFY_MISMATCH; }
        t.set_link(ra, rb);
        return UnifyResult.UNIFY_OK;
    }
    if (nb.kind == TyKind.TY_VAR)
    {
        if (t.occurs(rb, ra, 0)) { t.occurs_failures = t.occurs_failures + 1; return UnifyResult.UNIFY_OCCURS; }
        if (nb.is_numeric && !t.is_numeric_type(ra)) { return UnifyResult.UNIFY_MISMATCH; }
        if (nb.is_int_lit && !t.is_int_lit_target(ra)) { return UnifyResult.UNIFY_MISMATCH; }
        t.set_link(rb, ra);
        return UnifyResult.UNIFY_OK;
    }

    // Lattice values are related by subtyping, not by destructive unification
    // of their branches. Callers that know an expected type use `subtype`.
    if (na.kind == TyKind.TY_UNION || na.kind == TyKind.TY_INTERSECT
        || na.kind == TyKind.TY_NEGATION || na.kind == TyKind.TY_TOP
        || nb.kind == TyKind.TY_UNION || nb.kind == TyKind.TY_INTERSECT
        || nb.kind == TyKind.TY_NEGATION || nb.kind == TyKind.TY_TOP)
    {
        return UnifyResult.UNIFY_MISMATCH;
    }

    if (na.kind != nb.kind) { return UnifyResult.UNIFY_MISMATCH; }

    switch (na.kind)
    {
        case TY_INT:
            if (na.bits != nb.bits || na.is_signed != nb.is_signed) { return UnifyResult.UNIFY_MISMATCH; }
            return UnifyResult.UNIFY_OK;
        case TY_FLOAT:
            if (na.bits != nb.bits) { return UnifyResult.UNIFY_MISMATCH; }
            return UnifyResult.UNIFY_OK;
        case TY_NAMED:
            if (na.decl != nb.decl) { return UnifyResult.UNIFY_MISMATCH; }
            return UnifyResult.UNIFY_OK;
        case TY_ARRAY:
            if (na.length != nb.length) { return UnifyResult.UNIFY_MISMATCH; }
        default:
            break;
    }

    if (na.arg_count != nb.arg_count) { return UnifyResult.UNIFY_ARITY; }
    for (usz i = 0; i < na.arg_count; i++)
    {
        UnifyResult r = t.unify(na.args[i], nb.args[i], depth + 1);
        if (r != UnifyResult.UNIFY_OK) { return r; }
    }
    return UnifyResult.UNIFY_OK;
}

// Set-algebra presence is recursive: a tuple of unions still needs semantic
// compatibility rather than first-component unification.
fn bool TypeTable.has_set_type(TypeTable* t, int id, int depth)
{
    if (depth > 64) { return true; }
    int root = t.find(id);
    TyNode* n = &t.nodes[root];
    // A named type's set-ness belongs to its declaration. Its arguments (the
    // field types of a structural row) must not make a record look algebraic.
    if (n.kind == TyKind.TY_NAMED) { return false; }
    if (n.kind == TyKind.TY_UNION || n.kind == TyKind.TY_INTERSECT
        || n.kind == TyKind.TY_NEGATION || n.kind == TyKind.TY_TOP
        || n.kind == TyKind.TY_NEVER) return true;
    for (usz i = 0; i < n.arg_count; i++)
    {
        if (t.has_set_type(n.args[i], depth + 1)) return true;
    }
    return false;
}

// Find a numeric branch for an unsuffixed literal under a set-valued expected
// type. The full relation is checked afterward, so a candidate from an
// impossible intersection cannot silently validate it.
fn int TypeTable.numeric_member(TypeTable* t, int id, int depth)
{
    if (depth > 64) { return NO_TYPE; }
    int root = t.find(id);
    TyNode* n = &t.nodes[root];
    if (n.kind == TyKind.TY_INT || n.kind == TyKind.TY_FLOAT) return root;
    if (n.kind != TyKind.TY_UNION && n.kind != TyKind.TY_INTERSECT) return NO_TYPE;
    for (usz i = 0; i < n.arg_count; i++)
    {
        int candidate = t.numeric_member(n.args[i], depth + 1);
        if (candidate != NO_TYPE) return candidate;
    }
    return NO_TYPE;
}

// A deliberately bounded disjointness proof. Unknown/variable/function cases
// stay overlapping; only constructor and nominal contradictions are used to
// reject set membership or prove an intersection empty.
fn bool TypeTable.disjoint(TypeTable* t, int a, int b, int depth)
{
    if (depth > 64) { return false; }
    int ra = t.find(a); int rb = t.find(b);
    TyNode* na = &t.nodes[ra]; TyNode* nb = &t.nodes[rb];
    if (na.kind == TyKind.TY_NEVER || nb.kind == TyKind.TY_NEVER) { return true; }
    if (ra == rb) { return false; }
    if (na.kind == TyKind.TY_ERROR || nb.kind == TyKind.TY_ERROR
        || na.kind == TyKind.TY_VAR || nb.kind == TyKind.TY_VAR
        || na.kind == TyKind.TY_TOP || nb.kind == TyKind.TY_TOP
        || na.kind == TyKind.TY_NEGATION || nb.kind == TyKind.TY_NEGATION) return false;

    if (na.kind == TyKind.TY_UNION)
    {
        for (usz i = 0; i < na.arg_count; i++)
        {
            if (!t.disjoint(na.args[i], rb, depth + 1)) return false;
        }
        return true;
    }
    if (nb.kind == TyKind.TY_UNION)
    {
        for (usz i = 0; i < nb.arg_count; i++)
        {
            if (!t.disjoint(ra, nb.args[i], depth + 1)) return false;
        }
        return true;
    }
    if (na.kind == TyKind.TY_INTERSECT)
    {
        for (usz i = 0; i < na.arg_count; i++)
        {
            if (t.disjoint(na.args[i], rb, depth + 1)) return true;
        }
    }
    if (nb.kind == TyKind.TY_INTERSECT)
    {
        for (usz i = 0; i < nb.arg_count; i++)
        {
            if (t.disjoint(ra, nb.args[i], depth + 1)) return true;
        }
    }
    if (na.kind != nb.kind) { return true; }
    switch (na.kind)
    {
        case TyKind.TY_NAMED:
            return na.decl != nb.decl;
        case TyKind.TY_OPTION:
            // The engine's option model rewrites `t? ∧ s?` to `(t∧s)?`, which
            // is empty exactly when the payload intersection is: two optionals
            // share no value exactly when their payloads do.
            if (na.arg_count == 1 && nb.arg_count == 1)
            {
                return t.disjoint(na.args[0], nb.args[0], depth + 1);
            }
            return false;
        case TyKind.TY_MUVAR:
            // A recursion variable denotes the type its binder names: whether
            // it is disjoint from another type is not syntactically decidable
            // here, so refuse to prove it.
            return false;
        case TyKind.TY_RECORD:
        {
            // Closed records are exact: two records share no value when their
            // label sets differ (the engine's positive-positive rule makes the
            // intersection empty on a field-count or label mismatch), and
            // otherwise when some field's types are disjoint.
            if (na.arg_count != nb.arg_count || na.arg_count % 2 != 0) { return true; }
            usz nf = na.arg_count / 2;
            for (usz i = 0; i < nf; i++)
            {
                if (na.args[i * 2] != nb.args[i * 2]) { return true; }
                if (t.disjoint(na.args[i * 2 + 1], nb.args[i * 2 + 1], depth + 1)) { return true; }
            }
            return false;
        }
        case TyKind.TY_INT:
            // Distinct widths or signedness share no value: i64 and u64 are
            // disjoint, as the set algebra treats them (fixture 107).
            return na.bits != nb.bits || na.is_signed != nb.is_signed;
        case TyKind.TY_FLOAT:
            return na.bits != nb.bits;
        case TyKind.TY_PTR:
            // ptr(never) is the null pointer: no addressable value, so it
            // shares no value with a pointer into a real type. This is what
            // makes `i32 <: ¬null` and `*T <: ¬null` provable.
            if (na.arg_count == 1 && nb.arg_count == 1)
            {
                int ca = t.find(na.args[0]); int cb = t.find(nb.args[0]);
                if (t.nodes[ca].kind == TyKind.TY_NEVER || t.nodes[cb].kind == TyKind.TY_NEVER)
                {
                    return t.nodes[ca].kind != t.nodes[cb].kind;
                }
            }
            return false;
        case TyKind.TY_TUPLE:
        {
            if (na.arg_count != nb.arg_count) { return true; }
            for (usz i = 0; i < na.arg_count; i++)
            {
                if (t.disjoint(na.args[i], nb.args[i], depth + 1)) return true;
            }
            return false;
        }
        case TyKind.TY_ARRAY:
        {
            if (na.length != nb.length) { return true; }
            if (na.arg_count == 1 && nb.arg_count == 1)
            {
                return t.disjoint(na.args[0], nb.args[0], depth + 1);
            }
            return false;
        }
        case TyKind.TY_CODE:
            return na.length != nb.length
                || (na.arg_count == 1 && nb.arg_count == 1
                    && t.disjoint(na.args[0], nb.args[0], depth + 1));
        default:
            return false;
    }
}

// Two closed structural rows (no open tail) with the same labels in the same
// order: `R ≤ S` when every field of R is a subtype of the matching field of S.
// This is the row reasoning the bridge's engine already does (ST_RECORD); the
// flat relation refused two distinct declarations before.
fn bool TypeTable.closed_row_subtype(TypeTable* t, TyNode* na, TyNode* nb, int depth)
{
    Node* da = na.decl; Node* db = nb.decl;
    if (da == null || db == null) { return false; }
    if (da.kind != NodeKind.N_DECL_STRUCT || db.kind != NodeKind.N_DECL_STRUCT) { return false; }
    if ((da.flags & pfront_core::NF_STRUCTURAL) == 0 || (da.flags & pfront_core::NF_OPENROW) != 0) { return false; }
    // A closed row with an uninhabited field has no values: it is a subtype of
    // any type (fixture 152, which has different labels on the two sides).
    for (usz i = 0; i < na.arg_count && i < 64; i++)
    {
        if (t.is_empty(na.args[i], depth + 1)) { return true; }
    }
    if ((db.flags & pfront_core::NF_STRUCTURAL) == 0 || (db.flags & pfront_core::NF_OPENROW) != 0) { return false; }
    if (na.arg_count != nb.arg_count || na.arg_count > 64) { return false; }
    usz k = 0;
    for (usz i = 0; i < da.child_count; i++)
    {
        Node* fa = da.children[i];
        if (fa == null || fa.kind != NodeKind.N_DECL_FIELD) { continue; }
        // The k-th field of the other declaration must carry the same label.
        usz seen = 0;
        uint lb = 0;
        bool found = false;
        for (usz j = 0; j < db.child_count; j++)
        {
            Node* fb = db.children[j];
            if (fb == null || fb.kind != NodeKind.N_DECL_FIELD) { continue; }
            if (seen == k) { lb = fb.name_id; found = true; break; }
            seen = seen + 1;
        }
        if (!found || fa.name_id != lb) { return false; }
        if (!t.subtype(na.args[k], nb.args[k], depth + 1)) { return false; }
        k = k + 1;
    }
    return k == na.arg_count;
}

fn bool TypeTable.subtype(TypeTable* t, int a, int b, int depth)
{
    if (depth > 64) { return false; }
    int ra = t.find(a); int rb = t.find(b);
    if (ra == rb) { return true; }
    TyNode* na = &t.nodes[ra]; TyNode* nb = &t.nodes[rb];
    if (na.kind == TyKind.TY_ERROR || nb.kind == TyKind.TY_ERROR) { return true; }
    if (na.kind == TyKind.TY_NEVER) { return true; }
    if (nb.kind == TyKind.TY_TOP) { return true; }
    if (nb.kind == TyKind.TY_NEVER) { return false; }
    if (na.kind == TyKind.TY_TOP || na.kind == TyKind.TY_VAR || nb.kind == TyKind.TY_VAR)
    {
        return false;
    }
    if (na.kind == TyKind.TY_INTERSECT && t.is_empty(ra, depth + 1)) return true;

    /*
     Set kinds are handled before scalar kinds, and the left union is tested
     before the right one, because the two questions are not interchangeable.

     `a ≤ (b|c)` asks whether `a` lies inside the union: one member suffices.
     `(a|b) ≤ c` asks whether the union lies inside `c`: every member must.
     When BOTH sides are unions neither rule alone is enough -- `(a|b) ≤ (c|d)`
     needs every left member to sit inside SOME right member -- so the left
     rule has to run first and recurse per member against the whole right side.

     Ordering the right-hand split first, as this function used to, asks
     `(bool|char) ≤ bool` for `(bool|char) ≤ (bool|char|string)`; that is
     false, and the function returned false before the left-union rule could
     run. So `(bool|char) ≤ (bool|char|string)` was reported as NOT a subtype
     while the reflexively larger union was reported as one. The left rule is
     checked first here, and each member is dispatched against `rb` itself so
     the ordinary right-union split still applies one level down.
    */
    if (na.kind == TyKind.TY_UNION)
    {
        for (usz i = 0; i < na.arg_count; i++)
        {
            if (!t.subtype(na.args[i], rb, depth + 1)) return false;
        }
        return true;
    }
    if (nb.kind == TyKind.TY_UNION)
    {
        for (usz i = 0; i < nb.arg_count; i++)
        {
            if (t.subtype(ra, nb.args[i], depth + 1)) return true;
        }
        // No single member contains `a`, but the union may: a ≤ (b₁ ∪ … ∪ bₙ) iff
        // a ∩ ¬b₁ ∩ … ∩ ¬bₙ₋₁ ≤ bₙ. Exact in the Boolean algebra; it is what
        // proves `¬i32 ≤ (i64 ∪ ¬i64)`. The depth guard bounds the recursion.
        if (nb.arg_count >= 2)
        {
            int last = nb.args[nb.arg_count - 1];
            int acc = ra;
            for (usz i = 0; i + 1 < nb.arg_count; i++)
            {
                int[2] pair;
                pair[0] = acc;
                pair[1] = t.mk_negation(nb.args[i]);
                acc = t.mk_intersect(&pair[0], 2);
            }
            return t.subtype(acc, last, depth + 1);
        }
        return false;
    }
    if (nb.kind == TyKind.TY_INTERSECT)
    {
        for (usz i = 0; i < nb.arg_count; i++)
        {
            if (!t.subtype(ra, nb.args[i], depth + 1)) return false;
        }
        return true;
    }
    if (na.kind == TyKind.TY_INTERSECT)
    {
        for (usz i = 0; i < na.arg_count; i++)
        {
            if (t.subtype(na.args[i], rb, depth + 1)) return true;
        }
        return false;
    }
    /*
     Negation on the left, by complement (exact in the Boolean algebra):
       ¬x ≤ ¬y  iff  y ≤ x          (antitone)
       ¬x ≤ b   iff  ¬b ≤ x         (b is not a negation here)
     Without these, `¬u64 ≤ ¬(i64 ∩ u64)` was refused although the right side is ⊤.
    */
    if (na.kind == TyKind.TY_NEGATION)
    {
        if (na.arg_count != 1) { return false; }
        if (nb.kind == TyKind.TY_NEGATION)
        {
            if (nb.arg_count != 1) { return false; }
            return t.subtype(nb.args[0], na.args[0], depth + 1);
        }
        int not_b = t.mk_negation(rb);
        return t.subtype(not_b, na.args[0], depth + 1);
    }
    if (nb.kind == TyKind.TY_NEGATION)
    {
        if (nb.arg_count != 1) { return false; }
        return t.disjoint(ra, nb.args[0], depth + 1);
    }
    /*
     A fixed array decays to a slice of the same element type
     (CoercionRules CO_ARRAY_TO_SLICE, pfront_check.c3:215). Without this,
     `g([1i64, 2i64])` for `g : [i64] -> i64` and every
     `let arr : [i64; 4] = ...; sum(arr)` warned "[i64; 4] is not [i64]".
    */
    if (na.kind == TyKind.TY_ARRAY && nb.kind == TyKind.TY_SLICE)
    {
        return na.arg_count == 1 && nb.arg_count == 1
            && t.subtype(na.args[0], nb.args[0], depth + 1);
    }
    if (na.kind != nb.kind) { return false; }

    switch (na.kind)
    {
        case TyKind.TY_NAMED:
            return na.decl == nb.decl || t.closed_row_subtype(na, nb, depth);
        case TyKind.TY_OPTION:
            // `t? ≤ s?` exactly when the payload is: an optional is the sum
            // `⊤ + t` (none + some), and the none arm is identical on both
            // sides, so the inclusion reduces to the payload inclusion.
            return na.arg_count == 1 && nb.arg_count == 1
                && t.subtype(na.args[0], nb.args[0], depth + 1);
        case TyKind.TY_MUVAR:
            // Distinct de Bruijn variables are distinct binders' variables:
            // identity was already handled at the top, so there is no proof
            // here. (The μ-algebra decides variables by index itself.)
            return false;
        case TyKind.TY_RECORD:
            // Two structural record atoms: exact label set (fields are stored
            // sorted by label, so equal sets mean equal label sequences) and
            // fieldwise subtyping.
            if (na.arg_count != nb.arg_count || na.arg_count % 2 != 0) { return false; }
            usz nf = na.arg_count / 2;
            for (usz i = 0; i < nf; i++)
            {
                if (na.args[i * 2] != nb.args[i * 2]) { return false; }
                if (!t.subtype(na.args[i * 2 + 1], nb.args[i * 2 + 1], depth + 1)) { return false; }
            }
            return true;
        case TyKind.TY_INT:
            return na.bits == nb.bits && na.is_signed == nb.is_signed;
        case TyKind.TY_FLOAT:
            return na.bits == nb.bits;
        case TyKind.TY_TUPLE:
        {
            if (na.arg_count != nb.arg_count) { return false; }
            for (usz i = 0; i < na.arg_count; i++)
            {
                if (!t.subtype(na.args[i], nb.args[i], depth + 1)) return false;
            }
            return true;
        }
        case TyKind.TY_SLICE:
            return na.arg_count == 1 && nb.arg_count == 1
                && t.subtype(na.args[0], nb.args[0], depth + 1);
        case TyKind.TY_ARRAY:
            return na.length == nb.length && na.arg_count == 1 && nb.arg_count == 1
                && t.subtype(na.args[0], nb.args[0], depth + 1)
                && t.subtype(nb.args[0], na.args[0], depth + 1);
        case TyKind.TY_PTR:
        case TyKind.TY_REF:
            return na.is_mut == nb.is_mut && na.arg_count == 1 && nb.arg_count == 1
                && t.subtype(na.args[0], nb.args[0], depth + 1)
                && t.subtype(nb.args[0], na.args[0], depth + 1);
        case TyKind.TY_FN:
        {
            if (na.arg_count != nb.arg_count || na.arg_count == 0) return false;
            usz ret = na.arg_count - 1;
            for (usz i = 0; i < ret; i++)
            {
                if (!t.subtype(nb.args[i], na.args[i], depth + 1)) return false;
            }
            return t.subtype(na.args[ret], nb.args[ret], depth + 1);
        }
        /*
         Modal necessity is COVARIANT in its payload and INVARIANT in its
         stage: `□^L τ_a <: □^L τ_b` iff `τ_a <: τ_b`. Two code types at
         different stages are distinct shapes (stage 0 code is not stage 1
         code), so the stage fields must agree exactly.
        */
        case TyKind.TY_CODE:
            return na.length == nb.length && na.arg_count == 1 && nb.arg_count == 1
                && t.subtype(na.args[0], nb.args[0], depth + 1);
        default:
            return false;
    }
}

fn bool TypeTable.overlaps(TypeTable* t, int a, int b, int depth)
{
    return !t.disjoint(a, b, depth);
}

// `a ∩ b` is empty when one of them is a negation ¬x and the other lies inside x:
// `a ∩ ¬x = ∅` iff `a ≤ x`. The identity case (a is x) is the same test. Found by
// the stage-1 shape pool: `[i64; 2] ∩ ¬[i64]` is empty (an array is a slice), and the
// flat relation kept it as inhabited.
fn bool TypeTable.contradicts(TypeTable* t, int a, int b, int depth)
{
    if (depth > 64) { return false; }
    int ra = t.find(a); int rb = t.find(b);
    TyNode* na = &t.nodes[ra]; TyNode* nb = &t.nodes[rb];
    if (nb.kind == TyKind.TY_NEGATION && nb.arg_count == 1 && t.subtype(ra, nb.args[0], depth + 1)) { return true; }
    if (na.kind == TyKind.TY_NEGATION && na.arg_count == 1 && t.subtype(rb, na.args[0], depth + 1)) { return true; }
    return false;
}

fn bool TypeTable.is_empty(TypeTable* t, int id, int depth)
{
    if (depth > 64) { return false; }
    int root = t.find(id);
    TyNode* n = &t.nodes[root];
    if (n.kind == TyKind.TY_NEVER) { return true; }
    if (n.kind == TyKind.TY_UNION)
    {
        for (usz i = 0; i < n.arg_count; i++)
        {
            if (!t.is_empty(n.args[i], depth + 1)) return false;
        }
        return true;
    }
    if (n.kind == TyKind.TY_INTERSECT)
    {
        for (usz i = 0; i < n.arg_count; i++)
        {
            if (t.is_empty(n.args[i], depth + 1)) return true;
            for (usz j = i + 1; j < n.arg_count; j++)
            {
                if (t.disjoint(n.args[i], n.args[j], depth + 1)) return true;
                if (t.contradicts(n.args[i], n.args[j], depth + 1)) return true;
            }
        }
        return false;
    }
    if (n.kind == TyKind.TY_TUPLE)
    {
        for (usz i = 0; i < n.arg_count; i++)
        {
            if (t.is_empty(n.args[i], depth + 1)) return true;
        }
        return false;
    }
    if (n.kind == TyKind.TY_ARRAY && n.length > 0 && n.arg_count == 1)
    {
        return t.is_empty(n.args[0], depth + 1);
    }
    if (n.kind == TyKind.TY_CODE && n.arg_count == 1)
    {
        return t.is_empty(n.args[0], depth + 1);
    }
    return false;
}

fn int TypeTable.join(TypeTable* t, int a, int b)
{
    if (t.subtype(a, b, 0)) return t.find(b);
    if (t.subtype(b, a, 0)) return t.find(a);
    int[2] members;
    members[0] = a; members[1] = b;
    return t.mk_union(&members[0], 2);
}

// What an integer literal may become: an integer, or a variable still open.
fn bool TypeTable.is_int_lit_target(TypeTable* t, int id)
{
    int r = t.find(id);
    TyKind k = t.nodes[r].kind;
    return k == TyKind.TY_INT || k == TyKind.TY_VAR;
}

fn bool TypeTable.is_numeric_type(TypeTable* t, int id)
{
    int r = t.find(id);
    TyKind k = t.nodes[r].kind;
    return k == TyKind.TY_INT || k == TyKind.TY_FLOAT || k == TyKind.TY_VAR;
}

// ── Literal defaulting ──────────────────────────────────────────────────────
// Any numeric variable still unbound after checking becomes i64 (floats f64).
// Without this every `let x = 0` would be reported as ambiguous.
fn usz TypeTable.default_numeric_vars(TypeTable* t)
{
    usz n = 0;
    for (usz i = 1; i < t.count; i++)
    {
        TyNode* v = &t.nodes[i];
        if (v.kind != TyKind.TY_VAR || v.link != NO_TYPE) { continue; }
        if (!v.is_numeric) { continue; }
        v.link = t.t_i64;
        n = n + 1;
    }
    return n;
}

// ── Rendering ───────────────────────────────────────────────────────────────
fn void TypeTable.write(TypeTable* t, int id, char* buf, usz cap, usz* pos, int depth)
{
    if (*pos + 8 >= cap || depth > 12) { return; }
    int r = t.find(id);
    TyNode* n = &t.nodes[r];
    switch (n.kind)
    {
        case TY_ERROR:  append(buf, cap, pos, "<error>");
        case TY_UNIT:   append(buf, cap, pos, "()");
        case TY_BOOL:   append(buf, cap, pos, "bool");
        case TY_CHAR:   append(buf, cap, pos, "char");
        case TY_STRING: append(buf, cap, pos, "str");
        case TY_NEVER:  append(buf, cap, pos, "never");
        case TY_TOP:    append(buf, cap, pos, "any");
        case TY_NEGATION:
        {
            append(buf, cap, pos, "¬");
            if (n.arg_count == 1) { t.write(n.args[0], buf, cap, pos, depth + 1); }
        }
        case TY_CODE:
        {
            append(buf, cap, pos, "□");
            if (n.length > 0) { append_int(buf, cap, pos, (int)n.length); }
            if (n.arg_count == 1) { t.write(n.args[0], buf, cap, pos, depth + 1); }
        }
        case TY_OPTION:
        {
            append(buf, cap, pos, "?");
            if (n.arg_count > 0) { t.write(n.args[0], buf, cap, pos, depth + 1); }
        }
        case TY_MU:
        {
            append(buf, cap, pos, "μ");
            if (n.length > 0) { append_int(buf, cap, pos, (int)n.length); }
            append(buf, cap, pos, ".");
            if (n.arg_count > 0) { t.write(n.args[0], buf, cap, pos, depth + 1); }
        }
        case TY_MUVAR:
        {
            append(buf, cap, pos, "X");
            append_int(buf, cap, pos, (int)n.length);
        }
        case TY_RECORD:
        {
            append(buf, cap, pos, "{");
            for (usz i = 0; i + 1 < n.arg_count && *pos + 1 < cap; i = i + 2)
            {
                if (i > 0) { append(buf, cap, pos, ", "); }
                append_int(buf, cap, pos, n.args[i]);
                append(buf, cap, pos, ": ");
                t.write(n.args[i + 1], buf, cap, pos, depth + 1);
            }
            append(buf, cap, pos, "}");
        }
        case TY_UNION:
        case TY_INTERSECT:
        {
            append(buf, cap, pos, "(");
            for (usz i = 0; i < n.arg_count; i++)
            {
                if (i > 0)
                {
                    append(buf, cap, pos, n.kind == TyKind.TY_UNION ? " ∪ " : " ∩ ");
                }
                t.write(n.args[i], buf, cap, pos, depth + 1);
            }
            append(buf, cap, pos, ")");
        }
        case TY_INT:
        {
            append(buf, cap, pos, n.is_signed ? "i" : "u");
            append_int(buf, cap, pos, n.bits);
        }
        case TY_FLOAT:
        {
            append(buf, cap, pos, "f");
            append_int(buf, cap, pos, n.bits);
        }
        case TY_PTR:
        {
            if (n.arg_count == 1 && t.find(n.args[0]) == t.find(t.t_never))
            {
                append(buf, cap, pos, "null");   // the null pointer, not `*never`
            }
            else
            {
                append(buf, cap, pos, n.is_mut ? "*mut " : "*");
                if (n.arg_count > 0) { t.write(n.args[0], buf, cap, pos, depth + 1); }
            }
        }
        case TY_REF:
        {
            append(buf, cap, pos, n.is_mut ? "&mut " : "&");
            if (n.arg_count > 0) { t.write(n.args[0], buf, cap, pos, depth + 1); }
        }
        case TY_SLICE:
        {
            append(buf, cap, pos, "[");
            if (n.arg_count > 0) { t.write(n.args[0], buf, cap, pos, depth + 1); }
            append(buf, cap, pos, "]");
        }
        case TY_ARRAY:
        {
            append(buf, cap, pos, "[");
            if (n.arg_count > 0) { t.write(n.args[0], buf, cap, pos, depth + 1); }
            append(buf, cap, pos, "; ");
            append_int(buf, cap, pos, (int)n.length);
            append(buf, cap, pos, "]");
        }
        case TY_TUPLE:
        {
            append(buf, cap, pos, "(");
            for (usz i = 0; i < n.arg_count; i++)
            {
                if (i > 0) { append(buf, cap, pos, ", "); }
                t.write(n.args[i], buf, cap, pos, depth + 1);
            }
            append(buf, cap, pos, ")");
        }
        case TY_FN:
        {
            append(buf, cap, pos, "(");
            usz np = n.arg_count > 0 ? n.arg_count - 1 : 0;
            for (usz i = 0; i < np; i++)
            {
                if (i > 0) { append(buf, cap, pos, ", "); }
                t.write(n.args[i], buf, cap, pos, depth + 1);
            }
            append(buf, cap, pos, ") -> ");
            if (n.arg_count > 0) { t.write(n.args[n.arg_count - 1], buf, cap, pos, depth + 1); }
        }
        case TY_NAMED:
        {
            if (n.decl != null && n.decl.p.sptr != null)
            {
                for (usz i = 0; i < n.decl.p.slen && *pos + 1 < cap; i++)
                {
                    buf[*pos] = n.decl.p.sptr[i];
                    *pos = *pos + 1;
                }
            }
            else { append(buf, cap, pos, "<named>"); }
        }
        case TY_VAR:
        {
            append(buf, cap, pos, n.is_numeric ? "{integer}" : "?t");
            if (!n.is_numeric) { append_int(buf, cap, pos, (int)n.var_id); }
        }
        default:
            append(buf, cap, pos, "?");
    }
    buf[*pos] = 0;
}

fn void append(char* buf, usz cap, usz* pos, char* s)
{
    usz i = 0;
    while (s[i] != 0 && *pos + 1 < cap)
    {
        buf[*pos] = s[i];
        *pos = *pos + 1;
        i = i + 1;
    }
    buf[*pos] = 0;
}

fn void append_int(char* buf, usz cap, usz* pos, int v)
{
    if (v < 0) { append(buf, cap, pos, "-"); v = -v; }
    char[24] tmp;
    int n = 0;
    if (v == 0) { tmp[0] = '0'; n = 1; }
    while (v > 0 && n < 24) { tmp[n] = (char)('0' + (v % 10)); v = v / 10; n = n + 1; }
    for (int i = n - 1; i >= 0 && *pos + 1 < cap; i--)
    {
        buf[*pos] = tmp[i];
        *pos = *pos + 1;
    }
    buf[*pos] = 0;
}

fn void TypeTable.report(TypeTable* t)
{
    printf("  type universe    : %d types, %d vars created\n",
           (int)t.count, (int)t.vars_created);
    printf("  unifications     : %d (%d occurs-check failures)\n",
           (int)t.unifications, (int)t.occurs_failures);
}

// ── Mapping syntax to types ─────────────────────────────────────────────────
// Turn an AST type annotation into a TypeId. Unknown names become fresh
// variables rather than errors, so an unannotated program still infers.
struct TypeMapper
{
    TypeTable*             tt;
    pfront_core::Interner* interner;
    usz                    mapped;
    usz                    unknown_names;
    /*
     The first name that resolved but had no type, recorded so the summary can
     print it. `unknown_names: 1` is a number; `unknown type name 'Rewrite' at
     no position` is a defect. Counting without naming is how five builtin type
     names sat unmapped and became wildcards (see FINDINGS_NULL_TYPE.md).
     The buffer lives HERE, not on a stack frame -- DiagBag keeps the char*.
    */
    char[64]               first_unknown;
    /*
     A type parameter (`T` in `fn id<T> : T -> T`) is a SCHEMA, not a type.
     Every occurrence of `T` in a signature resolves to the same
     N_DECL_TYPEPARAM declaration, but they are separate annotation nodes --
     mapping per node gave the argument `T` and the result `T` two distinct
     variables, so `T -> T` was `?t4 -> ?t9`. The variable is keyed by
     DECLARATION here; call sites still get a fresh copy each via
     TypeTable.instantiate_fn. Two different functions' `T` are two different
     declarations and stay independent.
    */
    Node*[MAX_TYPARAM_VARS] tparam_decl;
    int[MAX_TYPARAM_VARS]   tparam_var;
    usz                     tparam_count;
}

fn void TypeMapper.init(TypeMapper* m, TypeTable* tt, pfront_core::Interner* it)
{
    m.tt = tt;
    m.interner = it;
    m.mapped = 0;
    m.unknown_names = 0;
    m.first_unknown[0] = 0;
    m.tparam_count = 0;
}

// The variable representing a generic type parameter, one per declaration.
fn int TypeMapper.tparam_var_for(TypeMapper* m, Node* decl)
{
    for (usz i = 0; i < m.tparam_count; i++)
    {
        if (m.tparam_decl[i] == decl) { return m.tparam_var[i]; }
    }
    int tv = m.tt.fresh_var(false);
    if (tv == NO_TYPE) { return tv; }
    m.tt.nodes[tv].is_tparam = true;
    if (m.tparam_count < MAX_TYPARAM_VARS)
    {
        m.tparam_decl[m.tparam_count] = decl;
        m.tparam_var[m.tparam_count] = tv;
        m.tparam_count = m.tparam_count + 1;
    }
    return tv;
}

// Recognise the primitive spellings by their interned text.
// A stable, per-table synthetic declaration for a compile-time-only type.
// `decl` is never null for a TY_NAMED type -- four modules dereference it -- so
// these cannot be represented by leaving the field empty.
fn Node* TypeTable.opaque_decl(TypeTable* t, int which)
{
    if (which < 0 || which >= (int)OPAQUE_DECL_COUNT) { return null; }
    if (t.opaque_decls == null)
    {
        t.opaque_decls = (Node*)calloc(OPAQUE_DECL_COUNT, @sizeof(t.opaque_decls[0]));
        if (t.opaque_decls == null) { return null; }
    }
    Node* d = &t.opaque_decls[which];
    d.kind = Nk.N_DECL_STRUCT;   // a nominal declaration with no fields
    d.id = (uint)(70000 + which);
    return d;
}

// Which synthetic declaration, if any, this builtin type name denotes.
// Returns -1 for every name that is not one of the compile-time-only types.
fn int TypeMapper.opaque_of(TypeMapper* m, uint name_id)
{
    char* s = m.interner.text(name_id);
    usz n = m.interner.text_len(name_id);
    if (s == null) { return -1; }
    if (n == 7 && s[0] == 'R' && s[1] == 'e' && s[2] == 'w' && s[3] == 'r'
        && s[4] == 'i' && s[5] == 't' && s[6] == 'e') { return OPAQUE_REWRITE; }
    if (n == 4 && s[0] == 'R' && s[1] == 'u' && s[2] == 'l' && s[3] == 'e') { return OPAQUE_RULE; }
    if (n == 4 && s[0] == 'r' && s[1] == 'u' && s[2] == 'n' && s[3] == 'e') { return OPAQUE_RUNE; }
    return -1;
}

fn int TypeMapper.primitive_of(TypeMapper* m, uint name_id)
{
    char* s = m.interner.text(name_id);
    usz n = m.interner.text_len(name_id);
    if (s == null || n == 0) { return NO_TYPE; }
    if (n == 3 && s[0] == 'i' && s[1] == '6' && s[2] == '4') { return m.tt.t_i64; }
    if (n == 3 && s[0] == 'i' && s[1] == '3' && s[2] == '2') { return m.tt.t_i32; }
    if (n == 3 && s[0] == 'i' && s[1] == '1' && s[2] == '6') { return m.tt.t_i16; }
    if (n == 2 && s[0] == 'i' && s[1] == '8') { return m.tt.t_i8; }
    // The resolver declares i128/u128 and AIR accepts the width, but the
    // reference spec (section 4) lists only i8..i64/u8..u64. Map them anyway:
    // an unmapped name becomes a fresh variable, which makes disjointness
    // unprovable AND accepts assignments of anything (see t_last_unknown).
    if (n == 4 && s[0] == 'i' && s[1] == '1' && s[2] == '2' && s[3] == '8') { return m.tt.t_i128; }
    if (n == 4 && s[0] == 'u' && s[1] == '1' && s[2] == '2' && s[3] == '8') { return m.tt.t_u128; }
    if (n == 3 && s[0] == 'u' && s[1] == '6' && s[2] == '4') { return m.tt.t_u64; }
    if (n == 3 && s[0] == 'u' && s[1] == '3' && s[2] == '2') { return m.tt.t_u32; }
    if (n == 3 && s[0] == 'u' && s[1] == '1' && s[2] == '6') { return m.tt.t_u16; }
    if (n == 2 && s[0] == 'u' && s[1] == '8') { return m.tt.t_u8; }
    if (n == 3 && s[0] == 'f' && s[1] == '6' && s[2] == '4') { return m.tt.t_f64; }
    if (n == 3 && s[0] == 'f' && s[1] == '3' && s[2] == '2') { return m.tt.t_f32; }
    if (n == 4 && s[0] == 'b' && s[1] == 'o' && s[2] == 'o' && s[3] == 'l') { return m.tt.t_bool; }
    if (n == 4 && s[0] == 'c' && s[1] == 'h' && s[2] == 'a' && s[3] == 'r') { return m.tt.t_char; }
    if (n == 3 && s[0] == 's' && s[1] == 't' && s[2] == 'r') { return m.tt.t_string; }
    if (n == 3 && s[0] == 'u' && s[1] == 's' && s[2] == 'z') { return m.tt.t_u64; }
    if (n == 3 && s[0] == 'i' && s[1] == 's' && s[2] == 'z') { return m.tt.t_i64; }
    if (n == 3 && s[0] == 'p' && s[1] == 't' && s[2] == 'r')
    {
        return m.tt.mk_ptr(m.tt.mk_int(8, false), false);
    }
    if (n == 4 && s[0] == 'u' && s[1] == 'n' && s[2] == 'i' && s[3] == 't') { return m.tt.t_unit; }
    if (n == 4 && s[0] == 'v' && s[1] == 'o' && s[2] == 'i' && s[3] == 'd') { return m.tt.t_unit; }
    if (n == 3 && s[0] == 'a' && s[1] == 'n' && s[2] == 'y') { return m.tt.t_top; }
    if (n == 5 && s[0] == 'n' && s[1] == 'e' && s[2] == 'v') { return m.tt.t_never; }
    if (n == 4 && s[0] == 'b' && s[1] == 'y' && s[2] == 't' && s[3] == 'e') { return m.tt.t_u8; }
    if (n == 4 && s[0] == 'n' && s[1] == 'u' && s[2] == 'l' && s[3] == 'l') { return m.tt.t_null; }
    if (n == 8 && s[0] == 'n' && s[1] == 'u' && s[2] == 'l' && s[3] == 'l'
        && s[4] == 'p' && s[5] == 't' && s[6] == 'r') { return m.tt.t_null; }   // C23 spelling
    return NO_TYPE;
}

// A structural row `{ x : i64, y : *u8 }` is one TY_NAMED whose arguments are
// its field types in declaration order. Field NAMES are not in the args: the
// declaration is canonical per shape (the resolver keys it by name and type),
// so the names are read from `decl`. Identity stays the declaration; the args
// are a function of it whenever they are ground.
fn int TypeMapper.structural_named(TypeMapper* m, Node* d, int depth)
{
    int[MAX_TYPE_ARGS] a;
    usz k = 0;
    for (usz i = 0; i < d.child_count; i++)
    {
        Node* f = d.children[i];
        if (f == null || f.kind != Nk.N_DECL_FIELD) { continue; }
        if (k >= MAX_TYPE_ARGS) { return m.tt.mk_named(d, d.name_id); }
        int ft = m.map(f.type_ann, depth + 1);
        if (!m.tt.is_ground(ft, 0)) { return m.tt.mk_named(d, d.name_id); }
        a[k] = ft;
        k = k + 1;
    }
    return m.tt.intern(TyKind.TY_NAMED, 0, false, false, 0, d, d.name_id, &a[0], k);
}

fn int TypeMapper.map(TypeMapper* m, Node* ty, int depth)
{
    if (ty == null) { return m.tt.fresh_var(false); }
    if (depth > 64) { return m.tt.t_error; }
    m.mapped = m.mapped + 1;

    switch (ty.kind)
    {
        case N_TY_UNIT:   return m.tt.t_unit;
        case N_TY_BOTTOM: return m.tt.t_never;
        case N_TY_INFER:  return m.tt.fresh_var(false);
        case N_TY_SELF:   return m.tt.fresh_var(false);
        case N_TY_NAME:
        {
            int prim = m.primitive_of(ty.name_id);
            if (prim != NO_TYPE) { return prim; }
            if (ty.resolved != null)
            {
                Node* d = ty.resolved;
                if (d.kind == Nk.N_DECL_STRUCT && (d.flags & pfront_core::NF_STRUCTURAL) != 0)
                {
                    return m.structural_named(d, depth);
                }
                if (d.kind == Nk.N_DECL_STRUCT || d.kind == Nk.N_DECL_UNION
                 || d.kind == Nk.N_DECL_ENUM || d.kind == Nk.N_DECL_NEWTYPE)
                {
                    // The declaration names the type, not the spelling: `File`,
                    // `io.File` (an alias) and `fs.file.File` are one struct.
                    return m.tt.mk_named(d, d.name_id);
                }
                if (d.kind == Nk.N_DECL_TYPE && d.type_ann != null)
                {
                    return m.map(d.type_ann, depth + 1);
                }
                if (d.kind == Nk.N_DECL_TYPEPARAM) { return m.tparam_var_for(d); }
            }
            /*
             No declaration and not a primitive. Two names the resolver registers
             as builtin TYPES have no runtime representation; give them a nominal
             identity instead of a wildcard variable, or `let r : Rewrite = 42`
             typechecks (it did).

             `rune` is also registered, but it is NOT opaque in practice: the
             auto-injected prelude declares `type rune = i32`, and the
             N_DECL_TYPE arm above resolves it to i32 before control reaches
             here. OPAQUE_RUNE therefore matches nothing today. It is kept as the
             fallback for a program that resolves `rune` with no prelude, where
             the alternative is a wildcard -- and NOT as a claim that rune is a
             distinct type. Verified: `rune -> i32` is accepted and
             `rune -> char` is rejected, both before and after this change.
            */
            int opaque = m.opaque_of(ty.name_id);
            if (opaque >= 0)
            {
                Node* od = m.tt.opaque_decl(opaque);
                if (od != null) { return m.tt.mk_named(od, ty.name_id); }
            }
            m.unknown_names = m.unknown_names + 1;
            if (m.first_unknown[0] == 0)
            {
                char* u = m.interner.text(ty.name_id);
                usz un = m.interner.text_len(ty.name_id);
                if (u != null)
                {
                    usz k = 0;
                    for (usz i = 0; i < un && k + 1 < 64; i++) { m.first_unknown[k] = u[i]; k = k + 1; }
                    m.first_unknown[k] = 0;
                }
            }
            return m.tt.fresh_var(false);
        }
        case N_TY_CODE:
        {
            int payload = ty.child_count > 0 ? m.map(ty.child(0), depth + 1) : m.tt.t_unit;
            int stage = ty.p.aux > 0 ? ty.p.aux : 0;
            return m.tt.mk_code(payload, stage);
        }
        case N_TY_PTR:
            return m.tt.mk_ptr(m.map(ty.child(0), depth + 1),
                               (ty.flags & pfront_core::NF_MUT) != 0);
        case N_TY_REF:
            return m.tt.mk_ref(m.map(ty.child(0), depth + 1),
                               (ty.flags & pfront_core::NF_MUT) != 0);
        case N_TY_SLICE:
            return m.tt.mk_slice(m.map(ty.child(0), depth + 1));
        case N_TY_ARRAY:
        {
            int elem = m.map(ty.child(0), depth + 1);
            ulong len = 0;
            Node* lenNode = ty.child(1);
            if (lenNode != null) { len = lenNode.p.ival; }
            return m.tt.mk_array(elem, len);
        }
        case N_TY_TUPLE:
        {
            int[MAX_TYPE_ARGS] elems;
            usz n = 0;
            for (usz i = 0; i < ty.child_count && n < MAX_TYPE_ARGS; i++)
            {
                elems[n] = m.map(ty.children[i], depth + 1);
                n = n + 1;
            }
            return m.tt.mk_tuple(&elems[0], n);
        }
        case N_TY_FN:
        {
            // child 0 = parameter type (possibly a tuple); a N_TY_CONSTRAINT
            // child carries the return type.
            int[MAX_TYPE_ARGS] params;
            usz np = 0;
            int ret = m.tt.t_unit;
            Node* p0 = ty.child(0);
            if (p0 != null && p0.kind == Nk.N_TY_TUPLE)
            {
                for (usz i = 0; i < p0.child_count && np < MAX_TYPE_ARGS - 1; i++)
                {
                    params[np] = m.map(p0.children[i], depth + 1);
                    np = np + 1;
                }
            }
            else
            {
                // Unparenthesised parameters are sibling children: `fn(i64, i64)
                // -> i64` carries i64, i64 and the return constraint. Taking only
                // child 0 read that as one i64 parameter.
                for (usz i = 0; i < ty.child_count && np < MAX_TYPE_ARGS - 1; i++)
                {
                    Node* c = ty.children[i];
                    // The return constraint and the effect row are siblings too.
                    if (c == null || c.kind == Nk.N_TY_CONSTRAINT || c.kind == Nk.N_TY_EFFECT_ROW) { continue; }
                    // `() -> R` and `fn() -> R` write the empty domain as a unit
                    // child (see the parser's B02 note). That is zero parameters,
                    // the same arity `fn f() -> R` declares; counting it as one
                    // unit parameter made a zero-argument function value
                    // unassignable to a `() -> R` parameter (false W3102).
                    if (c.kind == Nk.N_TY_UNIT && fn_domain_count(ty) == 1) { continue; }
                    params[np] = m.map(c, depth + 1);
                    np = np + 1;
                }
            }
            for (usz i = 0; i < ty.child_count; i++)
            {
                Node* c = ty.children[i];
                if (c != null && c.kind == Nk.N_TY_CONSTRAINT && c.child_count > 0)
                {
                    ret = m.map(c.children[0], depth + 1);
                }
            }
            // The written effect row, if any: its labels are interned, and the
            // function type names it. Its absence leaves eff = 0.
            int eff = 0;
            for (usz i = 0; i < ty.child_count; i++)
            {
                Node* row = ty.children[i];
                if (row == null || row.kind != Nk.N_TY_EFFECT_ROW) { continue; }
                eff = m.tt.row_of_node(row);
                break;
            }
            return m.tt.mk_fn_eff(&params[0], np, ret, eff);
        }
        case N_TY_GENERIC:
        {
            // Base type with arguments: model as the base for now, which is
            // sound for unification because monomorphisation happens later.
            if (ty.child_count > 0) { return m.map(ty.children[0], depth + 1); }
            return m.tt.fresh_var(false);
        }
        case N_TY_UNION:
        case N_TY_INTERSECT:
        {
            if (ty.child_count > MAX_TYPE_ARGS) { return m.tt.t_error; }
            int[MAX_TYPE_ARGS] members;
            usz nm = 0;
            for (usz i = 0; i < ty.child_count; i++)
            {
                /*
                 A refinement such as `(== 0)` in `u64 ∩ (== 0)` is intent only:
                 the checker does not model numeric predicates (PRIDE.md §5.1). It
                 must not become a fresh variable, or HM reports `u64 ∩ ?t` against
                 `u64`. Only the non-refinement members take part.
                */
                if (ty.children[i] != null && ty.children[i].kind == Nk.N_TY_REFINE) { continue; }
                members[nm] = m.map(ty.children[i], depth + 1);
                nm = nm + 1;
            }
            if (nm == 0) { return m.tt.t_error; }
            if (ty.kind == Nk.N_TY_UNION) return m.tt.mk_union(&members[0], nm);
            if (nm == 1) { return members[0]; }
            return m.tt.mk_intersect(&members[0], nm);
        }
        case N_TY_NEGATION:
            if (ty.child_count != 1) { return m.tt.t_error; }
            return m.tt.mk_negation(m.map(ty.children[0], depth + 1));
        case N_TY_PATH:
        {
            if (ty.resolved != null)
            {
                // A qualified alias (`io.File` for `type File = fs.file.File`)
                // is the alias's target, not a new nominal type named by the alias.
                Node* pd = ty.resolved;
                if (pd.kind == Nk.N_DECL_TYPE && pd.type_ann != null)
                {
                    return m.map(pd.type_ann, depth + 1);
                }
                return m.tt.mk_named(pd, pd.name_id);
            }
            return m.tt.fresh_var(false);
        }
        default:
            return m.tt.fresh_var(false);
    }
}
