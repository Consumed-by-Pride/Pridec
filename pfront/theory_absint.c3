// ============================================================================
// theory_absint.c3 — abstract interpretation framework (part 30)
// ----------------------------------------------------------------------------
// Every analysis so far computes one specific thing. This module supplies the
// FRAMEWORK they are all instances of, so a new analysis is a lattice plus a
// transfer function rather than another bespoke tree walk.
//
// An abstract interpretation is four things:
//
//   1. A LATTICE of abstract values, with ⊔ (join), ⊓ (meet), ⊥ and ⊤.
//   2. A TRANSFER FUNCTION mapping a statement and an input state to an
//      output state.
//   3. A FIXPOINT ITERATION over the control-flow graph.
//   4. A WIDENING operator guaranteeing termination on lattices of infinite
//      height — without it, interval analysis of `while true { x = x + 1 }`
//      never converges.
//
// Three domains are provided, each useful on its own and each demonstrating a
// different lattice shape:
//
//   * SIGN      — a tiny finite lattice; converges without widening.
//   * INTERVAL  — infinite height, so widening is mandatory. This is what
//                 drives the R (Range-Bounded) part of SP-ERM-e-SSI, and the
//                 `range(lo,hi)` attributes that make LLVM fold branches.
//   * NULLNESS  — three-valued; catches null dereference before the backend.
//
// Widening deserves a note. The standard operator jumps a bound straight to
// infinity when it grows, trading precision for termination. NARROWING then
// recovers some of that precision by re-running the transfer function on the
// stabilised result — which is why both are implemented rather than only the
// first.
// ============================================================================

module theory_absint;

import pfront_lex;
import pfront_core;
import theory_term;

alias Tk    = pfront_lex::TokenType;
alias Node  = pfront_core::PNode;
alias Nk    = pfront_core::NodeKind;
alias Arena = pfront_core::Arena;

extern fn void* malloc(usz size);
extern fn void  free(void* ptr);
extern fn int   printf(char* fmt, ...);

const usz AI_MAX_VARS     = 4096;
const usz AI_MAX_STATES   = 2048;
const usz AI_MAX_BLOCKS   = 2048;
const int AI_WIDEN_AFTER  = 3;      // iterations before widening kicks in
const int AI_MAX_ITERS    = 64;
const int AI_MAX_DEPTH    = 300;

const long AI_NEG_INF = -9223372036854775807L - 1;
const long AI_POS_INF = 9223372036854775807L;

// ════════════════════════════════════════════════════════════════════════════
// DOMAIN 1 — SIGN
// ════════════════════════════════════════════════════════════════════════════
// A five-element lattice:  ⊥ < {NEG, ZERO, POS} < ⊤
// Finite height, so the fixpoint converges without widening. Useful for
// division-by-zero and for proving an index non-negative.
enum Sign : int
{
    SIGN_BOTTOM,     // unreachable
    SIGN_NEG,
    SIGN_ZERO,
    SIGN_POS,
    SIGN_NONNEG,     // ZERO ⊔ POS
    SIGN_NONPOS,     // ZERO ⊔ NEG
    SIGN_NONZERO,    // NEG ⊔ POS
    SIGN_TOP
}

fn char* sign_name(Sign s)
{
    switch (s)
    {
        case SIGN_BOTTOM:  return "bottom";
        case SIGN_NEG:     return "negative";
        case SIGN_ZERO:    return "zero";
        case SIGN_POS:     return "positive";
        case SIGN_NONNEG:  return ">=0";
        case SIGN_NONPOS:  return "<=0";
        case SIGN_NONZERO: return "!=0";
        case SIGN_TOP:     return "any";
    }
}

fn Sign sign_of(long v)
{
    if (v < 0) { return Sign.SIGN_NEG; }
    if (v == 0) { return Sign.SIGN_ZERO; }
    return Sign.SIGN_POS;
}

fn Sign sign_join(Sign a, Sign b)
{
    if (a == b) { return a; }
    if (a == Sign.SIGN_BOTTOM) { return b; }
    if (b == Sign.SIGN_BOTTOM) { return a; }
    if (a == Sign.SIGN_TOP || b == Sign.SIGN_TOP) { return Sign.SIGN_TOP; }

    // The join of two singletons is the two-element set that contains both.
    if ((a == Sign.SIGN_ZERO && b == Sign.SIGN_POS)
     || (a == Sign.SIGN_POS && b == Sign.SIGN_ZERO)) { return Sign.SIGN_NONNEG; }
    if ((a == Sign.SIGN_ZERO && b == Sign.SIGN_NEG)
     || (a == Sign.SIGN_NEG && b == Sign.SIGN_ZERO)) { return Sign.SIGN_NONPOS; }
    if ((a == Sign.SIGN_NEG && b == Sign.SIGN_POS)
     || (a == Sign.SIGN_POS && b == Sign.SIGN_NEG)) { return Sign.SIGN_NONZERO; }

    // A singleton joined with a compatible two-element set is absorbed.
    if (a == Sign.SIGN_NONNEG && (b == Sign.SIGN_ZERO || b == Sign.SIGN_POS)) { return a; }
    if (b == Sign.SIGN_NONNEG && (a == Sign.SIGN_ZERO || a == Sign.SIGN_POS)) { return b; }
    if (a == Sign.SIGN_NONPOS && (b == Sign.SIGN_ZERO || b == Sign.SIGN_NEG)) { return a; }
    if (b == Sign.SIGN_NONPOS && (a == Sign.SIGN_ZERO || a == Sign.SIGN_NEG)) { return b; }
    if (a == Sign.SIGN_NONZERO && (b == Sign.SIGN_NEG || b == Sign.SIGN_POS)) { return a; }
    if (b == Sign.SIGN_NONZERO && (a == Sign.SIGN_NEG || a == Sign.SIGN_POS)) { return b; }
    return Sign.SIGN_TOP;
}

fn Sign sign_add(Sign a, Sign b)
{
    if (a == Sign.SIGN_BOTTOM || b == Sign.SIGN_BOTTOM) { return Sign.SIGN_BOTTOM; }
    if (a == Sign.SIGN_ZERO) { return b; }
    if (b == Sign.SIGN_ZERO) { return a; }
    // Same sign is preserved; opposite signs give no information.
    if (a == Sign.SIGN_POS && b == Sign.SIGN_POS) { return Sign.SIGN_POS; }
    if (a == Sign.SIGN_NEG && b == Sign.SIGN_NEG) { return Sign.SIGN_NEG; }
    if (a == Sign.SIGN_NONNEG && b == Sign.SIGN_NONNEG) { return Sign.SIGN_NONNEG; }
    if (a == Sign.SIGN_NONPOS && b == Sign.SIGN_NONPOS) { return Sign.SIGN_NONPOS; }
    return Sign.SIGN_TOP;
}

fn Sign sign_mul(Sign a, Sign b)
{
    if (a == Sign.SIGN_BOTTOM || b == Sign.SIGN_BOTTOM) { return Sign.SIGN_BOTTOM; }
    if (a == Sign.SIGN_ZERO || b == Sign.SIGN_ZERO) { return Sign.SIGN_ZERO; }
    if (a == Sign.SIGN_TOP || b == Sign.SIGN_TOP) { return Sign.SIGN_TOP; }
    bool a_pos = a == Sign.SIGN_POS;
    bool b_pos = b == Sign.SIGN_POS;
    bool a_neg = a == Sign.SIGN_NEG;
    bool b_neg = b == Sign.SIGN_NEG;
    if ((a_pos && b_pos) || (a_neg && b_neg)) { return Sign.SIGN_POS; }
    if ((a_pos && b_neg) || (a_neg && b_pos)) { return Sign.SIGN_NEG; }
    return Sign.SIGN_TOP;
}

fn bool sign_maybe_zero(Sign s)
{
    return s == Sign.SIGN_ZERO || s == Sign.SIGN_NONNEG
        || s == Sign.SIGN_NONPOS || s == Sign.SIGN_TOP;
}

// ════════════════════════════════════════════════════════════════════════════
// DOMAIN 2 — INTERVALS
// ════════════════════════════════════════════════════════════════════════════
// [lo, hi] with ±∞ endpoints. Infinite height, so widening is REQUIRED.
struct Interval
{
    long lo;
    long hi;
    bool is_bottom;
}

fn Interval iv_bottom()
{
    Interval i;
    i.lo = AI_POS_INF;
    i.hi = AI_NEG_INF;
    i.is_bottom = true;
    return i;
}

fn Interval iv_top()
{
    Interval i;
    i.lo = AI_NEG_INF;
    i.hi = AI_POS_INF;
    i.is_bottom = false;
    return i;
}

fn Interval iv_const(long v)
{
    Interval i;
    i.lo = v;
    i.hi = v;
    i.is_bottom = false;
    return i;
}

fn Interval iv_range(long lo, long hi)
{
    if (lo > hi) { return iv_bottom(); }
    Interval i;
    i.lo = lo;
    i.hi = hi;
    i.is_bottom = false;
    return i;
}

fn bool iv_is_top(Interval* i)
{
    return !i.is_bottom && i.lo == AI_NEG_INF && i.hi == AI_POS_INF;
}

fn bool iv_eq(Interval a, Interval b)
{
    if (a.is_bottom && b.is_bottom) { return true; }
    if (a.is_bottom != b.is_bottom) { return false; }
    return a.lo == b.lo && a.hi == b.hi;
}

fn Interval iv_join(Interval a, Interval b)
{
    if (a.is_bottom) { return b; }
    if (b.is_bottom) { return a; }
    Interval r;
    r.lo = a.lo < b.lo ? a.lo : b.lo;
    r.hi = a.hi > b.hi ? a.hi : b.hi;
    r.is_bottom = false;
    return r;
}

fn Interval iv_meet(Interval a, Interval b)
{
    if (a.is_bottom || b.is_bottom) { return iv_bottom(); }
    long lo = a.lo > b.lo ? a.lo : b.lo;
    long hi = a.hi < b.hi ? a.hi : b.hi;
    if (lo > hi) { return iv_bottom(); }
    return iv_range(lo, hi);
}

// WIDENING. When a bound grows between iterations, jump it to infinity rather
// than creeping upward forever. This is what makes `while c { x = x + 1 }`
// terminate: without it the analysis would produce [0,1], [0,2], [0,3] ...
fn Interval iv_widen(Interval old_v, Interval new_v)
{
    if (old_v.is_bottom) { return new_v; }
    if (new_v.is_bottom) { return old_v; }
    // Widening with THRESHOLDS: a bound that moved is pushed to the next
    // threshold in {-1, 0, 1} before going to infinity. Counters and
    // divisors live around zero; jumping straight to ±∞ loses `x >= 1` in
    // every Newton-style loop and turns each `n / x` into a false alarm.
    Interval r;
    r.is_bottom = false;
    if (new_v.lo < old_v.lo)
    {
        if (new_v.lo >= 1) { r.lo = 1; }
        else if (new_v.lo >= 0) { r.lo = 0; }
        else if (new_v.lo >= -1) { r.lo = -1; }
        else { r.lo = AI_NEG_INF; }
    }
    else { r.lo = old_v.lo; }
    if (new_v.hi > old_v.hi)
    {
        if (new_v.hi <= -1) { r.hi = -1; }
        else if (new_v.hi <= 0) { r.hi = 0; }
        else if (new_v.hi <= 1) { r.hi = 1; }
        else { r.hi = AI_POS_INF; }
    }
    else { r.hi = old_v.hi; }
    return r;
}

// NARROWING recovers precision after widening: an infinite bound that the
// transfer function can prove finite is pulled back in.
fn Interval iv_narrow(Interval widened, Interval computed)
{
    if (widened.is_bottom) { return computed; }
    if (computed.is_bottom) { return widened; }
    Interval r;
    r.is_bottom = false;
    r.lo = widened.lo == AI_NEG_INF ? computed.lo : widened.lo;
    r.hi = widened.hi == AI_POS_INF ? computed.hi : widened.hi;
    return r;
}

// Saturating arithmetic on bounds: overflow means "no information".
fn long sat_add(long a, long b)
{
    if (a == AI_NEG_INF || b == AI_NEG_INF) { return AI_NEG_INF; }
    if (a == AI_POS_INF || b == AI_POS_INF) { return AI_POS_INF; }
    if (b > 0 && a > AI_POS_INF - b) { return AI_POS_INF; }
    if (b < 0 && a < AI_NEG_INF - b) { return AI_NEG_INF; }
    return a + b;
}

fn long sat_mul(long a, long b)
{
    if (a == 0 || b == 0) { return 0; }
    if (a == AI_NEG_INF || a == AI_POS_INF || b == AI_NEG_INF || b == AI_POS_INF)
    {
        bool neg = (a < 0) != (b < 0);
        return neg ? AI_NEG_INF : AI_POS_INF;
    }
    long r = a * b;
    if (r / b != a) { return (a < 0) != (b < 0) ? AI_NEG_INF : AI_POS_INF; }
    return r;
}

fn Interval iv_add(Interval a, Interval b)
{
    if (a.is_bottom || b.is_bottom) { return iv_bottom(); }
    return iv_range(sat_add(a.lo, b.lo), sat_add(a.hi, b.hi));
}

// Negation must not wrap: -AI_NEG_INF is AI_NEG_INF again in two's
// complement, which turned `top - top` into the point [-∞, -∞].
fn long sat_neg(long a)
{
    if (a == AI_NEG_INF) { return AI_POS_INF; }
    if (a == AI_POS_INF) { return AI_NEG_INF; }
    return -a;
}

fn Interval iv_sub(Interval a, Interval b)
{
    if (a.is_bottom || b.is_bottom) { return iv_bottom(); }
    return iv_range(sat_add(a.lo, sat_neg(b.hi)), sat_add(a.hi, sat_neg(b.lo)));
}

// Multiplication must consider all four endpoint products: with negative
// operands the extremes need not come from matching endpoints.
fn Interval iv_mul(Interval a, Interval b)
{
    if (a.is_bottom || b.is_bottom) { return iv_bottom(); }
    long p1 = sat_mul(a.lo, b.lo);
    long p2 = sat_mul(a.lo, b.hi);
    long p3 = sat_mul(a.hi, b.lo);
    long p4 = sat_mul(a.hi, b.hi);
    long lo = p1;
    if (p2 < lo) { lo = p2; }
    if (p3 < lo) { lo = p3; }
    if (p4 < lo) { lo = p4; }
    long hi = p1;
    if (p2 > hi) { hi = p2; }
    if (p3 > hi) { hi = p3; }
    if (p4 > hi) { hi = p4; }
    return iv_range(lo, hi);
}

// ±∞ divided by anything finite is still ±∞; a finite quotient here would
// masquerade as evidence in the range checks.
fn long sat_div(long a, long b)
{
    if (b == 0) { return 0; }
    if (a == AI_NEG_INF || a == AI_POS_INF)
    {
        if (b == AI_NEG_INF || b == AI_POS_INF) { return 0; }   // ∞/∞: unknown magnitude, keep it in range
        return ((a < 0) != (b < 0)) ? AI_NEG_INF : AI_POS_INF;
    }
    if (b == AI_NEG_INF || b == AI_POS_INF) { return 0; }
    if (a == AI_NEG_INF + 1 && b == -1) { return AI_POS_INF; }
    return a / b;
}

fn Interval iv_div(Interval a, Interval b, bool* div_by_zero)
{
    if (a.is_bottom || b.is_bottom) { return iv_bottom(); }
    // A divisor interval spanning zero may divide by zero.
    if (b.lo <= 0 && b.hi >= 0) { *div_by_zero = true; return iv_top(); }
    long p1 = sat_div(a.lo, b.lo);
    long p2 = sat_div(a.lo, b.hi);
    long p3 = sat_div(a.hi, b.lo);
    long p4 = sat_div(a.hi, b.hi);
    long lo = p1;
    if (p2 < lo) { lo = p2; }
    if (p3 < lo) { lo = p3; }
    if (p4 < lo) { lo = p4; }
    long hi = p1;
    if (p2 > hi) { hi = p2; }
    if (p3 > hi) { hi = p3; }
    if (p4 > hi) { hi = p4; }
    return iv_range(lo, hi);
}

// Does this interval fit in a machine integer of the given width?
fn bool iv_fits(Interval* i, int bits, bool is_signed)
{
    if (i.is_bottom) { return true; }
    if (bits >= 64) { return true; }
    long lo = 0;
    long hi = 0;
    if (is_signed)
    {
        hi = ((long)1 << (long)(bits - 1)) - 1;
        lo = -hi - 1;
    }
    else
    {
        lo = 0;
        hi = ((long)1 << (long)bits) - 1;
    }
    // An infinite endpoint means "nothing known", not "out of range": only a
    // FINITE endpoint outside the target is evidence that a value does not fit.
    bool lo_bad = i.lo != AI_NEG_INF && i.lo < lo;
    bool hi_bad = i.hi != AI_POS_INF && i.hi > hi;
    return !lo_bad && !hi_bad;
}

fn void iv_print(Interval* i)
{
    if (i.is_bottom) { printf("[bottom]"); return; }
    if (i.lo == AI_NEG_INF) { printf("[-inf,"); } else { printf("[%lld,", i.lo); }
    if (i.hi == AI_POS_INF) { printf("+inf]"); } else { printf("%lld]", i.hi); }
}

// ════════════════════════════════════════════════════════════════════════════
// DOMAIN 3 — NULLNESS
// ════════════════════════════════════════════════════════════════════════════
enum Nullness : int
{
    NN_BOTTOM,
    NN_NULL,
    NN_NONNULL,
    NN_MAYBE
}

fn Nullness nn_join(Nullness a, Nullness b)
{
    if (a == b) { return a; }
    if (a == Nullness.NN_BOTTOM) { return b; }
    if (b == Nullness.NN_BOTTOM) { return a; }
    return Nullness.NN_MAYBE;
}

fn char* nn_name(Nullness n)
{
    switch (n)
    {
        case NN_BOTTOM:  return "unreachable";
        case NN_NULL:    return "null";
        case NN_NONNULL: return "non-null";
        case NN_MAYBE:   return "maybe-null";
    }
}

// ════════════════════════════════════════════════════════════════════════════
// ABSTRACT STATE
// ════════════════════════════════════════════════════════════════════════════
// One entry per tracked variable, carrying all three domains at once. Running
// them together costs little and lets a transfer function consult one domain
// while updating another — division-by-zero uses sign, bounds use intervals.
struct VarState
{
    Node*    binder;
    uint     name_id;
    Sign     sign;
    Interval interval;
    Nullness nullness;
    bool     live;
}

// Direct-mapped lookup cache in front of `vars`.
//
// An AbstractState is COPIED BY VALUE at every control-flow join
// (`*dst = *src`), so a full hash table here would make every join
// proportional to the table size rather than the variable count -- the cure
// would be worse than the disease. A small direct-mapped cache keeps the
// copy cheap while removing the quadratic term from the common case, which
// is a repeated lookup of the same handful of variables inside a loop body.
//
// On a miss it falls back to the linear scan and fills the slot, so the
// result is always correct; the cache only changes how long it takes.
const usz AI_CACHE = 256;

struct AbstractState
{
    VarState[AI_MAX_VARS] vars;
    Node*[AI_CACHE]       cache_key;
    int[AI_CACHE]         cache_val;
    usz                   count;
    bool                  reachable;
}

fn usz ai_cache_slot(Node* binder)
{
    ulong x = (ulong)(usz)(void*)binder;
    x = x ^ (x >> 30);
    x = x * 0xbf58476d1ce4e5b9UL;
    x = x ^ (x >> 29);
    return (usz)x & (AI_CACHE - 1);
}

fn void AbstractState.init(AbstractState* s)
{
    s.count = 0;
    s.reachable = true;
    for (usz i = 0; i < AI_CACHE; i++) { s.cache_key[i] = null; s.cache_val[i] = -1; }
}

fn int AbstractState.find(AbstractState* s, Node* binder)
{
    usz slot = ai_cache_slot(binder);
    if (s.cache_key[slot] == binder)
    {
        int v = s.cache_val[slot];
        // Validate: a state copy may have brought a stale slot with it.
        if (v >= 0 && (usz)v < s.count && s.vars[v].binder == binder) { return v; }
    }
    for (usz i = 0; i < s.count; i++)
    {
        if (s.vars[i].binder == binder)
        {
            s.cache_key[slot] = binder;
            s.cache_val[slot] = (int)i;
            return (int)i;
        }
    }
    return -1;
}

fn int AbstractState.declare(AbstractState* s, Node* binder, uint name)
{
    int e = s.find(binder);
    if (e >= 0) { return e; }
    if (s.count >= AI_MAX_VARS) { return -1; }
    int id = (int)s.count;
    s.count = s.count + 1;
    usz slot = ai_cache_slot(binder);
    s.cache_key[slot] = binder;
    s.cache_val[slot] = id;
    VarState* v = &s.vars[id];
    v.binder = binder;
    v.name_id = name;
    v.sign = Sign.SIGN_TOP;
    v.interval = iv_top();
    v.nullness = Nullness.NN_MAYBE;
    v.live = true;
    return id;
}

fn void AbstractState.set_interval(AbstractState* s, Node* binder, Interval iv)
{
    int i = s.find(binder);
    if (i < 0) { return; }
    s.vars[i].interval = iv;
    // Keep the sign domain consistent with the interval: they must not
    // disagree, or two analyses reading the same state draw opposite
    // conclusions.
    if (iv.is_bottom) { s.vars[i].sign = Sign.SIGN_BOTTOM; }
    else if (iv.lo > 0) { s.vars[i].sign = Sign.SIGN_POS; }
    else if (iv.hi < 0) { s.vars[i].sign = Sign.SIGN_NEG; }
    else if (iv.lo == 0 && iv.hi == 0) { s.vars[i].sign = Sign.SIGN_ZERO; }
    else if (iv.lo >= 0) { s.vars[i].sign = Sign.SIGN_NONNEG; }
    else if (iv.hi <= 0) { s.vars[i].sign = Sign.SIGN_NONPOS; }
    else { s.vars[i].sign = Sign.SIGN_TOP; }
}

fn Interval AbstractState.get_interval(AbstractState* s, Node* binder)
{
    int i = s.find(binder);
    if (i < 0) { return iv_top(); }
    return s.vars[i].interval;
}

// JOIN two states at a control-flow merge.
fn void AbstractState.join(AbstractState* dst, AbstractState* src)
{
    if (!src.reachable) { return; }
    if (!dst.reachable) { pfront_core::memcpy((void*)dst, (void*)src, AbstractState::size); return; }
    for (usz i = 0; i < src.count; i++)
    {
        VarState* sv = &src.vars[i];
        int d = dst.find(sv.binder);
        if (d < 0)
        {
            d = dst.declare(sv.binder, sv.name_id);
            if (d < 0) { continue; }
            dst.vars[d] = *sv;
            continue;
        }
        VarState* dv = &dst.vars[d];
        dv.sign = sign_join(dv.sign, sv.sign);
        dv.interval = iv_join(dv.interval, sv.interval);
        dv.nullness = nn_join(dv.nullness, sv.nullness);
    }
}

// WIDEN this state against a previous iteration's.
fn bool AbstractState.widen(AbstractState* dst, AbstractState* prev)
{
    bool changed = false;
    for (usz i = 0; i < dst.count; i++)
    {
        VarState* dv = &dst.vars[i];
        int p = prev.find(dv.binder);
        if (p < 0) { continue; }
        Interval w = iv_widen(prev.vars[p].interval, dv.interval);
        if (!iv_eq(w, dv.interval)) { changed = true; }
        dv.interval = w;
    }
    return changed;
}

fn bool AbstractState.equals(AbstractState* a, AbstractState* b)
{
    if (a.count != b.count) { return false; }
    if (a.reachable != b.reachable) { return false; }
    for (usz i = 0; i < a.count; i++)
    {
        int j = b.find(a.vars[i].binder);
        if (j < 0) { return false; }
        if (!iv_eq(a.vars[i].interval, b.vars[j].interval)) { return false; }
        if (a.vars[i].sign != b.vars[j].sign) { return false; }
        if (a.vars[i].nullness != b.vars[j].nullness) { return false; }
    }
    return true;
}

// ════════════════════════════════════════════════════════════════════════════
// THE INTERPRETER
// ════════════════════════════════════════════════════════════════════════════
struct AbstractInterpreter
{
    AbstractState  state;
    AbstractState* scratch;
    Arena*                 arena;
    pfront_core::DiagBag*  diags;
    pfront_core::Interner* interner;
    char*                  file;

    usz vars_tracked;
    usz transfers;
    usz joins;
    usz widenings;
    usz narrowings;
    int iterations;

    // Findings, which is the point of running any of this.
    usz div_by_zero;
    usz overflow_risk;
    usz null_derefs;
    usz bounds_provable;      // indices proven in range
    usz bounds_always_bad;    // indices outside the array on every path
    usz branches_decided;     // conditions with a known outcome
    bool strict;
    // Loop bookkeeping: states that `break`/`continue` out of the innermost
    // loop, and a flag that silences "always true/false" while iterating —
    // a verdict from iteration 1 is not a verdict about the loop.
    AbstractState* brk;
    AbstractState* cont;
    int            quiet_decided;
    // Loop bodies are re-evaluated to a fixpoint; a finding is reported once.
    Node*[AI_REPORTED] reported_node;
    int[AI_REPORTED]   reported_code;
    usz                reported_count;
}
const usz AI_REPORTED = 512;

fn bool AbstractInterpreter.first_report(AbstractInterpreter* ai, Node* at, int code)
{
    for (usz i = 0; i < ai.reported_count; i++)
    {
        if (ai.reported_node[i] == at && ai.reported_code[i] == code) { return false; }
    }
    if (ai.reported_count < AI_REPORTED)
    {
        ai.reported_node[ai.reported_count] = at;
        ai.reported_code[ai.reported_count] = code;
        ai.reported_count = ai.reported_count + 1;
    }
    return true;
}

fn bool AbstractInterpreter.init(AbstractInterpreter* ai, Arena* a,
                                 pfront_core::DiagBag* d,
                                 pfront_core::Interner* it, char* file)
{
    ai.state.init();
    ai.scratch = (AbstractState*)malloc(AbstractState::size);
    if (ai.scratch == null) { return false; }
    ai.scratch.init();
    ai.arena = a;
    ai.diags = d;
    ai.interner = it;
    ai.file = file;
    ai.reported_count = 0;
    ai.brk = null;
    ai.cont = null;
    ai.quiet_decided = 0;
    ai.vars_tracked = 0;
    ai.transfers = 0;
    ai.joins = 0;
    ai.widenings = 0;
    ai.narrowings = 0;
    ai.iterations = 0;
    ai.div_by_zero = 0;
    ai.overflow_risk = 0;
    ai.null_derefs = 0;
    ai.bounds_provable = 0;
    ai.bounds_always_bad = 0;
    ai.branches_decided = 0;
    ai.strict = false;
    return true;
}

fn void AbstractInterpreter.destroy(AbstractInterpreter* ai)
{
    if (ai.scratch != null) { free((void*)ai.scratch); ai.scratch = null; }
}

// Evaluate an expression in the abstract domain.
// The interval may straddle zero while the sign domain still excludes it.
fn bool AbstractInterpreter.divisor_known_nonzero(AbstractInterpreter* ai, Node* d)
{
    /*
     Look through a CAST before asking whether the divisor is known nonzero.

     This used to require N_EXPR_IDENT, so `a / (b as f64)` was not recognised
     even when the branch had already established `b != 0`: the facts were about
     `b`, the divisor node was the cast, and the two never met. The result was a
     W4130 "divisor may be zero" on the guard-protected branch of

         if b == 0i64 then 0.0 else (a as f64) / (b as f64)

     while the identical `a / b` (no cast) was correctly silent. A cast does not
     change the value, so the fact transfers; keep unwrapping through nested
     casts, then consult the same sign state as before.
    */
    while (d != null && d.kind == Nk.N_EXPR_CAST && d.child_count > 0) { d = d.child(0); }
    if (d == null || d.kind != Nk.N_EXPR_IDENT || d.resolved == null) { return false; }
    int vi = ai.state.find(d.resolved);
    if (vi < 0) { return false; }
    return !sign_maybe_zero(ai.state.vars[vi].sign);
}

/*
 Why an unknown divisor is silent.

 The abstract interpreter can only speak about a divisor it actually knows
 something about. `let d = 0` gives [0,0]; a guard `if d == 0 then 0 else a/d`
 gives "not zero" on the else edge. For a divisor it never learned anything
 about -- a plain parameter, a struct field, the result of a call -- the
 interval is TOP, and "may be zero" is not a finding, it is a restatement of
 "I do not know". Emitting W4130 there flags every `a % b` ever written and
 teaches the reader to ignore the lint, which is how the real one (case 40:
 the divisor is *proved* [0,0]) gets missed.

 The same reasoning applies to `d % 2` in a primality test: a divisor that is
 a nonzero literal cannot be zero, and requiring the guard `d != 0` before
 every `n % 2` would be noise, not rigour. Division by a literal zero is
 caught separately (const evaluation, tests/pfront/11_const_divzero).

 So: report only when the analysis has an opinion.
*/
// Only literal array indices are currently certified. Interval results inside
// loops are provisional, and a flag set on an early iteration survives later
// widening. Restrict the code-generation fact to path-independent proofs until
// the analysis can certify the final invariant (including nested loops).
fn void AbstractInterpreter.certify_literal_index(AbstractInterpreter* ai, Node* e)
{
    if (e == null || e.kind != Nk.N_EXPR_INDEX || e.child_count < 2) { return; }
    Node* base = e.child(0); Node* idx = e.child(1);
    if (base == null || idx == null || idx.kind != Nk.N_EXPR_INT) { return; }
    Node* ty = base.type_ann;
    if (ty == null && base.resolved != null) { ty = base.resolved.type_ann; }
    if (ty == null || ty.kind != Nk.N_TY_ARRAY || ty.child_count < 2) { return; }
    Node* len = ty.child(1);
    if (len == null || len.kind != Nk.N_EXPR_INT) { return; }
    long i = (long)idx.p.ival; long n = (long)len.p.ival;
    if (i >= 0 && i < n) { e.flags = e.flags | pfront_core::NF_BOUNDS_PROVEN; }
}

fn Interval AbstractInterpreter.eval(AbstractInterpreter* ai, Node* e, int depth)
{
    if (e == null || depth > AI_MAX_DEPTH) { return iv_top(); }
    ai.transfers = ai.transfers + 1;

    switch (e.kind)
    {
        case N_EXPR_INDEX:
            ai.certify_literal_index(e);
            // Find proofs in nested indexing expressions too; their results are
            // unknown as intervals even when the access itself is safe.
            ai.eval(e.child(0), depth + 1);
            ai.eval(e.child(1), depth + 1);
            return iv_top();
        case N_EXPR_INT:
            return iv_const((long)e.p.ival);
        case N_EXPR_BOOL:
            return iv_range(0, 1);
        case N_EXPR_CHAR:
            return iv_range(0, 255);

        case N_EXPR_IDENT:
        {
            if (e.resolved == null) { return iv_top(); }
            return ai.state.get_interval(e.resolved);
        }

        case N_EXPR_UNARY:
        {
            Interval a = ai.eval(e.child(0), depth + 1);
            Tk op = (Tk)e.p.op;
            if (op == Tk.TOKEN_MINUS)
            {
                if (a.is_bottom) { return a; }
                return iv_range(sat_neg(a.hi), sat_neg(a.lo));
            }
            if (op == Tk.TOKEN_BANG || op == Tk.TOKEN_KW_NOT) { return iv_range(0, 1); }
            return iv_top();
        }

        case N_EXPR_BINARY:
        {
            Interval a = ai.eval(e.child(0), depth + 1);
            Interval b = ai.eval(e.child(1), depth + 1);
            Tk op = (Tk)e.p.op;
            switch (op)
            {
                case TOKEN_PLUS:  return iv_add(a, b);
                case TOKEN_MINUS: return iv_sub(a, b);
                case TOKEN_STAR:  return iv_mul(a, b);
                case TOKEN_SLASH:
                {
                    bool dz = false;
                    Interval r = iv_div(a, b, &dz);
                    if (dz && ai.divisor_known_nonzero(e.child(1))) { dz = false; }
                    if (dz && iv_is_top(&b)) { dz = false; }
                    if (dz && ai.first_report(e, 4130))
                    {
                        ai.div_by_zero = ai.div_by_zero + 1;
                        ai.diags.warn(pfront_core::Phase.PH_RESOLVE, 4130,
                                      e.line, e.col,
                                      "divisor may be zero on some path", ai.file);
                    }
                    return r;
                }
                case TOKEN_PERCENT:
                {
                    bool dz = false;
                    iv_div(a, b, &dz);
                    if (dz && ai.divisor_known_nonzero(e.child(1))) { dz = false; }
                    if (dz && iv_is_top(&b)) { dz = false; }
                    if (dz && ai.first_report(e, 4130))
                    {
                        ai.div_by_zero = ai.div_by_zero + 1;
                        ai.diags.warn(pfront_core::Phase.PH_RESOLVE, 4130,
                                      e.line, e.col,
                                      "modulus may be zero on some path", ai.file);
                    }
                    if (b.is_bottom || b.lo <= 0) { return iv_top(); }
                    return iv_range(0, b.hi - 1);
                }
                // Comparisons yield a boolean, but their OUTCOME may be known.
                case TOKEN_LT:
                {
                    if (!a.is_bottom && !b.is_bottom)
                    {
                        if (a.hi < b.lo) { ai.branches_decided = ai.branches_decided + 1; return iv_const(1); }
                        if (a.lo >= b.hi) { ai.branches_decided = ai.branches_decided + 1; return iv_const(0); }
                    }
                    return iv_range(0, 1);
                }
                case TOKEN_GT:
                {
                    if (!a.is_bottom && !b.is_bottom)
                    {
                        if (a.lo > b.hi) { ai.branches_decided = ai.branches_decided + 1; return iv_const(1); }
                        if (a.hi <= b.lo) { ai.branches_decided = ai.branches_decided + 1; return iv_const(0); }
                    }
                    return iv_range(0, 1);
                }
                case TOKEN_EQEQ:
                {
                    // Disjoint intervals can never be equal.
                    if (!a.is_bottom && !b.is_bottom && (a.hi < b.lo || b.hi < a.lo))
                    {
                        ai.branches_decided = ai.branches_decided + 1;
                        return iv_const(0);
                    }
                    return iv_range(0, 1);
                }
                default:
                    return iv_top();
            }
        }

        case N_EXPR_CAST:
        {
            Interval a = ai.eval(e.child(0), depth + 1);
            // A cast to a narrower type may truncate: report when the source
            // range provably does not fit.
            if (e.type_ann != null && e.type_ann.kind == Nk.N_TY_NAME)
            {
                char* s = e.type_ann.p.sptr;
                usz n = e.type_ann.p.slen;
                if (s != null && n >= 2 && (s[0] == 'i' || s[0] == 'u'))
                {
                    int bits = 0;
                    for (usz k = 1; k < n; k++)
                    {
                        if (s[k] < '0' || s[k] > '9') { bits = 0; break; }
                        bits = bits * 10 + (int)(s[k] - '0');
                    }
                    if (bits > 0 && !iv_fits(&a, bits, s[0] == 'i') && ai.first_report(e, 4131))
                    {
                        ai.overflow_risk = ai.overflow_risk + 1;
                        ai.diags.warn(pfront_core::Phase.PH_RESOLVE, 4131,
                                      e.line, e.col,
                                      "value may not fit in the target type",
                                      ai.file);
                    }
                }
            }
            return a;
        }

        case N_EXPR_FLOAT:
            // Intervals are integer-only: a float literal is an unknown
            // numeric value, represented as the top interval.
            return iv_top();

        case N_EXPR_STRING:
        case N_EXPR_UNIT:
            // Non-numeric values carry no interval information.
            return iv_top();

        case N_EXPR_IF:
        {
            // Branch narrowing: when the condition is a known constant, only
            // the taken branch is evaluated and its interval returned. The
            // other branch is not walked at all -- it cannot execute, so
            // analyzing it would produce warnings about code that never runs.
            Interval c = ai.eval(e.child(0), depth + 1);
            if (!c.is_bottom && c.lo == c.hi && c.lo != 0)
            {
                ai.branches_decided = ai.branches_decided + 1;
                return ai.eval(e.child(1), depth + 1);
            }
            if (!c.is_bottom && c.lo == c.hi && c.lo == 0)
            {
                ai.branches_decided = ai.branches_decided + 1;
                if (e.child_count >= 3) { return ai.eval(e.child(2), depth + 1); }
                return iv_top();
            }
            // Unknown condition: the branches are mutually exclusive, so
            // walking both would over-approximate and flag division-by-zero
            // in code that the other branch prevents from running. Stay
            // conservative: the condition is evaluated (for its own side
            // effects), the result is the top interval, and the branches are
            // left to the statement-level transfer pass, which handles the
            // merge correctly under path sensitivity.
            return iv_top();
        }

        case N_EXPR_TUPLE:
        {
            // A tuple's interval is the join of its elements.
            Interval r = iv_top();
            for (usz i = 0; i < e.child_count; i++)
            {
                Interval el = ai.eval(e.children[i], depth + 1);
                r = iv_join(r, el);
            }
            return r;
        }

        case N_EXPR_QUOTE:
        case N_EXPR_REIFY:
        case N_EXPR_RUNTIME:
        {
            // A quotation (or its reify/runtime duals) produces a CODE VALUE
            // (box τ), not a numeric value. The abstract interpreter has no
            // interval for a code value, so it is the top interval. The
            // operand is still walked so any side effects in the quoted
            // fragment are accounted for.
            for (usz i = 0; i < e.child_count; i++)
            {
                ai.eval(e.children[i], depth + 1);
            }
            return iv_top();
        }

        case N_EXPR_EVAL:
        case N_EXPR_UNBOX:
        case N_EXPR_SPLICE:
        case N_EXPR_COMPTIME:
        {
            // Modal elimination: eval, unbox, splice and comptime each
            // consume a code value and produce the value the code evaluates
            // to. The abstract interpreter cannot fold a quoted code value
            // (that is the CTFE evaluator's job), so the result is the top
            // interval. The operand is walked for side effects. This is
            // sound: top is the least informative interval.
            for (usz i = 0; i < e.child_count; i++)
            {
                ai.eval(e.children[i], depth + 1);
            }
            return iv_top();
        }

        case N_EXPR_CALL:
        {
            // Calls are not inlined by the abstract interpreter: the result
            // interval is unknown. Arguments are walked so their side
            // effects (and any division-by-zero findings) are still found.
            for (usz i = 1; i < e.child_count; i++)
            {
                ai.eval(e.children[i], depth + 1);
            }
            return iv_top();
        }

        case N_EXPR_LAMBDA:
        case N_EXPR_MATCH:
        case N_BLOCK:
        {
            // Lambdas, match arms and blocks are walked for side effects.
            // Their value (a function, a branch result, or a block tail) is
            // not an interval the interpreter tracks, so the result is top.
            for (usz i = 0; i < e.child_count; i++)
            {
                ai.eval(e.children[i], depth + 1);
            }
            return iv_top();
        }

        default:
            return iv_top();
    }
}


// ── Branch narrowing ────────────────────────────────────────────────────────
// Refine the state under `cond == polarity`. Handles `x rel e`, `e rel x`,
// `!c`, and the short-circuit connectives in the polarity where they are a
// conjunction. Anything else leaves the state as it is, which is sound.
fn bool ai_has_break(Node* n, int depth)
{
    if (n == null || depth > AI_MAX_DEPTH) { return false; }
    if (n.kind == Nk.N_STMT_BREAK) { return true; }
    if (n.kind == Nk.N_EXPR_WHILE || n.kind == Nk.N_EXPR_FOR || n.kind == Nk.N_EXPR_LOOP
     || n.kind == Nk.N_DECL_FN || n.kind == Nk.N_EXPR_LAMBDA) { return false; }
    for (usz i = 0; i < n.child_count; i++) { if (ai_has_break(n.children[i], depth + 1)) { return true; } }
    return false;
}

fn Tk ai_flip(Tk op)
{
    switch (op)
    {
        case TOKEN_LT: return Tk.TOKEN_GT;
        case TOKEN_GT: return Tk.TOKEN_LT;
        case TOKEN_LTEQ: return Tk.TOKEN_GTEQ;
        case TOKEN_GTEQ: return Tk.TOKEN_LTEQ;
        default: return op;
    }
}

fn Tk ai_negate(Tk op)
{
    switch (op)
    {
        case TOKEN_LT: return Tk.TOKEN_GTEQ;
        case TOKEN_GT: return Tk.TOKEN_LTEQ;
        case TOKEN_LTEQ: return Tk.TOKEN_GT;
        case TOKEN_GTEQ: return Tk.TOKEN_LT;
        case TOKEN_EQEQ: return Tk.TOKEN_NEQ;
        case TOKEN_NEQ: return Tk.TOKEN_EQEQ;
        case TOKEN_NEQ_UNI: return Tk.TOKEN_EQEQ;
        default: return op;
    }
}

fn void AbstractInterpreter.assume_var(AbstractInterpreter* ai, Node* ident, Tk rel, Interval other)
{
    if (ident == null || ident.kind != Nk.N_EXPR_IDENT || ident.resolved == null || other.is_bottom) { return; }
    Interval cur = ai.state.get_interval(ident.resolved);
    Interval bound;
    switch (rel)
    {
        case TOKEN_LT:   bound = iv_range(AI_NEG_INF, other.hi == AI_POS_INF ? AI_POS_INF : other.hi - 1);
        case TOKEN_LTEQ: bound = iv_range(AI_NEG_INF, other.hi);
        case TOKEN_GT:   bound = iv_range(other.lo == AI_NEG_INF ? AI_NEG_INF : other.lo + 1, AI_POS_INF);
        case TOKEN_GTEQ: bound = iv_range(other.lo, AI_POS_INF);
        case TOKEN_EQEQ: bound = other;
        case TOKEN_NEQ:
        case TOKEN_NEQ_UNI:
        {
            // Only an endpoint exclusion can be expressed in intervals; but
            // `!= 0` is exactly what the SIGN domain is for.
            if (other.lo != other.hi || cur.is_bottom) { return; }
            if (cur.lo == other.lo && cur.hi == other.lo) { ai.state.reachable = false; return; }
            if (other.lo == 0)
            {
                int vi = ai.state.declare(ident.resolved, ident.name_id);
                if (vi >= 0)
                {
                    Sign sg = ai.state.vars[vi].sign;
                    if (sg == Sign.SIGN_TOP || sg == Sign.SIGN_NONZERO) { ai.state.vars[vi].sign = Sign.SIGN_NONZERO; }
                    else if (sg == Sign.SIGN_NONNEG) { ai.state.vars[vi].sign = Sign.SIGN_POS; }
                    else if (sg == Sign.SIGN_NONPOS) { ai.state.vars[vi].sign = Sign.SIGN_NEG; }
                    else if (sg == Sign.SIGN_ZERO) { ai.state.reachable = false; return; }
                    ai.narrowings = ai.narrowings + 1;
                }
            }
            if (cur.lo == other.lo) { bound = iv_range(cur.lo + 1, cur.hi); }
            else if (cur.hi == other.lo) { bound = iv_range(cur.lo, cur.hi - 1); }
            else { return; }
        }
        default: return;
    }
    Interval m = iv_meet(cur, bound);
    if (m.is_bottom) { ai.state.reachable = false; return; }
    if (!iv_eq(m, cur))
    {
        ai.state.declare(ident.resolved, ident.name_id);
        ai.state.set_interval(ident.resolved, m);
        ai.narrowings = ai.narrowings + 1;
    }
}

fn void AbstractInterpreter.assume(AbstractInterpreter* ai, Node* cond, bool polarity, int depth)
{
    if (cond == null || depth > AI_MAX_DEPTH || !ai.state.reachable) { return; }
    switch (cond.kind)
    {
        case N_EXPR_UNARY:
        {
            Tk op = (Tk)cond.p.op;
            if (op == Tk.TOKEN_BANG || op == Tk.TOKEN_KW_NOT) { ai.assume(cond.child(0), !polarity, depth + 1); }
            return;
        }
        case N_EXPR_TUPLE:
            if (cond.child_count == 1) { ai.assume(cond.child(0), polarity, depth + 1); }
            return;
        case N_EXPR_BINARY:
        {
            Tk op = (Tk)cond.p.op;
            bool is_and = op == Tk.TOKEN_AMPAMP || op == Tk.TOKEN_KW_AND;
            bool is_or = op == Tk.TOKEN_PIPEPIPE || op == Tk.TOKEN_KW_OR;
            if (is_and || is_or)
            {
                // `a && b` true, or `a || b` false, is a conjunction.
                if (is_and == polarity)
                {
                    ai.assume(cond.child(0), polarity, depth + 1);
                    ai.assume(cond.child(1), polarity, depth + 1);
                }
                return;
            }
            if (op != Tk.TOKEN_LT && op != Tk.TOKEN_GT && op != Tk.TOKEN_LTEQ && op != Tk.TOKEN_GTEQ
             && op != Tk.TOKEN_EQEQ && op != Tk.TOKEN_NEQ && op != Tk.TOKEN_NEQ_UNI) { return; }
            if (!polarity) { op = ai_negate(op); }
            Node* l = cond.child(0);
            Node* r = cond.child(1);
            if (l != null && l.kind == Nk.N_EXPR_IDENT) { ai.assume_var(l, op, ai.eval(r, depth + 1)); }
            if (r != null && r.kind == Nk.N_EXPR_IDENT) { ai.assume_var(r, ai_flip(op), ai.eval(l, depth + 1)); }
            return;
        }
        default: return;
    }
}

// Apply the effect of a statement to the state.
fn void AbstractInterpreter.transfer(AbstractInterpreter* ai, Node* s, int depth)
{
    if (s == null || depth > AI_MAX_DEPTH) { return; }
    if (!ai.state.reachable) { return; }

    switch (s.kind)
    {
        case N_STMT_RETURN:
        case N_STMT_BREAK:
        case N_STMT_CONTINUE:
        {
            for (usz i = 0; i < s.child_count; i++) { ai.eval(s.children[i], depth + 1); }
            if (s.kind == Nk.N_STMT_BREAK && ai.brk != null) { ai.brk.join(&ai.state); }
            if (s.kind == Nk.N_STMT_CONTINUE && ai.cont != null) { ai.cont.join(&ai.state); }
            ai.state.reachable = false;
            return;
        }
        case N_DECL_LET:
        {
            Interval iv = iv_top();
            for (usz i = 1; i < s.child_count; i++)
            {
                Node* c = s.children[i];
                if (c == null || pfront_core::is_pattern(c.kind)) { continue; }
                iv = ai.eval(c, depth + 1);
            }
            Node* pat = s.child(0);
            if (pat != null && pat.kind == Nk.N_PAT_IDENT)
            {
                ai.state.declare(pat, pat.name_id);
                ai.state.set_interval(pat, iv);
                ai.vars_tracked = ai.vars_tracked + 1;
            }
            return;
        }

        case N_STMT_ASSIGN:
        {
            Interval iv = ai.eval(s.child(1), depth + 1);
            Node* lhs = s.child(0);
            if (lhs != null && lhs.kind == Nk.N_EXPR_IDENT && lhs.resolved != null)
            {
                ai.state.declare(lhs.resolved, lhs.name_id);
                ai.state.set_interval(lhs.resolved, iv);
            }
            return;
        }

        case N_EXPR_INDEX:
        {
            // Interval bounds remain advisory; only the path-independent
            // literal certificate below may authorize check elision.
            ai.certify_literal_index(s);
            Interval idx = ai.eval(s.child(1), depth + 1);
            Node* base = s.child(0);
            if (base != null && base.type_ann != null
                && base.type_ann.kind == Nk.N_TY_ARRAY)
            {
                Node* len = base.type_ann.child(1);
                if (len != null && len.p.ival > 0)
                {
                    long n = (long)len.p.ival;
                    if (!idx.is_bottom && idx.lo >= 0 && idx.hi < n)
                    {
                        ai.bounds_provable = ai.bounds_provable + 1;
                    }
                    else if (!idx.is_bottom && (idx.hi < 0 || idx.lo >= n))
                    {
                        // Pride does not reject this. The fact is recorded so
                        // the optimizer can mark the path unreachable and let
                        // the back end trap; the developer is trusted.
                        ai.bounds_always_bad = ai.bounds_always_bad + 1;
                        s.flags = s.flags | pfront_core::NF_ERROR;
                        ai.diags.advisory(pfront_core::Phase.PH_RESOLVE, 3360,
                                          s.line, s.col,
                                          "index is outside the array on every path",
                                          ai.file);
                    }
                }
            }
            for (usz i = 0; i < s.child_count; i++) { ai.transfer(s.children[i], depth + 1); }
            return;
        }

        case N_EXPR_IF:
        {
            Node* cond = s.child(0);
            Interval c = ai.eval(cond, depth + 1);
            // A condition with a known value makes one branch dead.
            bool known_true = !c.is_bottom && c.lo == 1 && c.hi == 1;
            bool known_false = !c.is_bottom && c.lo == 0 && c.hi == 0;
            if ((known_true || known_false) && ai.quiet_decided == 0 && ai.first_report(s, 4132))
            {
                ai.branches_decided = ai.branches_decided + 1;
                ai.diags.add(pfront_core::Severity.SEV_NOTE,
                             pfront_core::Phase.PH_RESOLVE, 4132,
                             cond == null ? 0 : cond.line,
                             cond == null ? 0 : cond.col,
                             known_true ? "condition is always true"
                                        : "condition is always false",
                             null, ai.file);
            }

            // Analyse both branches from a copy, then join.
            // Both branch states are heap-allocated: an AbstractState is
            // ~192 KB, far past the 64 KB stack-object limit, and putting one
            // in a recursive frame would overflow on deep nesting.
            AbstractState* entry = (AbstractState*)malloc(AbstractState::size);
            AbstractState* then_state = (AbstractState*)malloc(AbstractState::size);
            if (entry == null || then_state == null)
            {
                if (entry != null) { free((void*)entry); }
                if (then_state != null) { free((void*)then_state); }
                return;
            }
            pfront_core::memcpy((void*)entry, (void*)&ai.state, AbstractState::size);
            ai.assume(cond, true, depth + 1);
            ai.transfer(s.child(1), depth + 1);
            pfront_core::memcpy((void*)then_state, (void*)&ai.state, AbstractState::size);
            pfront_core::memcpy((void*)&ai.state, (void*)entry, AbstractState::size);
            ai.assume(cond, false, depth + 1);
            if (s.child_count >= 3) { ai.transfer(s.child(2), depth + 1); }
            // A branch that returned contributes nothing to the merge, so
            // `if a == 0 { return }` leaves `a != 0` in force afterwards.
            ai.state.join(then_state);
            ai.joins = ai.joins + 1;
            free((void*)entry);
            free((void*)then_state);
            return;
        }

        case N_EXPR_WHILE:
        {
            // Fixpoint with widening. Without the widening step this loop
            // would not terminate on a counter that grows each iteration.
            // The loop head state is entry ⊔ body(head): the zero-iteration
            // path must be part of it, or the first iteration's facts leak
            // out as if they always held.
            AbstractState* prev = (AbstractState*)malloc(AbstractState::size);
            AbstractState* head = (AbstractState*)malloc(AbstractState::size);
            AbstractState* brk_acc = (AbstractState*)malloc(AbstractState::size);
            AbstractState* cont_acc = (AbstractState*)malloc(AbstractState::size);
            if (prev == null || head == null || brk_acc == null || cont_acc == null)
            {
                if (prev != null) { free((void*)prev); }
                if (head != null) { free((void*)head); }
                if (brk_acc != null) { free((void*)brk_acc); }
                if (cont_acc != null) { free((void*)cont_acc); }
                return;
            }
            Node* body = s.child(s.child_count - 1);
            AbstractState* saved_brk = ai.brk;
            AbstractState* saved_cont = ai.cont;
            brk_acc.init(); brk_acc.reachable = false;
            cont_acc.init(); cont_acc.reachable = false;
            ai.brk = brk_acc;
            ai.cont = cont_acc;
            ai.quiet_decided = ai.quiet_decided + 1;
            pfront_core::memcpy((void*)head, (void*)&ai.state, AbstractState::size);
            for (int iter = 0; iter < AI_MAX_ITERS; iter++)
            {
                ai.iterations = ai.iterations + 1;
                pfront_core::memcpy((void*)prev, (void*)head, AbstractState::size);
                pfront_core::memcpy((void*)&ai.state, (void*)head, AbstractState::size);
                ai.eval(s.child(0), depth + 1);
                ai.assume(s.child(0), true, depth + 1);
                if (!ai.state.reachable) { pfront_core::memcpy((void*)&ai.state, (void*)head, AbstractState::size); break; }   // loop never entered
                ai.transfer(body, depth + 1);
                // The end of the body and every `continue` flow back to the head.
                if (cont_acc.reachable) { ai.state.join(cont_acc); cont_acc.reachable = false; }
                ai.state.reachable = true;
                head.join(&ai.state);
                if (iter >= AI_WIDEN_AFTER)
                {
                    if (head.widen(prev)) { ai.widenings = ai.widenings + 1; }
                }
                if (head.equals(prev)) { break; }
            }
            ai.quiet_decided = ai.quiet_decided - 1;
            // One reporting pass over the body from the fixpoint: verdicts are
            // only meaningful against the invariant, never against iteration 1.
            if (ai.quiet_decided == 0)
            {
                pfront_core::memcpy((void*)&ai.state, (void*)head, AbstractState::size);
                ai.assume(s.child(0), true, depth + 1);
                if (ai.state.reachable) { ai.transfer(body, depth + 1); }
            }
            // Exit: the head with the guard false, joined with every `break`.
            pfront_core::memcpy((void*)&ai.state, (void*)head, AbstractState::size);
            ai.assume(s.child(0), false, depth + 1);
            if (brk_acc.reachable) { ai.state.join(brk_acc); }
            ai.brk = saved_brk;
            ai.cont = saved_cont;
            free((void*)prev);
            free((void*)head);
            free((void*)brk_acc);
            free((void*)cont_acc);
            return;
        }

        case N_EXPR_ASSUME:
        {
            // `assume cond` is a DECLARED fact: the interpreter records the
            // condition the way it records an `if` guard, so the downstream
            // division lint (W4130) stays quiet -- the programmer has already
            // discharged that obligation (conformance 91_trap_assume).
            // `freeze` (aux=1) is a value op and `invariant` (aux=2) a loop
            // hint; neither asserts a fact here.
            if (s.p.aux == 0 && s.child_count > 0)
                { ai.assume(s.child(0), true, depth + 1); }
            return;
        }

        case N_BLOCK:
        {
            for (usz i = 0; i < s.child_count && ai.state.reachable; i++) { ai.transfer(s.children[i], depth + 1); }
            return;
        }

        default:
        {
            // A bare expression statement must be EVALUATED, not merely
            // descended into: the findings (division by zero, truncating
            // casts) come from eval, and a tail expression is the common
            // place for them to appear.
            if (pfront_core::is_expr(s.kind))
            {
                ai.eval(s, depth + 1);
                return;
            }
            for (usz i = 0; i < s.child_count; i++) { ai.transfer(s.children[i], depth + 1); }
        }
    }
}

// Which clause of `fn` is this? -1 when it cannot be determined.
fn int AbstractInterpreter.clause_index_of(AbstractInterpreter* ai, Node* fn_decl, Node* clause)
{
    if (fn_decl == null || clause == null) { return -1; }
    int idx = 0;
    for (usz i = 0; i < fn_decl.child_count; i++)
    {
        Node* c = fn_decl.children[i];
        if (c == null || c.kind != Nk.N_CLAUSE) { continue; }
        if (c == clause) { return idx; }
        idx = idx + 1;
    }
    return -1;
}

// Walk a pattern alongside a value expression, recording the binders that an
// earlier clause has already pinned to a literal different from `NONE`.
fn void AbstractInterpreter.exclude_pattern(AbstractInterpreter* ai, Node* pat, Node* val,
                                            long except_value, bool has_except)
{
    if (pat == null || val == null) { return; }
    // A literal in PATTERN position is an N_PAT_LITERAL wrapping the value; a
    // bare N_EXPR_INT appears when the pattern is already resolved.
    if (pat.kind == Nk.N_PAT_LITERAL && pat.child_count > 0)
    {
        pat = pat.children[0];
        if (pat == null) { return; }
    }
    if (pat.kind == Nk.N_EXPR_INT)
    {
        long v = (long)pat.p.ival;
        if (has_except && v == except_value) { return; }
        // The earlier clause takes every OTHER value at this position, so this
        // clause can only run when the argument is exactly `v`.
        // In clause position the "value" is the binder PATTERN itself, already
        // linked to the declaration the body will read.
        Node* target = val.kind == Nk.N_EXPR_IDENT ? val : (val.kind == Nk.N_PAT_IDENT ? val : null);
        if (target != null)
        {
            /*
             Key the fact on the ANCHOR the body's identifiers resolve to. A clause
             binder pattern is not itself the anchor: the body's `ident 'b'` links
             to `pat-ident 'b'` directly, while `target.resolved` is empty for a
             pattern. Using the pattern node as the key is what makes the body's
             read of `b` see the interval the earlier clause established.
            */
            /*
             The earlier clause MATCHED when the argument was `v`, so this clause
             (which is reached only if the earlier one did not) sees `val != v`.
             Recording `val == v` would be exactly backwards and would then prove
             the divisor ZERO -- turning the true "may be zero" into a false
             "is always zero". Only the exclusion is sound here.
            */
            Node* anchor = target.resolved != null ? target.resolved : target;
            int vi = ai.state.declare(anchor, target.name_id);
            if (vi >= 0)
            {
                Sign sg = ai.state.vars[vi].sign;
                if (v == 0)
                {
                    if (sg == Sign.SIGN_TOP || sg == Sign.SIGN_NONZERO) { ai.state.vars[vi].sign = Sign.SIGN_NONZERO; }
                    else if (sg == Sign.SIGN_NONNEG) { ai.state.vars[vi].sign = Sign.SIGN_POS; }
                    else if (sg == Sign.SIGN_NONPOS) { ai.state.vars[vi].sign = Sign.SIGN_NEG; }
                }
                else if (sg == Sign.SIGN_ZERO) { ai.state.reachable = false; }
                ai.narrowings = ai.narrowings + 1;
            }
        }
        return;
    }
    if (pat.kind == Nk.N_PAT_TUPLE && val.kind == Nk.N_PAT_TUPLE
        && pat.child_count == val.child_count)
    {
        // The argument list of a clause is stored as a PATTERN tuple, not a value
        // tuple, so pair the two positionally through the pattern nodes.
        for (usz i = 0; i < pat.child_count; i++) { ai.exclude_pattern(pat.children[i], val.children[i], 0, false); }
        return;
    }
    // A wildcard / binder accepts anything, so it excludes nothing.
}

// Clause ORDER is a branch condition. `| (_, 0) -> … | (a, b) -> a / b` means
// the second body runs only when b != 0 -- the first would have taken it. This
// records what the clauses before `clause` rule out, so the division lint does
// not report a zero divisor on the arm written to intercept exactly that case.
fn void AbstractInterpreter.exclude_earlier_literals(AbstractInterpreter* ai, Node* fn_decl,
                                                    Node* clause, int clause_index)
{
    if (clause_index <= 0 || clause == null) { return; }
    Node* here = clause.child(0);
    if (here == null) { return; }
    int idx = 0;
    for (usz i = 0; i < fn_decl.child_count; i++)
    {
        Node* c = fn_decl.children[i];
        if (c == null || c.kind != Nk.N_CLAUSE) { continue; }
        if (idx >= clause_index) { break; }
        Node* before = c.child(0);
        if (before != null)
        {
            ai.exclude_pattern(before, here, 0, false);
        }
        idx = idx + 1;
    }
}

fn void AbstractInterpreter.run(AbstractInterpreter* ai, Node* root)
{
    if (root == null) { return; }
    for (usz i = 0; i < root.child_count; i++)
    {
        Node* d = root.children[i];
        if (d == null) { continue; }
        if (d.kind == Nk.N_DECL_FN)
        {
            ai.state.init();
            for (usz k = 0; k < d.child_count; k++)
            {
                Node* c = d.children[k];
                if (c == null) { continue; }
                if (c.kind == Nk.N_CLAUSE)
                {
                    /*
                     A clause guard is a FACT on the clause body, exactly like an
                     `if` condition on its then-branch -- and the interpreter
                     already records those. It was transferring only the body, so
                     the guard of

                         | (x, y), y != 0 -> x / y

                     never reached `assume` and the division was reported W4130
                     "divisor may be zero on some path": a false positive on code
                     that had just discharged that very obligation. The identical
                     `if y != 0 then x / y else 0` was correctly silent, which is
                     what identified the missing assume rather than a missing
                     analysis. Assumed BEFORE the body, and only when the guard is
                     unguarded-false-free of effects -- `assume` reads one
                     expression and records a sign/interval fact.
                    */
                    /*
                     CLAUSE ORDER IS A FACT. `| (_, 0) -> fail | (a, b) -> a / b`
                     has already ruled out b == 0 for the second body: if b were
                     zero the first clause would have matched. Not modelling that
                     reported W4130 "divisor may be zero" on the very pattern that
                     exists to intercept the zero case -- the shape used throughout
                     the fixtures, and the reason 147_effect_result warned on a
                     function whose whole job is a safe division.

                     Recorded the same way `!=` is: a literal subpattern fixes the
                     binder's interval, and a literal RANGE fixpoint (`0` / `1` /
                     `_`) is unbounded, so only exact literals narrow.
                    */
                    // BEFORE the body: the facts the earlier clauses establish are
                    // a precondition of this one, not a conclusion drawn after it.
                    ai.exclude_earlier_literals(d, c, ai.clause_index_of(d, c));
                    for (usz j = 1; j < c.child_count; j++)
                    {
                        Node* part = c.children[j];
                        if (part == null) { continue; }
                        if (part.kind == Nk.N_GUARD && part.child_count > 0)
                        {
                            ai.assume(part.child(0), true, 0);
                            continue;
                        }
                        ai.transfer(part, 0);
                    }
                }
                else if (c.kind == Nk.N_BLOCK) { ai.transfer(c, 0); }
            }
        }
        else if (d.kind == Nk.N_MODULE) { ai.run(d); }
    }
}

fn void AbstractInterpreter.report(AbstractInterpreter* ai)
{
    printf("  abstract interp  : %d vars, %d transfers, %d iterations\n",
           (int)ai.vars_tracked, (int)ai.transfers, ai.iterations);
    printf("  lattice ops      : %d joins, %d widenings, %d narrowings\n",
           (int)ai.joins, (int)ai.widenings, (int)ai.narrowings);
    printf("  findings         : %d div-by-zero, %d overflow risk, %d decided branches\n",
           (int)ai.div_by_zero, (int)ai.overflow_risk, (int)ai.branches_decided);
    if (ai.bounds_always_bad > 0)
    {
        printf("  bounds           : %d index(es) outside the array on every path\n",
               (int)ai.bounds_always_bad);
    }
    if (ai.bounds_provable > 0)
    {
        printf("  bounds elision   : %d indices proven in range\n",
               (int)ai.bounds_provable);
    }
}
