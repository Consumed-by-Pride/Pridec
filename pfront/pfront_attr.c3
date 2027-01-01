// ============================================================================
// pfront_attr.c3 — the attribute system's known set and validation (Phase 3c)
// ----------------------------------------------------------------------------
// Attributes are parsed into a side table keyed by declaration (see
// pfront_core's g_attr_* machinery: `grab_attr` records name and argument
// spans, `attach_attrs`/`attach_saved` hang them on the node, `attr_at` reads
// them back). Nothing ever CHECKED them: an unknown name was silently
// ignored, and a known name on the wrong kind of declaration, with the wrong
// argument shape, or twice on one declaration was never called out. This
// module is that check.
//
// Sovereignty policy, per the plan ("validate against a known set, lint
// unknown ones"):
//   * an unknown attribute name is LINT advice (W4280, --lint only) — the
//     attribute is ignored either way, so it cannot change a program's
//     meaning;
//   * a KNOWN attribute that cannot be honoured is a default warning: the
//     author wrote a contract the compiler cannot keep (#packed on a
//     function, `#align` twice on one struct).
//
// What is carried where: `#extern("sym")` reaches AIR (the emitted
// `extern def @sym` names the symbol, from the ext registry or the attribute
// table — the lowerer reads both). `#cc(c)` rides the emitted extern
// declaration as a trailing comment (AIR 4's extern production has no
// convention operand; the grammar is frozen until a native link path
// consumes it). `#align(N)` rounds the record's size up to a multiple of N
// — sizeof, alignof and array strides answer from the rounded rule.
// `#packed` on an extern global is the promise that the other object's
// layout packs fields contiguously (the layout the accessor offsets
// assume); the lowerer refuses an extern aggregate global without it.
// `#inline`/`#noinline`/`#test`/`#cold` stay validated and recorded: no
// consumer exists for them yet (the inliner is the LAIR optimizer's, which
// cannot see source attributes), and forcing advisory data no one reads
// would be decoration, not a lowering.
// ============================================================================

module pfront_attr;

import pfront_core;

alias Node = pfront_core::PNode;
alias Nk   = pfront_core::NodeKind;

extern fn int printf(char* fmt, ...);

// NUL-terminating append into a fixed buffer (the diagnostic layer keeps the
// pointer only until the message is pooled, so stack buffers are fine).
fn void ap_append(char* buf, usz cap, usz* pos, char* s)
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

// ── the known set (spec §9) ──────────────────────────────────────────────────
// Declaration classes an attribute may sit on.
const uint AK_FN     = 1;   // N_DECL_FN, N_DECL_EXTERN_FN
const uint AK_GLOBAL = 2;   // N_DECL_LET, N_DECL_STATIC, N_DECL_CONST
const uint AK_STRUCT = 4;   // N_DECL_STRUCT, N_DECL_UNION, N_DECL_NEWTYPE

// Argument shape an attribute expects.
const int ARG_NONE  = 0;    // `#packed`
const int ARG_STR   = 1;    // `#extern("sym")`
const int ARG_IDENT = 2;    // `#cc(c)`
const int ARG_INT   = 3;    // `#align(64)`

struct AttrSpec
{
    char* name;
    usz   nlen;
    uint  kinds;
    int   arg;
    bool  repeatable;   // extern and cc may recur; the rest may not
}

const usz ATTR_SPEC_N = 8;  // kept: g_specs below is a module-level array

// Filled once by spec_init (a static struct-literal array is not the dialect's
// strongest corner, and the table is small). Module-level mutable arrays are
// fine; `g_specs` lives here.
AttrSpec[ATTR_SPEC_N] g_specs;

fn void spec_init()
{
    g_specs[0].name = "extern";   g_specs[0].nlen = 6; g_specs[0].kinds = AK_FN | AK_GLOBAL; g_specs[0].arg = ARG_STR;   g_specs[0].repeatable = true;
    g_specs[1].name = "cc";       g_specs[1].nlen = 2; g_specs[1].kinds = AK_FN;             g_specs[1].arg = ARG_IDENT; g_specs[1].repeatable = true;
    g_specs[2].name = "align";    g_specs[2].nlen = 5; g_specs[2].kinds = AK_STRUCT;         g_specs[2].arg = ARG_INT;   g_specs[2].repeatable = false;
    g_specs[3].name = "packed";   g_specs[3].nlen = 6; g_specs[3].kinds = AK_STRUCT | AK_GLOBAL; g_specs[3].arg = ARG_NONE; g_specs[3].repeatable = false;
    g_specs[4].name = "inline";   g_specs[4].nlen = 6; g_specs[4].kinds = AK_FN;             g_specs[4].arg = ARG_NONE;  g_specs[4].repeatable = false;
    g_specs[5].name = "noinline"; g_specs[5].nlen = 8; g_specs[5].kinds = AK_FN;             g_specs[5].arg = ARG_NONE;  g_specs[5].repeatable = false;
    g_specs[6].name = "test";     g_specs[6].nlen = 4; g_specs[6].kinds = AK_FN;             g_specs[6].arg = ARG_NONE;  g_specs[6].repeatable = false;
    g_specs[7].name = "cold";     g_specs[7].nlen = 4; g_specs[7].kinds = AK_FN;             g_specs[7].arg = ARG_NONE;  g_specs[7].repeatable = false;
}

fn AttrSpec* attr_spec_of(char* nm, usz nl)
{
    for (usz i = 0; i < ATTR_SPEC_N; i++)
    {
        if (g_specs[i].nlen != nl) { continue; }
        bool same = true;
        for (usz j = 0; j < nl; j++)
        {
            if (g_specs[i].name[j] != nm[j]) { same = false; break; }
        }
        if (same) { return &g_specs[i]; }
    }
    return null;
}

fn uint kind_class(pfront_core::NodeKind k)
{
    if (k == Nk.N_DECL_FN || k == Nk.N_DECL_EXTERN_FN) { return AK_FN; }
    if (k == Nk.N_DECL_LET || k == Nk.N_DECL_STATIC || k == Nk.N_DECL_CONST) { return AK_GLOBAL; }
    if (k == Nk.N_DECL_STRUCT || k == Nk.N_DECL_UNION || k == Nk.N_DECL_NEWTYPE) { return AK_STRUCT; }
    return 0;
}

// The argument shape AS WRITTEN: none, a string literal, an integer literal,
// or an identifier.
fn int attr_arg_shape(char* arg, usz al, bool isstr)
{
    if (arg == null || al == 0) { return ARG_NONE; }
    if (isstr) { return ARG_STR; }
    bool digits = true;
    for (usz i = 0; i < al; i++)
    {
        if (arg[i] < '0' || arg[i] > '9') { digits = false; break; }
    }
    return digits ? ARG_INT : ARG_IDENT;
}

fn char* attr_shape_name(int s)
{
    if (s == ARG_STR)   { return "a string argument"; }
    if (s == ARG_INT)   { return "an integer argument"; }
    if (s == ARG_IDENT) { return "an identifier argument"; }
    return "no argument";
}

fn char* attr_kinds_name(uint kinds)
{
    if (kinds == AK_FN)     { return "functions"; }
    if (kinds == AK_GLOBAL) { return "globals"; }
    if (kinds == AK_STRUCT) { return "structs and unions"; }
    if (kinds == (AK_STRUCT | AK_GLOBAL)) { return "structs, unions and extern globals"; }
    return "declarations";
}

// ── the checker ─────────────────────────────────────────────────────────────
struct AttrChecker
{
    pfront_core::DiagBag* diags;
    char*                 file;

    usz attached;   // attribute occurrences walked over
    usz unknown;    // names not in the known set (advisory)
    usz misuse;     // wrong kind of declaration or wrong argument shape
    usz duplicates; // the same known name twice on one declaration
    bool specs_ready;
}

fn void AttrChecker.init(AttrChecker* ac, pfront_core::DiagBag* d, char* file)
{
    if (!ac.specs_ready) { spec_init(); ac.specs_ready = true; }
    ac.diags = d;
    ac.file = file;
    ac.attached = 0;
    ac.unknown = 0;
    ac.misuse = 0;
    ac.duplicates = 0;
}

// A name span into a NUL-terminated stack buffer, for the message text.
fn usz attr_name_to_buf(char* src, usz n, char* buf, usz cap)
{
    if (n > cap - 1) { n = cap - 1; }
    for (usz i = 0; i < n; i++) { buf[i] = src[i]; }
    buf[n] = 0;
    return n;
}

fn void AttrChecker.check_one(AttrChecker* ac, Node* n, usz k)
{
    char* nm = null; usz nl = 0; char* arg = null; usz al = 0; bool isstr = false;
    if (!pfront_core::attr_at(n, k, &nm, &nl, &arg, &al, &isstr)) { return; }
    ac.attached = ac.attached + 1;

    AttrSpec* spec = attr_spec_of(nm, nl);
    if (spec == null)
    {
        ac.unknown = ac.unknown + 1;
        char[64] nb;
        attr_name_to_buf(nm, nl, &nb[0], 64);
        char[160] mb;
        usz p = 0;
        mb[0] = 0;
        ap_append(&mb[0], 160, &p, "unknown attribute `#");
        ap_append(&mb[0], 160, &p, &nb[0]);
        ap_append(&mb[0], 160, &p, "`");
        ac.diags.advisory_hint(pfront_core::Phase.PH_RESOLVE, 4280, n.line, n.col,
                               &mb[0],
                               "the known attributes are extern, cc, align, packed, inline, noinline, test, cold (spec section 9); an unknown one is ignored, so this may be a typo",
                               ac.file);
        return;
    }

    // Wrong kind of declaration: the attribute is recorded but nothing can
    // ever honour it there.
    uint cls = kind_class(n.kind);
    if (cls != 0 && (spec.kinds & cls) == 0)
    {
        ac.misuse = ac.misuse + 1;
        char[64] nb;
        attr_name_to_buf(nm, nl, &nb[0], 64);
        char[160] mb;
        usz p = 0;
        mb[0] = 0;
        ap_append(&mb[0], 160, &p, "`#");
        ap_append(&mb[0], 160, &p, &nb[0]);
        ap_append(&mb[0], 160, &p, "` does not apply to this declaration (it is for ");
        ap_append(&mb[0], 160, &p, attr_kinds_name(spec.kinds));
        ap_append(&mb[0], 160, &p, ")");
        ac.diags.warn(pfront_core::Phase.PH_RESOLVE, 4281, n.line, n.col,
                      &mb[0], ac.file);
    }

    // Argument shape: the contract's own spelling.
    int shape = attr_arg_shape(arg, al, isstr);
    if (shape != spec.arg)
    {
        ac.misuse = ac.misuse + 1;
        char[64] nb;
        attr_name_to_buf(nm, nl, &nb[0], 64);
        char[160] mb;
        usz p = 0;
        mb[0] = 0;
        ap_append(&mb[0], 160, &p, "`#");
        ap_append(&mb[0], 160, &p, &nb[0]);
        ap_append(&mb[0], 160, &p, "` takes ");
        ap_append(&mb[0], 160, &p, attr_shape_name(spec.arg));
        ac.diags.warn(pfront_core::Phase.PH_RESOLVE, 4282, n.line, n.col,
                      &mb[0], ac.file);
    }

    // An alignment value the layout cannot honour as written: #align(N)
    // rounds the record's size up to a multiple of N, which is defined only
    // for a power of two (1, 2, 4, ...), and an alignment beyond 2^20 would
    // push every record size past any sane allocation. Same verdict class
    // as the shape mismatch: a known attribute whose contract cannot be
    // kept with this argument. (The lowerer parses the same spelling; a
    // value warned here is never honoured there.)
    if (spec.arg == ARG_INT && arg != null && al > 0)
    {
        long v = 0;
        bool digits = true;
        for (usz i = 0; i < al; i++)
        {
            if (arg[i] < '0' || arg[i] > '9') { digits = false; break; }
            v = v * 10 + (long)(arg[i] - '0');
        }
        bool pow2 = digits && v > 0 && (v & (v - 1)) == 0;
        if (!pow2 || v > 1048576)
        {
            ac.misuse = ac.misuse + 1;
            ac.diags.warn(pfront_core::Phase.PH_RESOLVE, 4282, n.line, n.col,
                          (char*)"`#align` takes a power-of-two alignment from 1 to 2^20 (this value cannot be honoured as written)", ac.file);
        }
    }

    // Duplicate: the same known name twice on one declaration. The check is
    // on NAME — that is what a reader trips over, whatever the arguments.
    if (!spec.repeatable && k > 0)
    {
        for (usz j = 0; j < k; j++)
        {
            char* jn = null; usz jnl = 0; char* ja = null; usz jal = 0; bool jis = false;
            if (!pfront_core::attr_at(n, j, &jn, &jnl, &ja, &jal, &jis)) { continue; }
            if (jnl == nl)
            {
                bool same = true;
                for (usz t = 0; t < nl; t++)
                {
                    if (jn[t] != nm[t]) { same = false; break; }
                }
                if (same)
                {
                    ac.duplicates = ac.duplicates + 1;
                    char[64] nb;
                    attr_name_to_buf(nm, nl, &nb[0], 64);
                    char[160] mb;
                    usz p = 0;
                    mb[0] = 0;
                    ap_append(&mb[0], 160, &p, "duplicate attribute `#");
                    ap_append(&mb[0], 160, &p, &nb[0]);
                    ap_append(&mb[0], 160, &p, "` on one declaration");
                    ac.diags.warn(pfront_core::Phase.PH_RESOLVE, 4283, n.line, n.col,
                                  &mb[0], ac.file);
                    break;
                }
            }
        }
    }
}

fn void AttrChecker.walk(AttrChecker* ac, Node* n, int depth)
{
    if (n == null || depth > 400) { return; }
    // Probe the node's attributes: attr_at(n, 0) answers whether the
    // declaration carries any. The probe is cheap (the side table holds only
    // what was parsed) and the common node has none.
    char* nm = null; usz nl = 0; char* arg = null; usz al = 0; bool isstr = false;
    if (pfront_core::attr_at(n, 0, &nm, &nl, &arg, &al, &isstr))
    {
        for (usz k = 0; ; k++)
        {
            char* kn = null; usz knl = 0; char* ka = null; usz kal = 0; bool kis = false;
            if (!pfront_core::attr_at(n, k, &kn, &knl, &ka, &kal, &kis)) { break; }
            ac.check_one(n, k);
        }
    }
    for (usz i = 0; i < n.child_count; i++)
    {
        ac.walk(n.children[i], depth + 1);
    }
}

fn void AttrChecker.run(AttrChecker* ac, Node* root)
{
    ac.walk(root, 0);
}

fn void AttrChecker.report(AttrChecker* ac)
{
    printf("  attributes       : %d attached, %d unknown (lint), %d misuse, %d duplicates\n",
           (int)ac.attached, (int)ac.unknown, (int)ac.misuse, (int)ac.duplicates);
}
