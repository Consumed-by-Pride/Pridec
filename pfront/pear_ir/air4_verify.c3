// ============================================================================
// air4_verify.c3 — the AIR 4.0 semantic verifier over the read-back model.
// ----------------------------------------------------------------------------
// The reader (air4_read.c3) guarantees the GRAMMAR; this module guarantees
// the CONTRACT. Everything here is a rule the spec states in prose, enforced
// mechanically so the compiler can check its own emitted artifact — and, in
// the next slice, rewrite it — without leaning on the external C++ AIR tool:
//
//   * the module namespace is flat: a function, an extern, a global and a
//     global extern all collide on name;
//   * signatures are collected before any body is checked, so forward calls
//     resolve; a call supplies exactly the declared argument types in order
//     (a variadic extern accepts at least its fixed prefix, trailing
//     operands any well-typed value), and the result is the declared return;
//   * a global's initialiser is a literal whose written type matches the
//     declaration (or a byte-blob string for an i8 declaration);
//   * function parameters are in scope throughout the body; `as ^d` binds
//     the distinguished return consumer expecting one value of the return
//     type; `let` binds only in the continuation that follows it;
//   * NO shadowing, even in disjoint branches — a name bound twice anywhere
//     in one function is an error (this interchange format renames binders
//     during elaboration, so it can afford the rule);
//   * a join declares a local continuation whose parameters are in scope
//     only in its K body; K sees the surrounding environment, not names
//     bound in C; the destination is in scope in both bodies, so K may loop;
//     destination names are unique per function, the return destination
//     included;
//   * `⟨v | ^k⟩` requires a unary join whose parameter type is v's, or the
//     return consumer with v's type equal to the declared return; `jump`
//     binds all arguments simultaneously with exact arity and types;
//     `if` demands an i1 condition;
//   * the operator tables: the twelve integer ops on equal widths
//     (comparisons yield i1; a ptr equality is admissible for eq; floats are
//     refused in the ordering/bitwise/shift roles), the four float ops on
//     equal float widths, conversions with the width direction enforced (a
//     same-width conversion is rejected; bitcast reinterprets equal bit
//     sizes and is the only pointer/integer conversion), load/vload
//     annotating the loaded type off a ptr, store/vstore returning the
//     stored value, addr adding a byte offset to a ptr, stack naming its ptr
//     annotation off a byte count, select on i1 with both arms sharing one
//     type, fnptr naming a declared function, gptr a declared global, calli
//     targeting a ptr.
//
// Sovereignty note: this verifier REPORTS. Nothing here fails a build by
// default — `--check-air4` and `--verify-air` opt in, and the report line is
// the same honest shape as every other pass in the front end.
// ============================================================================

module air4_verify;

import air4_read;
import pfront_core;

extern fn void* malloc(usz size);
extern fn void  free(void* ptr);
extern fn void* memcpy(void* dst, void* src, usz n);
extern fn int   printf(char* fmt, ...);

const usz A4V_MAX_DIAGS = 16;
const usz A4V_MAX_JOINS = 1024;

struct A4VDiag { int line; int col; char* msg; }

// ── the per-function environment ────────────────────────────────────────────

struct A4Binding { char* name; A4Ty ty; }

// Value environment: a scope stack whose pops physically truncate (a branch's
// bindings vanish for its sibling — "branches inherit the same environment
// and cannot see each other's new bindings"), plus the flat ever-bound set
// that carries the no-shadowing rule. Destinations live in their own list.
struct A4FnEnv
{
    Arena*     a;
    A4Binding* scopes;    // the value stack
    usz*       marks;     // scope boundaries (depths at push)
    usz        nmarks;
    char**     ever;      // every name ever bound in this function
    usz        never;
    char**     dests;
    usz        ndest;
    char*      ret_dest;  // the `as ^d` name
    A4Ty       ret;
    A4VDiag**  diags;     // shared with the module walk
    usz*       ndiag;
    usz*       checks;
    usz*       errors;
    bool       oom;
}

struct A4JoinEnt { char* name; A4Param* params; usz np; }

struct A4JoinTab
{
    A4JoinEnt* ent;
    usz       n;
    bool      full;
}

struct A4GTab
{
    char** names;
    usz   n;
}

fn void A4FnEnv.fail(A4FnEnv* e, int line, int col, char* msg)
{
    *e.errors = *e.errors + 1;
    if (*e.ndiag >= A4V_MAX_DIAGS) { return; }
    A4VDiag* nd = (A4VDiag*)e.a.alloc((*e.ndiag + 1) * A4VDiag::size, 8);
    if (nd == null) { e.oom = true; return; }
    if (*e.ndiag > 0) { memcpy(nd, *e.diags, *e.ndiag * A4VDiag::size); }
    nd[*e.ndiag].line = line;
    nd[*e.ndiag].col = col;
    nd[*e.ndiag].msg = msg;
    *e.diags = nd;
    *e.ndiag = *e.ndiag + 1;
}

fn void A4FnEnv.ok(A4FnEnv* e, usz n)
{
    *e.checks = *e.checks + n;
}

fn void A4FnEnv.push_scope(A4FnEnv* e, usz scopes_n)
{
    usz* nm = (usz*)e.a.alloc((e.nmarks + 1) * usz::size, 8);
    if (nm == null) { e.oom = true; return; }
    if (e.nmarks > 0) { memcpy(nm, e.marks, e.nmarks * usz::size); }
    nm[e.nmarks] = scopes_n;
    e.marks = nm;
    e.nmarks = e.nmarks + 1;
}

fn usz A4FnEnv.pop_scope(A4FnEnv* e)
{
    if (e.nmarks == 0) { return 0; }
    e.nmarks = e.nmarks - 1;
    return e.marks[e.nmarks];   // the depth to restore (physical truncation)
}

// Bind a name in the current scope. False = redefined (the no-shadowing rule
// is per FUNCTION, via the ever-bound set, not per scope).
fn bool A4FnEnv.bind(A4FnEnv* e, char* name, A4Ty ty, usz* scopes_n)
{
    for (usz k = 0; k < e.never; k++)
    {
        if (air4_read::a4_streq(e.ever[k], name)) { return false; }
    }
    char** ne = (char**)e.a.alloc((e.never + 1) * usz::size, 8);
    if (ne == null) { e.oom = true; return false; }
    if (e.never > 0) { memcpy(ne, e.ever, e.never * usz::size); }
    ne[e.never] = name;
    e.ever = ne;
    e.never = e.never + 1;
    A4Binding* ns = (A4Binding*)e.a.alloc((*scopes_n + 1) * A4Binding::size, 8);
    if (ns == null) { e.oom = true; return false; }
    if (*scopes_n > 0) { memcpy(ns, e.scopes, *scopes_n * A4Binding::size); }
    ns[*scopes_n].name = name;
    ns[*scopes_n].ty = ty;
    e.scopes = ns;
    *scopes_n = *scopes_n + 1;
    return true;
}

fn A4Ty A4FnEnv.lookup(A4FnEnv* e, char* name, usz scopes_n)
{
    for (usz k = scopes_n; k > 0; k--)
    {
        if (air4_read::a4_streq(e.scopes[k - 1].name, name)) { return e.scopes[k - 1].ty; }
    }
    return A4Ty.A4T_NONE;
}

fn bool A4FnEnv.dest_in_scope(A4FnEnv* e, char* name)
{
    if (e.ret_dest != null && air4_read::a4_streq(e.ret_dest, name)) { return true; }
    for (usz k = 0; k < e.ndest; k++)
    {
        if (air4_read::a4_streq(e.dests[k], name)) { return true; }
    }
    return false;
}

fn bool A4FnEnv.dest_declare(A4FnEnv* e, char* name, int line)
{
    // destination names are unique per function, return consumer included
    if (e.ndest >= 256)
    {
        e.fail(line, 1, (char*)"more than 256 join destinations in one function");
        return false;
    }
    for (usz k = 0; k < e.ndest; k++)
    {
        if (air4_read::a4_streq(e.dests[k], name)) { return false; }
    }
    if (e.ret_dest != null && air4_read::a4_streq(e.ret_dest, name)) { return false; }
    e.dests[e.ndest] = name;
    e.ndest = e.ndest + 1;
    return true;
}

// The value's type: a literal carries its own; a local looks up the scope.
fn A4Ty A4FnEnv.val_ty(A4FnEnv* e, A4Val v, usz scopes_n)
{
    if (v.kind == A4ValKind.A4V_LIT) { return v.ty; }
    return e.lookup(v.name, scopes_n);
}

// ── signatures ──────────────────────────────────────────────────────────────

struct A4Sig
{
    char*  name;
    A4Ty*  params;
    usz    np;
    bool   variadic;
    A4Ty   ret;
}

fn A4Sig* a4v_find_sig(A4Sig* sigs, usz n, char* name)
{
    for (usz k = 0; k < n; k++)
    {
        if (air4_read::a4_streq(sigs[k].name, name)) { return &sigs[k]; }
    }
    return null;
}

// ── instruction typing ──────────────────────────────────────────────────────

fn char* a4v_opname(A4Op op)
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

// The exact result type of a well-typed operation, A4T_NONE when it fails
// (the failure already diagnosed itself).
fn A4Ty A4FnEnv.instr_ty(A4FnEnv* e, A4Instr* in, usz scopes_n, A4Sig* sigs, usz nsig)
{
    A4Op op = in.op;
    if (air4_read::a4op_binary_int(op))
    {
        if (in.nargs != 2) { e.fail(in.line, in.col, (char*)"binary op takes two operands"); return A4Ty.A4T_NONE; }
        A4Ty a = e.val_ty(in.args[0], scopes_n);
        A4Ty b = e.val_ty(in.args[1], scopes_n);
        if (a == A4Ty.A4T_NONE || b == A4Ty.A4T_NONE) { e.fail(in.line, in.col, (char*)"operand is not in scope"); return A4Ty.A4T_NONE; }
        // add/sub/mul are the arithmetic family: equal integer widths, or
        // equal float widths (the emitter lowers float +/-/* to them; the
        // C++ checker agrees). The shifts and bitwise ops stay integer-only.
        bool arith = op == A4Op.A4O_ADD || op == A4Op.A4O_SUB || op == A4Op.A4O_MUL;
        bool same_family = a == b && (air4_read::a4_ty_is_int(a) ||
                                      (arith && air4_read::a4_ty_is_float(a)));
        if (!same_family)
        {
            e.fail(in.line, in.col, (char*)"add/sub/mul take two equal integer or float widths; and/or/xor/shifts are integer-only");
            return A4Ty.A4T_NONE;
        }
        e.ok(2);
        return a;
    }
    if (air4_read::a4op_compare(op))
    {
        if (in.nargs != 2) { e.fail(in.line, in.col, (char*)"a comparison takes two operands"); return A4Ty.A4T_NONE; }
        A4Ty a = e.val_ty(in.args[0], scopes_n);
        A4Ty b = e.val_ty(in.args[1], scopes_n);
        if (a == A4Ty.A4T_NONE || b == A4Ty.A4T_NONE) { e.fail(in.line, in.col, (char*)"operand is not in scope"); return A4Ty.A4T_NONE; }
        bool float_cmp = op == A4Op.A4O_FEQ || op == A4Op.A4O_FLT || op == A4Op.A4O_FLE;
        if (float_cmp)
        {
            if (!air4_read::a4_ty_is_float(a) || a != b)
            {
                e.fail(in.line, in.col, (char*)"the IEEE comparisons take two equal float widths");
                return A4Ty.A4T_NONE;
            }
        }
        else
        {
            // eq is bit-pattern equality: equal integer widths, equal float
            // widths and (ptr, ptr) are all admissible (the C++ checker
            // agrees); the orderings ult/slt are integer-only — floats are
            // refused in the ordering roles
            // ult/slt are bit-pattern orderings: equal integer widths and
            // (ptr, ptr) are admissible; floats are refused in the ordering
            // roles (they use flt/fle). eq additionally admits equal float
            // widths.
            bool ord_ptr = a == b && a == A4Ty.A4T_PTR;
            bool eq_any = op == A4Op.A4O_EQ && a == b &&
                          (air4_read::a4_ty_is_int(a) || air4_read::a4_ty_is_float(a) ||
                           a == A4Ty.A4T_PTR);
            if (!eq_any && !ord_ptr &&
                (!air4_read::a4_ty_is_int(a) || a != b))
            {
                e.fail(in.line, in.col, (char*)"ult/slt take two equal integer widths or two ptrs; eq also admits equal float widths");
                return A4Ty.A4T_NONE;
            }
        }
        e.ok(2);
        return A4Ty.A4T_I1;
    }
    if (op == A4Op.A4O_FDIV)
    {
        if (in.nargs != 2) { e.fail(in.line, in.col, (char*)"fdiv takes two operands"); return A4Ty.A4T_NONE; }
        A4Ty a = e.val_ty(in.args[0], scopes_n);
        A4Ty b = e.val_ty(in.args[1], scopes_n);
        if (a == A4Ty.A4T_NONE || b == A4Ty.A4T_NONE) { e.fail(in.line, in.col, (char*)"operand is not in scope"); return A4Ty.A4T_NONE; }
        if (!air4_read::a4_ty_is_float(a) || a != b) { e.fail(in.line, in.col, (char*)"fdiv takes two equal float widths"); return A4Ty.A4T_NONE; }
        e.ok(2);
        return a;
    }
    if (air4_read::a4op_cvt(op))
    {
        if (in.nargs != 1) { e.fail(in.line, in.col, (char*)"a conversion takes one operand"); return A4Ty.A4T_NONE; }
        A4Ty a = e.val_ty(in.args[0], scopes_n);
        A4Ty r = in.ann;
        if (a == A4Ty.A4T_NONE) { e.fail(in.line, in.col, (char*)"conversion operand is not in scope"); return A4Ty.A4T_NONE; }
        int wa = air4_read::a4_ty_width(a);
        int wr = air4_read::a4_ty_width(r);
        if (op == A4Op.A4O_TRUNC)
        {
            if (!air4_read::a4_ty_is_int(a) || !air4_read::a4_ty_is_int(r) || wr >= wa)
            {
                e.fail(in.line, in.col, (char*)"trunc narrows iN to iM with M < N (a same-width conversion is not a conversion)");
                return A4Ty.A4T_NONE;
            }
        }
        else if (op == A4Op.A4O_ZEXT || op == A4Op.A4O_SEXT)
        {
            if (!air4_read::a4_ty_is_int(a) || !air4_read::a4_ty_is_int(r) || wr <= wa)
            {
                e.fail(in.line, in.col, (char*)"zext/sext widen iN to iM with M > N");
                return A4Ty.A4T_NONE;
            }
        }
        else if (op == A4Op.A4O_FPEXT)
        {
            if (!(a == A4Ty.A4T_F32 && r == A4Ty.A4T_F64))
            {
                e.fail(in.line, in.col, (char*)"fpext widens f32 to f64");
                return A4Ty.A4T_NONE;
            }
        }
        else if (op == A4Op.A4O_FPTRUNC)
        {
            if (!(a == A4Ty.A4T_F64 && r == A4Ty.A4T_F32))
            {
                e.fail(in.line, in.col, (char*)"fptrunc narrows f64 to f32");
                return A4Ty.A4T_NONE;
            }
        }
        else if (op == A4Op.A4O_SITOFP || op == A4Op.A4O_UITOFP)
        {
            if (!air4_read::a4_ty_is_int(a) || !air4_read::a4_ty_is_float(r))
            {
                e.fail(in.line, in.col, (char*)"sitofp/uitofp take an integer to a float");
                return A4Ty.A4T_NONE;
            }
        }
        else if (op == A4Op.A4O_FPTOSI || op == A4Op.A4O_FPTOUI)
        {
            if (!air4_read::a4_ty_is_float(a) || !air4_read::a4_ty_is_int(r))
            {
                e.fail(in.line, in.col, (char*)"fptosi/fptoui take a float to an integer");
                return A4Ty.A4T_NONE;
            }
        }
        else   // bitcast
        {
            if (wa != wr || wa == 0)
            {
                e.fail(in.line, in.col, (char*)"bitcast reinterprets equal bit sizes");
                return A4Ty.A4T_NONE;
            }
        }
        e.ok(2);
        return r;
    }
    if (op == A4Op.A4O_LOAD || op == A4Op.A4O_VLOAD)
    {
        if (in.nargs != 1) { e.fail(in.line, in.col, (char*)"load takes one operand"); return A4Ty.A4T_NONE; }
        A4Ty a = e.val_ty(in.args[0], scopes_n);
        if (a != A4Ty.A4T_PTR) { e.fail(in.line, in.col, (char*)"load reads through a ptr"); return A4Ty.A4T_NONE; }
        if (in.ann == A4Ty.A4T_NONE) { e.fail(in.line, in.col, (char*)"load annotates the loaded type"); return A4Ty.A4T_NONE; }
        e.ok(2);
        return in.ann;
    }
    if (op == A4Op.A4O_STACK)
    {
        if (in.nargs != 1) { e.fail(in.line, in.col, (char*)"stack takes one operand"); return A4Ty.A4T_NONE; }
        A4Ty a = e.val_ty(in.args[0], scopes_n);
        if (!air4_read::a4_ty_is_int(a)) { e.fail(in.line, in.col, (char*)"stack reserves a byte count (an integer)"); return A4Ty.A4T_NONE; }
        if (in.ann != A4Ty.A4T_PTR) { e.fail(in.line, in.col, (char*)"stack's annotation names its ptr result"); return A4Ty.A4T_NONE; }
        e.ok(2);
        return A4Ty.A4T_PTR;
    }
    if (op == A4Op.A4O_STORE || op == A4Op.A4O_VSTORE)
    {
        if (in.nargs != 2) { e.fail(in.line, in.col, (char*)"store takes ptr and value"); return A4Ty.A4T_NONE; }
        A4Ty p = e.val_ty(in.args[0], scopes_n);
        A4Ty v = e.val_ty(in.args[1], scopes_n);
        if (p != A4Ty.A4T_PTR || v == A4Ty.A4T_NONE)
        {
            e.fail(in.line, in.col, (char*)"store writes through a ptr to a well-typed value");
            return A4Ty.A4T_NONE;
        }
        e.ok(2);
        return v;   // store returns the stored value, keeping the write forwardable
    }
    if (op == A4Op.A4O_ADDR)
    {
        if (in.nargs != 2) { e.fail(in.line, in.col, (char*)"addr takes ptr and byte offset"); return A4Ty.A4T_NONE; }
        A4Ty p = e.val_ty(in.args[0], scopes_n);
        A4Ty n = e.val_ty(in.args[1], scopes_n);
        if (p != A4Ty.A4T_PTR || !air4_read::a4_ty_is_int(n))
        {
            e.fail(in.line, in.col, (char*)"addr advances a ptr by an integer byte offset");
            return A4Ty.A4T_NONE;
        }
        e.ok(2);
        return A4Ty.A4T_PTR;
    }
    if (op == A4Op.A4O_CALL)
    {
        A4Sig* s = a4v_find_sig(sigs, nsig, in.callee);
        if (s == null)
        {
            e.fail(in.line, in.col, (char*)"call target is not declared in this module (signatures are collected first, so forward calls resolve)");
            return A4Ty.A4T_NONE;
        }
        if (s.variadic ? in.nargs < s.np : in.nargs != s.np)
        {
            e.fail(in.line, in.col, (char*)"call argument count does not match the callee's signature");
            return A4Ty.A4T_NONE;
        }
        for (usz k = 0; k < s.np; k++)
        {
            A4Ty a = e.val_ty(in.args[k], scopes_n);
            if (a != s.params[k])
            {
                e.fail(in.line, in.col, (char*)"call argument type does not match the callee's declared parameter");
                return A4Ty.A4T_NONE;
            }
        }
        e.ok(1 + s.np);
        return s.ret;
    }
    if (op == A4Op.A4O_CALLI)
    {
        if (in.nargs < 1) { e.fail(in.line, in.col, (char*)"calli takes at least the code pointer"); return A4Ty.A4T_NONE; }
        A4Ty fp = e.val_ty(in.args[0], scopes_n);
        if (fp != A4Ty.A4T_PTR) { e.fail(in.line, in.col, (char*)"calli's target must be a ptr"); return A4Ty.A4T_NONE; }
        for (usz k = 1; k < in.nargs; k++)
        {
            if (e.val_ty(in.args[k], scopes_n) == A4Ty.A4T_NONE)
            {
                e.fail(in.line, in.col, (char*)"calli argument is not in scope");
                return A4Ty.A4T_NONE;
            }
        }
        e.ok(in.nargs);
        return in.ann;
    }
    if (op == A4Op.A4O_FNPTR)
    {
        if (a4v_find_sig(sigs, nsig, in.callee) == null)
        {
            e.fail(in.line, in.col, (char*)"fnptr names a declared function");
            return A4Ty.A4T_NONE;
        }
        if (in.ann != A4Ty.A4T_PTR) { e.fail(in.line, in.col, (char*)"fnptr's result is annotated ptr"); return A4Ty.A4T_NONE; }
        e.ok(2);
        return A4Ty.A4T_PTR;
    }
    if (op == A4Op.A4O_GPTR)
    {
        if (!a4v_gdeclared(in.callee))
        {
            e.fail(in.line, in.col, (char*)"gptr names a declared global");
            return A4Ty.A4T_NONE;
        }
        if (in.ann != A4Ty.A4T_PTR) { e.fail(in.line, in.col, (char*)"gptr's result is annotated ptr"); return A4Ty.A4T_NONE; }
        e.ok(2);
        return A4Ty.A4T_PTR;
    }
    if (op == A4Op.A4O_SELECT)
    {
        if (in.nargs != 3) { e.fail(in.line, in.col, (char*)"select takes three operands"); return A4Ty.A4T_NONE; }
        A4Ty c = e.val_ty(in.args[0], scopes_n);
        A4Ty a = e.val_ty(in.args[1], scopes_n);
        A4Ty b = e.val_ty(in.args[2], scopes_n);
        if (c != A4Ty.A4T_I1) { e.fail(in.line, in.col, (char*)"select's condition is i1"); return A4Ty.A4T_NONE; }
        if (a == A4Ty.A4T_NONE || a != b)
        {
            e.fail(in.line, in.col, (char*)"select's arms share one type");
            return A4Ty.A4T_NONE;
        }
        e.ok(3);
        return a;
    }
    if (op == A4Op.A4O_ASM)
    {
        // The barrier semantics (kills forwarding, escapes slots) are
        // optimiser-side; the verifier checks the shape: two strings and an
        // annotation, every operand in scope, results bound in order. Full
        // constraint-list typing stays with the external checker for now.
        if (in.str1 == null || in.str2 == null)
        {
            e.fail(in.line, in.col, (char*)"asm carries a template and a constraint list");
            return A4Ty.A4T_NONE;
        }
        if (in.ann == A4Ty.A4T_NONE)
        {
            e.fail(in.line, in.col, (char*)"asm annotates its result type");
            return A4Ty.A4T_NONE;
        }
        for (usz k = 0; k < in.nargs; k++)
        {
            if (e.val_ty(in.args[k], scopes_n) == A4Ty.A4T_NONE)
            {
                e.fail(in.line, in.col, (char*)"asm operand is not in scope");
                return A4Ty.A4T_NONE;
            }
        }
        e.ok(1 + in.nargs);
        return in.ann;
    }
    e.fail(in.line, in.col, (char*)"unhandled operation class");
    return A4Ty.A4T_NONE;
}

// ── body walk ───────────────────────────────────────────────────────────────

fn bool A4FnEnv.walk_body(A4FnEnv* e, A4Body* b, usz* scopes_n, A4Sig* sigs, usz nsig)
{
    if (b == null) { return false; }
    for (usz k = 0; k < b.nb; k++)
    {
        A4Instr* in = b.b[k];
        A4Ty t = e.instr_ty(in, *scopes_n, sigs, nsig);
        if (t == A4Ty.A4T_NONE) { return false; }
        if (in.op != A4Op.A4O_ASM && in.nres != 1)
        {
            e.fail(in.line, in.col, (char*)"every operation except asm binds exactly one result");
            return false;
        }
        for (usz r = 0; r < in.nres; r++)
        {
            if (!e.bind(in.res[r], t, scopes_n))
            {
                if (!e.oom)
                {
                    e.fail(in.line, in.col, (char*)"a binding shadows an existing name (no shadowing, even in disjoint branches)");
                }
                return false;
            }
        }
    }
    return e.walk_end(b.end, scopes_n, sigs, nsig);
}

fn bool A4FnEnv.walk_end(A4FnEnv* e, A4End* end, usz* scopes_n, A4Sig* sigs, usz nsig)
{
    if (end == null) { return false; }
    if (end.tag == A4EndTag.A4E_CUT)
    {
        A4Ty v = e.val_ty(end.cutval, *scopes_n);
        if (v == A4Ty.A4T_NONE) { e.fail(end.line, end.col, (char*)"cut transfers a value that is not in scope"); return false; }
        if (!e.dest_in_scope(end.dest))
        {
            e.fail(end.line, end.col, (char*)"cut's destination is not a join in scope and not the return consumer");
            return false;
        }
        if (e.ret_dest != null && air4_read::a4_streq(end.dest, e.ret_dest))
        {
            if (v != e.ret)
            {
                e.fail(end.line, end.col, (char*)"the return consumer expects the declared return type");
                return false;
            }
        }
        else
        {
            // a unary join: the cut's value must match its parameter
            A4Ty pt = A4Ty.A4T_NONE;
            if (!a4v_join_param_ty(end.dest, &pt))
            {
                e.fail(end.line, end.col, (char*)"a cut to a join transfers exactly its one parameter");
                return false;
            }
            if (v != pt)
            {
                e.fail(end.line, end.col, (char*)"the cut's value type does not match the join's parameter");
                return false;
            }
        }
        e.ok(2);
        return true;
    }
    if (end.tag == A4EndTag.A4E_JUMP)
    {
        if (!e.dest_in_scope(end.dest))
        {
            e.fail(end.line, end.col, (char*)"jump's destination is not a join in scope and not the return consumer");
            return false;
        }
        if (e.ret_dest != null && air4_read::a4_streq(end.dest, e.ret_dest))
        {
            e.fail(end.line, end.col, (char*)"jump is not a second spelling for function return — cut to the return consumer");
            return false;
        }
        if (!a4v_join_check_args(end.dest, end.args, end.nargs, e, *scopes_n))
        {
            e.fail(end.line, end.col, (char*)"jump arguments do not match the join's parameters exactly");
            return false;
        }
        e.ok(1 + end.nargs);
        return true;
    }
    if (end.tag == A4EndTag.A4E_TRAP)
    {
        e.ok(1);
        return true;
    }
    if (end.tag == A4EndTag.A4E_IF)
    {
        A4Ty c = e.val_ty(end.cutval, *scopes_n);
        if (c != A4Ty.A4T_I1)
        {
            e.fail(end.line, end.col, (char*)"if's condition is i1 (no truthiness)");
            return false;
        }
        // both arms inherit the same environment and cannot see each other's
        // bindings: each walks in its own scope
        e.push_scope(*scopes_n);
        bool t = e.walk_body(end.first, scopes_n, sigs, nsig);
        usz after_then = e.pop_scope();
        e.push_scope(*scopes_n);
        bool u = e.walk_body(end.second, scopes_n, sigs, nsig);
        usz after_else = e.pop_scope();
        // the parent continues at the depth it had before the arms
        if (after_then < *scopes_n) { *scopes_n = after_then; }
        if (after_else < *scopes_n) { *scopes_n = after_else; }
        e.ok(1);
        return t && u;
    }
    if (end.tag == A4EndTag.A4E_JOIN)
    {
        if (!e.dest_declare(end.dest, end.line))
        {
            if (!e.oom)
            {
                e.fail(end.line, end.col, (char*)"a destination name is declared once per function (the return consumer included)");
            }
            return false;
        }
        if (!a4v_join_register(end))
        {
            e.fail(end.line, end.col, (char*)"too many joins in one function");
            return false;
        }
        // C runs first and does NOT see the join's parameters; K sees the
        // surrounding environment (not C's bindings) plus the parameters.
        e.push_scope(*scopes_n);
        bool c_ok = e.walk_body(end.second, scopes_n, sigs, nsig);
        usz after_c = e.pop_scope();
        if (after_c < *scopes_n) { *scopes_n = after_c; }
        usz outer = *scopes_n;
        for (usz k = 0; k < end.jn; k++)
        {
            if (!e.bind(end.jparams[k].name, end.jparams[k].ty, scopes_n))
            {
                if (!e.oom)
                {
                    e.fail(end.line, end.col, (char*)"a join parameter shadows an existing binding (rename during elaboration)");
                }
                return false;
            }
        }
        bool k_ok = e.walk_body(end.first, scopes_n, sigs, nsig);
        *scopes_n = outer;   // the parameters leave scope with K
        e.ok(1);
        return c_ok && k_ok;
    }
    e.fail(end.line, end.col, (char*)"unhandled end command");
    return false;
}

// ── join and global side tables (per function walk) ─────────────────────────

// Single-threaded compile: the walker owns these two tables for the duration
// of one function/module and clears them on exit.
A4JoinTab* a4v_joins = null;
A4GTab*    a4v_gtab = null;

fn bool a4v_join_register(A4End* end)
{
    if (a4v_joins == null) { return false; }
    if (a4v_joins.n >= A4V_MAX_JOINS) { a4v_joins.full = true; return false; }
    a4v_joins.ent[a4v_joins.n].name = end.dest;
    a4v_joins.ent[a4v_joins.n].params = end.jparams;
    a4v_joins.ent[a4v_joins.n].np = end.jn;
    a4v_joins.n = a4v_joins.n + 1;
    return true;
}

fn bool a4v_join_param_ty(char* dest, A4Ty* out)
{
    if (a4v_joins == null) { return false; }
    for (usz k = 0; k < a4v_joins.n; k++)
    {
        if (air4_read::a4_streq(a4v_joins.ent[k].name, dest))
        {
            if (a4v_joins.ent[k].np != 1) { return false; }
            *out = a4v_joins.ent[k].params[0].ty;
            return true;
        }
    }
    return false;
}

fn bool a4v_join_check_args(char* dest, A4Val* args, usz n, A4FnEnv* e, usz scopes_n)
{
    if (a4v_joins == null) { return false; }
    for (usz k = 0; k < a4v_joins.n; k++)
    {
        if (air4_read::a4_streq(a4v_joins.ent[k].name, dest))
        {
            if (a4v_joins.ent[k].np != n) { return false; }
            for (usz j = 0; j < n; j++)
            {
                if (e.val_ty(args[j], scopes_n) != a4v_joins.ent[k].params[j].ty) { return false; }
            }
            return true;
        }
    }
    return false;
}

fn bool a4v_gdeclared(char* name)
{
    if (a4v_gtab == null) { return false; }
    for (usz k = 0; k < a4v_gtab.n; k++)
    {
        if (air4_read::a4_streq(a4v_gtab.names[k], name)) { return true; }
    }
    return false;
}

const usz A4V_MAX_DESTS = 256;
const usz A4V_MAX_GLOBALS = 512;

// ── module walk ─────────────────────────────────────────────────────────────

fn void a4v_add_diag(Arena* a, A4VDiag** diags, usz* ndiag, int line, int col, char* msg)
{
    if (*ndiag >= A4V_MAX_DIAGS) { return; }
    A4VDiag* nd = (A4VDiag*)a.alloc((*ndiag + 1) * A4VDiag::size, 8);
    if (nd == null) { return; }
    if (*ndiag > 0) { memcpy(nd, *diags, *ndiag * A4VDiag::size); }
    nd[*ndiag].line = line;
    nd[*ndiag].col = col;
    nd[*ndiag].msg = msg;
    *diags = nd;
    *ndiag = *ndiag + 1;
}

fn bool air4_verify_module(A4Module* m, Arena* a, A4VDiag** diags, usz* ndiag,
                           usz* checks, usz* errors)
{
    if (m == null) { return false; }
    *diags = null;
    *ndiag = 0;
    *checks = 0;
    *errors = 0;

    // 1. the module namespace is flat: defs, externs, globals, global externs
    usz total = m.ndef + m.next_ + m.ngdef + m.ngext;
    char** seen = (char**)a.alloc((total > 0 ? total : 1) * usz::size, 8);
    if (seen == null) { *errors = *errors + 1; return false; }
    usz nseen = 0;
    bool dup = false;
    int dupline = 0;
    for (usz k = 0; k < m.ndef && !dup; k++)
    {
        for (usz j = 0; j < nseen; j++)
        {
            if (air4_read::a4_streq(seen[j], m.defs[k].name)) { dup = true; dupline = m.defs[k].line; break; }
        }
        seen[nseen] = m.defs[k].name;
        nseen = nseen + 1;
    }
    for (usz k = 0; k < m.next_ && !dup; k++)
    {
        for (usz j = 0; j < nseen; j++)
        {
            if (air4_read::a4_streq(seen[j], m.exts[k].name)) { dup = true; dupline = m.exts[k].line; break; }
        }
        seen[nseen] = m.exts[k].name;
        nseen = nseen + 1;
    }
    for (usz k = 0; k < m.ngdef && !dup; k++)
    {
        for (usz j = 0; j < nseen; j++)
        {
            if (air4_read::a4_streq(seen[j], m.gdefs[k].name)) { dup = true; dupline = m.gdefs[k].line; break; }
        }
        seen[nseen] = m.gdefs[k].name;
        nseen = nseen + 1;
    }
    for (usz k = 0; k < m.ngext && !dup; k++)
    {
        for (usz j = 0; j < nseen; j++)
        {
            if (air4_read::a4_streq(seen[j], m.gext[k].name)) { dup = true; dupline = m.gext[k].line; break; }
        }
        seen[nseen] = m.gext[k].name;
        nseen = nseen + 1;
    }
    *checks = *checks + nseen;
    if (dup)
    {
        *errors = *errors + 1;
        a4v_add_diag(a, diags, ndiag, dupline, 1,
                     (char*)"a module-level name is declared twice (functions, externs, globals and global externs share one namespace)");
    }

    // 2. global definitions: the initialiser's written type matches the
    //    declaration; a string initialiser is a byte blob for an i8 cell
    for (usz k = 0; k < m.ngdef; k++)
    {
        A4GDef* g = m.gdefs[k];
        bool bad = false;
        char* msg = null;
        if (g.is_str)
        {
            if (g.ty != A4Ty.A4T_I8 || g.init_ty != A4Ty.A4T_I8)
            {
                bad = true;
                msg = (char*)"a string initialiser defines i8 bytes (one cell each, NUL included)";
            }
        }
        else if (g.init_ty != g.ty)
        {
            bad = true;
            msg = (char*)"the global initialiser's written type does not match the declared storage type";
        }
        if (bad)
        {
            *errors = *errors + 1;
            a4v_add_diag(a, diags, ndiag, g.line, 1, msg);
        }
        *checks = *checks + 1;
    }

    // 3. signatures collected before any body: forward calls resolve
    usz nsig = total;
    A4Sig* sigs = (A4Sig*)a.alloc((nsig > 0 ? nsig : 1) * A4Sig::size, 8);
    if (sigs == null) { *errors = *errors + 1; return false; }
    usz at = 0;
    for (usz k = 0; k < m.ndef; k++)
    {
        A4Def* d = m.defs[k];
        sigs[at].name = d.name;
        sigs[at].np = d.np;
        sigs[at].variadic = false;
        sigs[at].ret = d.ret;
        sigs[at].params = (A4Ty*)a.alloc((d.np > 0 ? d.np : 1) * A4Ty::size, 8);
        if (sigs[at].params == null) { *errors = *errors + 1; return false; }
        for (usz j = 0; j < d.np; j++) { sigs[at].params[j] = d.params[j].ty; }
        at = at + 1;
    }
    for (usz k = 0; k < m.next_; k++)
    {
        A4Extern* x = m.exts[k];
        sigs[at].name = x.name;
        sigs[at].np = x.np;
        sigs[at].variadic = x.variadic;
        sigs[at].ret = x.ret;
        sigs[at].params = (A4Ty*)a.alloc((x.np > 0 ? x.np : 1) * A4Ty::size, 8);
        if (sigs[at].params == null) { *errors = *errors + 1; return false; }
        for (usz j = 0; j < x.np; j++) { sigs[at].params[j] = x.params[j].ty; }
        at = at + 1;
    }

    // the global table for gptr
    A4JoinTab jt;
    jt.ent = (A4JoinEnt*)a.alloc(A4V_MAX_JOINS * A4JoinEnt::size, 8);
    if (jt.ent == null) { *errors = *errors + 1; return false; }
    A4GTab gt;
    gt.n = 0;
    gt.names = (char**)a.alloc(A4V_MAX_GLOBALS * usz::size, 8);
    if (gt.names == null) { *errors = *errors + 1; return false; }
    for (usz k = 0; k < m.ngdef && gt.n < A4V_MAX_GLOBALS; k++) { gt.names[gt.n] = m.gdefs[k].name; gt.n = gt.n + 1; }
    for (usz k = 0; k < m.ngext && gt.n < A4V_MAX_GLOBALS; k++) { gt.names[gt.n] = m.gext[k].name; gt.n = gt.n + 1; }
    a4v_gtab = &gt;
    for (usz k = 0; k < m.ndef; k++)
    {
        A4Def* d = m.defs[k];
        A4FnEnv e;
        e.dests = null;
        e.a = a;
        e.scopes = null;
        e.marks = null;
        e.nmarks = 0;
        e.ever = null;
        e.never = 0;
        e.ndest = 0;
        e.dests = (char**)a.alloc(A4V_MAX_DESTS * usz::size, 8);
        if (e.dests == null) { e.oom = true; }
        e.ret_dest = d.as_dest;
        e.ret = d.ret;
        e.diags = diags;
        e.ndiag = ndiag;
        e.checks = checks;
        e.errors = errors;
        e.oom = false;
        a4v_joins = &jt;
        jt.n = 0;
        jt.full = false;
        usz scopes_n = 0;
        bool poks = true;
        for (usz j = 0; j < d.np; j++)
        {
            if (!e.bind(d.params[j].name, d.params[j].ty, &scopes_n))
            {
                if (!e.oom) { e.fail(d.line, 1, (char*)"a parameter name is declared twice"); }
                poks = false;
            }
        }
        if (poks && !e.oom)
        {
            e.push_scope(scopes_n);
            bool bok = e.walk_body(d.body, &scopes_n, sigs, nsig);
            usz after = e.pop_scope();
            if (after < scopes_n) { scopes_n = after; }
            (void)bok;   // the walk diagnosed everything it rejected
        }
        a4v_joins = null;
        if (e.oom) { *errors = *errors + 1; }
    }
    a4v_joins = null;
    a4v_gtab = null;
    return *errors == 0;
}

// ── the text entry ──────────────────────────────────────────────────────────

// Read + verify one .air buffer; print the honest report; return the error
// count (0 = clean). `label` names the source of the text in diagnostics.
fn int air4_check_text(char* label, char* text, usz len)
{
    Arena* a = (Arena*)malloc(Arena::size);
    if (a == null)
    {
        printf("air4 verify : %s: out of memory; not verified\n", label);
        return 1;
    }
    if (!a.init())
    {
        free(a);
        printf("air4 verify : %s: arena init failed; not verified\n", label);
        return 1;
    }
    A4Module* m = null;
    A4Diag* rdiags = null;
    usz rdn = 0;
    A4Stats st;
    st.defs = 0;
    st.exts = 0;
    st.globals = 0;
    st.instrs = 0;
    st.ends = 0;
    bool ok = air4_read::air4_read_module(a, text, len, &m, &rdiags, &rdn, &st);
    usz errors = 0;
    usz checks = 0;
    if (!ok)
    {
        errors = rdn > 0 ? rdn : 1;
        printf("air4 verify : %s: %d defs, %d externs, %d globals, %d instrs, %d checks, %d errors\n",
               label, (int)st.defs, (int)st.exts, (int)st.globals, (int)st.instrs, (int)checks, (int)errors);
        for (usz k = 0; k < rdn; k++)
        {
            printf("air4 verify :   %s:%d:%d: %s\n", label, rdiags[k].line, rdiags[k].col, rdiags[k].msg);
        }
        if (rdn == 0)
        {
            printf("air4 verify :   %s:1:1: the module could not be read\n", label);
        }
        a.destroy();
        free(a);
        return (int)errors;
    }
    A4VDiag* vdiags = null;
    usz vdn = 0;
    bool vok = air4_verify_module(m, a, &vdiags, &vdn, &checks, &errors);
    (void)vok;
    printf("air4 verify : %s: %d defs, %d externs, %d globals, %d instrs, %d checks, %d errors\n",
           label, (int)st.defs, (int)st.exts, (int)st.globals, (int)st.instrs, (int)checks, (int)errors);
    for (usz k = 0; k < vdn; k++)
    {
        printf("air4 verify :   %s:%d:%d: %s\n", label, vdiags[k].line, vdiags[k].col, vdiags[k].msg);
    }
    a.destroy();
    free(a);
    return (int)errors;
}
