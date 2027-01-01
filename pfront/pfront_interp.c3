// ============================================================================
// pfront_interp.c3 — the const-eval interpreter (Phase 4 item 1)
// ----------------------------------------------------------------------------
// Slice 1 (scalars): frames + calls + control flow + patterns, fuel-bounded.
// Slice 2 (aggregates): tuples, arrays (incl. the `[v; n]` repeat form) and
// struct literals become VALUES the interpreter can build, bind, destructure,
// project and match. Enum payloads stay slice 3; the refusal counters in
// `report()` name what is still left on the table.
//
// The split of labour is the design's point:
//
//   * this module owns STRUCTURE — bindings, frames, calls, control flow,
//     pattern matching, aggregate construction. Anything with an environment
//     or a composite shape goes through here;
//   * `ConstEval` stays the LEAF fast path — literals, operator arithmetic
//     (`apply_binop`, with its overflow / div-zero / bad-shift accounting),
//     casts and truncation, const-decl indirection for SCALARS. The
//     interpreter delegates every leaf back to the same `ConstEval` instance
//     its owner attached, so the E3032/3034/3035 diagnostics and their dedup
//     bookkeeping are produced exactly once, by exactly the code that
//     produced them before.
//
// VALUES. A scalar value is the ConstValue it always was. An aggregate value
// is a FOLDED LITERAL TREE — an N_EXPR_TUPLE / N_EXPR_ARRAY /
// N_EXPR_STRUCT_LIT node whose leaves are literal nodes — freshly built in
// the arena. IVal carries both: `agg != null` means aggregate, else `v` is
// the scalar. Two consequences make this representation the right one:
//
//   * an aggregate value IS already the node the tree rewrite wants. The
//     folder replaces a folded call with the value's own literal tree, and
//     the emitter lowers exactly the shapes it already lowers for
//     hand-written literals (probed: tuple consts, struct consts, array
//     consts with indexing all lower today; pat-array/pat-struct in FUNCTION
//     bodies do not — but a match folded inside a `const` initialiser is
//     replaced by a literal and never reaches the emitter);
//   * binding and destructuring recurse on the same representation, so
//     nested tuples/arrays/structs need no special case anywhere.
//
// Soundness rests on two rules this module exists to enforce.
//
// FIRST: the interpreter only ever returns a value or a refusal. A construct
// it does not model (first-class function values, `defer`, anything
// effectful) refuses, and the refusal bubbles up as CONST_NOT_CONST — the
// caller falls back to today's behaviour and nothing is folded on a maybe.
// Divergence is bounded by fuel, not by faith. A callee's WRITTEN effect row
// is the purity gate: a non-empty row refuses even when the body happens to
// be effectless, because folding a call to a fn declared `! [IO]` would
// silently skip the IO the runtime would have performed.
//
// SECOND, and the subtler one: a PARTIAL evaluation is a refusal, never a
// value. A block whose loop bound would not evaluate, a binding whose
// initialiser refused, an `if` whose taken branch refused — none of these may
// report the values computed so far, because the folder that consumes this
// module probes subexpressions out of context and would rewrite real code
// with the truncated result (a loop whose bound refused collapses to zero
// trips; the binding after it still "has" its initial value). The ICtrl
// tri-state carries the difference: I_NOVALUE is a construct that legitimately
// produces no value (a statement-position loop, a `let`), I_NONE with an
// unsuccessful slot is a refusal, and everything between propagates as one.
// Every delegated evaluation runs in a FRESH frame context: the folder probes
// one subexpression at a time, and a probe that kept a previous probe's
// bindings would write across evaluations.
//
// Slice 1 models scalars only in its patterns; slice 2 extends matching to
// tuple / struct / array patterns with `..` rests. Aggregate ELEMENTS are
// scalars or nested aggregates — a value domain of literal trees all the
// way down.
// ============================================================================

module pfront_interp;

import pfront_lex;
import pfront_core;
import pfront_sema;

alias Tk           = pfront_lex::TokenType;
alias Nk           = pfront_core::NodeKind;
alias Node         = pfront_core::PNode;
alias Arena        = pfront_core::Arena;
alias ConstValue   = pfront_sema::ConstValue;
alias ConstStatus  = pfront_sema::ConstStatus;
alias ConstEval    = pfront_sema::ConstEval;

extern fn void* malloc(usz size);
extern fn void  free(void* p);
extern fn int   printf(char* fmt, ...);

// How an evaluation ended.
//
//   I_NONE    — a value is in the slot (OK), or the slot is unsuccessful and
//               the evaluation REFUSED. Callers must read the slot to tell
//               those apart; a refusal poisons every enclosing construct.
//   I_NOVALUE — the construct legitimately produces no value (a statement-
//               position loop, a completed `let`, a unit body). Not a refusal:
//               it must not poison a block, but it gives no value either.
//   I_BREAK / I_CONTINUE / I_RETURN — unwind to the construct that consumes
//               them; I_RETURN / I_BREAK carry their payload, if any, in
//               Interp.ctrl_value.
enum ICtrl : int { I_NONE, I_NOVALUE, I_BREAK, I_CONTINUE, I_RETURN }

// One interpreter value: a scalar (agg == null, v meaningful) or an aggregate
// (agg != null: the folded literal tree; v is then meaningless).
struct IVal
{
    ConstValue v;
    Node*      agg;
}

fn IVal iv_s(ConstValue v)
{
    IVal x;
    x.v = v;
    x.agg = null;
    return x;
}

fn IVal iv_a(Node* n)
{
    IVal x;
    x.v = pfront_sema::const_err(ConstStatus.CONST_NOT_CONST);
    x.agg = n;
    return x;
}

fn bool iv_ok(IVal x)      { return x.agg != null || x.v.status == ConstStatus.CONST_OK; }
fn bool iv_scalar(IVal x)  { return x.agg == null; }
fn bool iv_float(IVal x)   { return x.agg == null && x.v.is_float; }
fn long iv_int(IVal x)     { return x.v.ival; }   // callers ensure a scalar integer

// Binders per frame. Identity is the pattern node the resolver also stored in
// every use's `resolved`, the same convention pfront_defassign uses: no name
// string is compared, and shadowing across scopes is different nodes in
// different frames, which the chain handles by order.
const usz I_MAX_LOCALS = 64;
const usz I_MAX_ARGS   = 32;
const int  I_MAX_DEPTH  = 64;   // matches ConstEval's own depth cap
const usz  I_FUEL       = 1000000;
const usz  I_MAX_ELEMS  = 65536;   // repeat-expansion cap: `[x; n]` beyond this refuses

struct IFrame
{
    Node*[I_MAX_LOCALS]      names;   // the N_PAT_* node this binding is
    IVal[I_MAX_LOCALS]       vals;
    usz      n;
    IFrame*  up;
}

struct Interp
{
    ConstEval* ev;          // the leaf fast path; op arithmetic and its counters
    Arena*     arena;       // where folded literal trees are built
    IFrame*    frame;       // current frame chain (null outside a call)

    usz fuel;
    usz steps;              // nodes stepped / loop iterations / calls spent
    usz calls;              // frames pushed
    usz frames_now;
    usz max_frames;         // deepest frame chain seen
    usz folds;              // delegated evaluations that produced a value
    usz refused_construct;  // construct outside the model
    usz refused_fuel;
    usz refused_depth;
    usz refused_pattern;    // pattern kind the model does not match

    IVal ctrl_value;        // payload of I_RETURN / I_BREAK
}

fn void Interp.init(Interp* i, ConstEval* ev, Arena* a)
{
    i.ev = ev;
    i.arena = a;
    i.frame = null;
    i.fuel = I_FUEL;
    i.steps = 0;
    i.calls = 0;
    i.frames_now = 0;
    i.max_frames = 0;
    i.folds = 0;
    i.refused_construct = 0;
    i.refused_fuel = 0;
    i.refused_depth = 0;
    i.refused_pattern = 0;
}

fn void Interp.report(Interp* i)
{
    printf("  interp           : %d calls, %d steps (fuel %d), max frames %d, %d folded; refused: %d construct, %d fuel, %d depth, %d pattern\n",
           (int)i.calls, (int)i.steps, (int)i.fuel, (int)i.max_frames,
           (int)i.folds, (int)i.refused_construct, (int)i.refused_fuel,
           (int)i.refused_depth, (int)i.refused_pattern);
}

// One unit of work. False = the budget is gone; every caller turns that into a
// refusal, never into a guessed value.
fn bool Interp.spend(Interp* i)
{
    if (i.fuel == 0) { i.refused_fuel = i.refused_fuel + 1; return false; }
    i.fuel = i.fuel - 1;
    i.steps = i.steps + 1;
    return true;
}

fn void Interp.note_depth(Interp* i)
{
    i.refused_depth = i.refused_depth + 1;
}

// ── the arena: folded literal trees ─────────────────────────────────────────

fn Node* Interp.new_node(Interp* i, Nk k, Node* span)
{
    if (i.arena == null || span == null) { return null; }
    return i.arena.node(k, span.line, span.col);
}

// A scalar literal node for a ConstValue — the same shape constfold's
// make_lit_from builds (width 64 / aux 99 when the span gives nothing better;
// the folder refines the root from its span, internal elements keep the
// default, which is what a folded integer already looks like everywhere).
fn Node* Interp.mk_lit(Interp* i, Node* span, ConstValue v)
{
    if (v.is_float)
    {
        Node* n = i.new_node(Nk.N_EXPR_FLOAT, span);
        if (n != null) { n.p.fval = v.fval; n.p.width = 64; n.effects = 0; }
        return n;
    }
    if (v.is_bool)
    {
        Node* n = i.new_node(Nk.N_EXPR_BOOL, span);
        if (n != null) { n.p.ival = (ulong)(v.ival != 0 ? 1 : 0); n.effects = 0; }
        return n;
    }
    Node* n = i.new_node(Nk.N_EXPR_INT, span);
    if (n != null)
    {
        n.p.ival = (ulong)v.ival;
        n.p.width = 64;
        n.p.aux = 99;   // folded: the width is a default, not a written suffix
        n.p.is_signed = !v.is_unsigned;
        n.effects = 0;
    }
    return n;
}

// Append one element to a folded aggregate under construction. A scalar gets
// a fresh literal node (span = the element it came from), an aggregate links
// its already-folded tree. False = the arena refused.
fn bool Interp.add_elem(Interp* i, Node* agg, IVal el, Node* span)
{
    Node* eln = el.agg != null ? el.agg : i.mk_lit(span, el.v);
    if (eln == null) { return false; }
    return i.arena.add_child(agg, eln);
}

// Element k of a folded aggregate, as an IVal: a nested aggregate IS its node,
// a scalar leaf evaluates through the fast path.
fn IVal Interp.elem_ival(Interp* i, Node* holder, usz k)
{
    if (holder == null || k >= holder.child_count) { return iv_s(pfront_sema::const_err(ConstStatus.CONST_NOT_CONST)); }
    Node* c = holder.child(k);
    if (c == null) { return iv_s(pfront_sema::const_err(ConstStatus.CONST_NOT_CONST)); }
    if (c.kind == Nk.N_EXPR_TUPLE || c.kind == Nk.N_EXPR_ARRAY || c.kind == Nk.N_EXPR_STRUCT_LIT) { return iv_a(c); }
    ConstValue v = i.ev.eval(c, 1);
    return iv_s(v);
}

// ── frames ──────────────────────────────────────────────────────────────────

fn IFrame* Interp.push_frame(Interp* i)
{
    IFrame* f = (IFrame*)malloc(IFrame::size);
    if (f == null) { return i.frame; }   // allocation failure: run on without a scope
    f.n = 0;
    f.up = i.frame;
    for (usz k = 0; k < I_MAX_LOCALS; k++) { f.names[k] = null; }
    i.frame = f;
    i.frames_now = i.frames_now + 1;
    i.calls = i.calls + 1;
    if (i.frames_now > i.max_frames) { i.max_frames = i.frames_now; }
    return f;
}

fn void Interp.pop_frame(Interp* i)
{
    IFrame* f = i.frame;
    if (f == null) { return; }
    i.frame = f.up;
    i.frames_now = i.frames_now - 1;
    free(f);
}

fn bool IFrame.bind(IFrame* f, Node* pat, IVal v)
{
    if (f == null || pat == null) { return false; }
    // A `let` re-executed by a loop rebinds the same pattern node.
    for (usz k = 0; k < f.n; k++)
    {
        if (f.names[k] == pat) { f.vals[k] = v; return true; }
    }
    if (f.n >= I_MAX_LOCALS) { return false; }
    f.names[f.n] = pat;
    f.vals[f.n] = v;
    f.n = f.n + 1;
    return true;
}

fn bool IFrame.lookup(IFrame* f, Node* use_node, IVal* out)
{
    // Uses carry `resolved` → the binder's pattern node. Without it (an
    // unresolved name cannot be a local anyway) the node itself is tried,
    // which keeps a pattern self-reference from crashing the lookup.
    Node* target = use_node.resolved != null ? use_node.resolved : use_node;
    for (IFrame* cur = f; cur != null; cur = cur.up)
    {
        for (usz k = 0; k < cur.n; k++)
        {
            if (cur.names[k] == target) { *out = cur.vals[k]; return true; }
        }
    }
    return false;
}

fn bool IFrame.assign(IFrame* f, Node* use_node, IVal v)
{
    Node* target = use_node.resolved != null ? use_node.resolved : use_node;
    for (IFrame* cur = f; cur != null; cur = cur.up)
    {
        for (usz k = 0; k < cur.n; k++)
        {
            if (cur.names[k] == target) { cur.vals[k] = v; return true; }
        }
    }
    return false;
}

// ── the entries ─────────────────────────────────────────────────────────────

// `e` is a construct ConstEval does not model (a call, control flow, a
// statement). Produce its SCALAR value, or NOT_CONST. An aggregate result is
// NOT_CONST here — the leaf path has no slot for it; constfold's hook goes
// through fold_root, which hands the folder the literal tree itself.
fn ConstValue Interp.const_value(Interp* i, Node* e, int depth)
{
    ConstValue out;
    out.status = ConstStatus.CONST_NOT_CONST;
    out.ival = 0;
    out.fval = 0.0;
    out.is_float = false;
    out.is_bool = false;
    out.is_unsigned = false;
    // Every delegated evaluation runs in a FRESH frame context (see the
    // module comment: probes run one subexpression at a time).
    IFrame* saved_frames = i.frame;
    i.frame = null;
    IVal outv;
    ICtrl c = i.eval_expr(e, depth, &outv);
    i.frame = saved_frames;
    if (c == ICtrl.I_RETURN || c == ICtrl.I_BREAK || c == ICtrl.I_CONTINUE)
    {
        return pfront_sema::const_err(ConstStatus.CONST_NOT_CONST);   // escaped unwind: no value for the caller
    }
    if (outv.agg != null) { return pfront_sema::const_err(ConstStatus.CONST_NOT_CONST); }   // aggregates go through fold_root
    if (outv.v.status == ConstStatus.CONST_OK) { i.folds = i.folds + 1; }
    return outv.v;
}

// The constfold hook: evaluate `n` and hand back the folded node — a literal
// for a scalar, the value's own literal tree for an aggregate. Null = refused;
// the caller keeps its old tree and nothing is folded on a maybe.
fn Node* Interp.fold_root(Interp* i, Node* n, int depth)
{
    if (i.arena == null) { return null; }
    IFrame* saved_frames = i.frame;
    i.frame = null;
    IVal outv;
    ICtrl c = i.eval_expr(n, depth, &outv);
    i.frame = saved_frames;
    if (c != ICtrl.I_NONE) { return null; }
    if (outv.agg != null) { i.folds = i.folds + 1; return outv.agg; }
    if (outv.v.status == ConstStatus.CONST_OK)
    {
        Node* lit = i.mk_lit(n, outv.v);
        if (lit != null) { i.folds = i.folds + 1; }
        return lit;
    }
    return null;
}

// ── enums: tag-only values are scalars ──────────────────────────────────────

// A variant's tag is its DECLARATION INDEX — the same number the AIR 4
// emitter's variant_ord assigns (the parser also seeds p.ival with it, but
// written discriminants overwrite that field, and the emitter never reads
// them for tags, so position is the one source of truth both sides share).
fn bool variant_index(Node* vd, long* out)
{
    if (vd == null || vd.kind != Nk.N_DECL_VARIANT) { return false; }
    Node* en = vd.parent;
    if (en == null || en.kind != Nk.N_DECL_ENUM) { return false; }
    long i = 0;
    for (usz k = 0; k < en.child_count; k++)
    {
        Node* v = en.child(k);
        if (v == null || v.kind != Nk.N_DECL_VARIANT) { continue; }
        if (v == vd) { *out = i; return true; }
        i = i + 1;
    }
    return false;
}

// True when no variant of the enum carries a payload: its values ARE the
// variant index (an i32 scalar, exactly what the emitter lowers). A payload
// enum's values are tagged aggregates — the interpreter refuses those and
// the emitter's runtime machinery keeps them.
fn bool enum_tag_only(Node* en)
{
    if (en == null || en.kind != Nk.N_DECL_ENUM) { return false; }
    for (usz k = 0; k < en.child_count; k++)
    {
        Node* v = en.child(k);
        if (v == null || v.kind != Nk.N_DECL_VARIANT) { continue; }
        for (usz j = 0; j < v.child_count; j++)
        {
            Node* c = v.child(j);
            if (c != null && pfront_core::is_type(c.kind)) { return false; }
        }
    }
    return true;
}

// ── expressions ─────────────────────────────────────────────────────────────

fn ICtrl Interp.eval_expr(Interp* i, Node* n, int depth, IVal* out)
{
    *out = iv_s(pfront_sema::const_err(ConstStatus.CONST_NOT_CONST));
    if (n == null) { return ICtrl.I_NONE; }
    if (depth > I_MAX_DEPTH) { i.note_depth(); return ICtrl.I_NONE; }
    if (!i.spend()) { return ICtrl.I_NONE; }

    switch (n.kind)
    {
        case Nk.N_EXPR_IDENT:
        {
            // A local first (frame chain), a const decl second — through the
            // interpreter, so an aggregate-valued const (`const P = mkpair()`)
            // destructures and projects —, anything else through the fast path.
            IVal lv;
            if (i.frame != null && i.frame.lookup(n, &lv)) { *out = lv; return ICtrl.I_NONE; }
            if (n.resolved != null && n.resolved.kind == Nk.N_DECL_VARIANT)
            {
                // A tag-only enum variant IS its index: the same scalar the
                // emitter lowers the ident to. A payload enum's value is a
                // tagged aggregate — folding it to a bare index would lie.
                long ix = 0;
                if (enum_tag_only(n.resolved.parent) && variant_index(n.resolved, &ix))
                {
                    *out = iv_s(pfront_sema::const_int(ix));
                    return ICtrl.I_NONE;
                }
                i.refused_construct = i.refused_construct + 1;
                return ICtrl.I_NONE;
            }
            if (n.resolved != null && n.resolved.kind == Nk.N_DECL_CONST)
            {
                Node* init = n.resolved.child_count > 0 ? n.resolved.child(n.resolved.child_count - 1) : null;
                if (init != null && pfront_core::is_expr(init.kind))
                {
                    ICtrl cc = i.eval_expr(init, depth + 1, out);
                    return cc;
                }
                return ICtrl.I_NONE;
            }
            *out = iv_s(i.ev.eval(n, depth + 1));
            return ICtrl.I_NONE;
        }
        case Nk.N_EXPR_INT:
        case Nk.N_EXPR_FLOAT:
        case Nk.N_EXPR_BOOL:
        case Nk.N_EXPR_CHAR:
        {
            *out = iv_s(i.ev.eval(n, depth + 1));
            return ICtrl.I_NONE;
        }
        case Nk.N_EXPR_BINARY:
        {
            IVal a;
            ICtrl ca = i.eval_expr(n.child(0), depth + 1, &a);
            if (ca != ICtrl.I_NONE) { return ca; }
            if (!iv_ok(a) || a.agg != null) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
            // `and` / `or` short-circuit: the right operand of a decided
            // left side is not evaluated at all.
            Tk op = (Tk)n.p.op;
            if (op == Tk.TOKEN_KW_AND)
            {
                if (a.v.ival == 0) { *out = iv_s(pfront_sema::const_bool(false)); return ICtrl.I_NONE; }
            }
            if (op == Tk.TOKEN_KW_OR)
            {
                if (a.v.ival != 0) { *out = iv_s(pfront_sema::const_bool(true)); return ICtrl.I_NONE; }
            }
            IVal b;
            ICtrl cb = i.eval_expr(n.child(1), depth + 1, &b);
            if (cb != ICtrl.I_NONE) { return cb; }
            if (!iv_ok(b) || b.agg != null) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
            if (a.v.is_float || b.v.is_float) { return ICtrl.I_NONE; }   // float arithmetic stays out of the value domain
            *out = iv_s(i.ev.apply_binop(n, a.v, b.v));
            return ICtrl.I_NONE;
        }
        case Nk.N_EXPR_UNARY:
        {
            IVal a;
            ICtrl ca = i.eval_expr(n.child(0), depth + 1, &a);
            if (ca != ICtrl.I_NONE) { return ca; }
            if (!iv_ok(a) || a.agg != null) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
            if (a.v.is_float) { return ICtrl.I_NONE; }
            Tk uop = (Tk)n.p.op;
            if (uop == Tk.TOKEN_BANG || uop == Tk.TOKEN_KW_NOT) { *out = iv_s(pfront_sema::const_bool(a.v.ival == 0)); return ICtrl.I_NONE; }
            if (uop == Tk.TOKEN_TILDE)
            {
                ConstValue t = pfront_sema::const_int((long)(~(ulong)a.v.ival));
                t.is_unsigned = a.v.is_unsigned;
                *out = iv_s(t);
                return ICtrl.I_NONE;
            }
            if (a.v.ival == -9223372036854775807L - 1)
            {
                i.ev.overflows = i.ev.overflows + 1;
                *out = iv_s(pfront_sema::const_err(ConstStatus.CONST_OVERFLOW));
                return ICtrl.I_NONE;
            }
            *out = iv_s(pfront_sema::const_int(-a.v.ival));
            return ICtrl.I_NONE;
        }
        case Nk.N_EXPR_CAST:
        {
            // A cast in constant position truncates (pfront_sema's rule):
            // `300 as u8` is 44, and an unrecognised target refuses rather
            // than folding to the untruncated value.
            IVal inner;
            ICtrl ca = i.eval_expr(n.child(0), depth + 1, &inner);
            if (ca != ICtrl.I_NONE) { return ca; }
            if (!iv_ok(inner)) { return ICtrl.I_NONE; }
            if (inner.agg != null) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
            if (inner.v.is_float) { *out = inner; return ICtrl.I_NONE; }
            int bits = 0;
            bool sg = true;
            if (!i.ev.int_type_of(n.type_ann, &bits, &sg)) { return ICtrl.I_NONE; }
            ConstValue cast = pfront_sema::const_int(pfront_sema::truncate_to(inner.v.ival, bits, sg));
            cast.is_unsigned = !sg;
            *out = iv_s(cast);
            return ICtrl.I_NONE;
        }
        case Nk.N_EXPR_TUPLE:
        {
            // An aggregate value is its folded literal tree: elements left to
            // right, each a value, the node rebuilt fresh in the arena.
            if (!i.spend()) { return ICtrl.I_NONE; }
            Node* tup = i.new_node(Nk.N_EXPR_TUPLE, n);
            if (tup == null) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
            for (usz k = 0; k < n.child_count; k++)
            {
                IVal el;
                ICtrl ce2 = i.eval_expr(n.child(k), depth + 1, &el);
                if (ce2 != ICtrl.I_NONE) { return ce2; }
                if (!iv_ok(el)) { return ICtrl.I_NONE; }
                if (!i.add_elem(tup, el, n.child(k))) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
            }
            *out = iv_a(tup);
            return ICtrl.I_NONE;
        }
        case Nk.N_EXPR_ARRAY:
        {
            if (!i.spend()) { return ICtrl.I_NONE; }
            Node* arr = i.new_node(Nk.N_EXPR_ARRAY, n);
            if (arr == null) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
            if (n.p.aux == 8)   // ARRAY_REPEAT: children are [element, count]
            {
                if (n.child_count < 2) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
                IVal el;
                ICtrl ce2 = i.eval_expr(n.child(0), depth + 1, &el);
                if (ce2 != ICtrl.I_NONE) { return ce2; }
                if (!iv_ok(el)) { return ICtrl.I_NONE; }
                IVal cnt;
                ICtrl cc = i.eval_expr(n.child(1), depth + 1, &cnt);
                if (cc != ICtrl.I_NONE) { return cc; }
                if (!iv_ok(cnt) || cnt.agg != null || cnt.v.is_float || cnt.v.is_bool) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
                if (cnt.v.ival < 0 || (ulong)cnt.v.ival > I_MAX_ELEMS) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
                for (ulong k = 0; k < (ulong)cnt.v.ival; k++)
                {
                    if (!i.spend()) { return ICtrl.I_NONE; }   // fuel bounds the expansion
                    if (!i.add_elem(arr, el, n.child(0))) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
                }
            }
            else
            {
                for (usz k = 0; k < n.child_count; k++)
                {
                    IVal el;
                    ICtrl ce2 = i.eval_expr(n.child(k), depth + 1, &el);
                    if (ce2 != ICtrl.I_NONE) { return ce2; }
                    if (!iv_ok(el)) { return ICtrl.I_NONE; }
                    if (!i.add_elem(arr, el, n.child(k))) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
                }
            }
            *out = iv_a(arr);
            return ICtrl.I_NONE;
        }
        case Nk.N_EXPR_STRUCT_LIT:
        {
            if (!i.spend()) { return ICtrl.I_NONE; }
            // Two forms share the node kind: the LITERAL (`Pt { x: 1 }`,
            // child[0] is the type name, resolved to the struct decl) and
            // the UPDATE (`p { x: 5 }`, child[0] is a VALUE — the resolver
            // tells them apart by what the head resolves to). An update
            // starts from the base's fields and applies the written ones.
            bool upd = n.child_count > 0 && n.child(0) != null &&
                       n.child(0).kind == Nk.N_EXPR_IDENT &&
                       n.child(0).resolved != null &&
                       n.child(0).resolved.kind != Nk.N_DECL_STRUCT &&
                       n.child(0).resolved.kind != Nk.N_DECL_UNION;
            Node* lit = i.new_node(Nk.N_EXPR_STRUCT_LIT, n);
            if (lit == null) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
            lit.name_id = n.name_id;
            lit.type_ann = n.type_ann;
            lit.type_slot = n.type_slot;   // qualified-literal marker (`mod.Type { ... }`)
            lit.resolved = n.resolved;   // the emitter dispatches on the struct DECL
            if (!upd)
            {
                if (n.child_count < 1 || n.child(0) == null || n.child(0).kind != Nk.N_EXPR_IDENT) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
                Node* nm = i.new_node(Nk.N_EXPR_IDENT, n.child(0));
                if (nm == null) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
                nm.name_id = n.child(0).name_id;
                nm.p.sptr = n.child(0).p.sptr;
                nm.p.slen = n.child(0).p.slen;
                nm.resolved = n.child(0).resolved;
                if (!i.arena.add_child(lit, nm)) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
            }
            else
            {
                // The base value: every field it carries seeds the new value.
                IVal base;
                ICtrl cb = i.eval_expr(n.child(0), depth + 1, &base);
                if (cb != ICtrl.I_NONE) { return cb; }
                if (!iv_ok(base) || base.agg == null || base.agg.kind != Nk.N_EXPR_STRUCT_LIT) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
                for (usz f = 1; f < base.agg.child_count; f++)
                {
                    Node* bfi = base.agg.child(f);
                    if (bfi == null || bfi.kind != Nk.N_EXPR_FIELD_INIT || bfi.child_count < 1) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
                    IVal bv = i.elem_ival(bfi, 0);   // the FI's VALUE child, not the wrapper
                    if (!iv_ok(bv)) { return ICtrl.I_NONE; }
                    Node* nfi = i.new_node(Nk.N_EXPR_FIELD_INIT, bfi);
                    if (nfi == null) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
                    nfi.name_id = bfi.name_id;
                    nfi.p.sptr = bfi.p.sptr;
                    nfi.p.slen = bfi.p.slen;
                    Node* vn = bv.agg != null ? bv.agg : i.mk_lit(bfi.child(0), bv.v);
                    if (vn == null || !i.arena.add_child(nfi, vn) || !i.arena.add_child(lit, nfi)) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
                }
            }
            for (usz k = 1; k < n.child_count; k++)
            {
                Node* fi = n.child(k);
                if (fi == null || fi.kind != Nk.N_EXPR_FIELD_INIT || fi.child_count < 1) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
                IVal fv;
                ICtrl cv2 = i.eval_expr(fi.child(0), depth + 1, &fv);
                if (cv2 != ICtrl.I_NONE) { return cv2; }
                if (!iv_ok(fv)) { return ICtrl.I_NONE; }
                Node* nfi = i.new_node(Nk.N_EXPR_FIELD_INIT, fi);
                if (nfi == null) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
                nfi.name_id = fi.name_id;
                nfi.p.sptr = fi.p.sptr;
                nfi.p.slen = fi.p.slen;
                nfi.resolved = fi.resolved;
                Node* vn = fv.agg != null ? fv.agg : i.mk_lit(fi.child(0), fv.v);
                if (vn == null) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
                if (!i.arena.add_child(nfi, vn)) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
                // A written field replaces a seeded one (updates) or joins
                // the literal's field list.
                usz at = lit.child_count;
                for (usz f = 1; f < lit.child_count; f++)
                {
                    Node* ef = lit.child(f);
                    if (ef != null && ef.kind == Nk.N_EXPR_FIELD_INIT && ef.name_id == fi.name_id) { at = f; break; }
                }
                if (at == lit.child_count) { if (!i.arena.add_child(lit, nfi)) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; } }
                else { lit.set_child(at, nfi); }
            }
            *out = iv_a(lit);
            return ICtrl.I_NONE;
        }
        case Nk.N_EXPR_FIELD:
        {
            // receiver.field, or the numeric tuple projection `t.0`
            // (aux == 1, the index in p.ival). The base must be an
            // aggregate value; a scalar has no members.
            IVal base;
            ICtrl cb = i.eval_expr(n.child(0), depth + 1, &base);
            if (cb != ICtrl.I_NONE) { return cb; }
            if (!iv_ok(base)) { return ICtrl.I_NONE; }
            if (base.agg == null) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
            if (n.p.aux == 1)
            {
                long ix = (long)n.p.ival;
                if (base.agg.kind == Nk.N_EXPR_TUPLE && ix >= 0 && (ulong)ix < base.agg.child_count)
                {
                    *out = i.elem_ival(base.agg, (usz)ix);
                    return ICtrl.I_NONE;
                }
                i.refused_construct = i.refused_construct + 1;
                return ICtrl.I_NONE;
            }
            if (base.agg.kind == Nk.N_EXPR_STRUCT_LIT)
            {
                for (usz k = 1; k < base.agg.child_count; k++)
                {
                    Node* fi = base.agg.child(k);
                    if (fi != null && fi.kind == Nk.N_EXPR_FIELD_INIT && fi.name_id == n.name_id)
                    {
                        *out = i.elem_ival(fi, 0);
                        return ICtrl.I_NONE;
                    }
                }
            }
            i.refused_construct = i.refused_construct + 1;
            return ICtrl.I_NONE;
        }
        case Nk.N_EXPR_INDEX:
        {
            // base[ix]: the base must be a folded array value, the index a
            // scalar integer in range.
            IVal base;
            ICtrl cb = i.eval_expr(n.child(0), depth + 1, &base);
            if (cb != ICtrl.I_NONE) { return cb; }
            if (!iv_ok(base)) { return ICtrl.I_NONE; }
            if (base.agg == null || base.agg.kind != Nk.N_EXPR_ARRAY) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
            IVal ix;
            ICtrl ci = i.eval_expr(n.child(1), depth + 1, &ix);
            if (ci != ICtrl.I_NONE) { return ci; }
            if (!iv_ok(ix) || ix.agg != null || ix.v.is_float || ix.v.is_bool) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
            if (ix.v.ival < 0 || (ulong)ix.v.ival >= base.agg.child_count) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
            *out = i.elem_ival(base.agg, (usz)ix.v.ival);
            return ICtrl.I_NONE;
        }
        case Nk.N_EXPR_CALL:
        {
            return i.call_value(n, depth, out);
        }
        case Nk.N_EXPR_IF:
        {
            IVal cond;
            ICtrl cc = i.eval_expr(n.child(0), depth + 1, &cond);
            if (cc != ICtrl.I_NONE) { return cc; }
            if (!iv_ok(cond) || cond.agg != null || !cond.v.is_bool) { return ICtrl.I_NONE; }
            if (cond.v.ival != 0)
            {
                ICtrl ct = i.eval_expr(n.child(1), depth + 1, out);
                if (ct == ICtrl.I_NOVALUE) { *out = iv_s(pfront_sema::const_err(ConstStatus.CONST_NOT_CONST)); return ICtrl.I_NOVALUE; }
                return ct;
            }
            if (n.child_count > 2)
            {
                ICtrl ce2 = i.eval_expr(n.child(2), depth + 1, out);
                if (ce2 == ICtrl.I_NOVALUE) { *out = iv_s(pfront_sema::const_err(ConstStatus.CONST_NOT_CONST)); return ICtrl.I_NOVALUE; }
                return ce2;
            }
            return ICtrl.I_NOVALUE;   // no else taken: unit, by design
        }
        case Nk.N_EXPR_MATCH:
        {
            IVal scrut;
            ICtrl cs = i.eval_expr(n.child(0), depth + 1, &scrut);
            if (cs != ICtrl.I_NONE) { return cs; }
            if (!iv_ok(scrut)) { return ICtrl.I_NONE; }
            for (usz k = 1; k < n.child_count; k++)
            {
                Node* arm = n.child(k);
                if (arm == null || arm.kind != Nk.N_MATCH_ARM) { continue; }
                // arm children: [pattern, (guard), body]
                Node* pat = arm.child_count > 0 ? arm.child(0) : null;
                Node* body = arm.child_count > 0 ? arm.child(arm.child_count - 1) : null;
                Node* guard = arm.child_count > 2 ? arm.child(1) : null;
                i.push_frame();
                bool matched = i.match_one(pat, scrut, depth);
                if (matched && guard != null)
                {
                    IVal g;
                    ICtrl cg = i.eval_expr(guard.child(0), depth + 1, &g);
                    matched = cg == ICtrl.I_NONE && iv_ok(g) && g.agg == null &&
                              g.v.is_bool && g.v.ival != 0;
                }
                if (matched)
                {
                    ICtrl cb = ICtrl.I_NONE;
                    if (body != null)
                    {
                        cb = i.eval_expr(body, depth + 1, out);
                        if (cb == ICtrl.I_NOVALUE) { *out = iv_s(pfront_sema::const_err(ConstStatus.CONST_NOT_CONST)); cb = ICtrl.I_NOVALUE; }
                    }
                    i.pop_frame();
                    return cb;
                }
                i.pop_frame();
            }
            return ICtrl.I_NONE;   // no arm took it: refusal, the caller's fallback
        }
        case Nk.N_BLOCK:
        {
            return i.exec_block(n, depth, out);
        }
        case Nk.N_EXPR_WHILE:
        {
            ICtrl cl = i.exec_loop(n, depth, out);
            if (cl == ICtrl.I_NONE) { *out = iv_s(pfront_sema::const_err(ConstStatus.CONST_NOT_CONST)); }
            return cl;   // I_NOVALUE when it completed; a refusal propagates
        }
        case Nk.N_EXPR_FOR:
        {
            ICtrl cf = i.exec_for(n, depth, out);
            if (cf == ICtrl.I_NONE) { *out = iv_s(pfront_sema::const_err(ConstStatus.CONST_NOT_CONST)); }
            return cf;
        }
        case Nk.N_EXPR_LOOP:
        {
            ICtrl cl = i.exec_loop_forever(n, depth, out);
            if (cl == ICtrl.I_NONE && iv_ok(i.ctrl_value))
            {
                // `break e` carried the loop's value.
                *out = i.ctrl_value;
                return ICtrl.I_NONE;
            }
            if (cl == ICtrl.I_NONE) { *out = iv_s(pfront_sema::const_err(ConstStatus.CONST_NOT_CONST)); }
            return cl;
        }
        case Nk.N_EXPR_ASSIGN:
        {
            ICtrl cs = i.exec_assign(n, depth, out);
            return cs;   // the assigned value is in *out on success
        }
        case Nk.N_STMT_ASSIGN:
        case Nk.N_STMT_COMPOUND_ASSIGN:
        {
            return i.exec_assign(n, depth, out);   // I_NOVALUE on success
        }
        case Nk.N_DECL_LET:
        {
            return i.exec_let(n, depth);   // I_NOVALUE once bound
        }
        case Nk.N_STMT_RETURN:
        {
            if (n.child_count > 0)
            {
                IVal v;
                ICtrl cv = i.eval_expr(n.child(0), depth + 1, &v);
                if (cv == ICtrl.I_NOVALUE) { i.ctrl_value = iv_s(pfront_sema::const_err(ConstStatus.CONST_NOT_CONST)); return ICtrl.I_RETURN; }
                if (cv != ICtrl.I_NONE || !iv_ok(v)) { i.ctrl_value = iv_s(pfront_sema::const_err(ConstStatus.CONST_NOT_CONST)); return ICtrl.I_RETURN; }
                i.ctrl_value = v;
            }
            else { i.ctrl_value = iv_s(pfront_sema::const_err(ConstStatus.CONST_NOT_CONST)); }
            return ICtrl.I_RETURN;
        }
        case Nk.N_STMT_BREAK:
        {
            if (n.child_count > 0)
            {
                IVal v;
                ICtrl cv = i.eval_expr(n.child(0), depth + 1, &v);
                if (cv == ICtrl.I_NONE && iv_ok(v)) { i.ctrl_value = v; }
                else { i.ctrl_value = iv_s(pfront_sema::const_err(ConstStatus.CONST_NOT_CONST)); }
            }
            else { i.ctrl_value = iv_s(pfront_sema::const_err(ConstStatus.CONST_NOT_CONST)); }
            return ICtrl.I_BREAK;
        }
        case Nk.N_STMT_CONTINUE:
        {
            return ICtrl.I_CONTINUE;
        }
        case Nk.N_STMT_EXPR:
        {
            if (n.child_count > 0)
            {
                IVal v;
                ICtrl cv = i.eval_expr(n.child(0), depth + 1, &v);
                if (cv == ICtrl.I_NONE && iv_ok(v)) { return ICtrl.I_NOVALUE; }   // value computed, discarded
                if (cv != ICtrl.I_NONE) { return cv == ICtrl.I_NOVALUE ? ICtrl.I_NOVALUE : cv; }
                // The statement's expression refused: the statement's effect
                // is unknown, and enclosing constructs must not paper over it.
                return ICtrl.I_NONE;
            }
            return ICtrl.I_NOVALUE;
        }
        default:
        {
            // First-class function values, strings, `defer`, syscalls, alloc,
            // unsafe, quote/splice, enum payloads: outside the model. Refuse —
            // the caller falls back to NOT_CONST.
            i.refused_construct = i.refused_construct + 1;
            return ICtrl.I_NONE;
        }
    }
}

// ── statements and blocks ───────────────────────────────────────────────────

// A block's value is its trailing expression, and ONLY when every statement
// before it evaluated (or legitimately produced no value). A refused child
// poisons the whole block: the folder probes blocks out of context, and a
// truncated run must never look like a value.
fn ICtrl Interp.exec_block(Interp* i, Node* blk, int depth, IVal* out)
{
    i.push_frame();
    *out = iv_s(pfront_sema::const_err(ConstStatus.CONST_NOT_CONST));
    for (usz k = 0; k < blk.child_count; k++)
    {
        Node* s = blk.child(k);
        if (s == null) { continue; }
        IVal v;
        ICtrl cs = i.eval_expr(s, depth + 1, &v);
        if (cs == ICtrl.I_RETURN || cs == ICtrl.I_BREAK || cs == ICtrl.I_CONTINUE) { i.pop_frame(); return cs; }
        if (cs == ICtrl.I_NONE && !iv_ok(v))
        {
            i.pop_frame();
            *out = iv_s(pfront_sema::const_err(ConstStatus.CONST_NOT_CONST));
            return ICtrl.I_NONE;   // a refused child poisons the block
        }
        if (cs == ICtrl.I_NONE && iv_ok(v)) { *out = v; }   // the chain's value is its last successful expression
        // I_NOVALUE: the statement legitimately produced nothing; go on.
    }
    i.pop_frame();
    return (out.agg != null || out.v.status == ConstStatus.CONST_OK) ? ICtrl.I_NONE : ICtrl.I_NOVALUE;
}

fn ICtrl Interp.exec_let(Interp* i, Node* let, int depth)
{
    Node* pat = let.child_count > 0 ? let.child(0) : null;
    Node* init = let.child_count > 1 ? let.child(1) : null;
    if (pat == null) { i.refused_pattern = i.refused_pattern + 1; return ICtrl.I_NONE; }
    IVal v;
    ICtrl cv = init != null ? i.eval_expr(init, depth + 1, &v) : ICtrl.I_NONE;
    if (cv != ICtrl.I_NONE || !iv_ok(v)) { return ICtrl.I_NONE; }   // refused initialiser poisons
    // No call frame in scope: this let is a folder's probe of a statement
    // out of context. A binding with no scope to live in has no value.
    if (i.frame == null) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
    if (!i.match_one(pat, v, depth)) { i.refused_pattern = i.refused_pattern + 1; return ICtrl.I_NONE; }
    return ICtrl.I_NOVALUE;
}

fn Tk compound_base_op(Tk t)
{
    switch (t)
    {
        case Tk.TOKEN_PLUSEQ:    return Tk.TOKEN_PLUS;
        case Tk.TOKEN_MINUSEQ:   return Tk.TOKEN_MINUS;
        case Tk.TOKEN_STAREQ:    return Tk.TOKEN_STAR;
        case Tk.TOKEN_SLASHEQ:   return Tk.TOKEN_SLASH;
        case Tk.TOKEN_PERCENTEQ: return Tk.TOKEN_PERCENT;
        case Tk.TOKEN_AMPEQ:     return Tk.TOKEN_AMP;
        case Tk.TOKEN_PIPEEQ:    return Tk.TOKEN_PIPE;
        case Tk.TOKEN_LSHIFTEQ:  return Tk.TOKEN_LSHIFT;
        case Tk.TOKEN_RSHIFTEQ:  return Tk.TOKEN_RSHIFT;
        default: return t;
    }
}

fn ICtrl Interp.exec_assign(Interp* i, Node* asn, int depth, IVal* out)
{
    *out = iv_s(pfront_sema::const_err(ConstStatus.CONST_NOT_CONST));
    Node* lhs = asn.child_count > 0 ? asn.child(0) : null;
    Node* rhs = asn.child_count > 1 ? asn.child(1) : null;
    if (lhs == null || lhs.kind != Nk.N_EXPR_IDENT) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
    IVal nv;
    ICtrl cv = rhs != null ? i.eval_expr(rhs, depth + 1, &nv) : ICtrl.I_NONE;
    if (cv == ICtrl.I_NOVALUE) { return ICtrl.I_NONE; }   // no value to assign: refusal
    if (cv != ICtrl.I_NONE || !iv_ok(nv)) { return ICtrl.I_NONE; }
    if (asn.kind == Nk.N_STMT_COMPOUND_ASSIGN)
    {
        // `x += e` on an aggregate is a type error the checker already
        // refuses; the interpreter models scalar read-modify-write only.
        if (nv.agg != null) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
        IVal old;
        if (i.frame == null || !i.frame.lookup(lhs, &old) || old.agg != null) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
        if (old.v.is_float || nv.v.is_float) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
        // apply_binop reads the operator from the node's p.op; compound
        // assigns carry `+=`-style tokens there, so swap in the base op for
        // the call and restore.
        int saved = asn.p.op;
        asn.p.op = (int)compound_base_op((Tk)saved);
        ConstValue r = i.ev.apply_binop(asn, old.v, nv.v);
        asn.p.op = saved;
        if (r.status != ConstStatus.CONST_OK) { *out = iv_s(r); return ICtrl.I_NONE; }
        nv = iv_s(r);
    }
    if (i.frame == null || !i.frame.assign(lhs, nv)) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
    if (asn.kind == Nk.N_EXPR_ASSIGN) { *out = nv; return ICtrl.I_NONE; }
    return ICtrl.I_NOVALUE;   // statement-position assign: no value, by design
}

// ── loops ───────────────────────────────────────────────────────────────────

fn ICtrl Interp.exec_loop(Interp* i, Node* whl, int depth, IVal* out)
{
    // while: [cond, body]
    Node* body = whl.child_count > 1 ? whl.child(1) : null;
    while (true)
    {
        if (!i.spend()) { return ICtrl.I_NONE; }
        IVal cond;
        ICtrl cc = i.eval_expr(whl.child(0), depth + 1, &cond);
        if (cc == ICtrl.I_NOVALUE) { return ICtrl.I_NONE; }   // the condition has to be a value
        if (cc != ICtrl.I_NONE || !iv_ok(cond) || cond.agg != null || !cond.v.is_bool) { return ICtrl.I_NONE; }
        if (cond.v.ival == 0) { return ICtrl.I_NOVALUE; }   // completed, by design
        ICtrl cb = body != null ? i.eval_expr(body, depth + 1, out) : ICtrl.I_NOVALUE;
        if (cb == ICtrl.I_RETURN || cb == ICtrl.I_BREAK) { return cb; }
        if (cb == ICtrl.I_NONE) { return ICtrl.I_NONE; }   // a refused body poisons the loop
        // I_CONTINUE and I_NOVALUE both fall through to the next trip.
    }
}

fn ICtrl Interp.exec_loop_forever(Interp* i, Node* lp, int depth, IVal* out)
{
    Node* body = lp.child_count > 0 ? lp.child(0) : null;
    while (true)
    {
        if (!i.spend()) { i.ctrl_value = iv_s(pfront_sema::const_err(ConstStatus.CONST_NOT_CONST)); return ICtrl.I_NONE; }
        ICtrl cb = body != null ? i.eval_expr(body, depth + 1, out) : ICtrl.I_NOVALUE;
        if (cb == ICtrl.I_RETURN) { return cb; }
        if (cb == ICtrl.I_BREAK)
        {
            // `break e` carried the loop's value (read by the LOOP case).
            return ICtrl.I_NOVALUE;
        }
        if (cb == ICtrl.I_NONE) { return ICtrl.I_NONE; }   // refused body
        // I_CONTINUE: next trip.
    }
}

fn ICtrl Interp.exec_for(Interp* i, Node* forr, int depth, IVal* out)
{
    // for: [pattern, iterable, body]
    Node* pat = forr.child_count > 0 ? forr.child(0) : null;
    Node* iterable = forr.child_count > 1 ? forr.child(1) : null;
    Node* body = forr.child_count > 2 ? forr.child(2) : null;
    if (pat == null || pat.kind != Nk.N_PAT_IDENT) { i.refused_pattern = i.refused_pattern + 1; return ICtrl.I_NONE; }
    if (iterable == null || iterable.kind != Nk.N_EXPR_RANGE) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
    // range: [lo, (hi), (by step)] — a missing hi is an open range, which
    // never terminates in constant land: refuse it up front.
    if (iterable.child_count < 2) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
    IVal lo;
    ICtrl cl = i.eval_expr(iterable.child(0), depth + 1, &lo);
    if (cl != ICtrl.I_NONE || !iv_ok(lo) || lo.agg != null || lo.v.is_float) { return ICtrl.I_NONE; }
    IVal hi;
    ICtrl ch = i.eval_expr(iterable.child(1), depth + 1, &hi);
    if (ch != ICtrl.I_NONE || !iv_ok(hi) || hi.agg != null || hi.v.is_float) { return ICtrl.I_NONE; }
    long step = 1;
    bool inclusive = (iterable.flags & pfront_core::NF_INCLUSIVE) != 0;
    if (iterable.child_count > 2)
    {
        IVal st;
        ICtrl cst = i.eval_expr(iterable.child(2), depth + 1, &st);
        if (cst != ICtrl.I_NONE || !iv_ok(st) || st.agg != null || st.v.is_float) { return ICtrl.I_NONE; }
        if (st.v.ival == 0) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
        step = st.v.ival;
    }
    // `hi = LONG_MAX` with an inclusive bound overflows the +1: refuse rather
    // than wrap into a wrong, finite trip count.
    if (inclusive && hi.v.ival == 9223372036854775807L) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
    long end = inclusive ? hi.v.ival + 1 : hi.v.ival;
    i.push_frame();
    ICtrl outcome = ICtrl.I_NOVALUE;   // completed, by design
    for (long v = lo.v.ival; step > 0 ? v < end : v > end; v = v + step)
    {
        if (!i.spend()) { outcome = ICtrl.I_NONE; break; }
        i.frame.bind(pat, iv_s(pfront_sema::const_int(v)));
        ICtrl cb = body != null ? i.eval_expr(body, depth + 1, out) : ICtrl.I_NOVALUE;
        if (cb == ICtrl.I_RETURN || cb == ICtrl.I_BREAK) { outcome = cb; break; }
        if (cb == ICtrl.I_NONE) { outcome = ICtrl.I_NONE; break; }   // a refused body poisons the loop
        // I_CONTINUE and I_NOVALUE: next trip.
    }
    i.pop_frame();
    return outcome;
}

// ── calls and patterns ──────────────────────────────────────────────────────

fn ICtrl Interp.call_value(Interp* i, Node* call, int depth, IVal* out)
{
    *out = iv_s(pfront_sema::const_err(ConstStatus.CONST_NOT_CONST));
    Node* callee = call.child_count > 0 ? call.child(0) : null;
    Node* fndecl = callee != null && callee.kind == Nk.N_EXPR_IDENT &&
                   callee.resolved != null && callee.resolved.kind == Nk.N_DECL_FN
                 ? callee.resolved : null;
    if (fndecl == null)
    {
        // Extern fns, methods, first-class function values: outside the model.
        i.refused_construct = i.refused_construct + 1;
        return ICtrl.I_NONE;
    }
    IVal[I_MAX_ARGS] args;
    usz argc = 0;
    for (usz k = 1; k < call.child_count; k++)
    {
        IVal a;
        ICtrl ca = i.eval_expr(call.child(k), depth + 1, &a);
        if (ca == ICtrl.I_NOVALUE) { return ICtrl.I_NONE; }   // an argument must be a value
        if (ca != ICtrl.I_NONE || !iv_ok(a)) { return ICtrl.I_NONE; }
        if (argc < I_MAX_ARGS) { args[argc] = a; argc = argc + 1; }
        else { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
    }
    // Clause selection: the first clause whose pattern matches the argument
    // values AND whose guard, if written, holds.
    for (usz k = 0; k < fndecl.child_count; k++)
    {
        Node* clause = fndecl.child(k);
        if (clause == null || clause.kind != Nk.N_CLAUSE) { continue; }
        Node* pat = clause.child_count > 0 ? clause.child(0) : null;
        Node* body = clause.child_count > 0 ? clause.child(clause.child_count - 1) : null;
        Node* guard = null;
        for (usz g = 1; g + 1 < clause.child_count; g++)
        {
            if (clause.child(g) != null && clause.child(g).kind == Nk.N_GUARD) { guard = clause.child(g); break; }
        }
        i.push_frame();
        bool matched = i.match_args(pat, &args[0], argc, depth);
        if (matched && guard != null)
        {
            IVal g;
            ICtrl cg = i.eval_expr(guard.child(0), depth + 1, &g);
            matched = cg == ICtrl.I_NONE && iv_ok(g) && g.agg == null &&
                      g.v.is_bool && g.v.ival != 0;
        }
        if (!matched) { i.pop_frame(); continue; }
        ICtrl cb = ICtrl.I_NONE;
        if (body != null) { cb = i.eval_expr(body, depth + 1, out); }
        i.pop_frame();
        if (cb == ICtrl.I_RETURN)
        {
            if (!iv_ok(i.ctrl_value)) { *out = iv_s(pfront_sema::const_err(ConstStatus.CONST_NOT_CONST)); return ICtrl.I_NONE; }
            *out = i.ctrl_value;
            return ICtrl.I_NONE;
        }
        if (cb == ICtrl.I_BREAK || cb == ICtrl.I_CONTINUE) { return ICtrl.I_NONE; }   // unwind past the frame: no value
        if (cb == ICtrl.I_NOVALUE || !iv_ok(*out))
        {
            // A unit body (or a refused one): no value to fold.
            *out = iv_s(pfront_sema::const_err(ConstStatus.CONST_NOT_CONST));
            return ICtrl.I_NONE;
        }
        return ICtrl.I_NONE;   // *out holds the value
    }
    return ICtrl.I_NONE;   // no clause matched
}

// Does one clause pattern bind `argc` argument values? Binds into the CURRENT
// frame (the caller pushed one). A tuple pattern matches the argument list
// element by element; a single pattern matches a single argument — and a
// nested tuple subpattern then matches an AGGREGATE argument value.
fn bool Interp.match_args(Interp* i, Node* pat, IVal* args, usz argc, int depth)
{
    if (pat == null) { return false; }
    if (pat.kind == Nk.N_PAT_TUPLE)
    {
        if (pat.child_count != argc) { return false; }
        for (usz k = 0; k < argc; k++)
        {
            if (!i.match_one(pat.child(k), args[k], depth)) { return false; }
        }
        return true;
    }
    if (argc != 1) { return false; }
    return i.match_one(pat, args[0], depth);
}

// Match one pattern against one value, BINDING ident patterns into the
// current frame. False = no match (or a pattern the model does not carry —
// counted in refused_pattern). Scalar comparisons need two scalars; an
// aggregate pattern needs an aggregate value of the same shape; both refuse
// the mismatch honestly rather than guessing.
fn bool Interp.match_one(Interp* i, Node* pat, IVal v, int depth)
{
    if (pat == null) { return false; }
    switch (pat.kind)
    {
        case Nk.N_PAT_WILDCARD:
            return true;
        case Nk.N_PAT_IDENT:
            return i.frame != null && i.frame.bind(pat, v);
        case Nk.N_PAT_LITERAL:
        {
            if (!iv_scalar(v)) { return false; }
            IVal lv;
            ICtrl cl = i.eval_expr(pat.child(0), depth + 1, &lv);
            if (cl != ICtrl.I_NONE || !iv_ok(lv) || lv.agg != null) { return false; }
            if (lv.v.is_float || v.v.is_float) { return false; }
            return lv.v.ival == v.v.ival;
        }
        case Nk.N_PAT_RANGE:
        {
            if (!iv_scalar(v)) { return false; }
            if (pat.child_count < 2) { return false; }
            // Endpoints are written as literals but arrive wrapped in
            // pat-literal nodes; unwrap before evaluating them as expressions.
            Node* loe = pat.child(0);
            Node* hie = pat.child(1);
            if (loe != null && loe.kind == Nk.N_PAT_LITERAL) { loe = loe.child_count > 0 ? loe.child(0) : null; }
            if (hie != null && hie.kind == Nk.N_PAT_LITERAL) { hie = hie.child_count > 0 ? hie.child(0) : null; }
            IVal lo;
            ICtrl cl = i.eval_expr(loe, depth + 1, &lo);
            if (cl != ICtrl.I_NONE || !iv_ok(lo) || lo.agg != null || lo.v.is_float) { return false; }
            IVal hi;
            ICtrl ch = i.eval_expr(hie, depth + 1, &hi);
            if (ch != ICtrl.I_NONE || !iv_ok(hi) || hi.agg != null || hi.v.is_float) { return false; }
            bool inclusive = (pat.flags & pfront_core::NF_INCLUSIVE) != 0;
            if (inclusive) { return v.v.ival >= lo.v.ival && v.v.ival <= hi.v.ival; }
            return v.v.ival >= lo.v.ival && v.v.ival < hi.v.ival;
        }
        case Nk.N_PAT_TUPLE:
        {
            if (v.agg == null || v.agg.kind != Nk.N_EXPR_TUPLE) { return false; }
            if (pat.child_count != v.agg.child_count) { return false; }
            for (usz k = 0; k < pat.child_count; k++)
            {
                if (!i.match_one(pat.child(k), i.elem_ival(v.agg, k), depth)) { return false; }
            }
            return true;
        }
        case Nk.N_PAT_STRUCT:
        {
            // children: N_PAT_FIELD (name_id + subpattern), maybe N_PAT_REST.
            // A struct pattern lists the fields it cares about; unlisted
            // fields are unconstrained (the rows semantics), `..` is the
            // explicit rest.
            if (v.agg == null || v.agg.kind != Nk.N_EXPR_STRUCT_LIT) { return false; }
            for (usz k = 0; k < pat.child_count; k++)
            {
                Node* pc = pat.child(k);
                if (pc == null) { return false; }
                if (pc.kind == Nk.N_PAT_REST) { continue; }
                // The NAMED form (`Pt { x, y }`) carries the type path as its
                // first child (N_MODULE_PATH); the anonymous form has none.
                // Either way only fields and rests constrain the match.
                if (pc.kind != Nk.N_PAT_FIELD)
                {
                    if (pc.kind == Nk.N_MODULE_PATH) { continue; }
                    i.refused_pattern = i.refused_pattern + 1;
                    return false;
                }
                bool found = false;
                for (usz f = 1; f < v.agg.child_count; f++)
                {
                    Node* fi = v.agg.child(f);
                    if (fi != null && fi.kind == Nk.N_EXPR_FIELD_INIT && fi.name_id == pc.name_id)
                    {
                        if (!i.match_one(pc.child(0), i.elem_ival(fi, 0), depth)) { return false; }
                        found = true;
                        break;
                    }
                }
                if (!found) { return false; }
            }
            return true;
        }
        case Nk.N_PAT_ARRAY:
        {
            // children: subpatterns, maybe one bare N_PAT_REST (`..`). With a
            // rest, the patterns before it match a prefix and the patterns
            // after it match a suffix; without one the lengths must agree.
            if (v.agg == null || v.agg.kind != Nk.N_EXPR_ARRAY) { return false; }
            usz rest_at = pat.child_count;
            for (usz k = 0; k < pat.child_count; k++)
            {
                Node* pc = pat.child(k);
                if (pc != null && pc.kind == Nk.N_PAT_REST) { rest_at = k; break; }
            }
            usz suffix = pat.child_count - rest_at - (usz)(rest_at < pat.child_count ? 1 : 0);
            if (rest_at == pat.child_count && pat.child_count != v.agg.child_count) { return false; }
            if (rest_at < pat.child_count && pat.child_count - 1 > v.agg.child_count) { return false; }
            for (usz k = 0; k < rest_at; k++)
            {
                if (!i.match_one(pat.child(k), i.elem_ival(v.agg, k), depth)) { return false; }
            }
            for (usz k = 0; k < suffix; k++)
            {
                usz vk = v.agg.child_count - suffix + k;
                if (!i.match_one(pat.child(rest_at + 1 + k), i.elem_ival(v.agg, vk), depth)) { return false; }
            }
            return true;
        }
        case Nk.N_PAT_OR:
        {
            // First alternative that matches wins. A failed alternative may
            // have bound its idents already; those bindings linger in the
            // frame — the matched arm's own bindings are what the body
            // reads, and referencing an alternative's binder the match did
            // not take is a name-resolution error the checker owns.
            for (usz k = 0; k < pat.child_count; k++)
            {
                Node* alt = pat.child(k);
                if (alt == null) { continue; }
                if (i.match_one(alt, v, depth)) { return true; }
            }
            return false;
        }
        case Nk.N_PAT_REF:
        {
            // `&x` / `&mut x`: constant values are immutable, so the
            // reference binds the value — match the inner pattern.
            if (pat.child_count < 1) { return false; }
            bool r = i.match_one(pat.child(0), v, depth);
            printf("DBG ref match -> %d kind=%d\n", (int)r, (int)pat.child(0).kind);
            return r;
        }
        case Nk.N_MODULE_PATH:
        {
            // A bare variant pattern (`| Add ->`): the resolver bound the
            // path to the variant decl; the value is the variant's tag.
            Node* vd = pat.resolved;
            if (vd == null || vd.kind != Nk.N_DECL_VARIANT) { i.refused_pattern = i.refused_pattern + 1; return false; }
            if (!enum_tag_only(vd.parent)) { return false; }   // payload enum: the value is an aggregate this match cannot see
            long ix = 0;
            if (!variant_index(vd, &ix)) { return false; }
            return iv_scalar(v) && v.v.ival == ix;
        }
        case Nk.N_PAT_VARIANT:
        {
            // `| Circle(r) ->`: child[0] is the variant path, the rest are
            // payload subpatterns. A tag-only enum has no payload to bind;
            // payload patterns need the tagged-aggregate value model.
            // The resolver binds the variant on the N_PAT_VARIANT node
            // itself (the dump shows `pat-variant 'Add' -> variant 'Add'`);
            // the path child's own resolution is the fallback.
            Node* vd = pat.resolved != null && pat.resolved.kind == Nk.N_DECL_VARIANT ? pat.resolved : null;
            if (vd == null)
            {
                Node* path = pat.child_count > 0 ? pat.child(0) : null;
                if (path != null && path.resolved != null && path.resolved.kind == Nk.N_DECL_VARIANT) { vd = path.resolved; }
            }
            if (vd == null) { i.refused_pattern = i.refused_pattern + 1; return false; }
            if (pat.child_count > 1 || !enum_tag_only(vd.parent))
            {
                i.refused_pattern = i.refused_pattern + 1;
                return false;
            }
            long ix = 0;
            if (!variant_index(vd, &ix)) { return false; }
            return iv_scalar(v) && v.v.ival == ix;
        }
        default:
            i.refused_pattern = i.refused_pattern + 1;
            return false;
    }
}

// ── the purity gate ─────────────────────────────────────────────────────────

// A callee is interp-foldable when its WRITTEN effect row lists no effects.
// A row is a promise to the caller: folding a call to a fn declared `! [IO]`
// would silently skip the IO the runtime would have performed, so a non-empty
// row refuses even when the body happens to be effectless. No written row
// means inferred: the body walk refuses every construct the interpreter
// cannot model, so only genuinely pure bodies produce values. `! []` is the
// explicitly-pure row and passes.
fn bool fn_decl_pure(Node* fndecl)
{
    Node* sig = fndecl.type_ann;
    if (sig == null || sig.kind != Nk.N_TY_FN) { return false; }   // no signature: refuse
    for (usz k = 0; k < sig.child_count; k++)
    {
        Node* ch = sig.child(k);
        if (ch == null || ch.kind != Nk.N_TY_EFFECT_ROW) { continue; }
        for (usz j = 0; j < ch.child_count; j++)
        {
            Node* el = ch.child(j);
            if (el != null && el.kind == Nk.N_TY_EFFECT_ELEM) { return false; }   // names an effect (or an open tail)
        }
        return true;   // `! []`: explicitly pure
    }
    return true;   // no written row: inferred, gated by the body walk
}

// The hook pfront_constfold's fallback uses: this call may go to the
// interpreter. The compiler marks every call EFF_IO until the effect fixpoint
// proves otherwise, and the fixpoint stamps fns, not call sites — so the
// node's own effects bit cannot decide this. The interpreter can, and its
// refusals make the verdict sound: any construct outside the model (syscalls,
// alloc, first-class functions) refuses, and a refused call folds nothing.
// Extern fns have no body to step and are refused by name.
fn bool call_is_foldable(Node* call, Interp* i)
{
    if (i == null) { return false; }   // no interpreter attached: today's behaviour
    if (call == null || call.kind != Nk.N_EXPR_CALL || call.child_count < 1) { return false; }
    Node* callee = call.child(0);
    if (callee == null || callee.kind != Nk.N_EXPR_IDENT || callee.resolved == null) { return false; }
    if (callee.resolved.kind != Nk.N_DECL_FN) { return false; }   // externs, methods, values: refused
    return fn_decl_pure(callee.resolved);
}

// The constfold root hook for the constructs ConstEval cannot represent: a
// call (scalar or aggregate result), a projection or an index (aggregate
// results). Refusal → null → the caller keeps its tree.
fn Node* interp_fold(Node* n, Interp* i, Arena* a)
{
    if (i == null || a == null || n == null) { return null; }
    if (n.kind != Nk.N_EXPR_CALL && n.kind != Nk.N_EXPR_FIELD &&
        n.kind != Nk.N_EXPR_INDEX && n.kind != Nk.N_EXPR_MATCH) { return null; }
    if (n.kind == Nk.N_EXPR_CALL && !call_is_foldable(n, i)) { return null; }
    return i.fold_root(n, 1);
}
