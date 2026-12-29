module theory_gate;

import pfront_core;

extern fn int printf(char* fmt, ...);

/*
 The line between a theory finding that is ADVICE and one that is a REFUSAL.

 Every diagnostic in this compiler carries a phase, and the phase decides nothing
 about severity: `DiagBag.warn` is a warning wherever it is called from. That is
 the right default -- most of the theory layer is a second opinion, and a second
 opinion must not fail a build. But some findings are not opinions. "This pointer
 is freed twice" and "this divisor is zero on every path that reaches it" are
 statements about the executed program. A compiler that has proved one of those
 and still emits a binary has a check with no consequence.

 So this module is not a severity flag on a message, and it finds nothing
 itself. It reads the finished DiagBag, after every analysis has run, and
 answers one question per finding: does this prove the program is broken?

 The answer has three values, and the middle one is the whole point: the gate
 must be able to say "the analysis looked and found nothing" separately from
 "the analysis had nothing to look at".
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
    GC_OVERWRITE,       // W4166: an owning binding overwritten while it still owns
    GC_DIV_ZERO,        // W4055: the divisor is 0 on a path the solver reached
    GC_ASSERT_FAIL,     // W4057: an assertion is false on such a path
    GC_UNINHABITED      // W4250: a recursive type has no finite value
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
    usz div_zero;
    usz assert_fail;
    usz uninhabited;

    // Findings that were NOT promoted, by reason. A gate that silently drops
    // findings is indistinguishable from a gate that never saw them, so the
    // drops are counted and printed next to the promotions.
    usz notes_only;      // "may" findings: possibility, not proof
    usz deferred_leak;   // provable leaks withheld because --deny-leaks is off
    usz outside_fn;      // no enclosing function: top-level, not executed
    usz duplicate;       // the diagnostic bag already holds this site
    usz advised;         // proven, reported as a warning: sovereign default (--refuse makes it an error)
}

struct Gate
{
    pfront_core::DiagBag* diags;
    GateTally tally;
    bool      deny_leaks;   // --deny-leaks: a leak fails the build too
    bool      rejected;
}

fn void Gate.init(Gate* g)
{
    g.diags = null;
    g.deny_leaks = false;
    g.rejected = false;
    g.tally.double_free = 0;
    g.tally.use_after_free = 0;
    g.tally.leak = 0;
    g.tally.overwrite = 0;
    g.tally.div_zero = 0;
    g.tally.assert_fail = 0;
    g.tally.uninhabited = 0;
    g.tally.notes_only = 0;
    g.tally.deferred_leak = 0;
    g.tally.outside_fn = 0;
    g.tally.duplicate = 0;
}

fn void Gate.attach(Gate* g, pfront_core::DiagBag* d)
{
    g.diags = d;
}

// Which class a diagnostic code belongs to. Codes, not messages: the message
// text is presentation and may be reworded, the code is the contract.
fn GateClass gate_class_of(int code)
{
    switch (code)
    {
        // The 416x block: resource ownership (theory_linearity).
        case 4160: return GateClass.GC_DOUBLE_FREE;
        case 4161: return GateClass.GC_USE_AFTER_FREE;
        case 4162: return GateClass.GC_LEAK;
        case 4166: return GateClass.GC_OVERWRITE;
        // The 405x block: symbolic execution (theory_symexe).
        case 4055: return GateClass.GC_DIV_ZERO;
        case 4057: return GateClass.GC_ASSERT_FAIL;
        // The 425x block: μ-types (theory_mu).
        case 4250: return GateClass.GC_UNINHABITED;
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
        // A division by zero the solver reached on a feasible path is UB too,
        // and unlike a leak it has no legitimate use.
        case GateClass.GC_DIV_ZERO:       return true;
        // An assertion that is false whenever control reaches it is a promise
        // the program cannot keep. That is a bug in the program, not in the
        // build flags, so it does not need an opt-in either.
        case GateClass.GC_ASSERT_FAIL:    return true;
        /*
         A recursive type with no finite value is not a wart, it is a type that
         cannot have an inhabitant -- so every value of it, and every function
         that constructs one, is dead code that the program believes is live.
         `theory_mu` proves this structurally (every constructor embeds another
         copy by value), which is the same strength of evidence as the ownership
         proofs above, so it needs no opt-in. Numeric/safety certificates, which
         depend on a sample of observed values, are a different matter and are
         deliberately NOT in this table.
        */
        case GateClass.GC_UNINHABITED:    return true;
        case GateClass.GC_LEAK:           return deny_leaks;
        default:                          return false;
    }
}

fn void Gate.count(Gate* g, GateClass c)
{
    switch (c)
    {
        case GateClass.GC_DOUBLE_FREE:    g.tally.double_free = g.tally.double_free + 1; return;
        case GateClass.GC_USE_AFTER_FREE: g.tally.use_after_free = g.tally.use_after_free + 1; return;
        case GateClass.GC_LEAK:           g.tally.leak = g.tally.leak + 1; return;
        case GateClass.GC_OVERWRITE:      g.tally.overwrite = g.tally.overwrite + 1; return;
        case GateClass.GC_DIV_ZERO:       g.tally.div_zero = g.tally.div_zero + 1; return;
        case GateClass.GC_ASSERT_FAIL:    g.tally.assert_fail = g.tally.assert_fail + 1; return;
        case GateClass.GC_UNINHABITED:    g.tally.uninhabited = g.tally.uninhabited + 1; return;
        default:                          return;
    }
}

// Total findings that would fail a build. This is the number the gate acts on
// and the number a fixture asserts.
fn usz Gate.proved(Gate* g)
{
    return g.tally.double_free + g.tally.use_after_free + g.tally.leak
         + g.tally.overwrite + g.tally.div_zero + g.tally.assert_fail
         + g.tally.uninhabited;
}

// Everything seen and not promoted, whatever the reason. `deferred_leak` is
// part of this: a leak that was withheld is still a finding the gate looked at,
// and leaving it out would make a program with one withheld leak report as
// "clean", which reads as "we proved there is nothing here".
fn usz Gate.dropped(Gate* g)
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

 The gate spans TWO theory modules on purpose, and it will span more. What makes
 a finding promotable is not which pass produced it -- it is whether the finding
 is a proof about the executed program. The class table is where that judgement
 lives, in one place, so the next pass that joins cannot quietly invent a
 different standard.
*/
fn GateVerdict Gate.promote(Gate* g)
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
        // Sovereignty: without `--refuse` only a leak the owner asked for
        // (`--deny-leaks`) is promoted. Every other proof stays a warning.
        bool sovereign_keeps = !pfront_core::g_theory_refuse && c != GateClass.GC_LEAK;
        if (sovereign_keeps && gate_class_proves(c, g.deny_leaks))
        {
            // A proof the owner did not ask to refuse: counted and reported
            // as advice, never promoted. The report says so.
            g.count(c);
            g.tally.advised = g.tally.advised + 1;
            continue;
        }
        if (sovereign_keeps || !gate_class_proves(c, g.deny_leaks))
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
fn int Gate.exit_code(Gate* g)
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
fn void Gate.report(Gate* g, GateVerdict v)
{
    printf("  theory-gate      : %s (%d double free, %d use-after-free, %d leak, %d overwrite, %d div-zero, %d assert-fail, %d uninhabited; %d advised: warnings, --refuse makes them errors; %d withheld: %d leaks, %d notes, %d outside-fn, %d duplicate)%s\n",
           gate_verdict_name(v),
           (int)g.tally.double_free, (int)g.tally.use_after_free,
           (int)g.tally.leak, (int)g.tally.overwrite,
           (int)g.tally.div_zero, (int)g.tally.assert_fail, (int)g.tally.uninhabited,
           (int)g.tally.advised,
           (int)g.dropped(), (int)g.tally.deferred_leak, (int)g.tally.notes_only,
           (int)g.tally.outside_fn, (int)g.tally.duplicate,
           g.deny_leaks ? " [deny-leaks]" : "");
}
