// ============================================================================
// pfront_pureresult.c3 — useless pure-call results
// ----------------------------------------------------------------------------
// A call in statement position whose value is thrown away is a smell: either
// the call was meant for its effect and the author thought it had one, or the
// result was meant to be used and the author dropped it on the floor. When
// pfront_effectinfer has proved the callee PURE (effects bit zero: no volatile
// access, no alloc, no UB/panic anywhere in its body), the call has NO effect
// at all — the statement is dead code the optimiser will delete, and the
// author almost certainly meant something else.
//
//   let r = compute(x);        -- fine, the result is bound
//   compute(x);                -- if compute is pure and returns a value:
//                              -- "the result of this pure call is discarded"
//
// The check is ADVISORY (a warning under --lint, a count in the report): a
// pure function that exists only to be benchmarked, or an intentional warm-up
// call, is legal. What this pass buys is the diagnostic and the number.
// ============================================================================

module pfront_pureresult;

import pfront_core;
import pfront_effectinfer;

alias Nk    = pfront_core::NodeKind;
alias Node  = pfront_core::PNode;
alias DiagBag = pfront_core::DiagBag;
alias Phase = pfront_core::Phase;

extern fn int printf(char* fmt, ...);
extern fn int snprintf(char* buf, usz n, char* fmt, ...);

// W4200: the result of a pure call is discarded (advisory)
const int W_PURE_RESULT = 4200;

const usz PR_MAX_FNS = 4096;
const int  PR_MAX_DEPTH = 96;

struct PureResult
{
    pfront_core::Arena* arena;
    DiagBag* diags;
    pfront_core::Interner* it;
    char*    file;

    // callees proved pure, by declaration node
    Node*[PR_MAX_FNS] pure_fns;
    usz     n_pure;

    usz     calls_stmt;      // calls in statement position
    usz     calls_discard;   // ...whose result is discarded
    usz     reported;        // warnings actually emitted (deduplicated)
    usz     fns_seen;
    bool    lint;            // warnings only under --lint, like the other advisory passes
}

fn void PureResult.init(PureResult* p, pfront_core::Arena* a, DiagBag* d, pfront_core::Interner* it, char* file)
{
    p.arena = a; p.diags = d; p.it = it; p.file = file;
    p.n_pure = 0; p.calls_stmt = 0; p.calls_discard = 0; p.reported = 0; p.fns_seen = 0;
    p.lint = false;
}

fn char* PureResult.name(PureResult* p, Node* fdecl)
{
    if (fdecl == null || p.it == null || fdecl.name_id == 0) { return "_"; }
    return p.it.text(fdecl.name_id);
}

// which declared functions are pure? effectinfer computed the bitmask; a
// function with no effects bit set and a non-unit result is the reportable set.
fn void PureResult.collect_pure(PureResult* p, Node* n, int depth)
{
    if (n == null || depth > PR_MAX_DEPTH) { return; }
    if (n.kind == Nk.N_DECL_FN)
    {
        p.fns_seen = p.fns_seen + 1;
        if ((n.effects & 0xFFFFFFFFFFFFFFFF) == 0 && p.n_pure < PR_MAX_FNS)
        {
            // unit-returning fns discard nothing. The signature `fn f : (a) -> r`
            // sits in the declaration's type annotation; a fn without one has no
            // known result and is not reportable.
            Node* ret = null;
            if (n.type_ann != null && n.type_ann.kind != Nk.N_TY_UNIT) { ret = n.type_ann; }
            for (usz i = 0; i < n.child_count; i++)
            {
                Node* c = n.children[i];
                if (c == null) { continue; }
                switch (c.kind)
                {
                    case Nk.N_TY_NAME: case Nk.N_TY_PATH: case Nk.N_TY_PTR: case Nk.N_TY_REF:
                    case Nk.N_TY_ARRAY: case Nk.N_TY_SLICE: case Nk.N_TY_TUPLE: case Nk.N_TY_FN:
                    case Nk.N_TY_GENERIC: case Nk.N_TY_UNION: case Nk.N_TY_INTERSECT: case Nk.N_TY_NEGATION:
                        ret = c;   // the LAST type-shaped child is the return annotation
                        continue;
                    default: continue;
                }
            }
            if (ret != null) { p.pure_fns[p.n_pure] = n; p.n_pure++; }
        }
        return;     // nested fns do not occur; their bodies were scanned by the infer pass
    }
    for (usz i = 0; i < n.child_count; i++) { p.collect_pure(n.children[i], depth + 1); }
}

fn bool PureResult.is_pure_fn(PureResult* p, Node* fdecl)
{
    for (usz i = 0; i < p.n_pure; i++) { if (p.pure_fns[i] == fdecl) { return true; } }
    return false;
}

// is this call node in STATEMENT position? The parser puts bare expression
// statements either directly in a block or under N_STMT_EXPR.
fn bool pr_stmt_position(Node* call)
{
    Node* par = call.parent;
    if (par == null) { return false; }
    if (par.kind == Nk.N_STMT_EXPR) { return true; }
    if (par.kind == Nk.N_BLOCK) { return true; }    // a bare call as a block child
    return false;
}

fn void PureResult.walk(PureResult* p, Node* n, int depth)
{
    if (n == null || depth > PR_MAX_DEPTH) { return; }
    if (n.kind == Nk.N_EXPR_LAMBDA || n.kind == Nk.N_DECL_FN)
    {
        // bodies are covered by the walk from the program root; lambdas are
        // walked too (their statement calls count for their own frame)
        for (usz i = 0; i < n.child_count; i++) { p.walk(n.children[i], depth + 1); }
        return;
    }
    if (n.kind == Nk.N_EXPR_CALL && pr_stmt_position(n))
    {
        p.calls_stmt = p.calls_stmt + 1;
        Node* tgt = n.child_count > 0 ? n.children[0] : null;
        if (tgt != null && tgt.kind == Nk.N_EXPR_IDENT && tgt.resolved != null
            && tgt.resolved.kind == Nk.N_DECL_FN && p.is_pure_fn(tgt.resolved))
        {
            p.calls_discard = p.calls_discard + 1;
            if (p.lint && p.diags != null && p.reported < 32)
            {
                char* m = (char*)p.arena.alloc(320, 1);
                char* h = (char*)p.arena.alloc(320, 1);
                if (m != null && h != null)
                {
                    m[0] = 0; h[0] = 0;
                    snprintf(m, 320, "the result of the pure call `%s(...)` is discarded: bind it, or give the callee an effect row that says why it runs", p.name(tgt.resolved));
                    p.diags.warn(Phase.PH_RESOLVE, W_PURE_RESULT, n.line, n.col, m, p.file);
                }
                p.reported = p.reported + 1;
            }
            return;   // do not walk into the call twice
        }
    }
    for (usz i = 0; i < n.child_count; i++) { p.walk(n.children[i], depth + 1); }
}

fn void PureResult.run(PureResult* p, Node* root)
{
    if (root == null) { return; }
    // the effect bitmask on every fn declaration is this pass's input, so the
    // inference runs here: the pass owns the fact it consumes.
    pfront_effectinfer::EffectInfer ei;
    ei.init(p.arena);
    ei.run(root);
    p.collect_pure(root, 0);
    p.walk(root, 0);
}

fn void PureResult.report(PureResult* p)
{
    printf("  pure-result      : %d pure value-returning fns, %d statement calls, %d results discarded\n",
           (int)p.n_pure, (int)p.calls_stmt, (int)p.calls_discard);
}
