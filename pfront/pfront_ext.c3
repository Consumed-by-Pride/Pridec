// ============================================================================
// pfront_ext.c3 — Pride front-end: extended surface + analyses (part 5)
// ----------------------------------------------------------------------------
// Everything here operates on the AST that pfront_parse builds and
// pfront_resolve binds. It is split out so the core parser stays readable.
//
//   1. Effect surface      — perform / resume / handler sugar
//   2. Inline assembly     — asm blocks with operand constraints
//   3. Metaprogramming     — macro / rewrite / pgen / dialect declarations
//   4. Effect inference    — propagate the EFF_* lattice bottom-up
//   5. Reachability + lint — unused bindings, dead code, unreachable arms
//   6. Exhaustiveness      — match/clause coverage over enum variants
//   7. Statistics          — the numbers the driver reports
// ============================================================================

module pfront_ext;

import pfront_lex;
import pfront_core;
import pfront_parse;
import pfront_loadstore;

alias Tk    = pfront_lex::TokenType;
alias Tok   = pfront_lex::Token;
alias Node  = pfront_core::PNode;
alias Nk    = pfront_core::NodeKind;
alias Arena = pfront_core::Arena;
alias Parser = pfront_parse::Parser;

extern fn int printf(char* fmt, ...);

// Does this token begin a top-level declaration? Used to terminate un-braced
// theory blocks whose closing DEDENT has already been consumed.
/*
 Does this token begin a declaration?

 Used by block-scanning constructs (rewrite rules, dialect members) to
 stop before the next item instead of swallowing it.

 `let` is in the list because rule sets are first-class VALUES (spec §16):
 `let arith : Rewrite = rewrite ...`, and two in a row is the documented
 way to build sets for `++` composition. Without it a rewrite block
 scanned past its closing DEDENT, hit the next `let`, and tried to parse
 it as a rule left-hand side. It was missing because the stdlib's only
 rewrite is a declaration at module scope, so nothing exercised the value
 form.
*/
fn bool starts_declaration(Tk t)
{
    switch (t)
    {
        case TOKEN_KW_FN:
        case TOKEN_KW_STRUCT:
        case TOKEN_KW_UNION:
        case TOKEN_KW_ENUM:
        case TOKEN_KW_TYPE:
        case TOKEN_KW_NEWTYPE:
        case TOKEN_KW_EFFECT:
        case TOKEN_KW_INTERFACE:
        case TOKEN_KW_IMPL:
        case TOKEN_KW_EXTERN:
        case TOKEN_KW_USE:
        case TOKEN_KW_MOD:
        case TOKEN_KW_CONST:
        case TOKEN_KW_STATIC:
        case TOKEN_KW_LET:
        case TOKEN_KW_MACRO:
        case TOKEN_KW_REWRITE:
        case TOKEN_KW_RULE:
        case TOKEN_KW_DIALECT:
        case TOKEN_KW_PGEN:
        case TOKEN_KW_IRDL:
            return true;
        default:
            return false;
    }
}

// ════════════════════════════════════════════════════════════════════════════
// 1. EFFECT SURFACE
// ════════════════════════════════════════════════════════════════════════════

// `perform` and `resume` are lexed as ordinary identifiers, so they are
// recognised contextually: `perform` followed by a path, `resume` followed by
// `(` or an expression. Treating them as keywords in the lexer would break
// every program that uses either word as a variable.
fn bool Parser.at_perform(Parser* p)
{
    if (!p.check(Tk.TOKEN_IDENT)) { return false; }
    Tok t = p.cur();
    if (t.len != 7) { return false; }
    if (t.start[0] != 'p' || t.start[1] != 'e' || t.start[2] != 'r') { return false; }
    Tk nx = p.peek(1).type;
    return nx == Tk.TOKEN_IDENT || nx == Tk.TOKEN_TYPEVAR;
}

fn bool Parser.at_resume(Parser* p)
{
    if (!p.check(Tk.TOKEN_IDENT)) { return false; }
    Tok t = p.cur();
    if (t.len != 6) { return false; }
    if (t.start[0] != 'r' || t.start[1] != 'e' || t.start[2] != 's') { return false; }
    if (t.start[3] != 'u' || t.start[4] != 'm' || t.start[5] != 'e') { return false; }
    // Continuations are invoked by JUXTAPOSITION, not just by call syntax:
    // v.md §10.3 — "Continuations resume by juxtaposition application: `k v`".
    // So `resume 2` and `resume x` are as valid as `resume(2)`, and the
    // stdlib writes the juxtaposed form 4x more often. Requiring '(' left
    // `resume v` parsed as a bare identifier, which then failed to resolve.
    //
    // Only a token that can BEGIN an expression counts. Anything else means
    // `resume` is being used as an ordinary variable name, which the
    // contextual treatment exists to allow.
    Tk nx = p.peek(1).type;
    return nx == Tk.TOKEN_LPAREN
        || nx == Tk.TOKEN_IDENT
        || nx == Tk.TOKEN_TYPEVAR
        || nx == Tk.TOKEN_LIT_INT
        || nx == Tk.TOKEN_LIT_FLOAT
        || nx == Tk.TOKEN_LIT_BOOL
        || nx == Tk.TOKEN_LIT_CHAR
        || nx == Tk.TOKEN_LIT_STRING
        || nx == Tk.TOKEN_LIT_NULL
        || nx == Tk.TOKEN_KW_SELF
        || nx == Tk.TOKEN_LBRACK;
}

// `perform Effect.op(a, b)` — invoke an algebraic effect operation.
fn Node* Parser.parse_perform(Parser* p)
{
    Tok t = p.advance();
    Node* n = p.mk_at(Nk.N_EXPR_PERFORM, t);
    n.effects = n.effects | pfront_core::EFF_IO;
    Node* path = p.parse_module_path();
    p.add(n, path);
    if (path != null && path.child_count > 0)
    {
        n.name_id = path.children[path.child_count - 1].name_id;
    }
    if (p.accept(Tk.TOKEN_LPAREN))
    {
        while (!p.check(Tk.TOKEN_RPAREN) && !p.at_end())
        {
            p.add(n, p.parse_expr());
            if (!p.accept(Tk.TOKEN_COMMA)) { break; }
        }
        p.expect(Tk.TOKEN_RPAREN, 1200, "expected ')' to close perform arguments");
    }
    return n;
}

// `resume(v)` / `resume v` — continue a captured continuation.
fn Node* Parser.parse_resume(Parser* p)
{
    Tok t = p.advance();
    Node* n = p.mk_at(Nk.N_EXPR_RESUME, t);
    n.effects = n.effects | pfront_core::EFF_IO;
    if (p.accept(Tk.TOKEN_LPAREN))
    {
        if (!p.check(Tk.TOKEN_RPAREN)) { p.add(n, p.parse_expr()); }
        p.expect(Tk.TOKEN_RPAREN, 1201, "expected ')' after resume value");
        return n;
    }
    if (pfront_parse::tok_starts_expr(p.ct())) { p.add(n, p.parse_expr()); }
    return n;
}

// ════════════════════════════════════════════════════════════════════════════
// 2. INLINE ASSEMBLY
// ════════════════════════════════════════════════════════════════════════════
// asm { "mov rax, 1" : "=r"(out) : "r"(in) : "memory" }
fn Node* Parser.parse_asm(Parser* p)
{
    Tok t = p.advance();
    Node* n = p.mk_at(Nk.N_EXPR_ASM, t);
    n.effects = n.effects | pfront_core::EFF_UNSAFE | pfront_core::EFF_IO;

    // Optional qualifiers: asm volatile / asm intel
    while (p.check(Tk.TOKEN_IDENT))
    {
        Tok q = p.cur();
        if (q.len == 8 && q.start[0] == 'v') { p.advance(); n.p.aux = n.p.aux | 1; continue; }
        if (q.len == 5 && q.start[0] == 'i') { p.advance(); n.p.aux = n.p.aux | 2; continue; }
        break;
    }

    bool braced = p.accept(Tk.TOKEN_LBRACE);
    p.skip_layout();

    // Template strings.
    while (p.check(Tk.TOKEN_LIT_STRING))
    {
        p.add(n, p.parse_literal());
        p.skip_layout();
    }

    // Up to three colon-separated operand groups: outputs, inputs, clobbers.
    int group = 0;
    while (p.check(Tk.TOKEN_COLON) && group < 3)
    {
        p.advance();
        group = group + 1;
        p.skip_layout();
        while (!p.check(Tk.TOKEN_COLON) && !p.check(Tk.TOKEN_RBRACE)
            && !p.at_end() && !p.check(Tk.TOKEN_NEWLINE))
        {
            if (p.check(Tk.TOKEN_LIT_STRING))
            {
                Node* cons = p.parse_literal();
                cons.p.aux = group;
                p.add(n, cons);
                if (p.accept(Tk.TOKEN_LPAREN))
                {
                    p.add(n, p.parse_expr());
                    p.expect(Tk.TOKEN_RPAREN, 1210, "expected ')' after asm operand");
                }
            }
            else { break; }
            if (!p.accept(Tk.TOKEN_COMMA)) { break; }
            p.skip_layout();
        }
        p.skip_layout();
    }
    if (braced)
    {
        p.skip_layout();
        p.expect(Tk.TOKEN_RBRACE, 1211, "expected '}' to close asm block");
    }
    return n;
}

// ════════════════════════════════════════════════════════════════════════════
// 3. METAPROGRAMMING DECLARATIONS
// ════════════════════════════════════════════════════════════════════════════

// macro name(args) => expansion
fn Node* Parser.parse_macro_decl(Parser* p)
{
    Tok t = p.advance();
    Node* n = p.mk_at(Nk.N_DECL_FN, t);
    n.flags = n.flags | pfront_core::NF_SYNTHETIC;
    Tok nm = p.cur();
    if (pfront_parse::tok_is_member_name(nm.type))
    {
        p.advance();
        n.name_id = p.interner.intern(nm.start, nm.len);
        n.p.sptr = nm.start;
        n.p.slen = nm.len;
    }
    else
    {
        p.err(1220, "expected a macro name");
        return n;
    }
    if (p.accept(Tk.TOKEN_LPAREN))
    {
        while (!p.check(Tk.TOKEN_RPAREN) && !p.at_end())
        {
            p.add(n, p.parse_param());
            if (!p.accept(Tk.TOKEN_COMMA)) { break; }
        }
        p.expect(Tk.TOKEN_RPAREN, 1221, "expected ')' to close macro parameters");
    }
    if (p.accept(Tk.TOKEN_FATARROW) || p.accept(Tk.TOKEN_EQ))
    {
        p.add(n, p.parse_block_or_expr());
    }
    else
    {
        p.skip_newlines();
        if (p.check(Tk.TOKEN_INDENT) || p.check(Tk.TOKEN_LBRACE))
        {
            p.add(n, p.parse_block_or_expr());
        }
    }
    return n;
}

// rewrite { lhs ↦ rhs, ... }
fn Node* Parser.parse_rewrite_decl(Parser* p)
{
    Tok t = p.advance();
    Node* n = p.mk_at(Nk.N_DECL_FN, t);
    n.flags = n.flags | pfront_core::NF_SYNTHETIC;
    if (pfront_parse::tok_is_member_name(p.ct()))
    {
        Tok nm = p.advance();
        n.name_id = p.interner.intern(nm.start, nm.len);
        n.p.sptr = nm.start;
        n.p.slen = nm.len;
    }
    p.skip_newlines();
    bool braced = p.accept(Tk.TOKEN_LBRACE);
    bool indented = false;
    if (!braced) { indented = p.accept(Tk.TOKEN_INDENT); }
    int rule_col = -1;
    /*
     Anchor on the first rule token's COLUMN. The loop below breaks on
     TOKEN_DEDENT, but its own bottom `skip_layout()` has already eaten
     every DEDENT between rules -- so after the LAST rule that check
     could never fire, and the function body that follows
     (`(n + 0) |> opt` at the let's own indentation) was swallowed as a
     barless rule with no arrow (`p.add(n, lhs)`), truncating the
     function to its rule block. A next line that starts a DECLARATION
     was saved by starts_declaration; a bare expression was not. The
     column of the first rule (the `|` after the INDENT) is the honest
     boundary: anything written left of the rule column is outside the
     block.
    */
    p.skip_layout();
    if (indented && !p.at_end()) { rule_col = (int)p.cur().col; }
    while (!p.at_end())
    {
        if (braced && p.check(Tk.TOKEN_RBRACE)) { break; }
        if (indented && (p.check(Tk.TOKEN_DEDENT) || (rule_col > 0 && (int)p.cur().col < rule_col)))
        {
            // The next statement has begun (see Parser.expr_stop): without
            // this, parse_postfix folded a leading `(` of the next line into
            // the rewrite fn as a call, and `|>` was absorbed as infix.
            p.expr_stop = true;
            break;
        }
        if (!braced && !indented) { break; }
        // Rules may be written `| lhs -> rhs` (matching clause syntax) or bare
        // `lhs ↦ rhs`. Accept both; the leading bar is purely visual.
       
        p.accept(Tk.TOKEN_PIPE);
        if (p.check(Tk.TOKEN_RBRACE) || p.check(Tk.TOKEN_DEDENT) || p.at_end()) { break; }
        // A declaration keyword ends the block: an un-braced `rewrite` is
        // closed by dedent, and if that DEDENT was already consumed the next
        // `fn`/`struct`/... would otherwise be swallowed as a rule.
        if (starts_declaration(p.ct())) { break; }
        bool sv_bar = p.in_fn_sig;
        p.in_fn_sig = true;
        Node* lhs = p.parse_expr();
        /*
         Conditional rules, spec §16:
             | x * n, is_power_of_2(n) ↦ x << log2(n)
         Everything between the first comma and the arrow is a GUARD (up
         to three, conjoined). Before this the comma ended the rule: the
         lhs was filed as a bare pattern, and `is_power_of_2(n) ↦ ...`
         became a second rule that rewrote every call to is_power_of_2.
        */
        Node*[3] guards;
        usz guard_count = 0;
        while (p.accept(Tk.TOKEN_COMMA))
        {
            if (p.check(Tk.TOKEN_MAPSTO) || p.check(Tk.TOKEN_ARROW)
             || p.check(Tk.TOKEN_ARROW_ASCII) || p.check(Tk.TOKEN_FATARROW)) { break; }
            Node* g = p.parse_expr();
            if (g == null) { break; }
            if (guard_count < 3) { guards[guard_count] = g; guard_count = guard_count + 1; }
        }
        p.in_fn_sig = sv_bar;
        if (p.accept(Tk.TOKEN_MAPSTO) || p.accept(Tk.TOKEN_ARROW)
         || p.accept(Tk.TOKEN_ARROW_ASCII) || p.accept(Tk.TOKEN_FATARROW))
        {
            Node* rhs = p.parse_arm_body();
            Node* rule = p.mk(Nk.N_CLAUSE, lhs == null ? 0 : lhs.line,
                                            lhs == null ? 0 : lhs.col);
            p.add(rule, lhs);
            p.add(rule, rhs);
            for (usz gi = 0; gi < guard_count; gi++) { p.add(rule, guards[gi]); }
            p.add(n, rule);
        }
        else { p.add(n, lhs); }
        p.accept(Tk.TOKEN_COMMA);
        p.skip_layout();
    }
    if (indented) { while (p.accept(Tk.TOKEN_DEDENT)) {} }
    if (braced) { p.expect(Tk.TOKEN_RBRACE, 1230, "expected '}' to close rewrite block"); }
    return n;
}

// `rule name = lhs ↦ rhs` / `rule name = lhs, guard ↦ rhs` — a single named
// rule, spec §16. Produces the same synthetic N_DECL_FN as a one-rule
// `rewrite name` block so every consumer treats the two spellings alike.
fn Node* Parser.parse_rule_decl(Parser* p)
{
    Tok t = p.advance();
    Node* n = p.mk_at(Nk.N_DECL_FN, t);
    n.flags = n.flags | pfront_core::NF_SYNTHETIC;
    if (pfront_parse::tok_is_member_name(p.ct()))
    {
        Tok nm = p.advance();
        n.name_id = p.interner.intern(nm.start, nm.len);
        n.p.sptr = nm.start;
        n.p.slen = nm.len;
    }
    if (!p.accept(Tk.TOKEN_EQ)) { p.accept(Tk.TOKEN_COLON); }
    p.accept(Tk.TOKEN_PIPE);
    bool sv_bar = p.in_fn_sig;
    p.in_fn_sig = true;
    Node* lhs = p.parse_expr();
    Node*[3] guards;
    usz guard_count = 0;
    while (p.accept(Tk.TOKEN_COMMA))
    {
        if (p.check(Tk.TOKEN_MAPSTO) || p.check(Tk.TOKEN_ARROW)
         || p.check(Tk.TOKEN_ARROW_ASCII) || p.check(Tk.TOKEN_FATARROW)) { break; }
        Node* g = p.parse_expr();
        if (g == null) { break; }
        if (guard_count < 3) { guards[guard_count] = g; guard_count = guard_count + 1; }
    }
    p.in_fn_sig = sv_bar;
    if (p.accept(Tk.TOKEN_MAPSTO) || p.accept(Tk.TOKEN_ARROW)
     || p.accept(Tk.TOKEN_ARROW_ASCII) || p.accept(Tk.TOKEN_FATARROW))
    {
        Node* rhs = p.parse_arm_body();
        Node* rule = p.mk(Nk.N_CLAUSE, lhs == null ? t.line : lhs.line,
                                        lhs == null ? t.col : lhs.col);
        p.add(rule, lhs);
        p.add(rule, rhs);
        for (usz gi = 0; gi < guard_count; gi++) { p.add(rule, guards[gi]); }
        p.add(n, rule);
    }
    else
    {
        p.err(1231, "expected '↦' in rule declaration");
        if (lhs != null) { p.add(n, lhs); }
    }
    return n;
}

// `pgen name where [pattern] ↦ action` — a pattern-generation clause set that
// theory_irdl compiles into one decision tree.
fn Node* Parser.parse_pgen_decl(Parser* p)
{
    Tok t = p.advance();
    Node* n = p.mk_at(Nk.N_DECL_FN, t);
    n.flags = n.flags | pfront_core::NF_SYNTHETIC;
    n.p.aux = 2;   // marks a pgen rather than a rewrite block
    if (pfront_parse::tok_is_member_name(p.ct()))
    {
        Tok nm = p.advance();
        n.name_id = p.interner.intern(nm.start, nm.len);
        n.p.sptr = nm.start;
        n.p.slen = nm.len;
    }
    p.parse_typarams(n);

    /*
     The spec's PGL header ends in an ARROW before the rule body:

         pgen elim_add_zero<T : Numeric> →
           [x : T] where [_ + 0 | 0 + _] ↦ x

     Nothing consumed it, so the parser looked for a rule where the `→`
     was and reported "expected an expression" on the header line. Both
     spellings are accepted, as everywhere else in the grammar.
    */
    if (!p.accept(Tk.TOKEN_ARROW)) { p.accept(Tk.TOKEN_ARROW_ASCII); }

    p.skip_newlines();
    bool braced = p.accept(Tk.TOKEN_LBRACE);
    bool indented = false;
    if (!braced) { indented = p.accept(Tk.TOKEN_INDENT); }
    p.skip_layout();
    /*
     A rule body need not be indented or braced: the one-line spelling

         pgen e<T> -> where [x + 0] ↦ x

     has no INDENT after the arrow. `first` lets exactly one rule parse in
     that shape; the bottom skip_layout + the same checks end the loop
     before the next statement is eaten.
    */
    bool first = true;
    while (!p.at_end())
    {
        if (braced && p.check(Tk.TOKEN_RBRACE)) { break; }
        if (indented && p.check(Tk.TOKEN_DEDENT)) { break; }
        if (!braced && !indented && !first) { break; }
        first = false;
        // A declaration keyword ends the block, exactly as in a rewrite:
        // without this the next `pgen`/`fn` is eaten as a rule.
        if (starts_declaration(p.ct())) { break; }
        /*
         Two rule shapes share this loop. The bindings-first shape starts
         at `[x : T]`; the conditions-only one-liner starts at `where`:

             pgen e<T> -> where [x + 0] ↦ x

         A leading `where` followed by `[` is the one-liner's condition
         list, NOT a pattern -- parse_pattern on it dies at the first
         operator ("expected ']' to close array pattern", measured on the
         one-line spelling). The bracket is parsed as expressions by the
         conditions section below; only a non-`where` head is a pattern.
        */
        p.skip_layout();
        bool top_where = p.accept(Tk.TOKEN_KW_WHERE);
        p.accept(Tk.TOKEN_PIPE);
        Node* pat = null;
        if (!(top_where && p.check(Tk.TOKEN_LBRACK))) { pat = p.parse_pattern(); }

        Node* rule = p.mk(Nk.N_CLAUSE, pat == null ? t.line : pat.line,
                                        pat == null ? t.col : pat.col);
        p.add(rule, pat);
        /*
         `[bindings] where [conditions] ↦ action` — the condition list is
         part of the rule, between the binding pattern and the arrow.
         Skipping it left `where` sitting where the arrow was expected.
        */
        /*
         The conditions `where` sits on the NEXT line when the bindings
         are: parse_pattern stopped at the `]` of `[x : T]` and left the
         cursor on the NEWLINE before `where` — accept() matches the
         CURRENT token only, so the mid-loop where-accept failed every
         time, the rule closed without its conditions, and the next
         iteration's top accept(WHERE) ate the real one, feeding
         `[x + 0]` to parse_pattern as an array PATTERN: "expected ']'
         to close array pattern" on the first operator. skip_layout
         first so the accept sees the keyword.
        */
        p.skip_layout();
        bool conds_now = p.accept(Tk.TOKEN_KW_WHERE);
        if (!conds_now && top_where && p.check(Tk.TOKEN_LBRACK)) { conds_now = true; }   // one-liner: the top `where` was already taken
        if (conds_now)
        {
            /*
             `[bindings] where [conditions] ↦ action`.

             The CONDITIONS are match expressions over the AST, not
             patterns: `[_ + 0 | 0 + _]`, `[x * n, is_power_of_2(n)]`.
             Parsing them as a pattern failed on the first operator — an
             array PATTERN accepts only sub-patterns, so `x + 0` broke at
             the `+` with "expected ']' to close array pattern".

             Read them as a bracketed list of EXPRESSIONS instead, which
             also gives `is_power_of_2(n)` — a call, impossible in a
             pattern — somewhere to live.
            */
            if (p.accept(Tk.TOKEN_LBRACK))
            {
                Node* conds = p.mk_at(Nk.N_EXPR_ARRAY, t);
                while (!p.check(Tk.TOKEN_RBRACK) && !p.at_end())
                {
                    bool sv_c = p.in_fn_sig;
                    // `|` separates alternatives here, not a bitwise-or.
                    p.in_fn_sig = true;
                    Node* c = p.parse_expr();
                    p.in_fn_sig = sv_c;
                    if (c != null) { p.add(conds, c); }
                    if (p.accept(Tk.TOKEN_PIPE)) { continue; }
                    if (!p.accept(Tk.TOKEN_COMMA)) { break; }
                }
                p.expect(Tk.TOKEN_RBRACK, 1262, "expected ']' after PGL condition list");
                p.add(rule, conds);
            }
        }

        /*
         The action arrow sits on the next line as often as not
         (`[x * 2]\n  ↦ x << 1`); accept() matches the current token
         only, so without skip_layout the body was skipped, the rule
         closed body-less, and `↦ x` was parsed as the NEXT statement
         ("expected a pattern" on the arrow).
        */
        p.skip_layout();
        if (p.accept(Tk.TOKEN_MAPSTO) || p.accept(Tk.TOKEN_ARROW)
         || p.accept(Tk.TOKEN_ARROW_ASCII) || p.accept(Tk.TOKEN_FATARROW))
        {
            p.add(rule, p.parse_arm_body());
        }
        p.add(n, rule);
        p.accept(Tk.TOKEN_COMMA);
        p.skip_layout();
    }
    if (indented) { while (p.accept(Tk.TOKEN_DEDENT)) {} }
    if (braced) { p.expect(Tk.TOKEN_RBRACE, 1260, "expected '}' to close pgen"); }
    return n;
}

const int IRDL_VARIADIC_AUX = 7;   // marks a `..rest` operand in an irdl rule

// `irdl` block: lowering rules of the form `Dialect.op [a, b] ↦ action`.
/*
 Standalone graph-IR declarations.

 `graph`, `node`, `edge` and `hyperedge` are IR keywords (reference v.md
 §"IRDL keywords"), and the language has always accepted a top-level graph
 description -- the legacy front end parsed it into NODE_GRAPH /
 NODE_NODE_DECL / NODE_EDGE_DECL and the IRDL table counted it, so a file
 that only DESCRIBES a graph (no function, no dialect) is a legal program.

 This front end never had the form at all: `graph cfg` parsed as the keyword
 `graph` in declaration position, which nothing dispatched on, so every
 following line became an unresolved name. Nine errors for five words.

 The shapes are deliberately the ones the legacy parser accepted, with one
 addition -- pfront's reader is layout-based, so a member is either an
 indented line or a braced entry:

     graph cfg
       node entry
       node exit
       edge entry exit

 `edge`/`hyperedge` take endpoint NAMES rather than expressions: they refer
 to nodes declared in the same graph, which is what makes the description a
 graph and not three unrelated statements.
*/
fn Node* Parser.parse_graph_decl(Parser* p)
{
    Tok t = p.advance();                       // `graph`
    Node* n = p.mk_at(Nk.N_DECL_GRAPH, t);
    if (pfront_parse::tok_is_member_name(p.ct()) && !p.check(Tk.TOKEN_NEWLINE))
    {
        Tok nm = p.advance();
        n.name_id = p.interner.intern(nm.start, nm.len);
        n.p.sptr = nm.start;
        n.p.slen = nm.len;
    }
    p.skip_newlines();
    bool braced = p.accept(Tk.TOKEN_LBRACE);
    bool indented = false;
    if (!braced) { indented = p.accept(Tk.TOKEN_INDENT); }
    p.skip_newlines();
    while (!p.at_end())
    {
        if (braced && p.check(Tk.TOKEN_RBRACE)) { break; }
        if (indented && p.check(Tk.TOKEN_DEDENT)) { break; }
        if (!braced && !indented) { break; }
        if (p.check(Tk.TOKEN_NEWLINE)) { p.advance(); continue; }
        if (starts_declaration(p.ct()) && !p.check(Tk.TOKEN_KW_NODE)
            && !p.check(Tk.TOKEN_KW_EDGE) && !p.check(Tk.TOKEN_KW_HYPEREDGE)) { break; }
        Node* m = p.parse_graph_member();
        if (m == null) { break; }
        p.add(n, m);
        if (!braced) { p.skip_newlines(); }
        else { p.skip_layout(); }
    }
    if (indented) { while (p.accept(Tk.TOKEN_DEDENT)) {} }
    if (braced) { p.expect(Tk.TOKEN_RBRACE, 1264, "expected '}' to close graph body"); }
    return n;
}

// `node NAME` / `edge a b` / `hyperedge a b c`. An edge records the endpoint
// names it connects; a node records its name. Both are resolved by name
// against the enclosing graph, so a typo is a diagnostic rather than a
// silently disconnected node.
fn Node* Parser.parse_graph_member(Parser* p)
{
    Tok t = p.advance();
    NodeKind k = t.type == Tk.TOKEN_KW_NODE ? Nk.N_DECL_GRAPH_NODE : Nk.N_DECL_GRAPH_EDGE;
    Node* m = p.mk_at(k, t);
    bool first = true;
    // Endpoint names are ordinary identifiers here, including the ones the
    // lexer keywordised (`exit`, `block`, `region`): in graph-member position
    // they name a node, they do not start a construct.
    while (pfront_parse::tok_is_member_name(p.ct()) && !p.check(Tk.TOKEN_NEWLINE))
    {
        Tok id = p.advance();
        Node* seg = p.mk_at(Nk.N_PATH_SEG, id);
        seg.name_id = p.interner.intern(id.start, id.len);
        seg.p.sptr = id.start;
        seg.p.slen = id.len;
        m.p.aux = m.p.aux + 1;
        if (first)
        {
            m.name_id = seg.name_id;
            m.p.sptr = seg.p.sptr;
            m.p.slen = seg.p.slen;
            first = false;
        }
        p.add(m, seg);
        // An optional `: Type` annotation, as in `node entry : Block*`.
        if (p.accept(Tk.TOKEN_COLON)) { m.type_ann = p.parse_type(); }
        // Endpoints are whitespace-separated (`edge entry exit`); a comma is
        // optional, not required. Requiring one silently kept only the first
        // endpoint and produced a one-ended edge.
        p.accept(Tk.TOKEN_COMMA);
    }
    return m;
}

fn Node* Parser.parse_irdl_decl(Parser* p)
{
    Tok t = p.advance();
    Node* n = p.mk_at(Nk.N_DECL_INTERFACE, t);
    n.flags = n.flags | pfront_core::NF_SYNTHETIC;
    n.p.aux = 3;   // marks an irdl lowering block
    p.skip_newlines();
    bool braced = p.accept(Tk.TOKEN_LBRACE);
    bool indented = false;
    if (!braced) { indented = p.accept(Tk.TOKEN_INDENT); }
    p.skip_layout();
    while (!p.at_end())
    {
        if (braced && p.check(Tk.TOKEN_RBRACE)) { break; }
        if (indented && p.check(Tk.TOKEN_DEDENT)) { break; }
        if (!braced && !indented) { break; }
        /*
         A declaration keyword ends the block.

         `tok_is_member_name` deliberately accepts keywords, so a `dialect`
         or `fn` following an un-braced `irdl` looked like the head of
         another lowering rule and the block ran on to end of file. Every
         later declaration in the module vanished — the file reported one
         parse error and ZERO functions.

         The same guard is already in parse_rewrite_decl and (now)
         parse_pgen_decl; irdl was the one block-scanner without it.
        */
        if (starts_declaration(p.ct())) { break; }
        /*
         PROGRESS GUARD.

         Every other block scanner in this file ends its dispatch with an
         `else { break; }`, so a token it does not recognise terminates
         the block. This loop had no such arm: if parse_module_path
         consumed nothing -- which it does for any token that cannot begin
         a path -- the iteration ended exactly where it started and the
         `while` spun forever, allocating an N_CLAUSE per turn.

         `irdl` followed by `{ *` is eight characters and hung the
         compiler until the OOM killer took it: 3.7 million iterations in
         five seconds, all on the same token (line 2, col 3). Found by
         fuzzing, not by review.

         Checking the TOKEN rather than trusting the sub-parser's return
         is deliberate: parse_module_path returns a node for a partial
         path too, so a null check would not have caught this.
        */
        Tok before = p.cur();
        Node* head = p.parse_module_path();
        if (p.cur().line == before.line && p.cur().col == before.col
            && p.ct() == before.type)
        {
            p.err(1263, "expected a dialect operation name in irdl block");
            break;
        }
        Node* rule = p.mk(Nk.N_CLAUSE, head == null ? t.line : head.line,
                                        head == null ? t.col : head.col);
        p.add(rule, head);
        if (p.check(Tk.TOKEN_LBRACK))
        {
            p.advance();
            Node* binds = p.mk_at(Nk.N_EXPR_ARRAY, t);
            while (!p.check(Tk.TOKEN_RBRACK) && !p.at_end())
            {
                Tok b = p.cur();
                /*
                 A LITERAL operand pattern (`Arith.oadd [a, 0] ↦ a`) selects a
                 rule only when the use site passes that exact literal. The
                 tests/exec/13_irdl_lowering fixture is written this way; a
                 literal here used to end the operand list at the digit.
                */
                if (b.type == Tk.TOKEN_LIT_INT || b.type == Tk.TOKEN_LIT_BOOL
                    || b.type == Tk.TOKEN_LIT_CHAR)
                {
                    Node* lit = p.parse_literal();
                    if (lit != null) { p.add(binds, lit); }
                    if (!p.accept(Tk.TOKEN_COMMA)) { break; }
                    continue;
                }
                // `_` ignores an operand (its evaluation is still checked by the
                // lowering's operand-effect guard).
                // `..rest` (variadic operand): parsed so it can be diagnosed as
                // unsupported (E3222) rather than derailing the whole block.
                // The rest name after `..` is an identifier only: a keyword such as
                // `if` or `return` here is a syntax error, not a variadic name.
                Tk rest_t = p.peek(1).type;
                if (b.type == Tk.TOKEN_DOTDOT && (rest_t == Tk.TOKEN_IDENT || rest_t == Tk.TOKEN_TYPEVAR))
                {
                    p.advance();
                    Tok vt = p.advance();
                    Node* vn = p.mk_at(Nk.N_EXPR_IDENT, vt);
                    vn.name_id = p.interner.intern(vt.start, vt.len);
                    vn.p.sptr = vt.start;
                    vn.p.slen = vt.len;
                    vn.p.aux = IRDL_VARIADIC_AUX;
                    p.add(binds, vn);
                    if (!p.accept(Tk.TOKEN_COMMA)) { break; }
                    continue;
                }
                if (!pfront_parse::tok_is_member_name(b.type) && b.type != Tk.TOKEN_WILDCARD) { break; }
                p.advance();
                Node* bn = p.mk_at(Nk.N_EXPR_IDENT, b);
                bn.name_id = p.interner.intern(b.start, b.len);
                bn.p.sptr = b.start;
                bn.p.slen = b.len;
                /*
                 An IRDL operand may carry a TYPE, which is how the spec
                 writes every example:

                     MyDialect.add_i32 [a : i32, b : i32] ↦ emit_asm(...)

                 Only the bare name was read, so the `:` sat where a `,`
                 or `]` was expected and the whole lowering rule failed.
                 The type is what makes the operand list checkable at all,
                 so it is attached rather than skipped.
                */
                if (p.accept(Tk.TOKEN_COLON)) { bn.type_ann = p.parse_type(); }
                p.add(binds, bn);
                if (!p.accept(Tk.TOKEN_COMMA)) { break; }
            }
            p.expect(Tk.TOKEN_RBRACK, 1261, "expected ']' after IRDL operand list");
            p.add(rule, binds);
            // `Dialect.op [a, b], b < 0 ↦ action`: a GUARD. Parsed so the rule
            // is diagnosed as unsupported (E3222) instead of derailing the block;
            // the guard becomes a third child, before the action.
            if (p.accept(Tk.TOKEN_COMMA))
            {
                bool sv_g = p.in_fn_sig;
                p.in_fn_sig = true;
                Node* g = p.parse_expr();
                p.in_fn_sig = sv_g;
                if (g != null) { p.add(rule, g); }
            }
        }
        if (p.accept(Tk.TOKEN_MAPSTO) || p.accept(Tk.TOKEN_ARROW)
         || p.accept(Tk.TOKEN_ARROW_ASCII))
        {
            p.add(rule, p.parse_arm_body());
        }
        p.add(n, rule);
        p.skip_layout();
    }
    if (indented) { while (p.accept(Tk.TOKEN_DEDENT)) {} }
    if (braced) { p.expect(Tk.TOKEN_RBRACE, 1262, "expected '}' to close irdl block"); }
    return n;
}

// dialect Name { opcode ... }
// Ordinal of an IRDL member keyword, stored in N_DECL_FIELD.aux so the
// printer can reproduce the word the source used.
fn int ir_kw_index(Tk k)
{
    switch (k)
    {
        case Tk.TOKEN_KW_OPCODE:   return 0;
        case Tk.TOKEN_KW_NODE:     return 1;
        case Tk.TOKEN_KW_EDGE:     return 2;
        case Tk.TOKEN_KW_BLOCK:    return 3;
        case Tk.TOKEN_KW_REGION:   return 4;
        case Tk.TOKEN_KW_HYPEREDGE: return 5;
        case Tk.TOKEN_KW_GRAPH:    return 6;
        default:                   return 0;
    }
}

fn Node* Parser.parse_dialect_decl(Parser* p)
{
    Tok t = p.advance();
    Node* n = p.mk_at(Nk.N_DECL_INTERFACE, t);
    n.flags = n.flags | pfront_core::NF_SYNTHETIC;
    if (pfront_parse::tok_is_member_name(p.ct()))
    {
        Tok nm = p.advance();
        n.name_id = p.interner.intern(nm.start, nm.len);
        n.p.sptr = nm.start;
        n.p.slen = nm.len;
    }
    p.skip_newlines();
    bool braced = p.accept(Tk.TOKEN_LBRACE);
    bool indented = false;
    if (!braced) { indented = p.accept(Tk.TOKEN_INDENT); }
    p.skip_layout();
    while (!p.at_end())
    {
        if (braced && p.check(Tk.TOKEN_RBRACE)) { break; }
        if (indented && p.check(Tk.TOKEN_DEDENT)) { break; }
        if (!braced && !indented) { break; }
        // v.md 19 lists the IRDL vocabulary as
        //   `irdl dialect opcode region block node edge hyperedge graph`
        // but only four of the member forms were accepted here. `region`,
        // `hyperedge` and `graph` fell through to the generic path, where the
        // member NAME was parsed as an expression and reported "unresolved
        // name" -- so a dialect declaring a region could not compile.
        if (p.check(Tk.TOKEN_KW_OPCODE) || p.check(Tk.TOKEN_KW_NODE)
         || p.check(Tk.TOKEN_KW_EDGE) || p.check(Tk.TOKEN_KW_BLOCK)
         || p.check(Tk.TOKEN_KW_REGION) || p.check(Tk.TOKEN_KW_HYPEREDGE)
         || p.check(Tk.TOKEN_KW_GRAPH))
        {
            Tok ok = p.advance();
            Node* op = p.mk_at(Nk.N_DECL_FIELD, ok);
            /*
             Which keyword introduced the member. The seven IRDL member kinds
             are interchangeable to the parser -- `opcode x` and `node x` both
             become an untyped N_DECL_FIELD -- but they are NOT interchangeable
             to a reader, and discarding the keyword meant no printer could put
             the original word back. The formatter in pfront_fmt.c3 works around
             this by always writing "opcode ", which is lossy; a round-trip
             printer cannot work around it, so the keyword is kept here.
            */
            op.member_kw = ir_kw_index(ok.type);
            if (pfront_parse::tok_is_member_name(p.ct()))
            {
                Tok nm2 = p.advance();
                op.name_id = p.interner.intern(nm2.start, nm2.len);
                op.p.sptr = nm2.start;
                op.p.slen = nm2.len;
            }
            if (p.accept(Tk.TOKEN_COLON)) { op.type_ann = p.parse_type(); }
            p.add(n, op);
        }
        else if (p.check(Tk.TOKEN_NEWLINE)) { p.advance(); continue; }
        else { break; }
        p.skip_layout();
    }
    if (indented) { while (p.accept(Tk.TOKEN_DEDENT)) {} }
    if (braced) { p.expect(Tk.TOKEN_RBRACE, 1240, "expected '}' to close dialect"); }
    return n;
}

// ════════════════════════════════════════════════════════════════════════════
// 4. EFFECT INFERENCE
// ════════════════════════════════════════════════════════════════════════════
// The parser seeds leaf effects (a call is EFF_IO, alloc is EFF_ALLOC, ...).
// This pass pushes them up through the tree and, once names are resolved,
// pulls a callee's declared effects into the caller.
struct EffectPass
{
    usz nodes_visited;
    usz fns_analysed;
    usz effectful_fns;
    usz pure_fns;
    int rounds;
    bool changed;
}

fn void EffectPass.init(EffectPass* e)
{
    e.nodes_visited = 0;
    e.fns_analysed = 0;
    e.effectful_fns = 0;
    e.pure_fns = 0;
    e.rounds = 0;
    e.changed = false;
}

fn ulong EffectPass.infer(EffectPass* e, Node* n, int depth)
{
    if (n == null || depth > 200) { return pfront_core::EFF_PURE; }
    e.nodes_visited = e.nodes_visited + 1;
    ulong acc = n.effects;

    for (usz i = 0; i < n.child_count; i++)
    {
        acc = acc | e.infer(n.children[i], depth + 1);
    }

    // A resolved call inherits the callee's inferred effect set.
    if (n.kind == Nk.N_EXPR_CALL && n.child_count > 0)
    {
        Node* callee = n.children[0];
        if (callee != null && callee.resolved != null)
        {
            acc = acc | callee.resolved.effects;
        }
    }
    if (n.kind == Nk.N_EXPR_IDENT && n.resolved != null)
    {
        if (n.resolved.kind == Nk.N_DECL_EFFECT_OP)
        {
            acc = acc | pfront_core::EFF_IO;
        }
    }
    // An explicit effect row on a signature is authoritative: honour it.
    if (n.type_ann != null)
    {
        ulong declared = collect_row_effects(n.type_ann, 0);
        acc = acc | declared;
    }

    if (acc != n.effects) { e.changed = true; }
    n.effects = acc;
    return acc;
}

fn ulong collect_row_effects(Node* t, int depth)
{
    if (t == null || depth > 40) { return pfront_core::EFF_PURE; }
    ulong acc = pfront_core::EFF_PURE;
    if (t.kind == Nk.N_TY_EFFECT_ROW)
    {
        for (usz i = 0; i < t.child_count; i++)
        {
            Node* el = t.children[i];
            if (el == null) { continue; }
            acc = acc | effect_name_bit(el.p.sptr, el.p.slen);
        }
    }
    for (usz i = 0; i < t.child_count; i++)
    {
        acc = acc | collect_row_effects(t.children[i], depth + 1);
    }
    return acc;
}

fn ulong effect_name_bit(char* s, usz len)
{
    if (s == null || len == 0) { return pfront_core::EFF_PURE; }
    if (len == 2 && s[0] == 'I' && s[1] == 'O') { return pfront_core::EFF_IO; }
    if (len == 5 && s[0] == 'A') { return pfront_core::EFF_ALLOC; }
    if (len == 5 && s[0] == 'P') { return pfront_core::EFF_PANIC; }
    if (len == 6 && s[0] == 'U') { return pfront_core::EFF_UNSAFE; }
    if (len == 3 && s[0] == 'D') { return pfront_core::EFF_DIVERGE; }
    return pfront_core::EFF_IO;
}

// Run to a fixpoint so mutual recursion converges.
fn void EffectPass.run(EffectPass* e, Node* root)
{
    for (int i = 0; i < 8; i++)
    {
        e.changed = false;
        e.rounds = i + 1;
        e.infer(root, 0);
        if (!e.changed) { break; }
    }
    e.tally(root, 0);
}

fn void EffectPass.tally(EffectPass* e, Node* n, int depth)
{
    if (n == null || depth > 200) { return; }
    if (n.kind == Nk.N_DECL_FN || n.kind == Nk.N_DECL_EXTERN_FN)
    {
        e.fns_analysed = e.fns_analysed + 1;
        if (n.effects == pfront_core::EFF_PURE) { e.pure_fns = e.pure_fns + 1; }
        else { e.effectful_fns = e.effectful_fns + 1; }
    }
    for (usz i = 0; i < n.child_count; i++) { e.tally(n.children[i], depth + 1); }
}

fn void EffectPass.report(EffectPass* e)
{
    printf("  effect rounds    : %d\n", e.rounds);
    printf("  functions        : %d (pure=%d effectful=%d)\n",
           (int)e.fns_analysed, (int)e.pure_fns, (int)e.effectful_fns);
}

// ════════════════════════════════════════════════════════════════════════════
// 5. LINTS
// ════════════════════════════════════════════════════════════════════════════
struct Linter
{
    pfront_core::DiagBag*  diags;
    pfront_core::Interner* interner;
    char*                  file;
    usz  unused_bindings;
    usz  dead_after_return;
    usz  empty_blocks;
    usz  shadowed;
    usz  self_assigns;
    usz  const_conditions;
    usz  checked;
    // C12 honesty/cost advisories (W4062-W4064).
    usz  no_effect_assume;
    usz  helper_in_loop;
    usz  dup_loads;
    // True while the value of the node being visited is thrown away:
    // non-tail block statements and loop bodies discard, value edges
    // (operands, RHS, arguments, conditions) consume.
    bool discarding;
    // Loop nesting of the node being visited; a lambda body resets it
    // (it runs when called, not per iteration).
    int  loop_depth;
}

fn void Linter.init(Linter* l, pfront_core::DiagBag* d,
                    pfront_core::Interner* it, char* file)
{
    l.diags = d;
    l.interner = it;
    l.file = file;
    l.unused_bindings = 0;
    l.dead_after_return = 0;
    l.empty_blocks = 0;
    l.shadowed = 0;
    l.self_assigns = 0;
    l.const_conditions = 0;
    l.checked = 0;
    l.no_effect_assume = 0;
    l.helper_in_loop = 0;
    l.dup_loads = 0;
    l.discarding = false;
    l.loop_depth = 0;
}

// A binding whose name starts with '_' is intentionally unused.
fn bool name_is_ignored(Node* n)
{
    if (n == null || n.p.sptr == null || n.p.slen == 0) { return false; }
    return n.p.sptr[0] == '_';
}

// ── C12 helpers (W4062-W4064) ───────────────────────────────────────────────

// The load-shaped subtree rooted at `n`, or null: field/index/deref
// reads whose address chain contains no calls. A call could change what
// the address denotes, so `xs[f()] + xs[f()]` is not a duplicate load —
// binding it once would call `f` a different number of times.
fn bool linter_pure_addr(Node* n)
{
    if (n == null) { return true; }
    if (n.kind == Nk.N_EXPR_CALL || n.kind == Nk.N_EXPR_METHOD
        || n.kind == Nk.N_EXPR_LAMBDA) { return false; }
    for (usz i = 0; i < n.child_count; i++)
    {
        if (!linter_pure_addr(n.children[i])) { return false; }
    }
    return true;
}

fn Node* linter_load_root(Node* n)
{
    if (n == null) { return null; }
    if (n.kind != Nk.N_EXPR_DEREF && n.kind != Nk.N_EXPR_INDEX
        && n.kind != Nk.N_EXPR_FIELD) { return null; }
    return linter_pure_addr(n) ? n : null;
}

// Obviously an i1 operand: a bool literal, a comparison, `!`, `&&`, `||`.
// i1 bitwise has closed forms in the kernel (no helper); anything else
// may be i64 and therefore may pull the bit-serial helper.
fn bool linter_maybe_i64(Node* n)
{
    if (n == null) { return false; }
    if (n.kind == Nk.N_EXPR_BOOL) { return false; }
    if (n.kind == Nk.N_EXPR_UNARY && (Tk)n.p.op == Tk.TOKEN_BANG) { return false; }
    if (n.kind == Nk.N_EXPR_BINARY)
    {
        Tk op = (Tk)n.p.op;
        if (op == Tk.TOKEN_EQEQ || op == Tk.TOKEN_NEQ || op == Tk.TOKEN_LT
         || op == Tk.TOKEN_GT || op == Tk.TOKEN_LTEQ || op == Tk.TOKEN_GTEQ
         || op == Tk.TOKEN_AMPAMP || op == Tk.TOKEN_PIPEPIPE) { return false; }
    }
    return true;
}

fn void Linter.walk(Linter* l, Node* n, int depth)
{
    if (n == null || depth > 200) { return; }
    l.checked = l.checked + 1;

    // C12 honesty (W4062): `assume`/`invariant` whose value is thrown
    // away lowers to nothing — the compare is dropped and no analysis
    // consumes the hint, so the promise describes a pipeline that does
    // not exist (HTP exp11: the trap it should discharge survives).
    // `freeze` (aux 1) yields a value in its own right and is exempt.
    if (n.kind == Nk.N_EXPR_ASSUME && n.p.aux != 1 && l.discarding)
    {
        l.no_effect_assume = l.no_effect_assume + 1;
        l.diags.advisory(pfront_core::Phase.PH_RESOLVE, 4062, n.line, n.col,
                         "no-effect assume: the condition is discarded and no analysis consumes the hint",
                         l.file);
    }

    // C12 cost (W4063): bitwise and runtime div/mod lower to software
    // helpers (the bit-serial stack pulls umod/udiv with it); inside a
    // loop that cost repeats every iteration. Literal divisors are
    // exempt — the optimizer strength-reduces them — and i1 operands
    // take the kernel's closed forms instead of a helper.
    if (n.kind == Nk.N_EXPR_BINARY && l.loop_depth > 0 && n.child_count >= 2)
    {
        Tk op = (Tk)n.p.op;
        bool helper = false;
        if (op == Tk.TOKEN_AMP || op == Tk.TOKEN_PIPE || op == Tk.TOKEN_XOR)
        {
            helper = linter_maybe_i64(n.children[0])
                  && linter_maybe_i64(n.children[1]);
        }
        else if (op == Tk.TOKEN_SLASH || op == Tk.TOKEN_PERCENT)
        {
            Node* r = n.children[1];
            helper = r == null || r.kind != Nk.N_EXPR_INT;
        }
        if (helper)
        {
            l.helper_in_loop = l.helper_in_loop + 1;
            l.diags.advisory(pfront_core::Phase.PH_RESOLVE, 4063, n.line, n.col,
                             "operator in a loop lowers to a software helper: its cost repeats every iteration",
                             l.file);
        }
    }

    // C12 cost (W4064): the same address read twice in one expression
    // emits two loads (no load-CSE today, HTP exp03); bind it to a
    // local once. Both operands must be call-free equal addresses.
    if (n.kind == Nk.N_EXPR_BINARY && n.child_count >= 2)
    {
        Node* a = linter_load_root(n.children[0]);
        Node* b = linter_load_root(n.children[1]);
        if (a != null && b != null && pfront_loadstore::ls_same_addr(a, b))
        {
            l.dup_loads = l.dup_loads + 1;
            l.diags.advisory(pfront_core::Phase.PH_RESOLVE, 4064, n.line, n.col,
                             "duplicate load: the same address is read twice here; bind it to a local once",
                             l.file);
        }
    }

    // Unused let-bindings and parameters.
    if (n.kind == Nk.N_PAT_IDENT)
    {
        bool used = (n.flags & pfront_core::NF_USED) != 0;
        if (n.sym != null && n.sym.used) { used = true; }
        /*
         A MODULE-SCOPE `let`/`const` is used by a different function than the one
         that declares it: the read links the IDENT to the binding declaration
         (`ident 'g' -> let 'g'`), and the resolver marks the SYMBOL used, but the
         pattern that owns the name is inspected here and its flag was never
         touched. So every module global -- read-only ones included -- reported
         W4001 "unused binding", which is why 255_mutable_globals saw three
         warnings for three globals that `bump` and `main` both use.
        */
        if (!used && n.parent != null)
        {
            Node* decl = n.parent;
            if (decl.kind == Nk.N_DECL_LET || decl.kind == Nk.N_DECL_CONST
                || decl.kind == Nk.N_DECL_STATIC)
            {
                if ((decl.flags & pfront_core::NF_USED) != 0) { used = true; }
                if (decl.kind == Nk.N_DECL_STATIC && (decl.flags & pfront_core::NF_MUT) == 0) { used = true; }
            }
        }
        /*
         Handler arms name the operation they intercept, not a binding:
         `| Ask.ask() -> …` and `| return(x) -> …` both put a pattern ident where
         the syntax requires one, and neither binds anything the body can read.
         They are not "unused bindings" and cannot be written with a leading '_'
         (the parser needs the keyword / operation name), so they are exempt.
        */
        if (!used && n.parent != null && n.parent.kind == Nk.N_HANDLER_ARM) { used = true; }
        /*
         Shorthand field patterns. `{ B }` inside a pattern means "this field is
         present"; when the field's name is also a binder the parser synthesises
         one at the FIELD's own position. Nobody wrote a binding there, so
         "unused binding (prefix with '_')" is advice that cannot be acted on --
         there is no identifier in the source to prefix. Recognised by position
         coincidence, which is exactly how the synthesised node is built.
        */
        if (!used && n.parent != null && n.parent.kind == Nk.N_PAT_FIELD
            && n.parent.line == n.line && n.parent.col == n.col) { used = true; }
        if (!used && !name_is_ignored(n))
        {
            l.unused_bindings = l.unused_bindings + 1;
            // The advice is mechanical, so carry it mechanically (3a): a
            // machine-applicable edit replacing the binding with its underscored
            // self. The name comes from the node's own source slice -- no
            // interner is needed and a synthesised binder (no slice) gets no fix.
            char[128] fixed;
            usz fp = 0;
            bool have_name = n.p.sptr != null && n.p.slen > 0 && n.p.slen < 96;
            if (have_name)
            {
                fixed[0] = '_';
                for (usz i = 0; i < n.p.slen; i++) { fixed[1 + i] = n.p.sptr[i]; }
                fp = (usz)n.p.slen + 1;
                fixed[fp] = 0;
            }
            int di = l.diags.add_labeled(pfront_core::Severity.SEV_WARNING,
                                         pfront_core::Phase.PH_RESOLVE, 4001, n.line, n.col,
                                         "unused binding (prefix with '_' if intentional)", null, l.file,
                                         null, 0);
            if (have_name && di >= 0)
            {
                l.diags.attach_fixit(di, pfront_core::FIXIT_REPLACE, n.line, n.col,
                                     (uint)n.p.slen, &fixed[0],
                                     "rename the binding to mark it intentionally unused");
            }
        }
    }

    // lint (legacy 7): `y = y` with both sides the SAME binder -- a leftover,
    // or the author meant to read something else. Fires once per site.
    if ((n.kind == Nk.N_STMT_ASSIGN || n.kind == Nk.N_EXPR_ASSIGN) && n.child_count == 2)
    {
        Node* lhs = n.children[0];
        Node* rhs = n.children[1];
        if (lhs != null && rhs != null && lhs.kind == Nk.N_EXPR_IDENT
            && rhs.kind == Nk.N_EXPR_IDENT && lhs.resolved != null
            && lhs.resolved == rhs.resolved)
        {
            l.self_assigns = l.self_assigns + 1;
            l.diags.warn(pfront_core::Phase.PH_RESOLVE, 4060, n.line, n.col,
                         "self-assignment: both sides are the same binding", l.file);
        }
    }

    // lint (legacy 6): a literal `if true` / `if false` makes one arm
    // statically dead. `while true` is a blessed idiom and is NOT linted,
    // and the optimizer's own const-fold note (N4132) stays a note.
    if (n.kind == Nk.N_EXPR_IF && n.child_count > 0)
    {
        Node* c = n.children[0];
        if (c != null && c.kind == Nk.N_EXPR_BOOL)
        {
            l.const_conditions = l.const_conditions + 1;
            l.diags.warn(pfront_core::Phase.PH_RESOLVE, 4061, c.line, c.col,
                         c.p.ival != 0 ? "condition is the literal true: the else arm is dead"
                                       : "condition is the literal false: the then arm is dead",
                         l.file);
        }
    }

    // Statements after a diverging statement are unreachable.
    if (n.kind == Nk.N_BLOCK)
    {
        if (n.child_count == 0) { l.empty_blocks = l.empty_blocks + 1; }
        bool diverged = false;
        for (usz i = 0; i < n.child_count; i++)
        {
            Node* s = n.children[i];
            if (s == null) { continue; }
            if (diverged)
            {
                l.dead_after_return = l.dead_after_return + 1;
                l.diags.warn(pfront_core::Phase.PH_RESOLVE, 4002, s.line, s.col,
                             "unreachable code (a previous statement always diverges)",
                             l.file);
                break;
            }
            if (stmt_diverges(s)) { diverged = true; }
        }
    }

    // Descend with the value-discard and loop context each child runs
    // in. Block statements discard (a non-tail child), a block's tail
    // inherits, a loop's body discards while its condition consumes,
    // and every other parent reads its children as values.
    bool is_block = n.kind == Nk.N_BLOCK;
    bool is_loop = n.kind == Nk.N_EXPR_WHILE || n.kind == Nk.N_EXPR_FOR
                || n.kind == Nk.N_EXPR_LOOP;
    bool outer_discard = l.discarding;
    int  outer_loop = l.loop_depth;
    if (is_loop) { l.loop_depth = outer_loop + 1; }
    if (n.kind == Nk.N_EXPR_LAMBDA) { l.loop_depth = 0; }
    for (usz i = 0; i < n.child_count; i++)
    {
        bool cd;
        if (is_block) { cd = outer_discard || (i + 1 < n.child_count); }
        else if (is_loop) { cd = (i + 1 == n.child_count); }
        else { cd = false; }
        l.discarding = cd;
        l.walk(n.children[i], depth + 1);
    }
    l.discarding = outer_discard;
    l.loop_depth = outer_loop;
}

fn bool stmt_diverges(Node* s)
{
    if (s == null) { return false; }
    switch (s.kind)
    {
        case N_STMT_RETURN:
        case N_STMT_BREAK:
        case N_STMT_CONTINUE:
        case N_EXPR_UNREACHABLE:
        case N_EXPR_TRAP:
            return true;
        case N_BLOCK:
        {
            // A block diverges when one of its statements does (later ones are
            // the dead code this lint reports).
            for (usz i = 0; i < s.child_count; i++)
            {
                if (stmt_diverges(s.children[i])) { return true; }
            }
            return false;
        }
        case N_EXPR_IF:
        {
            // `if` diverges only when BOTH arms do. An else-less `if c then
            // return x` falls through when c is false, so the effect bit that
            // the then-arm sets must not make the whole statement diverge.
            // Mirrors FlowAnalysis.flow_of.
            if (s.child_count < 3) { return false; }
            return stmt_diverges(s.children[1]) && stmt_diverges(s.children[2]);
        }
        default:
        {
            // A call always diverges only when its callee does. The effect bit
            // on a caller is a MAY-diverge union (a function with a conditional
            // exit carries the bit), so it is not used here. Same rule as
            // FlowAnalysis.flow_of.
            if (s.kind == Nk.N_EXPR_CALL && s.child_count > 0)
            {
                Node* callee = s.children[0];
                return callee != null && callee.resolved != null
                    && (callee.resolved.effects & pfront_core::EFF_DIVERGE) != 0;
            }
            return false;
        }
    }
}

fn void Linter.report(Linter* l)
{
    printf("  unused bindings  : %d\n", (int)l.unused_bindings);
    printf("  unreachable stmts: %d\n", (int)l.dead_after_return);
    printf("  empty blocks     : %d\n", (int)l.empty_blocks);
    printf("  lint honesty     : no-effect-assume=%d helper-in-loop=%d dup-load=%d\n",
           (int)l.no_effect_assume, (int)l.helper_in_loop, (int)l.dup_loads);
}

// ════════════════════════════════════════════════════════════════════════════
// 6. EXHAUSTIVENESS
// ════════════════════════════════════════════════════════════════════════════
// For a match on an enum, check every variant is covered (or a wildcard is).
struct ExhaustCheck
{
    pfront_core::DiagBag* diags;
    char* file;
    usz matches_checked;
    usz non_exhaustive;
    usz has_wildcard;
}

fn void ExhaustCheck.init(ExhaustCheck* x, pfront_core::DiagBag* d, char* file)
{
    x.diags = d;
    x.file = file;
    x.matches_checked = 0;
    x.non_exhaustive = 0;
    x.has_wildcard = 0;
}

fn bool pattern_is_irrefutable(Node* p)
{
    if (p == null) { return false; }
    switch (p.kind)
    {
        case N_PAT_WILDCARD:
        case N_PAT_IDENT:
            return true;
        case N_PAT_TUPLE:
        {
            for (usz i = 0; i < p.child_count; i++)
            {
                if (!pattern_is_irrefutable(p.children[i])) { return false; }
            }
            return true;
        }
        default:
            return false;
    }
}

// Find the enum decl a scrutinee resolves to, if any.
fn Node* enum_of_scrutinee(Node* scrut)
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

fn void ExhaustCheck.walk(ExhaustCheck* x, Node* n, int depth)
{
    if (n == null || depth > 200) { return; }
    if (n.kind == Nk.N_EXPR_MATCH && n.child_count >= 2)
    {
        x.matches_checked = x.matches_checked + 1;
        bool wildcard = false;
        for (usz i = 1; i < n.child_count; i++)
        {
            Node* arm = n.children[i];
            if (arm == null) { continue; }
            if (pattern_is_irrefutable(arm.child(0))) { wildcard = true; }
        }
        if (wildcard)
        {
            x.has_wildcard = x.has_wildcard + 1;
        }
        else
        {
            Node* en = enum_of_scrutinee(n.child(0));
            if (en != null)
            {
                usz total = 0;
                usz covered = 0;
                for (usz v = 0; v < en.child_count; v++)
                {
                    Node* variant = en.children[v];
                    if (variant == null || variant.kind != Nk.N_DECL_VARIANT) { continue; }
                    total = total + 1;
                    for (usz i = 1; i < n.child_count; i++)
                    {
                        Node* arm = n.children[i];
                        if (arm == null) { continue; }
                        Node* pt = arm.child(0);
                        if (pt != null && pt.kind == Nk.N_PAT_VARIANT
                            && pt.name_id == variant.name_id)
                        {
                            covered = covered + 1;
                            break;
                        }
                    }
                }
                // Coverage is decided by pfront_exhaust (Maranget). This
                // pass only counts, because a guarded arm is not coverage.
                if (total > 0 && covered < total) { x.non_exhaustive = x.non_exhaustive + 1; }
            }
        }
    }
    for (usz i = 0; i < n.child_count; i++) { x.walk(n.children[i], depth + 1); }
}

fn void ExhaustCheck.report(ExhaustCheck* x)
{
    printf("  matches checked  : %d (wildcard=%d, possibly-partial=%d)\n",
           (int)x.matches_checked, (int)x.has_wildcard, (int)x.non_exhaustive);
}

// ════════════════════════════════════════════════════════════════════════════
// 6b. DID-YOU-MEAN SUGGESTIONS
// ════════════════════════════════════════════════════════════════════════════
// Bounded Levenshtein distance over interned names. Used to turn a bare
// "unresolved name" into "unresolved name; did you mean `foo`?", which is the
// difference between a usable and an infuriating error message.
const usz EDIT_MAX_LEN = 64;

fn usz edit_distance(char* a, usz alen, char* b, usz blen, usz cutoff)
{
    if (alen > EDIT_MAX_LEN || blen > EDIT_MAX_LEN) { return cutoff + 1; }
    // Quick reject on length difference alone.
    usz diff = alen > blen ? alen - blen : blen - alen;
    if (diff > cutoff) { return cutoff + 1; }

    usz[EDIT_MAX_LEN + 1] prev;
    usz[EDIT_MAX_LEN + 1] cur;
    for (usz j = 0; j <= blen; j++) { prev[j] = j; }

    for (usz i = 1; i <= alen; i++)
    {
        cur[0] = i;
        usz row_best = cur[0];
        for (usz j = 1; j <= blen; j++)
        {
            usz cost = lower_eq(a[i - 1], b[j - 1]) ? 0 : 1;
            usz del = prev[j] + 1;
            usz ins = cur[j - 1] + 1;
            usz sub = prev[j - 1] + cost;
            usz best = del;
            if (ins < best) { best = ins; }
            if (sub < best) { best = sub; }
            cur[j] = best;
            if (best < row_best) { row_best = best; }
        }
        // Whole row already exceeds the cutoff: no path can recover.
        if (row_best > cutoff) { return cutoff + 1; }
        for (usz j = 0; j <= blen; j++) { prev[j] = cur[j]; }
    }
    return prev[blen];
}

fn bool lower_eq(char x, char y)
{
    char lx = x;
    char ly = y;
    if (lx >= 'A' && lx <= 'Z') { lx = (char)(lx + 32); }
    if (ly >= 'A' && ly <= 'Z') { ly = (char)(ly + 32); }
    return lx == ly;
}

// Scan every interned name for the closest match to `name`.
struct Suggester
{
    pfront_core::Interner* interner;
    usz  queries;
    usz  hits;
}

fn void Suggester.init(Suggester* s, pfront_core::Interner* it)
{
    s.interner = it;
    s.queries = 0;
    s.hits = 0;
}

fn uint Suggester.best_match(Suggester* s, uint name_id, uint* candidates, usz cand_count)
{
    s.queries = s.queries + 1;
    char* target = s.interner.text(name_id);
    usz tlen = s.interner.text_len(name_id);
    if (target == null || tlen == 0) { return 0; }

    // Allow roughly one edit per three characters, capped at 3.
    usz cutoff = tlen / 3;
    if (cutoff < 1) { cutoff = 1; }
    if (cutoff > 3) { cutoff = 3; }

    uint best_id = 0;
    usz  best_d = cutoff + 1;
    for (usz i = 0; i < cand_count; i++)
    {
        uint cid = candidates[i];
        if (cid == 0 || cid == name_id) { continue; }
        char* c = s.interner.text(cid);
        usz clen = s.interner.text_len(cid);
        if (c == null || clen == 0) { continue; }
        usz d = edit_distance(target, tlen, c, clen, cutoff);
        if (d < best_d) { best_d = d; best_id = cid; }
    }
    if (best_id != 0) { s.hits = s.hits + 1; }
    return best_id;
}

fn void Suggester.report(Suggester* s)
{
    printf("  suggestions      : %d hits / %d queries\n", (int)s.hits, (int)s.queries);
}

// ════════════════════════════════════════════════════════════════════════════
// 7. AST STATISTICS
// ════════════════════════════════════════════════════════════════════════════
struct Stats
{
    usz[pfront_core::NodeKind.N_KIND_COUNT.ordinal] by_kind;
    usz total;
    usz decls;
    usz exprs;
    usz patterns;
    usz types;
    usz resolved;
    usz unresolved;
    int max_depth;
    usz max_children;
}

fn void Stats.init(Stats* s)
{
    for (usz i = 0; i < pfront_core::NodeKind.N_KIND_COUNT.ordinal; i++) { s.by_kind[i] = 0; }
    s.total = 0;
    s.decls = 0;
    s.exprs = 0;
    s.patterns = 0;
    s.types = 0;
    s.resolved = 0;
    s.unresolved = 0;
    s.max_depth = 0;
    s.max_children = 0;
}

fn void Stats.walk(Stats* s, Node* n, int depth)
{
    if (n == null || depth > 300) { return; }
    s.total = s.total + 1;
    int k = (int)n.kind;
    if (k >= 0 && k < (int)pfront_core::NodeKind.N_KIND_COUNT.ordinal)
    {
        s.by_kind[k] = s.by_kind[k] + 1;
    }
    if (pfront_core::is_decl(n.kind)) { s.decls = s.decls + 1; }
    if (pfront_core::is_expr(n.kind)) { s.exprs = s.exprs + 1; }
    if (pfront_core::is_pattern(n.kind)) { s.patterns = s.patterns + 1; }
    if (pfront_core::is_type(n.kind)) { s.types = s.types + 1; }
    if (n.resolved != null) { s.resolved = s.resolved + 1; }
    if (depth > s.max_depth) { s.max_depth = depth; }
    if (n.child_count > s.max_children) { s.max_children = n.child_count; }
    for (usz i = 0; i < n.child_count; i++) { s.walk(n.children[i], depth + 1); }
    if (n.type_ann != null) { s.walk(n.type_ann, depth + 1); }
}

fn void Stats.report(Stats* s, pfront_core::Interner* it)
{
    printf("  total nodes      : %d\n", (int)s.total);
    printf("    declarations   : %d\n", (int)s.decls);
    printf("    expressions    : %d\n", (int)s.exprs);
    printf("    patterns       : %d\n", (int)s.patterns);
    printf("    types          : %d\n", (int)s.types);
    printf("  resolved refs    : %d\n", (int)s.resolved);
    printf("  max depth        : %d\n", s.max_depth);
    printf("  widest node      : %d children\n", (int)s.max_children);
}

// Print the most common node kinds — useful when tuning the parser.
fn void Stats.report_histogram(Stats* s, int top_n)
{
    printf("  --- node kind histogram (top %d) ---\n", top_n);
    for (int rank = 0; rank < top_n; rank++)
    {
        usz best = 0;
        int best_k = -1;
        for (int k = 0; k < (int)pfront_core::NodeKind.N_KIND_COUNT.ordinal; k++)
        {
            if (s.by_kind[k] > best)
            {
                bool already = false;
                best = s.by_kind[k];
                best_k = k;
            }
        }
        if (best_k < 0 || best == 0) { break; }
        printf("    %-18s %d\n",
               pfront_core::kind_name((pfront_core::NodeKind)best_k), (int)best);
        s.by_kind[best_k] = 0;
    }
}
