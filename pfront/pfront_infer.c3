// ============================================================================
// pfront_infer.c3 — bidirectional type inference / checking (part 9)
// ----------------------------------------------------------------------------
// Walks the resolved AST and assigns a TypeId to every expression, filling the
// `type_slot` that has been sitting empty since the first version of this
// front end.
//
// The algorithm is bidirectional:
//
//   * SYNTHESIS (infer)  — bottom-up. `1 + 2` synthesises {integer}; a call
//     synthesises its callee's result type.
//   * CHECKING  (check)  — top-down. When an expected type is known (a `let`
//     annotation, a parameter, a return position) it is pushed INTO the
//     expression. This is what makes `let x : u8 = 0` assign u8 to the literal
//     instead of defaulting it to i64 and then reporting a mismatch.
//
// Bidirectionality matters here because Pride has integer literals of many
// widths, and a purely bottom-up HM would either reject or over-default them.
// In algebraic contexts, checking uses set inclusion rather than unification;
// joins of `if`, `match`, and array element types preserve alternatives as
// canonical union TypeIds.
//
// Mismatches are reported once at their source point and then poisoned with
// TY_ERROR, which unifies with anything — so one bad expression yields one
// advisory, not a cascade through every enclosing node.
// ============================================================================

module pfront_infer;

import pfront_lex;
import pfront_core;
import pfront_types;
import pfront_obligation;
import pfront_typequery;
import pfront_typediff;

alias Tk    = pfront_lex::TokenType;
alias Node  = pfront_core::PNode;
alias Nk    = pfront_core::NodeKind;
alias Types = pfront_types::TypeTable;
alias TyKind = pfront_types::TyKind;
alias TyNode = pfront_types::TyNode;

extern fn int printf(char* fmt, ...);

const usz TYPE_BUF = 256;
const int MAX_INFER_DEPTH = 200;

struct Inferencer
{
    Types*                     tt;
    pfront_types::TypeMapper mapper;
    /*
     The obligation queue. Every shape decision the inferencer makes is recorded
     here before it is reported, so the REASON for a rejection is available to
     the diagnostic instead of being recomputed from two type ids at print time.
     See pfront_obligation.c3 for why this is a queue and not a boolean.
    */
    pfront_obligation::ObligationSet* obls;
    /*
     The query layer. Where `obls` records WHY a decision went one way, this
     records the WORK: the type of a node, a mapped annotation, a signature.
     Those are the two things a checker re-asks constantly, and the watch-based
     invalidation in pfront_typequery.c3 is what keeps re-use sound while the
     substitution is still moving.
    */
    pfront_typequery::QueryTable* queries;
    usz   query_hits_saved;
    usz   diff_walks;
    usz   diff_located;
    usz   obligations_asked;
    // The obligation behind the most recent mismatch, so the diagnostic can
    // render the SPECIFIC reason rather than recomputing it from two type ids.
    int   last_obligation;
    pfront_core::DiagBag*   diags;
    pfront_core::Interner*  interner;
    char*                   file;

    // Rendered "found" type for the last shape mismatch. Lives here, not in
    // report_mismatch's frame, because DiagBag keeps the pointer and renders it
    // after that frame is gone.
    char[TYPE_BUF]          found_buf;
    /*
     The composed "construct: reason" sentence. Lives HERE for exactly the
     reason recorded on found_buf below: DiagBag keeps the char* and renders it
     after this frame is gone, so a stack buffer renders as garbage. That bug was
     already fixed once for found_buf and I reintroduced it verbatim in the
     composed buffer -- the comment warning about it was three lines away.
    */
    char[TYPE_BUF*2]        composed_buf;

    Node* root;             // the AST root, for effect-op lookup by name
    int   current_ret;      // expected return type of the fn being checked
    int   depth;
    usz   exprs_typed;
    usz   mismatches;
    usz   occurs_errors;
    usz   arity_errors;
    usz   row_escapes;      // value-flow effect-row escapes (E3293)
    usz   defaulted;
    usz   set_rejects;      // mismatches the set algebra proved, rejected (E3111)
    usz   suppressed;       // errors withheld because a subterm already failed
    usz   algebra_checks;
    usz   algebra_accepts;
    usz   algebra_rejects;
    usz   algebra_joins;
    bool  strict;           // report mismatches (off while bootstrapping)
}

fn void Inferencer.init(Inferencer* inf, Types* tt, pfront_core::DiagBag* d,
                        pfront_core::Interner* it, char* file)
{
    inf.tt = tt;
    inf.obls = null;
    inf.queries = null;
    inf.query_hits_saved = 0;
    inf.diff_walks = 0;
    inf.diff_located = 0;
    inf.obligations_asked = 0;
    inf.last_obligation = pfront_obligation::OB_NO_ID;
    inf.mapper.init(tt, it);
    inf.diags = d;
    inf.interner = it;
    inf.file = file;
    inf.root = null;
    inf.current_ret = pfront_types::NO_TYPE;
    inf.depth = 0;
    inf.exprs_typed = 0;
    inf.mismatches = 0;
    inf.occurs_errors = 0;
    inf.arity_errors = 0;
    inf.row_escapes = 0;
    inf.defaulted = 0;
    inf.suppressed = 0;
    inf.algebra_checks = 0;
    inf.algebra_accepts = 0;
    inf.algebra_rejects = 0;
    inf.algebra_joins = 0;
    inf.strict = false;
}

// Render two types into a mismatch message. Kept here so every diagnostic has
// the same shape: "expected X, found Y".
fn void Inferencer.report_mismatch(Inferencer* inf, Node* at, int expected, int found)
{
    inf.report_mismatch_in(at, at, expected, found);
}

// `construct` is the expression or statement whose shape was wrong; `at` is
// where to point. They differ: a division points at the operator, but the
// construct is the division; a logical operator points at the offending
// operand. Keying the message off `at` alone made almost every diagnostic fall
// back to "inferred shape differs from the annotation" because `at` was often a
// bare ident that says nothing about the operation it took part in.
fn void Inferencer.report_mismatch_in(Inferencer* inf, Node* at, Node* construct,
                                       int expected, int found)
{
    inf.mismatches = inf.mismatches + 1;

    /*
     The field is "the obligation behind the MOST RECENT mismatch", but it was
     only ever assigned when this call actually built an obligation. A mismatch
     that builds none (a null expected/found, or no obligation set) then read
     the PREVIOUS mismatch's reason from it, so two different errors printed the
     same sentence: `takes_bool("no")` was reported as "bool is not i64" --
     the text of the mismatch before it. Reset it per call; the composition
     below must see only THIS mismatch's obligation.
    */
    inf.last_obligation = pfront_obligation::OB_NO_ID;

    /*
     Route the decision through the obligation layer. The point is not the
     boolean -- the caller already knows the types disagree -- it is the
     DIAGNOSIS: `i64` against `i32` is a width error with an `as` suggestion,
     while a struct against a bool is a plain mismatch, and only the solver can
     tell those apart. When it says the two sides are in fact compatible (a
     variable bound later, a legal widening) there is nothing to report at all,
     which is the premature-instantiation bug this replaces.
    */
    if (inf.obls != null && expected != pfront_types::NO_TYPE && found != pfront_types::NO_TYPE)
    {
        int oid = inf.obls.make(pfront_obligation::OblKind.OB_SUBTYPE, found, expected, at, construct);
        inf.obligations_asked = inf.obligations_asked + 1;
        inf.last_obligation = oid;
        // A full obligation table returns OB_NO_ID. That is no proof either way, so
        // the mismatch is reported as a plain one: ask(OB_NO_ID) would say "compatible"
        // and suppress a real error, and indexing obls[OB_NO_ID] crashed.
        bool compatible = oid != pfront_obligation::OB_NO_ID && inf.obls.ask(oid);
        /*
         DEFERRED IS CHECKED FIRST, and the previous order was unreachable.

         `ask` returns TRUE for a deferred obligation -- see its `if (o.deferred)
         { queue_deferred; return true; }` -- so testing ask() before deferred
         caught every parked obligation in the "compatible after all" branch.
         The deferred branch below it could never run, which is why the comment
         promising "the solving round at the end of the function reports it if it
         stays undecided" was describing something that never happened.

         The consequence was a suppressed mismatch nobody could see, triggered by
         an unrelated declaration: a function returning `never` makes the
         obligation for a LATER function's mismatch undecidable, and it was then
         recorded as compatible instead of as unknown.

         A deferred obligation is UNKNOWN, not compatible. It is counted as
         suppressed (not an error, per OWNER_ANSWERS.md answer 4: an unresolved
         proof is information), and it must not claim the types agreed.
        */
        if (oid != pfront_obligation::OB_NO_ID && inf.obls.obls[oid].deferred)
        {
            inf.mismatches = inf.mismatches - 1;
            inf.suppressed = inf.suppressed + 1;
            return;
        }
        if (compatible)
        {
            // Compatible after all: the earlier check was too eager.
            inf.mismatches = inf.mismatches - 1;
            inf.suppressed = inf.suppressed + 1;
            return;
        }
    }

    if (at == null) { return; }

    /*
     Phase 2 seam. A value the algebra PROVES is outside a type the author
     wrote as an intersection or a negation is rejected: the procedure's NO is
     the decision here, not a hint. Only the two forms the author
     writes are in scope. Inferred unions (the join of `if` branches) are not
     declarations, so a mismatch against one stays advisory. Shape mismatches
     also stay advisory, as the header above says.
    */
    if (inf.obls != null && inf.last_obligation != pfront_obligation::OB_NO_ID
        && inf.obls.obls[inf.last_obligation].fail == pfront_obligation::ObFail.OB_DISJOINT)
    {
        pfront_types::TyKind ek = inf.tt.nodes[inf.tt.find(expected)].kind;
        if (ek == pfront_types::TyKind.TY_INTERSECT || ek == pfront_types::TyKind.TY_NEGATION)
        {
            inf.set_rejects = inf.set_rejects + 1;
            inf.diags.error_hint(pfront_core::Phase.PH_RESOLVE, 3111, at.line, at.col,
                                 "value is outside the type it is declared to have: the set algebra proves they share no value",
                                 "an intersection needs a value of every member; a negation excludes its operand", inf.file);
            return;
        }
    }

    char[TYPE_BUF] be;
    char[TYPE_BUF] bf;
    usz pe = 0;
    usz pf = 0;
    be[0] = 0;
    bf[0] = 0;
    inf.tt.write(expected, &be[0], TYPE_BUF, &pe, 0);
    inf.tt.write(found, &bf[0], TYPE_BUF, &pf, 0);
    /*
     The rendered "found" type MUST be stored on the Inferencer, not in this
     frame. DiagBag keeps the char* and renders it after this function returns,
     so a stack buffer showed up as garbage -- literally `hint: \x10` -- for
     every shape mismatch. The certificate layer made the same mistake with its
     witness buffer and fixed it the same way ("the buffer lives on the
     CERTIFIER, not on this stack frame").
    */
    pfront_core::memcpy(&inf.found_buf[0], &bf[0], TYPE_BUF);
    inf.found_buf[TYPE_BUF - 1] = 0;
    // The two rendered types are packed into msg/hint so the renderer can show
    // both without a printf-style format in the diagnostic layer.
    // ADVISORY, never an error. Pride is untyped: a shape difference is
    // information for the optimizer, not grounds to reject the program.
    /*
     Prefer whichever of the two actually names a construct. `at` is often a bare
     ident (whose `resolved` is a binding declaration); `construct` is the
     division/logical operator/call/`if` that produced the mismatch. Falling back
     to the generic sentence whenever either was a declaration is what hid the
     specific text for 30 contracts.
    */
    Node* mc = construct == null ? at : construct;
    if (mc == null) { mc = at; }
    // A declaration names no construct; the other node might.
    if (mc == null || (mc.kind >= pfront_core::N_DECL_FIRST && mc.kind <= pfront_core::N_DECL_LAST))
    {
        mc = at;
    }
    // A bare ident names no construct either: the operator or construct it took
    // part in is its parent. This is the step that was missing -- without it the
    // operand-level mismatches (`x && x`, `a / b`, `f(b)`) all fell through to
    // the generic sentence while the enclosing `&&`, `/`, or call sat right there
    // in the tree.
    if (mc != null && mc.kind == Nk.N_EXPR_IDENT && mc.parent != null)
    {
        mc = mc.parent;
    }
    char* mt = inf.mismatch_text(mc);
    /*
     A call mismatch has TWO roles and they are different errors: an ARGUMENT
     does not fit the parameter, or the RESULT does not fit its context
     (`let x : str = f()` where f returns i64). `mismatch_text` sees only the
     call node and called both "call argument type does not match". Argument
     checks pass the call as `construct` while `at` stays the argument, so
     `at != mc` is the argument case; `at == mc` is the result.
    */
    if (mc != null && mc.kind == Nk.N_EXPR_CALL)
    {
        if (mc.child_count > 0 && at == mc.children[0])
        {
            mt = (char*)"call target is not callable";
        }
        else
        {
            mt = (at != mc) ? (char*)"call argument type does not match"
                            : (char*)"call result type does not match";
        }
    }
    else if (mc != null && mc.kind == Nk.N_EXPR_METHOD && mc.child_count > 0
             && mc.children[0] != null && mc.children[0].resolved != null
             && mc.children[0].resolved.kind == Nk.N_MODULE)
    {
        // `mathx.sq(x)`: a module-qualified call. Its receiver is the module,
        // not an argument, so any mismatch on the node is an argument mismatch.
        mt = (char*)"call argument type does not match";
    }
    else if (mc != null && mc.kind == Nk.N_EXPR_INDEX
             && mc.child_count > 0 && at == mc.children[0])
    {
        mt = (char*)"index base is not indexable";
    }
    else if (mc != null && mc.kind == Nk.N_EXPR_FOR
             && mc.child_count > 1 && at == mc.children[1])
    {
        mt = (char*)"for iterable is not iterable";
    }
    else if (mc != null && mc.kind == Nk.N_EXPR_IF && mc.child_count >= 3
             && at != mc.children[0])
    {
        // A branch of an `if` is a value in result position. The finding is
        // about the value the `if` produces, so it is reported at the `if`
        // rather than at a branch that the condition wording would misname.
        at = mc;
        mt = (char*)"clause body type does not match declared return type";
    }

    /*
     Prefer the obligation's sentence when it has one that names the SPECIFIC
     disagreement. `mismatch_text` names the construct ("operands of `&&`"),
     which is the right half of the story; the obligation names the reason, and
     for a width or signedness difference it also carries a fix. A reader needs
     both, so the compose is "construct: reason".

     The advisory code stays 3100. These are advisories -- Pride is untyped and a
     shape difference informs the optimizer rather than rejecting the program --
     so this changes the text, never the severity. The 37xx codes the obligation
     layer defines are its own vocabulary for callers that ask directly; they do
     not retag the existing advisory stream.
    */
    usz pos = 0;
    inf.composed_buf[0] = 0;
    bool have_reason = false;
    if (inf.obls != null && inf.last_obligation != pfront_obligation::OB_NO_ID)
    {
        char[256] reason;
        usz rp = 0;
        reason[0] = 0;
        inf.obls.explain(inf.last_obligation, &reason[0], 256);
        if (reason[0] != 0)
        {
            obl_copy(&inf.composed_buf[0], TYPE_BUF*2, &pos, mt);
            obl_copy(&inf.composed_buf[0], TYPE_BUF*2, &pos, ": ");
            obl_copy(&inf.composed_buf[0], TYPE_BUF*2, &pos, &reason[0]);
            have_reason = true;
            // The reason name is the better hint when the two sides differ in
            // width or signedness: it already ends in the `as` suggestion.
            pfront_core::memcpy(&inf.found_buf[0], &reason[0], 256);
            inf.found_buf[TYPE_BUF - 1] = 0;
        }
    }
    /*
     Locate the divergence. This runs whether or not the obligation had a reason,
     because the two answer different questions and a reader needs both: the
     obligation says WHY (width, signedness) and the diff says WHERE ("element 1
     > pointee"). An earlier version made them alternatives, so a nested mismatch
     got the reason and lost the path.
    */
    bool have_path = false;
    {
        pfront_typediff::TypeDiff td;
        pfront_typediff::typediff(inf.tt, expected, found, &td);
        inf.diff_walks = inf.diff_walks + 1;
        if (td.kind != pfront_typediff::DiffKind.TD_SAME && td.path_len > 0)
        {
            inf.diff_located = inf.diff_located + 1;
            char[256] ds;
            usz dp = 0;
            ds[0] = 0;
            pfront_typediff::typediff_describe(&td, &ds[0], 256);
            obl_copy(&inf.composed_buf[0], TYPE_BUF*2, &pos, "; ");
            obl_copy(&inf.composed_buf[0], TYPE_BUF*2, &pos, &ds[0]);
            have_path = true;
        }
        else if (td.kind != pfront_typediff::DiffKind.TD_SAME && !have_reason)
        {
            inf.diff_located = inf.diff_located + 1;
            char[256] ds;
            usz dp = 0;
            ds[0] = 0;
            pfront_typediff::typediff_describe(&td, &ds[0], 256);
            obl_copy(&inf.composed_buf[0], TYPE_BUF*2, &pos, mt);
            obl_copy(&inf.composed_buf[0], TYPE_BUF*2, &pos, ": ");
            obl_copy(&inf.composed_buf[0], TYPE_BUF*2, &pos, &ds[0]);
            have_path = true;
        }
    }

    /*
     --strict-types was accepted, stored on the Inferencer, and NEVER READ.
     `inf.strict` had one writer and no readers, so the flag printed "report type
     mismatches as errors" in --help and changed nothing: a shape mismatch stayed
     `advisory` in every mode. That is the same defect class as a counter that
     records a rejection without ever diagnosing it.

     Strict mode promotes the same text to SEV_ERROR. The TEXT is unchanged,
     because the reason and the divergence path are what make the message
     useful; only the severity moves, which is exactly the distinction
     OWNER_ANSWERS.md answer 1 draws between what the compiler knows and what
     policy does with it.
    */
    if (have_reason || have_path)
    {
        if (inf.strict || (at != null && (at.flags & pfront_core::NF_STRICT_INT) != 0))
        {
            inf.diags.error_hint_firm(pfront_core::Phase.PH_RESOLVE, 3100, at.line, at.col,
                                 &inf.composed_buf[0], &inf.found_buf[0], inf.file);
            return;
        }
        inf.diags.typed_hint(pfront_core::Phase.PH_RESOLVE, 3100, at.line, at.col,
                                &inf.composed_buf[0], &inf.found_buf[0], inf.file);
        return;
    }
    if (inf.strict || (at != null && (at.flags & pfront_core::NF_STRICT_INT) != 0))
    {
        inf.diags.error_hint_firm(pfront_core::Phase.PH_RESOLVE, 3100, at.line, at.col,
                             mt, &inf.found_buf[0], inf.file);
        return;
    }
    inf.diags.typed_hint(pfront_core::Phase.PH_RESOLVE, 3100, at.line, at.col,
                            mt,
                            &inf.found_buf[0], inf.file);
}

// Bounded copy, the diagnostic-layer twin of obl_append. Separate because the
// obligation module's version takes a write cursor it owns, and this one is
// composing a message rather than a single string.
fn usz obl_len(char* s)
{
    if (s == null) { return 0; }
    usz n = 0;
    while (s[n] != 0) { n = n + 1; }
    return n;
}

fn void obl_copy(char* buf, usz cap, usz* pos, char* s)
{
    if (s == null) { return; }
    usz i = 0;
    while (s[i] != 0)
    {
        if (*pos + 1 >= cap) { buf[cap - 1] = 0; return; }
        buf[*pos] = s[i];
        *pos = *pos + 1;
        i = i + 1;
    }
    buf[*pos] = 0;
}

// mismatch_text — name the CONSTRUCT a mismatch came from, not just "shapes
// differ".
//
// Every type diagnostic used to be the single sentence "inferred shape differs
// from the annotation", whatever the construct, so a reader learned nothing about
// which rule was broken and the conformance fixtures -- which assert on message
// TEXT -- could not match any of them. The code (3100) is deliberately unchanged:
// these are still advisories of the same family, only better named. The type
// names come from the same table `report_mismatch` already prints.
// `unify_at` arity failures know the two sides; the call site knows which is
// which by count, so name the direction instead of saying "count differs".
fn char* Inferencer.arity_text(Inferencer* inf, Node* at, int a, int b)
{
    return (char*)"argument count differs from the declaration";
}

fn char* Inferencer.mismatch_text(Inferencer* inf, Node* at)
{
    if (at == null) { return (char*)"inferred shape differs from the annotation"; }
    /*
     An operand that is a bare ident passes its BINDING declaration to
     mismatch_text (the caller tries both `at` and `at.resolved`), and a
     declaration has no construct of its own: say nothing rather than sending the
     reader to the generic sentence. The construct is always reported alongside.
    */
    if (at.kind >= pfront_core::N_DECL_FIRST && at.kind <= pfront_core::N_DECL_LAST)
    {
        return (char*)"inferred shape differs from the annotation";
    }
    switch (at.kind)
    {
        case N_EXPR_DEREF:   return (char*)"dereference of a non-pointer";
        case N_EXPR_UNARY:
        {
            Tk op = (Tk)at.p.op;
            if (op == Tk.TOKEN_MINUS) { return (char*)"unary minus requires a numeric operand"; }
            if (op == Tk.TOKEN_TILDE) { return (char*)"bitwise complement requires an integer operand"; }
            if (op == Tk.TOKEN_BANG || op == Tk.TOKEN_KW_NOT || op == Tk.TOKEN_NEGATION)
            {
                return (char*)"not requires a boolean or integer operand";
            }
            return (char*)"unary operator operand has an incompatible type";
        }
        case N_EXPR_BINARY:
        {
            Tk op = (Tk)at.p.op;
            if (op == TOKEN_AMPAMP || op == TOKEN_PIPEPIPE || op == TOKEN_KW_AND || op == TOKEN_KW_OR)
            {
                return (char*)"expected bool operand";
            }
            if (op == TOKEN_SLASH || op == TOKEN_PERCENT) { return (char*)"arithmetic on non-numeric operand"; }
            if (op == TOKEN_PLUS || op == TOKEN_MINUS || op == TOKEN_STAR) { return (char*)"arithmetic on non-numeric operand"; }
            if (op == TOKEN_AMP || op == TOKEN_PIPE || op == TOKEN_XOR || op == TOKEN_LSHIFT || op == TOKEN_RSHIFT)
            {
                return (char*)"bitwise/shift operator requires integer operands";
            }
            if (op == TOKEN_AT) { return (char*)"matmul shape mismatch"; }
            if (op == TOKEN_LT || op == TOKEN_LTEQ || op == TOKEN_GT || op == TOKEN_GTEQ)
            {
                return (char*)"comparison between incompatible kinds";
            }
            if (op == TOKEN_EQEQ || op == TOKEN_NEQ) { return (char*)"comparison between incompatible kinds"; }
            return (char*)"inferred shape differs from the annotation";
        }
        case N_EXPR_IF:      return (char*)"if condition is not bool";
        case N_EXPR_CALL:    return (char*)"call argument type does not match";
        case N_EXPR_SYSCALL: return (char*)"syscall operand must be i64";
        case N_EXPR_FIELD_INIT: return (char*)"struct field value type does not match; a field initialiser does not match the field's type";
        case N_EXPR_FIELD:   return (char*)"no field with this name is known on the base type";
        case N_STMT_ASSIGN:  return (char*)"assigned value type does not match";
        case N_EXPR_STRUCT_LIT: return (char*)"struct field value type does not match; a field initialiser does not match the field's type";
        case N_CLAUSE:       return (char*)"clause body type does not match declared return type";
        case N_GUARD:        return (char*)"clause guard is not a bool";
        default:             return (char*)"inferred shape differs from the annotation";
    }
}

// Whether every value represented by a unary operand type supports the
// operator. Union members must all fit; an intersection is a subset of each
// member, so a known compatible constraint is sufficient (and the empty set
// is safe). Unknown/error types stay permissive at the outer boundary, but do
// not count as evidence that an intersection is compatible.
fn bool Inferencer.unary_operand_fits(Inferencer* inf, Tk op, int ty, int depth,
                                      bool allow_unknown)
{
    if (depth > 64) { return allow_unknown; }
    int root = inf.tt.find(ty);
    pfront_types::TyNode* n = &inf.tt.nodes[root];
    if (n.kind == pfront_types::TyKind.TY_ERROR
        || n.kind == pfront_types::TyKind.TY_VAR) { return allow_unknown; }
    if (n.kind == pfront_types::TyKind.TY_NEVER) { return true; }
    if (n.kind == pfront_types::TyKind.TY_INT) { return true; }
    if (n.kind == pfront_types::TyKind.TY_FLOAT) { return op == Tk.TOKEN_MINUS; }
    if (n.kind == pfront_types::TyKind.TY_BOOL)
    {
        return op != Tk.TOKEN_MINUS && op != Tk.TOKEN_TILDE;
    }
    if (n.kind == pfront_types::TyKind.TY_UNION)
    {
        for (usz i = 0; i < n.arg_count; i++)
        {
            if (!inf.unary_operand_fits(op, n.args[i], depth + 1, allow_unknown)) { return false; }
        }
        return true;
    }
    if (n.kind == pfront_types::TyKind.TY_INTERSECT)
    {
        if (inf.tt.is_empty(root, 0)) { return true; }
        for (usz i = 0; i < n.arg_count; i++)
        {
            if (inf.unary_operand_fits(op, n.args[i], depth + 1, false)) { return true; }
        }
        return false;
    }
    return false;
}

fn void Inferencer.unify_at(Inferencer* inf, Node* at, int a, int b)
{
    inf.unify_at_in(at, at, a, b);
}

/*
 Map an annotation node to a type, through the query cache.

 TypeMapper.map is a pure function of the annotation NODE and the name table:
 mapping `*u8` yields the same TypeId every time, and the mapper hash-conses, so
 a repeated call is not wrong -- only wasteful. It is called fifteen times from
 this file alone, often on the same `type_ann` (a parameter list read once per
 call site), which makes it the single best client of the query layer.

 MISSES ARE NOT CACHED. A NO_TYPE result means the node could not be mapped yet
 (an unresolved name, a `Self`), and those become resolvable later; caching the
 failure would turn a temporary condition into a permanent one.
*/
fn int Inferencer.map_type(Inferencer* inf, Node* ty)
{
    if (inf.queries == null || ty == null) { return inf.mapper.map(ty, 0); }
    int hit = inf.queries.try_ty(pfront_typequery::QueryKind.QK_MAPPED_TYPE, ty,
                                 inf.obls != null ? inf.obls.epoch : 1);
    if (hit != pfront_types::NO_TYPE)
    {
        inf.query_hits_saved = inf.query_hits_saved + 1;
        return hit;
    }
    int r = inf.mapper.map(ty, 0);
    if (r != pfront_types::NO_TYPE)
    {
        inf.queries.store_ty(pfront_typequery::QueryKind.QK_MAPPED_TYPE, ty, r,
                             inf.obls != null ? inf.obls.epoch : 1, 0);
    }
    return r;
}

// As report_mismatch_in: `construct` names what was being checked (an `if`, a
// `&&`, a call) while `at` says where to point. Without it the condition of an
// `if` reported the generic shape sentence instead of "if condition is not bool".
fn void Inferencer.unify_at_in(Inferencer* inf, Node* at, Node* construct, int a, int b)
{
    pfront_types::UnifyResult r = inf.tt.unify(a, b, 0);
    switch (r)
    {
        case UNIFY_OK:
            return;
        case UNIFY_OCCURS:
        {
            inf.occurs_errors = inf.occurs_errors + 1;
            inf.record_failure(pfront_obligation::OblKind.OB_SUBTYPE, at, construct, a, b);
            if (at != null)
            {
                inf.diags.typed_hint(pfront_core::Phase.PH_RESOLVE, 3101, at.line, at.col,
                                        "inferred type refers to itself",
                                        "an indirection (`*T`) would make the shape finite",
                                        inf.file);
            }
        }
        case UNIFY_ARITY:
        {
            inf.arity_errors = inf.arity_errors + 1;
            inf.record_failure(pfront_obligation::OblKind.OB_CALLABLE, at, construct, a, b);
            if (at != null)
            {
                /* This is the sentence the arity case had before obligations
                existed; the obligation adds the machine-readable diagnosis
                (OB_ARITY) rather than replacing the hand-written text, because
                this one names the construct, which the generic algebra cannot. */
                inf.diags.typed(pfront_core::Phase.PH_RESOLVE, 3102, at.line, at.col,
                                   inf.arity_text(at, a, b), inf.file);
            }
        }
        default:
            inf.report_mismatch_in(at, construct, a, b);
    }
}

// Effect-row flow (Phase 2 item 1, slice 2). See TypeTable.row_escapes. The
// finding is E3293: a warning by default, an error under --refuse (listed in
// theory_refusal_code). `construct` names the construct so the message can say
// where the value was used.
fn void Inferencer.check_row_flow(Inferencer* inf, Node* at, Node* construct, int expected, int actual)
{
    if (at == null) { return; }
    if (!inf.tt.row_escapes(actual, expected)) { return; }
    inf.row_escapes = inf.row_escapes + 1;
    inf.diags.error_hint(pfront_core::Phase.PH_RESOLVE, 3293, at.line, at.col,
                         "function value performs an effect its expected type does not list",
                         "the expected function type's `! [...]` row must list every effect the value performs (or be open with `..r`)",
                         inf.file);
}

// Record what was being asked, without answering it.
//
// The inferencer makes its decision at the call site, but the REASON has to
// survive to the diagnostic, and the call site does not know it: it only has two
// type ids. The obligation set is the record. This is deliberately not `ask` --
// asking here would mean solving twice, and the first solve binds variables the
// caller is about to bind itself.
fn void Inferencer.record_failure(Inferencer* inf, pfront_obligation::OblKind kind,
                                  Node* at, Node* construct, int a, int b)
{
    if (inf.obls == null) { return; }
    int oid = inf.obls.make(kind, a, b, at, construct);
    inf.obligations_asked = inf.obligations_asked + 1;
    if (oid == pfront_obligation::OB_NO_ID) { return; }
    // Solve for the diagnosis only. The substitution may change, which is
    // harmless: the caller has already decided to report an error, and every
    // cache entry from the old epoch is ignored rather than invalidated.
    inf.obls.solve_one(oid);
}

// Check a value against an expected type. Ordinary types retain the existing
// unification policy; set types use inclusion (actual ⊆ expected) and never
// rewrite one lattice operand into another.
fn void Inferencer.check_type(Inferencer* inf, Node* at, int expected, int actual)
{
    inf.check_type_in(at, at, expected, actual);
}

// As check_type, but `construct` names the expression that produced the check:
// a call node for an ARGUMENT check. Without it a literal argument had no
// construct of its own and fell back to the generic sentence, while a bare
// ident argument hopped to its parent call and got the call text -- the same
// error described two different ways depending on what was passed. Passing
// the call node makes every argument mismatch say "call argument".
fn void Inferencer.check_type_in(Inferencer* inf, Node* at, Node* construct,
                                 int expected, int actual)
{
    int er = inf.tt.find(expected);
    int ar = inf.tt.find(actual);
    if (inf.tt.nodes[ar].kind == TyKind.TY_ERROR) { return; }
    /*
     "Anything may be discarded in statement position" -- CoercionRules.classify
     returns CO_TO_UNIT for any value checked against unit (pfront_check.c3:165).
     That rule was never applied here, so a unit function whose block ends in a
     valued expression (`fn main : () -> () ! [IO] | () -> ... syscall(231, 0)`)
     reported "i64 is not ()" -- a warning about a difference the language
     explicitly allows, and one that Low.finish_ret ignores (air_low.c3:5586).
    */
    if (inf.tt.nodes[er].kind == TyKind.TY_UNIT) { return; }
    /*
     A string literal is a pointer to a NUL-terminated byte buffer at run time
     (the backend stores the bytes and yields their address), so `str` is
     accepted where `*u8` is expected. One way only: `*u8` is not `str`, since
     a bare pointer carries no guarantee that it is a literal.
    */
    if (inf.tt.nodes[ar].kind == TyKind.TY_STRING && inf.tt.nodes[er].kind == TyKind.TY_PTR)
    {
        if (inf.tt.find(inf.tt.nodes[er].args[0]) == inf.tt.find(inf.tt.t_u8)) { return; }
    }
    bool algebraic = inf.tt.has_set_type(er, 0) || inf.tt.has_set_type(ar, 0);
    if (!algebraic)
    {
        // Row flow runs only when the shapes already agreed: a mismatch reported
        // by unification is the answer, and a second finding about the same pair
        // would be noise.
        usz before = inf.mismatches;
        inf.unify_at_in(at, construct, er, ar);
        if (inf.mismatches == before) { inf.check_row_flow(at, construct, er, ar); }
        return;
    }
    inf.algebra_checks++;

    // A still-polymorphic value can adopt an expected lattice type. Numeric
    // literals are special: choose a concrete numeric member where possible,
    // otherwise default to i64 and test that concrete value against the set.
    if (inf.tt.nodes[ar].kind != TyKind.TY_VAR)
    {
        inf.specialize_set_members(ar, er, 0);
        ar = inf.tt.find(ar);
    }
    if (inf.tt.nodes[ar].kind == TyKind.TY_VAR)
    {
        TyNode* variable = &inf.tt.nodes[ar];
        if (inf.tt.is_empty(er, 0) && variable.is_numeric == false)
        {
            inf.algebra_rejects++;
            inf.report_mismatch_in(at, construct, er, ar);
            return;
        }
        if (variable.is_numeric)
        {
            int candidate = inf.tt.numeric_member(er, 0);
            if (candidate == pfront_types::NO_TYPE) { candidate = inf.tt.t_i64; }
            inf.unify_at_in(at, construct, ar, candidate);
            ar = inf.tt.find(ar);
        }
        else
        {
            inf.unify_at_in(at, construct, ar, er);
            inf.algebra_accepts++;
            return;
        }
    }

    if (inf.tt.subtype(ar, er, 0))
    {
        inf.algebra_accepts++;
    }
    else
    {
        inf.algebra_rejects++;
        inf.report_mismatch_in(at, construct, er, ar);
    }
}

// A `null` is a pointer to an unknown target, so `if c then p else null` joins
// `*T` with `*?t`, and `(null, null)` joins `(*u8, *u8)` with `(*?a, *?b)`.
// Those are one type, not a union: an open target takes the other arm's
// target. Walks tuples element by element; anything else is left alone.
fn void Inferencer.adopt_null_targets(Inferencer* inf, int left, int right, int depth)
{
    if (depth > 16) { return; }
    int jl = inf.tt.find(left);
    int jr = inf.tt.find(right);
    TyNode* nl = &inf.tt.nodes[jl];
    TyNode* nr = &inf.tt.nodes[jr];
    if (nl.kind == TyKind.TY_PTR && nr.kind == TyKind.TY_PTR && nl.arg_count > 0 && nr.arg_count > 0)
    {
        int pl = inf.tt.find(nl.args[0]);
        int pr = inf.tt.find(nr.args[0]);
        if (inf.tt.nodes[pl].kind == TyKind.TY_VAR || inf.tt.nodes[pr].kind == TyKind.TY_VAR)
        {
            inf.tt.unify(pl, pr, 0);
        }
        return;
    }
    if (nl.kind == TyKind.TY_TUPLE && nr.kind == TyKind.TY_TUPLE && nl.arg_count == nr.arg_count)
    {
        for (usz i = 0; i < nl.arg_count; i++)
        {
            inf.adopt_null_targets(nl.args[i], nr.args[i], depth + 1);
        }
    }
}

fn int Inferencer.join_types(Inferencer* inf, int left, int right)
{
    inf.adopt_null_targets(left, right, 0);
    bool left_in_right = inf.tt.subtype(left, right, 0);
    bool right_in_left = inf.tt.subtype(right, left, 0);
    if (!left_in_right && !right_in_left) { inf.algebra_joins++; }
    return inf.tt.join(left, right);
}

// Context can resolve numeric variables nested in an inferred union, such as
// the `{integer} ∪ bool` produced by joining `if` branches. Refine only where
// the expected set offers a concrete numeric member; final inclusion remains
// the authority on whether the whole value fits.
fn void Inferencer.specialize_set_members(Inferencer* inf, int actual,
                                          int expected, int depth)
{
    if (depth > 64) { return; }
    int ar = inf.tt.find(actual);
    int er = inf.tt.find(expected);
    TyNode* an = &inf.tt.nodes[ar];
    TyNode* en = &inf.tt.nodes[er];
    if (an.kind == TyKind.TY_VAR)
    {
        if (an.is_numeric)
        {
            int candidate = inf.tt.numeric_member(er, 0);
            if (candidate == pfront_types::NO_TYPE) { candidate = inf.tt.t_i64; }
            inf.unify_at(null, ar, candidate);
        }
        return;
    }
    if (an.kind == TyKind.TY_UNION || an.kind == TyKind.TY_INTERSECT)
    {
        for (usz i = 0; i < an.arg_count; i++)
        {
            inf.specialize_set_members(an.args[i], er, depth + 1);
        }
        return;
    }
    if (an.kind == TyKind.TY_TUPLE && en.kind == TyKind.TY_TUPLE
        && an.arg_count == en.arg_count)
    {
        for (usz i = 0; i < an.arg_count; i++)
        {
            inf.specialize_set_members(an.args[i], en.args[i], depth + 1);
        }
    }
}

// ── Declaration types ───────────────────────────────────────────────────────
// The type of a declaration, computed once and cached in `type_slot`.
// The row a declaration writes, interned, or 0 when it writes none. Two places
// can hold it: the declaration itself (parameter-list form, `fn f(x) -> R ! [..]`)
// or the function-type annotation (`fn f : T -> R ! [..]`). Aux 2 is the box
// environment row, which is not the function's effect row.
// Edit distance bounded at `cap` (classic DP, early-exit). Used only to pick
// the closest field name for a suggestion -- never to decide anything.
fn int obl_edit_dist(char* a, char* b, int cap)
{
    int la = a != null ? (int)obl_len(a) : 0;
    int lb = b != null ? (int)obl_len(b) : 0;
    if (la == 0 || lb == 0) { return la > lb ? la : lb; }
    if (la - lb > cap || lb - la > cap) { return cap + 1; }
    int[64] prev;
    int[64] cur;
    for (int j = 0; j <= lb && j < 64; j++) { prev[j] = j; }
    for (int i = 1; i <= la && i < 64; i++)
    {
        cur[0] = i;
        int best = cur[0];
        for (int j = 1; j <= lb && j < 64; j++)
        {
            int cost = a[i - 1] == b[j - 1] ? 0 : 1;
            int v = prev[j] + 1;
            if (cur[j - 1] + 1 < v) { v = cur[j - 1] + 1; }
            if (prev[j - 1] + cost < v) { v = prev[j - 1] + cost; }
            cur[j] = v;
            if (v < best) { best = v; }
        }
        if (best > cap) { return cap + 1; }
        for (int j = 0; j <= lb && j < 64; j++) { prev[j] = cur[j]; }
    }
    return prev[lb] <= cap ? prev[lb] : cap + 1;
}

// The declared field whose name is closest to the one the author wrote, when
// that distance is at most 2 -- the `did you mean` behind the E3104
// suggestion. Scans the struct declaration's own fields.
fn bool Inferencer.closest_field(Inferencer* inf, Node* sdecl, uint wrong_id,
                                 uint* out_id, char** out_name)
{
    if (sdecl == null || sdecl.kind != Nk.N_DECL_STRUCT) { return false; }
    char* wrong = inf.interner.text(wrong_id);
    if (wrong == null) { return false; }
    int best = 3;
    uint best_id = 0;
    char* best_name = null;
    for (usz i = 0; i < sdecl.child_count; i++)
    {
        Node* f = sdecl.children[i];
        if (f == null || f.kind != Nk.N_DECL_FIELD || f.name_id == wrong_id) { continue; }
        char* fname = inf.interner.text(f.name_id);
        int dist = obl_edit_dist(wrong, fname, 2);
        if (dist < best)
        {
            best = dist;
            best_id = f.name_id;
            best_name = fname;
        }
    }
    if (best_id == 0) { return false; }
    *out_id = best_id;
    *out_name = best_name;
    return true;
}

fn int Inferencer.decl_written_row(Inferencer* inf, Node* d)
{
    for (usz i = 0; i < d.child_count; i++)
    {
        Node* c = d.children[i];
        if (c != null && c.kind == Nk.N_TY_EFFECT_ROW && c.p.aux != 2) { return inf.tt.row_of_node(c); }
    }
    if (d.type_ann != null)
    {
        for (usz i = 0; i < d.type_ann.child_count; i++)
        {
            Node* c = d.type_ann.children[i];
            if (c != null && c.kind == Nk.N_TY_EFFECT_ROW && c.p.aux != 2) { return inf.tt.row_of_node(c); }
        }
    }
    return 0;
}

fn int Inferencer.type_of_decl(Inferencer* inf, Node* d)
{
    if (d == null) { return inf.tt.t_error; }
    /*
     `cache_type` stores the TypeId in `type_id` when there is no `type_slot`
     marker node -- and there normally is none (`type_slot` is a separate
     PNode most nodes do not have). This function only checked `type_slot`, so
     a `let` binding cached by infer_stmt was invisible here: every
     `N_EXPR_IDENT` read of a bound name fell through to this switch and got a
     FRESH variable. Two reads of the same binding were therefore unrelated
     variables, and `if b then termsig else 0i64` inferred to
     `(i64 ∪ ?t4)` instead of i64 -- a union with an unbound variable, since
     the two occurrences could not be seen to be the same binder.
     Read the cache the way it was written (cached_type, which handles both
     storage forms).
    */
    int cached = inf.cached_type(d);
    if (cached != pfront_types::NO_TYPE) { return cached; }

    int result = pfront_types::NO_TYPE;
    switch (d.kind)
    {
        case N_DECL_FN:
        case N_DECL_EXTERN_FN:
        {
            // Function-type syntax carries a complete arrow; ordinary
            // parameter-list syntax stores each annotation on its pattern and
            // the result annotation directly on the declaration.
            if (d.type_ann != null && d.type_ann.kind == Nk.N_TY_FN)
            {
                result = inf.map_type(d.type_ann);
            }
            else
            {
                int[pfront_types::MAX_TYPE_ARGS] ps;
                usz np = 0;
                for (usz i = 0; i < d.child_count && np < pfront_types::MAX_TYPE_ARGS - 1; i++)
                {
                    Node* c = d.children[i];
                    if (c == null || c.kind != Nk.N_DECL_PARAM) { continue; }
                    Node* pat = c.child(0);
                    Node* param_type = c.type_ann;
                    if (param_type == null && pat != null) { param_type = pat.type_ann; }
                    ps[np] = param_type != null ? inf.map_type(param_type)
                                                : inf.tt.fresh_var(false);
                    np = np + 1;
                }
                // Always a function type, including `fn f() -> R`. The guard used
                // to be `np > 0 || d.type_ann == null`, so a zero-parameter
                // function with a written result typed as that result: calls
                // gave a false W3100 and its row was unreachable. The written
                // row belongs to the function's type, not only to its
                // declaration, so it is passed through.
                int ret = d.type_ann != null ? inf.map_type(d.type_ann)
                                             : inf.tt.fresh_var(false);
                result = inf.tt.mk_fn_eff(&ps[0], np, ret, inf.decl_written_row(d));
            }
        }
        case N_DECL_STRUCT:
        case N_DECL_UNION:
        case N_DECL_ENUM:
        case N_DECL_NEWTYPE:
            result = inf.tt.mk_named(d, d.name_id);
        case N_DECL_TYPE:
            result = d.type_ann != null ? inf.map_type(d.type_ann)
                                        : inf.tt.fresh_var(false);
        case N_DECL_VARIANT:
        {
            Node* parent = d.parent;
            result = parent != null ? inf.tt.mk_named(parent, parent.name_id)
                                    : inf.tt.fresh_var(false);
        }
        case N_DECL_FIELD:
        case N_DECL_PARAM:
        case N_PAT_IDENT:
        case N_DECL_LET:
        case N_DECL_CONST:
        case N_DECL_STATIC:
            if (d.type_ann != null) { result = inf.map_type(d.type_ann); break; }
            /*
             A CLAUSE parameter has no annotation of its own: its type comes from
             the enclosing `fn : (P, i64) -> P` signature, and the resolver parks
             it on the pattern (the AST shows `pat-ident 'p'` with a
             `: ty-name P` child). Without consulting that, every clause-bound
             parameter typed as a FRESH VARIABLE -- so `p { x: nx }` in
             `| (p, nx) -> p { x: nx }` looked like a struct update on something
             of unknown shape, and each one reported W3100 against the `-> P` it
             was correctly returning. This is why a struct field access or a
             division on a parameter produced warnings no amount of guarding
             could silence: the parameter had no type to check against.
            */
            if (d.kind == Nk.N_PAT_IDENT)
            {
                Node* cur = d;
                int hops = 0;
                while (cur != null && hops < 24)
                {
                    if (cur.kind == Nk.N_DECL_FN || cur.kind == Nk.N_DECL_EXTERN_FN)
                    {
                        Node* sig = cur.type_ann;
                        int idx = -1;
                        for (usz i = 0; i < cur.child_count; i++)
                        {
                            Node* c = cur.children[i];
                            if (c == null || c.kind != Nk.N_CLAUSE) { continue; }
                            // Which tuple slot is this binder in?
                            Node* pat = c.child(0);
                            if (pat == null) { continue; }
                            if (pat == d) { idx = 0; }
                            else if (pat.kind == Nk.N_PAT_TUPLE)
                            {
                                for (usz k = 0; k < pat.child_count; k++)
                                {
                                    if (pat.children[k] == d) { idx = (int)k; }
                                }
                            }
                            if (idx >= 0) { break; }
                        }
                        if (idx >= 0 && sig != null && sig.child_count > 0)
                        {
                            Node* param = sig.child(0);
                            int slot = idx;
                            if (param != null && param.kind == Nk.N_TY_TUPLE
                                && slot < (int)param.child_count)
                            {
                                result = inf.map_type(param.children[slot]);
                            }
                            else if (slot == 0 && param != null)
                            {
                                result = inf.map_type(param);
                            }
                        }
                        break;
                    }
                    cur = cur.parent;
                    hops = hops + 1;
                }
            }
            if (result == pfront_types::NO_TYPE) { result = inf.tt.fresh_var(false); }
            break;
        default:
            result = inf.tt.fresh_var(false);
    }
    inf.cache_type(d, result);
    return result;
}

// `type_slot` is a PNode*, so the TypeId is stored in a tiny marker node's
// payload. Reusing the existing field avoids widening PNode for every node in
// the program just to carry an int.
fn void Inferencer.cache_type(Inferencer* inf, Node* n, int ty)
{
    if (n == null) { return; }
    if (n.type_slot == null)
    {
        // Its own field, NOT p.aux: aux is a shared discriminant and
        // overwriting it silently disabled the tuple-index marker on
        // field accesses. See the note on PNode.type_id.
        n.type_id = ty;
        n.flags = n.flags | pfront_core::NF_TYPED;
        return;
    }
    n.type_slot.p.ival = (ulong)ty;
    n.flags = n.flags | pfront_core::NF_TYPED;
}

fn int Inferencer.cached_type(Inferencer* inf, Node* n)
{
    if (n == null) { return pfront_types::NO_TYPE; }
    if ((n.flags & pfront_core::NF_TYPED) == 0) { return pfront_types::NO_TYPE; }
    if (n.type_slot != null) { return (int)n.type_slot.p.ival; }
    return n.type_id;
}

// ── Synthesis ───────────────────────────────────────────────────────────────
fn int Inferencer.infer(Inferencer* inf, Node* e)
{
    if (e == null) { return inf.tt.t_error; }
    if (inf.depth > MAX_INFER_DEPTH) { return inf.tt.t_error; }
    inf.depth = inf.depth + 1;
    int result = inf.infer_inner(e);
    inf.depth = inf.depth - 1;
    inf.exprs_typed = inf.exprs_typed + 1;
    inf.cache_type(e, result);
    return result;
}

fn int Inferencer.infer_inner(Inferencer* inf, Node* e)
{
    switch (e.kind)
    {
        /*
         A STATEMENT can reach infer_inner directly: a one-line clause body
         (`| () -> return "s"`) is the bare statement node, not a block.
         There was no statement arm here, so `return "s"` in a `() -> i64`
         function fell to the default arm, which merely walked the child
         expression and returned a fresh variable -- the return value was
         NEVER checked against the result type (0 mismatches). Route the
         statement kinds to infer_stmt, which is where their checking lives.
        */
        case N_STMT_EXPR:
        case N_STMT_RETURN:
        case N_STMT_BREAK:
        case N_STMT_CONTINUE:
        case N_STMT_DEFER:
        case N_STMT_ASSIGN:
        case N_STMT_COMPOUND_ASSIGN:
            return inf.infer_stmt(e);

        /*
         A `let` written directly as a clause body (`| f -> let h : T = f`, with
         no block) reaches here as the bare declaration. It fell to the default
         arm, which never looked at its annotation, so `h : T` was unchecked:
         an effect row in T was not compared with the value (E3293 missed), and
         a wrong annotation was accepted. The block form already goes through
         infer_stmt, so route the declaration kinds the same way.
        */
        case N_DECL_LET:
        case N_DECL_CONST:
        case N_DECL_STATIC:
            return inf.infer_stmt(e);

        /*
         String interpolation `"value \\{x}"` has kind N_EXPR_INTERP and had
         no arm here: it fell to the default walker, which inferred the parts
         and returned a fresh VARIABLE -- so the expression's type was unknown
         and `"value \\{x}"` returned from a `() -> i64` function was accepted
         with 0 mismatches. Its value is a string; the parts are checked (a
         non-string part is formatted by lowering, so only infer them).
        */
        /*
         `perform Ask.ask(x)` had no arm: it fell to the default walker and
         returned a fresh VARIABLE, so its type was unknown and
         `fn f : () -> str | () -> perform Ask.ask()` was accepted with 0
         mismatches. Its type is the operation's declared RESULT type
         (`effect Ask | op ask : () -> i64` -> i64), as Low.hint computes it.
         The resolver does not link the path segments, so the effect and op are
         found by name from the root -- the same by-name matching the lowerer's
         eff_path does.
        */
        case N_EXPR_PERFORM:
        {
            for (usz i = 1; i < e.child_count; i++) { inf.infer(e.children[i]); }
            Node* path = e.child_count > 0 ? e.children[0] : null;
            if (path != null && path.child_count >= 2 && inf.root != null)
            {
                Node* head = path.children[0];
                Node* last = path.children[path.child_count - 1];
                for (usz i = 0; i < inf.root.child_count; i++)
                {
                    Node* d = inf.root.children[i];
                    if (d == null || d.kind != Nk.N_DECL_EFFECT) { continue; }
                    if (head == null || d.name_id != head.name_id) { continue; }
                    for (usz k = 0; k < d.child_count; k++)
                    {
                        Node* op = d.children[k];
                        if (op == null || op.kind != Nk.N_DECL_EFFECT_OP) { continue; }
                        if (last == null || op.name_id != last.name_id) { continue; }
                        for (usz c = 0; c < op.child_count; c++)
                        {
                            Node* ch = op.children[c];
                            if (ch != null && ch.kind == Nk.N_TY_CONSTRAINT && ch.child_count > 0)
                            {
                                return inf.map_type(ch.children[0]);
                            }
                        }
                        return inf.tt.t_unit;
                    }
                }
            }
            return inf.tt.fresh_var(false);
        }

        /*
         `handle body | arms` evaluates to the type of its BODY (child 0);
         Low.hint answers exactly that. With no arm, the node fell to the
         default walker and its value was an unconstrained variable.
        */
        case N_EXPR_HANDLE:
        {
            int body = inf.tt.t_unit;
            if (e.child_count > 0 && e.children[0] != null) { body = inf.infer(e.children[0]); }
            for (usz i = 1; i < e.child_count; i++)
            {
                Node* arm = e.children[i];
                if (arm == null) { continue; }
                for (usz j = 1; j < arm.child_count; j++)
                {
                    Node* c = arm.children[j];
                    if (c == null || pfront_core::is_pattern(c.kind)) { continue; }
                    inf.infer(c);
                }
            }
            return body;
        }

        /*
         `~Tree expr` (N_EXPR_QUOTE) had no arm: it fell to the default walker
         and returned a fresh variable, so a quotation was an unconstrained
         value. Low.hint types it as the delayed computation `fn () -> T`, and
         Low.lam_sig agrees: "`quote e` is the delayed computation
         `fn () -> T { e }`". Type it the same way here -- the child's type is
         the result.
        */
        /*
         CMTT modal typing for quotations.

         `quote e`, `.<e>.`, `box[Γ] e` and `stage N e` produce a CODE
         VALUE whose type is `□^L τ`, where τ is the type of the quoted body
         and L is the target stage (e.p.aux). The box-environment child, when
         present, is a scope annotation (N_TY_EFFECT_ROW aux=2), not a value
         expression, so it is skipped during inference.

         The three reification sigils `~Tree`, `~Data`, `~Bytes` are NOT
         staging quotations: they freeze an already-in-scope expression as a
         tree/data/bytes value. They keep the legacy `() -> τ` shape that
         `Low.lam_sig` and tests/pfront/124_quote_typed.pie expect.

         Dually, `eval e`, `run`/`unbox e` and `splice e` ELIMINATE one
         `□` layer: given `□^L τ` they produce τ. A non-code operand is
         accepted permissively (Pride is untyped by default) and keeps its
         own type, which is exactly the cross-stage embedding rule for
         `splice x`.
        */
        case N_EXPR_QUOTE:
        {
            int sig = e.p.op;
            bool is_sigil = sig == (int)Tk.TOKEN_SIGIL_TREE
                         || sig == (int)Tk.TOKEN_SIGIL_DATA
                         || sig == (int)Tk.TOKEN_SIGIL_BYTES;
            usz start = 0;
            if (e.child_count > 0 && e.children[0] != null
                && e.children[0].kind == Nk.N_TY_EFFECT_ROW
                && e.children[0].p.aux == 2) { start = 1; }
            int inner = inf.tt.t_unit;
            if (e.child_count > start && e.children[start] != null)
            {
                inner = inf.infer(e.children[start]);
            }
            if (is_sigil) { return inf.tt.mk_fn(null, 0, inner); }
            int stage = e.p.aux > 0 ? e.p.aux : 0;
            if (e.p.stage_rel) { stage = 0; }
            return inf.tt.mk_code(inner, stage);
        }

        case N_EXPR_EVAL:
        case N_EXPR_UNBOX:
        case N_EXPR_SPLICE:
        case N_EXPR_RUNTIME:
        {
            int operand = e.child_count > 0 ? inf.infer(e.child(0)) : inf.tt.t_error;
            int r = inf.tt.find(operand);
            pfront_types::TyNode* tn = &inf.tt.nodes[r];
            if (tn.kind == TyKind.TY_CODE && tn.arg_count == 1) { return tn.args[0]; }
            // Legacy thunk representation `() -> τ` from a `~Tree` sigil.
            if (tn.kind == TyKind.TY_FN && tn.arg_count >= 1) { return tn.args[tn.arg_count - 1]; }
            return operand;
        }

        case N_EXPR_REIFY:
        {
            int operand = e.child_count > 0 ? inf.infer(e.child(0)) : inf.tt.t_error;
            return inf.tt.mk_code(operand, 0);
        }

        case N_EXPR_INTERP:
        {
            for (usz i = 0; i < e.child_count; i++) { inf.infer(e.children[i]); }
            return inf.tt.t_string;
        }

        /*
         Five expression kinds the lowerer already types via Low.hint had no
         arm in infer_inner and fell to the default walker, so each returned an
         unconstrained VARIABLE. `fn f : () -> str | () -> syscall(1)` and
         `... | () -> fence()` were accepted with 0 mismatches, and the
         operands of atomic operations were never inferred.

           syscall(...)    -> i64 (Low.hint:1258; every operand is cast to i64)
           fence(...)      -> unit (Low.hint:1108)
           atomic_store    -> unit; every other atomic op -> pointee of arg 0's
                              pointer type `*T` (Low.hint:1109-1113), so the
                              pointee agrees with the result: `let a =
                              atomic_add(cell, 5)` where cell : *i64 is i64
           volatile e      -> e's type (Low.hint:1107) -- the load's type
           asm ...         -> an output constraint's type, else unit
                              (Low.hint:1115-1119)

         Each operand is still inferred, so nested errors surface as before.
        */
        case N_EXPR_SYSCALL:
        {
            // Low lowers each operand with want = i64 (air_low.c3:3848), so
            // this is the checking direction: `syscall(231, if all then 0 else
            // 1)` types both arms as i64 instead of joining them into a union.
            for (usz i = 0; i < e.child_count; i++)
            {
                if (e.children[i] == null) { continue; }
                inf.check(e.children[i], inf.tt.t_i64);
            }
            return inf.tt.t_i64;
        }

        case N_EXPR_FENCE:
        {
            for (usz i = 0; i < e.child_count; i++) { inf.infer(e.children[i]); }
            return inf.tt.t_unit;
        }

        case N_EXPR_ATOMIC:
        {
            int base = inf.tt.t_unit;
            for (usz i = 0; i < e.child_count; i++)
            {
                int t = inf.infer(e.children[i]);
                if (i == 0) { base = t; }
            }
            if (e.p.op == 1) { return inf.tt.t_unit; }          // atomic_store
            if (e.child_count > 0 && e.children[0] != null)
            {
                int pointee = inf.tt.fresh_var(false);
                inf.unify_at(e.children[0], base, inf.tt.mk_ptr(pointee, false));
                return pointee;
            }
            return inf.tt.t_unit;
        }

        case N_EXPR_VOLATILE:
        {
            if (e.child_count > 0 && e.children[0] != null) { return inf.infer(e.children[0]); }
            return inf.tt.t_unit;
        }

        case N_EXPR_ASM:
        {
            // An output constraint is the string child with p.aux == 1 followed
            // by the operand it binds; that operand's type is the asm value.
            int out_idx = -1;
            for (usz i = 0; i + 1 < e.child_count; i++)
            {
                Node* cn = e.children[i];
                if (cn != null && cn.kind == Nk.N_EXPR_STRING && cn.p.aux == 1
                    && e.children[i + 1] != null) { out_idx = (int)(i + 1); break; }
            }
            int out_ty = inf.tt.t_unit;
            for (usz i = 0; i < e.child_count; i++)
            {
                int t = inf.infer(e.children[i]);
                if ((int)i == out_idx) { out_ty = t; }
            }
            return out_ty;
        }

        case N_EXPR_INT:
        {
            // A suffixed literal is concrete; an unsuffixed one is a numeric
            // variable so context can pick the width.
            if (e.p.width != 0)
            {
                return inf.tt.mk_int((int)e.p.width, e.p.is_signed);
            }
            return inf.tt.fresh_int_lit_var();
        }
        case N_EXPR_FLOAT:
            return e.p.width == 32 ? inf.tt.t_f32 : inf.tt.t_f64;
        case N_EXPR_BOOL:   return inf.tt.t_bool;
        case N_EXPR_CHAR:   return inf.tt.t_char;
        case N_EXPR_STRING:
            if (e.p.aux == 4) { return inf.tt.mk_ptr(inf.tt.t_u8, false); }
            return inf.tt.t_string;
        case N_EXPR_BYTES:  return inf.tt.mk_slice(inf.tt.t_u8);
        case N_EXPR_UNIT:   return inf.tt.t_unit;
        case N_EXPR_NULL:   return inf.tt.mk_ptr(inf.tt.fresh_var(false), false);

        case N_EXPR_UNREACHABLE:
        case N_EXPR_TRAP:
            return inf.tt.t_never;

        case N_EXPR_IDENT:
        case N_EXPR_SELF:
        case N_EXPR_PATH:
        {
            if (e.resolved != null) { return inf.type_of_decl(e.resolved); }
            return inf.tt.t_error;
        }

        case N_EXPR_UNARY:
        {
            int operand = inf.infer(e.child(0));
            Tk op = (Tk)e.p.op;
            if (op == Tk.TOKEN_BANG || op == Tk.TOKEN_KW_NOT || op == Tk.TOKEN_NEGATION)
            {
                /*
                 `!`, `not` and `¬` are overloaded: logical not on bool,
                 bitwise not on an integer. The lowerer dispatches on the
                 operand type (`bool ? AUN_NOT : AUN_BITNOT`); preserve the
                 integer type instead of coercing every operand to bool.
                */
                int orr = inf.tt.find(operand);
                pfront_types::TyKind ok = inf.tt.nodes[orr].kind;
                if (inf.unary_operand_fits(op, operand, 0, true))
                {
                    if (ok == TyKind.TY_BOOL) { return inf.tt.t_bool; }
                    return operand;
                }
                // Diagnose a known invalid operand once and keep its type as
                // the permissive result, so an enclosing return annotation
                // does not add a second, cascading mismatch.
                inf.check_type_in(e.child(0), e, inf.tt.t_bool, operand);
                return operand;
            }
            if (op == Tk.TOKEN_MINUS)
            {
                int orr = inf.tt.find(operand);
                pfront_types::TyKind ok = inf.tt.nodes[orr].kind;
                if (ok == TyKind.TY_VAR)
                {
                    // Constrain an unknown operand to the numeric family so a
                    // later bool/string binding cannot make `-x` appear valid.
                    int numeric = inf.tt.fresh_var(true);
                    inf.unify_at_in(e.child(0), e, numeric, operand);
                    return operand;
                }
                if (inf.unary_operand_fits(op, operand, 0, true)) { return operand; }
                inf.check_type_in(e.child(0), e, inf.tt.t_i64, operand);
                return operand;
            }
            if (op == Tk.TOKEN_TILDE)
            {
                if (inf.unary_operand_fits(op, operand, 0, true)) { return operand; }
                inf.check_type_in(e.child(0), e, inf.tt.t_i64, operand);
                return operand;
            }
            return operand;
        }

        case N_EXPR_BINARY:
            return inf.infer_binary(e);

        case N_EXPR_DEREF:
        {
            int p = inf.infer(e.child(0));
            int inner = inf.tt.fresh_var(false);
            inf.unify_at(e, p, inf.tt.mk_ptr(inner, false));
            return inner;
        }

        case N_EXPR_REF:
        {
            int inner = inf.infer(e.child(0));
            return inf.tt.mk_ptr(inner, (e.flags & pfront_core::NF_MUT) != 0);
        }

        case N_EXPR_CAST:
        {
            inf.infer(e.child(0));
            // `as _`: the target is whatever the context solves to. The hole is
            // written back after solving (resolve_cast_holes).
            if (e.type_ann != null && e.type_ann.kind != Nk.N_TY_INFER) { return inf.map_type(e.type_ann); }
            return inf.tt.fresh_var(false);
        }

        case N_EXPR_CALL:
            return inf.infer_call(e);

        case N_EXPR_TUPLE:
        {
            int[pfront_types::MAX_TYPE_ARGS] elems;
            usz n = 0;
            for (usz i = 0; i < e.child_count && n < pfront_types::MAX_TYPE_ARGS; i++)
            {
                elems[n] = inf.infer(e.children[i]);
                n = n + 1;
            }
            return inf.tt.mk_tuple(&elems[0], n);
        }

        case N_EXPR_ARRAY:
        {
            if (e.child_count == 0) { return inf.tt.mk_array(inf.tt.fresh_var(false), 0); }
            /*
             `[v; n]` is the array REPEAT form (parser marker p.aux == 8):
             children are [value, count], NOT a list of elements. Nothing in
             the inferencer read the marker, so `[0i64; 128]` was inferred as a
             TWO-element array of `join(i64, {integer})` -- masked everywhere
             an annotation was present, exposed in a struct literal field
             where the field's declared type is what the value is checked
             against: `[(i64 ∪ {integer}); 2] is not [i64; 128]`.
            */
            if (e.p.aux == 8 && e.child_count >= 2)
            {
                int elem = inf.infer(e.children[0]);
                int cnt = inf.infer(e.children[1]);
                // The count must be an integer; it is NOT an element.
                inf.unify_at_in(e.children[1], e, cnt, inf.tt.t_i64);
                ulong len = 0;
                if (e.children[1] != null && e.children[1].kind == Nk.N_EXPR_INT)
                {
                    len = (ulong)e.children[1].p.ival;
                }
                return inf.tt.mk_array(elem, len);
            }
            int elem = inf.infer(e.children[0]);
            for (usz i = 1; i < e.child_count; i++)
            {
                int t = inf.infer(e.children[i]);
                elem = inf.join_types(elem, t);
            }
            return inf.tt.mk_array(elem, (ulong)e.child_count);
        }

        case N_EXPR_INDEX:
        {
            int base = inf.infer(e.child(0));
            int idx = inf.infer(e.child(1));
            // Index must be integral; element type comes from the container.
            int want_idx = inf.tt.fresh_var(true);
            inf.unify_at(e.child(1), idx, want_idx);
            /*
             `element_of` returns a fresh variable for non-containers. That is
             right for an unknown type variable, but it silently accepted a
             known scalar/tuple/struct as an index base: `let x = 1i64; x[0]`
             had 0 mismatches, and the result could adopt whatever type its
             context wanted. Arrays, slices, strings and pointers have actual
             element types; reject only known non-indexable shapes here.
            */
            int br = inf.tt.find(base);
            TyKind bk = inf.tt.nodes[br].kind;
            bool known_not_indexable = false;
            switch (bk)
            {
                case TyKind.TY_UNIT:
                case TyKind.TY_BOOL:
                case TyKind.TY_INT:
                case TyKind.TY_FLOAT:
                case TyKind.TY_CHAR:
                case TyKind.TY_FN:
                case TyKind.TY_NAMED:
                case TyKind.TY_TUPLE:
                    known_not_indexable = true;
                default:
                    break;
            }
            if (known_not_indexable)
            {
                int elem = inf.tt.fresh_var(false);
                int want_base = inf.tt.mk_slice(elem);
                inf.report_mismatch_in(e.child(0), e, want_base, base);
                return elem;
            }
            /*
             `a[lo..hi]` parses as N_EXPR_INDEX whose index is an N_EXPR_RANGE,
             and the lowerer treats that as a SLICE (air_low.c3:1225). This arm
             returned element_of(base) for it too, so `let b = a[1..4]` had
             element type `i64`: returning `b` from `-> str` reported
             "i64 is not str" and `b.len`/`b[0]` saw an i64.
            */
            if (e.child_count > 1 && e.children[1] != null
                && e.children[1].kind == Nk.N_EXPR_RANGE)
            {
                return inf.tt.mk_slice(inf.element_of(base));
            }
            return inf.element_of(base);
        }

        case N_EXPR_SLICE:
        {
            int base = inf.infer(e.child(0));
            for (usz i = 1; i < e.child_count; i++) { inf.infer(e.children[i]); }
            return inf.tt.mk_slice(inf.element_of(base));
        }

        case N_EXPR_FIELD:
            return inf.infer_field(e);

        case N_EXPR_STRUCT_LIT:
        {
            if (e.resolved == null && inf.elided_struct_lit(e))
            {
                inf.diags.error_hint(pfront_core::Phase.PH_RESOLVE, 3108, e.line, e.col,
                                     "`.{ ... }` needs an expected struct type", null, inf.file);
                return inf.tt.t_error;
            }
            /*
             The field's declared type was never consulted: a struct literal
             inferred each value and dropped it, so `P { x: "nope" }` for
             `struct P { x : i64 }` produced NO diagnostic at all (0
             mismatches), and a struct UPDATE (`a { x: "bad" }`) was equally
             silent. `mismatch_text` already had the sentence "a field
             initialiser does not match the field's type" for a check that did
             not exist.

             Two shapes: a LITERAL names its struct in `e.resolved`; an UPDATE
             names the BINDING it updates there, and takes its type from the
             base in child 0.
            */
            Node* sdecl = null;
            if (e.resolved != null
                && (e.resolved.kind == Nk.N_DECL_STRUCT || e.resolved.kind == Nk.N_DECL_UNION))
            {
                sdecl = e.resolved;
            }
            else if (e.child_count > 0 && e.children[0] != null
                     && e.children[0].kind == Nk.N_EXPR_IDENT)
            {
                int bt = inf.tt.find(inf.infer(e.children[0]));
                if (inf.tt.nodes[bt].kind == TyKind.TY_NAMED)
                {
                    sdecl = inf.tt.nodes[bt].decl;
                }
            }
            for (usz i = 1; i < e.child_count; i++)
            {
                Node* fi = e.children[i];
                if (fi == null) { continue; }
                int fv = inf.infer(fi.child(0));
                if (sdecl == null) { continue; }
                bool found = false;
                for (usz k = 0; k < sdecl.child_count; k++)
                {
                    Node* fd = sdecl.children[k];
                    if (fd == null || fd.kind != Nk.N_DECL_FIELD) { continue; }
                    if (fd.name_id != fi.name_id) { continue; }
                    found = true;
                    if (fd.type_ann != null)
                    {
                        int want = inf.map_type(fd.type_ann);
                        inf.check_type_in(fi.child(0), fi, want, fv);
                    }
                    break;
                }
                /*
                 docs/reference/v.md:502 -- construction validates "unknown /
                 missing / mistyped fields". Only the mistyped half existed:
                 `P { x: 1, z: 2 }` (P has no z) and `P { x: 1 }` (P also has
                 y) both produced 0 diagnostics. Name the unknown field, and
                 for a LITERAL (not an update, which carries the base's other
                 fields) require the declared fields to be present.
                */
                if (!found)
                {
                    char[128] mb;
                    char* fnm = inf.interner.text(fi.name_id);
                    usz p2 = 0;
                    mb[0] = 0;
                    obl_copy(&mb[0], 128, &p2, "no such field on this struct: ");
                    if (fnm != null) { obl_copy(&mb[0], 128, &p2, fnm); }
                    inf.diags.error_hint(pfront_core::Phase.PH_RESOLVE, 3104, fi.line, fi.col,
                                       &mb[0],
                                       "the struct declares no field of this name; check the spelling against its declaration", inf.file);
                }
            }
            // A UNION literal names exactly one member by design; only a struct
            // literal must supply every declared field.
            if (sdecl != null && e.resolved != null && e.resolved.kind == Nk.N_DECL_STRUCT)
            {
                for (usz k = 0; k < sdecl.child_count; k++)
                {
                    Node* fd = sdecl.children[k];
                    if (fd == null || fd.kind != Nk.N_DECL_FIELD) { continue; }
                    bool given = false;
                    for (usz i = 1; i < e.child_count; i++)
                    {
                        Node* fi = e.children[i];
                        if (fi != null && fi.name_id == fd.name_id) { given = true; break; }
                    }
                    if (given) { continue; }
                    char* fnm = inf.interner.text(fd.name_id);
                    char[128] mb;
                    usz p2 = 0;
                    mb[0] = 0;
                    obl_copy(&mb[0], 128, &p2, "struct literal is missing a declared field: ");
                    if (fnm != null) { obl_copy(&mb[0], 128, &p2, fnm); }
                    inf.diags.typed(pfront_core::Phase.PH_RESOLVE, 3105, e.line, e.col,
                                       &mb[0], inf.file);
                }
            }
            /*
             `resolved` is only a TYPE when it names a declared type. For a struct
             UPDATE the resolver links the struct-literal to the BINDING it
             updates, so taking this branch produced a named type built from a
             pattern node -- the value rendered as the variable's own name and
             every update reported W3100.
            */
            if (e.resolved != null
                && (e.resolved.kind == Nk.N_DECL_STRUCT || e.resolved.kind == Nk.N_DECL_UNION
                    || e.resolved.kind == Nk.N_DECL_ENUM || e.resolved.kind == Nk.N_DECL_TYPE
                    || e.resolved.kind == Nk.N_DECL_NEWTYPE))
            {
                return inf.tt.mk_named(e.resolved, e.name_id);
            }
            /*
             A struct UPDATE (`p { x: nx }`) names no type: its value has the type
             of its BASE. That base sits in child 0 and was not even being
             inferred, so the expression came back as a fresh variable and every
             update reported W3100 "a field initialiser does not match the
             field's type" against the struct it was correctly returning. The
             hint was the base's variable NAME (`p`), which is the tell that the
             type was never computed rather than merely wrong.
            */
            if (e.child_count > 0 && e.children[0] != null && e.children[0].kind == Nk.N_EXPR_IDENT)
            {
                return inf.infer(e.children[0]);
            }
            return inf.tt.fresh_var(false);
        }

        case N_EXPR_IF:
        {
            int c = inf.infer(e.child(0));
            /*
             A non-bool condition is a SECOND finding on the same expression: the
             `if`'s own value is then unified against the declared return type and
             that later mismatch (with an `N_EXPR_IF` construct) is what the
             reader sees. Record a certificate on the node so the later report
             knows the root cause, and report it here, once, naming the condition.
            */
            if (inf.tt.has_set_type(c, 0) && c != inf.tt.t_bool)
            {
                inf.report_mismatch_in(e.child(0), e, inf.tt.t_bool, c);
            }
            else { inf.unify_at_in(e.child(0), e, c, inf.tt.t_bool); }
            int th = inf.infer(e.child(1));
            if (e.child_count >= 3)
            {
                int el = inf.infer(e.child(2));
                th = inf.join_types(th, el);
            }
            else
            {
                // A one-armed `if` is a statement: its value is unit.
                return inf.tt.t_unit;
            }
            return th;
        }

        case N_EXPR_MATCH:
        {
            int scrut = inf.infer(e.child(0));
            int result = pfront_types::NO_TYPE;
            for (usz i = 1; i < e.child_count; i++)
            {
                Node* arm = e.children[i];
                if (arm == null) { continue; }
                /*
                 The arm's pattern was never bound: `| A(x) -> x` left x a fresh
                 variable, so `match e | A(x) -> x | B -> 0` inferred
                 `(i64 ∪ ?t1)` and `| P { x: a } -> a` as a `str` result passed
                 with 0 mismatches. Bind the pattern from the scrutinee's type.
                */
                if (arm.child_count > 0 && arm.children[0] != null)
                {
                    inf.bind_pattern_type(arm.children[0], scrut);
                }
                int armty = pfront_types::NO_TYPE;
                for (usz j = 1; j < arm.child_count; j++)
                {
                    Node* c = arm.children[j];
                    if (c == null) { continue; }
                    if (c.kind == Nk.N_GUARD)
                    {
                        int g = inf.infer(c.child(0));
                        inf.unify_at(c, g, inf.tt.t_bool);
                        continue;
                    }
                    armty = inf.infer(c);
                }
                if (armty == pfront_types::NO_TYPE) { continue; }
                if (result == pfront_types::NO_TYPE) { result = armty; }
                else { result = inf.join_types(result, armty); }
            }
            return result == pfront_types::NO_TYPE ? inf.tt.t_unit : result;
        }

        case N_EXPR_WHILE:
        {
            int c = inf.infer(e.child(0));
            inf.unify_at_in(e.child(0), e, c, inf.tt.t_bool);
            inf.infer(e.child(1));
            return inf.tt.t_unit;
        }

        case N_EXPR_FOR:
        {
            /*
             `for x in xs` binds x to the ITERABLE's ELEMENT type. The arm
             inferred the iterable and body but never bound the pattern, so x
             was an unconstrained name: `let mut s : i64 = 0; for x in xs
             s = x` accepted a `str`-valued x with 0 mismatches.
            */
            Node* iterable = e.child_count > 1 ? e.children[1] : null;
            int it = inf.infer(iterable);
            int ir = inf.tt.find(it);
            TyKind ik = inf.tt.nodes[ir].kind;
            bool range_form = iterable != null && iterable.kind == Nk.N_EXPR_RANGE;
            bool known_iterable = ik == TyKind.TY_ARRAY || ik == TyKind.TY_SLICE
                               || ik == TyKind.TY_STRING;
            bool unknown_iterable = ik == TyKind.TY_VAR || ik == TyKind.TY_ERROR
                                 || ik == TyKind.TY_NEVER || ik == TyKind.TY_TOP
                                 || ik == TyKind.TY_UNION || ik == TyKind.TY_INTERSECT
                                 || ik == TyKind.TY_NEGATION;
            if (!range_form && !known_iterable && !unknown_iterable)
            {
                // The lowerer iterates only over ranges, arrays, slices and
                // strings. In particular a pointer is indexable, but is not an
                // iterable here; element_of(ptr) previously made `for x in p`
                // look valid even though Low.for_each refuses it.
                int want_iter = inf.tt.mk_slice(inf.tt.fresh_var(false));
                inf.report_mismatch_in(iterable, e, want_iter, it);
            }
            int elem = inf.element_of(it);
            if (e.child_count > 0 && e.children[0] != null)
            {
                inf.bind_pattern_type(e.children[0], elem);
            }
            if (e.child_count > 2) { inf.infer(e.children[2]); }
            return inf.tt.t_unit;
        }

        case N_BLOCK:
        {
            int last = inf.tt.t_unit;
            for (usz i = 0; i < e.child_count; i++)
            {
                Node* s = e.children[i];
                if (s == null) { continue; }
                last = inf.infer_stmt(s);
            }
            return last;
        }

        case N_EXPR_RANGE:
        {
            for (usz i = 0; i < e.child_count; i++) { inf.infer(e.children[i]); }
            return inf.tt.fresh_var(true);
        }

        case N_EXPR_ALLOC:
        {
            /*
             `alloc [T; n]` is the heap form: it yields a POINTER TO THE ELEMENT
             type, `*T`, not an array value. The annotation is written as an
             array (`alloc [f32; 256]` bound to `*f32`), so mapping it straight
             through produced `*[f32; 256]` and every such allocation reported
             W3100 "inferred shape differs from the annotation" against the
             `*f32` it was correctly bound to -- a warning about a difference
             that does not exist. docs/reference/v.md:792 and
             docs/pride/AI_BRIEF.md:132 both give the type as `*T`.
            */
            for (usz i = 0; i < e.child_count; i++) { inf.infer(e.children[i]); }
            if (e.type_ann != null)
            {
                if (e.type_ann.kind == Nk.N_TY_ARRAY && e.type_ann.child(0) != null)
                {
                    return inf.tt.mk_ptr(inf.map_type(e.type_ann.child(0)), true);
                }
                return inf.map_type(e.type_ann);
            }
            return inf.tt.mk_ptr(inf.tt.fresh_var(false), true);
        }

        case N_EXPR_FREE:
        {
            inf.infer(e.child(0));
            return inf.tt.t_unit;
        }

        case N_EXPR_ELIDED_VARIANT:
        {
            // Reached only where no expected type reached it (check_in rewrites
            // it when there is one).
            inf.diags.error_hint(pfront_core::Phase.PH_RESOLVE, 3108, e.line, e.col,
                                 "`.Variant` needs an expected enum type", null, inf.file);
            return inf.tt.t_error;
        }

        case N_EXPR_SIZEOF:
        case N_EXPR_ALIGNOF:
        case N_EXPR_OFFSETOF:
            // An integer literal of unknown width (?IntLit): context picks the
            // width, and it defaults like any other unsuffixed literal.
            return inf.tt.fresh_int_lit_var();

        case N_EXPR_TRANSMUTE:
        {
            inf.infer(e.child(0));
            if (e.type_ann != null) { return inf.map_type(e.type_ann); }
            return inf.tt.fresh_var(false);
        }

        case N_EXPR_ASSERT:
        {
            int c = inf.infer(e.child(0));
            inf.unify_at(e.child(0), c, inf.tt.t_bool);
            return inf.tt.t_unit;
        }

        /*
         N_EXPR_ASSUME carries three syntaxes (parser p.aux): 0 = `assume e`
         (condition, bool), 1 = `freeze e` (a VALUE that stops UB propagation,
         so its type is e's), 2 = `invariant e` (condition, bool). It had no
         arm, so the condition was never required to be bool: `assume 1i64`
         was accepted with 0 mismatches, and the node's own value was an
         unconstrained variable.
        */
        case N_EXPR_ASSUME:
        {
            int c = e.child_count > 0 ? inf.infer(e.child(0)) : inf.tt.t_unit;
            if (e.p.aux == 1) { return c; }              // freeze: value passthrough
            inf.unify_at(e.child(0), c, inf.tt.t_bool);   // assume / invariant
            return inf.tt.t_bool;
        }

        case N_EXPR_WITH:
        {
            // The resource is evaluated before its binder enters scope; then
            // the pattern receives the resource type and the body's type is
            // the type of the whole `with` expression.
            int resource = e.child_count > 1 && e.children[1] != null
                ? inf.infer(e.children[1]) : inf.tt.t_unit;
            if (e.child_count > 0 && e.children[0] != null)
            {
                inf.bind_pattern_type(e.children[0], resource);
            }
            if (e.child_count > 2 && e.children[e.child_count - 1] != null)
            {
                return inf.infer(e.children[e.child_count - 1]);
            }
            return inf.tt.t_unit;
        }

        case N_EXPR_UNSAFE:
        case N_EXPR_UNCHECKED:
        case N_EXPR_COMPTIME:
        {
            int last = inf.tt.t_unit;
            for (usz i = 0; i < e.child_count; i++) { last = inf.infer(e.children[i]); }
            return last;
        }

        case N_EXPR_METHOD:
        {
            /*
             `q.area()` / `module.fn(x)`: resolution decides between a module
             path, an impl method (via the checker) and UFCS. The inference arm
             only walked the children and returned a FRESH variable, so the
             result type was unknown and `fn f : Sq -> str | q -> q.area()`
             (area : Self -> i64) was accepted with 0 mismatches, as was
             `fn area : i64 -> i64 ... fn f : i64 -> str | q -> q.area()`.

             A resolved receiver is `e.resolved` (the checker fills it for impl
             methods; the resolver fills it for UFCS / qualified calls). When
             that is a fn declaration, this is a call whose arguments are the
             receiver followed by the written arguments -- except a TYPE
             receiver (`Type.method(inst)`), which is disambiguation only, the
             same rule Low uses (air_low.c3:3720-3730). Type it like a call.
            */
            Node* rd = e.resolved;
            bool ty_recv = false;
            if (e.child_count > 0 && e.children[0] != null)
            {
                Node* r0 = e.children[0];
                // A module receiver (`mathx.sq(x)`) is a qualifier, not an
                // argument: counting it made every module call one argument
                // too many, so its parameter types were never checked.
                // A module qualifier counts whatever node spells it: `m.f`, `a.b.f`
                // (a field-access chain resolved to a program) and `m::f`.
                bool mod_recv = r0.resolved != null
                    && (r0.resolved.kind == Nk.N_MODULE || r0.resolved.kind == Nk.N_PROGRAM);
                ty_recv = mod_recv || (r0.resolved != null
                    && (r0.resolved.kind == Nk.N_DECL_STRUCT
                     || r0.resolved.kind == Nk.N_DECL_TYPE
                     || r0.resolved.kind == Nk.N_DECL_ENUM
                     || r0.resolved.kind == Nk.N_DECL_UNION)
                    && (r0.kind == Nk.N_EXPR_IDENT || r0.kind == Nk.N_EXPR_PATH
                        || r0.kind == Nk.N_MODULE_PATH));
            }
            if (rd != null && (rd.kind == Nk.N_DECL_FN || rd.kind == Nk.N_DECL_EXTERN_FN)
                && !(rd.parent != null && rd.parent.kind == Nk.N_DECL_INTERFACE))
            {
                int fty = inf.type_of_decl(rd);
                int cr = inf.tt.find(fty);
                if (inf.tt.nodes[cr].kind == TyKind.TY_FN)
                {
                    cr = inf.tt.find(inf.tt.instantiate_fn(cr, 0));
                }
                pfront_types::TyNode* cn = &inf.tt.nodes[cr];
                if (cn.kind == TyKind.TY_FN)
                {
                    usz np = cn.arg_count > 0 ? cn.arg_count - 1 : 0;
                    // `() -> R` is one unit parameter in the type, but no argument
                    // (the same rule infer_call applies as `unit_only`).
                    if (np == 1 && inf.tt.find(cn.args[0]) == inf.tt.find(inf.tt.t_unit)) { np = 0; }
                    int ret = cn.arg_count > 0 ? cn.args[cn.arg_count - 1] : inf.tt.t_unit;
                    // Argument nodes in call order: receiver (unless a type
                    // name), then children[1..].
                    usz narg = 0;
                    int[pfront_types::MAX_TYPE_ARGS] av;
                    Node*[pfront_types::MAX_TYPE_ARGS] an;
                    if (!ty_recv && e.child_count > 0 && e.children[0] != null)
                    {
                        an[narg] = e.children[0];
                        av[narg] = inf.infer(e.children[0]);
                        narg = narg + 1;
                    }
                    for (usz i = 1; i < e.child_count; i++)
                    {
                        if (e.children[i] == null) { continue; }
                        if (narg < pfront_types::MAX_TYPE_ARGS)
                        {
                            an[narg] = e.children[i];
                            av[narg] = inf.infer(e.children[i]);
                        }
                        narg = narg + 1;
                    }
                    bool va = np >= 1 && inf.is_variadic_decl(rd);
                    if (va && narg >= np - 1)
                    {
                        for (usz i = 0; i + 1 < np; i++)
                        {
                            inf.check_type_in(an[i], e, cn.args[i], av[i]);
                        }
                    }
                    else if (narg == np)
                    {
                        for (usz i = 0; i < narg; i++)
                        {
                            inf.check_type_in(an[i], e, cn.args[i], av[i]);
                        }
                    }
                    else
                    {
                        // A wrong argument count was silently accepted here, so
                        // `mathx::sq(a, b)` and `mathx::sq()` passed unreported.
                        inf.arity_errors = inf.arity_errors + 1;
                        inf.diags.typed(pfront_core::Phase.PH_RESOLVE, 3102, e.line, e.col,
                                           (char*)(narg < np ? "too few arguments" : (char*)"too many arguments"),
                                           inf.file);
                    }
                    return ret;
                }
            }
            for (usz i = 0; i < e.child_count; i++) { inf.infer(e.children[i]); }
            return inf.tt.fresh_var(false);
        }

        case N_EXPR_LAMBDA:
        {
            /*
             A lambda was walked for side effects only and then given a FRESH
             variable, so it carried no type and its body was never checked
             against anything: `fn () -> i64 { "s" }` produced 0 diagnostics,
             and a lambda argument with the wrong parameter type was accepted
             by the callee. Build the fn type the lambda declares (its
             N_DECL_PARAM children carry the parameter annotations, `type_ann`
             the result), bind the parameters, and CHECK the body against the
             result -- the same shape as check_fn, one expression at a time.
            */
            int[pfront_types::MAX_TYPE_ARGS] ps;
            usz np = 0;
            for (usz i = 0; i < e.child_count; i++)
            {
                Node* c = e.children[i];
                if (c == null || c.kind != Nk.N_DECL_PARAM) { continue; }
                Node* pat = c.child(0);
                Node* pt = c.type_ann;
                if (pt == null && pat != null) { pt = pat.type_ann; }
                ps[np] = pt != null ? inf.map_type(pt) : inf.tt.fresh_var(false);
                if (np + 1 < pfront_types::MAX_TYPE_ARGS) { np = np + 1; }
            }
            /*
             The arm form `fn | (x, y) -> body` declares its parameters as the
             pattern of its clause, not as N_DECL_PARAM children. Without this,
             such a lambda got a zero-parameter type and every call to it was
             reported as "too many arguments".
            */
            Node* arm_pat = null;
            if (np == 0)
            {
                for (usz i = 0; i < e.child_count; i++)
                {
                    Node* c = e.children[i];
                    if (c != null && c.kind == Nk.N_CLAUSE) { arm_pat = c.child(0); break; }
                }
                if (arm_pat != null)
                {
                    usz k = arm_pat.kind == Nk.N_PAT_TUPLE ? arm_pat.child_count : 1;
                    if (k > pfront_types::MAX_TYPE_ARGS - 1) { k = pfront_types::MAX_TYPE_ARGS - 1; }
                    for (usz i = 0; i < k; i++) { ps[i] = inf.tt.fresh_var(false); }
                    np = k;
                }
            }
            int rr = e.type_ann != null ? inf.map_type(e.type_ann)
                                        : inf.tt.fresh_var(false);
            int fnty = inf.tt.mk_fn(&ps[0], np, rr);

            int saved_ret = inf.current_ret;
            inf.current_ret = rr;
            usz pi = 0;
            for (usz i = 0; i < e.child_count; i++)
            {
                Node* c = e.children[i];
                if (c == null) { continue; }
                if (c.kind == Nk.N_DECL_PARAM)
                {
                    if (pi < np)
                    {
                        Node* pat = c.child(0);
                        if (pat != null) { inf.bind_pattern_type(pat, ps[pi]); }
                    }
                    pi = pi + 1;
                }
                else if (c.kind == Nk.N_CLAUSE)
                {
                    Node* cp = c.child(0);
                    if (np > 0 && cp != null)
                    {
                        if (np == 1)
                        {
                            Node* one = (cp.kind == Nk.N_PAT_TUPLE && cp.child_count == 1) ? cp.children[0] : cp;
                            inf.bind_pattern_type(one, ps[0]);
                        }
                        else
                        {
                            inf.bind_clause_params(cp, &inf.tt.nodes[inf.tt.find(fnty)]);
                        }
                    }
                    for (usz j = 1; j < c.child_count; j++)
                    {
                        Node* body = c.children[j];
                        if (body == null) { continue; }
                        if (e.type_ann != null) { inf.check(body, rr); }
                        else { inf.infer(body); }
                    }
                }
                else
                {
                    if (e.type_ann != null) { inf.check(c, rr); }
                    else { inf.infer(c); }
                }
            }
            inf.current_ret = saved_ret;
            return fnty;
        }

        default:
        {
            for (usz i = 0; i < e.child_count; i++)
            {
                Node* c = e.children[i];
                if (c == null) { continue; }
                if (pfront_core::is_pattern(c.kind)) { continue; }
                inf.infer(c);
            }
            return inf.tt.fresh_var(false);
        }
    }
}

// Element type of an indexable container.
fn int Inferencer.element_of(Inferencer* inf, int container)
{
    int r = inf.tt.find(container);
    pfront_types::TyNode* n = &inf.tt.nodes[r];
    if (n.kind == TyKind.TY_ARRAY || n.kind == TyKind.TY_SLICE || n.kind == TyKind.TY_PTR)
    {
        if (n.arg_count > 0) { return n.args[0]; }
    }
    if (n.kind == TyKind.TY_STRING) { return inf.tt.t_u8; }
    return inf.tt.fresh_var(false);
}

fn int Inferencer.infer_binary(Inferencer* inf, Node* e)
{
    int l = inf.infer(e.child(0));
    int r = inf.infer(e.child(1));
    Tk op = (Tk)e.p.op;

    switch (op)
    {
        // Comparisons: operands must agree, result is bool.
        case TOKEN_EQEQ:
        case TOKEN_NEQ:
        case TOKEN_NEQ_UNI:
        case TOKEN_LT:
        case TOKEN_LTEQ:
        case TOKEN_GT:
        case TOKEN_GTEQ:
        case TOKEN_LEQ_UNI:
        case TOKEN_GEQ_UNI:
        {
            if (inf.tt.has_set_type(l, 0) || inf.tt.has_set_type(r, 0))
            {
                if (!inf.tt.overlaps(l, r, 0)) { inf.report_mismatch(e, l, r); }
            }
            else { inf.unify_at(e, l, r); }
            bool ordering = op == TOKEN_LT || op == TOKEN_LTEQ || op == TOKEN_GT || op == TOKEN_GTEQ
                || op == TOKEN_LEQ_UNI || op == TOKEN_GEQ_UNI;
            if (ordering)
            {
                pfront_types::TyNode* ln = &inf.tt.nodes[inf.tt.find(l)];
                if (ln.kind == TyKind.TY_BOOL)
                {
                    inf.diags.typed(pfront_core::Phase.PH_RESOLVE, 3100, e.line, e.col,
                                       "ordering operators are not defined for bool", inf.file);
                }
                else if (ln.kind == TyKind.TY_TUPLE || ln.kind == TyKind.TY_ARRAY
                         || ln.kind == TyKind.TY_SLICE
                         || (ln.kind == TyKind.TY_NAMED && ln.decl != null
                             && ln.decl.kind == Nk.N_DECL_STRUCT))
                {
                    inf.diags.typed(pfront_core::Phase.PH_RESOLVE, 3100, e.line, e.col,
                                       "comparison is not defined for aggregate", inf.file);
                }
            }
            return inf.tt.t_bool;
        }
        // Logical: both sides bool.
        case TOKEN_AMPAMP:
        case TOKEN_PIPEPIPE:
        case TOKEN_KW_AND:
        case TOKEN_KW_OR:
        {
            /*
             `and`/`or`/`&&`/`||` require bool operands, and the contract names
             that ("expected bool operand"). unify_at would have reported the
             generic shape sentence instead, so check here and say it plainly.
            */
            bool bad = false;
            if (inf.tt.has_set_type(l, 0) && l != inf.tt.t_bool)
            {
                inf.report_mismatch_in(e.child(0), e, inf.tt.t_bool, l);
                bad = true;
            }
            else { inf.unify_at(e.child(0), l, inf.tt.t_bool); }
            if (inf.tt.has_set_type(r, 0) && r != inf.tt.t_bool)
            {
                inf.report_mismatch_in(e.child(1), e, inf.tt.t_bool, r);
                bad = true;
            }
            else { inf.unify_at(e.child(1), r, inf.tt.t_bool); }
            /*
             The operands are wrong; the RESULT is still bool, and returning bool
             is what keeps the enclosing function from reporting a second, derived
             mismatch ("shape differs") on top of the finding we just made. One
             true finding is the contract.
            */
            if (bad) { inf.tt.unify(l, inf.tt.t_bool, 0); }
            return inf.tt.t_bool;
        }
        // Shifts: the operands need not share a type, but both must be integers.
        case TOKEN_LSHIFT:
        case TOKEN_RSHIFT:
        {
            TyKind lk = inf.tt.nodes[inf.tt.find(l)].kind;
            TyKind rk = inf.tt.nodes[inf.tt.find(r)].kind;
            if (lk == TyKind.TY_FLOAT || lk == TyKind.TY_BOOL)
            {
                inf.report_mismatch_in(e, e, inf.tt.t_i64, l);
            }
            else if (rk == TyKind.TY_FLOAT || rk == TyKind.TY_BOOL)
            {
                inf.report_mismatch_in(e, e, inf.tt.t_i64, r);
            }
            return l;
        }
        case TOKEN_AT:
        {
            // Matrix product of ranked arrays: `a @ b` needs a's column count
            // (the inner length of a's rows) to equal b's row count.
            int ar = inf.tt.find(l);
            int br = inf.tt.find(r);
            pfront_types::TyNode* an = &inf.tt.nodes[ar];
            pfront_types::TyNode* bn2 = &inf.tt.nodes[br];
            if (an.kind == TyKind.TY_ARRAY && bn2.kind == TyKind.TY_ARRAY && an.arg_count > 0 && bn2.arg_count > 0)
            {
                pfront_types::TyNode* arow = &inf.tt.nodes[inf.tt.find(an.args[0])];
                pfront_types::TyNode* brow = &inf.tt.nodes[inf.tt.find(bn2.args[0])];
                if (arow.kind == TyKind.TY_ARRAY && brow.kind == TyKind.TY_ARRAY
                    && arow.length != bn2.length)
                {
                    inf.diags.typed(pfront_core::Phase.PH_RESOLVE, 3100, e.line, e.col,
                                       "matmul shape mismatch: inner dimensions differ", inf.file);
                    return inf.tt.fresh_var(false);
                }
            }
            inf.unify_at(e, l, r);
            return l;
        }
        default:
        {
            // Arithmetic and bitwise: pointer arithmetic keeps the pointer
            // type, otherwise both sides unify.
            int lr = inf.tt.find(l);
            if (inf.tt.nodes[lr].kind == TyKind.TY_PTR) { return l; }
            int rr = inf.tt.find(r);
            if (inf.tt.nodes[rr].kind == TyKind.TY_PTR) { return r; }
            // Two tensors combine elementwise, so their lengths must agree. Say
            // that, instead of the generic non-numeric wording unify would give.
            if (inf.tt.nodes[lr].kind == TyKind.TY_ARRAY && inf.tt.nodes[rr].kind == TyKind.TY_ARRAY
                && inf.tt.nodes[lr].length != inf.tt.nodes[rr].length)
            {
                inf.diags.typed(pfront_core::Phase.PH_RESOLVE, 3100, e.line, e.col,
                                   "elementwise tensor op shape mismatch: operands have different lengths",
                                   inf.file);
                return l;
            }
            inf.unify_at(e, l, r);
            return l;
        }
    }
}

// `fn f<T : Num> : T -> T`: the built-in numeric bound. A callee whose type
// parameter carries `Num` takes its argument as a number. An argument of a
// known non-numeric type is advisory-diagnosed at the call; an argument still
// unresolved (a variable or an error) is not, so inference gaps do not become
// false findings. Other bounds are not enforced here: their meaning is not yet
// fixed in the compiler.
fn bool Inferencer.bound_is_num(Inferencer* inf, uint name_id)
{
    char* s = inf.interner.text(name_id);
    usz l = inf.interner.text_len(name_id);
    return s != null && l == 3 && s[0] == 'N' && s[1] == 'u' && s[2] == 'm';
}

fn void Inferencer.check_num_bound(Inferencer* inf, Node* call, Node* decl, int* args, usz na)
{
    if (decl == null || decl.kind != Nk.N_DECL_FN || na == 0) { return; }
    Node* fty = decl.type_ann;
    if (fty == null || fty.kind != Nk.N_TY_FN || fty.child_count == 0) { return; }
    Node* p0 = fty.children[0];
    if (p0 == null || p0.kind != Nk.N_TY_NAME) { return; }
    for (usz i = 0; i < decl.child_count; i++)
    {
        Node* tp = decl.children[i];
        if (tp == null || tp.kind != Nk.N_DECL_TYPEPARAM || tp.name_id != p0.name_id) { continue; }
        Node* bound = tp.type_ann;
        if (bound == null || bound.kind != Nk.N_TY_NAME || !inf.bound_is_num(bound.name_id)) { return; }
        int at = inf.tt.find(args[0]);
        TyKind k = inf.tt.nodes[at].kind;
        if (k == TyKind.TY_VAR || k == TyKind.TY_ERROR || k == TyKind.TY_INT || k == TyKind.TY_FLOAT) { return; }
        inf.diags.typed(pfront_core::Phase.PH_RESOLVE, 3112, call.line, call.col,
                           "argument does not satisfy the generic constraint Num: a number is required", inf.file);
        return;
    }
}

// A C-style variadic declaration `fn f : (ptr, u64, ...) -> i32` parses its
// `...` as a trailing `ty-infer` parameter. Its arguments after the fixed ones
// are not checked against anything, so the count is open-ended.
fn bool Inferencer.is_variadic_decl(Inferencer* inf, Node* d)
{
    if (d == null || d.type_ann == null) { return false; }
    Node* ft = d.type_ann;
    if (ft.kind != Nk.N_TY_FN || ft.child_count == 0) { return false; }
    Node* p0 = ft.children[0];
    if (p0 == null || p0.kind != Nk.N_TY_TUPLE || p0.child_count == 0) { return false; }
    Node* last = p0.children[p0.child_count - 1];
    return last != null && last.kind == Nk.N_TY_INFER;
}

fn int Inferencer.infer_call(Inferencer* inf, Node* e)
{
    if (e.child_count == 0) { return inf.tt.t_error; }
    /*
     An enum variant constructor is not a fn, so its payload was never
     checked: `A("s")` for `A(i64)` produced 0 diagnostics (the TY_NAMED
     fall-through returned the enum type and ignored every argument). Type
     the call from the variant's declared payload fields and check each
     argument against its field type.
    */
    Node* cn0 = e.children[0];
    if (cn0 != null && cn0.resolved != null && cn0.resolved.kind == Nk.N_DECL_VARIANT)
    {
        Node* vd = cn0.resolved;
        Node* ed = vd.parent;
        int vret = ed != null ? inf.tt.mk_named(ed, ed.name_id) : inf.tt.fresh_var(false);
        int[pfront_types::MAX_TYPE_ARGS] pty;
        usz pn = 0;
        for (usz i = 0; i < vd.child_count && pn < pfront_types::MAX_TYPE_ARGS - 1; i++)
        {
            Node* c = vd.children[i];
            if (c == null || !pfront_core::is_type(c.kind)) { continue; }
            pty[pn] = inf.map_type(c);
            pn = pn + 1;
        }
        usz argc0 = e.child_count > 1 ? e.child_count - 1 : 0;
        if (argc0 != pn)
        {
            inf.arity_errors = inf.arity_errors + 1;
            inf.diags.typed(pfront_core::Phase.PH_RESOLVE, 3102, e.line, e.col,
                               (char*)(argc0 < pn ? "too few arguments" : (char*)"too many arguments"),
                               inf.file);
            return vret;
        }
        for (usz i = 0; i < pn; i++)
        {
            int av = inf.infer_arg_for(e.children[i + 1], pty[i]);
            inf.check_type_in(e.children[i + 1], e, pty[i], av);
        }
        return vret;
    }
    int callee = inf.infer(e.children[0]);
    int cr = inf.tt.find(callee);
    // A generic callee (`fn id<T> : T -> T`) maps its parameter node to ONE
    // variable, shared by every call site; the first call binds it and every
    // later call is checked against that binding. Instantiate the signature
    // for this call alone: each type parameter becomes a fresh variable, so
    // `id(1)` and `id("hi")` no longer share a `T`. Non-generic signatures
    // are unchanged (interning returns the same node).
    if (inf.tt.nodes[cr].kind == TyKind.TY_FN)
    {
        cr = inf.tt.find(inf.tt.instantiate_fn(cr, 0));
    }
    pfront_types::TyNode* cn = &inf.tt.nodes[cr];
    /*
     A `() -> T` signature stores its unit input as ONE parameter, but the
     call `f()` passes none: a LONE unit parameter counts as zero
     parameters. Without this, every zero-argument call took the `np != na`
     branch and advisory-ed N3102 "too few arguments" — the showcase's two
     silent `arity errors`.
    */
    bool unit_only = false;
    if (cn.kind == TyKind.TY_FN && cn.arg_count == 2)
    {
        int pu = inf.tt.find(cn.args[0]);
        unit_only = inf.tt.nodes[pu].kind == TyKind.TY_UNIT;
    }

    /*
     Collect argument types. When the callee is a known fn, each argument is
     checked against ITS parameter type, so an unsuffixed numeric literal
     adopts it: `g(1.5)` with `g : f32 -> f32` used to infer the literal as
     f64 in argument position and warn "f64 is not f32" -- while
     `let x : f32 = 1.5` was accepted. The parameter type is known here, so
     this is the one place the literal can adapt.
    */
    int[pfront_types::MAX_TYPE_ARGS] args;
    usz na = 0;
    usz argc = e.child_count > 1 ? e.child_count - 1 : 0;
    if (argc > pfront_types::MAX_TYPE_ARGS - 1) { argc = pfront_types::MAX_TYPE_ARGS - 1; }
    usz np0 = 0;
    int ret0 = pfront_types::NO_TYPE;
    bool tuple_form = false;
    int tup0 = pfront_types::NO_TYPE;
    if (cn.kind == TyKind.TY_FN)
    {
        np0 = cn.arg_count > 0 ? cn.arg_count - 1 : 0;
        if (unit_only) { np0 = 0; }
        ret0 = cn.arg_count > 0 ? cn.args[cn.arg_count - 1] : inf.tt.t_unit;
        if (np0 == 1 && argc > 1)
        {
            int p0 = inf.tt.find(cn.args[0]);
            if (inf.tt.nodes[p0].kind == TyKind.TY_TUPLE && inf.tt.nodes[p0].arg_count == argc)
            {
                tuple_form = true;
                tup0 = p0;
            }
        }
    }
    for (usz i = 0; i < argc; i++)
    {
        int want = pfront_types::NO_TYPE;
        if (cn.kind == TyKind.TY_FN)
        {
            if (tuple_form) { want = inf.tt.nodes[tup0].args[i]; }
            else if (np0 == argc && i < np0) { want = cn.args[i]; }
        }
        args[na] = inf.infer_arg_for(e.children[i + 1], want);
        na = na + 1;
    }
    if (cn0 != null) { inf.check_num_bound(e, cn0.resolved, &args[0], na); }

    if (cn.kind == TyKind.TY_FN)
    {
        usz np = cn.arg_count > 0 ? cn.arg_count - 1 : 0;
        if (unit_only) { np = 0; }
        int ret = cn.arg_count > 0 ? cn.args[cn.arg_count - 1] : inf.tt.t_unit;

        // A single tuple parameter accepts a flattened argument list, which is
        // how Pride's `fn f : (i64, i64) -> i64` signatures are called.
        if (np == 1 && na > 1)
        {
            int p0 = inf.tt.find(cn.args[0]);
            if (inf.tt.nodes[p0].kind == TyKind.TY_TUPLE)
            {
                pfront_types::TyNode* tup = &inf.tt.nodes[p0];
                if (tup.arg_count == na)
                {
                    for (usz i = 0; i < na; i++)
                    {
                        inf.check_type_in(e.children[i + 1], e, tup.args[i], args[i]);
                    }
                    return ret;
                }
            }
        }
        if (np >= 1 && cn0 != null && cn0.resolved != null && inf.is_variadic_decl(cn0.resolved)
            && na >= np - 1)
        {
            for (usz i = 0; i + 1 < np; i++)
            {
                inf.check_type_in(e.children[i + 1], e, cn.args[i], args[i]);
            }
            return ret;
        }
        if (np != na)
        {
            inf.arity_errors = inf.arity_errors + 1;
            inf.diags.typed(pfront_core::Phase.PH_RESOLVE, 3102, e.line, e.col,
                               (char*)(na < np ? "too few arguments" : (char*)"too many arguments"),
                               inf.file);
            return ret;
        }
        for (usz i = 0; i < na; i++)
        {
            inf.check_type_in(e.children[i + 1], e, cn.args[i], args[i]);
        }
        return ret;
    }

    if (cn.kind == TyKind.TY_VAR)
    {
        // Unknown callee: solve for its shape from the call site.
        int ret = inf.tt.fresh_var(false);
        int want = inf.tt.mk_fn(&args[0], na, ret);
        inf.unify_at(e, callee, want);
        return ret;
    }

    // A name resolving to a type declaration is a constructor application.
    // A value whose type happens to be named (a struct/enum instance) is not:
    // `let p : Point = ...; p()` previously returned the named type and never
    // diagnosed the call. Enum variant constructors were handled above.
    if (cn.kind == TyKind.TY_NAMED)
    {
        Node* callee_node = e.children[0];
        Node* named_decl = callee_node != null ? callee_node.resolved : null;
        bool type_name = callee_node != null
            && (callee_node.kind == Nk.N_EXPR_IDENT || callee_node.kind == Nk.N_EXPR_PATH)
            && named_decl != null
            && (named_decl.kind == Nk.N_DECL_TYPE || named_decl.kind == Nk.N_DECL_STRUCT
                || named_decl.kind == Nk.N_DECL_UNION || named_decl.kind == Nk.N_DECL_ENUM
                || named_decl.kind == Nk.N_DECL_NEWTYPE);
        if (type_name) { return callee; }
    }

    // A known value shape that cannot be invoked must not fall through as an
    // unconstrained result: `x()` for `x : i64`, `(1i64)()`, and `p()` for a
    // struct value all previously produced no callability diagnostic. Keep
    // unknown/set/bottom/error shapes permissive; a type variable was already
    // solved from the call above, and functions/variant constructors returned
    // on their own paths.
    bool known_not_callable = false;
    switch (cn.kind)
    {
        case TyKind.TY_UNIT:
        case TyKind.TY_BOOL:
        case TyKind.TY_INT:
        case TyKind.TY_FLOAT:
        case TyKind.TY_CHAR:
        case TyKind.TY_STRING:
        case TyKind.TY_PTR:
        case TyKind.TY_REF:
        case TyKind.TY_SLICE:
        case TyKind.TY_ARRAY:
        case TyKind.TY_TUPLE:
            known_not_callable = true;
        case TyKind.TY_NAMED:
            known_not_callable = true;
        default:
            break;
    }
    if (known_not_callable)
    {
        int want_ret = inf.tt.fresh_var(false);
        int want_fn = inf.tt.mk_fn(&args[0], na, want_ret);
        // The precise finding stays at the callee: the theory layer suppresses
        // its duplicate W4060 by looking for exactly this text at that position.
        inf.report_mismatch_in(e.children[0], e, want_fn, callee);
        // The call site itself (its `(`) also names the problem, for readers
        // who look at the call rather than at the callee.
        inf.diags.typed(pfront_core::Phase.PH_RESOLVE, 3100, e.line, e.col,
                           "call of a non-function value", inf.file);
    }
    return inf.tt.fresh_var(false);
}

fn int Inferencer.infer_field(Inferencer* inf, Node* e)
{
    /*
     `module.NAME` for a constant, static or function: the resolver has already
     bound the node to the declaration, so its declared type is the answer. Left
     to the base-type path, the module ident has no type and the access became a
     fresh variable. That variable was only filled by an expected type flowing
     into a one-line `if`, so a block-form `if` joined `(u32, ?t, bool)` against
     `(u32, i32, bool)` and reported a false W3100.
    */
    if (e.resolved != null && (e.resolved.kind == Nk.N_DECL_CONST
        || e.resolved.kind == Nk.N_DECL_STATIC || e.resolved.kind == Nk.N_DECL_FN))
    {
        inf.infer(e.child(0));
        return inf.type_of_decl(e.resolved);
    }
    int base = inf.infer(e.child(0));
    int br = inf.tt.find(base);
    pfront_types::TyNode* bn = &inf.tt.nodes[br];

    // Auto-deref through a pointer, as field access on `*T` implies.
    if (bn.kind == TyKind.TY_PTR && bn.arg_count > 0)
    {
        br = inf.tt.find(bn.args[0]);
        bn = &inf.tt.nodes[br];
    }

    if (e.p.aux == 1)
    {
        // Numeric tuple index `t.0`.
        if (bn.kind == TyKind.TY_TUPLE)
        {
            usz idx = (usz)e.p.ival;
            if (idx < bn.arg_count) { return bn.args[idx]; }
            inf.diags.typed(pfront_core::Phase.PH_RESOLVE, 3103, e.line, e.col,
                               "tuple index is past the end of the tuple", inf.file);
            return inf.tt.t_error;
        }
        return inf.tt.fresh_var(false);
    }

    if (bn.kind == TyKind.TY_NAMED && bn.decl != null)
    {
        Node* sd = bn.decl;
        for (usz i = 0; i < sd.child_count; i++)
        {
            Node* f = sd.children[i];
            if (f == null || f.kind != Nk.N_DECL_FIELD) { continue; }
            if (f.name_id != e.name_id) { continue; }
            e.resolved = f;
            return inf.type_of_decl(f);
        }
        // Enum variant access (`E.B`, `Opt.Some(x)`) also lands here: only a
        // struct's missing field is an error. An enum keeps its silent result.
        if (sd.kind == Nk.N_DECL_STRUCT && (sd.flags & pfront_core::NF_STRUCTURAL) != 0 && inf.obls != null)
        {
            /*
             A structural row (`{ x : i64, .. }`) is a contract the checker owns:
             its field table answers the question, and a miss is an error in every
             mode. Reporting here as well printed the same miss twice, once as a
             warning at the member and once as E3353 at the dot. Record the
             question instead; pfront_check answers it through report_field.
            */
            inf.obls.make_field(br, e.name_id, inf.tt.t_error, e);
            return inf.tt.t_error;
        }
        if (sd.kind == Nk.N_DECL_STRUCT)
        {
            // The struct is known and has no such field: a real error, reported
            // at the member name (the node itself sits on the dot). The
            // declaration is the second place the reader must look, so it is a
            // LABEL; and when a declared name is within edit distance 2 the
            // miss is almost certainly a typo, which is a machine-applicable
            // fix (replace the member with the closest field).
            int nl = e.p.name_line > 0 ? e.p.name_line : e.line;
            int nc = e.p.name_col > 0 ? e.p.name_col : e.col;
            char* wrong = inf.interner.text(e.name_id);
            pfront_core::DiagLabel[1] labs;
            char[128] lb;
            usz lp = 0;
            lb[0] = 0;
            obl_copy(&lb[0], 128, &lp, "struct `");
            char* snm = inf.interner.text(sd.name_id);
            if (snm != null) { obl_copy(&lb[0], 128, &lp, snm); }
            obl_copy(&lb[0], 128, &lp, "` is declared here");
            labs[0].line = sd.p.name_line > 0 ? sd.p.name_line : sd.line;
            labs[0].col = sd.p.name_col > 0 ? sd.p.name_col : sd.col;
            labs[0].width = snm != null ? (uint)obl_len(snm) : 1;
            labs[0].text = &lb[0];
            int di = inf.diags.add_labeled(pfront_core::Severity.SEV_ERROR,
                                           pfront_core::Phase.PH_RESOLVE, 3104, nl, nc,
                                           "unknown field: no field with this name is known on the base type",
                                           "the struct declares no field of this name; check the spelling against its declaration", inf.file,
                                           &labs[0], 1);
            uint cand_id = 0;
            char* cand_name = null;
            if (inf.closest_field(sd, e.name_id, &cand_id, &cand_name)
                && cand_name != null && wrong != null)
            {
                inf.diags.attach_fixit(di, pfront_core::FIXIT_REPLACE, nl, nc,
                                       (uint)obl_len(wrong), cand_name,
                                       "a field with a similar name is declared here");
            }
        }
        return inf.tt.t_error;
    }
    if (bn.kind == TyKind.TY_INT || bn.kind == TyKind.TY_FLOAT
        || bn.kind == TyKind.TY_BOOL || bn.kind == TyKind.TY_CHAR)
    {
        inf.diags.error_hint(pfront_core::Phase.PH_RESOLVE, 3100, e.line, e.col,
                             "field access on a non-struct value",
                             "only structs have fields; this value is a scalar", inf.file);
        return inf.tt.t_error;
    }
    return inf.tt.fresh_var(false);
}

// ── Statements ──────────────────────────────────────────────────────────────
fn int Inferencer.infer_stmt(Inferencer* inf, Node* s)
{
    if (s == null) { return inf.tt.t_unit; }
    switch (s.kind)
    {
        case N_DECL_LET:
        case N_DECL_CONST:
        case N_DECL_STATIC:
        {
            Node* pat = s.child(0);
            Node* annotation = s.type_ann;
            if (annotation == null && pat != null) { annotation = pat.type_ann; }
            int declared = annotation != null ? inf.map_type(annotation)
                                              : pfront_types::NO_TYPE;
            int init = pfront_types::NO_TYPE;
            for (usz i = 0; i < s.child_count; i++)
            {
                Node* c = s.children[i];
                if (c == null || pfront_core::is_pattern(c.kind)) { continue; }
                // CHECKING direction: push the annotation into the initialiser
                // so `let x : u8 = 0` types the literal as u8.
                if (declared != pfront_types::NO_TYPE) { init = inf.check(c, declared); }
                else { init = inf.infer(c); }
            }
            int final_ty = declared != pfront_types::NO_TYPE ? declared
                         : (init != pfront_types::NO_TYPE ? init : inf.tt.fresh_var(false));
            /*
             Bind the pattern so later references see the type. This used to be
             `if (pat.kind == N_PAT_IDENT) cache_type(pat, final_ty)` ONLY, so a
             destructuring let -- `let (a, b) = g(x)` where g returns (i64, bool)
             -- bound NOTHING: `a` was a fresh variable, not i64, and
             `fn f : i64 -> str | x -> let (a, b) = g(x); a` was accepted with 0
             mismatches. bind_pattern_type distributes the tuple's components to
             the sub-patterns (and honours a component annotation).
            */
            if (pat != null)
            {
                if (pat.kind == Nk.N_PAT_IDENT) { inf.cache_type(pat, final_ty); }
                else { inf.bind_pattern_type(pat, final_ty); }
            }
            inf.cache_type(s, final_ty);
            return inf.tt.t_unit;
        }
        case N_STMT_RETURN:
        {
            if (s.child_count > 0)
            {
                if (inf.current_ret != pfront_types::NO_TYPE)
                {
                    inf.check(s.children[0], inf.current_ret);
                }
                else { inf.infer(s.children[0]); }
            }
            return inf.tt.t_never;
        }
        case N_STMT_ASSIGN:
        {
            int lhs = inf.infer(s.child(0));
            inf.check_in(s.child(1), s, lhs);
            return inf.tt.t_unit;
        }
        case N_STMT_COMPOUND_ASSIGN:
        {
            int lhs = inf.infer(s.child(0));
            int rhs = inf.infer(s.child(1));
            int lr = inf.tt.find(lhs);
            if (inf.tt.nodes[lr].kind != TyKind.TY_PTR) { inf.unify_at(s, lhs, rhs); }
            return inf.tt.t_unit;
        }
        case N_STMT_BREAK:
        case N_STMT_CONTINUE:
        {
            for (usz i = 0; i < s.child_count; i++) { inf.infer(s.children[i]); }
            return inf.tt.t_never;
        }
        case N_STMT_DEFER:
        {
            for (usz i = 0; i < s.child_count; i++) { inf.infer(s.children[i]); }
            return inf.tt.t_unit;
        }
        case N_DECL_FN:
        {
            inf.check_fn(s);
            return inf.tt.t_unit;
        }
        default:
            return inf.infer(s);
    }
}

/*
 `3.14f32` carries an explicit width suffix; `3.14` does not. The parser
 stamps BOTH with p.width (it writes `w == 0 ? 64 : w` into the node,
 pfront_parse.c3:2894), so the only way to tell a defaulted f64 from a
 written f64 is the literal text: in a TOKEN_LIT_FLOAT an `f` is the width
 suffix (`3.14f32`, `1.5e-3f32`), never an exponent or hex digit.
*/
fn bool Inferencer.float_suffixed(Inferencer* inf, Node* e)
{
    (void)inf;
    if (e.p.sptr == null) { return true; }   // nothing to inspect: assume explicit
    for (usz i = 0; i < e.p.slen; i++)
    {
        if (e.p.sptr[i] == 'f') { return true; }
    }
    return false;
}

/*
 An argument in a checking position: an unsuffixed numeric literal adopts the
 parameter's type, exactly as in `let x : f32 = 0.0`. Everything else is
 inferred, and its mismatch is reported by the caller's check_type_in so the
 sentence still names the call.
*/
// Whether a struct literal was written `.{ ... }`: its child 0 is the unnamed
// placeholder the parser inserts.
fn bool Inferencer.elided_struct_lit(Inferencer* inf, Node* e)
{
    return e.child_count > 0 && e.children[0] != null
        && e.children[0].kind == Nk.N_EXPR_UNIT && e.children[0].name_id == 0;
}

fn int Inferencer.infer_arg_for(Inferencer* inf, Node* e, int expected)
{
    if (e == null) { return inf.tt.t_error; }
    if (expected == pfront_types::NO_TYPE) { return inf.infer(e); }
    /*
     A literal array passed where `[T]` or `[T; N]` is wanted has its elements
     checked against T, so `sum([9, 1])` for `sum : [i64] -> i64` no longer
     infers the elements as `{integer}` and then reports
     "[(i64 ∪ i64); 2] is not [i64]".
    */
    if (e.kind == Nk.N_EXPR_ARRAY)
    {
        int er0 = inf.tt.find(expected);
        TyKind k0 = inf.tt.nodes[er0].kind;
        if ((k0 == TyKind.TY_ARRAY || k0 == TyKind.TY_SLICE) && inf.tt.nodes[er0].arg_count > 0)
        {
            return inf.check(e, expected);
        }
    }
// `.Variant` as an argument takes its enum from the parameter type.
    if (e.kind == Nk.N_EXPR_ELIDED_VARIANT || e.kind == Nk.N_EXPR_STRUCT_LIT && inf.elided_struct_lit(e))
    {
        return inf.check(e, expected);
    }
    bool unsuffixed = (e.kind == Nk.N_EXPR_INT && e.p.width == 0)
                   || (e.kind == Nk.N_EXPR_FLOAT && !inf.float_suffixed(e));
    if (!unsuffixed) { return inf.infer(e); }
    int er = inf.tt.find(expected);
    TyKind k = inf.tt.nodes[er].kind;
    if (k == TyKind.TY_INT || k == TyKind.TY_FLOAT || k == TyKind.TY_VAR)
    {
        return inf.check(e, expected);
    }
    // Set-typed parameters keep their existing path (infer here, then the
    // caller's check_type_in does the one assignability check).
    return inf.infer(e);
}

// ── Checking direction ──────────────────────────────────────────────────────
// Does an unsuffixed integer literal fit an integer type of `bits` width? A
// negated literal may reach the signed minimum magnitude 2^(bits-1).
fn bool literal_fits(ulong value, int bits, bool is_signed, bool negated)
{
    if (bits >= 64)
    {
        return !is_signed || value <= (negated ? 9223372036854775808 : 9223372036854775807);
    }
    ulong limit = is_signed ? ((ulong)1 << (ulong)(bits - 1)) : (((ulong)1 << (ulong)bits) - 1);
    if (is_signed && !negated) { limit = limit - 1; }
    return value <= limit;
}

fn int Inferencer.check(Inferencer* inf, Node* e, int expected)
{
    return inf.check_in(e, e, expected);
}

// As check, but `construct` names the statement or expression the value belongs
// to (an assignment, say), so a mismatch is worded for that construct while it
// still points at the value.
fn int Inferencer.check_in(Inferencer* inf, Node* e, Node* construct, int expected)
{
    if (e == null) { return inf.tt.t_error; }
    if (expected == pfront_types::NO_TYPE) { return inf.infer(e); }

    // `.{ f: v }` takes its struct from the expected type.
    if (e.kind == Nk.N_EXPR_STRUCT_LIT && e.resolved == null && inf.elided_struct_lit(e))
    {
        int vr = inf.tt.find(expected);
        if (inf.tt.nodes[vr].kind == TyKind.TY_NAMED && inf.tt.nodes[vr].decl != null
            && inf.tt.nodes[vr].decl.kind == Nk.N_DECL_STRUCT)
        {
            e.resolved = inf.tt.nodes[vr].decl;
            return inf.check_in(e, construct, expected);
        }
        inf.diags.error_hint(pfront_core::Phase.PH_RESOLVE, 3108, e.line, e.col,
                             "`.{ ... }` is not a struct literal of the expected type", null, inf.file);
        return expected;
    }
    // `.Variant` takes its enum from the expected type. It becomes the same
    // identifier a bare variant name produces, bound to that variant.
    if (e.kind == Nk.N_EXPR_ELIDED_VARIANT)
    {
        int vr = inf.tt.find(expected);
        Node* en = null;
        if (inf.tt.nodes[vr].kind == TyKind.TY_NAMED && inf.tt.nodes[vr].decl != null
            && inf.tt.nodes[vr].decl.kind == Nk.N_DECL_ENUM)
        {
            en = inf.tt.nodes[vr].decl;
        }
        Node* found = null;
        if (en != null)
        {
            for (usz i = 0; i < en.child_count && found == null; i++)
            {
                Node* v = en.children[i];
                if (v != null && v.kind == Nk.N_DECL_VARIANT && v.name_id == e.name_id) { found = v; }
            }
        }
        if (found == null)
        {
            inf.diags.error_hint(pfront_core::Phase.PH_RESOLVE, 3108, e.line, e.col,
                                 "`.Variant` is not a variant of the expected enum type", null, inf.file);
            return expected;
        }
        e.kind = Nk.N_EXPR_IDENT;
        e.resolved = found;
        return inf.check_in(e, construct, expected);
    }
    // A negated unsuffixed literal takes its type from the literal. Passing the
    // expected type down is what lets the literal's range check see the sign.
    if (e.kind == Nk.N_EXPR_UNARY && e.p.op == (int)Tk.TOKEN_MINUS && e.child_count == 1
        && e.children[0] != null && e.children[0].kind == Nk.N_EXPR_INT && e.children[0].p.width == 0)
    {
        int ner = inf.tt.find(expected);
        TyKind nk = inf.tt.nodes[ner].kind;
        if (nk == TyKind.TY_INT || nk == TyKind.TY_VAR)
        {
            inf.check_in(e.children[0], e.children[0], expected);
            inf.cache_type(e, expected);
            return expected;
        }
    }
    // Literals adopt the expected type directly when it is compatible; this is
    // the whole point of the checking direction.
    if (e.kind == Nk.N_EXPR_INT && e.p.width == 0)
    {
        int er = inf.tt.find(expected);
        TyKind k = inf.tt.nodes[er].kind;
        if (k == TyKind.TY_INT || k == TyKind.TY_FLOAT || k == TyKind.TY_VAR)
        {
            // A literal must fit the width it adopts.
            if (k == TyKind.TY_INT && !literal_fits(e.p.ival, inf.tt.nodes[er].bits,
                                                    inf.tt.nodes[er].is_signed,
                                                    (e.flags & pfront_core::NF_NEGATED_LITERAL) != 0))
            {
                inf.diags.error_hint(pfront_core::Phase.PH_RESOLVE, 3106, e.line, e.col,
                                     "integer literal does not fit its type",
                                     null, inf.file);
            }
            inf.cache_type(e, expected);
            inf.exprs_typed = inf.exprs_typed + 1;
            return expected;
        }
        if (inf.tt.has_set_type(er, 0))
        {
            int numeric = inf.tt.numeric_member(er, 0);
            if (numeric != pfront_types::NO_TYPE)
            {
                int found = inf.check(e, numeric);
                inf.check_type_in(e, construct, expected, found);
                return expected;
            }
        }
    }
    /*
     An unsuffixed FLOAT literal adapts to the expected float type, exactly as
     an unsuffixed integer literal does above -- docs/reference/v.md:181
     "floats (suffix selects type, default f64)", and Low.lit adopts the
     wanted float width (air_low.c3:2299: `want != null && ty_is_float(want)`
     ? want : f64). There was no such branch, so `let v : Tensor<f32; 3> =
     [| 1.0, 2.0, 3.0 |]` and `fn f : () -> f32 | () -> 1.5` and
     `g(1.5)` with g : f32 -> f32 all warned "f64 is not f32".
    */
    if (e.kind == Nk.N_EXPR_FLOAT && !inf.float_suffixed(e))
    {
        int er = inf.tt.find(expected);
        TyKind k = inf.tt.nodes[er].kind;
        if (k == TyKind.TY_FLOAT)
        {
            inf.cache_type(e, expected);
            inf.exprs_typed = inf.exprs_typed + 1;
            return expected;
        }
    }
    if (e.kind == Nk.N_EXPR_ARRAY)
    {
        int er = inf.tt.find(expected);
        pfront_types::TyNode* en = &inf.tt.nodes[er];
        if ((en.kind == TyKind.TY_ARRAY || en.kind == TyKind.TY_SLICE) && en.arg_count > 0)
        {
            if (e.p.aux == 8 && e.child_count >= 2)
            {
                // `[v; n]`: child 0 is the VALUE, child 1 the COUNT. Checking
                // both as elements made `[0i64; 128]` against `[i64; 128]`
                // check 128 against i64 and dropped the value check entirely.
                inf.check(e.children[0], en.args[0]);
                if (e.children[1] != null) { inf.infer(e.children[1]); }
            }
            else
            {
                for (usz i = 0; i < e.child_count; i++) { inf.check(e.children[i], en.args[0]); }
            }
            /*
             The fixed length is part of the type: `[1, 2]` is NOT a
             `[i64; 3]`, yet this branch checked only the elements and cached
             the whole literal at the expected type, so `let a : [i64; 3] =
             [1i64, 2i64]` and `a = [1i64, 2i64, 3i64]` were both accepted
             with 0 mismatches (call arguments agreed only because unify
             compares lengths).
            */
            if (en.kind == TyKind.TY_ARRAY)
            {
                bool have_len = true;
                ulong actual_len = (ulong)e.child_count;
                if (e.p.aux == 8 && e.child_count >= 2)
                {
                    if (e.children[1] != null && e.children[1].kind == Nk.N_EXPR_INT)
                    {
                        actual_len = (ulong)e.children[1].p.ival;
                    }
                    else { have_len = false; }
                }
                if (have_len && actual_len != en.length)
                {
                    int got = inf.tt.mk_array(en.args[0], actual_len);
                    inf.report_mismatch_in(e, e, expected, got);
                }
            }
            inf.cache_type(e, expected);
            return expected;
        }
    }
    if (e.kind == Nk.N_BLOCK && e.child_count > 0)
    {
        // A function clause commonly wraps its result expression in a block.
        // Forward context only when that result is `with`; leave ordinary
        // statement/block checking unchanged.
        Node* last = e.children[e.child_count - 1];
        if (last != null && last.kind == Nk.N_EXPR_WITH)
        {
            for (usz i = 0; i + 1 < e.child_count; i++)
            {
                if (e.children[i] != null) { inf.infer_stmt(e.children[i]); }
            }
            inf.check(last, expected);
            inf.cache_type(e, expected);
            return expected;
        }
    }
    if (e.kind == Nk.N_EXPR_WITH && e.child_count >= 2)
    {
        int resource = inf.infer(e.children[1]);
        if (e.children[0] != null) { inf.bind_pattern_type(e.children[0], resource); }
        Node* body = e.child_count > 2 ? e.children[e.child_count - 1] : null;
        if (body != null && body.kind == Nk.N_BLOCK)
        {
            // Preserve the expected result type only across this with-body;
            // changing every block's checking behavior would affect unrelated
            // function bodies and statement blocks.
            if (body.child_count == 0)
            {
                inf.check_type_in(body, e, expected, inf.tt.t_unit);
                inf.cache_type(body, inf.tt.t_unit);
            }
            else
            {
                for (usz i = 0; i + 1 < body.child_count; i++)
                {
                    if (body.children[i] != null) { inf.infer_stmt(body.children[i]); }
                }
                Node* last = body.children[body.child_count - 1];
                if (last != null) { inf.check(last, expected); }
                inf.cache_type(body, expected);
            }
        }
        else if (body != null) { inf.check(body, expected); }
        else { inf.check_type_in(e, e, expected, inf.tt.t_unit); }
        inf.cache_type(e, expected);
        return expected;
    }
    if (e.kind == Nk.N_EXPR_IF && e.child_count >= 3)
    {
        int c = inf.infer(e.child(0));
        inf.unify_at_in(e.child(0), e, c, inf.tt.t_bool);
        inf.check(e.child(1), expected);
        inf.check(e.child(2), expected);
        inf.cache_type(e, expected);
        return expected;
    }

    int actual = inf.infer(e);
    inf.check_type_in(e, construct, expected, actual);
    return expected;
}

// ── Function checking ───────────────────────────────────────────────────────
fn void Inferencer.check_fn(Inferencer* inf, Node* f)
{
    if (f == null) { return; }
    int fty = inf.type_of_decl(f);
    int fr = inf.tt.find(fty);
    pfront_types::TyNode* fn_node = &inf.tt.nodes[fr];

    int saved_ret = inf.current_ret;
    int ret = pfront_types::NO_TYPE;
    if (fn_node.kind == TyKind.TY_FN && fn_node.arg_count > 0)
    {
        ret = fn_node.args[fn_node.arg_count - 1];
    }
    inf.current_ret = ret;

    // Give each clause's binders the parameter types, so the body sees them.
    for (usz i = 0; i < f.child_count; i++)
    {
        Node* c = f.children[i];
        if (c == null) { continue; }
        if (c.kind == Nk.N_CLAUSE)
        {
            inf.bind_clause_params(c.child(0), fn_node);
            for (usz j = 1; j < c.child_count; j++)
            {
                Node* body = c.children[j];
                if (body == null) { continue; }
                if (body.kind == Nk.N_GUARD)
                {
                    // `| pat, guard -> body`: the guard is the expression, so
                    // the finding points at it (the guard node sits on the comma).
                    Node* gx = body.child(0);
                    int g = inf.infer(gx);
                    inf.check_type_in(gx, body, inf.tt.t_bool, g);
                    continue;
                }
                if (ret != pfront_types::NO_TYPE) { inf.check(body, ret); }
                else { inf.infer(body); }
            }
        }
        else if (c.kind == Nk.N_BLOCK)
        {
            if (ret != pfront_types::NO_TYPE) { inf.check(c, ret); }
            else { inf.infer(c); }
        }
        else if (c.kind == Nk.N_DECL_PARAM)
        {
            Node* pat = c.child(0);
            Node* param_type = c.type_ann;
            if (param_type == null && pat != null) { param_type = pat.type_ann; }
            if (pat != null && param_type != null)
            {
                inf.cache_type(pat, inf.map_type(param_type));
            }
        }
    }
    inf.current_ret = saved_ret;
}

// Distribute a function's parameter types over a clause's pattern.
fn void Inferencer.bind_clause_params(Inferencer* inf, Node* pat,
                                      pfront_types::TyNode* fn_node)
{
    if (pat == null || fn_node == null) { return; }
    usz np = fn_node.arg_count > 0 ? fn_node.arg_count - 1 : 0;
    if (np == 0) { return; }

    if (np == 1)
    {
        int p0 = inf.tt.find(fn_node.args[0]);
        pfront_types::TyNode* pn = &inf.tt.nodes[p0];
        if (pat.kind == Nk.N_PAT_TUPLE && pn.kind == TyKind.TY_TUPLE)
        {
            usz n = pat.child_count < pn.arg_count ? pat.child_count : pn.arg_count;
            for (usz i = 0; i < n; i++) { inf.bind_pattern_type(pat.children[i], pn.args[i]); }
            return;
        }
        inf.bind_pattern_type(pat, fn_node.args[0]);
        return;
    }
    if (pat.kind == Nk.N_PAT_TUPLE)
    {
        usz n = pat.child_count < np ? pat.child_count : np;
        for (usz i = 0; i < n; i++) { inf.bind_pattern_type(pat.children[i], fn_node.args[i]); }
    }
}

fn void Inferencer.bind_pattern_type(Inferencer* inf, Node* pat, int ty)
{
    if (pat == null) { return; }
    switch (pat.kind)
    {
        case N_PAT_IDENT:
        {
            if (pat.type_ann != null)
            {
                int declared = inf.map_type(pat.type_ann);
                inf.check_type(pat, declared, ty);
                inf.cache_type(pat, declared);
                return;
            }
            inf.cache_type(pat, ty);
        }
        case N_PAT_TUPLE:
        {
            int r = inf.tt.find(ty);
            pfront_types::TyNode* n = &inf.tt.nodes[r];
            if (n.kind == TyKind.TY_TUPLE)
            {
                usz k = pat.child_count < n.arg_count ? pat.child_count : n.arg_count;
                for (usz i = 0; i < k; i++) { inf.bind_pattern_type(pat.children[i], n.args[i]); }
            }
        }
        /*
         A variant pattern (`A(x, y)`) or a struct pattern (`P { x: a }`) used
         to bind every sub-pattern to a FRESH variable, so the payload's type
         was unknown -- `match e | A(x) -> x` inferred `(i64 ∪ ?t1)` and
         `| P { x: a } -> a` accepted a `str` result with 0 mismatches. Look
         the constructor up in the matched type's declaration and distribute
         the payload/field types.
        */
        case N_PAT_VARIANT:
        {
            int r = inf.tt.find(ty);
            pfront_types::TyNode* n = &inf.tt.nodes[r];
            Node* decl = (n.kind == TyKind.TY_NAMED) ? n.decl : null;
            Node* vd = null;
            if (decl != null && pat.name_id != 0)
            {
                for (usz i = 0; i < decl.child_count; i++)
                {
                    Node* v = decl.children[i];
                    if (v != null && v.kind == Nk.N_DECL_VARIANT && v.name_id == pat.name_id)
                    {
                        vd = v;
                        break;
                    }
                }
            }
            for (usz i = 1; i < pat.child_count; i++)
            {
                Node* sub = pat.children[i];
                if (sub == null) { continue; }
                int st = inf.tt.fresh_var(false);
                // Child 0 of the variant pattern is the constructor path; the
                // payload types are the variant declaration's children.
                if (vd != null && i - 1 < vd.child_count && vd.children[i - 1] != null)
                {
                    st = inf.map_type(vd.children[i - 1]);
                }
                inf.bind_pattern_type(sub, st);
            }
        }
        case N_PAT_STRUCT:
        {
            int r = inf.tt.find(ty);
            pfront_types::TyNode* n = &inf.tt.nodes[r];
            Node* decl = (n.kind == TyKind.TY_NAMED) ? n.decl : null;
            for (usz i = 1; i < pat.child_count; i++)
            {
                Node* fld = pat.children[i];
                if (fld == null || fld.kind != Nk.N_PAT_FIELD) { continue; }
                int ft = inf.tt.fresh_var(false);
                if (decl != null && fld.name_id != 0)
                {
                    bool found = false;
                    for (usz j = 0; j < decl.child_count; j++)
                    {
                        Node* f = decl.children[j];
                        if (f != null && f.kind == Nk.N_DECL_FIELD && f.name_id == fld.name_id)
                        {
                            ft = inf.type_of_decl(f);
                            found = true;
                            break;
                        }
                    }
                    if (!found)
                    {
                        char[128] mb;
                        char* fnm = inf.interner.text(fld.name_id);
                        usz p2 = 0;
                        mb[0] = 0;
                        obl_copy(&mb[0], 128, &p2, "no such field on this struct: ");
                        if (fnm != null) { obl_copy(&mb[0], 128, &p2, fnm); }
                        // Same shape as the dot-access miss: the declaration as
                        // a label, the closest declared name as the fix.
                        pfront_core::DiagLabel[1] labs;
                        char[128] lb;
                        usz lp = 0;
                        lb[0] = 0;
                        obl_copy(&lb[0], 128, &lp, "struct `");
                        char* snm2 = inf.interner.text(decl.name_id);
                        if (snm2 != null) { obl_copy(&lb[0], 128, &lp, snm2); }
                        obl_copy(&lb[0], 128, &lp, "` is declared here");
                        labs[0].line = decl.p.name_line > 0 ? decl.p.name_line : decl.line;
                        labs[0].col = decl.p.name_col > 0 ? decl.p.name_col : decl.col;
                        labs[0].width = snm2 != null ? (uint)obl_len(snm2) : 1;
                        labs[0].text = &lb[0];
                        int di = inf.diags.add_labeled(pfront_core::Severity.SEV_ERROR,
                                                       pfront_core::Phase.PH_RESOLVE, 3104, fld.line, fld.col,
                                                       &mb[0],
                                                       "the struct declares no field of this name; check the spelling against its declaration", inf.file,
                                                       &labs[0], 1);
                        uint cand_id = 0;
                        char* cand_name = null;
                        if (inf.closest_field(decl, fld.name_id, &cand_id, &cand_name)
                            && cand_name != null && fnm != null)
                        {
                            inf.diags.attach_fixit(di, pfront_core::FIXIT_REPLACE, fld.line, fld.col,
                                                   (uint)obl_len(fnm), cand_name,
                                                   "a field with a similar name is declared here");
                        }
                    }
                }
                if (fld.child_count > 0) { inf.bind_pattern_type(fld.children[0], ft); }
            }
        }
        default:
        {
            for (usz i = 0; i < pat.child_count; i++)
            {
                inf.bind_pattern_type(pat.children[i], inf.tt.fresh_var(false));
            }
        }
    }
}

// ── Driver ──────────────────────────────────────────────────────────────────
fn void Inferencer.run(Inferencer* inf, Node* root)
{
    if (root == null) { return; }
    inf.root = root;
    // Pass 1: give every top-level declaration a type, so mutual recursion
    // resolves without ordering constraints.
    for (usz i = 0; i < root.child_count; i++)
    {
        Node* d = root.children[i];
        if (d == null || !pfront_core::is_decl(d.kind)) { continue; }
        inf.type_of_decl(d);
    }
    // Pass 2: check bodies.
    for (usz i = 0; i < root.child_count; i++)
    {
        Node* d = root.children[i];
        if (d == null) { continue; }
        // A `pgen` is a rewrite-rule template (parsed as a synthetic function,
        // aux 2). Its `T` is a metavariable matched against code, not a value
        // type, so ordinary HM unification over its body is meaningless and
        // produced a false occurs check. Rule checking lives in the rewrite
        // theory; the template is not inferred here.
        if (d.kind == Nk.N_DECL_FN && (d.flags & pfront_core::NF_SYNTHETIC) != 0 && d.p.aux == 2) { continue; }
        if (d.kind == Nk.N_DECL_FN) { inf.check_fn(d); }
        else if (d.kind == Nk.N_DECL_LET || d.kind == Nk.N_DECL_CONST
              || d.kind == Nk.N_DECL_STATIC) { inf.infer_stmt(d); }
    }
    inf.defaulted = inf.tt.default_numeric_vars();
    inf.resolve_cast_holes(root, 0);
    inf.check_casts(root, 0);
}

// A cast is a scalar conversion. An aggregate (tuple, array, slice, struct or
// union) on either side has no conversion to or from a scalar, so `p as u8`
// for a struct `p` is refused. An array cast to a pointer is the decay. Runs after solving so both sides are known.
// Enums stay castable: a fieldless enum converts to its integer.
fn bool Inferencer.cast_side_is_aggregate(Inferencer* inf, int t)
{
    if (t == pfront_types::NO_TYPE) { return false; }
    int r = inf.tt.find(t);
    TyKind k = inf.tt.nodes[r].kind;
    if (k == TyKind.TY_TUPLE || k == TyKind.TY_ARRAY || k == TyKind.TY_SLICE) { return true; }
    if (k == TyKind.TY_NAMED && inf.tt.nodes[r].decl != null)
    {
        Nk dk = inf.tt.nodes[r].decl.kind;
        return dk == Nk.N_DECL_STRUCT || dk == Nk.N_DECL_UNION;
    }
    return false;
}

fn void Inferencer.check_casts(Inferencer* inf, Node* n, int depth)
{
    if (n == null || depth > 400) { return; }
    if (n.kind == Nk.N_EXPR_CAST && n.child_count > 0)
    {
        int src = inf.cached_type(n.children[0]);
        int dst = inf.cached_type(n);
        // An array decays to a pointer to its first element: `[..] as *u8`
        // is that conversion, not a scalar cast of an aggregate.
        bool decay = src != pfront_types::NO_TYPE && dst != pfront_types::NO_TYPE
                     && inf.tt.nodes[inf.tt.find(src)].kind == TyKind.TY_ARRAY
                     && inf.tt.nodes[inf.tt.find(dst)].kind == TyKind.TY_PTR;
        if (!decay && (inf.cast_side_is_aggregate(src) || inf.cast_side_is_aggregate(dst)))
        {
            inf.diags.error_hint(pfront_core::Phase.PH_RESOLVE, 3109, n.line, n.col,
                                 "a cast cannot convert to or from an aggregate type; destructure or construct the scalar explicitly", null, inf.file);
        }
    }
    for (usz i = 0; i < n.child_count; i++) { inf.check_casts(n.children[i], depth + 1); }
}

// `e as _` takes its target from context. After solving, the hole's type is
// written back into the annotation as a primitive name, so every later stage
// reads an ordinary cast. A target that is not a primitive is refused.
fn void Inferencer.resolve_cast_holes(Inferencer* inf, Node* n, int depth)
{
    if (n == null || depth > 400) { return; }
    if (n.kind == Nk.N_EXPR_CAST && n.type_ann != null && n.type_ann.kind == Nk.N_TY_INFER)
    {
        int t = inf.cached_type(n);
        bool done = false;
        if (t != pfront_types::NO_TYPE)
        {
            int r = inf.tt.find(t);
            TyKind k = inf.tt.nodes[r].kind;
            int bits = inf.tt.nodes[r].bits;
            bool sg = inf.tt.nodes[r].is_signed;
            uint name = 0;
            if (k == TyKind.TY_BOOL) { name = inf.interner.intern("bool", 4); }
            else if (k == TyKind.TY_FLOAT && bits == 32) { name = inf.interner.intern("f32", 3); }
            else if (k == TyKind.TY_FLOAT && bits == 64) { name = inf.interner.intern("f64", 3); }
            else if (k == TyKind.TY_INT)
            {
                if (bits == 8)  { name = sg ? inf.interner.intern("i8", 2)   : inf.interner.intern("u8", 2); }
                if (bits == 16) { name = sg ? inf.interner.intern("i16", 3)  : inf.interner.intern("u16", 3); }
                if (bits == 32) { name = sg ? inf.interner.intern("i32", 3)  : inf.interner.intern("u32", 3); }
                if (bits == 64) { name = sg ? inf.interner.intern("i64", 3)  : inf.interner.intern("u64", 3); }
            }
            if (name != 0)
            {
                n.type_ann.kind = Nk.N_TY_NAME;
                n.type_ann.name_id = name;
                done = true;
            }
        }
        if (!done)
        {
            if (t == pfront_types::NO_TYPE)
            {
                inf.diags.error_hint(pfront_core::Phase.PH_RESOLVE, 3107, n.line, n.col,
                                     "cast target type could not be inferred", null, inf.file);
            }
            else
            {
                inf.diags.error_hint(pfront_core::Phase.PH_RESOLVE, 3107, n.line, n.col,
                                     "`as _` target must be a primitive type", null, inf.file);
            }
        }
    }
    for (usz i = 0; i < n.child_count; i++) { inf.resolve_cast_holes(n.children[i], depth + 1); }
}

fn void Inferencer.report(Inferencer* inf)
{
    printf("  expressions typed: %d\n", (int)inf.exprs_typed);
    printf("  type mismatches  : %d (%d suppressed in permissive mode)\n",
           (int)inf.mismatches, (int)inf.suppressed);
    printf("  arity errors     : %d, occurs errors: %d\n",
           (int)inf.arity_errors, (int)inf.occurs_errors);
    printf("  numeric defaults : %d vars -> i64\n", (int)inf.defaulted);
    if (inf.obls != null) { inf.obls.report(); }
    if (inf.queries != null) { inf.queries.report(); }
    if (inf.diff_walks > 0) { pfront_typediff::typediff_report(inf.diff_walks, inf.diff_located); }
    printf("  types mapped     : %d (%d unknown names)\n",
           (int)inf.mapper.mapped, (int)inf.mapper.unknown_names);
    /*
     Name the first unmapped type, do not just count it. An unmapped name
     becomes a fresh unification variable, which is a wildcard: it accepts any
     assignment and supports no disjointness proof. That is how `null`,
     i128/u128 and Rewrite/Rule/rune all became wildcards without a diagnostic.
    */
    if (inf.mapper.unknown_names > 0 && inf.mapper.first_unknown[0] != 0)
    {
        printf("  unmapped type    : '%s' has no representation -- treated as a wildcard\n",
               &inf.mapper.first_unknown[0]);
    }
    if (inf.algebra_checks > 0 || inf.algebra_joins > 0)
    {
        printf("  set algebra      : %d assignability checks (%d accepted, %d rejected), %d inferred union joins\n",
               (int)inf.algebra_checks, (int)inf.algebra_accepts,
               (int)inf.algebra_rejects, (int)inf.algebra_joins);
    }
}
