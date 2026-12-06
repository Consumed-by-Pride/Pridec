// ============================================================================
// pfront_ovf.c3 — integer overflow narrowing notes (queue item 7, part 28b)
// ----------------------------------------------------------------------------
// pfront_arith.c3 counts arithmetic sites and says "the counts guide how much
// work a later overflow-checking insertion pass would have to do". This is
// that pass — as NOTES, not checks: Pride has explicit two's-complement
// wrapping operators (`+%`, `-%`, `*%`), so an unadorned `+` is a CONTRACT
// that the author believes the sum cannot wrap. When ranges prove otherwise,
// the author deserves a note saying exactly where the belief breaks.
//
// For every PLAIN `+ - * <<` site on integer-typed operands:
//
//   PROVEN    — the interval result of the operands (literal/let-const
//               intervals, recursed through the expression) fits the site's
//               type range. No note; counted.
//   OPEN      — the mathematical result can escape the type range. A note
//               (N4244) with the type's exact range; when the result is
//               immediately narrowed (`& mask`, `% m`, `as` cast) the note
//               suggests the wrapping spelling instead of a guard.
//   WRAPPED   — the site already uses `+% -% *%`; counted, never noted.
//   UNKNOWN   — operand ranges unknown. Noted ONLY for widths < 64 (a small
//               type genuinely overflows easily); at i64 this would fire on
//               every third line of every file, so it is census-only there.
//   SHIFT     — a constant shift count ≥ the type width always wraps (N4245).
//
// Intervals are the classic closed [lo, hi] form over i64, with every
// interval-arithmetic step overflow-guarded (the guards ARE the analysis —
// an interval pass that itself overflows proves nothing). Unsigned 64-bit
// upper halves beyond LONG_MAX are approximated as LONG_MAX: it can only
// widen an interval, never claim a false proof.
//
// Types come from the inferencer's cached type (`NF_TYPED` + `type_id`), so
// this pass runs AFTER inference in the pipeline. Notes are SEV_NOTE: they
// never move the exit code, only the census and the author's attention.
// ============================================================================

module pfront_ovf;

import pfront_core;
import pfront_lex;
import pfront_types;

alias Nk    = pfront_core::NodeKind;
alias Tk    = pfront_lex::TokenType;
alias Node  = pfront_core::PNode;
alias Types = pfront_types::TypeTable;
alias DiagBag = pfront_core::DiagBag;

extern fn int   printf(char* fmt, ...);
extern fn int   snprintf(char* buf, usz n, char* fmt, ...);

const long OVF_I64MAX = 9223372036854775807L;
const long OVF_I64MIN = -9223372036854775807L - 1L;

const int N_OVF_CAN_WRAP   = 4244;   // plain op whose ranges allow wrap
const int N_OVF_SHIFT_WIDTH = 4245;  // constant shift count ≥ type width

const usz OVF_ENV_MAX   = 512;  // tracked let-consts per function
const usz OVF_NOTE_CAP  = 24;   // notes printed per file; census keeps going

struct Iv
{
    long lo;
    long hi;
    bool top;   // unknown — no facts
}

struct Ovf
{
    Types*   tt;
    DiagBag* diags;
    char*    file;

    usz n_sites;
    usz n_proven;
    usz n_open;
    usz n_wrapped;
    usz n_unknown;
    usz n_shift;

    usz notes_emitted;

    // Message pool: DiagBag stores the msg POINTER, so the strings must
    // outlive the pass — they live here, on main's stack via the Ovf
    // object, until the diagnostics print.
    char[OVF_NOTE_CAP * 192] msgs;   // flat: OVF_NOTE_CAP slots x 192 bytes

    // The let-const interval environment for the CURRENT function: keyed by
    // the pattern node of the binding (idents resolve to that exact node).
    Node*[OVF_ENV_MAX] env_pats;
    long[OVF_ENV_MAX]  env_lo;
    long[OVF_ENV_MAX]  env_hi;
    bool[OVF_ENV_MAX]  env_known;
    usz                env_count;
}

fn void Ovf.init(Ovf* o, Types* tt, DiagBag* d, char* file)
{
    o.tt = tt;
    o.diags = d;
    o.file = file;
    o.n_sites = 0;
    o.n_proven = 0;
    o.n_open = 0;
    o.n_wrapped = 0;
    o.n_unknown = 0;
    o.n_shift = 0;
    o.notes_emitted = 0;
    o.env_count = 0;
}

fn void Ovf.report(Ovf* o)
{
    printf("  overflow notes   : %d open (proven %d, wrapping %d, unknown %d, shift>=width %d) on %d sites\n",
           (int)o.n_open, (int)o.n_proven, (int)o.n_wrapped,
           (int)o.n_unknown, (int)o.n_shift, (int)o.n_sites);
}

// ── type ranges ─────────────────────────────────────────────────────────────

// The [lo, hi] of an integer type. Unknown / non-int types fall back to the
// language default (i64) — the checker's "numeric defaults" line.
fn void Ovf.type_range(Ovf* o, int ty, long* lo, long* hi)
{
    *lo = OVF_I64MIN;
    *hi = OVF_I64MAX;
    if (o.tt == null || ty < 0 || (usz)ty >= o.tt.count) { return; }
    pfront_types::TyNode* tn = &o.tt.nodes[ty];
    if (tn.kind == pfront_types::TyKind.TY_BOOL) { *lo = 0; *hi = 1; return; }
    if (tn.kind != pfront_types::TyKind.TY_INT) { return; }
    int b = tn.bits;
    if (b <= 0 || b > 64) { return; }
    if (tn.is_signed)
    {
        if (b == 64) { return; }                 // already the defaults
        *hi = (b >= 63) ? OVF_I64MAX : ((long)1 << (b - 1)) - 1;
        *lo = -(*hi) - 1;
    }
    else
    {
        // u64 upper half beyond LONG_MAX is approximated (see header).
        *lo = 0;
        *hi = (b >= 63) ? OVF_I64MAX : ((long)1 << b) - 1;
    }
}

// The inferencer's cached type for an expression node (mirror of
// Inferencer.cached_type — the pass runs after inference, not inside it).
fn int ovf_cached_ty(Node* n)
{
    if (n == null) { return pfront_types::NO_TYPE; }
    if ((n.flags & pfront_core::NF_TYPED) == 0) { return pfront_types::NO_TYPE; }
    if (n.type_slot != null) { return (int)n.type_slot.p.ival; }
    return n.type_id;
}

// The inferencer caches the type id it PROPAGATED, which for arithmetic is
// the left operand — possibly an unbound TY_VAR that unification has since
// bound. Resolve through the union-find before reading kind/bits, else an
// i32 site reads as a 64-bit unknown (probed: `let big = 2147483647i32`).
fn int Ovf.resolve_ty(Ovf* o, int ty)
{
    if (o.tt == null || ty < 0 || (usz)ty >= o.tt.count) { return ty; }
    int r = o.tt.find(ty);
    return r;
}

fn bool Ovf.is_error_ty(Ovf* o, int ty)
{
    if (o.tt == null || ty < 0 || (usz)ty >= o.tt.count) { return false; }
    return o.tt.nodes[ty].kind == pfront_types::TyKind.TY_ERROR;
}

fn bool type_is_int(Ovf* o, int ty)
{
    if (o.tt == null || ty < 0 || (usz)ty >= o.tt.count) { return false; }
    pfront_types::TyNode* tn = &o.tt.nodes[ty];
    return tn.kind == pfront_types::TyKind.TY_INT
        || tn.kind == pfront_types::TyKind.TY_BOOL;
}

// ── guarded interval primitives ─────────────────────────────────────────────

fn bool add_fits(long a, long b)
{
    if (b > 0) { return a <= OVF_I64MAX - b; }
    if (b < 0) { return a >= OVF_I64MIN - b; }
    return true;
}

fn bool sub_fits(long a, long b)
{
    if (b < 0) { return a <= OVF_I64MAX + b; }
    return a >= OVF_I64MIN + b;
}

fn bool mul_fits(long a, long b)
{
    if (a == 0 || b == 0) { return true; }
    if (a == -1) { return b != OVF_I64MIN; }
    if (b == -1) { return a != OVF_I64MIN; }
    if (a > 0 && b > 0) { return a <= OVF_I64MAX / b; }
    if (a > 0) { return b >= OVF_I64MIN / a; }          // b < 0
    if (b > 0) { return a >= OVF_I64MIN / b; }          // a < 0
    long na = -a;                                       // both negative
    long nb = -b;
    return na <= OVF_I64MAX / nb;
}

fn Iv iv(long lo, long hi) { Iv v; v.lo = lo; v.hi = hi; v.top = false; return v; }
fn Iv iv_top()             { Iv v; v.lo = 0; v.hi = 0; v.top = true;  return v; }

fn Iv iv_add(Iv a, Iv b, bool* ok)
{
    if (a.top || b.top) { return iv_top(); }
    bool flo = add_fits(a.lo, b.lo);
    bool fhi = add_fits(a.hi, b.hi);
    if (!flo || !fhi) { *ok = false; return iv_top(); }
    *ok = true;
    return iv(a.lo + b.lo, a.hi + b.hi);
}

fn Iv iv_sub(Iv a, Iv b, bool* ok)
{
    if (a.top || b.top) { return iv_top(); }
    bool flo = sub_fits(a.lo, b.hi);
    bool fhi = sub_fits(a.hi, b.lo);
    if (!flo || !fhi) { *ok = false; return iv_top(); }
    *ok = true;
    return iv(a.lo - b.hi, a.hi - b.lo);
}

// The interval product, as min/max of the four end products. `ok` is false
// when ANY end product escapes i64 — the site can then wrap.
fn Iv iv_mul(Iv a, Iv b, bool* ok)
{
    if (a.top || b.top) { return iv_top(); }
    // Guard FIRST: a raw `*` on the ends could overflow the interval math
    // itself, and an analysis that overflows proves nothing.
    if (!mul_fits(a.lo, b.lo) || !mul_fits(a.lo, b.hi)
        || !mul_fits(a.hi, b.lo) || !mul_fits(a.hi, b.hi))
    {
        *ok = false;
        return iv_top();
    }
    long[4] pl = { a.lo * b.lo, a.lo * b.hi, a.hi * b.lo, a.hi * b.hi };
    long mn = pl[0];
    long mx = pl[0];
    for (usz i = 1; i < 4; i++)
    {
        if (pl[i] < mn) { mn = pl[i]; }
        if (pl[i] > mx) { mx = pl[i]; }
    }
    *ok = true;
    return iv(mn, mx);
}

// ── the environment ─────────────────────────────────────────────────────────

fn void Ovf.env_bind(Ovf* o, Node* pat, Iv v)
{
    if (pat == null || v.top) { return; }
    for (usz i = 0; i < o.env_count; i++)
    {
        if (o.env_pats[i] == pat)
        {
            o.env_lo[i] = v.lo;
            o.env_hi[i] = v.hi;
            o.env_known[i] = true;
            return;
        }
    }
    if (o.env_count >= OVF_ENV_MAX) { return; }
    o.env_pats[o.env_count] = pat;
    o.env_lo[o.env_count] = v.lo;
    o.env_hi[o.env_count] = v.hi;
    o.env_known[o.env_count] = true;
    o.env_count = o.env_count + 1;
}

fn void Ovf.env_kill(Ovf* o, Node* pat)
{
    if (pat == null) { return; }
    for (usz i = 0; i < o.env_count; i++)
    {
        if (o.env_pats[i] == pat) { o.env_known[i] = false; return; }
    }
}

// Idents resolve to the binding's pattern node (`ident 'x' -> pat-ident`);
// fall back to name matching for unresolved reads.
fn Iv Ovf.env_lookup(Ovf* o, Node* ident)
{
    Node* key = ident.resolved != null ? ident.resolved : ident;
    for (usz i = 0; i < o.env_count; i++)
    {
        if (o.env_pats[i] == key && o.env_known[i]) { return iv(o.env_lo[i], o.env_hi[i]); }
    }
    if (ident.resolved == null && ident.name_id != 0)
    {
        for (usz i = 0; i < o.env_count; i++)
        {
            Node* p = o.env_pats[i];
            if (p != null && p.name_id == ident.name_id && o.env_known[i])
            {
                return iv(o.env_lo[i], o.env_hi[i]);
            }
        }
    }
    return iv_top();
}

// A literal int node's value; negative literals come through as unary minus
// over a positive literal, handled by the unary case in eval.
fn Iv ovf_int(Node* n) { return iv((long)n.p.ival, (long)n.p.ival); }

// Interval evaluation for classification. EVERY real site is still visited
// by the walker; evaluation failures only cost precision, never coverage.
fn Iv Ovf.eval(Ovf* o, Node* e)
{
    if (e == null) { return iv_top(); }
    switch (e.kind)
    {
        case Nk.N_EXPR_INT: return ovf_int(e);
        case Nk.N_EXPR_IDENT: return o.env_lookup(e);
        case Nk.N_EXPR_UNARY:
        {
            if ((Tk)e.p.op != Tk.TOKEN_MINUS || e.child_count == 0) { return iv_top(); }
            Iv a = o.eval(e.children[0]);
            if (a.top) { return iv_top(); }
            if (a.lo == OVF_I64MIN) { return iv_top(); }   // -MIN wraps
            return iv(-a.hi, -a.lo);
        }
        case Nk.N_EXPR_CAST:
        {
            // The result is the TARGET type; clamp to it.
            Iv a = o.eval(e.child_count > 0 ? e.children[0] : null);
            int ty = o.resolve_ty(ovf_cached_ty(e));
            long lo, hi;
            o.type_range(ty, &lo, &hi);
            if (a.top) { return iv(lo, hi); }
            long rlo = a.lo < lo ? lo : a.lo;
            long rhi = a.hi > hi ? hi : a.hi;
            if (rlo > rhi) { return iv_top(); }
            return iv(rlo, rhi);
        }
        case Nk.N_EXPR_BINARY:
        {
            Tk op = (Tk)e.p.op;
            if (e.child_count < 2) { return iv_top(); }
            if (op == Tk.TOKEN_PLUS || op == Tk.TOKEN_MINUS || op == Tk.TOKEN_STAR)
            {
                Iv a = o.eval(e.children[0]);
                Iv b = o.eval(e.children[1]);
                bool ok = true;
                Iv r = op == Tk.TOKEN_PLUS  ? iv_add(a, b, &ok)
                     : op == Tk.TOKEN_MINUS ? iv_sub(a, b, &ok)
                     : iv_mul(a, b, &ok);
                if (!ok) { return iv_top(); }   // the end itself escapes i64
                return r;
            }
            if (op == Tk.TOKEN_AMPAMP || op == Tk.TOKEN_PIPEPIPE
                || op == Tk.TOKEN_EQEQ || op == Tk.TOKEN_NEQ
                || op == Tk.TOKEN_LT || op == Tk.TOKEN_LTEQ
                || op == Tk.TOKEN_GT || op == Tk.TOKEN_GTEQ)
            {
                return iv(0, 1);
            }
            if (op == Tk.TOKEN_AMP)
            {
                // `e & m` with a constant m: the result is [0, m] ∩ e.
                Iv a = o.eval(e.children[0]);
                Iv b = o.eval(e.children[1]);
                if (!b.top && b.lo == b.hi && b.lo >= 0)
                {
                    long m = b.lo;
                    if (!a.top) { return iv(0, a.hi < m ? a.hi : m); }
                    return iv(0, m);
                }
                if (!a.top && a.lo == a.hi && a.lo >= 0) { return iv(0, a.lo); }
                return iv_top();
            }
            return iv_top();
        }
        default:
            return iv_top();
    }
}

// ── classification + notes ──────────────────────────────────────────────────

fn char* ovf_opname(Tk op)
{
    switch (op)
    {
        case Tk.TOKEN_PLUS:  return "+";
        case Tk.TOKEN_MINUS: return "-";
        case Tk.TOKEN_STAR:  return "*";
        case Tk.TOKEN_LSHIFT: return "<<";
        default: return "+";
    }
}

fn void Ovf.note_open(Ovf* o, Node* site, Tk op, long lo, long hi, bool masked)
{
    if (o.notes_emitted >= OVF_NOTE_CAP) { return; }
    char* mp = &o.msgs[o.notes_emitted * 192];
    o.notes_emitted = o.notes_emitted + 1;
    o.n_open = o.n_open + 1;
    char* name = ovf_opname(op);
    if (masked)
    {
        snprintf(mp, 192, "this `%s` can wrap: the result is narrowed here, so spell the intent with `%s%%` (or bound the operands)",
                 name, name);
    }
    else
    {
        snprintf(mp, 192, "this `%s` can overflow its type range [%ld, %ld]: guard the operands, or use `%s%%` if the wrap is intended",
                 name, lo, hi, name);
    }
    o.diags.note(pfront_core::Phase.PH_RESOLVE, N_OVF_CAN_WRAP, site.line, site.col, mp, o.file);
}

fn void Ovf.check_site(Ovf* o, Node* site, bool masked)
{
    Tk op = (Tk)site.p.op;
    if (op == Tk.TOKEN_PLUS_PERCENT || op == Tk.TOKEN_MINUS_PERCENT
        || op == Tk.TOKEN_STAR_PERCENT)
    {
        o.n_wrapped = o.n_wrapped + 1;
        return;
    }
    o.n_sites = o.n_sites + 1;
    int ty = ovf_cached_ty(site);
    if (ty == pfront_types::NO_TYPE && site.child_count > 0)
    {
        ty = ovf_cached_ty(site.children[0]);
    }
    ty = o.resolve_ty(ty);
    long tlo, thi;
    if (type_is_int(o, ty))
    {
        o.type_range(ty, &tlo, &thi);
    }
    else if (ty == pfront_types::NO_TYPE || o.is_error_ty(ty))
    {
        // Untyped (inference gave nothing) or inference errored here:
        // treat as i64, the language's numeric default.
        tlo = OVF_I64MIN;
        thi = OVF_I64MAX;
    }
    else
    {
        // A resolved NON-integer type (float math, pointers): not our pass.
        o.n_proven = o.n_proven + 1;
        return;
    }
    if (op == Tk.TOKEN_LSHIFT)
    {
        Iv a = o.eval(site.children[0]);
        Iv b = o.eval(site.child_count > 1 ? site.children[1] : null);
        int bits = o.type_bits(ty);
        if (!b.top && b.lo == b.hi)
        {
            long k = b.lo;
            if (k >= bits)
            {
                o.n_shift = o.n_shift + 1;
                if (o.notes_emitted < OVF_NOTE_CAP)
                {
                    o.notes_emitted = o.notes_emitted + 1;
                    char* mp = &o.msgs[o.notes_emitted * 192];
                    snprintf(mp, 192, "shift count %ld is >= the type width %d: every value wraps; mask the count (`& %d`) or widen the operand",
                             k, bits, bits - 1);
                    o.diags.note(pfront_core::Phase.PH_RESOLVE, N_OVF_SHIFT_WIDTH,
                                 site.line, site.col, mp, o.file);
                }
                return;
            }
            if (k >= 0 && !a.top && a.lo >= 0 && a.hi <= OVF_I64MAX >> k)
            {
                // Contained even before the type range — proven.
                o.n_proven = o.n_proven + 1;
                return;
            }
            o.n_unknown = o.n_unknown + 1;
            return;
        }
        if (bits < 64) { o.note_open(site, Tk.TOKEN_LSHIFT, tlo, thi, masked); }
        else { o.n_unknown = o.n_unknown + 1; }
        return;
    }
    Iv a = o.eval(site.children[0]);
    Iv b = o.eval(site.child_count > 1 ? site.children[1] : null);
    bool ok = true;
    Iv r = op == Tk.TOKEN_PLUS  ? iv_add(a, b, &ok)
         : op == Tk.TOKEN_MINUS ? iv_sub(a, b, &ok)
         : iv_mul(a, b, &ok);
    if (!ok)
    {
        // The i64-interval arithmetic itself overflowed: the operands'
        // mathematical sum/product escapes even i64, so the SITE can wrap.
        o.note_open(site, op, tlo, thi, masked);
        return;
    }
    if (r.top)
    {
        if (o.type_bits(ty) < 64)
        {
            // Narrow type, unknown operands: genuinely risky, note it.
            o.note_open(site, op, tlo, thi, masked);
        }
        else
        {
            o.n_unknown = o.n_unknown + 1;
        }
        return;
    }
    if (r.lo < tlo || r.hi > thi)
    {
        o.note_open(site, op, tlo, thi, masked);
        return;
    }
    o.n_proven = o.n_proven + 1;
}

// Width of a type id, for the small-type decisions.
fn int Ovf.type_bits(Ovf* o, int ty)
{
    if (o.tt == null || ty < 0 || (usz)ty >= o.tt.count) { return 64; }
    pfront_types::TyNode* tn = &o.tt.nodes[ty];
    if (tn.kind == pfront_types::TyKind.TY_ERROR) { return 64; }
    if (tn.kind == pfront_types::TyKind.TY_INT && tn.bits > 0) { return tn.bits; }
    return 64;
}

// ── the walker ──────────────────────────────────────────────────────────────

fn void Ovf.wexpr(Ovf* o, Node* e, bool masked)
{
    if (e == null) { return; }
    if (e.kind == Nk.N_EXPR_BINARY && e.child_count >= 2)
    {
        Tk op = (Tk)e.p.op;
        bool inner_masked = op == Tk.TOKEN_AMP || op == Tk.TOKEN_PERCENT;
        o.wexpr(e.children[0], inner_masked);
        o.wexpr(e.children[1], inner_masked);
        if (op == Tk.TOKEN_PLUS || op == Tk.TOKEN_MINUS || op == Tk.TOKEN_STAR
            || op == Tk.TOKEN_LSHIFT || op == Tk.TOKEN_PLUS_PERCENT
            || op == Tk.TOKEN_MINUS_PERCENT || op == Tk.TOKEN_STAR_PERCENT)
        {
            o.check_site(e, masked);
        }
        return;
    }
    if (e.kind == Nk.N_EXPR_CAST && e.child_count > 0)
    {
        o.wexpr(e.children[0], true);
        return;
    }
    if (e.kind == Nk.N_DECL_FN)
    {
        // A nested fn is its own world.
        o.wfn(e);
        return;
    }
    for (usz i = 0; i < e.child_count; i++) { o.wexpr(e.children[i], masked); }
}

fn void Ovf.wstmt(Ovf* o, Node* s)
{
    if (s == null) { return; }
    switch (s.kind)
    {
        case Nk.N_DECL_LET:
        {
            if (s.child_count > 1) { o.wexpr(s.children[1], false); }
            // Bind/kill the pattern's interval.
            Iv v = s.child_count > 1 ? o.eval(s.children[1]) : iv_top();
            if (!v.top && s.child_count > 0)
            {
                Node* pat = s.children[0];
                if (pat.kind == Nk.N_PAT_IDENT || pat.kind == Nk.N_EXPR_IDENT)
                {
                    o.env_bind(pat, v);
                }
            }
            return;
        }
        case Nk.N_STMT_ASSIGN:
        case Nk.N_STMT_COMPOUND_ASSIGN:
        {
            if (s.child_count > 1) { o.wexpr(s.children[1], false); }
            if (s.child_count > 0)
            {
                Node* t = s.children[0];
                o.wexpr(t, false);
                if (t.kind == Nk.N_EXPR_IDENT)
                {
                    Iv v = s.kind == Nk.N_STMT_ASSIGN && s.child_count > 1
                        ? o.eval(s.children[1]) : iv_top();
                    if (!v.top) { o.env_bind(t.resolved != null ? t.resolved : t, v); }
                    else { o.env_kill(t.resolved != null ? t.resolved : t); }
                }
            }
            return;
        }
        default:
            for (usz i = 0; i < s.child_count; i++) { o.wexpr(s.children[i], false); }
            return;
    }
}

// Walk a BLOCK's children as statements (an expression tail included).
// NON-block bodies must go through wexpr — wblock on a bare expression
// would recurse into its children and skip the node's own site.
fn void Ovf.wblock(Ovf* o, Node* b)
{
    if (b == null) { return; }
    for (usz i = 0; i < b.child_count; i++)
    {
        Node* s = b.children[i];
        if (s == null) { continue; }
        bool stmtish = !pfront_core::is_expr(s.kind);
        if (stmtish) { o.wstmt(s); }
        else { o.wexpr(s, false); }
    }
}

fn void Ovf.wfn(Ovf* o, Node* fnode)
{
    usz saved = o.env_count;
    o.env_count = 0;
    for (usz i = 0; i < fnode.child_count; i++)
    {
        Node* c = fnode.children[i];
        if (c == null) { continue; }
        if (c.kind == Nk.N_CLAUSE)
        {
            // Clause children are FLAT: [pat1, pat2, ..., body] for
            // multi-param patterns, [pat, body] otherwise — the LAST child
            // is always the body. Pattern children are NOT expressions and
            // must not be walked as one.
            if (c.child_count == 0) { continue; }
            Node* body = c.children[c.child_count - 1];
            if (body == null) { continue; }
            if (body.kind == Nk.N_BLOCK) { o.wblock(body); }
            else if (pfront_core::is_expr(body.kind)) { o.wexpr(body, false); }
            else { o.wblock(body); }   // pattern-shaped bodies: walk children
        }
        else if (c.kind == Nk.N_BLOCK)
        {
            o.wblock(c);
        }
        // typeparam/where/type_ann/doc: nothing to walk for intervals.
    }
    o.env_count = saved;
}

fn void Ovf.run(Ovf* o, Node* prog)
{
    if (prog == null) { return; }
    for (usz i = 0; i < prog.child_count; i++)
    {
        Node* d = prog.children[i];
        if (d == null) { continue; }
        if (d.kind == Nk.N_DECL_FN) { o.wfn(d); }
        else { o.wexpr(d, false); }
    }
}
