// ============================================================================
// pfront_interp.c3 — the const-eval interpreter (Phase 4 item 1, slice 1)
// ----------------------------------------------------------------------------
// `pfront_sema::ConstEval` folds pure expressions: it has no environment, so a
// binding, a loop or a call is CONST_NOT_CONST and the value it names is left
// to runtime. Pride constants are computed by FUNCTIONS (spec: a `const`
// initialiser is any expression), so this module steps the typed AST the way
// the abstract machine would: a frame chain of binder→value bindings, clause
// selection by pattern match, and control flow (if / match / while / for /
// loop) with a fuel counter instead of unbounded iteration.
//
// The split of labour is the design's point:
//
//   * this module owns STRUCTURE — bindings, frames, calls, control flow,
//     pattern matching. Anything with an environment goes through here;
//   * `ConstEval` stays the LEAF fast path — literals, operator arithmetic
//     (`apply_binop`, with its overflow / div-zero / bad-shift accounting),
//     casts and truncation, const-decl indirection. The interpreter delegates
//     every leaf back to the same `ConstEval` instance its owner attached, so
//     the E3032/3034/3035 diagnostics and their dedup bookkeeping are produced
//     exactly once, by exactly the code that produced them before.
//
// Soundness rests on two rules this module exists to enforce.
//
// FIRST: the interpreter only ever returns a value or a refusal. A construct
// it does not model (calls through first-class function values, aggregates,
// `defer`, anything effectful) refuses, and the refusal bubbles up as
// CONST_NOT_CONST — the caller falls back to today's behaviour and nothing is
// folded on a maybe. Divergence is bounded by fuel, not by faith.
//
// SECOND, and the subtler one: a PARTIAL evaluation is a refusal, never a
// value. A block whose loop bound would not evaluate, a binding whose
// initialiser refused, an `if` whose taken branch refused — none of these may
// report the values computed so far, because the folder that consumes this
// module probes subexpressions out of context and would rewrite real code
// with the truncated result (a loop whose bound refused collapses to zero
// trips; the binding after it still "has" its initial value). The ICtrl
// tri-state carries the difference: I_NOVALUE is a construct that legitimately
// produces no value (a statement-position loop, a `let`), I_NONE with a
// NOT_CONST slot is a refusal, and everything between propagates as one.
//
// Slice 1 models scalars only: int / uint / bool / char, passed and returned,
// bound by ident / literal / range / wildcard / unit-tuple patterns. Aggregates
// (tuples as values, arrays, structs) and enum payloads come with slice 2; the
// refusal counters in `report()` name what was left on the table.
// ============================================================================

module pfront_interp;

import pfront_lex;
import pfront_core;
import pfront_sema;

alias Tk           = pfront_lex::TokenType;
alias Nk           = pfront_core::NodeKind;
alias Node         = pfront_core::PNode;
alias ConstValue   = pfront_sema::ConstValue;
alias ConstStatus  = pfront_sema::ConstStatus;
alias ConstEval    = pfront_sema::ConstEval;

extern fn void* malloc(usz size);
extern fn void  free(void* p);
extern fn int   printf(char* fmt, ...);

// How an evaluation ended.
//
//   I_NONE    — a value is in the slot (CONST_OK), or the slot is NOT_CONST
//               and the evaluation REFUSED. Callers must read the slot's
//               status to tell those apart; a refusal poisons every enclosing
//               construct.
//   I_NOVALUE — the construct legitimately produces no value (a statement-
//               position loop, a completed `let`, a unit body). Not a refusal:
//               it must not poison a block, but it gives no value either.
//   I_BREAK / I_CONTINUE / I_RETURN — unwind to the construct that consumes
//               them; I_RETURN / I_BREAK carry their payload, if any, in
//               Interp.ctrl_value.
enum ICtrl : int { I_NONE, I_NOVALUE, I_BREAK, I_CONTINUE, I_RETURN }

// Binders per frame. Identity is the pattern node the resolver also stored in
// every use's `resolved`, the same convention pfront_defassign uses: no name
// string is compared, and shadowing across scopes is different nodes in
// different frames, which the chain handles by order.
const usz I_MAX_LOCALS = 64;
const usz I_MAX_ARGS   = 32;
const int  I_MAX_DEPTH  = 64;   // matches ConstEval's own depth cap
const usz  I_FUEL       = 1000000;

struct IFrame
{
    Node*[I_MAX_LOCALS]      names;   // the N_PAT_* node this binding is
    ConstValue[I_MAX_LOCALS] vals;
    usz      n;
    IFrame*  up;
}

struct Interp
{
    ConstEval* ev;          // the leaf fast path; op arithmetic and its counters
    IFrame*    frame;       // current frame chain (null outside a call)

    usz fuel;
    usz steps;              // nodes stepped / loop iterations / calls spent
    usz calls;              // frames pushed
    usz frames_now;
    usz max_frames;         // deepest frame chain seen
    usz folds;              // delegated evaluations that produced a value
    usz refused_construct;  // construct outside the slice-1 model
    usz refused_fuel;
    usz refused_depth;
    usz refused_pattern;    // pattern kind slice 1 does not match

    ConstValue ctrl_value;  // payload of I_RETURN / I_BREAK
}

fn void Interp.init(Interp* i, ConstEval* ev)
{
    i.ev = ev;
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

fn bool IFrame.bind(IFrame* f, Node* pat, ConstValue v)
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

fn bool IFrame.lookup(IFrame* f, Node* use_node, ConstValue* out)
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

fn bool IFrame.assign(IFrame* f, Node* use_node, ConstValue v)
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

// ── the entry ConstEval delegates to ────────────────────────────────────────

// `e` is a construct ConstEval does not model (a call, control flow, a
// statement). Produce its value, or NOT_CONST.
fn ConstValue Interp.const_value(Interp* i, Node* e, int depth)
{
    ConstValue out;
    out.status = ConstStatus.CONST_NOT_CONST;
    out.ival = 0;
    out.fval = 0.0;
    out.is_float = false;
    out.is_bool = false;
    out.is_unsigned = false;
    // Every delegated evaluation runs in a FRESH frame context. The folder
    // probes subexpressions one at a time (a `let`, then an `assign`), and a
    // probe that kept or saw a previous probe's bindings would write across
    // evaluations. Save, clear, restore: a call starts from no frames, a
    // binding outside a call refuses, and whatever a refused probe pushed is
    // discarded here.
    IFrame* saved_frames = i.frame;
    i.frame = null;
    ICtrl c = i.eval_expr(e, depth, &out);
    i.frame = saved_frames;
    if (c == ICtrl.I_RETURN || c == ICtrl.I_BREAK || c == ICtrl.I_CONTINUE)
    {
        return pfront_sema::const_err(ConstStatus.CONST_NOT_CONST);   // escaped unwind: no value for the caller
    }
    if (out.status == ConstStatus.CONST_OK) { i.folds = i.folds + 1; }
    return out;
}

// ── expressions ─────────────────────────────────────────────────────────────

fn ICtrl Interp.eval_expr(Interp* i, Node* n, int depth, ConstValue* out)
{
    *out = pfront_sema::const_err(ConstStatus.CONST_NOT_CONST);
    if (n == null) { return ICtrl.I_NONE; }
    if (depth > I_MAX_DEPTH) { i.note_depth(); return ICtrl.I_NONE; }
    if (!i.spend()) { return ICtrl.I_NONE; }

    switch (n.kind)
    {
        case Nk.N_EXPR_IDENT:
        {
            // A local first (frame chain), a const decl second (the fast
            // path recurses into the decl's initialiser).
            ConstValue lv;
            if (i.frame != null && i.frame.lookup(n, &lv)) { *out = lv; return ICtrl.I_NONE; }
            *out = i.ev.eval(n, depth + 1);
            return ICtrl.I_NONE;
        }
        case Nk.N_EXPR_INT:
        case Nk.N_EXPR_FLOAT:
        case Nk.N_EXPR_BOOL:
        case Nk.N_EXPR_CHAR:
        {
            *out = i.ev.eval(n, depth + 1);
            return ICtrl.I_NONE;
        }
        case Nk.N_EXPR_BINARY:
        {
            ConstValue a;
            ICtrl ca = i.eval_expr(n.child(0), depth + 1, &a);
            if (ca != ICtrl.I_NONE || a.status != ConstStatus.CONST_OK) { return ca; }
            // `and` / `or` short-circuit: the right operand of a decided
            // left side is not evaluated at all.
            Tk op = (Tk)n.p.op;
            if (op == Tk.TOKEN_KW_AND)
            {
                if (a.ival == 0) { *out = pfront_sema::const_bool(false); return ICtrl.I_NONE; }
            }
            if (op == Tk.TOKEN_KW_OR)
            {
                if (a.ival != 0) { *out = pfront_sema::const_bool(true); return ICtrl.I_NONE; }
            }
            ConstValue b;
            ICtrl cb = i.eval_expr(n.child(1), depth + 1, &b);
            if (cb != ICtrl.I_NONE || b.status != ConstStatus.CONST_OK) { return cb; }
            if (a.is_float || b.is_float) { return ICtrl.I_NONE; }   // float arithmetic stays out of slice 1's value domain
            *out = i.ev.apply_binop(n, a, b);
            return ICtrl.I_NONE;
        }
        case Nk.N_EXPR_UNARY:
        {
            ConstValue a;
            ICtrl ca = i.eval_expr(n.child(0), depth + 1, &a);
            if (ca != ICtrl.I_NONE || a.status != ConstStatus.CONST_OK) { return ca; }
            if (a.is_float) { return ICtrl.I_NONE; }
            Tk uop = (Tk)n.p.op;
            if (uop == Tk.TOKEN_BANG || uop == Tk.TOKEN_KW_NOT) { *out = pfront_sema::const_bool(a.ival == 0); return ICtrl.I_NONE; }
            if (uop == Tk.TOKEN_TILDE)
            {
                ConstValue t = pfront_sema::const_int((long)(~(ulong)a.ival));
                t.is_unsigned = a.is_unsigned;
                *out = t;
                return ICtrl.I_NONE;
            }
            if (a.ival == -9223372036854775807L - 1)
            {
                i.ev.overflows = i.ev.overflows + 1;
                *out = pfront_sema::const_err(ConstStatus.CONST_OVERFLOW);
                return ICtrl.I_NONE;
            }
            *out = pfront_sema::const_int(-a.ival);
            return ICtrl.I_NONE;
        }
        case Nk.N_EXPR_CAST:
        {
            // A cast in constant position truncates (pfront_sema's rule):
            // `300 as u8` is 44, and an unrecognised target refuses rather
            // than folding to the untruncated value.
            ConstValue inner;
            ICtrl ca = i.eval_expr(n.child(0), depth + 1, &inner);
            if (ca != ICtrl.I_NONE || inner.status != ConstStatus.CONST_OK) { return ca; }
            if (inner.is_float) { *out = inner; return ICtrl.I_NONE; }
            int bits = 0;
            bool sg = true;
            if (!i.ev.int_type_of(n.type_ann, &bits, &sg)) { return ICtrl.I_NONE; }
            ConstValue cast = pfront_sema::const_int(pfront_sema::truncate_to(inner.ival, bits, sg));
            cast.is_unsigned = !sg;
            *out = cast;
            return ICtrl.I_NONE;
        }
        case Nk.N_EXPR_CALL:
        {
            return i.call_value(n, depth, out);
        }
        case Nk.N_EXPR_IF:
        {
            ConstValue cond;
            ICtrl cc = i.eval_expr(n.child(0), depth + 1, &cond);
            if (cc != ICtrl.I_NONE || cond.status != ConstStatus.CONST_OK) { return cc; }
            if (!cond.is_bool) { return ICtrl.I_NONE; }
            if (cond.ival != 0)
            {
                ICtrl ct = i.eval_expr(n.child(1), depth + 1, out);
                if (ct == ICtrl.I_NOVALUE) { *out = pfront_sema::const_err(ConstStatus.CONST_NOT_CONST); return ICtrl.I_NOVALUE; }
                return ct;
            }
            if (n.child_count > 2)
            {
                ICtrl ce = i.eval_expr(n.child(2), depth + 1, out);
                if (ce == ICtrl.I_NOVALUE) { *out = pfront_sema::const_err(ConstStatus.CONST_NOT_CONST); return ICtrl.I_NOVALUE; }
                return ce;
            }
            return ICtrl.I_NOVALUE;   // no else taken: unit, by design
        }
        case Nk.N_EXPR_MATCH:
        {
            ConstValue scrut;
            ICtrl cs = i.eval_expr(n.child(0), depth + 1, &scrut);
            if (cs != ICtrl.I_NONE || scrut.status != ConstStatus.CONST_OK) { return cs; }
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
                    ConstValue g;
                    ICtrl cg = i.eval_expr(guard.child(0), depth + 1, &g);
                    matched = cg == ICtrl.I_NONE && g.status == ConstStatus.CONST_OK &&
                              g.is_bool && g.ival != 0;
                }
                if (matched)
                {
                    ICtrl cb = ICtrl.I_NONE;
                    if (body != null)
                    {
                        cb = i.eval_expr(body, depth + 1, out);
                        if (cb == ICtrl.I_NOVALUE) { *out = pfront_sema::const_err(ConstStatus.CONST_NOT_CONST); cb = ICtrl.I_NOVALUE; }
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
            if (cl == ICtrl.I_NONE) { *out = pfront_sema::const_err(ConstStatus.CONST_NOT_CONST); }
            return cl;   // I_NOVALUE when it completed; a refusal propagates
        }
        case Nk.N_EXPR_FOR:
        {
            ICtrl cf = i.exec_for(n, depth, out);
            if (cf == ICtrl.I_NONE) { *out = pfront_sema::const_err(ConstStatus.CONST_NOT_CONST); }
            return cf;
        }
        case Nk.N_EXPR_LOOP:
        {
            ICtrl cl = i.exec_loop_forever(n, depth, out);
            if (cl == ICtrl.I_NONE && i.ctrl_value.status == ConstStatus.CONST_OK)
            {
                // `break e` carried the loop's value.
                *out = i.ctrl_value;
                return ICtrl.I_NONE;
            }
            if (cl == ICtrl.I_NONE) { *out = pfront_sema::const_err(ConstStatus.CONST_NOT_CONST); }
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
                ConstValue v;
                ICtrl cv = i.eval_expr(n.child(0), depth + 1, &v);
                if (cv == ICtrl.I_NOVALUE) { i.ctrl_value = pfront_sema::const_err(ConstStatus.CONST_NOT_CONST); return ICtrl.I_RETURN; }
                if (cv != ICtrl.I_NONE || v.status != ConstStatus.CONST_OK) { i.ctrl_value = pfront_sema::const_err(ConstStatus.CONST_NOT_CONST); return ICtrl.I_RETURN; }
                i.ctrl_value = v;
            }
            else { i.ctrl_value = pfront_sema::const_err(ConstStatus.CONST_NOT_CONST); }
            return ICtrl.I_RETURN;
        }
        case Nk.N_STMT_BREAK:
        {
            if (n.child_count > 0)
            {
                ConstValue v;
                ICtrl cv = i.eval_expr(n.child(0), depth + 1, &v);
                if (cv == ICtrl.I_NONE && v.status == ConstStatus.CONST_OK) { i.ctrl_value = v; }
                else { i.ctrl_value = pfront_sema::const_err(ConstStatus.CONST_NOT_CONST); }
            }
            else { i.ctrl_value = pfront_sema::const_err(ConstStatus.CONST_NOT_CONST); }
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
                ConstValue v;
                ICtrl cv = i.eval_expr(n.child(0), depth + 1, &v);
                if (cv == ICtrl.I_NONE && v.status == ConstStatus.CONST_OK) { return ICtrl.I_NOVALUE; }   // value computed, discarded
                if (cv != ICtrl.I_NONE) { return cv == ICtrl.I_NOVALUE ? ICtrl.I_NOVALUE : cv; }
                // The statement's expression refused: the statement's effect
                // is unknown, and enclosing constructs must not paper over it.
                return ICtrl.I_NONE;
            }
            return ICtrl.I_NOVALUE;
        }
        default:
        {
            // Aggregates, first-class function values, strings, `defer`,
            // syscalls, alloc, unsafe, quote/splice: outside the slice-1
            // model. Refuse — the caller falls back to NOT_CONST.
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
fn ICtrl Interp.exec_block(Interp* i, Node* blk, int depth, ConstValue* out)
{
    i.push_frame();
    *out = pfront_sema::const_err(ConstStatus.CONST_NOT_CONST);
    for (usz k = 0; k < blk.child_count; k++)
    {
        Node* s = blk.child(k);
        if (s == null) { continue; }
        ConstValue v;
        ICtrl cs = i.eval_expr(s, depth + 1, &v);
        if (cs == ICtrl.I_RETURN || cs == ICtrl.I_BREAK || cs == ICtrl.I_CONTINUE) { i.pop_frame(); return cs; }
        if (cs == ICtrl.I_NONE && v.status != ConstStatus.CONST_OK)
        {
            i.pop_frame();
            *out = pfront_sema::const_err(ConstStatus.CONST_NOT_CONST);
            return ICtrl.I_NONE;   // a refused child poisons the block
        }
        if (cs == ICtrl.I_NONE && v.status == ConstStatus.CONST_OK) { *out = v; }   // the chain's value is its last successful expression
        // I_NOVALUE: the statement legitimately produced nothing; go on.
    }
    i.pop_frame();
    return out.status == ConstStatus.CONST_OK ? ICtrl.I_NONE : ICtrl.I_NOVALUE;
}

fn ICtrl Interp.exec_let(Interp* i, Node* let, int depth)
{
    Node* pat = let.child_count > 0 ? let.child(0) : null;
    Node* init = let.child_count > 1 ? let.child(1) : null;
    if (pat == null || pat.kind != Nk.N_PAT_IDENT) { i.refused_pattern = i.refused_pattern + 1; return ICtrl.I_NONE; }
    ConstValue v;
    ICtrl cv = init != null ? i.eval_expr(init, depth + 1, &v) : ICtrl.I_NONE;
    if (cv != ICtrl.I_NONE || v.status != ConstStatus.CONST_OK) { return ICtrl.I_NONE; }   // refused initialiser poisons
    // No call frame in scope: this let is a folder's probe of a statement
    // out of context. A binding with no scope to live in has no value.
    if (i.frame == null) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
    i.frame.bind(pat, v);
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

fn ICtrl Interp.exec_assign(Interp* i, Node* asn, int depth, ConstValue* out)
{
    *out = pfront_sema::const_err(ConstStatus.CONST_NOT_CONST);
    Node* lhs = asn.child_count > 0 ? asn.child(0) : null;
    Node* rhs = asn.child_count > 1 ? asn.child(1) : null;
    if (lhs == null || lhs.kind != Nk.N_EXPR_IDENT) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
    ConstValue nv;
    ICtrl cv = rhs != null ? i.eval_expr(rhs, depth + 1, &nv) : ICtrl.I_NONE;
    if (cv == ICtrl.I_NOVALUE) { return ICtrl.I_NONE; }   // no value to assign: refusal
    if (cv != ICtrl.I_NONE || nv.status != ConstStatus.CONST_OK) { return ICtrl.I_NONE; }
    if (asn.kind == Nk.N_STMT_COMPOUND_ASSIGN)
    {
        ConstValue old;
        if (i.frame == null || !i.frame.lookup(lhs, &old)) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
        if (old.is_float || nv.is_float) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
        // apply_binop reads the operator from the node's p.op; compound
        // assigns carry `+=`-style tokens there, so swap in the base op for
        // the call and restore.
        int saved = asn.p.op;
        asn.p.op = (int)compound_base_op((Tk)saved);
        ConstValue r = i.ev.apply_binop(asn, old, nv);
        asn.p.op = saved;
        if (r.status != ConstStatus.CONST_OK) { *out = r; return ICtrl.I_NONE; }
        nv = r;
    }
    if (i.frame == null || !i.frame.assign(lhs, nv)) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
    if (asn.kind == Nk.N_EXPR_ASSIGN) { *out = nv; return ICtrl.I_NONE; }
    return ICtrl.I_NOVALUE;   // statement-position assign: no value, by design
}

// ── loops ───────────────────────────────────────────────────────────────────

fn ICtrl Interp.exec_loop(Interp* i, Node* whl, int depth, ConstValue* out)
{
    // while: [cond, body]
    Node* body = whl.child_count > 1 ? whl.child(1) : null;
    while (true)
    {
        if (!i.spend()) { return ICtrl.I_NONE; }
        ConstValue cond;
        ICtrl cc = i.eval_expr(whl.child(0), depth + 1, &cond);
        if (cc == ICtrl.I_NOVALUE) { return ICtrl.I_NONE; }   // the condition has to be a value
        if (cc != ICtrl.I_NONE || cond.status != ConstStatus.CONST_OK || !cond.is_bool) { return ICtrl.I_NONE; }
        if (cond.ival == 0) { return ICtrl.I_NOVALUE; }   // completed, by design
        ICtrl cb = body != null ? i.eval_expr(body, depth + 1, out) : ICtrl.I_NOVALUE;
        if (cb == ICtrl.I_RETURN || cb == ICtrl.I_BREAK) { return cb; }
        if (cb == ICtrl.I_NONE) { return ICtrl.I_NONE; }   // a refused body poisons the loop
        // I_CONTINUE and I_NOVALUE both fall through to the next trip.
    }
}

fn ICtrl Interp.exec_loop_forever(Interp* i, Node* lp, int depth, ConstValue* out)
{
    Node* body = lp.child_count > 0 ? lp.child(0) : null;
    while (true)
    {
        if (!i.spend()) { i.ctrl_value = pfront_sema::const_err(ConstStatus.CONST_NOT_CONST); return ICtrl.I_NONE; }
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

fn ICtrl Interp.exec_for(Interp* i, Node* forr, int depth, ConstValue* out)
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
    ConstValue lo;
    ICtrl cl = i.eval_expr(iterable.child(0), depth + 1, &lo);
    if (cl != ICtrl.I_NONE || lo.status != ConstStatus.CONST_OK || lo.is_float) { return ICtrl.I_NONE; }
    ConstValue hi;
    ICtrl ch = i.eval_expr(iterable.child(1), depth + 1, &hi);
    if (ch != ICtrl.I_NONE || hi.status != ConstStatus.CONST_OK || hi.is_float) { return ICtrl.I_NONE; }
    long step = 1;
    bool inclusive = (iterable.flags & pfront_core::NF_INCLUSIVE) != 0;
    if (iterable.child_count > 2)
    {
        ConstValue st;
        ICtrl cst = i.eval_expr(iterable.child(2), depth + 1, &st);
        if (cst != ICtrl.I_NONE || st.status != ConstStatus.CONST_OK || st.is_float) { return ICtrl.I_NONE; }
        if (st.ival == 0) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
        step = st.ival;
    }
    // `hi = LONG_MAX` with an inclusive bound overflows the +1: refuse rather
    // than wrap into a wrong, finite trip count.
    if (inclusive && hi.ival == 9223372036854775807L) { i.refused_construct = i.refused_construct + 1; return ICtrl.I_NONE; }
    long end = inclusive ? hi.ival + 1 : hi.ival;
    i.push_frame();
    ICtrl outcome = ICtrl.I_NOVALUE;   // completed, by design
    for (long v = lo.ival; step > 0 ? v < end : v > end; v = v + step)
    {
        if (!i.spend()) { outcome = ICtrl.I_NONE; break; }
        i.frame.bind(pat, pfront_sema::const_int(v));
        ICtrl cb = body != null ? i.eval_expr(body, depth + 1, out) : ICtrl.I_NOVALUE;
        if (cb == ICtrl.I_RETURN || cb == ICtrl.I_BREAK) { outcome = cb; break; }
        if (cb == ICtrl.I_NONE) { outcome = ICtrl.I_NONE; break; }   // a refused body poisons the loop
        // I_CONTINUE and I_NOVALUE: next trip.
    }
    i.pop_frame();
    return outcome;
}

// ── calls and patterns ──────────────────────────────────────────────────────

fn ICtrl Interp.call_value(Interp* i, Node* call, int depth, ConstValue* out)
{
    *out = pfront_sema::const_err(ConstStatus.CONST_NOT_CONST);
    Node* callee = call.child_count > 0 ? call.child(0) : null;
    Node* fndecl = callee != null && callee.kind == Nk.N_EXPR_IDENT &&
                   callee.resolved != null && callee.resolved.kind == Nk.N_DECL_FN
                 ? callee.resolved : null;
    if (fndecl == null)
    {
        // Extern fns, methods, first-class function values: not slice 1.
        i.refused_construct = i.refused_construct + 1;
        return ICtrl.I_NONE;
    }
    ConstValue[I_MAX_ARGS] args;
    usz argc = 0;
    for (usz k = 1; k < call.child_count; k++)
    {
        ConstValue a;
        ICtrl ca = i.eval_expr(call.child(k), depth + 1, &a);
        if (ca == ICtrl.I_NOVALUE) { return ICtrl.I_NONE; }   // an argument must be a value
        if (ca != ICtrl.I_NONE || a.status != ConstStatus.CONST_OK) { return ICtrl.I_NONE; }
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
            ConstValue g;
            ICtrl cg = i.eval_expr(guard.child(0), depth + 1, &g);
            matched = cg == ICtrl.I_NONE && g.status == ConstStatus.CONST_OK &&
                      g.is_bool && g.ival != 0;
        }
        if (!matched) { i.pop_frame(); continue; }
        ICtrl cb = ICtrl.I_NONE;
        if (body != null) { cb = i.eval_expr(body, depth + 1, out); }
        i.pop_frame();
        if (cb == ICtrl.I_RETURN) { *out = i.ctrl_value; return ICtrl.I_NONE; }
        if (cb == ICtrl.I_BREAK || cb == ICtrl.I_CONTINUE) { return ICtrl.I_NONE; }   // unwind past the frame: no value
        if (cb == ICtrl.I_NOVALUE || (*out).status != ConstStatus.CONST_OK)
        {
            // A unit body (or a refused one): no value to fold.
            *out = pfront_sema::const_err(ConstStatus.CONST_NOT_CONST);
            return ICtrl.I_NONE;
        }
        return ICtrl.I_NONE;   // *out holds the value
    }
    return ICtrl.I_NONE;   // no clause matched
}

// Does one clause pattern bind `argc` argument values? Binds into the CURRENT
// frame (the caller pushed one). Patterns slice 1 matches: ident, wildcard,
// literal, unit tuple (0 args), flat tuple of those.
fn bool Interp.match_args(Interp* i, Node* pat, ConstValue* args, usz argc, int depth)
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

fn bool Interp.match_one(Interp* i, Node* pat, ConstValue v, int depth)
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
            ConstValue lv;
            ICtrl cl = i.eval_expr(pat.child(0), depth + 1, &lv);
            if (cl != ICtrl.I_NONE || lv.status != ConstStatus.CONST_OK) { return false; }
            if (lv.is_float || v.is_float) { return false; }
            return lv.ival == v.ival;
        }
        case Nk.N_PAT_RANGE:
        {
            if (pat.child_count < 2) { return false; }
            // Endpoints are written as literals but arrive wrapped in
            // pat-literal nodes; unwrap before evaluating them as expressions.
            Node* loe = pat.child(0);
            Node* hie = pat.child(1);
            if (loe != null && loe.kind == Nk.N_PAT_LITERAL) { loe = loe.child_count > 0 ? loe.child(0) : null; }
            if (hie != null && hie.kind == Nk.N_PAT_LITERAL) { hie = hie.child_count > 0 ? hie.child(0) : null; }
            ConstValue lo;
            ICtrl cl = i.eval_expr(loe, depth + 1, &lo);
            if (cl != ICtrl.I_NONE || lo.status != ConstStatus.CONST_OK || lo.is_float) { return false; }
            ConstValue hi;
            ICtrl ch = i.eval_expr(hie, depth + 1, &hi);
            if (ch != ICtrl.I_NONE || hi.status != ConstStatus.CONST_OK || hi.is_float) { return false; }
            bool inclusive = (pat.flags & pfront_core::NF_INCLUSIVE) != 0;
            if (inclusive) { return v.ival >= lo.ival && v.ival <= hi.ival; }
            return v.ival >= lo.ival && v.ival < hi.ival;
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
// means inferred: the body walk below refuses every construct the interpreter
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
// alloc, aggregates, first-class functions) refuses, and a refused call folds
// nothing. Extern fns have no body to step and are refused by name.
fn bool call_is_foldable(Node* call, Interp* i)
{
    if (i == null) { return false; }   // no interpreter attached: today's behaviour
    if (call == null || call.kind != Nk.N_EXPR_CALL || call.child_count < 1) { return false; }
    Node* callee = call.child(0);
    if (callee == null || callee.kind != Nk.N_EXPR_IDENT || callee.resolved == null) { return false; }
    if (callee.resolved.kind != Nk.N_DECL_FN) { return false; }   // externs, methods, values: refused
    return fn_decl_pure(callee.resolved);
}
