// ============================================================================
// pfront_dump.c3 — the final AST renderer
// ----------------------------------------------------------------------------
// `--dump-ast` prints the tree as the PARSER built it, which is the right
// thing when debugging the parser and the wrong thing for everything else.
// By the time the front end is done the tree has been rewritten by the
// partial evaluator, the term rewriter, the e-graph and the optimizer, and
// every one of those passes attached information that the plain dump throws
// away.
//
// `--emit-ast` prints the FINAL tree with everything the front end learned:
//
//   * resolution      — which declaration each identifier binds to
//   * effects         — the inferred effect row, as symbols
//   * provenance      — SYN marks a node the compiler synthesised, so a
//                       folded constant is visibly not what the user typed
//   * literal values  — after folding, so `2*3+4` shows as `7`
//   * flags           — mut / pub / exhaustive / tail
//
// Two output shapes, because they serve different readers:
//
//   TREE  — indented, for a human reading the structure.
//   SEXP  — a fully parenthesised S-expression on one line per top-level
//           declaration, for a machine. This is the form the middle end
//           will consume, and it is stable enough to diff between builds,
//           which is what makes an optimization regression visible.
//
// The renderer is deliberately total: every NodeKind has a case, and unknown
// kinds print their numeric id rather than silently rendering as nothing. A
// dump that quietly omits a node is worse than no dump, because it makes a
// tree look correct when it is not.
// ============================================================================

module pfront_dump;

import pfront_core;
import pfront_lex;

alias Node  = pfront_core::PNode;
alias Nk    = pfront_core::NodeKind;
alias Tk    = pfront_lex::TokenType;

extern fn int printf(char* fmt, ...);
extern fn int snprintf(char* buf, usz n, char* fmt, ...);
extern fn int strcmp(char* a, char* b);

const int DUMP_MAX_DEPTH = 200;

// ── Operator spelling ───────────────────────────────────────────────────────
// The parser stores the operator as a raw token id. Printing the id would
// make the dump unreadable, so map it back to source syntax.
fn char* op_text(int op)
{
    switch ((Tk)op)
    {
        case TOKEN_PLUS:          return "+";
        case TOKEN_MINUS:         return "-";
        case TOKEN_STAR:          return "*";
        case TOKEN_SLASH:         return "/";
        case TOKEN_PERCENT:       return "%";
        case TOKEN_AMP:           return "&";
        case TOKEN_PIPE:          return "|";
        case TOKEN_XOR:           return "^";
        case TOKEN_LSHIFT:        return "<<";
        case TOKEN_RSHIFT:        return ">>";
        case TOKEN_AMPAMP:        return "&&";
        case TOKEN_PIPEPIPE:      return "||";
        case TOKEN_BANG:          return "!";
        case TOKEN_EQEQ:          return "==";
        case TOKEN_NEQ:           return "!=";
        case TOKEN_NEQ_UNI:       return "≠";
        case TOKEN_LT:            return "<";
        case TOKEN_GT:            return ">";
        case TOKEN_LTEQ:          return "<=";
        case TOKEN_GTEQ:          return ">=";
        case TOKEN_LEQ_UNI:       return "≤";
        case TOKEN_GEQ_UNI:       return "≥";
        case TOKEN_EQ:            return "=";
        case TOKEN_PLUSEQ:        return "+=";
        case TOKEN_MINUSEQ:       return "-=";
        case TOKEN_STAREQ:        return "*=";
        case TOKEN_SLASHEQ:       return "/=";
        case TOKEN_PERCENTEQ:     return "%=";
        case TOKEN_AMPEQ:         return "&=";
        case TOKEN_PIPEEQ:        return "|=";
        case TOKEN_XOREQ:         return "^=";
        case TOKEN_LSHIFTEQ:      return "<<=";
        case TOKEN_RSHIFTEQ:      return ">>=";
        case TOKEN_PLUS_PERCENT:  return "+%";
        case TOKEN_MINUS_PERCENT: return "-%";
        case TOKEN_STAR_PERCENT:  return "*%";
        case TOKEN_PLUS_PIPE:     return "+|";
        case TOKEN_MINUS_PIPE:    return "-|";
        case TOKEN_STAR_PIPE:     return "*|";
        case TOKEN_PLUS_QUESTION: return "+?";
        case TOKEN_MINUS_QUESTION:return "-?";
        case TOKEN_STAR_QUESTION: return "*?";
        case TOKEN_PIPELINE:      return "|>";
        case TOKEN_PLUSPLUS:      return "++";
        /*
         Bitwise NOT. There was NO case for this token, so it fell through to
         the `default: return "?"` below and `~(al - 1i64)` printed as
         `?(al - 1i64)` -- an undefined name at re-parse, on a line that read
         like a typo rather than a printer bug. The default arm is a silent
         trap: any operator token added later without a case here degrades to
         "?" instead of failing loudly. It stays, because a printer must
         produce something, but every token in `infix_prec` and every prefix
         operator now has an explicit case.
        */
        case TOKEN_TILDE:         return "~";
        // Keywords used as infix operators, and the operators that only appear
        // in a few corners of the grammar. Every token `sp_prec` assigns a
        // precedence to needs a spelling here, or the printer emits `?` and the
        // round-trip re-parses an undefined name: `¬ p and ¬ q` printed as
        // `¬p ? ¬q`. `tests/pfront/test_printer_operators.py` holds the two
        // lists together so the next operator cannot repeat it.
        case TOKEN_KW_AND:        return "and";
        case TOKEN_KW_OR:         return "or";
        case TOKEN_KW_AS:         return "as";
        case TOKEN_ELEMENT:       return "\u2208";
        case TOKEN_AT:            return "@";
        case TOKEN_DOTDOT:        return "..";
        case TOKEN_DOTDOTEQ:      return "..=";
        // `¬` is type negation in a type position and a prefix `not` in an
        // expression; either way it is the token that was written, and a
        // printer that answers "?" invents a character the language does not
        // have (re-parse then reports an undefined name on a line that looks
        // like a typo). `tests/pfront/141_unary_operands.pie` was the case.
        case TOKEN_NEGATION:      return "\u00ac";
        default:                  return "?";
    }
}

// ── Effect row ──────────────────────────────────────────────────────────────
fn void print_effects(ulong e)
{
    if (e == pfront_core::EFF_PURE) { return; }
    printf(" ![");
    bool first = true;
    if ((e & pfront_core::EFF_IO) != 0)      { printf("IO");                first = false; }
    if ((e & pfront_core::EFF_ALLOC) != 0)   { if (!first) { printf(","); } printf("Alloc");  first = false; }
    if ((e & pfront_core::EFF_UNSAFE) != 0)  { if (!first) { printf(","); } printf("Unsafe"); first = false; }
    if ((e & pfront_core::EFF_UB) != 0)      { if (!first) { printf(","); } printf("UB");     first = false; }
    if ((e & pfront_core::EFF_PANIC) != 0)   { if (!first) { printf(","); } printf("Panic");  first = false; }
    if ((e & pfront_core::EFF_DIVERGE) != 0) { if (!first) { printf(","); } printf("Diverge"); }
    printf("]");
}

fn void indent_by(int n)
{
    for (int i = 0; i < n; i++) { printf("  "); }
}

// ── Literal payload ─────────────────────────────────────────────────────────
// Printed for the kinds that carry one. After the optimizer has run this is
// where a folded constant becomes visible: the node prints its VALUE, and the
// SYN marker says the compiler put it there.
fn void print_payload(Node* n, pfront_core::Interner* it)
{
    switch (n.kind)
    {
        case N_EXPR_INT:
            printf(" %lld", (long)n.p.ival);
            if (n.p.width != 0) { printf("%s%d", n.p.is_signed ? "i" : "u", (int)n.p.width); }
        case N_EXPR_FLOAT:
            printf(" %f", n.p.fval);
        case N_EXPR_BOOL:
            printf(" %s", n.p.ival != 0 ? "true" : "false");
        case N_EXPR_CHAR:
            printf(" '\\u%04x'", (int)n.p.ival);
        case N_EXPR_STRING:
            printf(" \"");
            if (n.p.sptr != null)
            {
                // Cap the echo: a long string literal would drown the dump.
                usz cap = n.p.slen > 32 ? (usz)32 : n.p.slen;
                for (usz i = 0; i < cap; i++)
                {
                    char c = n.p.sptr[i];
                    if (c == '\n') { printf("\\n"); }
                    else if (c == '\t') { printf("\\t"); }
                    else if (c == '"') { printf("\\\""); }
                    else { printf("%c", c); }
                }
                if (n.p.slen > 32) { printf("..."); }
            }
            printf("\"");
        case N_EXPR_BINARY:
        case N_EXPR_UNARY:
        case N_STMT_ASSIGN:
        case N_STMT_COMPOUND_ASSIGN:
        case N_EXPR_ASSIGN:
            printf(" %s", op_text(n.p.op));
        default:
            break;
    }
}

// ── Flags ───────────────────────────────────────────────────────────────────
fn void print_flags(Node* n)
{
    uint f = n.flags;
    if ((f & pfront_core::NF_PUB) != 0)        { printf(" pub"); }
    if ((f & pfront_core::NF_MUT) != 0)        { printf(" mut"); }
    if ((f & pfront_core::NF_SYNTHETIC) != 0)  { printf(" SYN"); }
    if ((f & pfront_core::NF_EXHAUSTIVE) != 0) { printf(" exh"); }
    if ((f & pfront_core::NF_VARIADIC) != 0)   { printf(" ..."); }
    if ((f & pfront_core::NF_EXTERN) != 0)     { printf(" extern"); }
    if ((f & pfront_core::NF_TAIL) != 0)       { printf(" tail"); }
    if ((f & pfront_core::NF_NOESCAPE) != 0)   { printf(" noescape"); }
    if ((f & pfront_core::NF_DENSE_SWITCH) != 0) { printf(" dense"); }
    if ((f & pfront_core::NF_PURE_FN) != 0)    { printf(" pure"); }
    if ((f & pfront_core::NF_READONLY_PARAM) != 0) { printf(" readonly"); }
    if ((f & pfront_core::NF_INDEPENDENT) != 0) { printf(" indep"); }
    if ((f & pfront_core::NF_REDUCTION) != 0) { printf(" reduction"); }
    if ((f & pfront_core::NF_RECURSIVE_TY) != 0) { printf(" recursive"); }
    if ((f & pfront_core::NF_ERROR) != 0)      { printf(" ERR"); }
}

// ════════════════════════════════════════════════════════════════════════════
// TREE FORM
// ════════════════════════════════════════════════════════════════════════════

struct DumpStats
{
    usz nodes;
    usz synthetic;
    usz resolved;
    usz unresolved;
    usz max_depth;
}

fn void DumpStats.init(DumpStats* s)
{
    s.nodes = 0; s.synthetic = 0; s.resolved = 0;
    s.unresolved = 0; s.max_depth = 0;
}

fn void dump_tree(Node* n, pfront_core::Interner* it, int depth, DumpStats* st)
{
    if (n == null) { return; }
    if (depth > DUMP_MAX_DEPTH)
    {
        indent_by(depth);
        printf("... (depth limit)\n");
        return;
    }

    st.nodes = st.nodes + 1;
    if ((usz)depth > st.max_depth) { st.max_depth = (usz)depth; }
    if ((n.flags & pfront_core::NF_SYNTHETIC) != 0) { st.synthetic = st.synthetic + 1; }

    indent_by(depth);
    printf("%s", pfront_core::kind_name(n.kind));

    if (n.name_id != 0 && it != null)
    {
        char* nm = it.text(n.name_id);
        if (nm != null) { printf(" '%s'", nm); }
    }

    print_payload(n, it);
    print_flags(n);
    print_effects(n.effects);

    // Resolution: the single most useful thing to see, because an
    // accidentally-unresolved name is the most common front-end bug.
    if (n.kind == Nk.N_EXPR_IDENT)
    {
        if (n.resolved != null)
        {
            st.resolved = st.resolved + 1;
            printf(" -> %s", pfront_core::kind_name(n.resolved.kind));
            if (n.resolved.name_id != 0 && it != null)
            {
                char* rn = it.text(n.resolved.name_id);
                if (rn != null) { printf(" '%s'", rn); }
            }
            printf("#%d", (int)n.resolved.id);
        }
        else if ((n.flags & pfront_core::NF_RESOLVED) != 0)
        {
            // Module-path segment: resolved, but to a module rather than a
            // declaration. Not an error, and not counted as unresolved.
            st.resolved = st.resolved + 1;
            printf(" -> module");
        }
        else
        {
            st.unresolved = st.unresolved + 1;
            printf(" -> UNRESOLVED");
        }
    }

    printf("  @%d:%d\n", n.line, n.col);

    if (n.type_ann != null)
    {
        indent_by(depth + 1);
        printf(": ");
        printf("%s\n", pfront_core::kind_name(n.type_ann.kind));
        dump_tree(n.type_ann, it, depth + 2, st);
    }

    for (usz i = 0; i < n.child_count; i++)
    {
        dump_tree(n.children[i], it, depth + 1, st);
    }
}

// ════════════════════════════════════════════════════════════════════════════
// S-EXPRESSION FORM
// ════════════════════════════════════════════════════════════════════════════
// Machine-readable and diffable. One top-level declaration per line means a
// change to one function shows as a one-line diff instead of reflowing the
// whole file, which is what makes this usable as an optimization regression
// baseline.

fn void dump_sexp(Node* n, pfront_core::Interner* it, int depth)
{
    if (n == null) { printf("()"); return; }
    if (depth > DUMP_MAX_DEPTH) { printf("(...)"); return; }

    printf("(%s", pfront_core::kind_name(n.kind));

    if (n.name_id != 0 && it != null)
    {
        char* nm = it.text(n.name_id);
        if (nm != null) { printf(" %s", nm); }
    }

    switch (n.kind)
    {
        case N_EXPR_INT:   printf(" %lld", (long)n.p.ival);
        case N_EXPR_BOOL:  printf(" %s", n.p.ival != 0 ? "true" : "false");
        case N_EXPR_FLOAT: printf(" %f", n.p.fval);
        case N_EXPR_BINARY:
        case N_EXPR_UNARY: printf(" %s", op_text(n.p.op));
        default: break;
    }

    if ((n.flags & pfront_core::NF_SYNTHETIC) != 0) { printf(" :syn"); }
    if (n.effects != pfront_core::EFF_PURE) { print_effects(n.effects); }

    /*
     `type_ann` is not a child, and this function used to print only children.

     The result: the s-expression dump silently dropped every type annotation in
     the program. Measured:

         fn f : i64 -> bool
           | a -> a > 0i64

         --emit-ast    fn 'f'  : ty-fn -> ty-name 'i64', ty-name 'bool'
         --emit-sexp   (fn f (clause (pat-ident a) (block (binary > ...))))

     ...and `type Age = i64` printed as `(type Age)` with the target gone, which
     is indistinguishable from an alias with no target at all. Anyone reading
     the sexp to answer "did this parse?" would conclude the annotation or the
     alias target had been lost -- a false report about a correct tree.

     The tree dump above already handles `type_ann`; this makes the sexp dump
     agree with it. It is emitted inside the node's own parentheses so the shape
     stays "(kind name [:syn] [types] children...)".
    */
    if (n.type_ann != null)
    {
        printf(" ");
        dump_sexp(n.type_ann, it, depth + 1);
    }

    for (usz i = 0; i < n.child_count; i++)
    {
        printf(" ");
        dump_sexp(n.children[i], it, depth + 1);
    }
    printf(")");
}

// ── Entry point ─────────────────────────────────────────────────────────────
fn void emit_ast(Node* root, pfront_core::Interner* it, char* path, bool sexp)
{
    if (root == null) { return; }

    if (sexp)
    {
        printf("=== final AST, s-expression (%s) ===\n", path);
        for (usz i = 0; i < root.child_count; i++)
        {
            dump_sexp(root.children[i], it, 0);
            printf("\n");
        }
        return;
    }

    printf("=== final AST, post-optimization (%s) ===\n", path);
    printf("--- legend: SYN = compiler-synthesised   -> = resolves to   ![] = effects\n");

    DumpStats st;
    st.init();
    dump_tree(root, it, 0, &st);

    printf("--- %d nodes, depth %d, %d synthetic, %d resolved, %d unresolved\n",
           (int)st.nodes, (int)st.max_depth, (int)st.synthetic,
           (int)st.resolved, (int)st.unresolved);
}

// ════════════════════════════════════════════════════════════════════════════
// SOURCE PRINTER
// ════════════════════════════════════════════════════════════════════════════
//
// `--print-src` re-emits the tree as `.pie` SOURCE, not as a debug dump. The
// difference is the whole point: a dump is for reading, printed source can be
// fed BACK to the parser, which makes the round-trip property testable:
//
//     parse(print(parse(src))) == parse(src)
//
// The fingerprint that property compares (structural, ignoring spans and
// synthetic provenance) is in pfront_srcprint.c3.
//
// ── Why this is not a formatter ────────────────────────────────────────────
//
// `--fmt` (pfront_fmt.c3, 2,697 lines) rewrites the BATCH of original text:
// it preserves comments, keeps the author's line breaks where it can, and
// normalises layout. It is a formatter, and it is allowed to see the source
// bytes.
//
// This printer never sees the source bytes. It sees only the PNode tree, so
// comments are gone (they are not nodes), and every choice here is a choice
// that must be valid syntax rather than a choice that is faithful to the
// author. That constraint is what makes it a correctness instrument: it can
// only succeed by emitting something the parser accepts.
//
// ── Layout discipline ──────────────────────────────────────────────────────
//
// Pride is layout-sensitive. Two independent hazards, both load-bearing:
//
//   1. A continuation line must not begin with `*`, `&`, `-` or `+` at the
//      statement's indentation -- the lexer reads that as a new statement,
//      not a continuation (SYNTAX.md §1.2).
//   2. An indented block must be followed by material at the dedented level.
//
// The printer sidesteps both by emitting ONE STATEMENT PER LINE and never
// wrapping a long expression across lines. Line length is not a goal here;
// re-parseability is. Where a construct would have to wrap, the printer
// prefers `{}` blocks (which are newline-insensitive) over layout blocks.

// ── Output ──────────────────────────────────────────────────────────────────
//
// Buffered, because printf per token is slow enough to matter over a
// 100k-line corpus and because the caller wants the byte length for the
// round-trip report.

const usz SP_OUT_CAP = 8 * 1024 * 1024;

struct SrcOut
{
    char* buf;
    usz   len;
    usz   cap;
    int   indent;
    bool  at_line_start;
    bool  oom;
    usz   truncated_reports;
}

fn void SrcOut.init(SrcOut* o)
{
    // The buffer is static: one printer runs at a time and the process is
    // short lived. A heap buffer would need a lifetime rule for no gain.
    static char[SP_OUT_CAP] storage;
    o.buf = &storage[0];
    o.len = 0;
    o.cap = SP_OUT_CAP;
    o.indent = 0;
    o.at_line_start = true;
    o.oom = false;
    o.truncated_reports = 0;
    if (SP_OUT_CAP > 0) { o.buf[0] = 0; }
}

fn void SrcOut.putb(SrcOut* o, char c)
{
    if (o.len + 1 >= o.cap) { o.oom = true; return; }
    o.buf[o.len] = c;
    o.len = o.len + 1;
    o.buf[o.len] = 0;
}

fn void SrcOut.puts(SrcOut* o, char* s)
{
    if (s == null) { return; }
    usz i = 0;
    while (s[i] != 0)
    {
        o.putb(s[i]);
        i = i + 1;
    }
}

fn void SrcOut.putn(SrcOut* o, char* s, usz n)
{
    for (usz i = 0; i < n; i++) { o.putb(s[i]); }
}

// Unsigned decimal. `put_int` takes a signed value, so an unsigned literal
// above INT64_MAX would come out negated; this prints the bits as written.
fn void SrcOut.put_uint(SrcOut* o, ulong u)
{
    char[32] tmp;
    int n = 0;
    if (u == 0) { o.putb('0'); return; }
    while (u > 0 && n < 31)
    {
        tmp[n] = (char)('0' + (char)(u % 10));
        u = u / 10;
        n = n + 1;
    }
    while (n > 0) { n = n - 1; o.putb(tmp[n]); }
}

fn void SrcOut.put_int(SrcOut* o, long v)
{
    char[32] tmp;
    int n = 0;
    bool neg = v < 0;
    ulong u = neg ? (ulong)(-v) : (ulong)v;
    if (u == 0) { o.putb('0'); return; }
    while (u > 0 && n < 31)
    {
        tmp[n] = (char)('0' + (char)(u % 10));
        u = u / 10;
        n = n + 1;
    }
    if (neg) { o.putb('-'); }
    while (n > 0) { n = n - 1; o.putb(tmp[n]); }
}

// Two-space indent, matching the corpus convention.
fn void SrcOut.newline(SrcOut* o)
{
    o.putb('\n');
    o.at_line_start = true;
}

fn void SrcOut.indent_to_here(SrcOut* o)
{
    if (!o.at_line_start) { return; }
    for (int i = 0; i < o.indent; i++) { o.putb(' '); o.putb(' '); }
    o.at_line_start = false;
}

// A token of source text. Never starts a line with a continuation hazard
// because the caller has already emitted the statement prefix.
fn void SrcOut.tok(SrcOut* o, char* s)
{
    o.indent_to_here();
    o.puts(s);
}

fn void SrcOut.sp(SrcOut* o)
{
    // Collapse: never emit a trailing space, never start a line with one.
    if (o.at_line_start) { return; }
    if (o.len > 0)
    {
        char last = o.buf[o.len - 1];
        if (last == ' ' || last == '\n' || last == '(' || last == '[') { return; }
    }
    o.putb(' ');
}

// A statement: indented, terminated by a newline.
fn void SrcOut.put_double(SrcOut* o, double v)
{
    // %.17g is the shortest format that round-trips every double exactly, so
    // a printed float re-parses to the identical value. A shorter format
    // would "look nicer" and break the round-trip property on some inputs.
    char[64] tmp;
    int n = snprintf(&tmp[0], 64, "%.17g", v);
    if (n < 0) { o.tok("0.0"); return; }
    usz len = (usz)n;
    if (len >= 64) { len = 63; }
    // Force a decimal point so the lexer reads it as a float, not an int.
    bool has_dot = false;
    for (usz i = 0; i < len; i++)
    {
        if (tmp[i] == '.' || tmp[i] == 'e' || tmp[i] == 'E') { has_dot = true; }
    }
    o.indent_to_here();
    o.putn(&tmp[0], len);
    if (!has_dot) { o.puts(".0"); }
}

fn void SrcOut.stmt_begin(SrcOut* o)
{
    o.indent_to_here();
}

// ── Precedence ──────────────────────────────────────────────────────────────
//
// Mirrors `infix_prec` in pfront_parse.c3. Duplicated rather than exported
// because the parser's copy is a private function and because a printer that
// silently disagreed with the parser about precedence would emit source that
// re-parses to a different tree -- the exact failure the round-trip test
// exists to catch. If the two ever drift, the test fails, and that failure is
// the signal to reconcile them.
fn int sp_prec(int op)
{
    switch ((Tk)op)
    {
        case TOKEN_PLUSPLUS:      return 1;
        case TOKEN_PIPELINE:      return 2;
        case TOKEN_KW_OR:
        case TOKEN_PIPEPIPE:      return 3;
        case TOKEN_KW_AND:
        case TOKEN_AMPAMP:        return 4;
        case TOKEN_EQEQ:
        case TOKEN_NEQ:
        case TOKEN_NEQ_UNI:       return 5;
        case TOKEN_LT:
        case TOKEN_LTEQ:
        case TOKEN_GT:
        case TOKEN_GTEQ:
        case TOKEN_GEQ_UNI:
        case TOKEN_LEQ_UNI:
        case TOKEN_ELEMENT:       return 6;
        case TOKEN_PIPE:          return 7;
        case TOKEN_XOR:           return 8;
        case TOKEN_AMP:           return 9;
        case TOKEN_LSHIFT:
        case TOKEN_RSHIFT:        return 10;
        case TOKEN_DOTDOT:
        case TOKEN_DOTDOTEQ:      return 11;
        case TOKEN_PLUS:
        case TOKEN_MINUS:
        case TOKEN_PLUS_QUESTION:
        case TOKEN_MINUS_QUESTION:
        case TOKEN_PLUS_PERCENT:
        case TOKEN_MINUS_PERCENT:
        case TOKEN_PLUS_PIPE:
        case TOKEN_MINUS_PIPE:    return 12;
        case TOKEN_STAR:
        case TOKEN_SLASH:
        case TOKEN_PERCENT:
        case TOKEN_STAR_QUESTION:
        case TOKEN_STAR_PERCENT:
        case TOKEN_STAR_PIPE:
        case TOKEN_AT:            return 13;
        case TOKEN_KW_AS:         return 14;
        default:                  return 0;
    }
}

// Is this node a type? Same ordinal range check the stats pass uses; kept
// local so the printer does not depend on which translation unit is linked.
fn bool is_type_node(Node* n)
{
    if (n == null) { return false; }
    int ki = (int)n.kind;
    return ki >= (int)Nk.N_TY_NAME && ki <= (int)Nk.N_TY_REFINE;
}

// Precedence of a node used as an operand. Anything that is not a binary
// operator binds tighter than every binary operator, so it never needs
// parentheses.
fn int sp_node_prec(Node* n)
{
    if (n == null) { return 100; }
    if (n.kind == Nk.N_EXPR_BINARY) { return sp_prec(n.p.op); }
    /*
     A CAST is 14 (the `as` level), not 100. It has to be, because a postfix
     operation binds tighter than `as`: `((x) as *u64)[0]` is an index of a
     cast, while `x as *u64[0]` is a cast to an ARRAY OF POINTERS. Treating the
     cast as primary emitted the second and the argument list then closed early
     (E1030 in stdlib/hash.pie). The pointer case in N_TY_PTR is the mirror of
     this and both are needed.
    */
    if (n.kind == Nk.N_EXPR_CAST) { return 14; }
    /*
     A STRUCT LITERAL is 99: one below the postfix level, so a receiver that is
     a struct literal gets the parentheses `(Pt { x: 3 }).x` the parser needs,
     while a struct literal standing on its own, or as a plain operand, keeps
     the spelling it had. Printed bare, `wide(Pt { x: 3 }).y` re-parsed as a
     call whose argument list closed at the wrong brace (E1030, probe.pie).
    */
    if (n.kind == Nk.N_EXPR_STRUCT_LIT) { return 99; }
    /*
     A block-shaped expression is 99 for the same reason: `if c { a } else { b }
     .method()` binds the dot to the WHOLE if-expression in source, but printed
     bare the receiver ended at the `}` and the re-parse read the postfix as a
     stray token (E1050, m01_value_receiver_shapes.pie). At 99 the postfix
     contexts parenthesise it as `(if ... { } else { }).method()`.
    */
    if (n.kind == Nk.N_EXPR_IF || n.kind == Nk.N_EXPR_MATCH
        || n.kind == Nk.N_BLOCK) { return 99; }
    return 100;
}

// Emit a subexpression, parenthesising only when its precedence is below the
// context's. Equal precedence on the right of a left-associative operator also
// needs parens: `a - (b - c)` is not `a - b - c`.
fn void sp_expr_prec(Node* n, pfront_core::Interner* it, int min_prec, SrcOut* o, bool right_side)
{
    if (n == null) { o.tok("()"); return; }
    int p = sp_node_prec(n);
    bool need = p < min_prec;
    if (right_side && p == min_prec && p < 100) { need = true; }
    if (need)
    {
        o.tok("(");
        sp_expr(n, it, 0, o);
        o.tok(")");
    }
    else
    {
        sp_expr(n, it, min_prec, o);
    }
}

fn char* sp_name(Node* n, pfront_core::Interner* it)
{
    if (n == null || n.name_id == 0 || it == null) { return null; }
    return it.text(n.name_id);
}

// ── Literals ────────────────────────────────────────────────────────────────
//
// A literal must print back to the same VALUE. Integer width and signedness
// are part of the value in a language where `3i64` and `3` differ, so they
// are re-emitted as a suffix when the parser recorded them.
fn void sp_int_literal(Node* n, SrcOut* o)
{
    /*
     `p.ival` is an ulong, so BOTH readings live in it and the node has to say
     which one it is a literal of. Printing every value through put_int
     reinterpreted the bits as signed: `18446744073709551615u64` came out as
     `-1u64`, a different constant that happened to typecheck, so no gate
     complained. Unsigned values print unsigned.

     INT64_MIN is the other shape that cannot be written as one literal: the
     magnitude overflows the signed range before the negation is applied, which
     is why stdlib/math/consts.pie spells it `-9223372036854775807i64 - 1i64`.
     The folded value has to be spelled the same way or re-parsing refuses the
     file with E3034 ("constant expression overflows").
    */
    ulong u = n.p.ival;
    if (!n.p.is_signed && n.p.width != 0)
    {
        o.put_uint(u);
    }
    else if ((long)u == -9223372036854775807L - 1)
    {
        o.tok("(-9223372036854775807 - 1)");
        if (n.p.width != 0) { o.tok(n.p.is_signed ? "i64" : "u64"); }
        return;
    }
    else
    {
        o.put_int((long)u);
    }
    if (n.p.width != 0)
    {
        o.putb(n.p.is_signed ? 'i' : 'u');
        o.put_int((long)n.p.width);
    }
}

fn bool sp_is_ident_char(char c)
{
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
        || (c >= '0' && c <= '9') || c == '_';
}

// Print a string literal's bytes with the escapes the lexer accepts, so the
// re-parsed literal has identical contents. Anything outside printable ASCII
// becomes \xNN rather than raw bytes: the printer does not know the file's
// encoding, and emitting a raw high byte is how a round trip acquires
// mojibake.
fn void sp_escaped_bytes(SrcOut* o, char* s, usz len, char quote)
{
    o.putb(quote);
    for (usz i = 0; i < len; i++)
    {
        char c = s[i];
        if (c == quote)      { o.putb('\\'); o.putb(c); }
        else if (c == '\\')  { o.puts("\\\\"); }
        else if (c == '\n')  { o.puts("\\n"); }
        else if (c == '\t')  { o.puts("\\t"); }
        else if (c == '\r')  { o.puts("\\r"); }
        else if (c == 0)     { o.puts("\\0"); }
        else if (c < 32 || c == 127)
        {
            o.puts("\\x");
            const char* HEX = "0123456789abcdef";
            o.putb(HEX[((int)c >> 4) & 0xf]);
            o.putb(HEX[(int)c & 0xf]);
        }
        else if ((char)c >= 128)
        {
            // Keep valid UTF-8 intact; escape only bytes that cannot be valid
            // on their own. A continuation byte with no lead is the case that
            // would otherwise corrupt on re-parse.
            o.putb(c);
        }
        else { o.putb(c); }
    }
    o.putb(quote);
}

// ── Expression printer ──────────────────────────────────────────────────────

fn void sp_expr(Node* n, pfront_core::Interner* it, int min_prec, SrcOut* o)
{
    if (n == null) { o.tok("()"); return; }

    /*
     A clause body is an expression POSITION but the parser stores whatever it
     parsed, which for `| (h, b) -> h.value = ...` is an assignment statement.
     Routing statement kinds to the statement printer here keeps that shape
     representable instead of falling into the unprintable default.
    */
    if (n.kind == Nk.N_STMT_ASSIGN || n.kind == Nk.N_STMT_COMPOUND_ASSIGN)
    {
        sp_assignment_as_expr(n, it, o);
        return;
    }
    /*
     Control statements in expression position: `if c then break`, and the
     `if ... then return v` form. The parser puts the statement node where an
     expression belongs, and sp_expr had no case, so an `if` whose arm was a
     break printed as "(break /* unprintable */)" inside braces.
    */
    if (n.kind == Nk.N_STMT_BREAK)
    {
        o.tok("break");
        if (n.child_count > 0) { o.tok(" "); sp_expr(n.children[0], it, 0, o); }
        return;
    }
    if (n.kind == Nk.N_STMT_CONTINUE) { o.tok("continue"); return; }
    // A `let` written as a clause body (`| f -> let h : T = f`): the parser keeps
    // the declaration where the expression goes; print it as the declaration.
    if (n.kind == Nk.N_DECL_LET)
    {
        sp_stmt(n, it, o);
        return;
    }
    if (n.kind == Nk.N_STMT_RETURN)
    {
        o.tok("return");
        if (n.child_count > 0) { o.tok(" "); sp_expr(n.children[0], it, 0, o); }
        return;
    }

    switch (n.kind)
    {
        /*
         A BLOCK in expression position: the last statement's value is the
         block's value. sp_expr had no case for it, so a clause body written as
         a statement block printed as the unprintable placeholder -- the round
         trip caught it, which is the reason the placeholder is loud.
        */
        case N_BLOCK:
        {
            o.tok("{");
            if (n.child_count == 0) { o.tok("}"); }
            else
            {
                o.indent = o.indent + 1;
                o.newline();
                for (usz i = 0; i < n.child_count; i++)
                {
                    sp_stmt(n.children[i], it, o);
                }
                o.indent = o.indent - 1;
                o.indent_to_here();
                o.tok("}");
            }
        }
        case N_EXPR_INT:    o.indent_to_here(); sp_int_literal(n, o);
        case N_EXPR_FLOAT:
            o.indent_to_here();
            o.put_double(n.p.fval);
        case N_EXPR_BOOL:   o.tok(n.p.ival != 0 ? "true" : "false");
        case N_EXPR_NULL:   o.tok("null");
        case N_EXPR_UNIT:   o.tok("()");
        case N_EXPR_CHAR:
            o.indent_to_here();
            sp_escaped_bytes(o, n.p.sptr, n.p.slen > 0 ? n.p.slen : 0, '\'');
        case N_EXPR_STRING:
            // The parser keeps the RAW token text (quotes and escapes as
            // written; lit_decode reads it), so the printer re-emits it verbatim.
            // A C string's token starts one byte later (after the `c`), so
            // that prefix is written back.
            o.indent_to_here();
            if (n.p.aux == 4) { o.putb('c'); }
            o.putn(n.p.sptr, n.p.slen);
        case N_EXPR_BYTES:
            o.tok("b\"");
            o.putn(n.p.sptr, n.p.slen);
            o.putb('"');
        case N_EXPR_IDENT:
        {
            char* nm = sp_name(n, it);
            o.tok(nm != null ? nm : "_unnamed");
        }
        case N_EXPR_SELF:   o.tok("self");
        case N_EXPR_UNARY:
        {
            // `not` is the keyword spelling; the token carries which was used.
            if ((Tk)n.p.op == TOKEN_KW_NOT) { o.tok("not "); }
            else
            {
                o.tok(op_text(n.p.op));
                // `*` and `&` as prefix bind tighter than a binary operand, so
                // no space; `-`/`!` read better with none either, and the
                // lexer needs no space to separate them from a following
                // operator only when the operand is another operator, which
                // the parenthesising above already covers.
            }
            sp_expr_prec(n.children[0], it, 15, o, false);
        }
        case N_EXPR_BINARY:
        {
            int p = sp_prec(n.p.op);
            /*
             Both operands are printed at the operator's own precedence level.
             sp_expr_prec parenthesises a child whose precedence is STRICTLY
             LOOSER than the level it is printed at, and (right_side only) a
             child at the SAME level, which is what makes left-associative
             operators come out left-leaning.

             Worth stating because it is easy to over-correct here: a `+` tree
             under `&` does NOT need parentheses, because `&` is level 9 and
             `+` is level 12 -- `n + al - 1i64 & ~(al - 1i64)` already
             re-parses as `(n + al - 1i64) & ~(al - 1i64)`. An earlier version
             of this comment claimed that case was broken; it was not. The
             operator that WAS broken on the same line was `~`, which op_text
             had no case for (see there).
            */
            sp_expr_prec(n.children[0], it, p, o, false);
            o.sp();
            o.tok(op_text(n.p.op));
            o.sp();
            sp_expr_prec(n.children[1], it, p, o, true);
        }
        case N_EXPR_CALL:
        {
            sp_expr_prec(n.children[0], it, 100, o, false);
            o.tok("(");
            sp_call_args(n.children, n.child_count, it, o, 1);
            o.tok(")");
        }
        case N_EXPR_PERFORM:
        {
            /*
             `perform AsyncIo.read(fd, &buf[0] as ptr, 128i64)`.

             Children: child 0 is the effect path (N_MODULE_PATH), the rest are
             the ARGUMENTS -- not a callee followed by args. There was no case
             for this kind at all, so it printed through the fallback as
             `perform (module-path /* unprintable */)`, losing the operation and
             every argument.
            */
            o.tok("perform ");
            if (n.child_count > 0)
            {
                Node* path = n.children[0];
                if (path.kind == Nk.N_MODULE_PATH || path.kind == Nk.N_TY_PATH)
                {
                    for (usz j = 0; j < path.child_count; j++)
                    {
                        if (j > 0) { o.tok("."); }
                        char* seg = sp_name(path.children[j], it);
                        o.tok(seg != null ? seg : "_");
                    }
                }
                else { sp_expr(path, it, 0, o); }
            }
            if (n.child_count > 1)
            {
                o.tok("(");
                sp_call_args(n.children, n.child_count, it, o, 1);
                o.tok(")");
            }
            else
            {
                // `perform E.op` with no operand list is legal and means the
                // empty argument list; printing no parens at all re-parsed as
                // a bare path expression.
                o.tok("()");
            }
        }
        case N_EXPR_GENERIC_CALL:
        {
            // `f<T>(args)`: the parser keeps child 0 as the callee and any
            // type arguments after it.
            sp_expr_prec(n.children[0], it, 100, o, false);
            o.tok("<");
            bool first = true;
            for (usz i = 1; i < n.child_count; i++)
            {
                if (!first) { o.tok(", "); }
                sp_type(n.children[i], it, o);
                first = false;
            }
            o.tok(">(");
            o.tok(")");
        }
        case N_EXPR_METHOD:
        {
            sp_expr_prec(n.children[0], it, 100, o, false);
            o.tok(".");
            char* nm = sp_name(n, it);
            o.tok(nm != null ? nm : "_m");
            o.tok("(");
            sp_call_args(n.children, n.child_count, it, o, 1);
            o.tok(")");
        }
        case N_EXPR_FIELD:
        {
            sp_expr_prec(n.children[0], it, 100, o, false);
            o.tok(".");
            char* nm = sp_name(n, it);
            if (nm != null) { o.tok(nm); }
            else { o.put_int((long)n.p.ival); }   // numeric tuple index
        }
        case N_EXPR_INDEX:
        {
            sp_expr_prec(n.children[0], it, 100, o, false);
            o.tok("[");
            sp_expr(n.children[1], it, 0, o);
            o.tok("]");
        }
        case N_EXPR_SLICE:
        {
            sp_expr_prec(n.children[0], it, 100, o, false);
            o.tok("[");
            sp_expr(n.children[1], it, 0, o);
            o.tok((n.p.aux != 0) ? "..=" : "..");
            if (n.child_count > 2) { sp_expr(n.children[2], it, 0, o); }
            o.tok("]");
        }
        case N_EXPR_CAST:
        {
            sp_expr_prec(n.children[0], it, 14, o, false);
            o.tok(" as ");
            // The target type is the node's ANNOTATION; child[0] is the value.
            if (n.type_ann != null) { sp_type(n.type_ann, it, o); }
            else if (n.child_count > 1) { sp_type(n.children[1], it, o); }
            else { o.tok("i64"); }
        }
        case N_EXPR_TUPLE:
        {
            o.tok("(");
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { o.tok(", "); }
                sp_expr(n.children[i], it, 0, o);
            }
            if (n.child_count == 1) { o.tok(","); }   // one-element tuple
            o.tok(")");
        }
        case N_EXPR_ARRAY:
        {
            o.tok("[");
            // `[v; n]` is a FILL: two children, and p.aux distinguishes it
            // from a two-element array literal. pfront_parse sets aux for the
            // fill form.
            if (n.child_count == 2 && n.p.aux != 0)
            {
                sp_expr(n.children[0], it, 0, o);
                o.tok("; ");
                sp_expr(n.children[1], it, 0, o);
            }
            else
            {
                for (usz i = 0; i < n.child_count; i++)
                {
                    if (i > 0) { o.tok(", "); }
                    Node* el = n.children[i];
                    sp_expr(el, it, 0, o);
                    /*
                     An element may carry a type ascription:
                         Arith.oadd [a : i32, b : i32] -> add(a, b)
                     The `: i32` lives on the element's type_ann and is part of
                     the array literal, not of any statement around it. Dropping
                     it lost the operand types of every IRDL rule.
                    */
                    // ONLY for the bare-name form the IRDL rules write. On any
                    // other element the annotation is the RESOLVED type, not
                    // source syntax: printing it produced
                    // `[&q as ShapeDyn : ShapeDyn, ...]`, which the parser then
                    // refused to close (E1042).
                    if (el.type_ann != null && el.kind == Nk.N_EXPR_IDENT)
                    {
                        o.tok(" : ");
                        sp_type(el.type_ann, it, o);
                    }
                }
            }
            o.tok("]");
        }
        case N_EXPR_STRUCT_LIT:
        {
            // Two shapes reach here: the resolved form carries the type as an
            // N_EXPR_NAME child at index 0, the unresolved form carries the
            // name in name_id. Emit `Name { f: v, ... }` -- the spelling the
            // parser accepts when the type resolves.
            usz first_field = 0;
            if (n.child_count > 0 && n.children[0].kind == Nk.N_EXPR_IDENT
                && n.children[0].name_id != 0 && n.children[0].name_id == n.name_id)
            {
                first_field = 1;
            }
            char* nm = sp_name(n, it);
            if (nm == null && n.child_count > 0)
            {
                nm = sp_name(n.children[0], it);
            }
            o.tok(nm != null ? nm : "_Struct");
            o.tok(" { ");
            for (usz i = first_field; i < n.child_count; i++)
            {
                if (i > first_field) { o.tok(", "); }
                sp_expr(n.children[i], it, 0, o);
            }
            o.tok(" }");
        }
        case N_EXPR_FIELD_INIT:
        {
            char* nm = sp_name(n, it);
            o.tok(nm != null ? nm : "_f");
            o.tok(": ");
            if (n.child_count > 0) { sp_expr(n.children[0], it, 0, o); }
        }
        case N_EXPR_WHILE:
        {
            o.tok("while ");
            sp_expr(n.children[0], it, 0, o);
            o.tok(" ");
            /*
             The body of `while c then s` is an EXPRESSION, not a block. Feeding
             it to sp_block_inline printed its children as if they were the
             statements of a block -- `os.linux.memmove(a, b, c)` became three
             lines (`os.linux;`, `a as ptr;`, `c as u64;`) and the call vanished
             (stdlib/fmt.pie). A body that is not a block is wrapped instead,
             which is what sp_if_arm already does for `if`.
            */
            sp_if_arm(n.child_count > 1 ? n.children[1] : null, it, o);
        }
        case N_EXPR_FOR:
        {
            o.tok("for ");
            if (n.child_count > 0) { sp_pattern(n.children[0], it, o); }
            o.tok(" in ");
            if (n.child_count > 1) { sp_expr(n.children[1], it, 0, o); }
            o.tok(" ");
            sp_if_arm(n.child_count > 2 ? n.children[2] : null, it, o);
        }
        case N_EXPR_LOOP:
        {
            o.tok("loop ");
            sp_if_arm(n.child_count > 0 ? n.children[0] : null, it, o);
        }
        case N_EXPR_MATCH:
        {
            // `match scrutinee { | pat -> expr }`: the brace form is
            // newline-insensitive, so it is preferred over the layout form.
            o.tok("match ");
            if (n.child_count > 0) { sp_expr(n.children[0], it, 0, o); }
            o.tok(" {");
            for (usz i = 1; i < n.child_count; i++)
            {
                Node* arm = n.children[i];
                if (arm.kind != Nk.N_MATCH_ARM) { continue; }
                o.tok(" | ");
                if (arm.child_count > 0) { sp_pattern(arm.children[0], it, o); }
                Node* guard = null;
                for (usz j = 1; j + 1 < arm.child_count; j++)
                {
                    if (arm.children[j].kind == Nk.N_GUARD) { guard = arm.children[j]; }
                }
                if (guard != null && guard.child_count > 0)
                {
                    o.tok(" if ");
                    sp_expr(guard.children[0], it, 0, o);
                }
                o.tok(" -> ");
                Node* body = arm.child_count > 0 ? arm.children[arm.child_count - 1] : null;
                if (body != null) { sp_expr(body, it, 0, o); }
                /*
                 NO `;` after an arm whose body is a brace block. The brace form
                 accepts `| p -> { ... } | q -> ...` and refuses
                 `| p -> { ... }; | q -> ...` -- "expected '}' to close match" on
                 the arm AFTER a block-bodied one, which is exactly how the
                 layout-form sources print (39_rpn_eval.pie, 90_interpreter.pie,
                 x11_actor_protocol.pie).
                */
                if (body == null || body.kind != Nk.N_BLOCK) { o.tok(";"); }
            }
            o.tok(" }");
        }
        case N_EXPR_HANDLE:
        {
            /*
             A handler arm is `| Effect.op binder... -> body`:
               child 0     the effect path (N_MODULE_PATH)
               children 1..n-1  binders (patterns)
               last child  the body
             Every binder before the body must be printed ON THE ARM, not
             folded into it -- printing only child[0] and child[1] dropped the
             continuation binder `k` and produced an arm that could not parse.
            */
            o.tok("handle ");
            if (n.child_count > 0) { sp_expr(n.children[0], it, 0, o); }
            /*
             NO BRACES. A handler's arms are a LAYOUT block:
                 handle g(1)
                   | Ask.ask i k -> k i
             The brace form `handle g(1) { | ... }` is rejected -- verified by
             compiling both spellings. This is the one construct where the
             printer's brace-everything rule is wrong, because the parser's
             handle path requires the indented form.
            */
            o.indent = o.indent + 1;
            for (usz i = 1; i < n.child_count; i++)
            {
                Node* arm = n.children[i];
                if (arm.kind != Nk.N_HANDLER_ARM) { continue; }
                o.newline();
                o.indent_to_here();
                o.tok("| ");
                if (arm.child_count > 0)
                {
                    Node* head = arm.children[0];
                    if (head.kind == Nk.N_MODULE_PATH || head.kind == Nk.N_TY_PATH)
                    {
                        for (usz j = 0; j < head.child_count; j++)
                        {
                            if (j > 0) { o.tok("."); }
                            char* nm = sp_name(head.children[j], it);
                            o.tok(nm != null ? nm : "_");
                        }
                    }
                    else { sp_pattern(head, it, o); }
                }
                // Binders: every child after the head that is a pattern and
                // not the body.
                for (usz j = 1; j + 1 < arm.child_count; j++)
                {
                    Node* b = arm.children[j];
                    if (!pfront_core::is_pattern(b.kind) && b.kind != Nk.N_MODULE_PATH) { continue; }
                    o.tok(" ");
                    sp_pattern(b, it, o);
                }
                o.tok(" -> ");
                if (arm.child_count > 1)
                {
                    sp_expr(arm.children[arm.child_count - 1], it, 0, o);
                }
                // No semicolon: a handler arm is a layout block line, not a
                // statement, and `-> k(i); }` was emitted here by an earlier
                // version because the MARKER was copied from the match arm.
            }
            o.indent = o.indent - 1;
            o.newline();
        }
        case N_EXPR_LAMBDA:
        {
            /*
             `fn (x: i64) -> i64 { body }`. The shape, measured from the dump:
               annotation  = the RESULT type
               children    = N_DECL_PARAM ... then one N_BLOCK
             Each parameter is `param 'x'` with child[0] a pattern carrying the
             parameter's type. Printing children[0] as a type produced
             `fn (param /* unprintable type */)`, which is how this was found.
            */
            o.tok("fn (");
            bool first = true;
            for (usz i = 0; i < n.child_count; i++)
            {
                Node* prm = n.children[i];
                if (prm.kind != Nk.N_DECL_PARAM && !pfront_core::is_pattern(prm.kind))
                {
                    continue;
                }
                if (!first) { o.tok(", "); }
                if (prm.kind == Nk.N_DECL_PARAM)
                {
                    char* nm = sp_name(prm, it);
                    o.tok(nm != null ? nm : "_");
                    Node* ty = prm.type_ann;
                    if (ty == null && prm.child_count > 0) { ty = prm.children[0].type_ann; }
                    if (ty != null) { o.tok(": "); sp_type(ty, it, o); }
                }
                else
                {
                    char* nm = sp_name(prm, it);
                    o.tok(nm != null ? nm : "_");
                    if (prm.type_ann != null) { o.tok(": "); sp_type(prm.type_ann, it, o); }
                }
                first = false;
            }
            o.tok(") -> ");
            if (n.type_ann != null) { sp_type(n.type_ann, it, o); }
            else { o.tok("()"); }
            o.tok(" ");
            Node* body = null;
            for (usz i = n.child_count; i > 0; i--)
            {
                if (n.children[i - 1].kind == Nk.N_BLOCK) { body = n.children[i - 1]; break; }
            }
            if (body != null) { sp_block_inline(body, it, o); }
            else { o.tok("{ }"); }
        }
        case N_EXPR_PATH:
        {
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { o.tok("."); }
                char* nm = sp_name(n.children[i], it);
                o.tok(nm != null ? nm : "_");
            }
        }
        case N_EXPR_ALLOC:
        {
            o.tok("alloc ");
            /*
             The allocated type arrives in one of three shapes depending on how
             it was written: an annotation (`alloc [i64; 1]`), a TYPE node
             (`alloc [T; n]` with a resolved element), or a bare bare
             N_EXPR_IDENT (`alloc i32`, where the name is a module-level type).
             Only the last was unhandled, and sp_type on an expression node
             printed "unprintable type".
            */
            if (n.type_ann != null) { sp_type(n.type_ann, it, o); }
            else if (n.child_count > 0)
            {
                Node* a = n.children[0];
                if (pfront_core::is_type(a.kind)) { sp_type(a, it, o); }
                else if (a.kind == Nk.N_EXPR_IDENT)
                {
                    char* nm = sp_name(a, it);
                    o.tok(nm != null ? nm : "u8");
                }
                else { sp_expr(a, it, 0, o); }
            }
            else { o.tok("u8"); }
        }
        case N_EXPR_FREE:    { o.tok("free ");    if (n.child_count > 0) { sp_expr(n.children[0], it, 0, o); } }
        case N_EXPR_FENCE:   { o.tok("fence"); }
        case N_EXPR_OFFSETOF:
        {
            o.tok("offsetof(");
            if (n.child_count > 0 && pfront_core::is_type(n.children[0].kind))
            {
                sp_type(n.children[0], it, o);
            }
            else if (n.type_ann != null) { sp_type(n.type_ann, it, o); }
            else { o.tok("u8"); }
            /*
             The field name is NOT a child: parse_offsetof keeps it in name_id
             (there is no subtree for a name). Printing children alone produced
             `offsetof(Vec3f, )`, which the parser rejects -- on a builtin whose
             whole point is to be spelled out in the IR.
            */
            o.tok(", ");
            char* fld = sp_name(n, it);
            if (fld != null) { o.tok(fld); }
            else if (n.child_count > 1) { sp_expr(n.children[1], it, 0, o); }
            else if (n.child_count == 1) { sp_expr(n.children[0], it, 0, o); }
            o.tok(")");
        }
        case N_EXPR_SYSCALL:
        {
            o.tok("syscall(");
            sp_call_args(n.children, n.child_count, it, o, 0);
            o.tok(")");
        }
        case N_EXPR_ASM:
        {
            o.tok("asm(");
            sp_call_args(n.children, n.child_count, it, o, 0);
            o.tok(")");
        }
        case N_EXPR_WITH:
        {
            o.tok("with ");
            char* nm = sp_name(n, it);
            if (nm != null) { o.tok(nm); o.tok(" = "); }
            if (n.child_count > 0) { sp_expr(n.children[0], it, 0, o); }
            o.tok(" ");
            sp_if_arm(n.child_count > 1 ? n.children[1] : null, it, o);
        }
        case N_EXPR_IF:
        {
            // The brace form is used unconditionally: it is newline-insensitive
            // and so cannot be broken by the layout hazards in the header.
            o.tok("if ");
            sp_expr(n.children[0], it, 0, o);
            /*
             An arm that is already an N_BLOCK brings its own braces; wrapping
             it again gave `if n < 2 { {`, one opening too many, and the
             enclosing function never closed. A bare expression arm still needs
             braces added, so the block case and the expression case differ.
            */
            o.tok(" ");
            sp_if_arm(n.children[1], it, o);
            if (n.child_count > 2)
            {
                o.tok(" else ");
                sp_if_arm(n.children[2], it, o);
            }
        }
        case N_EXPR_ASSIGN:
        {
            // `h.value = ...` as a CLAUSE BODY: an assignment used as the
            // body's value. Printed like the expression it is.
            sp_expr_prec(n.children[0], it, 1, o, false);
            o.tok(n.p.op != 0 ? op_text(n.p.op) : " = ");
            o.sp();
            sp_expr(n.children[1], it, 0, o);
        }
        case N_EXPR_INTERP:
        {
            /*
             `"a=\{a} b\n"`: the parts alternate literal chunks and
             expressions. TWO things were wrong here and each produced `""`:

               - o.tok("\\\"") writes the two characters backslash and quote,
                 not one quote. The opening and closing delimiters therefore
                 emitted `\"` each, which is not a string delimiter at all.
               - the interpolation brace in SOURCE is `\{`, not `{`. Writing a
                 bare `{` starts a block, so `"{a}"` never re-entered the
                 lexer's interpolation mode.

             Literal chunks are already lexer-decoded (a newline is a real
             newline in p.sptr), so they have to be re-ESCAPED on the way out.
            */
            o.putb('"');
            for (usz i = 0; i < n.child_count; i++)
            {
                Node* c = n.children[i];
                if (c.kind == Nk.N_EXPR_STRING)
                {
                    /*
                     An interpolation chunk is NOT decoded the way a plain
                     string literal is: parse_interp_rest stores the RAW token
                     text and marks it aux = 2, precisely so lit_decode can
                     strip the leading quote and tolerate the missing trailing
                     one. Escaping raw text again double-escapes it -- that is
                     where `\"a=\{a}...` came from. Both shapes appear here,
                     so the marker decides.
                    */
                    if (c.p.aux == 2) { sp_string_raw(c.p.sptr, c.p.slen, o); }
                    else { sp_string_body(c.p.sptr, c.p.slen, o); }
                }
                else
                {
                    o.tok("\\{");
                    sp_expr(c, it, 0, o);
                    o.tok("}");
                }
            }
            o.putb('"');
        }
        case N_EXPR_REF:
        {
            o.tok(((n.flags & pfront_core::NF_MUT) != 0) ? "&mut " : "&");
            sp_expr_prec(n.children[0], it, 15, o, false);
        }
        case N_EXPR_DEREF:
        {
            o.tok("*");
            sp_expr_prec(n.children[0], it, 15, o, false);
        }
        case N_EXPR_TRY:
        {
            sp_expr_prec(n.children[0], it, 100, o, false);
            o.tok("?");
        }
        case N_EXPR_RANGE:
        {
            if (n.child_count > 0) { sp_expr(n.children[0], it, 11, o); }
            o.tok((n.p.aux != 0) ? "..=" : "..");
            if (n.child_count > 1) { sp_expr(n.children[1], it, 11, o); }
        }
        case N_EXPR_COMPTIME:
        {
            o.tok("comptime ");
            sp_expr(n.children[0], it, 0, o);
        }
        case N_EXPR_QUOTE:
        {
            /*
             A quotation carries the SIGIL it was written with in p.op: `quote`,
             `~Tree`, `~Data`, `~Bytes`. Printing every one of them as `quote`
             dropped the representation, and -- because the statement then read
             as an ordinary expression -- turned a quoted fragment into a real
             one, which the stage checker reported as E3202 "cross-stage
             variable escape" on a program that was correct (examples/sigils.pie).
            */
            switch ((Tk)n.p.op)
            {
                case TOKEN_SIGIL_TREE:  o.tok("~Tree ");  break;
                case TOKEN_SIGIL_DATA:  o.tok("~Data ");  break;
                case TOKEN_SIGIL_BYTES: o.tok("~Bytes "); break;
                default:                o.tok("quote "); break;
            }
            // Child 0 may be the box environment `[Γ]`; the operand is last.
            if (n.child_count > 1 && n.children[0].kind == Nk.N_TY_EFFECT_ROW
                && n.children[0].p.aux == 2)
            {
                o.tok("[");
                for (usz i = 0; i < n.children[0].child_count; i++)
                {
                    if (i > 0) { o.tok(", "); }
                    sp_expr(n.children[0].children[i], it, 0, o);
                }
                o.tok("] ");
            }
            if (n.child_count > 0) { sp_expr(n.children[n.child_count - 1], it, 0, o); }
        }
        case N_EXPR_SPLICE: { o.tok("splice "); sp_expr(n.children[0], it, 0, o); }
        case N_EXPR_REIFY:  { o.tok("reify ");  sp_expr(n.children[0], it, 0, o); }
        case N_EXPR_EVAL:   { o.tok("eval ");   sp_expr(n.children[0], it, 0, o); }
        case N_EXPR_RUNTIME: { o.tok("runtime "); sp_expr(n.children[0], it, 0, o); }
        case N_EXPR_UNBOX:  { o.tok("unbox ");  sp_expr(n.children[0], it, 0, o); }
        case N_EXPR_UNSAFE: { o.tok("unsafe "); sp_expr(n.children[0], it, 0, o); }
        case N_EXPR_UNCHECKED: { o.tok("unchecked "); sp_expr(n.children[0], it, 0, o); }
        // Both are NULLARY when written bare: `ub!` only takes a child when
        // a message string follows, `assert` when the parenthesised form is
        // used. Reading children[0] unconditionally walked off the end of a
        // zero-child node — C3's bounds trap, SIGILL — which is what made
        // roundtrip silently skip 85_ub_poison.pie.
        case N_EXPR_ASSERT: { o.tok("assert"); if (n.child_count > 0) { o.tok(" "); sp_expr(n.children[0], it, 0, o); } }
        case N_EXPR_ASSUME: { o.tok("assume "); sp_expr(n.children[0], it, 0, o); }
        case N_EXPR_UNREACHABLE: { o.tok("unreachable"); }
        case N_EXPR_TRAP:   { o.tok("trap"); }
        case N_EXPR_UB:     { o.tok("ub!"); if (n.child_count > 0) { o.tok(" "); sp_expr(n.children[0], it, 0, o); } }
        case N_EXPR_POISON: { o.tok("poison"); }
        case N_EXPR_SIZEOF:
        {
            o.tok("sizeof(");
            if (n.type_ann != null) { sp_type(n.type_ann, it, o); }
            else if (n.child_count > 0) { sp_type(n.children[0], it, o); }
            o.tok(")");
        }
        case N_EXPR_ALIGNOF:
        {
            o.tok("alignof(");
            if (n.type_ann != null) { sp_type(n.type_ann, it, o); }
            else if (n.child_count > 0) { sp_type(n.children[0], it, o); }
            o.tok(")");
        }
        case N_EXPR_TRANSMUTE:
        {
            // The parser builds `transmute(e [, T])`: the operand is
            // children[0] and the explicit target (when written) is type_ann.
            o.tok("transmute(");
            if (n.child_count > 0) { sp_expr(n.children[0], it, 0, o); }
            if (n.type_ann != null) { o.tok(", "); sp_type(n.type_ann, it, o); }
            o.tok(")");
        }
        case N_EXPR_RESUME:
        {
            o.tok("resume ");
            sp_expr(n.children[0], it, 0, o);
        }
        case N_EXPR_ATOMIC:
        {
            /*
             The builtin is spelled as a plain call, and WHICH builtin is
             carried in p.op -- the AIR atomic-op INDEX, not a token id and not
             name_id (the parser's comment at pfront_parse.c3:3542 says so
             explicitly). Printing name_id produced `atomic_op(...)`, which
             re-parses as an undefined identifier; the mapping back to the
             spelling is the exact inverse of atomic_op_index().
            */
            o.tok(sp_atomic_name(n.p.op));
            o.tok("(");
            sp_call_args(n.children, n.child_count, it, o, 0);
            o.tok(")");
        }
        case N_EXPR_VOLATILE:
        {
            o.tok("volatile(");
            sp_expr(n.children[0], it, 0, o);
            o.tok(")");
        }
        default:
        {
            // An unhandled kind must be VISIBLE, not silently omitted: a
            // printer that drops a node produces source that parses to a
            // different tree and the round-trip test would then blame the
            // parser. This prints a syntactically valid but obviously wrong
            // placeholder so the failure names itself.
            o.tok("(");
            o.puts(pfront_core::kind_name(n.kind));
            o.tok(" /* unprintable */)");
        }
    }
}

// Inverse of pfront_parse::atomic_op_index.
fn char* sp_atomic_name(int idx)
{
    switch (idx)
    {
        case 0:  return "atomic_load";
        case 1:  return "atomic_store";
        case 2:  return "atomic_xchg";
        case 3:  return "atomic_add";
        case 4:  return "atomic_sub";
        case 5:  return "atomic_and";
        case 6:  return "atomic_or";
        case 7:  return "atomic_xor";
        case 8:  return "atomic_nand";
        case 9:  return "atomic_max";
        case 10: return "atomic_min";
        case 11: return "atomic_umax";
        case 12: return "atomic_umin";
        case 13: return "atomic_cmpxchg";
        default: return "atomic_add";
    }
}

// `lhs op rhs` with the operator from p.op, in expression position.
fn void sp_assignment_as_expr(Node* n, pfront_core::Interner* it, SrcOut* o)
{
    if (n.child_count < 2) { o.tok("()"); return; }
    sp_expr_prec(n.children[0], it, 1, o, false);
    o.sp();
    o.tok(n.p.op != 0 ? op_text(n.p.op) : "=");
    o.sp();
    sp_expr(n.children[1], it, 0, o);
}

fn void sp_call_args(Node** args, usz n, pfront_core::Interner* it, SrcOut* o, usz from)
{
    bool first = true;
    for (usz i = from; i < n; i++)
    {
        if (!first) { o.tok(", "); }
        // An argument is printed at the loosest level, so a struct literal in an
        // argument position needs its parentheses by hand: `f(Pt { x: 3 })`.
        if (args[i] != null && args[i].kind == Nk.N_EXPR_STRUCT_LIT)
        {
            o.tok("(");
            sp_expr(args[i], it, 0, o);
            o.tok(")");
        }
        else
        {
            sp_expr(args[i], it, 0, o);
        }
        first = false;
    }
}

// ── Type printer ────────────────────────────────────────────────────────────
//
// Type source is the one place where the printer MUST agree with the parser's
// own type grammar (`parse_type_ops`, precedence 1 = union, 2 = intersect),
// because a wrongly parenthesised union re-parses to a different type and the
// fingerprint catches it.

fn void sp_type_at(Node* n, pfront_core::Interner* it, int min_prec, SrcOut* o)
{
    if (n == null) { o.tok("()"); return; }
    int p = 100;
    if (n.kind == Nk.N_TY_UNION)     { p = 1; }
    if (n.kind == Nk.N_TY_INTERSECT) { p = 2; }
    if (p < min_prec) { o.tok("("); sp_type(n, it, o); o.tok(")"); }
    else { sp_type(n, it, o); }
}

fn void sp_effect_row(Node* n, pfront_core::Interner* it, SrcOut* o)
{
    o.tok("! [");
    for (usz i = 0; i < n.child_count; i++)
    {
        if (i > 0) { o.tok(", "); }
        Node* e = n.children[i];
        if (e.kind == Nk.N_TY_EFFECT_ELEM)
        {
            /*
             `p.aux == 1` marks the row's TAIL variable (`..r`). Printing it as
             a plain element closed the row: `! [..r]` came back as `! [r]`, a
             different type that the checker then treats as a concrete effect
             name.
            */
            if (e.p.aux == 1) { o.tok(".."); }
            char* nm = sp_name(e, it);
            if (nm != null) { o.tok(nm); }
            if (e.child_count > 0)
            {
                o.tok("(");
                for (usz j = 0; j < e.child_count; j++)
                {
                    if (j > 0) { o.tok(", "); }
                    sp_type(e.children[j], it, o);
                }
                o.tok(")");
            }
        }
        else { sp_type(e, it, o); }
    }
    o.tok("]");
}

/*
 A quantifier's binder (`∀ A . ...`) is an N_DECL_TYPEPARAM, not a type node, so
 sp_type had no case for it and printed `(typaram /* unprintable type */)` in
 the middle of the annotation. The binder prints as the name it binds, with its
 bound if it has one.
*/
fn void sp_type_binder(Node* n, pfront_core::Interner* it, SrcOut* o)
{
    if (n == null) { o.tok("_"); return; }
    if (n.kind == Nk.N_TY_NAME || n.kind == Nk.N_TY_GENERIC) { sp_type(n, it, o); return; }
    char* nm = sp_name(n, it);
    o.tok(nm != null ? nm : "_");
    if (n.type_ann != null) { o.tok(" : "); sp_type(n.type_ann, it, o); }
}

fn void sp_type(Node* n, pfront_core::Interner* it, SrcOut* o)
{
    if (n == null) { o.tok("()"); return; }

    /*
     A clause body is an expression POSITION but the parser stores whatever it
     parsed, which for `| (h, b) -> h.value = ...` is an assignment statement.
     Routing statement kinds to the statement printer here keeps that shape
     representable instead of falling into the unprintable default.
    */
    if (n.kind == Nk.N_STMT_ASSIGN || n.kind == Nk.N_STMT_COMPOUND_ASSIGN)
    {
        sp_assignment_as_expr(n, it, o);
        return;
    }
    /*
     Control statements in expression position: `if c then break`, and the
     `if ... then return v` form. The parser puts the statement node where an
     expression belongs, and sp_expr had no case, so an `if` whose arm was a
     break printed as "(break /* unprintable */)" inside braces.
    */
    if (n.kind == Nk.N_STMT_BREAK)
    {
        o.tok("break");
        if (n.child_count > 0) { o.tok(" "); sp_expr(n.children[0], it, 0, o); }
        return;
    }
    if (n.kind == Nk.N_STMT_CONTINUE) { o.tok("continue"); return; }
    if (n.kind == Nk.N_STMT_RETURN)
    {
        o.tok("return");
        if (n.child_count > 0) { o.tok(" "); sp_expr(n.children[0], it, 0, o); }
        return;
    }

    switch (n.kind)
    {
        case N_TY_NAME:
        {
            /*
             A STRUCTURAL record type (`{ x : i64, y : i64, .. }`, §11.9) is
             resolved into a synthesized nominal struct whose NAME is its own
             signature string -- `..x:(t);y:(t);` -- so the type node is a plain
             name bound to that declaration. Printing the name put the signature
             string into the source, where it is not a type at all. The shape is
             what the source wrote, and the declaration still has the fields, so
             the shape is what gets printed.
            */
            if (n.resolved != null && (n.resolved.flags & pfront_core::NF_STRUCTURAL) != 0)
            {
                Node* d = n.resolved;
                // A record shape is written in parentheses wherever it is a
                // PARAMETER (`fn f : ({ x : i64, .. }) -> i64`); bare, the
                // `{` starts a block. Parentheses are always legal around a
                // type, so both spellings print the same way.
                o.tok("({ ");
                bool first = true;
                for (usz i = 0; i < d.child_count; i++)
                {
                    Node* f = d.children[i];
                    if (f == null || f.kind != Nk.N_DECL_FIELD) { continue; }
                    if (!first) { o.tok(", "); }
                    char* fnm = sp_name(f, it);
                    o.tok(fnm != null ? fnm : "_");
                    o.tok(" : ");
                    if (f.type_ann != null) { sp_type(f.type_ann, it, o); }
                    else { o.tok("()"); }
                    first = false;
                }
                if ((d.flags & pfront_core::NF_OPENROW) != 0) { o.tok(", .."); }
                o.tok(" })");
            }
            else
            {
                /*
                 p.aux == 77 marks a `dyn Shape` trait object: the parser records
                 the interface name and the marker, with no wrapper node. Printing
                 the name alone turned a trait object into the bare interface name,
                 so `as dyn Shape` came back as `as Shape` -- a different type,
                 silently.
                */
                if (n.p.aux == 77) { o.tok("dyn "); }
                char* nm = sp_name(n, it);
                o.tok(nm != null ? nm : "_");
            }
        }
        case N_TY_SELF:   o.tok("Self");
        case N_TY_BOTTOM: o.tok("⊥");
        case N_TY_UNIT:   o.tok("()");
        case N_TY_INFER:  o.tok("_");
        case N_TY_ANYTYPE: o.tok("anytype");
        case N_TY_CODE:
            o.tok("□");
            if (n.child_count > 0) { sp_type(n.children[0], it, o); }
        case N_TY_PATH:
        {
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { o.tok("."); }
                char* nm = sp_name(n.children[i], it);
                o.tok(nm != null ? nm : "_");
            }
        }
        case N_TY_PTR:
        {
            /*
             `*T[n]` -- a pointer to an array -- must not print as `*T[n]` when
             T is itself the array: `*u64[0]` reads as (pointer to u64) then an
             index. The parser's shape here is ptr(array(T,n)), so the array is
             printed first and the pointer marker binds to it as a whole. The
             case that broke was `as *u64[0i64]` inside call arguments, where
             the stray `[` closed the argument list early (E1030).
            */
            o.tok("*");
            if ((n.flags & pfront_core::NF_MUT) != 0) { o.tok("mut "); }
            Node* inner = n.child_count > 0 ? n.children[0] : null;
            if (inner != null && inner.kind == Nk.N_TY_ARRAY)
            {
                sp_type(inner, it, o);
            }
            else
            {
                sp_type_at(inner, it, 100, o);
            }
        }
        case N_TY_REF:
        {
            o.tok("&");
            if ((n.flags & pfront_core::NF_MUT) != 0) { o.tok("mut "); }
            sp_type_at(n.children[0], it, 100, o);
        }
        case N_TY_ARRAY:
        {
            o.tok("[");
            sp_type(n.children[0], it, o);
            o.tok("; ");
            if (n.child_count > 1) { sp_expr(n.children[1], it, 0, o); }
            else { o.put_int((long)n.p.ival); }
            o.tok("]");
        }
        case N_TY_SLICE:
        {
            o.tok("[");
            sp_type(n.children[0], it, o);
            o.tok("]");
        }
        case N_TY_TUPLE:
        {
            // A C-style variadic tail `(A, ...)` is a tuple stamped
            // NF_VARIADIC whose last element is the `...` marker (a
            // ty-infer child). Printing that child as `_` — the generic
            // infer spelling — DROPPED the variadic on round-trip:
            // `(ptr, ...)` re-parsed as a fixed 2-tuple.
            bool variadic = (n.flags & pfront_core::NF_VARIADIC) != 0
                && n.child_count > 0
                && n.children[n.child_count - 1].kind == Nk.N_TY_INFER;
            o.tok("(");
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { o.tok(", "); }
                if (variadic && i + 1 == n.child_count) { o.tok("..."); }
                else { sp_type(n.children[i], it, o); }
            }
            if (n.child_count == 1 && !variadic) { o.tok(","); }
            o.tok(")");
        }
        case N_TY_FN:
        {
            /*
             Two source spellings reach this kind, and they are NOT
             interchangeable:

               fn(A, A) -> A            -- the `fn` form, no effect row
               (A, A) -> A ! [..r]      -- the arrow form, WITH a row

             The `fn(...)` form cannot carry a row inside a parenthesised type:
             the `! [r]` is read as the effect row of the whole group and the
             parse dies at the comma ("expected ')' after parenthesised type",
             E1012, examples/effect_demo.pie and three more). So a function
             type that has a row is printed in the arrow spelling -- which is
             also the spelling every source in the corpus uses for it.

             Also here: an arrow form's single parameter is printed bare
             (`A -> A`), while several parameters keep their parentheses.
            */
            usz last = n.child_count;
            bool has_row = false;
            while (last > 1 && n.children[last - 1].kind == Nk.N_TY_EFFECT_ROW)
            {
                has_row = true;
                last = last - 1;
            }
            usz nparams = last > 0 ? last - 1 : 0;

            // A single function-typed parameter (`(i64 -> () ! [IO]) -> ()`) can only
            // be written in the arrow spelling: the `fn(...)` form cannot hold a row
            // inside its parentheses, as above. It needs its own parentheses.
            bool param_fn = nparams == 1 && n.children[0].kind == Nk.N_TY_FN;
            bool fn_form = !has_row && !param_fn;
            bool wrapped = false;
            if (fn_form)
            {
                // A function TYPE always parenthesises its parameters:
                //   fn(i64) -> i64      -- one parameter, STILL parenthesised
                //   fn(i64, i64) -> i64
                // Only a DECLARATION signature writes a single parameter bare,
                // and that spelling is handled by sp_fn_signature_type.
                o.tok("fn(");
            }
            else if (nparams != 1 || n.children[0].kind == Nk.N_TY_TUPLE || param_fn)
            {
                o.tok("(");
                wrapped = true;
            }

            if (nparams > 0)
            {
                Node* p0 = n.children[0];
                if (p0.kind == Nk.N_TY_TUPLE)
                {
                    for (usz i = 0; i < p0.child_count; i++)
                    {
                        if (i > 0) { o.tok(", "); }
                        sp_type(p0.children[i], it, o);
                    }
                }
                else if (nparams == 1) { sp_type(p0, it, o); }
                else
                {
                    for (usz i = 0; i < nparams; i++)
                    {
                        if (i > 0) { o.tok(", "); }
                        sp_type(n.children[i], it, o);
                    }
                }
            }

            if (fn_form)
            {
                o.tok(") -> ");
                if (last > 1) { sp_type(n.children[last - 1], it, o); }
                else { o.tok("()"); }
            }
            else
            {
                // The arrow spelling: the parameter group opened above is closed
                // here. Before this, a row-bearing type with several parameters
                // (or none) left its `(` unmatched.
                if (wrapped) { o.tok(")"); }
                o.tok(" -> ");
                if (last > 1) { sp_type(n.children[last - 1], it, o); }
                else { o.tok("()"); }
                if (has_row)
                {
                    o.tok(" ");
                    sp_effect_row(n.children[n.child_count - 1], it, o);
                }
            }
        }
        case N_TY_GENERIC:
        {
            /*
             TWO shapes share this kind:

               `Vec<i64>`                       -- child 0 is the base name, then
                                                   the arguments (p.aux != 3)
               the `<A, B>` half of `f<A, B>(x)` -- arguments only, the name is
                                                   on the parent (p.aux == 3)

             The printer assumed the second and read the node's own (absent)
             name, so every generic type came out as `_G<Vec, i64>`: the base
             name demoted to a first argument, which is a different type
             (`E3003 unknown type name`), and one nothing could resolve.
            */
            usz first = 0;
            if (n.p.aux != 3)
            {
                if (n.child_count > 0 && (n.children[0].kind == Nk.N_TY_NAME
                                          || n.children[0].kind == Nk.N_TY_PATH))
                {
                    first = 1;
                    sp_type(n.children[0], it, o);
                }
                else
                {
                    char* nm = sp_name(n, it);
                    o.tok(nm != null ? nm : "_G");
                }
            }
            else
            {
                char* nm = sp_name(n, it);
                o.tok(nm != null ? nm : "_G");
            }
            o.tok("<");
            for (usz i = first; i < n.child_count; i++)
            {
                if (i > first) { o.tok(", "); }
                sp_type(n.children[i], it, o);
            }
            o.tok(">");
        }
        case N_TY_UNION:
        {
            sp_type_at(n.children[0], it, 1, o);
            o.tok(" ∪ ");
            sp_type_at(n.children[1], it, 2, o);
        }
        case N_TY_INTERSECT:
        {
            sp_type_at(n.children[0], it, 2, o);
            o.tok(" ∩ ");
            sp_type_at(n.children[1], it, 3, o);
        }
        case N_TY_NEGATION:
        {
            o.tok("¬");
            sp_type_at(n.children[0], it, 4, o);
        }
        case N_TY_EFFECT_ROW:
        {
            sp_effect_row(n, it, o);
        }
        case N_TY_FORALL:
        {
            o.tok("∀ ");
            sp_type_binder(n.children[0], it, o);
            o.tok(" . ");
            sp_type_at(n.children[1], it, 0, o);
        }
        case N_TY_EXISTS:
        {
            o.tok("∃ ");
            sp_type_binder(n.children[0], it, o);
            o.tok(" . ");
            sp_type_at(n.children[1], it, 0, o);
        }
        case N_TY_TYPEOF:
        {
            o.tok("typeof(");
            sp_expr(n.children[0], it, 0, o);
            o.tok(")");
        }
        case N_TY_REFINE:
        {
            o.tok("(");
            o.tok(op_text(n.p.op));
            o.sp();
            sp_expr(n.children[0], it, 0, o);
            o.tok(")");
        }
        case N_TY_STRUCT:
        {
            o.tok("{ ");
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { o.tok(", "); }
                Node* f = n.children[i];
                char* nm = sp_name(f, it);
                if (nm != null) { o.tok(nm); o.tok(" : "); }
                if (f.child_count > 0) { sp_type(f.children[0], it, o); }
            }
            o.tok(" }");
        }
        case N_TY_CONSTRAINT:
        case N_TY_WHERE:
        {
            // The parser wraps a result type in N_TY_CONSTRAINT even when it
            // carries NO bounds -- `fn f : () -> T` arrives as
            // ty-fn(ty-unit, ty-constraint(ty-name T)) with child_count == 1.
            // Emitting "where" there produces `fn f : () -> T where`, which
            // does not re-parse. A wrapper with no bounds IS its child.
            sp_type(n.children[0], it, o);
            if (n.child_count > 1)
            {
                o.tok(" where ");
                for (usz i = 1; i < n.child_count; i++)
                {
                    if (i > 1) { o.tok(", "); }
                    sp_type(n.children[i], it, o);
                }
            }
        }
        default:
        {
            o.tok("(");
            o.puts(pfront_core::kind_name(n.kind));
            o.tok(" /* unprintable type */)");
        }
    }
}

// ── Pattern printer ─────────────────────────────────────────────────────────

fn void sp_pattern(Node* n, pfront_core::Interner* it, SrcOut* o)
{
    if (n == null) { o.tok("_"); return; }

    switch (n.kind)
    {
        case N_PAT_WILDCARD: o.tok("_");
        case N_PAT_REST:     o.tok("..");
        case N_PAT_IDENT:
        {
            char* nm = sp_name(n, it);
            o.tok(nm != null ? nm : "_p");
        }
        case N_PAT_LITERAL:
        {
            // A literal pattern wraps the literal node; a NEGATIVE literal
            // pattern wraps an N_EXPR_UNARY whose operand is the literal.
            if (n.child_count > 0 && n.children[0].kind == Nk.N_EXPR_UNARY)
            {
                Node* u = n.children[0];
                if ((Tk)u.p.op == TOKEN_MINUS) { o.tok("-"); }
                if (u.child_count > 0) { sp_pattern_literal(u.children[0], it, o); }
            }
            else if (n.child_count > 0) { sp_pattern_literal(n.children[0], it, o); }
        }
        case N_PAT_TUPLE:
        {
            o.tok("(");
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { o.tok(", "); }
                sp_pattern(n.children[i], it, o);
            }
            if (n.child_count == 1) { o.tok(","); }
            o.tok(")");
        }
        case N_PAT_ARRAY:
        {
            o.tok("[");
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { o.tok(", "); }
                sp_pattern(n.children[i], it, o);
            }
            o.tok("]");
        }
        case N_PAT_STRUCT:
        {
            /*
             `P { x }` carries the type name as child 0 (a path or ty-name, the
             same shape N_PAT_VARIANT documents below), then the fields. Printing
             every child emitted the type twice -- `P { P, x: x }` -- which the
             parser then rejected with "expected a field name in struct
             pattern", on a pattern the source had written correctly.
            */
            char* nm = sp_name(n, it);
            usz first = 0;
            if (n.child_count > 0)
            {
                NodeKind k0 = n.children[0].kind;
                if (k0 == Nk.N_MODULE_PATH || k0 == Nk.N_TY_PATH)
                {
                    first = 1;
                }
                else if (k0 == Nk.N_TY_NAME && n.children[0].child_count == 0)
                {
                    first = 1;
                    if (nm == null) { nm = sp_name(n.children[0], it); }
                }
            }
            /*
             An ANONYMOUS struct pattern (`| { x: 0, y } -> ...`, the form the
             spec uses everywhere, since the scrutinee already fixes the type)
             has no name child. The "_{struct}" fallback was printed as a NAME,
             so the pattern became the named form of a struct called _S --
             "unknown type name", on a pattern the source had written.
            */
            if (nm != null) { o.tok(nm); o.tok(" "); }
            o.tok("{ ");
            for (usz i = first; i < n.child_count; i++)
            {
                if (i > first) { o.tok(", "); }
                sp_pattern(n.children[i], it, o);
            }
            o.tok(" }");
        }
        case N_PAT_FIELD:
        {
            char* nm = sp_name(n, it);
            if (nm != null) { o.tok(nm); o.tok(": "); }
            if (n.child_count > 0) { sp_pattern(n.children[0], it, o); }
        }
        /*
         A handler arm's left side is an EFFECT PATH, not a pattern:
             | Ask.ask i k -> ...
         The parser stores it as an N_MODULE_PATH child of the arm, which no
         pattern printer case covered, so it printed "unprintable pattern"
         and the arm became invalid source.
        */
        case N_MODULE_PATH:
        case N_TY_PATH:
        case N_TY_NAME:
        {
            if (n.kind == Nk.N_TY_NAME && n.child_count == 0)
            {
                char* nm = sp_name(n, it);
                o.tok(nm != null ? nm : "_");
                return;
            }
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { o.tok("."); }
                char* nm = sp_name(n.children[i], it);
                o.tok(nm != null ? nm : "_");
            }
        }
        case N_PAT_VARIANT:
        {
            char* nm = sp_name(n, it);
            o.tok(nm != null ? nm : "_V");
            /*
             Child 0 is the variant's own NAME as a module path (`A` in `A(a)`),
             NOT a payload binder. Printing every child as a binder produced
             `A(A, a)`, and the checker then rejected the arm with E3354
             ("more binders than the variant has payloads") -- a real error
             caused entirely by the printer. Payload binders start at child 1.
            */
            usz first = 0;
            if (n.child_count > 0)
            {
                NodeKind k0 = n.children[0].kind;
                if (k0 == Nk.N_MODULE_PATH || k0 == Nk.N_TY_PATH) { first = 1; }
            }
            if (n.child_count > first)
            {
                o.tok("(");
                for (usz i = first; i < n.child_count; i++)
                {
                    if (i > first) { o.tok(", "); }
                    sp_pattern(n.children[i], it, o);
                }
                o.tok(")");
            }
        }
        case N_PAT_RANGE:
        {
            if (n.child_count > 0) { sp_pattern(n.children[0], it, o); }
            o.tok((n.p.aux != 0) ? "..=" : "..");
            if (n.child_count > 1) { sp_pattern(n.children[1], it, o); }
        }
        case N_PAT_OR:
        {
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { o.tok(" | "); }
                sp_pattern(n.children[i], it, o);
            }
        }
        case N_PAT_REF:
        {
            o.tok("&");
            if ((n.flags & pfront_core::NF_MUT) != 0) { o.tok("mut "); }
            if (n.child_count > 0) { sp_pattern(n.children[0], it, o); }
        }
        default:
        {
            /*
             LITERALS reach pattern position WITHOUT an N_PAT_LITERAL wrapper.
             `rewrite simp | 0i64 -> 1i64` stores the rule's left side as a bare
             N_EXPR_INT, and a rule head like `[a : i32, 0]` stores that element
             as a bare N_EXPR_INT too. The cases above only knew the WRAPPED
             form, so these printed as "(int /* unprintable pattern */)" -- a
             one-character edit away from a rule that cannot re-parse. An
             integer literal is a perfectly good pattern, so print it as the
             literal it is.
            */
            if (pfront_core::is_expr(n.kind))
            {
                sp_expr(n, it, 0, o);
                return;
            }
            o.tok("(");
            o.puts(pfront_core::kind_name(n.kind));
            o.tok(" /* unprintable pattern */)");
        }
    }
}

// Literal nodes appear in patterns; reuse the expression literal printer so a
// value prints identically in both positions.
fn void sp_pattern_literal(Node* lit, pfront_core::Interner* it, SrcOut* o)
{
    sp_expr(lit, it, 0, o);
}

// ── Statements ──────────────────────────────────────────────────────────────
//
// Every statement is emitted on ONE line, terminated by a newline, and blocks
// use braces. Both choices exist to defeat the layout hazards named in the
// section header: braces make the block newline-insensitive, and one line per
// statement means no continuation line can ever begin with `*`, `&`, `-` or
// `+` and be mistaken for a new statement.

fn void sp_stmt(Node* n, pfront_core::Interner* it, SrcOut* o)
{
    if (n == null) { return; }

    switch (n.kind)
    {
        case N_STMT_EXPR:
        {
            o.indent_to_here();
            sp_expr(n.children[0], it, 0, o);
            // A statement whose expression already closes itself (a block
            // terminator like `if c { }`) takes no `;`.
            if (n.child_count > 0 && !ends_with_layout_block(n.children[0]))
            {
                o.tok(";");
            }
            o.newline();
        }
        case N_STMT_RETURN:
        {
            o.tok("return");
            if (n.child_count > 0)
            {
                o.tok(" ");
                sp_expr(n.children[0], it, 0, o);
            }
            o.tok(";");
            o.newline();
        }
        case N_STMT_BREAK:
        {
            o.tok("break");
            if (n.child_count > 0) { o.tok(" "); sp_expr(n.children[0], it, 0, o); }
            o.tok(";");
            o.newline();
        }
        case N_STMT_CONTINUE:
        {
            o.tok("continue;");
            o.newline();
        }
        case N_STMT_DEFER:
        {
            o.tok("defer ");
            if (n.child_count > 0)
            {
                if (n.children[0].kind == Nk.N_BLOCK) { sp_block_inline(n.children[0], it, o); }
                else { sp_expr(n.children[0], it, 0, o); o.tok(";"); }
            }
            o.newline();
        }
        case N_EXPR_ASSIGN:
        case N_STMT_ASSIGN:
        case N_STMT_COMPOUND_ASSIGN:
        {
            o.indent_to_here();
            sp_expr_prec(n.children[0], it, 1, o, false);
            o.sp();
            // p.op is 0 for a plain `=`: the parser records TOKEN_EQ only for
            // compound assignments, so a zero operator means assignment
            // rather than an unprintable token.
            o.tok(n.p.op != 0 ? op_text(n.p.op) : "=");
            o.sp();
            sp_expr(n.children[1], it, 0, o);
            o.tok(";");
            o.newline();
        }
        case N_BLOCK:
        {
            o.indent_to_here();
            sp_block_inline(n, it, o);
            o.newline();
        }
        case N_DECL_LET:
        case N_DECL_CONST:
        case N_DECL_STATIC:
        {
            // `let` / `const` / `static` in statement position.
            if (n.kind == Nk.N_DECL_CONST)      { o.tok("const "); }
            else if (n.kind == Nk.N_DECL_STATIC) { o.tok("static "); }
            else { o.tok("let "); }
            if ((n.flags & pfront_core::NF_MUT) != 0) { o.tok("mut "); }
            char* nm = sp_name(n, it);
            // A plain identifier binding arrives in name_id; a richer binder
            // (tuple, struct, variant) arrives as a pattern child. Print
            // whichever the node actually carries.
            if (n.child_count > 0 && pfront_core::is_pattern(n.children[0].kind))
            {
                sp_pattern(n.children[0], it, o);
            }
            else
            {
                o.tok(nm != null ? nm : "_");
            }
            Node* ann = n.type_ann;
            if (ann == null && n.child_count > 0 && pfront_core::is_pattern(n.children[0].kind))
            {
                ann = n.children[0].type_ann;
            }
            if (ann != null)
            {
                // A function-typed annotation is parenthesised: a bare
                // `let h : i64 -> () ! [] = f` is E1050 (the row ends the type).
                bool wrap_ann = ann.kind == Nk.N_TY_FN;
                o.tok(" : ");
                if (wrap_ann) { o.tok("("); }
                sp_type(ann, it, o);
                if (wrap_ann) { o.tok(")"); }
            }
            o.tok(" = ");
            // The initialiser is the last child that is an EXPRESSION. The
            // parser can also place the declared type among the children, and
            // taking children[last] blindly printed a type in value position
            // (`const X : i64 = i64`).
            Node* init = null;
            for (usz i = n.child_count; i > 0; i--)
            {
                Node* c = n.children[i - 1];
                if (pfront_core::is_expr(c.kind)) { init = c; break; }
            }
            if (init != null) { sp_expr(init, it, 0, o); }
            else { o.tok("()"); }
            /*
             A layout-block value ENDS the statement; a trailing `;` after it
             is a syntax error and, worse, the block then swallows the next
             statement. `let r = handle g(1)` + indented arms is followed
             directly by the next line, never by `;`.
            */
            if (!ends_with_layout_block(init))
            {
                o.tok(";");
            }
            o.newline();
        }
        default:
        {
            // A declaration appearing in statement position (e.g. an extern
            // fn inside a block) or an expression the parser left bare.
            if (pfront_core::is_expr(n.kind))
            {
                o.indent_to_here();
                sp_expr(n, it, 0, o);
                // Same rule as N_STMT_EXPR: `if`/`while`/`for`/`loop` ending in
                // a block close the statement themselves. This default arm is
                // the path a bare control expression actually takes -- an `if`
                // in a block is NOT wrapped in N_STMT_EXPR, so fixing only that
                // case left `if n < 2 { return n; };` with its stray semicolon.
                if (!ends_with_layout_block(n)) { o.tok(";"); }
                o.newline();
            }
            else if (pfront_core::is_decl(n.kind))
            {
                sp_decl(n, it, o);
            }
            else
            {
                o.indent_to_here();
                o.tok("/* unprintable statement: ");
                o.puts(pfront_core::kind_name(n.kind));
                o.tok(" */");
                o.newline();
            }
        }
    }
}

// A block's contents, brace-delimited and inline. Empty blocks print as `{}`
// rather than `{ }` so the round trip is stable for units.
// One arm of an `if`: a block is printed as itself, anything else is wrapped.
// A RAW interpolation chunk: token text, quotes and escapes already in place.
// Emitted verbatim; re-escaping it is the double-escape bug.
fn void sp_string_raw(char* b, usz len, SrcOut* o)
{
    if (b == null) { return; }
    usz i = 0;
    usz n = len;
    // The chunk carries its opening and/or closing quote as token text. Strip
    // the leading one (the caller wrote the delimiter) and, when this is the
    // final chunk, the trailing one as well; a chunk that ended at `\{` has no
    // trailing quote to strip.
    if (n > 0 && b[0] == '"') { i = 1; }
    usz end = n;
    if (end > i && b[end - 1] == '"') { end = end - 1; }
    o.putn(b + i, end - i);
}

// The inside of a string literal, re-escaped. `p.sptr` holds DECODED bytes
// (a newline is 0x0A, a brace is a brace), so a literal emitted straight back
// out would break the line and re-start an interpolation.
fn void sp_string_body(char* b, usz len, SrcOut* o)
{
    if (b == null) { return; }
    for (usz i = 0; i < len; i++)
    {
        char c = b[i];
        switch (c)
        {
            case '\n': o.tok("\\n"); break;
            case '\t': o.tok("\\t"); break;
            case '\r': o.tok("\\r"); break;
            case '"':  o.tok("\\\""); break;
            case '\\': o.tok("\\\\"); break;
            case '{':  o.tok("\\{"); break;
            case '}':  o.tok("\\}"); break;
            default:   o.putb(c); break;
        }
    }
}

fn void sp_if_arm(Node* arm, pfront_core::Interner* it, SrcOut* o)
{
    if (arm == null) { o.tok("{ }"); return; }
    if (arm.kind == Nk.N_BLOCK) { sp_block_inline(arm, it, o); return; }
    o.tok("{ ");
    /*
     The arm of `if c then X` is a STATEMENT position, not an expression one:
     `if c == 43u8 then let _5 = Parser.advance()` is legal source. Printing the
     arm through sp_expr gave `(let /* unprintable */)` -- a comment inside an
     expression, which the re-parse refused (E1050, examples/rfc_number.pie).
    */
    if (pfront_core::is_decl(arm.kind)) { sp_stmt(arm, it, o); }
    else { sp_expr(arm, it, 0, o); }
    o.tok(" }");
}

fn void sp_block_inline(Node* block, pfront_core::Interner* it, SrcOut* o)
{
    if (block == null) { o.tok("{}"); return; }
    o.tok("{");
    if (block.child_count == 0) { o.tok("}"); return; }
    o.indent = o.indent + 1;
    o.newline();
    for (usz i = 0; i < block.child_count; i++)
    {
        Node* st = block.children[i];
        if (st == null) { continue; }
        /*
         Skip transform output at EVERY level, not just at the top. The CRDT
         split-reduction rebuilds a loop into a synthetic wrapper block and
         SPLICES IT IN PLACE inside the enclosing function body, so filtering
         only the root's direct declarations left the whole unrolled body --
         with its `_u2_` twins -- in the printed source.
        */
        if ((st.flags & pfront_core::NF_SYNTHETIC) != 0) { continue; }
        sp_stmt(st, it, o);
    }
    o.indent = o.indent - 1;
    o.indent_to_here();
    o.tok("}");
}

fn void sp_block_body(Node* block, pfront_core::Interner* it, SrcOut* o)
{
    sp_block_inline(block, it, o);
}

// ── Declarations ────────────────────────────────────────────────────────────

/*
 A function DECLARATION's signature is written differently from a function
 TYPE. The declaration spells the parameter bare:

     fn f : i64 -> i64          -- one parameter, bare
     fn g : (i64, i64) -> i64   -- several, parenthesised

 while a function type names itself `fn` and parenthesises everything:

     let cb : fn(i64) -> i64

 Printing the declaration's signature through sp_type emitted `fn i64 -> i64`,
 which is a function TYPE appearing where a signature belongs: the parser then
 read the parameter as an expression and reported E1050 at the arrow. The two
 spellings are genuinely different and the printer has to know which it is
 emitting.
*/
fn void sp_fn_signature_type(Node* n, pfront_core::Interner* it, SrcOut* o)
{
    if (n.type_ann == null) { o.tok("()"); return; }
    Node* sig = n.type_ann;
    if (sig.kind != Nk.N_TY_FN || sig.child_count < 2)
    {
        sp_type(sig, it, o);
        return;
    }
    /*
     Every child after the first is a RESULT type: normally exactly one, but a
     unit result carrying an effect row arrives as TWO children (a ty-unit and
     the row), which is why `fn main : () -> ! [IO]` was being emitted -- the
     unit was read as a parameter and dropped from the result position.
    */
    usz nres = sig.child_count - 1;
    // A function-typed parameter keeps its own parentheses: `(i64 -> () ! [IO]) -> ()`.
    bool wrap_param = sig.children[0].kind == Nk.N_TY_FN;
    if (wrap_param) { o.tok("("); }
    sp_type(sig.children[0], it, o);
    if (wrap_param) { o.tok(")"); }
    o.tok(" -> ");
    if (nres == 0) { o.tok("()"); return; }
    bool printed_result = false;
    for (usz i = 1; i < sig.child_count; i++)
    {
        Node* c = sig.children[i];
        if (c.kind == Nk.N_TY_EFFECT_ROW)
        {
            // A row is a SUFFIX, not a second result type; it is printed after
            // the result below.
            continue;
        }
        if (!printed_result) { sp_type(c, it, o); printed_result = true; }
    }
    if (!printed_result) { o.tok("()"); }
}

// Whether an expression's printed form ends with an indented block, in which
// case the enclosing statement takes no trailing semicolon.
fn bool ends_with_layout_block(Node* n)
{
    if (n == null) { return false; }
    if (n.kind == Nk.N_EXPR_HANDLE) { return true; }
    /*
     An `if`/`while`/`for`/`loop` whose LAST arm is a brace block ends the
     statement by itself: `if n < 2 { return n; };` has a stray semicolon. The
     block is not a layout block, but the statement still takes no `;` -- the
     rule is "does the printed form already close itself".
    */
    if (n.kind == Nk.N_EXPR_IF || n.kind == Nk.N_EXPR_WHILE
     || n.kind == Nk.N_EXPR_FOR || n.kind == Nk.N_EXPR_LOOP)
    {
        if (n.child_count == 0) { return false; }
        return n.children[n.child_count - 1].kind == Nk.N_BLOCK;
    }
    if (n.kind == Nk.N_EXPR_MATCH)
    {
        // A match printed with braces does NOT end a layout block.
        return false;
    }
    return false;
}

// The source word for an IRDL dialect member keyword (see Node.member_kw).
fn char* ir_kw_word(int i)
{
    switch (i)
    {
        case 1:  return "node";
        case 2:  return "edge";
        case 3:  return "block";
        case 4:  return "region";
        case 5:  return "hyperedge";
        case 6:  return "graph";
        default: return "opcode";
    }
}

fn void sp_visibility(Node* n, SrcOut* o)
{
    if ((n.flags & pfront_core::NF_PUB) != 0) { o.tok("pub "); }
}

fn void sp_generic_params(Node* n, pfront_core::Interner* it, SrcOut* o)
{
    // Type parameters live as N_DECL_TYPEPARAM children of the function.
    bool has_tp = false;
    for (usz i = 0; i < n.child_count; i++)
    {
        if (n.children[i].kind == Nk.N_DECL_TYPEPARAM) { has_tp = true; }
    }
    if (!has_tp) { return; }
    o.tok("<");
    bool first = true;
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* tp = n.children[i];
        if (tp.kind != Nk.N_DECL_TYPEPARAM) { continue; }
        if (!first) { o.tok(", "); }
        char* nm = sp_name(tp, it);
        o.tok(nm != null ? nm : "T");
        if (tp.type_ann != null)
        {
            o.tok(": ");
            sp_type(tp.type_ann, it, o);
        }
        first = false;
    }
    o.tok(">");
}

// The `(a: A, b: B)` part of a BRACE-STYLE declaration. Parameters are
// N_DECL_PARAM children, and each carries its type on the parameter node or on
// its first child (the pattern), depending on how it was written.
fn void sp_param_list(Node* n, pfront_core::Interner* it, SrcOut* o)
{
    o.tok("(");
    bool first = true;
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* c = n.children[i];
        if (c.kind != Nk.N_DECL_PARAM) { continue; }
        if (!first) { o.tok(", "); }
        first = false;
        char* pn = sp_name(c, it);
        o.tok(pn != null ? pn : "_");
        Node* pt = c.type_ann;
        if (pt == null && c.child_count > 0) { pt = c.children[0].type_ann; }
        if (pt != null) { o.tok(": "); sp_type(pt, it, o); }
    }
    o.tok(")");
}

fn void sp_fn_decl(Node* n, pfront_core::Interner* it, SrcOut* o)
{
    sp_visibility(n, o);
    if (n.kind == Nk.N_DECL_EXTERN_FN)
    {
        /*
         `extern fn putchar(c: i64) -> i64` -- the BRACE spelling, with no
         colon and no trailing semicolon. type_ann is the RESULT only and the
         parameters are N_DECL_PARAM children, exactly like a brace-style fn;
         printing type_ann through sp_type gave `extern fn p : fn() -> ()`,
         which is a type expression in a declaration slot and does not parse.
        */
        o.tok("extern fn ");
        char* nm = sp_name(n, it);
        o.tok(nm != null ? nm : "_ext");
        /*
         TWO spellings, same as a plain `fn`:
           extern fn sink(i64) -> () ! [IO]   -- params are N_DECL_PARAM children
           extern fn sink : i64 -> () ! [IO]  -- type_ann is the whole signature
         Only the first was handled, so the colon form printed its parameter
         list twice: `extern fn sink() -> i64 -> () ! [IO]`, which does not
         parse (E1050, tests/pfront/88_handlers.pie and two more).
        */
        bool has_params = false;
        for (usz i = 0; i < n.child_count; i++)
        {
            if (n.children[i].kind == Nk.N_DECL_PARAM) { has_params = true; break; }
        }
        if (!has_params && n.type_ann != null && n.type_ann.kind == Nk.N_TY_FN)
        {
            o.tok(" : ");
            sp_type(n.type_ann, it, o);
        }
        else
        {
            sp_param_list(n, it, o);
            o.tok(" -> ");
            if (n.type_ann != null) { sp_type(n.type_ann, it, o); }
            else { o.tok("()"); }
        }
        o.newline();
        return;
    }

    /*
     A `rewrite` block is ALSO an N_DECL_FN, stamped NF_SYNTHETIC by
     parse_rewrite_decl. Its clauses are `| lhs -> rhs` rules with no
     signature type at all, so printing it as a function produced
         fn simp : ()
           | (int /* unprintable pattern */) -> 1i64
     -- a function whose parameter list is a literal, and the integer LITERAL
     in pattern position had no pattern case either. Same discriminator as
     `dialect`: NF_SYNTHETIC.
    */
    if ((n.flags & pfront_core::NF_SYNTHETIC) != 0 && n.type_ann == null)
    {
        o.tok("rewrite ");
        char* rnm = sp_name(n, it);
        o.tok(rnm != null ? rnm : "_rw");
        o.indent = o.indent + 1;
        for (usz i = 0; i < n.child_count; i++)
        {
            Node* c = n.children[i];
            if (c.kind != Nk.N_CLAUSE || c.child_count < 2) { continue; }
            o.newline();
            o.indent_to_here();
            o.tok("| ");
            sp_pattern(c.children[0], it, o);
            o.tok(" -> ");
            sp_expr(c.children[c.child_count - 1], it, 0, o);
        }
        o.indent = o.indent - 1;
        o.newline();
        return;
    }

    o.tok("fn ");
    char* nm = sp_name(n, it);
    o.tok(nm != null ? nm : "_fn");
    sp_generic_params(n, it, o);
    /*
     TWO declaration spellings, and they carry the signature differently:
       clause form   fn f : (A) -> B   | x -> ...
                     type_ann is an N_TY_FN holding params and result
       brace form    fn f(n: A) -> B { ... }
                     type_ann is ONLY the result, and the parameters are
                     N_DECL_PARAM children
     Reading type_ann as if it were always a ty-fn dropped the parameter list
     AND the `->` for every brace-style function: `fn fib(n: i64) -> i64`
     printed as `fn fib : i64`, which then failed on the unbound `n`.
    */
    bool brace_style = false;
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* c = n.children[i];
        if (c.kind == Nk.N_CLAUSE) { brace_style = false; break; }
        if (c.kind == Nk.N_BLOCK) { brace_style = true; }
    }
    if (brace_style)
    {
        sp_param_list(n, it, o);
        o.tok(" -> ");
        if (n.type_ann != null) { sp_type(n.type_ann, it, o); }
        else { o.tok("()"); }
    }
    else
    {
        o.tok(" : ");
        sp_fn_signature_type(n, it, o);
    }
    // The effect row is a suffix of the signature: it can live on the fn node
    // itself or as the signature's last child. Print it after the result type.
    usz row_at = 0;
    bool has_row = false;
    if (n.type_ann != null && n.type_ann.kind == Nk.N_TY_FN)
    {
        for (usz i = 0; i < n.type_ann.child_count; i++)
        {
            if (n.type_ann.children[i].kind == Nk.N_TY_EFFECT_ROW) { row_at = i; has_row = true; }
        }
        if (has_row) { o.tok(" "); sp_effect_row(n.type_ann.children[row_at], it, o); }
    }

    // Clause style when clauses exist, brace style otherwise. Clause style is
    // layout-sensitive, so it is used ONLY here, where the construct requires
    // it; the clause bodies themselves are brace blocks.
    bool clauses = false;
    for (usz i = 0; i < n.child_count; i++)
    {
        if (n.children[i].kind == Nk.N_CLAUSE) { clauses = true; }
    }

    if (clauses)
    {
        o.indent = o.indent + 1;
        for (usz i = 0; i < n.child_count; i++)
        {
            Node* c = n.children[i];
            if (c.kind != Nk.N_CLAUSE) { continue; }
            o.newline();
            o.indent_to_here();
            o.tok("| ");
            if (c.child_count > 0) { sp_pattern(c.children[0], it, o); }
            else { o.tok("()"); }
            // guard
            for (usz j = 1; j < c.child_count; j++)
            {
                if (c.children[j].kind == Nk.N_GUARD)
                {
                    o.tok(" if ");
                    if (c.children[j].child_count > 0)
                    {
                        sp_expr(c.children[j].children[0], it, 0, o);
                    }
                }
            }
            o.tok(" -> ");
            Node* body = null;
            for (usz j = c.child_count; j > 0; j--)
            {
                if (c.children[j - 1].kind != Nk.N_GUARD) { body = c.children[j - 1]; break; }
            }
            if (body != null) { sp_expr(body, it, 0, o); }
        }
        o.indent = o.indent - 1;
        o.newline();
        return;
    }

    // Brace style: the body is the trailing N_BLOCK child.
    Node* body = null;
    for (usz i = n.child_count; i > 0; i--)
    {
        if (n.children[i - 1].kind == Nk.N_BLOCK) { body = n.children[i - 1]; break; }
    }
    /*
     A fn with neither clauses nor a block is a SIGNATURE: an interface member,
     a prelude declaration, an `extern fn`. The `{ }` fallback turned every one
     of them into a function with an empty body -- and an interface member with
     a body is not a signature any more, so `fn scale : (Self, i64) -> Self { }`
     inside an `interface` block failed to resolve `Self` (E3003, on a
     declaration the source had spelled correctly). Source spells a signature by
     stopping, so the printer does too.
    */
    if (body != null) { o.tok(" "); sp_block_inline(body, it, o); }
    o.newline();
}

// --emit-api mode: while set, sp_decl prints function SIGNATURES only
// (sp_fn_api instead of sp_fn_decl). Module-level like g_print_out: one
// printer runs at a time.
bool g_api_mode;

// Trailing attributes live in the parse-time attribute TABLE keyed by the
// declaration node, not as children — the source printer never emitted
// them, so a print-src round-trip of `fn printf ... #extern("printf")
// #cc(c)` lost the linkage. The API view must carry them: for a
// header-only binding module the attribute IS the contract.
fn void sp_attrs_of(Node* n, SrcOut* o)
{
    // A trailing `#extern("sym")` never reaches the attribute table —
    // skip_trailing_attrs routes it to the ext-sym side channel and
    // attach_ext stores it there. Reconstruct it first so the contract
    // carries the linkage (the leading `#extern("sym")` form does land
    // in the table and comes out of the loop below).
    usz el = 0;
    char* esym = pfront_core::ext_sym_of(n, &el);
    if (esym != null && el > 0)
    {
        o.tok(" #extern(\"");
        o.putn(esym, el);
        o.tok("\")");
    }
    char* nm = null; usz nl = 0;
    char* arg = null; usz al = 0;
    bool isstr = false;
    usz k = 0;
    while (pfront_core::attr_at(n, k, &nm, &nl, &arg, &al, &isstr))
    {
        o.tok(" #");
        o.putn(nm, nl);
        if (al > 0 || isstr)
        {
            o.tok("(");
            if (isstr) { o.tok("\""); }
            if (al > 0) { o.putn(arg, al); }
            if (isstr) { o.tok("\""); }
            o.tok(")");
        }
        k = k + 1;
    }
}

// The API view of one function: visibility, name, generics, signature,
// effect row, attributes — and NO body. Rewrite blocks (N_DECL_FN +
// NF_SYNTHETIC with no signature) are the exception: their lhs ↦ rhs
// rules ARE the contract, so they print in full via sp_fn_decl.
fn void sp_fn_api(Node* n, pfront_core::Interner* it, SrcOut* o)
{
    if ((n.flags & pfront_core::NF_SYNTHETIC) != 0 && n.type_ann == null)
    {
        sp_fn_decl(n, it, o);
        return;
    }
    if (n.kind == Nk.N_DECL_EXTERN_FN)
    {
        // The brace spelling `extern fn putchar(c: i64) -> i64` is already
        // signature-only; append the attributes sp_fn_decl drops.
        sp_visibility(n, o);
        o.tok("extern fn ");
        char* enm = sp_name(n, it);
        o.tok(enm != null ? enm : "_ext");
        sp_param_list(n, it, o);
        o.tok(" -> ");
        if (n.type_ann != null) { sp_type(n.type_ann, it, o); }
        else { o.tok("()"); }
        sp_attrs_of(n, o);
        o.newline();
        return;
    }

    sp_visibility(n, o);
    o.tok("fn ");
    char* nm = sp_name(n, it);
    o.tok(nm != null ? nm : "_fn");
    sp_generic_params(n, it, o);

    // Same two-spelling rule as sp_fn_decl: clauses mean clause form,
    // a trailing block means brace form, neither means clause form with
    // no clauses (a bodyless declaration — print the signature only).
    bool brace_style = false;
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* c = n.children[i];
        if (c.kind == Nk.N_CLAUSE) { brace_style = false; break; }
        if (c.kind == Nk.N_BLOCK) { brace_style = true; }
    }
    if (brace_style)
    {
        sp_param_list(n, it, o);
        o.tok(" -> ");
        if (n.type_ann != null) { sp_type(n.type_ann, it, o); }
        else { o.tok("()"); }
    }
    else
    {
        o.tok(" : ");
        sp_fn_signature_type(n, it, o);
    }
    // The effect row is a suffix of the signature (same rule as sp_fn_decl).
    if (n.type_ann != null && n.type_ann.kind == Nk.N_TY_FN)
    {
        for (usz i = 0; i < n.type_ann.child_count; i++)
        {
            if (n.type_ann.children[i].kind == Nk.N_TY_EFFECT_ROW)
            {
                o.tok(" ");
                sp_effect_row(n.type_ann.children[i], it, o);
                break;
            }
        }
    }
    sp_attrs_of(n, o);
    o.newline();
    // Deliberately no clauses and no body: those are implementation.
}

fn void sp_fields(Node* n, pfront_core::Interner* it, SrcOut* o)
{
    o.tok("{");
    o.indent = o.indent + 1;
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* f = n.children[i];
        if (f.kind != Nk.N_DECL_FIELD) { continue; }
        o.newline();
        o.indent_to_here();
        sp_visibility(f, o);
        char* nm = sp_name(f, it);
        o.tok(nm != null ? nm : "_field");
        if (f.type_ann != null)
        {
            o.tok(" : ");
            sp_type(f.type_ann, it, o);
        }
        else if (f.child_count > 0)
        {
            o.tok(" : ");
            sp_type(f.children[0], it, o);
        }
        o.tok(";");
    }
    o.indent = o.indent - 1;
    if (n.child_count > 0) { o.newline(); o.indent_to_here(); }
    o.tok("}");
    o.newline();
}

fn void sp_variants(Node* n, pfront_core::Interner* it, SrcOut* o)
{
    o.tok("{");
    o.indent = o.indent + 1;
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* v = n.children[i];
        if (v.kind != Nk.N_DECL_VARIANT) { continue; }
        o.newline();
        o.indent_to_here();
        char* nm = sp_name(v, it);
        o.tok(nm != null ? nm : "_V");
        if (v.child_count > 0)
        {
            o.tok("(");
            for (usz j = 0; j < v.child_count; j++)
            {
                if (j > 0) { o.tok(", "); }
                sp_type(v.children[j], it, o);
            }
            o.tok(")");
        }
        o.tok(",");
    }
    o.indent = o.indent - 1;
    if (n.child_count > 0) { o.newline(); o.indent_to_here(); }
    o.tok("}");
    o.newline();
}

fn void sp_decl(Node* n, pfront_core::Interner* it, SrcOut* o)
{
    if (n == null) { return; }
    o.indent_to_here();

    switch (n.kind)
    {
        case N_MODULE:
        {
            // `mod a.b` lives in name_id; the declarations are CHILDREN. A
            // printer that emits only the name silently drops the whole file.
            char* nm = sp_name(n, it);
            o.tok("mod ");
            o.tok(nm != null ? nm : "_mod");
            o.newline();
            for (usz i = 0; i < n.child_count; i++)
            {
                if (n.children[i].kind == Nk.N_MODULE_PATH) { continue; }
                /*
                 The resolver attaches one synthesized struct per structural
                 record shape to the module root (§11.9). Its name IS the shape
                 signature (`..x:(t);y:(t);`), so printing it emits `struct
                 ..x:(t);y:(t); { ... }` -- not source, and a parse error before
                 anything else in the file is read.
                */
                if (n.children[i].kind == Nk.N_DECL_STRUCT
                    && (n.children[i].flags & pfront_core::NF_STRUCTURAL) != 0) { continue; }
                sp_decl(n.children[i], it, o);
            }
        }
        case N_USE:
        {
            // A `use` keeps its path in name_id ("os.linux"); the parser does
            // not build child segments. The auto-injected `use prelude` also
            // arrives this way.
            o.tok("use ");
            char* nm = sp_name(n, it);
            if (nm != null) { o.tok(nm); }
            else if (n.child_count > 0)
            {
                for (usz i = 0; i < n.child_count; i++)
                {
                    if (i > 0) { o.tok("."); }
                    char* seg = sp_name(n.children[i], it);
                    o.tok(seg != null ? seg : "_");
                }
            }
            else { o.tok("prelude"); }
            // `use a.b as c;` keeps the alias in p.aux (the parser's alias
            // slot). Without it the reprint drops the name that the body
            // uses, and `c.x` no longer resolves.
            if (n.p.aux != 0 && it != null)
            {
                char* al = it.text((uint)n.p.aux);
                if (al != null) { o.tok(" as "); o.tok(al); }
            }
            o.tok(";");
            o.newline();
        }
        case N_DECL_FN:
        case N_DECL_EXTERN_FN:
        {
            if (g_api_mode) { sp_fn_api(n, it, o); }
            else { sp_fn_decl(n, it, o); }
        }
        case N_DECL_STRUCT:
        {
            if ((n.flags & pfront_core::NF_STRUCTURAL) != 0) { break; }
            sp_visibility(n, o);
            o.tok("struct ");
            char* nm = sp_name(n, it);
            o.tok(nm != null ? nm : "_S");
            sp_generic_params(n, it, o);
            o.tok(" ");
            sp_fields(n, it, o);
        }
        case N_DECL_ENUM:
        {
            sp_visibility(n, o);
            o.tok("enum ");
            char* nm = sp_name(n, it);
            o.tok(nm != null ? nm : "_E");
            // `enum Opt<T>` -- the type parameters are children, and dropping
            // them left `T` undefined in every field that named it (E3003).
            sp_generic_params(n, it, o);
            o.tok(" ");
            sp_variants(n, it, o);
        }
        case N_DECL_UNION:
        {
            sp_visibility(n, o);
            o.tok("union ");
            char* nm = sp_name(n, it);
            o.tok(nm != null ? nm : "_U");
            // Same as the enum case: `type Maybe<T> = union` keeps `<T>`.
            sp_generic_params(n, it, o);
            o.tok(" ");
            sp_fields(n, it, o);
        }
        case N_DECL_NEWTYPE:
        {
            o.tok("newtype ");
            char* nm = sp_name(n, it);
            o.tok(nm != null ? nm : "_N");
            if (n.type_ann != null) { o.tok(" = "); sp_type(n.type_ann, it, o); }
            o.tok(";");
            o.newline();
        }
        case N_DECL_TYPE:
        {
            o.tok("type ");
            char* nm = sp_name(n, it);
            o.tok(nm != null ? nm : "_T");
            sp_generic_params(n, it, o);
            o.tok(" = ");
            /*
             Child 0 is a TYPE PARAMETER when the alias is generic
             (`type NonNull<T> = T ∩ ¬null`). Taking it as the body printed the
             binder instead of the aliased type, and the file lost its
             definition.
            */
            Node* body = null;
            for (usz i = 0; i < n.child_count; i++)
            {
                Node* c = n.children[i];
                if (c != null && c.kind != Nk.N_DECL_TYPEPARAM) { body = c; break; }
            }
            if (body != null) { sp_type(body, it, o); }
            else if (n.type_ann != null) { sp_type(n.type_ann, it, o); }
            o.tok(";");
            o.newline();
        }
        case N_DECL_EFFECT:
        {
            o.tok("effect ");
            char* nm = sp_name(n, it);
            o.tok(nm != null ? nm : "_Ef");
            o.tok(" {");
            o.indent = o.indent + 1;
            for (usz i = 0; i < n.child_count; i++)
            {
                Node* op = n.children[i];
                if (op.kind != Nk.N_DECL_EFFECT_OP) { continue; }
                o.newline();
                o.indent_to_here();
                char* on = sp_name(op, it);
                o.tok(on != null ? on : "_op");
                /*
                 An effect operation's signature is its CHILDREN: the parameter
                 type, then the result type (a unit operation such as
                 `emit : () -> ()` has none). Reading type_ann instead emitted
                 a bare `ask;`, and `effect Ask { ask; }` is not parseable --
                 the effect body then swallowed the following declarations.
                */
                if (op.child_count > 0)
                {
                    o.tok(" : ");
                    if (op.child_count == 2)
                    {
                        sp_type(op.children[0], it, o);
                        o.tok(" -> ");
                        sp_type(op.children[1], it, o);
                    }
                    else
                    {
                        o.tok("() -> ");
                        sp_type(op.children[op.child_count - 1], it, o);
                    }
                }
                // NO semicolon: an effect body is a block of `name : sig`
                // lines, and `ask : i64 -> i64;` is rejected with E1095.
                // Verified by compiling both spellings directly rather than
                // guessing from the docs.
            }
            o.indent = o.indent - 1;
            if (n.child_count > 0) { o.newline(); o.indent_to_here(); }
            o.tok("}");
            o.newline();
        }
        case N_DECL_INTERFACE:
        {
            /*
             TWO constructs share this kind:
               named + fields      -> `interface Arith { oadd; oany; }`
               UNNAMED + clauses   -> an `irdl` rule block
             The parser reuses N_DECL_INTERFACE for the second, so printing it
             as an interface lost the entire IRDL block and the rules never
             reached the output. name_id distinguishes them.
            */
            char* nm0 = sp_name(n, it);
            /*
             THREE constructs share N_DECL_INTERFACE:
               dialect NAME + fields    -> `dialect` (NF_SYNTHETIC, layout body)
               interface NAME + fns     -> `interface` (layout body)
               UNNAMED + clauses        -> an `irdl` rule block
             The first two are told apart by NF_SYNTHETIC, which
             parse_dialect_decl stamps. Both are LAYOUT blocks in this
             language: the `{ }` form is accepted by the parser but is not how
             any source writes them, and the printer emitted braces which then
             failed to close (E1097).
            */
            bool is_dialect = (n.flags & pfront_core::NF_SYNTHETIC) != 0;
            bool is_irdl = (nm0 == null) && n.child_count > 0 && n.children[0].kind == Nk.N_CLAUSE;
            if (is_irdl)
            {
                o.tok("irdl");
                o.indent = o.indent + 1;
                for (usz i = 0; i < n.child_count; i++)
                {
                    Node* rule = n.children[i];
                    if (rule.kind != Nk.N_CLAUSE) { continue; }
                    o.newline();
                    o.indent_to_here();
                    if (rule.child_count > 0)
                    {
                        Node* head = rule.children[0];
                        if (head.kind == Nk.N_MODULE_PATH)
                        {
                            for (usz j = 0; j < head.child_count; j++)
                            {
                                if (j > 0) { o.tok("."); }
                                char* seg = sp_name(head.children[j], it);
                                o.tok(seg != null ? seg : "_");
                            }
                        }
                        else { sp_pattern(head, it, o); }
                    }
                    /*
                     Rule shape: PATH [operands] , guard -> body, where the
                     comma precedes the GUARD only:
                         Arith.oadd [a : i32, b : i32], b < 0 \xe2\x86\xa6 neg(a)
                     child 1 is the operand array, and any further child before
                     the body is the guard. Putting a comma after the path was
                     wrong (`Arith.oadd, [...]`), and omitting the guard's
                     comma was equally wrong (E1100).
                    */
                    for (usz j = 1; j + 1 < rule.child_count; j++)
                    {
                        o.tok(j == 1 ? " " : ", ");
                        sp_expr(rule.children[j], it, 0, o);
                    }
                    o.tok(" \xe2\x86\xa6 ");
                    sp_expr(rule.children[rule.child_count - 1], it, 0, o);
                }
                o.indent = o.indent - 1;
                o.newline();
                o.indent_to_here();
                o.newline();
                o.indent_to_here();
                return;
            }
            o.tok(is_dialect ? "dialect " : "interface ");
            char* nm = sp_name(n, it);
            o.tok(nm != null ? nm : "_I");
            o.indent = o.indent + 1;
            for (usz i = 0; i < n.child_count; i++)
            {
                Node* m = n.children[i];
                o.newline();
                o.indent_to_here();
                // An interface member is an N_DECL_FIELD, possibly with no
                // signature at all (`opcode oadd`). sp_decl has no field case,
                // so it printed "unprintable declaration: field" and the
                // interface then failed to close.
                if (m.kind == Nk.N_DECL_FN || m.kind == Nk.N_DECL_EXTERN_FN)
                {
                    sp_fn_decl(m, it, o);
                    continue;
                }
                if (m.kind == Nk.N_DECL_FIELD)
                {
                    // Restore the member keyword. `opcode`/`node`/`edge`/...
                    // are interchangeable to the parser but not to a reader,
                    // and printing them all as bare names lost the word.
                    if (m.member_kw >= 0)
                    {
                        o.tok(ir_kw_word(m.member_kw));
                        o.tok(" ");
                    }
                    char* mn = sp_name(m, it);
                    o.tok(mn != null ? mn : "_");
                    Node* ty = m.type_ann;
                    if (ty == null && m.child_count > 0) { ty = m.children[0]; }
                    if (ty != null && pfront_core::is_type(ty.kind))
                    {
                        o.tok(" : ");
                        sp_type(ty, it, o);
                    }
                    // A dialect member is a layout line with NO semicolon:
                    // `opcode oadd`, not `opcode oadd;`. Only an interface
                    // field (an fn signature line) takes one, and those go
                    // through sp_fn_decl above, not here.
                    if (!is_dialect) { o.tok(";"); }
                }
                else { sp_decl(m, it, o); }
            }
            o.indent = o.indent - 1;
            o.newline();
        }
        case N_DECL_GRAPH:
        {
            /*
             An `irdl` block: a name (or none) and a list of lowering rules
                 Arith.oadd [a : i32, 0] ↦ id(a)
             Each rule is an N_CLAUSE whose head is a module path and whose
             body is the right-hand side. This construct had NO printer case,
             so a file using IRDL lost the whole block.
            */
            char* nm = sp_name(n, it);
            o.tok("irdl");
            if (nm != null) { o.tok(" "); o.tok(nm); }
            o.indent = o.indent + 1;
            for (usz i = 0; i < n.child_count; i++)
            {
                Node* rule = n.children[i];
                if (rule.kind != Nk.N_CLAUSE) { continue; }
                o.newline();
                o.indent_to_here();
                if (rule.child_count > 0)
                {
                    Node* head = rule.children[0];
                    if (head.kind == Nk.N_MODULE_PATH)
                    {
                        for (usz j = 0; j < head.child_count; j++)
                        {
                            if (j > 0) { o.tok("."); }
                            char* seg = sp_name(head.children[j], it);
                            o.tok(seg != null ? seg : "_");
                        }
                    }
                    else { sp_pattern(head, it, o); }
                }
                // The operand list, then any guard, then the body.
                for (usz j = 1; j + 1 < rule.child_count; j++)
                {
                    o.tok(" ");
                    sp_expr(rule.children[j], it, 0, o);
                }
                o.tok(" â¦ ");
                sp_expr(rule.children[rule.child_count - 1], it, 0, o);
            }
            o.indent = o.indent - 1;
            o.newline();
        }
        case N_DECL_IMPL:
        {
            /*
             `impl Iface for Type` has TWO type children (the interface, then
             the target); a plain `impl Type` has one. The old code printed the
             first child's NAME and then its type text -- so `impl Area for Pt`
             came out as `impl AreaArea {`: the interface twice, the `for`
             target never, and the result an unknown-type error on a
             declaration the source spelled correctly.
            */
            bool for_form = n.child_count > 1 && is_type_node(n.children[1]);
            o.tok("impl ");
            if (n.child_count > 0)
            {
                sp_type(n.children[0], it, o);
                if (for_form)
                {
                    o.tok(" for ");
                    sp_type(n.children[1], it, o);
                }
            }
            o.tok(" {");
            o.indent = o.indent + 1;
            for (usz i = 0; i < n.child_count; i++)
            {
                if (n.children[i].kind == Nk.N_DECL_FN || n.children[i].kind == Nk.N_DECL_EXTERN_FN)
                {
                    o.newline();
                    sp_decl(n.children[i], it, o);
                }
            }
            o.indent = o.indent - 1;
            o.indent_to_here();
            o.tok("}");
            o.newline();
        }
        case N_DECL_LET:
        case N_DECL_CONST:
        case N_DECL_STATIC:
        {
            // `pub const`/`pub static`/`pub let` carry NF_PUB from parse_decl;
            // without this the printer dropped the modifier and a round-trip
            // turned an export into a private binding.
            sp_visibility(n, o);
            sp_stmt(n, it, o);
        }
        case N_DOC:
        {
            // Doc comments are not nodes on the parse path in the current
            // front end; if one arrives, print it as a comment so the output
            // stays valid source.
            o.tok("-- doc");
            o.newline();
        }
        default:
        {
            o.tok("/* unprintable declaration: ");
            o.puts(pfront_core::kind_name(n.kind));
            o.tok(" */");
            o.newline();
        }
    }
}

// ── Entry point ─────────────────────────────────────────────────────────────

struct PrintStats
{
    usz decls;
    usz statements;
    usz unprintable;
    bool oom;
}

fn void print_stats_init(PrintStats* s)
{
    s.decls = 0; s.statements = 0; s.unprintable = 0; s.oom = false;
}

// Print `root`'s children as a translation unit and return the byte length.
// The buffer is owned by the printer and valid until the next call.
// The buffer lives in the printer; `print_buffer` hands it to the caller so
// main can write it without the printer depending on stdout policy.
SrcOut g_print_out;

fn char* print_buffer()
{
    return g_print_out.buf;
}

/*
 Write the printed source to a FILE.

 `--print-src -o out.pie` uses this instead of stdout, and the reason is a
 measurement that went wrong once: the first version wrote to stdout, and the
 gate that consumed it had to strip the compiler's diagnostic trailer with
 `grep -vE '^  [a-z]'`. That pattern also matches INDENTED SOURCE (`  x : i64;`),
 so it deleted half of every real file and the round trip appeared to pass on
 source that had been eaten. A separate stream makes the property measure the
 printer instead of the filter.
*/
extern fn void* fopen(char* path, char* mode);
extern fn int fwrite(void* ptr, usz size, usz n, void* f);
extern fn int fclose(void* f);

fn bool print_source_to_file(Node* root, pfront_core::Interner* it, char* path)
{
    usz n = print_source(root, it);
    void* f = fopen(path, "wb");
    if (f == null) { return false; }
    if (n > 0) { fwrite(&g_print_out.buf[0], 1, n, f); }
    fclose(f);
    return true;
}

fn usz print_source(Node* root, pfront_core::Interner* it)
{
    SrcOut* out = &g_print_out;
    out.init();
    if (root == null) { return 0; }

    for (usz i = 0; i < root.child_count; i++)
    {
        Node* d = root.children[i];
        if (d == null) { continue; }
        /*
         SKIP SYNTHETIC declarations. `--print-src` runs the whole pipeline,
         and some theory passes MUTATE the tree in place: theory_crdt's
         split-reduction transform unrolls a counted loop and inserts synthetic
         twins (`c_u2_0`, `acc_u2_0`, a doubled while body) directly into the
         program. Those nodes are stamped NF_SYNTHETIC precisely so a consumer
         can tell them from source -- theory_crdt.c3:1572 says so in as many
         words ("the transform's output is not re-analysed"). The printer read
         the mutated tree and emitted the transformation, so the output named
         bindings that do not exist in the source and could not compile.
        */
        if ((d.flags & pfront_core::NF_SYNTHETIC) != 0) { continue; }
        sp_decl(d, it, out);
    }
    return out.len;
}

// --emit-api: the module's contract surface, printed into g_print_out.
// Runs on the PARSED tree (before resolution, like --fmt): NF_PUB and the
// attribute table are parse-time facts, and the contract must show what
// the SOURCE promises — not what a later pass kept. Function bodies are
// omitted; structs, enums, consts and rewrite rules print in full because
// their contents are part of the contract. An unmarked declaration is
// module-private (the parser's default); `pub` marks exports.
fn usz emit_api(Node* root, pfront_core::Interner* it, char* path)
{
    SrcOut* out = &g_print_out;
    out.init();
    if (root == null) { return 0; }

    usz npub = 0;
    usz npriv = 0;
    for (usz i = 0; i < root.child_count; i++)
    {
        Node* d = root.children[i];
        if (d == null || (d.flags & pfront_core::NF_SYNTHETIC) != 0) { continue; }
        if (!pfront_core::is_decl(d.kind)) { continue; }
        if ((d.flags & pfront_core::NF_PUB) != 0) { npub = npub + 1; }
        else { npriv = npriv + 1; }
    }

    out.tok("-- api ");
    if (path != null)
    {
        char* base = path;
        for (usz i = 0; path[i] != 0; i++) { if (path[i] == '/') { base = path + i + 1; } }
        out.tok(base);
    }
    out.tok(" — ");
    out.put_int((long)npub);
    out.tok(" exported / ");
    out.put_int((long)npriv);
    out.tok(" private — bodies omitted\n");

    g_api_mode = true;
    for (usz i = 0; i < root.child_count; i++)
    {
        Node* d = root.children[i];
        if (d == null || (d.flags & pfront_core::NF_SYNTHETIC) != 0) { continue; }
        if (d.kind == Nk.N_USE)
        {
            // The implicit `use prelude` the loader injects is wiring, not API.
            char* nm = it.text(d.name_id);
            if (nm != null && strcmp(nm, "prelude") == 0) { continue; }
        }
        sp_decl(d, it, out);
    }
    g_api_mode = false;
    return out.len;
}
