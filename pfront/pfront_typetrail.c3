// ============================================================================
// pfront_typetrail.c3 — undo log for the type table
// ----------------------------------------------------------------------------
// The type table has a union-find with path compression and no way to go
// backwards. Unification is destructive: binding a variable writes `link`,
// constraining a numeric variable writes `is_numeric`, and path compression
// rewrites every link on the path it walked. Nothing restores those.
//
// That is fine for a checker that only moves forward, and wrong for two things
// this front end now does:
//
//   * SPECULATION. Answering "is this call site fine if I bind T := i64?" and
//     then discovering another argument disagrees leaves T bound to i64 with no
//     justification. The next unrelated check then fails on a type nobody
//     assigned. The symptom is a diagnostic pointing at a line whose types are
//     correct, which is close to impossible to debug from the message alone.
//
//   * A FAILED UNIFICATION THAT BOUND PART OF ITS INPUT. Unifying `(i64, bool)`
//     against `(i64, u8)` binds nothing interesting, but unifying `(*T, bool)`
//     against `(*i64, u8)` binds T AND THEN fails on the second element. The
//     table is left holding T := i64 from an obligation that was reported as a
//     failure. Any later check that depended on T being free now sees a type
//     the program never established.
//
// Both are the same fix: be able to rewind to a mark.
//
// ── Design ──────────────────────────────────────────────────────────────────
//
// An APPEND-ONLY trail of the writes that change observable state. A mark is an
// index into it. Rolling back to a mark restores every field from the entries
// after it, newest first, and truncates.
//
// What goes in the trail is chosen by one rule: a field that any reader can
// observe. That means `link` and `is_numeric` on a variable. `bits`, `is_signed`
// and the constructor are written once at intern time and never change, so they
// are not trailed. `unifications` and `occurs_failures` are counters used for
// reporting, not for deciding anything, so they are not trailed either -- an
// inflated counter after a rollback is a cosmetic inaccuracy in a diagnostic,
// while an untrailed `link` is a wrong compile.
//
// Path compression IS trailed. It is tempting to skip it, since compression
// does not change what `find` RETURNS -- only how fast it returns. That is true
// and it is still not safe: compression rewrites `link` from a parent to the
// root, and a rollback that restores the parent's binding but leaves the child
// pointing at a root that is no longer the root produces a find result that
// disagrees with the union-find invariant. The cost of trailing it is the extra
// entries; the cost of skipping it is a table whose answers depend on the order
// of previous queries, which is the definition of a nondeterministic compiler.
//
// ── Cost ───────────────────────────────────────────────────────────────────
//
// Unification already dominates checking, and this adds one array write per
// changed field. `snapshot_begin` / `snapshot_rollback` pair costs nothing when
// no rollback happens. The cap is deliberate: a program whose speculative checks
// exceed TRAIL_MAX has its speculation DISABLED rather than silently losing the
// ability to rewind, because a trail that silently drops entries is worse than
// no trail -- it would rewind to the wrong state and claim success.
// ============================================================================

module pfront_typetrail;

import pfront_core;
import pfront_types;

const usz TRAIL_MAX = 65536;

// What kind of change this entry records. Explicit rather than "which field"
// because restoring `link` and restoring `is_numeric` are different operations
// even though both are one int on the same node.
enum TrailKind : int
{
    TR_LINK,        // a variable's union-find parent changed
    TR_NUMERIC,     // a variable's numeric constraint was set
    TR_INTLIT       // a variable's integer-literal constraint was set
}

struct TrailEntry
{
    int       ty;       // the node affected
    TrailKind kind;
    int       old_link;
    bool      old_numeric;
}

struct TypeTrail
{
    TrailEntry[TRAIL_MAX] entries;
    usz count;

    // Marks are indices into `entries`. A small stack of them, because
    // speculation nests (a speculative generic call inside a speculative
    // overload resolution).
    usz[TRAIL_MAX_MARKS] marks;
    usz mark_count;

    pfront_types::TypeTable* tt;

    usz rollbacks;
    usz rewound_entries;
    bool overflow;      // the trail is full: speculation must be disabled
    bool disabled;
}

// C3 has no module-level mutable state, so the mark stack size is a constant.
const usz TRAIL_MAX_MARKS = 64;

fn void TypeTrail.init(TypeTrail* t, pfront_types::TypeTable* tt)
{
    t.count = 0;
    t.mark_count = 0;
    t.tt = tt;
    t.rollbacks = 0;
    t.rewound_entries = 0;
    t.overflow = false;
    t.disabled = false;
}

// Record the CURRENT value of a field before writing it. Called by the table's
// unification; see the note in pfront_types.c3 where the writes happen.
fn void TypeTrail.note_link(TypeTrail* t, int ty, int old_link)
{
    if (t.disabled) { return; }
    if (t.count >= TRAIL_MAX)
    {
        /*
         Full. Disabling speculation here is the only honest response: the
         alternative is to keep checking and quietly lose the ability to rewind,
         which would make a rollback restore a PARTIAL state and report success
         on a table that never existed. A compiler that stops speculating is
         slow; a compiler that rewinds wrongly is broken.
        */
        t.overflow = true;
        t.disabled = true;
        return;
    }
    TrailEntry* e = &t.entries[t.count];
    e.ty = ty;
    e.kind = TrailKind.TR_LINK;
    e.old_link = old_link;
    e.old_numeric = false;
    t.count = t.count + 1;
}

fn void TypeTrail.note_intlit(TypeTrail* t, int ty, bool old_intlit)
{
    if (t.disabled) { return; }
    if (t.count >= TRAIL_MAX)
    {
        t.overflow = true;
        t.disabled = true;
        return;
    }
    TrailEntry* e = &t.entries[t.count];
    e.ty = ty;
    e.kind = TrailKind.TR_INTLIT;
    e.old_link = pfront_types::NO_TYPE;
    e.old_numeric = old_intlit;
    t.count = t.count + 1;
}

fn void TypeTrail.note_numeric(TypeTrail* t, int ty, bool old_numeric)
{
    if (t.disabled) { return; }
    if (t.count >= TRAIL_MAX)
    {
        t.overflow = true;
        t.disabled = true;
        return;
    }
    TrailEntry* e = &t.entries[t.count];
    e.ty = ty;
    e.kind = TrailKind.TR_NUMERIC;
    e.old_link = pfront_types::NO_TYPE;
    e.old_numeric = old_numeric;
    t.count = t.count + 1;
}

// ── Marks ───────────────────────────────────────────────────────────────────

fn usz TypeTrail.mark(TypeTrail* t)
{
    usz m = t.count;
    if (t.mark_count < TRAIL_MAX_MARKS)
    {
        t.marks[t.mark_count] = m;
        t.mark_count = t.mark_count + 1;
    }
    return m;
}

// Rewind to a mark. Entries are undone NEWEST FIRST, because a field may have
// been written more than once since the mark and the earliest recorded value is
// the one that must survive.
fn void TypeTrail.rollback(TypeTrail* t, usz mark)
{
    if (t.disabled) { return; }
    if (mark > t.count) { mark = t.count; }
    usz restored = 0;
    while (t.count > mark)
    {
        t.count = t.count - 1;
        TrailEntry* e = &t.entries[t.count];
        pfront_types::TyNode* n = &t.tt.nodes[(usz)e.ty];
        switch (e.kind)
        {
            case TrailKind.TR_LINK:
                n.link = e.old_link;
                break;
            case TrailKind.TR_NUMERIC:
                n.is_numeric = e.old_numeric;
                break;
            case TrailKind.TR_INTLIT:
                n.is_int_lit = e.old_numeric;
                break;
        }
        restored = restored + 1;
    }
    if (t.mark_count > 0) { t.mark_count = t.mark_count - 1; }
    t.rollbacks = t.rollbacks + 1;
    t.rewound_entries = t.rewound_entries + restored;
}

// Commit: keep everything, drop the mark. The inverse of rollback, and it is
// needed so the mark stack does not grow with every speculative check that
// happened to succeed.
fn void TypeTrail.commit(TypeTrail* t)
{
    if (t.mark_count > 0) { t.mark_count = t.mark_count - 1; }
}

// Discard the whole trail. Legal only when no mark is outstanding: a truncated
// trail cannot satisfy the marks above it.
fn void TypeTrail.clear(TypeTrail* t)
{
    if (t.mark_count > 0) { return; }
    t.count = 0;
}

fn void TypeTrail.report(TypeTrail* t)
{
    printf("  type trail       : %d entries, %d marks live, %d rollbacks (%d entries rewound)\n",
           (int)t.count, (int)t.mark_count, (int)t.rollbacks, (int)t.rewound_entries);
    if (t.overflow)
    {
        printf("  type trail FULL  : speculation disabled at %d entries\n", (int)TRAIL_MAX);
    }
}

extern fn int printf(char* fmt, ...);
