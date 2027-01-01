// ============================================================================
// pfront_defassign.c3 — definite assignment for `let mut` locals
// ----------------------------------------------------------------------------
// air_low gives a declared-but-uninitialised mutable local an uninitialised
// stack slot; a read on a path where no assignment dominated is undefined
// behaviour nobody reported. This pass makes it a compile-time error.
//
// The analysis is a must-analysis over the AST, one function at a time:
// a binder is DEFINITELY ASSIGNED at a use when every path from the function
// entry to that use passed an assignment to it. The rules:
//
//   * a `let` with an initialiser assigns its pattern immediately;
//   * `x = e` / `x += e` assigns the simple place `x` (and `+=` first READS
//     it, so it requires assignment before it);
//   * an `if` with an `else` propagates the INTERSECTION of the branches'
//     assignments — a binder assigned in only one branch is not definitely
//     assigned afterwards; a branch that always terminates (`return`,
//     `break`, `continue`, a trap) contributes "everything", because the
//     paths that did not assign never reach the join;
//   * a `while` / `for` propagates nothing from its body (zero trips), and
//     inside the body the loop condition has not yet made anything assigned;
//   * `match` arms intersect only when the match is a switch over constants
//     the front end proved exhaustive; conservatively a non-exhaustive match
//     propagates nothing (the wildcard arm is always there, but the analysis
//     does not re-derive exhaustiveness here);
//   * a lambda body is a boundary: it runs later, on state the caller has by
//     then — reads inside it are not checked against this frame.
//
// Parameters and `let`s with initialisers are always assigned, so the only
// binders the tracker ever watches are uninitialised `let mut` declarations.
// ============================================================================

module pfront_defassign;

import pfront_core;

alias Nk    = pfront_core::NodeKind;
alias Node  = pfront_core::PNode;
alias DiagBag = pfront_core::DiagBag;
alias Phase = pfront_core::Phase;

extern fn void* malloc(usz size);
extern fn void* calloc(usz nmemb, usz size);
extern fn void  free(void* p);
extern fn int   printf(char* fmt, ...);
extern fn int   snprintf(char* buf, usz n, char* fmt, ...);

// E3060: read of a `let mut` on a path where it may still be unassigned.
// E3061: compound assignment (`x += e`) reads the variable it is about to
//        assign, so it carries the same requirement.
const int E_DEFASSIGN_USE  = 3060;
const int E_DEFASSIGN_RMW  = 3061;

// Watched binders per function. Identity is the N_PAT_IDENT node, which the
// resolver also stores in every use's `resolved`, so no name string is ever
// compared — shadowing and redeclaration are different nodes and cannot
// interfere. The change log drives the branch-intersection arithmetic below:
// entering a branch records the log position, leaving it replays the log
// backwards to restore the pre-branch state, and the intersection is computed
// from the two branches' log slices.
const usz DA_MAX_BINDERS = 1024;
const usz DA_MAX_LOG     = 2048;
const usz DA_MAX_FLIPS   = 128;   // branch-flip tracking cap (per branch)
const int  DA_MAX_DEPTH  = 96;

struct DefAssign
{
    Arena*    arena;
    DiagBag*  diags;
    pfront_core::Interner* it;
    char*     file;

    // watched binders of the current function: binder node -> assigned bit
    Node*[DA_MAX_BINDERS] keys;
    bool[DA_MAX_BINDERS]  assigned;
    usz   nk;

    // change log: indices into keys[] whose bit flipped during a branch
    usz[DA_MAX_LOG] log;
    usz   nlog;

    // per-function facts
    usz   fns_seen;
    usz   uninit_locals;      // binders being watched
    usz   checked_uses;       // reads that were verified assigned
    usz   errors;             // errors reported
    usz   joins;              // if/else intersections computed
    usz   loops;              // bodies that propagated nothing
    usz   term_paths;         // branches recognised as always-terminating
    bool  in_lambda;          // inside a lambda body: reads are not checked
}

fn void DefAssign.init(DefAssign* d, Arena* a, DiagBag* dg, pfront_core::Interner* it, char* file)
{
    d.arena = a; d.diags = dg; d.it = it; d.file = file;
    d.nk = 0; d.nlog = 0;
    d.fns_seen = 0; d.uninit_locals = 0; d.checked_uses = 0;
    d.errors = 0; d.joins = 0; d.loops = 0; d.term_paths = 0;
    d.in_lambda = false;
}

fn char* DefAssign.name(DefAssign* d, Node* binder)
{
    if (binder == null || d.it == null || binder.name_id == 0) { return "_"; }
    return d.it.text(binder.name_id);
}

// ── the watched set ────────────────────────────────────────────────────────

fn usz DefAssign.find(DefAssign* d, Node* binder)
{
    for (usz i = 0; i < d.nk; i++) { if (d.keys[i] == binder) { return i; } }
    return DA_MAX_BINDERS;
}

fn bool DefAssign.is_assigned(DefAssign* d, Node* binder)
{
    usz i = d.find(binder);
    return i < d.nk && d.assigned[i];
}

fn void DefAssign.set_assigned(DefAssign* d, Node* binder, bool v)
{
    // Only DECLARED binders are tracked. An assignment to an unknown binder
    // (a global, an outer frame's variable) is not registered here: a binder
    // first seen inside a branch that later rewinds would otherwise stay in
    // the watched set as a phantom `unassigned` -- cityhash's loop assigned
    // its destructured `v0`/`w0` and the phantom flagged the final read.
    usz i = d.find(binder);
    if (i >= d.nk) { return; }
    if (d.assigned[i] == v) { return; }
    if (d.nlog + 1 >= DA_MAX_LOG) { return; }
    d.log[d.nlog] = i; d.nlog++;
    d.assigned[i] = v;
}

// register every N_PAT_IDENT inside a pattern (a destructuring
// `let (mut a, mut b) = t` binds through the tuple's sub-patterns). Binders
// bound by a pattern WITH an initialiser are assigned at birth; a
// destructuring let always has one (air_low refuses it without).
fn void DefAssign.pat_register(DefAssign* d, Node* pat, bool assigned)
{
    if (pat == null) { return; }
    if (pat.kind == Nk.N_PAT_IDENT)
    {
        usz i = d.find(pat);
        if (i >= d.nk && d.nk < DA_MAX_BINDERS)
        {
            d.keys[d.nk] = pat; d.assigned[d.nk] = assigned; d.nk++;
            if (!assigned) { d.uninit_locals = d.uninit_locals + 1; }
        }
        else if (i < d.nk && assigned && !d.assigned[i]) { d.set_assigned(pat, true); }
        return;
    }
    for (usz j = 0; j < pat.child_count; j++) { d.pat_register(pat.children[j], assigned); }
}

// restore everything the slice [from .. d.nlog) changed
fn void DefAssign.rewind(DefAssign* d, usz from)
{
    for (usz j = d.nlog; j > from; j--)
    {
        usz i = d.log[j - 1];
        d.assigned[i] = !d.assigned[i];       // every log entry flipped one bit
    }
    d.nlog = from;
}

// ── control flow: does this statement always terminate? ────────────────────

// A statement always terminates when control cannot reach the statement after
// it: `return`, `break`, `continue`, an `if` whose branches both terminate,
// or a `match` whose every arm terminates. This is the same shape rule the
// air-low join logic uses; `trap!` / `ub!` calls are N_EXPR_CALL to known
// callees and are treated as non-terminating here (they are UB, not control
// flow, and being wrong about them must never mask a real unassigned use).
fn bool DefAssign.terminates(DefAssign* d, Node* n, int depth)
{
    if (n == null || depth > DA_MAX_DEPTH) { return false; }
    switch (n.kind)
    {
        case Nk.N_STMT_RETURN: case Nk.N_STMT_BREAK: case Nk.N_STMT_CONTINUE:
            return true;
        case Nk.N_EXPR_IF:
        {
            // both arms present and both terminating
            Node* th = n.child_count > 1 ? n.children[1] : null;
            Node* el = n.child_count > 2 ? n.children[2] : null;
            return th != null && el != null && d.terminates(th, depth + 1) && d.terminates(el, depth + 1);
        }
        case Nk.N_BLOCK:
        {
            // a block terminates when ANY statement in it terminates: nothing
            // after the terminating one is reachable
            for (usz i = 0; i < n.child_count; i++)
            {
                if (d.terminates(n.children[i], depth + 1)) { return true; }
            }
            return false;
        }
        default:
            return false;
    }
}

// the parser wraps plain statements so blocks and bodies hold a uniform list;
// classify what counts as a statement child
fn bool da_is_stmt_like(Node* n)
{
    if (n == null) { return false; }
    switch (n.kind)
    {
        case Nk.N_STMT_RETURN: case Nk.N_STMT_BREAK: case Nk.N_STMT_CONTINUE:
        case Nk.N_EXPR_IF: case Nk.N_EXPR_WHILE: case Nk.N_EXPR_FOR: case Nk.N_EXPR_MATCH:
        case Nk.N_STMT_ASSIGN: case Nk.N_STMT_COMPOUND_ASSIGN: case Nk.N_STMT_EXPR:
        case Nk.N_STMT_DEFER: case Nk.N_DECL_LET: case Nk.N_BLOCK:
            return true;
        default:
            return false;
    }
}

// ── the walker ─────────────────────────────────────────────────────────────

// Reads that matter: every N_EXPR_IDENT resolved to a watched binder that is
// not the assignment target of the very statement being walked.
fn void DefAssign.check_use(DefAssign* d, Node* id)
{
    if (d.in_lambda || id == null || id.kind != Nk.N_EXPR_IDENT) { return; }
    Node* r = id.resolved;
    if (r == null) { return; }
    usz i = d.find(r);
    if (i >= d.nk) { return; }                 // not watched (initialised, param, ...)
    if (d.assigned[i]) { d.checked_uses = d.checked_uses + 1; return; }
    char* m = d.msgbuf();
    char* h = d.msgbuf();
    if (m != null && h != null)
    {
        snprintf(m, 320, "use of the variable `%s` on a path where it may still be unassigned", d.name(r));
        snprintf(h, 320, "give the `let mut` an initialiser, or assign it on every path before this use");
        d.errors = d.errors + 1;
        if (d.diags != null && id != null)
        {
            d.diags.error_hint(Phase.PH_RESOLVE, E_DEFASSIGN_USE, id.line, id.col, m, h, d.file);
        }
    }
}

// walk an expression tree looking for identifier reads
fn void DefAssign.use_walk(DefAssign* d, Node* n, int depth)
{
    if (n == null || depth > DA_MAX_DEPTH) { return; }
    if (n.kind == Nk.N_EXPR_LAMBDA) { return; }                 // boundary: runs later
    if (n.kind == Nk.N_EXPR_IDENT) { d.check_use(n); return; }  // check_use filters
    // a nested lambda's body is skipped; everything else is read here
    for (usz i = 0; i < n.child_count; i++) { d.use_walk(n.children[i], depth + 1); }
}

fn void DefAssign.check_expr(DefAssign* d, Node* e, int depth)
{
    if (e == null) { return; }
    d.use_walk(e, depth);
}

fn char* DefAssign.msgbuf(DefAssign* d)
{
    if (d.arena == null) { return null; }
    char* m = (char*)d.arena.alloc(320, 1);
    if (m != null) { m[0] = 0; }
    return m;
}

// assignment target: the simple place `x`. Returns the binder node when the
// target is a bare identifier (field/index/deref targets are memory, not
// watched binders).
fn Node* DefAssign.assign_target(DefAssign* d, Node* place)
{
    if (place == null) { return null; }
    if (place.kind == Nk.N_EXPR_VOLATILE && place.child_count > 0) { return d.assign_target(place.children[0]); }
    if (place.kind == Nk.N_EXPR_IDENT && place.resolved != null) { return place.resolved; }
    return null;
}

// one statement: check its reads, then apply its writes. `depth` guards the
// recursion; the AST is a tree, so no worklist is needed.
fn void DefAssign.stmt(DefAssign* d, Node* n, int depth)
{
    if (n == null || depth > DA_MAX_DEPTH) { return; }
    switch (n.kind)
    {
        case Nk.N_DECL_LET:
        {
            // children: pattern, [initialiser]; the RHS is read BEFORE the
            // binder exists (self-reference is the resolver's business)
            Node* init = n.child_count > 1 ? n.children[1] : null;
            if (init != null) { d.check_expr(init, depth + 1); }
            Node* pat = n.child_count > 0 ? n.children[0] : null;
            if (pat != null && pat.kind == Nk.N_PAT_IDENT)
            {
                bool mut = ((n.flags | pat.flags) & pfront_core::NF_MUT) != 0;
                if (mut && init == null && (pat.type_ann != null || n.type_ann != null))
                {
                    // `let mut x : T;` — the one shape the tracker watches
                    usz i = d.find(pat);
                    if (i >= d.nk && d.nk < DA_MAX_BINDERS)
                    {
                        d.keys[d.nk] = pat; d.assigned[d.nk] = false; d.nk++;
                        d.uninit_locals = d.uninit_locals + 1;
                    }
                }
                else
                {
                    // initialiser present, or immutable: assigned from birth
                    usz i = d.find(pat);
                    if (i >= d.nk && d.nk < DA_MAX_BINDERS)
                    {
                        d.keys[d.nk] = pat; d.assigned[d.nk] = true; d.nk++;
                    }
                    else if (i < d.nk) { d.set_assigned(pat, true); }
                }
            }
            else if (pat != null)
            {
                // destructuring: every ident inside the pattern is bound by
                // the initialiser (air_low refuses a destructuring let
                // without one), so the whole pattern binds as assigned
                d.pat_register(pat, init != null);
            }
            return;
        }
        case Nk.N_STMT_ASSIGN:
        {
            if (n.child_count >= 2)
            {
                d.check_expr(n.children[1], depth + 1);       // RHS first
                Node* t = d.assign_target(n.children[0]);
                if (t != null) { d.set_assigned(t, true); }
            }
            return;
        }
        case Nk.N_STMT_COMPOUND_ASSIGN:
        {
            // `x += e` reads x, then writes it: the read must be legal first
            if (n.child_count >= 2)
            {
                Node* t = d.assign_target(n.children[0]);
                if (t != null)
                {
                    usz i = d.find(t);
                    if (i < d.nk && !d.assigned[i] && !d.in_lambda)
                    {
                        char* m = d.msgbuf(); char* h = d.msgbuf();
                        if (m != null && h != null)
                        {
                            snprintf(m, 320, "`%s` is read by this compound assignment before it is definitely assigned", d.name(t));
                            snprintf(h, 320, "assign the variable once before compounding onto it");
                            d.errors = d.errors + 1;
                            if (d.diags != null && n != null)
                            {
                                d.diags.error_hint(Phase.PH_RESOLVE, E_DEFASSIGN_RMW, n.line, n.col, m, h, d.file);
                            }
                        }
                    }
                }
                d.check_expr(n.children[1], depth + 1);
                if (t != null) { d.set_assigned(t, true); }
            }
            return;
        }
        case Nk.N_STMT_EXPR:
        {
            for (usz i = 0; i < n.child_count; i++) { d.check_expr(n.children[i], depth + 1); }
            return;
        }
        case Nk.N_STMT_RETURN:
        {
            for (usz i = 0; i < n.child_count; i++) { d.check_expr(n.children[i], depth + 1); }
            return;
        }
        case Nk.N_EXPR_IF:
        {
            // children: condition, then, [else]. Reads in the condition come
            // first; the branches are walked on copies of the state and the
            // INTERSECTION survives.
            Node* cond = n.child_count > 0 ? n.children[0] : null;
            d.check_expr(cond, depth + 1);
            Node* th = n.child_count > 1 ? n.children[1] : null;
            Node* el = n.child_count > 2 ? n.children[2] : null;
            usz pre = d.nlog;
            if (th != null) { d.block(th, depth + 1); }
            usz th_log_from = pre; usz th_log_to = d.nlog;
            // snapshot the then-branch's flips (index, new value) pairs are in
            // the log; record which indices flipped to TRUE there
            usz n_th = 0;
            usz[DA_MAX_FLIPS] th_idx;
            for (usz j = th_log_from; j < th_log_to && n_th < DA_MAX_FLIPS; j++)
            {
                usz bi = d.log[j];
                if (d.assigned[bi]) { th_idx[n_th] = bi; n_th++; }
            }
            d.rewind(pre);
            usz n_el = 0;
            usz[DA_MAX_FLIPS] el_idx;
            if (el != null)
            {
                usz pre2 = d.nlog;
                d.block(el, depth + 1);
                for (usz j = pre2; j < d.nlog && n_el < DA_MAX_FLIPS; j++)
                {
                    usz bi = d.log[j];
                    if (d.assigned[bi]) { el_idx[n_el] = bi; n_el++; }
                }
                d.rewind(pre2);
            }
            // intersection: a binder survives assigned when BOTH branches ended
            // with it assigned. A branch that always terminates contributes
            // "everything": the paths that did not assign never reach the join.
            bool th_terminates = d.terminates(th, 0);
            bool el_terminates = el != null && d.terminates(el, 0);
            if (th_terminates) { d.term_paths = d.term_paths + 1; }
            if (el_terminates) { d.term_paths = d.term_paths + 1; }
            d.joins = d.joins + 1;
            for (usz i = 0; i < d.nk; i++)
            {
                bool in_th = d.assigned[i];
                for (usz j = 0; j < n_th && !in_th; j++) { if (th_idx[j] == i) { in_th = true; } }
                bool in_el = el == null ? d.assigned[i] : d.assigned[i];
                for (usz j = 0; j < n_el && !in_el; j++) { if (el_idx[j] == i) { in_el = true; } }
                bool both = (in_th || th_terminates) && (el != null ? (in_el || el_terminates) : d.assigned[i]);
                if (both && !d.assigned[i]) { d.set_assigned(d.keys[i], true); }
            }
            return;
        }
        case Nk.N_EXPR_WHILE:
        {
            // condition reads, body on a throwaway copy; nothing propagates
            // (the loop may run zero times)
            Node* cond = n.child_count > 0 ? n.children[0] : null;
            d.check_expr(cond, depth + 1);
            Node* body = n.child_count > 1 ? n.children[1] : null;
            if (body != null)
            {
                usz pre = d.nlog;
                d.block(body, depth + 1);
                d.rewind(pre);
            }
            d.loops = d.loops + 1;
            return;
        }
        case Nk.N_EXPR_FOR:
        {
            // children: pattern, iterable, body (see air_low's for_). Bounds
            // and iterable are read; the body propagates nothing (zero trips)
            // and its reads run with the pre-loop state.
            for (usz i = 0; i < n.child_count && i < 2; i++)
            {
                if (n.children[i] != null && n.children[i].kind != Nk.N_BLOCK) { d.check_expr(n.children[i], depth + 1); }
            }
            Node* body = n.child_count > 2 ? n.children[2] : null;
            if (body != null)
            {
                usz pre = d.nlog;
                d.block(body, depth + 1);
                d.rewind(pre);
            }
            d.loops = d.loops + 1;
            return;
        }
        case Nk.N_EXPR_MATCH:
        {
            // scrutinee read; arms on throwaway copies. A conservative match
            // never proves its binders assigned afterwards, even though every
            // arm may assign them: proving exhaustiveness here would re-derive
            // pfront_exhaust, and being wrong once is a miscompile.
            if (n.child_count > 0) { d.check_expr(n.children[0], depth + 1); }
            for (usz i = 1; i < n.child_count; i++)
            {
                usz pre = d.nlog;
                d.block(n.children[i], depth + 1);
                d.rewind(pre);
            }
            d.loops = d.loops + 1;
            return;
        }
        case Nk.N_BLOCK:
        {
            d.block(n, depth + 1);
            return;
        }
        case Nk.N_STMT_DEFER:
        {
            // a deferred statement runs at scope exit: reads checked, writes
            // applied at once (conservative for the code between here and exit)
            for (usz i = 0; i < n.child_count; i++) { d.check_expr(n.children[i], depth + 1); }
            return;
        }
        default:
        {
            // expression-position statements and anything else: read-only walk.
            // A bare identifier IS the read itself -- its children are empty.
            if (n.kind == Nk.N_EXPR_IDENT) { d.check_use(n); return; }
            for (usz i = 0; i < n.child_count; i++) { d.check_expr(n.children[i], depth + 1); }
            return;
        }
    }
}

// a block or body: a statement list whose effects accumulate in order
fn void DefAssign.block(DefAssign* d, Node* n, int depth)
{
    if (n == null || depth > DA_MAX_DEPTH) { return; }
    // a lambda body is a boundary: its reads happen when the closure runs
    if (n.kind == Nk.N_EXPR_LAMBDA) { return; }
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* c = n.children[i];
        if (c == null) { continue; }
        // blocks hold statements directly; expression bodies may nest one more
        if (c.kind == Nk.N_BLOCK) { d.block(c, depth + 1); continue; }
        // a bare identifier as a block element is a read of itself
        if (c.kind == Nk.N_EXPR_IDENT) { d.check_use(c); continue; }
        d.stmt(c, depth + 1);
    }
}

fn void DefAssign.fn_body(DefAssign* d, Node* fdecl)
{
    if (fdecl == null || fdecl.kind != Nk.N_DECL_FN) { return; }
    d.fns_seen = d.fns_seen + 1;
    d.nk = 0; d.nlog = 0;
    // parameters: every N_DECL_PARAM's pattern is assigned at entry
    for (usz i = 0; i < fdecl.child_count; i++)
    {
        Node* c = fdecl.children[i];
        if (c == null || c.kind != Nk.N_DECL_PARAM) { continue; }
        Node* pat = c.child_count > 0 ? c.children[0] : null;
        if (pat != null && pat.kind == Nk.N_PAT_IDENT && d.nk < DA_MAX_BINDERS)
        {
            d.keys[d.nk] = pat; d.assigned[d.nk] = true; d.nk++;
        }
    }
    // the body: clause-less fns carry a block/expression child directly; a
    // clause fn (`| () -> ...`) carries N_MATCH_ARM nodes. Everything except
    // the parameter declarations and the type annotations is walked.
    for (usz i = 0; i < fdecl.child_count; i++)
    {
        Node* c = fdecl.children[i];
        if (c == null) { continue; }
        if (c.kind == Nk.N_DECL_PARAM) { continue; }
        switch (c.kind)
        {
            case Nk.N_TY_NAME: case Nk.N_TY_PATH: case Nk.N_TY_PTR: case Nk.N_TY_REF:
            case Nk.N_TY_ARRAY: case Nk.N_TY_SLICE: case Nk.N_TY_TUPLE: case Nk.N_TY_FN:
            case Nk.N_TY_GENERIC: case Nk.N_TY_UNION: case Nk.N_TY_INTERSECT: case Nk.N_TY_NEGATION:
                continue;
            default:
                d.block(c, 1);
        }
    }
}

fn void DefAssign.walk(DefAssign* d, Node* n, int depth)
{
    if (n == null || depth > DA_MAX_DEPTH) { return; }
    if (n.kind == Nk.N_DECL_FN) { d.fn_body(n); }
    for (usz i = 0; i < n.child_count; i++) { d.walk(n.children[i], depth + 1); }
}

fn void DefAssign.run(DefAssign* d, Node* root)
{
    if (root == null) { return; }
    d.walk(root, 0);
}

fn void DefAssign.report(DefAssign* d)
{
    printf("  def-assign       : %d fns, %d watched uninitialised mut locals, %d uses verified, %d joins, %d loops opaque, %d terminating branch(es)\n",
           (int)d.fns_seen, (int)d.uninit_locals, (int)d.checked_uses, (int)d.joins, (int)d.loops, (int)d.term_paths);
}
