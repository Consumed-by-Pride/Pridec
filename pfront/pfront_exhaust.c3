// ============================================================================
// pfront_exhaust.c3 — match exhaustiveness and unreachable-arm checking
// ----------------------------------------------------------------------------
// Maranget's usefulness algorithm ("Warnings for pattern matching", 2007) over
// the arms of each `match` expression.
//
//   U(P, q): is the value vector q matched by some value that no row of P
//   matches? An arm is unreachable iff U(earlier unguarded arms, arm) is
//   false. A match is non-exhaustive iff U(all unguarded arms, _) is true.
//
// Every pattern and row is allocated for one match and freed when the match
// is done, so rows never share storage and no fixed pool can overflow.
//
// Completeness of a column needs its constructor set. The top column of a
// match knows its enum (from the scrutinee's declaration), so a variant column
// there is complete when every variant appears. Nested columns (payloads)
// carry no type here, so their variant sets are unknown: they count as
// incomplete, and the analysis records that it is unsure. An unsure analysis
// never reports non-exhaustiveness, and an unknown pattern (PK_OTHER) is never
// claimed redundant. Both directions err towards silence.
// ============================================================================
module pfront_exhaust;

import pfront_core;

alias Nk   = pfront_core::NodeKind;
alias Node = pfront_core::PNode;

extern fn void* malloc(usz size);
extern fn void  free(void* p);
extern fn int   printf(char* fmt, ...);

// Work limit per match. Past it the analysis answers "useful" and becomes
// unsure, so a redundancy claim is never made from an unfinished search.
const usz STEP_BUDGET = 200000;
const usz MAX_HEADS   = 256;

enum PatKind : int
{
    PK_WILD,      // wildcard or binding
    PK_INT,       // integer literal
    PK_CHAR,      // character literal
    PK_BOOL,      // boolean literal (ival 0 or 1)
    PK_TUPLE,     // tuple (one constructor)
    PK_VARIANT,   // enum variant, identified by name
    PK_OR,        // alternatives (subs)
    PK_OTHER,     // a pattern shape this analysis does not model
}

struct Pat
{
    PatKind kind;
    uint    name;    // variant name id (PK_VARIANT)
    long    ival;    // INT / CHAR value, BOOL 0 or 1
    usz     arity;   // number of sub-patterns
    Pat**   subs;    // sub-patterns, arity entries
}

// A matrix of rows, each row `cols` pattern pointers.
struct Mat
{
    Pat*** rows;
    usz    n;
    usz    cap;
    usz    cols;
}

struct Exhaust
{
    DiagBag* diags;
    char*    file;

    bool  unsure;          // the current match could not be fully decided
    usz   steps;           // work done on the current match

    void** tracked;        // every allocation made for the current match
    usz    tracked_n;
    usz    tracked_cap;

    usz match_count;
    usz total_arms;
    usz redundant_arms;
    usz non_exhaustive;
    usz unsure_matches;
}

// --- allocation -----------------------------------------------------------

fn void Exhaust.keep(Exhaust* e, void* p)
{
    if (p == null) { return; }
    if (e.tracked_n == e.tracked_cap)
    {
        usz ncap = e.tracked_cap == 0 ? 256 : e.tracked_cap * 2;
        void** nt = (void**)malloc((long)(8 * ncap));
        if (nt == null) { e.unsure = true; return; }
        for (usz i = 0; i < e.tracked_n; i++) { nt[i] = e.tracked[i]; }
        if (e.tracked != null) { free((void*)e.tracked); }
        e.tracked = nt;
        e.tracked_cap = ncap;
    }
    e.tracked[e.tracked_n] = p;
    e.tracked_n = e.tracked_n + 1;
}

fn void Exhaust.release(Exhaust* e)
{
    for (usz i = 0; i < e.tracked_n; i++) { free(e.tracked[i]); }
    e.tracked_n = 0;
}

fn Pat* Exhaust.mk(Exhaust* e, PatKind k, usz arity)
{
    Pat* p = (Pat*)malloc(Pat::size);
    e.keep((void*)p);
    p.kind = k;
    p.name = 0;
    p.ival = 0;
    p.arity = arity;
    p.subs = null;
    if (arity > 0)
    {
        Pat** subs = (Pat**)malloc((long)(8 * arity));
        e.keep((void*)subs);
        for (usz i = 0; i < arity; i++) { subs[i] = null; }
        p.subs = subs;
    }
    return p;
}

fn Pat* Exhaust.wild(Exhaust* e) { return e.mk(PatKind.PK_WILD, 0); }

fn Pat** Exhaust.row(Exhaust* e, usz n)
{
    usz cap = n == 0 ? 1 : n;
    Pat** r = (Pat**)malloc((long)(8 * cap));
    e.keep((void*)r);
    for (usz i = 0; i < cap; i++) { r[i] = null; }
    return r;
}

// --- matrices -------------------------------------------------------------

fn void mat_push(Exhaust* e, Mat* m, Pat** row)
{
    if (m.n == m.cap)
    {
        usz ncap = m.cap == 0 ? 8 : m.cap * 2;
        Pat*** nr = (Pat***)malloc((long)(8 * ncap));
        e.keep((void*)nr);
        for (usz i = 0; i < m.n; i++) { nr[i] = m.rows[i]; }
        m.rows = nr;
        m.cap = ncap;
    }
    m.rows[m.n] = row;
    m.n = m.n + 1;
}

fn Mat mat_new(usz cols)
{
    Mat m;
    m.rows = null;
    m.n = 0;
    m.cap = 0;
    m.cols = cols;
    return m;
}

// --- pattern conversion ---------------------------------------------------

fn Pat* Exhaust.convert(Exhaust* e, Node* n)
{
    if (n == null) { return e.mk(PatKind.PK_OTHER, 0); }
    if (n.kind == Nk.N_PAT_WILDCARD || n.kind == Nk.N_PAT_IDENT) { return e.wild(); }
    if (n.kind == Nk.N_PAT_LITERAL)
    {
        if (n.child_count < 1 || n.children[0] == null) { return e.mk(PatKind.PK_OTHER, 0); }
        Node* lit = n.children[0];
        if (lit.kind == Nk.N_EXPR_INT)
        {
            Pat* p = e.mk(PatKind.PK_INT, 0);
            p.ival = (long)lit.p.ival;
            return p;
        }
        if (lit.kind == Nk.N_EXPR_CHAR)
        {
            Pat* p = e.mk(PatKind.PK_CHAR, 0);
            p.ival = (long)lit.p.ival;
            return p;
        }
        if (lit.kind == Nk.N_EXPR_BOOL)
        {
            Pat* p = e.mk(PatKind.PK_BOOL, 0);
            p.ival = lit.p.ival != 0 ? 1 : 0;
            return p;
        }
        return e.mk(PatKind.PK_OTHER, 0);
    }
    if (n.kind == Nk.N_PAT_TUPLE)
    {
        Pat* p = e.mk(PatKind.PK_TUPLE, n.child_count);
        for (usz i = 0; i < n.child_count; i++) { p.subs[i] = e.convert(n.children[i]); }
        return p;
    }
    if (n.kind == Nk.N_PAT_VARIANT)
    {
        // children[0] is the variant path; children[1] an optional payload,
        // a tuple pattern (several fields) or a single pattern.
        Node* pay = n.child_count >= 2 ? n.children[1] : null;
        usz arity = 0;
        if (pay != null) { arity = pay.kind == Nk.N_PAT_TUPLE ? pay.child_count : 1; }
        Pat* p = e.mk(PatKind.PK_VARIANT, arity);
        p.name = n.name_id;
        if (pay != null)
        {
            if (pay.kind == Nk.N_PAT_TUPLE)
            {
                for (usz i = 0; i < pay.child_count; i++) { p.subs[i] = e.convert(pay.children[i]); }
            }
            else { p.subs[0] = e.convert(pay); }
        }
        return p;
    }
    if (n.kind == Nk.N_PAT_OR)
    {
        Pat* p = e.mk(PatKind.PK_OR, n.child_count);
        for (usz i = 0; i < n.child_count; i++) { p.subs[i] = e.convert(n.children[i]); }
        return p;
    }
    return e.mk(PatKind.PK_OTHER, 0);
}

// --- constructor sets -----------------------------------------------------

// The enum a match scrutinises, or null when unknown.
fn Node* scrutinee_enum(Node* scrut)
{
    if (scrut == null || scrut.resolved == null) { return null; }
    Node* d = scrut.resolved;
    if (d.kind == Nk.N_DECL_ENUM) { return d; }
    if (d.type_ann != null && d.type_ann.resolved != null
        && d.type_ann.resolved.kind == Nk.N_DECL_ENUM)
    {
        return d.type_ann.resolved;
    }
    return null;
}

// Same constructor: the two heads match the same set of values.
fn bool same_ctor(Pat* a, Pat* b)
{
    if (a.kind != b.kind) { return false; }
    if (a.kind == PatKind.PK_VARIANT) { return a.name == b.name; }
    if (a.kind == PatKind.PK_INT || a.kind == PatKind.PK_CHAR || a.kind == PatKind.PK_BOOL)
    {
        return a.ival == b.ival;
    }
    return a.kind == PatKind.PK_TUPLE;
}

// Do the distinct heads cover every constructor of the column? `uni` is the
// enum of a top-level variant column, or null when the type is unknown.
fn bool complete_signature(Pat** heads, usz hn, Node* uni)
{
    if (hn == 0) { return false; }
    PatKind k = heads[0].kind;
    if (k == PatKind.PK_TUPLE) { return true; }
    if (k == PatKind.PK_BOOL)
    {
        bool t = false;
        bool f = false;
        for (usz i = 0; i < hn; i++)
        {
            if (heads[i].ival != 0) { t = true; } else { f = true; }
        }
        return t && f;
    }
    if (k == PatKind.PK_VARIANT)
    {
        if (uni == null) { return false; }
        usz total = 0;
        usz covered = 0;
        for (usz v = 0; v < uni.child_count; v++)
        {
            Node* variant = uni.children[v];
            if (variant == null || variant.kind != Nk.N_DECL_VARIANT) { continue; }
            total = total + 1;
            for (usz i = 0; i < hn; i++)
            {
                if (heads[i].name == variant.name_id) { covered = covered + 1; break; }
            }
        }
        return total > 0 && covered == total;
    }
    // Integers and characters are infinite domains.
    return false;
}

// --- the algorithm --------------------------------------------------------

// Append `row` to `out`, with an OR head split into one row per alternative
// (recursively, so nested alternatives are expanded too).
fn void Exhaust.add_expanded(Exhaust* e, Mat* out, Pat** row)
{
    if (row[0].kind != PatKind.PK_OR)
    {
        mat_push(e, out, row);
        return;
    }
    Pat* alt = row[0];
    for (usz a = 0; a < alt.arity; a++)
    {
        Pat** nr = e.row(out.cols);
        for (usz c = 0; c < out.cols; c++) { nr[c] = row[c]; }
        nr[0] = alt.subs[a];
        e.add_expanded(out, nr);
    }
}

fn Mat Exhaust.expand_or(Exhaust* e, Mat* p)
{
    Mat out = mat_new(p.cols);
    for (usz r = 0; r < p.n; r++) { e.add_expanded(&out, p.rows[r]); }
    return out;
}

// Rows whose head is `h`'s constructor, with its sub-patterns in front.
// Wildcard rows contribute wildcards. Rows with an unknown head count as
// unsure and are dropped, which can only over-report usefulness.
fn Mat Exhaust.specialize(Exhaust* e, Mat* p, Pat* h)
{
    usz ar = h.arity;
    usz nc = ar + p.cols - 1;
    Mat out = mat_new(nc);
    for (usz r = 0; r < p.n; r++)
    {
        Pat** row = p.rows[r];
        Pat* hd = row[0];
        if (hd.kind == PatKind.PK_OTHER) { e.unsure = true; continue; }
        if (hd.kind != PatKind.PK_WILD && !same_ctor(hd, h)) { continue; }
        Pat** nr = e.row(nc);
        for (usz k = 0; k < ar; k++)
        {
            if (hd.kind == PatKind.PK_WILD || k >= hd.arity || hd.subs[k] == null)
            {
                nr[k] = e.wild();
            }
            else { nr[k] = hd.subs[k]; }
        }
        for (usz c = 1; c < p.cols; c++) { nr[ar + c - 1] = row[c]; }
        mat_push(e, &out, nr);
    }
    return out;
}

// Default matrix: wildcard-headed rows, with the head dropped.
fn Mat Exhaust.default_mat(Exhaust* e, Mat* p)
{
    Mat out = mat_new(p.cols - 1);
    for (usz r = 0; r < p.n; r++)
    {
        Pat** row = p.rows[r];
        Pat* hd = row[0];
        if (hd.kind == PatKind.PK_OTHER) { e.unsure = true; continue; }
        if (hd.kind != PatKind.PK_WILD) { continue; }
        Pat** nr = e.row(p.cols - 1);
        for (usz c = 1; c < p.cols; c++) { nr[c - 1] = row[c]; }
        mat_push(e, &out, nr);
    }
    return out;
}

// Is the vector q (cols entries) useful with respect to matrix p? `uni` is
// the enum of column 0 when that column is a top-level variant column.
fn bool Exhaust.useful(Exhaust* e, Mat* p, Pat** q, usz cols, Node* uni)
{
    e.steps = e.steps + 1;
    if (e.steps > STEP_BUDGET) { e.unsure = true; return true; }
    if (cols == 0) { return p.n == 0; }

    Pat* h = q[0];
    if (h.kind == PatKind.PK_OR)
    {
        for (usz a = 0; a < h.arity; a++)
        {
            Pat** nq = e.row(cols);
            nq[0] = h.subs[a];
            for (usz c = 1; c < cols; c++) { nq[c] = q[c]; }
            if (e.useful(p, nq, cols, uni)) { return true; }
        }
        return false;
    }
    if (h.kind == PatKind.PK_OTHER) { return true; }

    Mat pe = e.expand_or(p);

    if (h.kind != PatKind.PK_WILD)
    {
        Mat s = e.specialize(&pe, h);
        usz nc = h.arity + cols - 1;
        Pat** nq = e.row(nc);
        for (usz k = 0; k < h.arity; k++) { nq[k] = h.subs[k]; }
        for (usz c = 1; c < cols; c++) { nq[h.arity + c - 1] = q[c]; }
        return e.useful(&s, nq, nc, null);
    }

    // Wildcard head: the distinct constructors that appear in column 0.
    Pat*[256] heads;
    usz hn = 0;
    for (usz r = 0; r < pe.n; r++)
    {
        Pat* hd = pe.rows[r][0];
        if (hd.kind == PatKind.PK_OTHER) { e.unsure = true; continue; }
        if (hd.kind == PatKind.PK_WILD) { continue; }
        bool dup = false;
        for (usz i = 0; i < hn; i++)
        {
            if (same_ctor(heads[i], hd)) { dup = true; break; }
        }
        if (!dup && hn < MAX_HEADS) { heads[hn] = hd; hn = hn + 1; }
    }

    if (complete_signature(&heads[0], hn, uni))
    {
        // The wildcard is useful iff it is useful for some constructor.
        for (usz i = 0; i < hn; i++)
        {
            Pat* c = heads[i];
            Mat s = e.specialize(&pe, c);
            usz nc = c.arity + cols - 1;
            Pat** nq = e.row(nc);
            for (usz k = 0; k < c.arity; k++) { nq[k] = e.wild(); }
            for (usz k = 1; k < cols; k++) { nq[c.arity + k - 1] = q[k]; }
            if (e.useful(&s, nq, nc, null)) { return true; }
        }
        return false;
    }

    // Incomplete column, or a variant column with an unknown enum: the
    // default matrix decides. Its answer is at least as "useful" as the
    // truth, so redundancy is never over-claimed. Missing constructors can
    // make exhaustiveness uncertain, so an unknown enum marks the match unsure.
    if (hn > 0 && heads[0].kind == PatKind.PK_VARIANT && uni == null) { e.unsure = true; }
    Mat d = e.default_mat(&pe);
    Pat** rest = e.row(cols - 1);
    for (usz c = 1; c < cols; c++) { rest[c - 1] = q[c]; }
    return e.useful(&d, rest, cols - 1, null);
}

// --- entry points ---------------------------------------------------------

fn void Exhaust.init(Exhaust* e, DiagBag* d, char* f)
{
    e.diags = d;
    e.file = f;
    e.unsure = false;
    e.steps = 0;
    e.tracked = null;
    e.tracked_n = 0;
    e.tracked_cap = 0;
    e.match_count = 0;
    e.total_arms = 0;
    e.redundant_arms = 0;
    e.non_exhaustive = 0;
    e.unsure_matches = 0;
}

fn void Exhaust.check_match(Exhaust* e, Node* m)
{
    // children[0] is the scrutinee; children[1..] are the arms. An arm's
    // children are: pattern, optional guard, body.
    if (m.child_count < 2) { return; }
    e.match_count = e.match_count + 1;
    Node* uni = scrutinee_enum(m.children[0]);

    Node*[256] redundant;
    usz red_n = 0;
    Mat seen = mat_new(1);
    e.steps = 0;
    e.unsure = false;

    for (usz a = 1; a < m.child_count; a++)
    {
        Node* arm = m.children[a];
        if (arm == null || arm.child_count == 0) { continue; }
        e.total_arms = e.total_arms + 1;
        Node* pat_node = arm.children[0];
        bool guarded = arm.child_count >= 3 && arm.children[1] != null
                       && arm.children[1].kind == Nk.N_GUARD;

        Pat* pat = e.convert(pat_node);
        Pat** q = e.row(1);
        q[0] = pat;
        if (!e.useful(&seen, q, 1, uni))
        {
            if (red_n < 256) { redundant[red_n] = pat_node; red_n = red_n + 1; }
            e.redundant_arms = e.redundant_arms + 1;
        }
        // A guarded arm may fail at run time, so it covers nothing.
        if (!guarded)
        {
            Pat** r = e.row(1);
            r[0] = pat;
            mat_push(e, &seen, r);
        }
    }

    // Exhaustiveness. `missing` true with a decided analysis is a real gap.
    // An unsure analysis can only over-report "missing", so it is not
    // diagnosed; and "not missing" is a proof either way, so the match is
    // flagged NF_EXHAUSTIVE in both cases.
    e.unsure = false;
    Pat** wq = e.row(1);
    wq[0] = e.wild();
    bool missing = e.useful(&seen, wq, 1, uni);
    if (e.unsure) { e.unsure_matches = e.unsure_matches + 1; }
    if (!missing)
    {
        m.flags = m.flags | pfront_core::NF_EXHAUSTIVE;
    }
    else if (!e.unsure)
    {
        m.flags = m.flags | pfront_core::NF_MATCH_INEXHAUST;
        e.non_exhaustive = e.non_exhaustive + 1;
        if (e.diags != null)
        {
            e.diags.warn(Phase.PH_RESOLVE, 4011, m.line, m.col,
                         "match is non-exhaustive", e.file);
        }
    }

    if (e.diags != null)
    {
        for (usz i = 0; i < red_n; i++)
        {
            e.diags.warn(Phase.PH_RESOLVE, 4013, redundant[i].line, redundant[i].col,
                         "match arm is unreachable", e.file);
        }
    }
    e.release();
}

fn void Exhaust.walk(Exhaust* e, Node* n, int depth)
{
    if (n == null || depth > 200) { return; }
    if (n.kind == Nk.N_EXPR_MATCH) { e.check_match(n); }
    for (usz i = 0; i < n.child_count; i++) { e.walk(n.children[i], depth + 1); }
}

fn void Exhaust.run(Exhaust* e, Node* root)
{
    e.walk(root, 0);
}

fn void Exhaust.report(Exhaust* e)
{
    printf("  exhaust matches   : %d\n", (int)e.match_count);
    printf("  exhaust arms      : %d\n", (int)e.total_arms);
    printf("  exhaust redundant : %d\n", (int)e.redundant_arms);
    printf("  exhaust missing   : %d\n", (int)e.non_exhaustive);
    printf("  exhaust unsure    : %d\n", (int)e.unsure_matches);
}
