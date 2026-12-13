module theory_ownership_gate;

import pfront_core;

extern fn int printf(char* fmt, ...);

/*
 The phase at which an ownership finding stops being advice.

 Every diagnostic in this compiler carries a phase, and the phase decides
 nothing about severity today: `DiagBag.warn` is a warning wherever it is
 called from. That is the right default -- most of the theory layer is a second
 opinion and a second opinion must not fail a build. But ownership is not an
 opinion. "This pointer is freed twice" and "this allocation is never freed"
 are statements about the executed program, and a checker that knows them and
 still emits a working binary is a checker whose knowledge has no consequence.

 So the gate is not a severity flag on a message. It is a small census of
 REASONS, taken after the analysis has finished, and it answers one question:
 on this program, did the ownership theory actually prove something?

 The answer has three values, and the middle one is the whole point.
*/
enum GateVerdict : int
{
    GATE_QUIET,     // nothing proved; the program is not the gate's business
    GATE_CLEAN,     // the analysis ran, looked at real resources, and found none
    GATE_REJECT     // at least one proven ownership error
}

// Why a finding is, or is not, a rejection.
//
// The classes are separated because their EVIDENCE is different, not because
// their prose is. A double free on a straight line is proved by two statements.
// A double free carried around a loop is proved by a fixpoint argument. Both
// are proved; neither is a guess. Notes (`N4163`, `N4165`) are the ones that
// describe a POSSIBILITY -- "may be freed twice", "may leak" -- and a
// possibility is precisely what a compiler must not turn into a refusal.
enum GateClass : int
{
    GC_NONE,
    GC_DOUBLE_FREE,     // W4160: two frees of one resource, both reachable
    GC_USE_AFTER_FREE,  // W4161: a use after a free that dominates it
    GC_LEAK,            // W4162: allocated here, unreachable at scope exit
    GC_OVERWRITE        // W4166: an owning binding overwritten while it still owns
}

// One row of the census. Kept as data rather than printed inline so that the
// same numbers can be asserted by a test, summarised in a report, and (later)
// serialised for a build server without the analysis being re-run.
struct GateTally
{
    usz double_free;
    usz use_after_free;
    usz leak;
    usz overwrite;

    // Findings that were NOT promoted, by reason. A gate that silently drops
    // findings is indistinguishable from a gate that never saw them, so the
    // drops are counted and printed next to the promotions.
    usz notes_only;      // "may" findings: possibility, not proof
    usz deferred_leak;   // provable leaks withheld because --deny-leaks is off
    usz outside_fn;      // no enclosing function: top-level, not executed
    usz duplicate;       // the diagnostic bag already holds this site
}

struct OwnershipGate
{
    pfront_core::DiagBag* diags;
    GateTally tally;
    bool      deny_leaks;   // --deny-leaks: a leak fails the build too
    bool      rejected;
}

fn void OwnershipGate.init(OwnershipGate* g)
{
    g.diags = null;
    g.deny_leaks = false;
    g.rejected = false;
    g.tally.double_free = 0;
    g.tally.use_after_free = 0;
    g.tally.leak = 0;
    g.tally.overwrite = 0;
    g.tally.notes_only = 0;
    g.tally.deferred_leak = 0;
    g.tally.outside_fn = 0;
    g.tally.duplicate = 0;
}

fn void OwnershipGate.attach(OwnershipGate* g, pfront_core::DiagBag* d)
{
    g.diags = d;
}

// Which class a diagnostic code belongs to. Codes, not messages: the message
// text is presentation and may be reworded, the code is the contract.
fn GateClass gate_class_of(int code)
{
    switch (code)
    {
        case 4160: return GateClass.GC_DOUBLE_FREE;
        case 4161: return GateClass.GC_USE_AFTER_FREE;
        case 4162: return GateClass.GC_LEAK;
        case 4166: return GateClass.GC_OVERWRITE;
        default:   return GateClass.GC_NONE;
    }
}

/*
 Does this class prove the program is UNDEFINED, as opposed to merely wasteful?

 This is the line the gate refuses to blur. Freeing a pointer twice, touching it
 after the free, and overwriting the only handle to a live allocation are all
 undefined: the program has no meaning, and a compiler that emits it anyway is
 emitting something nobody can reason about. Refusing those is not a policy.

 A leak is different in kind. The allocation is provably unreachable at scope
 exit, so the finding is true -- but a program that leaks is still a program, and
 plenty of real ones leak on purpose (a process-lifetime table, a deliberate
 arena). A checker may refuse a program for being undefined; it may only refuse
 one for being wasteful when the owner asked it to. Hence `deny_leaks`.

 What is never promoted, in either mode, is the `may` class. "This may leak
 because one branch frees and the other does not" is a statement about an input
 the gate does not have.
*/
fn bool gate_class_proves(GateClass c, bool deny_leaks)
{
    switch (c)
    {
        case GateClass.GC_DOUBLE_FREE:    return true;
        case GateClass.GC_USE_AFTER_FREE: return true;
        case GateClass.GC_OVERWRITE:      return true;
        case GateClass.GC_LEAK:           return deny_leaks;
        default:                          return false;
    }
}

fn void OwnershipGate.count(OwnershipGate* g, GateClass c)
{
    switch (c)
    {
        case GateClass.GC_DOUBLE_FREE:    g.tally.double_free = g.tally.double_free + 1; return;
        case GateClass.GC_USE_AFTER_FREE: g.tally.use_after_free = g.tally.use_after_free + 1; return;
        case GateClass.GC_LEAK:           g.tally.leak = g.tally.leak + 1; return;
        case GateClass.GC_OVERWRITE:      g.tally.overwrite = g.tally.overwrite + 1; return;
        default:                          return;
    }
}

// Total findings that would fail a build. This is the number the gate acts on
// and the number a fixture asserts.
fn usz OwnershipGate.proved(OwnershipGate* g)
{
    return g.tally.double_free + g.tally.use_after_free + g.tally.leak + g.tally.overwrite;
}

// Everything seen and not promoted, whatever the reason. `deferred_leak` is
// part of this: a leak that was withheld is still a finding the gate looked at,
// and leaving it out would make a program with one withheld leak report as
// "clean", which reads as "we proved there is nothing here".
fn usz OwnershipGate.dropped(OwnershipGate* g)
{
    return g.tally.deferred_leak + g.tally.notes_only + g.tally.outside_fn + g.tally.duplicate;
}

/*
 Read the finished diagnostic bag and act on it.

 This is the ONLY place a severity changes. Counting and promotion are the same
 pass on purpose: a gate that counted in one module and promoted in another
 could disagree with itself, and the disagreement would show up as a summary
 whose `errors` count does not match the `error[` lines on screen.

 The scan is over the BAG rather than over the analysis' own counters. The
 counters say how many findings the analysis produced; the bag says how many the
 user is actually going to see, after suppression and allow-listing. Promoting
 something that was never emitted would fail a build over a diagnostic nobody can
 find, which is unreproducible from the user's side and impossible to debug.

 Every finding that is seen and NOT promoted is counted by reason. `--deny-leaks`
 reverses exactly one of those reasons, and the report says so by name: "1 leak
 withheld" is a build that passed and could have failed.
*/
fn GateVerdict OwnershipGate.promote(OwnershipGate* g)
{
    if (g.diags == null) { return GateVerdict.GATE_QUIET; }
    pfront_core::DiagBag* bag = g.diags;
    usz n = bag.count;

    for (usz i = 0; i < n; i++)
    {
        pfront_core::Diag* d = &bag.items[i];
        GateClass c = gate_class_of(d.code);
        if (c == GateClass.GC_NONE)
        {
            if (d.code >= 4163 && d.code <= 4165) { g.tally.notes_only = g.tally.notes_only + 1; }
            continue;
        }
        // Only a warning is a candidate. A note is a possibility and an error
        // was already refused by someone else; neither is the gate's to move.
        if (d.sev != pfront_core::Severity.SEV_WARNING)
        {
            g.tally.notes_only = g.tally.notes_only + 1;
            continue;
        }
        if (!gate_class_proves(c, g.deny_leaks))
        {
            if (c == GateClass.GC_LEAK) { g.tally.deferred_leak = g.tally.deferred_leak + 1; }
            else { g.tally.notes_only = g.tally.notes_only + 1; }
            continue;
        }
        /*
         Promote in place. The message, its span and its code are untouched:
         this is a change of what the finding MEANS for the build, not of what
         it says. An allow-list keyed on W4160 keeps matching, and a fixture
         that asserts the wording keeps passing -- only the severity letter and
         the summary counters move, together.
        */
        d.sev = pfront_core::Severity.SEV_ERROR;
        bag.warning_count = bag.warning_count - 1;
        bag.error_count = bag.error_count + 1;
        g.count(c);
        g.rejected = true;
    }

    if (g.rejected) { return GateVerdict.GATE_REJECT; }
    if (g.dropped() > 0) { return GateVerdict.GATE_QUIET; }
    return GateVerdict.GATE_CLEAN;
}
/*
 The verdict as an exit code.

 Only GATE_REJECT is non-zero. The mapping lives here rather than in main so
 the meaning of a rejection is defined in one place with its reasons, and so a
 test can assert the code without running a process.
*/
fn int OwnershipGate.exit_code(OwnershipGate* g)
{
    return g.rejected ? 2 : 0;
}

fn char* gate_verdict_name(GateVerdict v)
{
    switch (v)
    {
        case GateVerdict.GATE_QUIET:  return "quiet";
        case GateVerdict.GATE_CLEAN:  return "clean";
        case GateVerdict.GATE_REJECT: return "reject";
        default:                      return "?";
    }
}

/*
 One line, in the shape the rest of the theory report uses.

 The dropped column is not decoration. It is the answer to "why did a double
 free not fail my build", asked at exactly the moment a reader is looking at a
 program with a double free in it. `withheld` names the provable leaks
 separately from the possibility notes, because those two are different
 answers: one is a flag away from rejecting, the other never will.
*/
fn void OwnershipGate.report(OwnershipGate* g, GateVerdict v)
{
    printf("  ownership-gate   : %s (%d double free, %d use-after-free, %d leak, %d overwrite; %d withheld: %d leaks, %d notes, %d outside-fn, %d duplicate)%s\n",
           gate_verdict_name(v),
           (int)g.tally.double_free, (int)g.tally.use_after_free,
           (int)g.tally.leak, (int)g.tally.overwrite,
           (int)g.dropped(), (int)g.tally.deferred_leak, (int)g.tally.notes_only,
           (int)g.tally.outside_fn, (int)g.tally.duplicate,
           g.deny_leaks ? " [deny-leaks]" : "");
}
