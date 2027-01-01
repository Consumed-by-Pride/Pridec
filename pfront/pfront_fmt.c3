// ============================================================================
// pfront_fmt.c3 — canonical source formatter (part 12)
// ----------------------------------------------------------------------------
// `--fmt` prints the canonical spelling of a parsed module. The formatter is
// a PRINTER, not a rewriter: it walks the entry module's AST (pre-resolution,
// so source sugar like `f<T>(x)` and pgen rules survives intact) and emits
// the canonical layout — 2-space indent, one statement per line.
//
// Contract (tests/fmt/run.sh):
//   1. re-parse:   formatted output must parse with ZERO errors;
//   2. idempotence: fmt(fmt(x)) == fmt(x).
//
// Correctness posture: every node kind the parser can produce for corpus
// programs is handled explicitly; anything else prints as a loud
// `-- fmt: unhandled <kind>` marker line rather than being silently
// dropped (the re-parse gate then fails the file, which is how gaps get
// found and closed).
//
// Known v1 limitation: `--` (non-doc) comments are dropped — they are
// lexer trivia, absent from the AST. Doc comments (`---`) are AST nodes
// and survive.
// ============================================================================

module pfront_fmt;

import pfront_core;
import pfront_lex;

alias Nk = pfront_core::NodeKind;
alias Tk = pfront_lex::TokenType;

extern fn void* malloc(usz size);
extern fn void* realloc(void* ptr, usz size);
extern fn void  free(void* ptr);
extern fn int   snprintf(char* buf, usz n, char* fmt, ...);
extern fn usz  strlen(char* s);

// ── Output buffer ───────────────────────────────────────────────────────────

struct Fmt
{
    char* out;
    usz   len;
    usz   cap;
    pfront_core::Interner* it;
    int   ind;      // indent level; rendered as ind*2 spaces
    bool  bol;      // at beginning of line -> next find() emits indentation
    bool  braced;   // braced mode: control flow prints `if c { a; }` inline
    int   unhandled;
}

fn void fgrow(Fmt* f, usz need)
{
    if (f.len + need <= f.cap) { return; }
    usz nc = f.cap == 0 ? 65536 : f.cap * 2;
    while (nc < f.len + need) { nc = nc * 2; }
    char* p = (char*)realloc(f.out, nc);
    if (p != null) { f.out = p; f.cap = nc; }
}

fn void fcopy(Fmt* f, char* s, usz n)
{
    for (usz i = 0; i < n; i++) { f.out[f.len + i] = s[i]; }
    f.len = f.len + n;
    f.out[f.len] = '\0';
}

fn void fch(Fmt* f, char c)
{
    fgrow(f, 2);
    f.out[f.len] = c;
    f.len = f.len + 1;
    f.out[f.len] = '\0';
}

fn void fstr(Fmt* f, char* s)
{
    if (s == null) { return; }
    usz n = strlen(s);
    fgrow(f, n + 1);
    fcopy(f, s, n);
}

fn void fstrn(Fmt* f, char* s, usz n)
{
    if (s == null || n == 0) { return; }
    fgrow(f, n + 1);
    fcopy(f, s, n);
}

// Indentation at the start of a line.
fn void find(Fmt* f)
{
    if (!f.bol) { return; }
    for (int i = 0; i < f.ind; i++) { fstr(f, "  "); }
    f.bol = false;
}

fn void fnl(Fmt* f)
{
    fch(f, '\n');
    f.bol = true;
}

fn void fsp(Fmt* f)
{
    fch(f, ' ');
}

fn void Fmt.init(Fmt* f, pfront_core::Interner* it)
{
    f.out = null;
    f.len = 0;
    f.cap = 0;
    f.it = it;
    f.ind = 0;
    f.bol = true;
    f.braced = false;
    f.unhandled = 0;
    fgrow(f, 1);
    f.out[0] = '\0';
}

fn void Fmt.deinit(Fmt* f)
{
    free(f.out);
    f.out = null;
    f.len = 0;
    f.cap = 0;
}

// ── Name / literal text ─────────────────────────────────────────────────────

// Prefer the token spelling captured at parse time (it preserves unicode
// operator spellings and exact literal text); fall back to the interned name.
fn void fname(Fmt* f, pfront_core::PNode* n)
{
    if (n.p.sptr != null && n.p.slen > 0) { fstrn(f, n.p.sptr, n.p.slen); return; }
    if (n.name_id != 0 && f.it != null)
    {
        char* t = f.it.text(n.name_id);
        if (t != null) { fstr(f, t); return; }
    }
    fstr(f, "?");
}

fn void ftext(Fmt* f, uint id)
{
    if (id != 0 && f.it != null)
    {
        char* t = f.it.text(id);
        if (t != null) { fstr(f, t); return; }
    }
    fstr(f, "?");
}

// ── Operator spellings ──────────────────────────────────────────────────────

fn char* op_str(Tk t)
{
    switch (t)
    {
        case Tk.TOKEN_PLUSPLUS:       return "++";
        case Tk.TOKEN_PIPELINE:       return "|>";
        case Tk.TOKEN_KW_OR:          return "or";
        case Tk.TOKEN_PIPEPIPE:       return "||";
        case Tk.TOKEN_KW_AND:         return "and";
        case Tk.TOKEN_AMPAMP:         return "&&";
        case Tk.TOKEN_EQEQ:           return "==";
        case Tk.TOKEN_NEQ:            return "!=";
        case Tk.TOKEN_NEQ_UNI:        return "!=";
        case Tk.TOKEN_LT:             return "<";
        case Tk.TOKEN_LTEQ:           return "<=";
        case Tk.TOKEN_GT:             return ">";
        case Tk.TOKEN_GTEQ:           return ">=";
        case Tk.TOKEN_GEQ_UNI:        return ">=";
        case Tk.TOKEN_LEQ_UNI:        return "<=";
        case Tk.TOKEN_ELEMENT:        return "∈";
        case Tk.TOKEN_PIPE:           return "|";
        case Tk.TOKEN_XOR:            return "^";
        case Tk.TOKEN_AMP:            return "&";
        case Tk.TOKEN_LSHIFT:         return "<<";
        case Tk.TOKEN_RSHIFT:         return ">>";
        case Tk.TOKEN_DOTDOT:         return "..";
        case Tk.TOKEN_DOTDOTEQ:       return "..=";
        case Tk.TOKEN_PLUS:           return "+";
        case Tk.TOKEN_MINUS:          return "-";
        case Tk.TOKEN_PLUS_QUESTION:  return "+?";
        case Tk.TOKEN_MINUS_QUESTION: return "-?";
        case Tk.TOKEN_PLUS_PERCENT:   return "+%";
        case Tk.TOKEN_MINUS_PERCENT:  return "-%";
        case Tk.TOKEN_PLUS_PIPE:      return "+|";
        case Tk.TOKEN_MINUS_PIPE:     return "-|";
        case Tk.TOKEN_STAR:           return "*";
        case Tk.TOKEN_SLASH:          return "/";
        case Tk.TOKEN_PERCENT:        return "%";
        case Tk.TOKEN_STAR_QUESTION:  return "*?";
        case Tk.TOKEN_STAR_PERCENT:   return "*%";
        case Tk.TOKEN_STAR_PIPE:      return "*|";
        case Tk.TOKEN_AT:             return "@";
        case Tk.TOKEN_KW_AS:          return "as";
        case Tk.TOKEN_PLUSEQ:         return "+=";
        case Tk.TOKEN_MINUSEQ:        return "-=";
        case Tk.TOKEN_STAREQ:         return "*=";
        case Tk.TOKEN_SLASHEQ:        return "/=";
        case Tk.TOKEN_PERCENTEQ:      return "%=";
        case Tk.TOKEN_AMPEQ:          return "&=";
        case Tk.TOKEN_PIPEEQ:         return "|=";
        case Tk.TOKEN_XOREQ:          return "^=";
        case Tk.TOKEN_LSHIFTEQ:       return "<<=";
        case Tk.TOKEN_RSHIFTEQ:       return ">>=";
        case Tk.TOKEN_BANG:           return "!";
        case Tk.TOKEN_TILDE:          return "~";
        case Tk.TOKEN_NEGATION:       return "¬";
        default:                      return "?";
    }
}

// Mirrors the parser's infix_prec (higher binds tighter).
fn int prec_by_op(Tk t)
{
    switch (t)
    {
        case Tk.TOKEN_PLUSPLUS:       return 1;
        case Tk.TOKEN_PIPELINE:       return 2;
        case Tk.TOKEN_KW_OR:
        case Tk.TOKEN_PIPEPIPE:       return 3;
        case Tk.TOKEN_KW_AND:
        case Tk.TOKEN_AMPAMP:         return 4;
        case Tk.TOKEN_EQEQ:
        case Tk.TOKEN_NEQ:
        case Tk.TOKEN_NEQ_UNI:        return 5;
        case Tk.TOKEN_LT:
        case Tk.TOKEN_LTEQ:
        case Tk.TOKEN_GT:
        case Tk.TOKEN_GTEQ:
        case Tk.TOKEN_GEQ_UNI:
        case Tk.TOKEN_LEQ_UNI:
        case Tk.TOKEN_ELEMENT:        return 6;
        case Tk.TOKEN_PIPE:           return 7;
        case Tk.TOKEN_XOR:            return 8;
        case Tk.TOKEN_AMP:            return 9;
        case Tk.TOKEN_LSHIFT:
        case Tk.TOKEN_RSHIFT:         return 10;
        case Tk.TOKEN_DOTDOT:
        case Tk.TOKEN_DOTDOTEQ:       return 11;
        case Tk.TOKEN_PLUS:
        case Tk.TOKEN_MINUS:
        case Tk.TOKEN_PLUS_QUESTION:
        case Tk.TOKEN_MINUS_QUESTION:
        case Tk.TOKEN_PLUS_PERCENT:
        case Tk.TOKEN_MINUS_PERCENT:
        case Tk.TOKEN_PLUS_PIPE:
        case Tk.TOKEN_MINUS_PIPE:     return 12;
        case Tk.TOKEN_STAR:
        case Tk.TOKEN_SLASH:
        case Tk.TOKEN_PERCENT:
        case Tk.TOKEN_STAR_QUESTION:
        case Tk.TOKEN_STAR_PERCENT:
        case Tk.TOKEN_STAR_PIPE:
        case Tk.TOKEN_AT:             return 13;
        case Tk.TOKEN_KW_AS:          return 14;
        default:                      return 0;
    }
}

// Precedence of a node AS AN OPERAND: postfix/atoms bind tightest.
fn int prec_of(pfront_core::PNode* n)
{
    switch (n.kind)
    {
        case Nk.N_EXPR_BINARY:       return prec_by_op((Tk)n.p.op);
        case Nk.N_EXPR_CAST:         return 14;
        case Nk.N_EXPR_UNARY:
        case Nk.N_EXPR_DEREF:
        case Nk.N_EXPR_REF:          return 15;
        case Nk.N_EXPR_CALL:
        case Nk.N_EXPR_METHOD:
        case Nk.N_EXPR_FIELD:
        case Nk.N_EXPR_INDEX:
        case Nk.N_EXPR_SLICE:
        case Nk.N_EXPR_STRUCT_LIT:
        case Nk.N_EXPR_TRY:
        case Nk.N_EXPR_ALLOC:
        case Nk.N_EXPR_FREE:
        case Nk.N_EXPR_SIZEOF:
        case Nk.N_EXPR_ALIGNOF:
        case Nk.N_EXPR_OFFSETOF:
        case Nk.N_EXPR_TRANSMUTE:
        case Nk.N_EXPR_SYSCALL:
        case Nk.N_EXPR_FENCE:
        case Nk.N_EXPR_ATOMIC:       return 16;
        default:                     return 20;
    }
}

// spelling of an AIR atomic-op number (mirrors air_text::atomic_op_name, kept
// local because pfront_fmt is the front end and may not import the AIR layer)
fn char* atomic_op_spelling(int o)
{
    switch (o)
    {
        case 0: return (char*)"load";
        case 1: return (char*)"store";
        case 2: return (char*)"xchg";
        case 3: return (char*)"add";
        case 4: return (char*)"sub";
        case 5: return (char*)"and";
        case 6: return (char*)"or";
        case 7: return (char*)"xor";
        case 8: return (char*)"nand";
        case 9: return (char*)"max";
        case 10: return (char*)"min";
        case 11: return (char*)"umax";
        case 12: return (char*)"umin";
        case 13: return (char*)"cmpxchg";
        default: return (char*)"add";
    }
}

// spelling of a memory order (the parser's take_order table index)
fn char* mem_order_name(int o)
{
    switch (o)
    {
        case 0: return (char*)"relaxed";
        case 1: return (char*)"acquire";
        case 2: return (char*)"release";
        case 3: return (char*)"acq_rel";
        case 4: return (char*)"seq_cst";
        default: return (char*)"seq_cst";
    }
}

fn bool is_ty_kind(pfront_core::NodeKind k)
{
    switch (k)
    {
        case Nk.N_TY_NAME: case Nk.N_TY_PATH: case Nk.N_TY_PTR: case Nk.N_TY_REF:
        case Nk.N_TY_ARRAY: case Nk.N_TY_SLICE: case Nk.N_TY_TUPLE: case Nk.N_TY_FN:
        case Nk.N_TY_GENERIC: case Nk.N_TY_UNION: case Nk.N_TY_INTERSECT:
        case Nk.N_TY_NEGATION: case Nk.N_TY_BOTTOM: case Nk.N_TY_UNIT:
        case Nk.N_TY_SELF: case Nk.N_TY_INFER: case Nk.N_TY_EFFECT_ROW:
        case Nk.N_TY_EFFECT_ELEM: case Nk.N_TY_WHERE: case Nk.N_TY_CONSTRAINT:
        case Nk.N_TY_FORALL: case Nk.N_TY_EXISTS: case Nk.N_TY_TYPEOF:
        case Nk.N_TY_REFINE: case Nk.N_TY_STRUCT: case Nk.N_TY_ANYTYPE:
        case Nk.N_TY_CODE:
            return true;
        default:
            return false;
    }
}

// (w / wt / wp / stmt are mutually recursive; C3 module functions are
// order-independent, so no forward declarations are needed.)

// ── Type printer ────────────────────────────────────────────────────────────

fn void wt(pfront_fmt::Fmt* f, pfront_core::PNode* n)
{
    if (n == null) { fstr(f, "_"); return; }
    switch (n.kind)
    {
        case Nk.N_TY_NAME:
        case Nk.N_TY_EFFECT_ELEM:
        {
            if (n.p.aux == 1) { fstr(f, ".."); }   // row tail variable
            fname(f, n);
        }
        case Nk.N_TY_PATH:
        {
            // Children are path segs, but a qualified type nests a whole
            // ty-path as one child — recurse into anything that is not a
            // bare seg/name.
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { fch(f, '.'); }
                pfront_core::PNode* c = n.children[i];
                if (c.kind == Nk.N_PATH_SEG || c.kind == Nk.N_TY_NAME) { fname(f, c); }
                else { wt(f, c); }
            }
        }
        case Nk.N_TY_PTR:
        {
            fch(f, '*');
            wt(f, n.children[0]);
        }
        case Nk.N_TY_REF:
        {
            fch(f, '&');
            wt(f, n.children[0]);
        }
        case Nk.N_TY_ARRAY:
        {
            fch(f, '[');
            wt(f, n.children[0]);
            fstr(f, "; ");
            if (n.child_count > 1) { w(f, n.children[1]); }
            fch(f, ']');
        }
        case Nk.N_TY_SLICE:
        {
            fch(f, '[');
            wt(f, n.children[0]);
            fch(f, ']');
        }
        case Nk.N_TY_TUPLE:
        {
            fch(f, '(');
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { fstr(f, ", "); }
                wt_tup(f, n.children[i]);
            }
            fch(f, ')');
        }
        case Nk.N_TY_GENERIC:
        {
            // children[0] is the HEAD (Name), children[1..] the arguments.
            if (n.child_count > 0) { wt(f, n.children[0]); }
            else { fname(f, n); }
            fch(f, '<');
            for (usz i = 1; i < n.child_count; i++)
            {
                if (i > 1) { fstr(f, ", "); }
                wt(f, n.children[i]);
            }
            fch(f, '>');
        }
        case Nk.N_TY_UNION:
        {
            wt(f, n.children[0]);
            fstr(f, " ∪ ");
            wt(f, n.children[1]);
        }
        case Nk.N_TY_INTERSECT:
        {
            wt(f, n.children[0]);
            fstr(f, " ∩ ");
            wt(f, n.children[1]);
        }
        case Nk.N_TY_NEGATION:
        {
            fstr(f, "\xc2\xac");   // negation sign (fch is single-byte)
            wt(f, n.children[0]);
        }
        case Nk.N_TY_BOTTOM:    { fstr(f, "⊥"); }
        case Nk.N_TY_UNIT:      { fstr(f, "()"); }
        case Nk.N_TY_INFER:     { fch(f, '_'); }
        case Nk.N_TY_SELF:      { fstr(f, "Self"); }
        case Nk.N_TY_ANYTYPE:   { fstr(f, "anytype"); }
        case Nk.N_TY_CODE:
        {
            fstr(f, "□");
            if (n.child_count > 0) { wt(f, n.children[0]); }
        }
        case Nk.N_TY_TYPEOF:
        {
            fstr(f, "typeof(");
            w(f, n.children[0]);
            fch(f, ')');
        }
        case Nk.N_TY_FORALL:
        case Nk.N_TY_EXISTS:
        {
            fstr(f, n.kind == Nk.N_TY_FORALL ? "∀ " : "∃ ");
            fname(f, n.children[0]);
            fstr(f, " . ");
            wt(f, n.children[1]);
        }
        case Nk.N_TY_REFINE:
        {
            fch(f, '(');
            fstr(f, op_str((Tk)n.p.op));
            fsp(f);
            w(f, n.children[0]);
            fch(f, ')');
        }
        case Nk.N_TY_CONSTRAINT:
        {
            // A wrapper (bound-carrying); print the underlying type.
            if (n.child_count > 0) { wt(f, n.children[0]); }
            else { fname(f, n); }
        }
        case Nk.N_TY_EFFECT_ROW:
        {
            fch(f, '[');
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { fstr(f, ", "); }
                wt(f, n.children[i]);
            }
            fch(f, ']');
        }
        case Nk.N_TY_STRUCT:
        {
            // Structural parameter sugar `{ x : i64, y : i64 }`.
            fch(f, '{');
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { fstr(f, ", "); }
                pfront_core::PNode* fld = n.children[i];
                fname(f, fld);
                fstr(f, ": ");
                wt(f, fld.type_ann);
            }
            fch(f, '}');
        }
        case Nk.N_TY_FN:
        {
            // Nested fn type: `fn(params) -> ret ! [row]`.
            usz p_lo, p_hi, ret_i;
            bool unwrap, have_row;
            if (!tyfn_resolve(n, &p_lo, &p_hi, &unwrap, &ret_i, &have_row)) { fstr(f, "fn() -> ()"); break; }
            fstr(f, "fn(");
            for (usz i = p_lo; i < p_hi; i++)
            {
                if (i > p_lo) { fstr(f, ", "); }
                wt_param(f, n.children[i]);
            }
            fstr(f, ") -> ");
            if (ret_i > p_lo || n.child_count > 0) { wt(f, n.children[ret_i]); }
            else { fstr(f, "()"); }
            if (have_row)
            {
                fstr(f, " ! ");
                wt(f, n.children[n.child_count - 1]);
            }
        }
        default:
        {
            if (is_ty_kind(n.kind))
            {
                fstr(f, "?ty(");
                fstr(f, pfront_core::kind_name(n.kind));
                fch(f, ')');
                f.unhandled = f.unhandled + 1;
            }
            else
            {
                // Type position holding an expression (refinements, sizes).
                w(f, n);
            }
        }
    }
}

// Does this statement print INLINE (never opens a line)? Control flow and
// blocks open their own lines and cannot be joined with `; `.
fn bool stmt_is_inline(pfront_core::PNode* n)
{
    if (n == null) { return false; }
    switch (n.kind)
    {
        case Nk.N_STMT_EXPR:
        {
            pfront_core::PNode* e = n.child_count > 0 ? n.children[0] : null;
            if (e == null) { return true; }
            switch (e.kind)
            {
                case Nk.N_EXPR_IF: case Nk.N_EXPR_WHILE: case Nk.N_EXPR_FOR:
                case Nk.N_EXPR_MATCH: case Nk.N_EXPR_HANDLE: case Nk.N_EXPR_UNSAFE:
                case Nk.N_EXPR_UNCHECKED: case Nk.N_BLOCK: case Nk.N_DECL_FN:
                    return false;
                default:
                    return true;
            }
        }
        case Nk.N_STMT_ASSIGN: case Nk.N_STMT_COMPOUND_ASSIGN:
        case Nk.N_STMT_RETURN: case Nk.N_STMT_BREAK: case Nk.N_STMT_CONTINUE:
        case Nk.N_STMT_DEFER: case Nk.N_DECL_LET:
            return true;
        default:
            return false;
    }
}

// ty-fn children come in TWO parser shapes:
//   sig-position:  [tuple(params), ret, row?]        -- from parse_fn_decl
//   type-position: [param..., ret, row?]             -- from parse_type
// Resolution: a trailing effect row is the row; the ret is the last child
// before it; params are everything before the ret. A SINGLE tuple child as
// the only pre-ret element is the sig wrapper (unwrap it); a single tuple
// in a multi-param flat list is a genuine tuple-typed parameter.
// A parameter inside a `fn(...)` list: a nested fn type needs WRAPPING
// parens there (`fn((A -> B) -> A -> B)` — a bare `A -> B` inside fn( is a
// parse error); ordinary types print as-is.
fn void wt_param(pfront_fmt::Fmt* f, pfront_core::PNode* n)
{
    if (n != null && n.kind == Nk.N_TY_FN)
    {
        fch(f, '(');
        wt_tup(f, n);
        fch(f, ')');
        return;
    }
    wt_tup(f, n);
}

fn bool tyfn_resolve(pfront_core::PNode* n, usz* p_lo, usz* p_hi, bool* unwrap, usz* ret_i, bool* have_row)
{
    if (n == null || n.kind != Nk.N_TY_FN || n.child_count == 0) { return false; }
    usz last = n.child_count;
    *have_row = n.children[last - 1].kind == Nk.N_TY_EFFECT_ROW;
    if (*have_row) { last = last - 1; }
    *ret_i = last - 1;
    *p_lo = 0;
    *p_hi = *ret_i;
    *unwrap = (*p_hi == 1 && n.children[0].kind == Nk.N_TY_TUPLE);
    return true;
}

// Tuple-element position: a nested fn type prints the BARE arrow form
// (`A -> B ! [..r]`), which the surrounding tuple parens group -- the same
// spelling the corpus writes in parameter lists.
fn void wt_tup(pfront_fmt::Fmt* f, pfront_core::PNode* n)
{
    if (n != null && n.kind == Nk.N_TY_FN)
    {
        // Resolve the shape: the parser may park a TY_CONSTRAINT after the
        // ret even for a row-less fn (`fn(i64,i64)->i64` reads as [param,
        // ret, constraint] -- a constraint-wrapped ret, NOT a row). The
        // naive children[0]/[1]/[2] read printed that constraint as a bare
        // `! i64` row, which REPARSES INTO A REAL ROW -- the AST changed
        // after one round. tyfn_resolve keeps the constraint as the ret.
        usz p_lo, p_hi, ret_i;
        bool unwrap, have_row;
        if (!tyfn_resolve(n, &p_lo, &p_hi, &unwrap, &ret_i, &have_row))
        {
            fstr(f, "() -> ()");
            return;
        }
        if (unwrap)
        {
            pfront_core::PNode* ps = n.children[0];
            if (ps.child_count == 1) { wt_tup(f, ps.children[0]); }
            else
            {
                fch(f, '(');
                for (usz i = 0; i < ps.child_count; i++)
                {
                    if (i > 0) { fstr(f, ", "); }
                    wt_param(f, ps.children[i]);
                }
                fch(f, ')');
            }
        }
        else if (p_hi == p_lo + 1 && n.children[p_lo].kind == Nk.N_TY_FN)
        {
            fch(f, '(');
            wt_tup(f, n.children[p_lo]);
            fch(f, ')');
        }
        else if (p_hi == p_lo + 1)
        {
            wt_tup(f, n.children[p_lo]);
        }
        else
        {
            fch(f, '(');
            for (usz i = p_lo; i < p_hi; i++)
            {
                if (i > p_lo) { fstr(f, ", "); }
                wt_param(f, n.children[i]);
            }
            fch(f, ')');
        }
        fstr(f, " -> ");
        wt(f, n.children[ret_i]);
        if (have_row)
        {
            fstr(f, " ! ");
            wt(f, n.children[n.child_count - 1]);
        }
        return;
    }
    wt(f, n);
}

// Alias/value type position: the BARE arrow spelling (`i64 -> i64 ! [row]`,
// the form the corpus writes in type aliases). Params parenthesize only when
// there are several; a single param prints bare.
fn void wt_bare(pfront_fmt::Fmt* f, pfront_core::PNode* n)
{
    if (n == null || n.kind != Nk.N_TY_FN) { wt(f, n); return; }
    usz p_lo, p_hi, ret_i;
    bool unwrap, have_row;
    if (!tyfn_resolve(n, &p_lo, &p_hi, &unwrap, &ret_i, &have_row)) { fstr(f, "() -> ()"); return; }
    if (unwrap)
    {
        pfront_core::PNode* ps = n.children[0];
        if (ps.child_count == 1) { wt_tup(f, ps.children[0]); }
        else
        {
            fch(f, '(');
            for (usz i = 0; i < ps.child_count; i++)
            {
                if (i > 0) { fstr(f, ", "); }
                wt_tup(f, ps.children[i]);
            }
            fch(f, ')');
        }
    }
    else if (p_hi == p_lo + 1)
    {
        wt_tup(f, n.children[p_lo]);
    }
    else
    {
        fch(f, '(');
        for (usz i = p_lo; i < p_hi; i++)
        {
            if (i > p_lo) { fstr(f, ", "); }
            wt_tup(f, n.children[i]);
        }
        fch(f, ')');
    }
    fstr(f, " -> ");
    wt(f, n.children[ret_i]);
    if (have_row)
    {
        fstr(f, " ! ");
        wt(f, n.children[n.child_count - 1]);
    }
}

// Signature position: the fn type prints WITHOUT the wrapping parens and
// a unit parameter list prints as `()` not `(())`.
fn void wt_sig(pfront_fmt::Fmt* f, pfront_core::PNode* n)
{
    if (n == null || n.kind != Nk.N_TY_FN) { wt(f, n); return; }
    usz p_lo, p_hi, ret_i;
    bool unwrap, have_row;
    if (!tyfn_resolve(n, &p_lo, &p_hi, &unwrap, &ret_i, &have_row)) { fstr(f, "() -> ()"); return; }
    if (unwrap)
    {
        // sig-position wrapper: the tuple IS the param list. A single UNIT
        // element is the `()` param list written in the corpus.
        pfront_core::PNode* ps = n.children[0];
        if (ps.child_count == 1 && ps.children[0].kind == Nk.N_TY_UNIT)
        {
            fstr(f, "()");
        }
        else
        {
            fch(f, '(');
            for (usz i = 0; i < ps.child_count; i++)
            {
                if (i > 0) { fstr(f, ", "); }
                wt_param(f, ps.children[i]);
            }
            fch(f, ')');
        }
    }
    else if (p_hi == p_lo)
    {
        fstr(f, "()");
    }
    else if (p_hi == p_lo + 1 && n.children[p_lo].kind == Nk.N_TY_UNIT)
    {
        fstr(f, "()");   // a lone unit param is the corpus `()`
    }
    else if (p_hi == p_lo + 1 && n.children[p_lo].kind == Nk.N_TY_FN)
    {
        // A fn-typed param in a bare sig needs its own parens.
        fch(f, '(');
        wt_tup(f, n.children[p_lo]);
        fch(f, ')');
    }
    else
    {
        fch(f, '(');
        for (usz i = p_lo; i < p_hi; i++)
        {
            if (i > p_lo) { fstr(f, ", "); }
            wt_param(f, n.children[i]);
        }
        fch(f, ')');
    }
    fstr(f, " -> ");
    wt(f, n.children[ret_i]);
    if (have_row)
    {
        fstr(f, " ! ");
        wt(f, n.children[n.child_count - 1]);
    }
}

// ── Pattern printer ─────────────────────────────────────────────────────────

fn void wp(pfront_fmt::Fmt* f, pfront_core::PNode* n)
{
    if (n == null) { fch(f, '_'); return; }
    switch (n.kind)
    {
        case Nk.N_PAT_WILDCARD: { fch(f, '_'); }
        case Nk.N_PAT_IDENT:
        {
            if ((n.flags & pfront_core::NF_MUT) != 0) { fstr(f, "mut "); }
            fname(f, n);
        }
        case Nk.N_PAT_LITERAL:  { w(f, n.children[0]); }
        case Nk.N_PAT_TUPLE:
        {
            fch(f, '(');
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { fstr(f, ", "); }
                wp(f, n.children[i]);
            }
            fch(f, ')');
        }
        case Nk.N_PAT_ARRAY:
        {
            fch(f, '[');
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { fstr(f, ", "); }
                wp(f, n.children[i]);
            }
            fch(f, ']');
        }
        case Nk.N_PAT_STRUCT:
        {
            // `P { x, q: a }`: children[0] is the struct name when the source
            // spelled it (a MODULE_PATH of PATH_SEGs); bare `{ x }` has none.
            if (n.child_count > 0 && (n.children[0].kind == Nk.N_MODULE_PATH || n.children[0].kind == Nk.N_PATH_SEG))
            {
                fname(f, n.children[0]);
                fsp(f);
            }
            fch(f, '{');
            usz f0 = (n.child_count > 0 && (n.children[0].kind == Nk.N_MODULE_PATH || n.children[0].kind == Nk.N_PATH_SEG)) ? 1 : 0;
            for (usz i = f0; i < n.child_count; i++)
            {
                if (i == f0) { fsp(f); }
                else { fstr(f, ", "); }
                pfront_core::PNode* fld = n.children[i];
                if (fld.kind == Nk.N_PAT_REST) { fstr(f, ".."); }
                else
                {
                    fname(f, fld);
                    fstr(f, ": ");
                    if (fld.child_count > 0) { wp(f, fld.children[0]); }
                    else { fch(f, '_'); }
                }
            }
            if (n.child_count > f0) { fsp(f); }
            fch(f, '}');
        }
        case Nk.N_PAT_FIELD:
        {
            fname(f, n);
            if (n.child_count > 0) { fstr(f, ": "); wp(f, n.children[0]); }
        }
        case Nk.N_PAT_VARIANT:
        {
            // Enum.Variant(payload...) — children[0] is the path.
            if (n.child_count > 0) { wp(f, n.children[0]); }
            if (n.child_count > 1)
            {
                fch(f, '(');
                for (usz i = 1; i < n.child_count; i++)
                {
                    if (i > 1) { fstr(f, ", "); }
                    wp(f, n.children[i]);
                }
                fch(f, ')');
            }
        }
        case Nk.N_PAT_RANGE:
        {
            wp(f, n.children[0]);
            fstr(f, (n.flags & pfront_core::NF_INCLUSIVE) != 0 ? " ..= " : " .. ");
            wp(f, n.children[1]);
        }
        case Nk.N_PAT_OR:
        {
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { fstr(f, " | "); }
                wp(f, n.children[i]);
            }
        }
        case Nk.N_PAT_REF:
        {
            fstr(f, "&");
            if ((n.flags & pfront_core::NF_MUT) != 0) { fstr(f, "mut "); }
            wp(f, n.children[0]);
        }
        case Nk.N_PAT_REST: { fstr(f, ".."); }
        case Nk.N_MODULE_PATH:
        {
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { fch(f, '.'); }
                fname(f, n.children[i]);
            }
        }
        default: { w(f, n); }   // a literal expression used as a pattern
    }
}

// ── Expression printer (inline; control flow may open lines) ────────────────

// Parenthesize an operand when its precedence makes it necessary.
fn void wsub(pfront_fmt::Fmt* f, pfront_core::PNode* n, int min_prec, bool right)
{
    int p = prec_of(n);
    bool paren = p < min_prec || (right && p == min_prec);
    if (paren) { fch(f, '('); w(f, n); fch(f, ')'); }
    else { w(f, n); }
}

// Braced mode: `{ stmt; stmt; }` on one line. Statements print inline
// (no find/fnl); control flow inside re-enters braced printing.
fn void wbraced_body(pfront_fmt::Fmt* f, pfront_core::PNode* blk)
{
    fstr(f, "{ ");
    for (usz j = 0; j < blk.child_count; j++)
    {
        if (j > 0) { fstr(f, "; "); }
        stmt(f, blk.children[j]);
    }
    if (blk.child_count > 0) { fstr(f, ";"); }
    fstr(f, " }");
}

// A statement or expression whose FIRST printed token is `-`, `*` or `&` --
// tokens that are ALSO infix operators. A layout line under a header that
// ENDS IN AN EXPRESSION gets absorbed by that expression on reparse: the
// parser infix-continues across the newline, so
//     if x < 0
//       -1
// reads as `x < (0 - 1)` and the body disappears (probed: dang5). The
// corpus pins the dodges: `if c then -1` / `if c then {` (mem.pie,
// collections.pie), and parens for while/for bodies (`(*p) = v`).
fn bool dangerous_first(pfront_core::PNode* n)
{
    while (n != null)
    {
        if ((n.kind == Nk.N_STMT_EXPR || n.kind == Nk.N_STMT_ASSIGN
            || n.kind == Nk.N_STMT_COMPOUND_ASSIGN) && n.child_count > 0)
        {
            n = n.children[0];
            continue;
        }
        // The first token of `A op B` is the first token of A: walk the
        // binary left spine so `-(x) - atan(y)` (trig.pie) is detected.
        if (n.kind == Nk.N_EXPR_BINARY && n.child_count > 0)
        {
            n = n.children[0];
            continue;
        }
        break;
    }
    if (n == null) { return false; }
    if (n.kind == Nk.N_EXPR_UNARY)
    {
        Tk op = (Tk)n.p.op;
        if (op == Tk.TOKEN_MINUS || op == Tk.TOKEN_MINUS_QUESTION
            || op == Tk.TOKEN_MINUS_PERCENT) { return true; }
    }
    if (n.kind == Nk.N_EXPR_DEREF) { return true; }
    if (n.kind == Nk.N_EXPR_REF) { return true; }
    return false;
}

// The body of an if/while/for in layout position: a BLOCK counts by its
// first statement, anything else by itself.
fn bool body_dangerous(pfront_core::PNode* b)
{
    if (b == null) { return false; }
    if (b.kind == Nk.N_BLOCK)
    {
        return b.child_count > 0 && dangerous_first(b.children[0]);
    }
    return dangerous_first(b);
}

fn void wbranch(pfront_fmt::Fmt* f, pfront_core::PNode* b, int ind)
{
    // A branch body: a BLOCK prints its statements transparently at ind,
    // a single expression prints on its own line.
    int save = f.ind;
    f.ind = ind;
    if (b.kind == Nk.N_BLOCK)
    {
        wseq(f, b);
    }
    else
    {
        find(f);
        w(f, b);
        if (!f.bol) { fnl(f); }
    }
    f.ind = save;
}

fn void w(pfront_fmt::Fmt* f, pfront_core::PNode* n)
{
    if (n == null) { fstr(f, "?null"); return; }
    switch (n.kind)
    {
        // ── atoms ──
        case Nk.N_EXPR_INT:
        case Nk.N_EXPR_FLOAT:
        case Nk.N_EXPR_STRING:
        case Nk.N_EXPR_BYTES:
        case Nk.N_EXPR_CHAR:
        {
            if (n.p.sptr != null && n.p.slen > 0) { fstrn(f, n.p.sptr, n.p.slen); return; }
            if (n.kind == Nk.N_EXPR_INT)
            {
                char[32] tmp;
                char* tp = &tmp[0];
                int wr = snprintf(tp, 32, "%lu", n.p.ival);
                fstrn(f, tp, (usz)wr);
            }
            else if (n.kind == Nk.N_EXPR_FLOAT)
            {
                char[40] tmp;
                char* tp = &tmp[0];
                int wr = snprintf(tp, 40, "%g", n.p.fval);
                fstrn(f, tp, (usz)wr);
            }
            else { fstr(f, "?lit"); }
        }
        case Nk.N_EXPR_INTERP:
        {
            // children [chunk, expr, chunk, expr, ..., chunk]: every chunk is
            // a raw string token (the first starts with the opening quote,
            // the last ends with the closing one); re-emit each chunk without
            // its leading quote, with `\{expr}` between the pieces.
            for (usz i = 0; i < n.child_count; i++)
            {
                pfront_core::PNode* c = n.children[i];
                if (c == null) { continue; }
                if (c.kind == Nk.N_EXPR_STRING)
                {
                    // chunks are verbatim slices of the literal: the first
                    // carries the opening quote, the last carries the closing
                    // one, and a chunk between two adjacent interps is empty
                    // — emit every chunk as-is
                    if (c.p.sptr != null && c.p.slen > 0) { fstrn(f, c.p.sptr, c.p.slen); }
                }
                else
                {
                    fstr(f, "\\{");
                    w(f, c);
                    fstr(f, "}");
                }
            }
        }
        case Nk.N_EXPR_BOOL:   { fstr(f, n.p.ival != 0 ? "true" : "false"); }
        case Nk.N_EXPR_NULL:   { fstr(f, "null"); }
        case Nk.N_EXPR_UNIT:   { fstr(f, "()"); }
        case Nk.N_EXPR_SELF:   { fstr(f, "self"); }
        case Nk.N_EXPR_IDENT:  { fname(f, n); }
        case Nk.N_EXPR_PATH:
        {
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { fch(f, '.'); }
                fname(f, n.children[i]);
            }
        }

        // ── operators ──
        case Nk.N_EXPR_BINARY:
        {
            int mp = prec_by_op((Tk)n.p.op);
            if (mp == 0)
            {
                fstr(f, "?op(");
                w(f, n.children[0]);
                w(f, n.children[1]);
                fch(f, ')');
                return;
            }
            wsub(f, n.children[0], mp, false);
            if ((Tk)n.p.op == Tk.TOKEN_KW_AS)
            {
                fstr(f, " as ");
                wt(f, n.children[1]);   // the target type
            }
            else if ((Tk)n.p.op == Tk.TOKEN_PIPELINE && n.p.aux == 1)
            {
                // Fixpoint iteration: `x |> f*` — the star belongs to the RHS.
                fstr(f, " |> ");
                wsub(f, n.children[1], mp, true);
                fch(f, '*');
            }
            else
            {
                fsp(f);
                fstr(f, op_str((Tk)n.p.op));
                fsp(f);
                wsub(f, n.children[1], mp, true);
            }
        }
        case Nk.N_EXPR_UNARY:
        {
            Tk op = (Tk)n.p.op;
            fstr(f, op == Tk.TOKEN_KW_NOT ? "not " : op_str(op));
            // `-(-x)`: a nested same-sign unary must keep its parens -- the
            // bare `--x` spelling leaves a dangling minus on reparse.
            if (n.child_count > 0 && n.children[0].kind == Nk.N_EXPR_UNARY
                && (Tk)n.children[0].p.op == op && op != Tk.TOKEN_KW_NOT)
            {
                fch(f, '(');
                w(f, n.children[0]);
                fch(f, ')');
            }
            else { wsub(f, n.children[0], 15, false); }
        }
        case Nk.N_EXPR_DEREF:
        {
            fch(f, '*');
            wsub(f, n.children[0], 15, false);
        }
        case Nk.N_EXPR_REF:
        {
            fstr(f, (n.flags & pfront_core::NF_MUT) != 0 ? "&mut " : "&");
            wsub(f, n.children[0], 15, false);
        }
        case Nk.N_EXPR_CAST:
        {
            wsub(f, n.children[0], 14, false);
            fstr(f, " as ");
            wt(f, n.type_ann);
        }

        // ── application ──
        case Nk.N_EXPR_CALL:
        {
            wsub(f, n.children[0], 16, false);
            fch(f, '(');
            for (usz i = 1; i < n.child_count; i++)
            {
                if (i > 1) { fstr(f, ", "); }
                w(f, n.children[i]);
            }
            fch(f, ')');
        }
        case Nk.N_EXPR_METHOD:
        {
            wsub(f, n.children[0], 16, false);
            fch(f, '.');
            fname(f, n);
            fch(f, '(');
            for (usz i = 1; i < n.child_count; i++)
            {
                if (i > 1) { fstr(f, ", "); }
                w(f, n.children[i]);
            }
            fch(f, ')');
        }
        case Nk.N_EXPR_FIELD:
        {
            wsub(f, n.children[0], 16, false);
            fch(f, '.');
            if (n.p.aux == 1)
            {
                char[24] tmp;
                char* tp = &tmp[0];
                int wr = snprintf(tp, 24, "%lu", n.p.ival);
                fstrn(f, tp, (usz)wr);
            }
            else { fname(f, n); }
        }
        case Nk.N_EXPR_INDEX:
        {
            wsub(f, n.children[0], 16, false);
            fch(f, '[');
            w(f, n.children[1]);
            fch(f, ']');
        }
        case Nk.N_EXPR_SLICE:
        {
            wsub(f, n.children[0], 16, false);
            fch(f, '[');
            w(f, n.children[1]);
            fstr(f, (n.flags & pfront_core::NF_INCLUSIVE) != 0 ? "..=" : "..");
            if (n.child_count > 2) { w(f, n.children[2]); }
            fch(f, ']');
        }

        // ── composites ──
        case Nk.N_EXPR_TUPLE:
        case Nk.N_EXPR_ARRAY:
        {
            fch(f, n.kind == Nk.N_EXPR_TUPLE ? '(' : '[');
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { fstr(f, ", "); }
                w(f, n.children[i]);
            }
            fch(f, n.kind == Nk.N_EXPR_TUPLE ? ')' : ']');
        }
        case Nk.N_EXPR_STRUCT_LIT:
        {
            wsub(f, n.children[0], 16, false);
            fstr(f, " { ");
            for (usz i = 1; i < n.child_count; i++)
            {
                if (i > 1) { fstr(f, ", "); }
                w(f, n.children[i]);
            }
            fstr(f, " }");
        }
        case Nk.N_EXPR_FIELD_INIT:
        {
            fname(f, n);
            fstr(f, " : ");
            w(f, n.children[0]);
        }
        case Nk.N_EXPR_ALLOC:
        {
            // `alloc [T]` stores the type in type_ann; `alloc T` stores it as
            // child 0 (parse_unary). Printing only type_ann rendered the
            // bracketless form as `alloc _`, which reparse cannot lower.
            fstr(f, "alloc ");
            if (n.type_ann != null) { wt(f, n.type_ann); }
            else if (n.child_count > 0) { wt(f, n.children[0]); }
            else { fstr(f, "_"); }
        }
        case Nk.N_EXPR_FREE:
        {
            fstr(f, "free ");
            wsub(f, n.children[0], 16, false);
        }
        case Nk.N_EXPR_SIZEOF:
        case Nk.N_EXPR_ALIGNOF:
        {
            fstr(f, n.kind == Nk.N_EXPR_SIZEOF ? "sizeof(" : "alignof(");
            if (n.type_ann != null) { wt(f, n.type_ann); }
            else if (n.child_count > 0) { wt(f, n.children[0]); }
            fch(f, ')');
        }
        case Nk.N_EXPR_OFFSETOF:
        {
            // offset_of(T, field): type in type_ann, field name in name_id.
            fstr(f, "offset_of(");
            if (n.type_ann != null) { wt(f, n.type_ann); }
            fstr(f, ", ");
            ftext(f, n.name_id);
            fch(f, ')');
        }
        case Nk.N_EXPR_TRANSMUTE:
        {
            // transmute(e) or transmute(e, T): the operand is children[0],
            // the explicit target type (when written) is type_ann.
            fstr(f, "transmute(");
            if (n.child_count > 0) { w(f, n.children[0]); }
            if (n.type_ann != null) { fstr(f, ", "); wt(f, n.type_ann); }
            fch(f, ')');
        }
        case Nk.N_EXPR_SYSCALL:
        {
            fstr(f, "syscall(");
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { fstr(f, ", "); }
                w(f, n.children[i]);
            }
            fch(f, ')');
        }
        case Nk.N_EXPR_VOLATILE:
        {
            fstr(f, "volatile ");
            if (n.child_count > 0) { wsub(f, n.children[0], 15, false); }
        }
        case Nk.N_EXPR_FENCE:
        {
            // `fence()` or `fence(order)`. p.ival is the memory order
            // (4 = seq_cst, the default, so an explicit "seq_cst" is dropped).
            fstr(f, "fence(");
            if (n.child_count > 0) { w(f, n.children[0]); }
            else if (n.p.ival != 4) { fstr(f, "\""); fstr(f, mem_order_name((int)n.p.ival)); fstr(f, "\""); }
            fch(f, ')');
        }
        case Nk.N_EXPR_ATOMIC:
        {
            // atomic_<op>(args...) with an optional trailing memory-order
            // string; p.op is the AIR atomic-op number, p.ival the order.
            fstr(f, "atomic_");
            fstr(f, atomic_op_spelling((int)n.p.op));
            fch(f, '(');
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { fstr(f, ", "); }
                w(f, n.children[i]);
            }
            if (n.p.ival != 4)
            {
                if (n.child_count > 0) { fstr(f, ", "); }
                fstr(f, "\""); fstr(f, mem_order_name((int)n.p.ival)); fstr(f, "\"");
            }
            fch(f, ')');
        }
        case Nk.N_EXPR_TRY:
        {
            wsub(f, n.children[0], 16, false);
            fch(f, '?');
        }
        case Nk.N_EXPR_UB:
        {
            fstr(f, "ub!");
            if (n.child_count > 0) { fsp(f); w(f, n.children[0]); }
        }
        case Nk.N_EXPR_POISON:      { fstr(f, "poison"); }
        case Nk.N_EXPR_UNREACHABLE: { fstr(f, "unreachable"); }
        case Nk.N_EXPR_TRAP:        { fstr(f, "trap"); }
        case Nk.N_EXPR_PERFORM:
        {
            // children[0] is the op path; the rest are call arguments.
            fstr(f, "perform ");
            if (n.child_count > 0)
            {
                pfront_core::PNode* path = n.children[0];
                for (usz i = 0; i < path.child_count; i++)
                {
                    if (i > 0) { fch(f, '.'); }
                    fname(f, path.children[i]);
                }
            }
            if (n.child_count > 1)
            {
                fch(f, '(');
                for (usz i = 1; i < n.child_count; i++)
                {
                    if (i > 1) { fstr(f, ", "); }
                    w(f, n.children[i]);
                }
                fch(f, ')');
            }
        }
        case Nk.N_EXPR_RESUME:
        {
            // The paren form is canonical (bare `resume` alone lexes as an
            // unresolved identifier). A written `resume(())` keeps its unit
            // child, and AIR 4 distinguishes it from `resume()`: erasing the
            // unit made the reparse refuse with "resume without a value".
            fstr(f, "resume(");
            if (n.child_count > 0) { w(f, n.children[0]); }
            fch(f, ')');
        }
        case Nk.N_EXPR_ASSERT:
        case Nk.N_EXPR_ASSUME:
        {
            // N_EXPR_ASSUME carries THREE syntaxes (parser p.aux): 0 = bare
            // `assume e` (e parsed at full expression width), 1 = `freeze e`
            // (e parsed at UNARY width -- `freeze x + 1` is `(freeze x) + 1`,
            // so a wider operand must re-print parenthesised), 2 =
            // `invariant e` (full width, like assume). Printing all three as
            // `assume` round-tripped TEXT but re-parsed to a different AST:
            // freeze became an assumption, invariant lost its per-iteration
            // meaning. (Found by the round-17 modal-fmt probe.)
            if (n.kind == Nk.N_EXPR_ASSERT) { fstr(f, "assert "); }
            else if (n.p.aux == 1) { fstr(f, "freeze "); }
            else if (n.p.aux == 2) { fstr(f, "invariant "); }
            else { fstr(f, "assume "); }
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { fstr(f, ", "); }
                if (n.kind == Nk.N_EXPR_ASSUME && n.p.aux == 1)
                    { wsub(f, n.children[i], 15, false); }   // the unary width parse_unary used
                else { w(f, n.children[i]); }
            }
        }
        case Nk.N_EXPR_REIFY:
        case Nk.N_EXPR_EVAL:
        case Nk.N_EXPR_RUNTIME:
        {
            // Prefix forms: `reify e`, `eval e`, `runtime e`. The call
            // form `runtime(...)` is ambiguous — pfront_meta_is_name
            // returns true before `(`, so the parser reads it as a call
            // to a function named `runtime`. The prefix form is the
            // spelling the parser's keyword-operator case accepts.
            if (n.kind == Nk.N_EXPR_REIFY)      { fstr(f, "reify "); }
            else if (n.kind == Nk.N_EXPR_EVAL)  { fstr(f, "eval "); }
            else                                { fstr(f, "runtime "); }
            if (n.child_count > 0) { w(f, n.children[0]); }
            return;
        }
        case Nk.N_EXPR_RANGE:
        {
            wsub(f, n.children[0], 12, false);
            fstr(f, (Tk)n.p.op == Tk.TOKEN_DOTDOTEQ ? "..=" : "..");
            wsub(f, n.children[1], 12, true);
        }
        case Nk.N_EXPR_QUOTE:
        {
            if (n.p.op == (int)Tk.TOKEN_SIGIL_TREE || n.p.op == (int)Tk.TOKEN_SIGIL_DATA
                || n.p.op == (int)Tk.TOKEN_SIGIL_BYTES)
            {
                // §18 quotation sigils: `~Tree (e)` / `~Data (e)` / `~Bytes (e)`.
                fstr(f, n.p.op == (int)Tk.TOKEN_SIGIL_TREE ? "~Tree ("
                     : n.p.op == (int)Tk.TOKEN_SIGIL_DATA ? "~Data (" : "~Bytes (");
                if (n.child_count > 0) { w(f, n.children[0]); }
                fch(f, ')');
            }
            else if (n.p.op == (int)Tk.TOKEN_KW_QUOTE)
            {
                fstr(f, "quote");
                // optional box environment child (an N_TY_EFFECT_ROW aux=2)
                usz start = 0;
                if (n.child_count > 0 && n.children[0].kind == Nk.N_TY_EFFECT_ROW
                    && n.children[0].p.aux == 2)
                {
                    fch(f, '[');
                    pfront_core::PNode* env = n.children[0];
                    for (usz i = 0; i < env.child_count; i++)
                    {
                        if (i > 0) { fstr(f, ", "); }
                        fname(f, env.children[i]);
                    }
                    fch(f, ']');
                    start = 1;
                }
                fstr(f, " ");
                if (n.child_count > start) { w(f, n.children[start]); }
                if (n.p.stage_rel || n.p.aux != 0)
                {
                    char[24] tmp2;
                    char* tp2 = &tmp2[0];
                    // A relative level prints as `L+n`; an absolute one as `n`.
                    int wr = n.p.stage_rel ? snprintf(tp2, 24, " at Stage L%+d", n.p.aux)
                                           : snprintf(tp2, 24, " at Stage %d", n.p.aux);
                    fstrn(f, tp2, (usz)wr);
                }
            }
            else
            {
                // bare `stage N` block
                char[24] tmp2;
                char* tp2 = &tmp2[0];
                int wr = snprintf(tp2, 24, "stage %d ", n.p.aux);
                fstrn(f, tp2, (usz)wr);
                if (n.child_count > 0) { w(f, n.children[0]); }
            }
        }
        case Nk.N_EXPR_SPLICE:
        {
            fstr(f, "splice(");
            if (n.child_count > 0) { w(f, n.children[0]); }
            fch(f, ')');
        }
        case Nk.N_EXPR_UNBOX:
        {
            // `run e` / `unbox e`: a prefix operator over one unary operand,
            // the same shape the parser accepts. Emitting `unbox(e)` would
            // not round-trip: the parser reads `unbox(...)` as a CALL to a
            // function named `unbox`, not the modal elimination. Both
            // spellings print as `unbox ` (the design-doc canonical form);
            // the parser accepts either keyword.
            fstr(f, "unbox ");
            if (n.child_count > 0) { w(f, n.children[0]); }
        }
        case Nk.N_DECL_FN:
        {
            // A rewrite block in expression position (let-init): the
            // NF_SYNTHETIC marker from the block scanner.
            if ((n.flags & pfront_core::NF_SYNTHETIC) != 0)
            {
                fstr(f, "rewrite");
                if (n.name_id != 0) { fsp(f); fname(f, n); }
                fnl(f);
                int save = f.ind;
                f.ind = f.ind + 1;
                for (usz i = 0; i < n.child_count; i++)
                {
                    pfront_core::PNode* c = n.children[i];
                    if (c.kind != Nk.N_CLAUSE) { continue; }
                    find(f);
                    // Same [parts..., action, guard?] clause shape as the
                    // rewrite rules below: the guard is stored LAST.
                    usz act = c.child_count >= 3 ? c.child_count - 2 : c.child_count - 1;
                    bool firstp = true;
                    for (usz j = 0; j < c.child_count; j++)
                    {
                        if (j == act) { continue; }
                        if (j == 0) { }
                        else if (!firstp) { fstr(f, ", "); }
                        else { fsp(f); }
                        firstp = false;
                        wp(f, c.children[j]);
                    }
                    fstr(f, " ↦ ");
                    if (act < c.child_count) { w(f, c.children[act]); }
                    if (!f.bol) { fnl(f); }
                }
                f.ind = save;
                return;
            }
            // An `fn` in expression position: anonymous (parse_primary routes
            // the fn keyword through parse_lambda, which stores clause
            // children) or a named nested fn (params + block children).
            fstr(f, "fn ");
            if (n.name_id != 0) { fname(f, n); }
            bool has_clauses = false;
            for (usz i = 0; i < n.child_count; i++)
            {
                if (n.children[i].kind == Nk.N_CLAUSE) { has_clauses = true; }
            }
            if (has_clauses)
            {
                if (n.type_ann != null) { fstr(f, "-> "); wt(f, n.type_ann); fsp(f); }
                for (usz i = 0; i < n.child_count; i++)
                {
                    pfront_core::PNode* cl = n.children[i];
                    if (cl.kind != Nk.N_CLAUSE) { continue; }
                    fch(f, '|');
                    fsp(f);
                    wp(f, cl.children[0]);
                    fstr(f, " -> ");
                    w(f, cl.children[1]);
                    if (i + 1 < n.child_count) { fsp(f); }
                }
                return;
            }
            // Param + block form (nested named fn): fn inner(a : i64) -> i64 { ... }
            fch(f, '(');
            bool firstp = true;
            pfront_core::PNode* body = null;
            for (usz i = 0; i < n.child_count; i++)
            {
                pfront_core::PNode* c = n.children[i];
                if (c.kind == Nk.N_BLOCK) { body = c; continue; }
                if (c.kind == Nk.N_DECL_PARAM)
                {
                    if (!firstp) { fstr(f, ", "); }
                    firstp = false;
                    wp_or_w(f, c);
                }
            }
            fch(f, ')');
            if (n.type_ann != null) { fstr(f, " -> "); wt(f, n.type_ann); }
            if (body != null)
            {
                if (body.child_count == 1)
                {
                    fstr(f, " { ");
                    w(f, body.children[0]);
                    fstr(f, " }");
                }
                else
                {
                    fstr(f, " {");
                    fnl(f);
                    int save = f.ind;
                    f.ind = f.ind + 1;
                    for (usz j = 0; j < body.child_count; j++) { stmt(f, body.children[j]); }
                    f.ind = save;
                    find(f);
                    fch(f, '}');
                }
            }
        }
        case Nk.N_EXPR_COMPTIME:
        {
            // `$name` for a bare value reference, `comptime e` otherwise.
            if (n.child_count == 1 && n.children[0].kind == Nk.N_EXPR_IDENT)
            {
                fch(f, '$');
                w(f, n.children[0]);
            }
            else if (n.child_count == 0)
            {
                fch(f, '$');
                fname(f, n);
            }
            else
            {
                fstr(f, "comptime ");
                if (n.child_count > 0) { w(f, n.children[0]); }
            }
        }
        case Nk.N_GUARD:
        {
            if (n.child_count > 0) { w(f, n.children[0]); }
        }
        case Nk.N_MODULE_PATH:
        {
            for (usz i = 0; i < n.child_count; i++)
            {
                if (i > 0) { fch(f, '.'); }
                fname(f, n.children[i]);
            }
        }
        case Nk.N_STMT_RETURN:
        case Nk.N_STMT_BREAK:
        case Nk.N_STMT_CONTINUE:
        case Nk.N_STMT_ASSIGN:
        case Nk.N_STMT_COMPOUND_ASSIGN:
        case Nk.N_STMT_DEFER:
        case Nk.N_DECL_LET:
        {
            stmt_inline(f, n);
        }

        // ── control flow (may open lines in any context) ──
        case Nk.N_EXPR_IF:
        {
            if (f.braced && n.child_count > 1 && n.children[1].kind == Nk.N_BLOCK)
            {
                fstr(f, "if ");
                w(f, n.children[0]);
                fstr(f, " ");
                wbraced_body(f, n.children[1]);
                if (n.child_count > 2)
                {
                    fstr(f, " else ");
                    if (n.children[2].kind == Nk.N_BLOCK) { wbraced_body(f, n.children[2]); }
                    else { w(f, n.children[2]); }
                }
                return;
            }
            fstr(f, "if ");
            w(f, n.children[0]);            // condition (same line)
            bool then_block = n.child_count > 1 && n.children[1].kind == Nk.N_BLOCK;
            bool else_block = n.child_count > 2 && n.children[2].kind == Nk.N_BLOCK;
            // A nested if as an INLINE branch value dangles its else (the
            // inner if binds the outer's `else`) — layout the whole if.
            bool then_is_if = n.child_count > 1 && n.children[1].kind == Nk.N_EXPR_IF;
            bool else_is_if = n.child_count > 2 && n.children[2].kind == Nk.N_EXPR_IF;
            if (n.child_count > 2 && !then_block && !else_block
                && !then_is_if && !else_is_if)
            {
                fstr(f, " then ");
                w(f, n.children[1]);
                fstr(f, " else ");
                w(f, n.children[2]);
                return;
            }
            pfront_core::PNode* tb = n.child_count > 1 ? n.children[1] : null;
            if (tb != null && tb.kind != Nk.N_BLOCK && tb.kind != Nk.N_EXPR_IF
                && dangerous_first(tb))
            {
                // Dangerous EXPR then-body: `if c then -1` (the corpus
                // spelling) -- `then` ends the condition, so the `-1`
                // cannot join it.
                fstr(f, " then ");
                w(f, tb);
                fnl(f);
            }
            else if (tb != null && tb.kind == Nk.N_BLOCK && body_dangerous(tb))
            {
                // Dangerous block body: keep the brace on the header line
                // (`if c then {`) -- the corpus spelling in collections.pie.
                fstr(f, " then {");
                fnl(f);
                int tbs = f.ind;
                f.ind = f.ind + 1;
                wseq(f, tb);
                f.ind = tbs;
                find(f);
                fch(f, '}');
                fnl(f);
            }
            else
            {
                fnl(f);
                if (tb != null) { wbranch(f, tb, f.ind + 1); }
            }
            if (n.child_count > 2)
            {
                find(f);
                fstr(f, "else ");
                pfront_core::PNode* eb = n.children[2];
                // (the layout path below rewrites the trailing space into a
                // line break before printing the branch)
                if (eb.kind == Nk.N_BLOCK)
                {
                    // Inline `else a; b` — the corpus spelling for short
                    // else-branches; a layout else re-indents ambiguously
                    // under a nested if. Only when EVERY child prints
                    // inline; a loop in the branch goes back to layout.
                    bool all_inline = eb.child_count > 0;
                    for (usz j = 0; j < eb.child_count; j++)
                    {
                        if (!stmt_is_inline(eb.children[j])) { all_inline = false; }
                    }
                    if (all_inline && eb.child_count == 1)
                    {
                        w(f, eb.children[0]);
                        if (!f.bol) { fnl(f); }
                    }
                    else
                    {
                        // Multi-statement else: LAYOUT. A `;` join does NOT
                        // reparse into the else (only the first statement
                        // lands in the branch; the rest leak out), and a
                        // braced one-liner reads as a struct literal. The
                        // `else ` keyword is already written above.
                        fnl(f);
                        wbranch(f, eb, f.ind + 1);
                    }
                }
                else
                {
                    w(f, eb);
                    if (!f.bol) { fnl(f); }
                }
            }
        }
        case Nk.N_EXPR_WHILE:
        {
            if ((n.flags & pfront_core::NF_POSTTEST) != 0)
            {
                // do-while: children are [cond, body] like a pretest while;
                // the body prints under `do`, the condition after `while`.
                fstr(f, "do");
                fnl(f);
                if (n.child_count > 1) { wbranch(f, n.children[1], f.ind + 1); }
                find(f);
                fstr(f, "while ");
                if (n.child_count > 0) { w(f, n.children[0]); }
                if (!f.bol) { fnl(f); }
                return;
            }
            fstr(f, "while ");
            w(f, n.children[0]);
            if (f.braced && n.child_count > 1 && n.children[1].kind == Nk.N_BLOCK)
            {
                fstr(f, " ");
                wbraced_body(f, n.children[1]);
                return;
            }
            fnl(f);
            int wbs = f.ind;
            f.ind = f.ind + 1;
            if (n.child_count > 1)
            {
                pfront_core::PNode* wb = n.children[1];
                if (wb.kind == Nk.N_BLOCK)
                {
                    for (usz j = 0; j < wb.child_count; j++)
                    {
                        pfront_core::PNode* ws = wb.children[j];
                        if (j == 0 && dangerous_first(ws))
                        {
                            // `while c
                            //   (*p) = v` -- parens keep the deref off the
                            // condition (an unparenthesized `*` joins it).
                            find(f);
                            fch(f, '(');
                            bool wbr = f.braced;
                            f.braced = true;
                            stmt(f, ws);
                            f.braced = wbr;
                            fch(f, ')');
                            if (!f.bol) { fnl(f); }
                        }
                        else
                        {
                            bool semi = j + 1 < wb.child_count
                                && dangerous_first(wb.children[j + 1]);
                            stmt_semi(f, ws, semi);
                        }
                    }
                }
                else { wbranch(f, wb, f.ind); }
            }
            f.ind = wbs;
        }
        case Nk.N_EXPR_FOR:
        {
            fstr(f, "for ");
            wp(f, n.children[0]);
            fstr(f, " in ");
            w(f, n.children[1]);
            if (f.braced && n.child_count > 2 && n.children[2].kind == Nk.N_BLOCK)
            {
                fstr(f, " ");
                wbraced_body(f, n.children[2]);
                return;
            }
            fnl(f);
            int fbs = f.ind;
            f.ind = f.ind + 1;
            if (n.child_count > 2)
            {
                pfront_core::PNode* fb = n.children[2];
                if (fb.kind == Nk.N_BLOCK)
                {
                    for (usz j = 0; j < fb.child_count; j++)
                    {
                        pfront_core::PNode* fs = fb.children[j];
                        if (j == 0 && dangerous_first(fs))
                        {
                            // Parens, NOT `then`: after `for`, `then` parses
                            // as an IDENTIFIER and the next `*` joins the
                            // header as multiplication (probed: dang6).
                            find(f);
                            fch(f, '(');
                            bool fbr = f.braced;
                            f.braced = true;
                            stmt(f, fs);
                            f.braced = fbr;
                            fch(f, ')');
                            if (!f.bol) { fnl(f); }
                        }
                        else
                        {
                            bool semi = j + 1 < fb.child_count
                                && dangerous_first(fb.children[j + 1]);
                            stmt_semi(f, fs, semi);
                        }
                    }
                }
                else { wbranch(f, fb, f.ind); }
            }
            f.ind = fbs;
        }
        case Nk.N_EXPR_MATCH:
        {
            fstr(f, "match ");
            w(f, n.children[0]);
            fnl(f);
            int save = f.ind;
            f.ind = f.ind + 1;
            for (usz i = 1; i < n.child_count; i++)
            {
                pfront_core::PNode* arm = n.children[i];
                find(f);
                fch(f, '|');
                fsp(f);
                wp(f, arm.children[0]);
                // optional guard between pattern and body
                usz body_i = 1;
                if (arm.child_count > 1 && arm.children[1].kind == Nk.N_GUARD)
                {
                    fstr(f, ", ");
                    w(f, arm.children[1].children[0]);
                    body_i = 2;
                }
                fstr(f, " -> ");
                if (body_i < arm.child_count)
                {
                    pfront_core::PNode* b = arm.children[body_i];
                    if (b.kind == Nk.N_BLOCK || b.kind == Nk.N_EXPR_IF
                        || b.kind == Nk.N_EXPR_WHILE || b.kind == Nk.N_EXPR_FOR
                        || b.kind == Nk.N_EXPR_MATCH || b.kind == Nk.N_EXPR_HANDLE)
                    {
                        // Layout body: a block OR a control-flow statement
                        // (an inline `| p -> if ...` leaks the next arm's
                        // bar into the body's expression).
                        fnl(f);
                        int bsave = f.ind;
                        f.ind = f.ind + 1;
                        if (b.kind == Nk.N_BLOCK)
                        {
                            for (usz j = 0; j < b.child_count; j++) { stmt(f, b.children[j]); }
                        }
                        else { find(f); w(f, b); if (!f.bol) { fnl(f); } }
                        f.ind = bsave;
                    }
                    else { w(f, b); if (!f.bol) { fnl(f); } }
                }
                else { if (!f.bol) { fnl(f); } }
            }
            f.ind = save;
        }
        case Nk.N_EXPR_HANDLE:
        {
            fstr(f, "handle ");
            w(f, n.children[0]);
            fnl(f);
            int save = f.ind;
            f.ind = f.ind + 1;
            for (usz i = 1; i < n.child_count; i++)
            {
                pfront_core::PNode* arm = n.children[i];
                find(f);
                fch(f, '|');
                fsp(f);
                // children[0] = the effect-op path; middle = binder pats; last = body
                if (arm.child_count > 0) { wp(f, arm.children[0]); }
                usz last = arm.child_count >= 1 ? arm.child_count - 1 : 0;
                for (usz j = 1; j < last; j++) { fsp(f); wp(f, arm.children[j]); }
                fstr(f, " -> ");
                if (last > 0)
                {
                    // Handler-arm bodies: a single-EXPR body prints INLINE on
                    // the `->` line (a bare expr on the NEXT line does not
                    // reparse as the arm body). The reparse may hand it back
                    // as a ONE-STATEMENT block (e.g. a bare `resume(...)`);
                    // unwrapping that keeps pass one and pass two identical.
                    // Multi-statement blocks and control flow go to layout,
                    // the corpus's form.
                    pfront_core::PNode* b = arm.children[last];
                    pfront_core::PNode* b0 = b.child_count > 0 ? b.children[0] : null;
                    bool stmtish = b0 == null || b0.kind == Nk.N_DECL_LET
                        || b0.kind == Nk.N_STMT_RETURN
                        || b0.kind == Nk.N_STMT_BREAK || b0.kind == Nk.N_STMT_CONTINUE
                        || b0.kind == Nk.N_STMT_ASSIGN || b0.kind == Nk.N_STMT_COMPOUND_ASSIGN
                        || b0.kind == Nk.N_EXPR_WHILE || b0.kind == Nk.N_EXPR_FOR
                        || b0.kind == Nk.N_EXPR_IF || b0.kind == Nk.N_EXPR_MATCH
                        || b0.kind == Nk.N_EXPR_HANDLE || b0.kind == Nk.N_BLOCK;
                    if (b.kind == Nk.N_BLOCK && b.child_count == 1 && !stmtish)
                    {
                        w(f, b.children[0]);
                        if (!f.braced && !f.bol) { fnl(f); }
                    }
                    else if (b.kind == Nk.N_BLOCK || b.kind == Nk.N_EXPR_IF
                        || b.kind == Nk.N_EXPR_WHILE || b.kind == Nk.N_EXPR_FOR
                        || b.kind == Nk.N_EXPR_MATCH || b.kind == Nk.N_EXPR_HANDLE)
                    {
                        fnl(f);
                        int bsave = f.ind;
                        f.ind = f.ind + 1;
                        if (b.kind == Nk.N_BLOCK)
                        {
                            for (usz j = 0; j < b.child_count; j++) { stmt(f, b.children[j]); }
                        }
                        else { find(f); w(f, b); if (!f.bol) { fnl(f); } }
                        f.ind = bsave;
                    }
                    else
                    {
                        w(f, b);
                        if (!f.braced && !f.bol) { fnl(f); }
                    }
                }
                else { if (!f.bol) { fnl(f); } }
            }
            f.ind = save;
        }
        case Nk.N_EXPR_UNSAFE:
        case Nk.N_EXPR_UNCHECKED:
        {
            char* kw = n.kind == Nk.N_EXPR_UNSAFE ? "unsafe" : "unchecked";
            if (n.child_count == 1 && n.children[0].kind == Nk.N_BLOCK
                && n.children[0].child_count == 1)
            {
                fstr(f, kw);
                fstr(f, " { ");
                w(f, n.children[0].children[0]);
                fstr(f, " }");
                return;
            }
            fstr(f, kw);
            fstr(f, " {");
            fnl(f);
            if (n.child_count == 1 && n.children[0].kind == Nk.N_BLOCK)
            {
                int save = f.ind;
                f.ind = f.ind + 1;
                for (usz j = 0; j < n.children[0].child_count; j++) { stmt(f, n.children[0].children[j]); }
                f.ind = save;
            }
            find(f);
            fch(f, '}');
        }
        case Nk.N_BLOCK:
        {
            // Standalone block: ONE line, `;` separators. Multi-line `{`
            // in statement position can be read as a struct literal by the
            // layout heuristics; the corpus writes these blocks inline.
            fstr(f, "{ ");
            for (usz j = 0; j < n.child_count; j++)
            {
                if (j > 0) { fstr(f, "; "); }
                w(f, n.children[j]);
            }
            if (n.child_count > 0) { fstr(f, ";"); }
            fstr(f, " }");
        }
        case Nk.N_EXPR_LAMBDA:
        {
            bool has_clauses = n.child_count > 0 && n.children[0].kind == Nk.N_CLAUSE;
            if (has_clauses)
            {
                fstr(f, "fn ");
                if (n.type_ann != null) { fstr(f, "-> "); wt(f, n.type_ann); fsp(f); }
                for (usz i = 0; i < n.child_count; i++)
                {
                    pfront_core::PNode* cl = n.children[i];
                    fch(f, '|');
                    fsp(f);
                    wp(f, cl.children[0]);
                    fstr(f, " -> ");
                    w(f, cl.children[1]);
                    if (i + 1 < n.child_count) { fsp(f); }
                }
                return;
            }
            // Param form: `fn (x : i64) -> ret { body }`.
            fstr(f, "fn (");
            bool firstp = true;
            pfront_core::PNode* body = null;
            for (usz i = 0; i < n.child_count; i++)
            {
                pfront_core::PNode* c = n.children[i];
                if (c.kind == Nk.N_BLOCK) { body = c; continue; }
                if (c.kind == Nk.N_DECL_PARAM || c.kind == Nk.N_PAT_IDENT
                    || c.kind == Nk.N_PAT_WILDCARD || c.kind == Nk.N_PAT_TUPLE)
                {
                    if (!firstp) { fstr(f, ", "); }
                    firstp = false;
                    wp_or_w(f, c);
                }
            }
            fch(f, ')');
            if (n.type_ann != null) { fstr(f, " -> "); wt(f, n.type_ann); }
            if (body != null)
            {
                if (body.child_count == 1)
                {
                    fstr(f, " { ");
                    w(f, body.children[0]);
                    fstr(f, " }");
                }
                else
                {
                    fstr(f, " {");
                    fnl(f);
                    int save = f.ind;
                    f.ind = f.ind + 1;
                    for (usz j = 0; j < body.child_count; j++) { stmt(f, body.children[j]); }
                    f.ind = save;
                    find(f);
                    fch(f, '}');
                }
            }
        }

        default:
        {
            fstr(f, "?node(");
            fstr(f, pfront_core::kind_name(n.kind));
            fch(f, ')');
            f.unhandled = f.unhandled + 1;
        }
    }
}

fn void wp_or_w(pfront_fmt::Fmt* f, pfront_core::PNode* n)
{
    switch (n.kind)
    {
        case Nk.N_DECL_PARAM:
        {
            // The binder (pattern child) carries the type annotation.
            if (n.child_count > 0)
            {
                wp(f, n.children[0]);
                pfront_core::PNode* pat = n.children[0];
                pfront_core::PNode* ann = pat.type_ann != null ? pat.type_ann : n.type_ann;
                if (ann != null) { fstr(f, " : "); wt(f, ann); }
            }
            else { fname(f, n); if (n.type_ann != null) { fstr(f, " : "); wt(f, n.type_ann); } }
        }
        default: { wp(f, n); }
    }
}

// ── Statement printer ───────────────────────────────────────────────────────

// Inline statement text (no indentation, no line break): shared by the
// statement context (which adds find + fnl) and value positions where a
// return/let sits as a single-expression branch of an inline `if`.
fn void stmt_inline(pfront_fmt::Fmt* f, pfront_core::PNode* n)
{
    switch (n.kind)
    {
        case Nk.N_STMT_EXPR:
        {
            w(f, n.children[0]);
        }
        case Nk.N_STMT_ASSIGN:
        {
            w(f, n.children[0]);
            fstr(f, " = ");
            w(f, n.children[1]);
        }
        case Nk.N_STMT_COMPOUND_ASSIGN:
        {
            w(f, n.children[0]);
            fsp(f);
            fstr(f, op_str((Tk)n.p.op));
            fsp(f);
            w(f, n.children[1]);
        }
        case Nk.N_STMT_RETURN:
        {
            fstr(f, "return");
            if (n.child_count > 0) { fsp(f); w(f, n.children[0]); }
        }
        case Nk.N_STMT_BREAK:
        {
            fstr(f, "break");
            if (n.name_id != 0) { fsp(f); ftext(f, n.name_id); }
            if (n.child_count > 0) { fsp(f); w(f, n.children[0]); }
        }
        case Nk.N_STMT_CONTINUE:
        {
            fstr(f, "continue");
        }
        case Nk.N_STMT_DEFER:
        {
            fstr(f, "defer ");
            w(f, n.children[0]);
        }
        case Nk.N_DECL_LET:
        {
            fstr(f, "let ");
            if ((n.flags & pfront_core::NF_MUT) != 0) { fstr(f, "mut "); }
            if (n.child_count > 0) { wp_or_w(f, n.children[0]); }
            // `let x : T = ...`: parse_pattern_atom's annotated binder takes
            // the `: T`, so it lands on the PATTERN (pat.type_ann) and the
            // let node's own type_ann stays null. Printing only n.type_ann
            // dropped every binder annotation -- reparse then lost types the
            // AIR 4 lowering needs (e.g. `let w : *World = alloc World`
            // printed as `let w = alloc _`).
            pfront_core::PNode* lann = n.type_ann;
            if (lann == null && n.child_count > 0 && n.children[0].kind == Nk.N_PAT_IDENT)
            {
                lann = n.children[0].type_ann;
            }
            if (lann != null) { fstr(f, " : "); wt(f, lann); }
            if (n.child_count > 1) { fstr(f, " = "); w(f, n.children[1]); }
        }
        default:
        {
            // Control flow, nested declarations, block expressions: the
            // expression printer owns their layout; it opens its own lines.
            w(f, n);
        }
    }
}

fn void stmt_semi(pfront_fmt::Fmt* f, pfront_core::PNode* n, bool semi)
{
    if (n == null) { return; }
    if (f.braced)
    {
        stmt_inline(f, n);
        return;
    }
    // A standalone block STATEMENT: `do` + layout. A braced one-liner
    // (`{ let y = 2; }` on its own line) reads as a struct literal; a
    // bare `do` block scopes identically and parses everywhere.
    if (n.kind == Nk.N_BLOCK)
    {
        find(f);
        fstr(f, "do");
        fnl(f);
        int bsave = f.ind;
        f.ind = f.ind + 1;
        wseq(f, n);
        f.ind = bsave;
        return;
    }
    find(f);
    stmt_inline(f, n);
    if (semi && !f.bol) { fstr(f, ";"); }
    if (!f.bol) { fnl(f); }
}

fn void stmt(pfront_fmt::Fmt* f, pfront_core::PNode* n)
{
    stmt_semi(f, n, false);
}

// A statement SEQUENCE with the semicolon lookahead: any statement
// FOLLOWED by a dangerous-first statement (`-`, `*`, `&`) prints a
// terminating `;` -- the parser infix-continues `k2` into the next
// line's `*hm_val_ptr(...)` otherwise (map.pie probed). The `;` after a
// complete statement reparse-identical, so the pass-two AST is unchanged
// and the printer emits the same `;` again.
fn void wseq(pfront_fmt::Fmt* f, pfront_core::PNode* blk)
{
    for (usz j = 0; j < blk.child_count; j++)
    {
        bool semi = j + 1 < blk.child_count
            && dangerous_first(blk.children[j + 1]);
        stmt_semi(f, blk.children[j], semi);
    }
}

// ── Declaration printer ─────────────────────────────────────────────────────

// The attributes a declaration carries, printed back as leading `#name`
// lines — one per line, the canonical leading spelling, whatever form the
// source wrote (bracket groups normalize to separate lines, trailing
// attributes move to the front). The formatter used to DROP them, which
// silently changed what a bodyless extern or an extern global meant on
// reparse — the roundtrip must carry the contract, not just the code.
fn void wattrs(pfront_fmt::Fmt* f, pfront_core::PNode* n)
{
    for (usz k = 0; ; k++)
    {
        char* nm = null; usz nl = 0; char* arg = null; usz al = 0; bool isstr = false;
        if (!pfront_core::attr_at(n, k, &nm, &nl, &arg, &al, &isstr)) { break; }
        find(f);
        fstr(f, "#");
        fstrn(f, nm, nl);
        if (arg != null && al > 0)
        {
            fstr(f, "(");
            if (isstr) { fstr(f, "\""); fstrn(f, arg, al); fstr(f, "\""); }
            else { fstrn(f, arg, al); }
            fstr(f, ")");
        }
        fnl(f);
    }
    // A trailing `#extern("sym")` lives in the ext registry, not the
    // attribute table; print it too, unless the table already carries the
    // same symbol (the leading bracket form). The registry symbol is the
    // emitted import name — losing it on print would change what the
    // program links against, which the roundtrip must never do.
    usz esl = 0;
    char* esp = pfront_core::ext_sym_of(n, &esl);
    if (esp != null && esl > 0)
    {
        bool dup = false;
        for (usz k = 0; ; k++)
        {
            char* nm2 = null; usz nl2 = 0; char* arg2 = null; usz al2 = 0; bool isstr2 = false;
            if (!pfront_core::attr_at(n, k, &nm2, &nl2, &arg2, &al2, &isstr2)) { break; }
            if (isstr2 && al2 == esl && arg2 != null)
            {
                bool same = true;
                for (usz i = 0; i < al2; i++) { if (arg2[i] != esp[i]) { same = false; break; } }
                if (same && pfront_core::span_eq(nm2, nl2, (char*)"extern", 6)) { dup = true; break; }
            }
        }
        if (!dup)
        {
            find(f);
            fstr(f, "#extern(\"");
            fstrn(f, esp, esl);
            fstr(f, "\")");
            fnl(f);
        }
    }
}

fn void wdoc(pfront_fmt::Fmt* f, pfront_core::PNode* d)
{
    // Doc comment text is captured verbatim (starts with ---).
    if (d.p.sptr != null && d.p.slen > 0)
    {
        usz end = d.p.slen;
        while (end > 0 && (d.p.sptr[end - 1] == ' ' || d.p.sptr[end - 1] == '\t')) { end = end - 1; }
        fstrn(f, d.p.sptr, end);
    }
    fnl(f);
}

fn void wtyparams(pfront_fmt::Fmt* f, pfront_core::PNode* n)
{
    bool have_tp = false;
    for (usz i = 0; i < n.child_count; i++)
    {
        if (n.children[i].kind == Nk.N_DECL_TYPEPARAM) { have_tp = true; }
    }
    if (!have_tp) { return; }
    fch(f, '<');
    bool first = true;
    for (usz i = 0; i < n.child_count; i++)
    {
        pfront_core::PNode* tp = n.children[i];
        if (tp.kind != Nk.N_DECL_TYPEPARAM) { continue; }
        if (!first) { fstr(f, ", "); }
        first = false;
        fname(f, tp);
        if (tp.type_ann != null) { fstr(f, " : "); wt(f, tp.type_ann); }
    }
    fch(f, '>');
}

fn void decl(pfront_fmt::Fmt* f, pfront_core::PNode* n)
{
    if (n == null) { return; }
    switch (n.kind)
    {
        case Nk.N_USE:
        {
            find(f);
            fstr(f, "use ");
            if (n.child_count > 0)
            {
                pfront_core::PNode* path = n.children[0];
                for (usz i = 0; i < path.child_count; i++)
                {
                    if (i > 0) { fch(f, '.'); }
                    fname(f, path.children[i]);
                }
            }
            if ((n.flags & pfront_core::NF_GLOB) != 0) { fstr(f, ".*"); }
            else if (n.child_count > 1)
            {
                fstr(f, ".{ ");
                for (usz i = 1; i < n.child_count; i++)
                {
                    if (i > 1) { fstr(f, ", "); }
                    fname(f, n.children[i]);
                    if (n.children[i].p.aux != 0)
                    {
                        fstr(f, " as ");
                        ftext(f, (uint)n.children[i].p.aux);
                    }
                }
                fstr(f, " }");
            }
            else if (n.p.aux != 0)
            {
                fstr(f, " as ");
                ftext(f, (uint)n.p.aux);
            }
            fnl(f);
        }
        case Nk.N_DOC:
        {
            wdoc(f, n);
        }
        case Nk.N_DECL_FN:
        {
            if ((n.flags & pfront_core::NF_SYNTHETIC) != 0) { meta_decl(f, n); return; }
            // Doc comments attach to the fn as children; print them first.
            for (usz i = 0; i < n.child_count; i++)
            {
                if (n.children[i].kind == Nk.N_DOC) { find(f); wdoc(f, n.children[i]); }
            }
            wattrs(f, n);
            // Paren-params form (`fn name(p : T) -> ret { body }`, no
            // clauses): params live as N_DECL_PARAM children and the body is
            // an N_BLOCK child. Print that shape back in its own spelling.
            bool paren_form = false;
            for (usz i = 0; i < n.child_count; i++)
            {
                if (n.children[i].kind == Nk.N_DECL_PARAM) { paren_form = true; }
                if (n.children[i].kind == Nk.N_CLAUSE) { paren_form = false; break; }
            }
            if (paren_form)
            {
                find(f);
                fstr(f, "fn ");
                fname(f, n);
                fch(f, '(');
                bool firstp = true;
                for (usz i = 0; i < n.child_count; i++)
                {
                    pfront_core::PNode* c = n.children[i];
                    if (c.kind != Nk.N_DECL_PARAM) { continue; }
                    if (!firstp) { fstr(f, ", "); }
                    firstp = false;
                    wp_or_w(f, c);
                }
                fch(f, ')');
                if (n.type_ann != null) { fstr(f, " -> "); wt(f, n.type_ann); }
                // The paren form carries its effect row as a child N_TY_EFFECT_ROW
                // (parse_fn_decl adds it after the return type). It must be printed:
                // dropping it lets a formatted file compile with the effect erased.
                for (usz i = 0; i < n.child_count; i++)
                {
                    if (n.children[i].kind != Nk.N_TY_EFFECT_ROW) { continue; }
                    fstr(f, " ! ");
                    wt(f, n.children[i]);
                }
                // The corpus paren-form body is ONE line: `fn f(n : i64)
                // -> i64 { let x = n; { let y = 2; } return x; }`. Braced
                // mode prints control flow the same way (`while c { ... }`).
                bool bs = f.braced;
                f.braced = true;
                fstr(f, " { ");
                bool firstb = true;
                bool prev_fn = false;
                for (usz i = 0; i < n.child_count; i++)
                {
                    pfront_core::PNode* c = n.children[i];
                    if (c.kind != Nk.N_BLOCK) { continue; }
                    for (usz j = 0; j < c.child_count; j++)
                    {
                        if (!firstb)
                        {
                            // A nested fn value ends with its own `}` and
                            // takes NO `;` separator (`... { return 1 }
                            // return inner(2) }` -- the `;` form fails to
                            // reparse).
                            if (prev_fn) { fsp(f); }
                            else { fstr(f, "; "); }
                        }
                        firstb = false;
                        prev_fn = c.children[j].kind == Nk.N_DECL_FN;
                        stmt(f, c.children[j]);
                    }
                }
                fstr(f, " }");
                f.braced = bs;
                fnl(f);
                break;
            }
            // A value-defined constant fn: `fn K : u64 = 0x7F...u64`. The
            // parser stores the value as a one-child clause (no pattern, no
            // arrow body), and the sig as a one-child ty-fn (bare return).
            bool all_single = n.child_count > 0;
            for (usz i = 0; i < n.child_count; i++)
            {
                if (n.children[i].kind == Nk.N_CLAUSE
                    && n.children[i].child_count != 1) { all_single = false; }
            }
            bool has_value = false;
            for (usz i = 0; i < n.child_count; i++)
            {
                if (n.children[i].kind != Nk.N_CLAUSE
                    && n.children[i].kind != Nk.N_DECL_TYPEPARAM
                    && n.children[i].kind != Nk.N_TY_WHERE
                    && n.children[i].kind != Nk.N_DOC)
                {
                    has_value = true;
                }
            }
            if (!has_value && all_single)
            {
                // value-fn shape: clause(s) each holding exactly the value
                find(f);
                fstr(f, "fn ");
                fname(f, n);
                wtyparams(f, n);
                fstr(f, " : ");
                if (n.type_ann != null && n.type_ann.kind == Nk.N_TY_FN
                    && n.type_ann.child_count == 1)
                {
                    wt(f, n.type_ann.children[0]);   // bare `u64`, not `() -> u64`
                }
                else if (n.type_ann != null) { wt(f, n.type_ann); }
                for (usz i = 0; i < n.child_count; i++)
                {
                    pfront_core::PNode* c = n.children[i];
                    if (c.kind != Nk.N_CLAUSE) { continue; }
                    fstr(f, " = ");
                    if (c.child_count > 0) { w(f, c.children[0]); }
                }
                fnl(f);
                break;
            }
            find(f);
            fstr(f, "fn ");
            fname(f, n);
            wtyparams(f, n);
            fstr(f, " : ");
            wt_sig(f, n.type_ann);
            if (has_value)
            {
                for (usz i = 0; i < n.child_count; i++)
                {
                    pfront_core::PNode* c = n.children[i];
                    if (c.kind == Nk.N_CLAUSE || c.kind == Nk.N_DECL_TYPEPARAM
                        || c.kind == Nk.N_TY_WHERE || c.kind == Nk.N_DOC) { continue; }
                    fstr(f, " = ");
                    w(f, c);
                }
            }
            fnl(f);
            for (usz i = 0; i < n.child_count; i++)
            {
                pfront_core::PNode* c = n.children[i];
                if (c.kind == Nk.N_TY_WHERE)
                {
                    find(f);
                    fstr(f, "where ");
                    fname(f, c);
                    fstr(f, c.p.aux == 1 ? " : " : " = ");
                    wt(f, c.child_count > 0 ? c.children[0] : null);
                    fnl(f);
                }
            }
            for (usz i = 0; i < n.child_count; i++)
            {
                pfront_core::PNode* c = n.children[i];
                if (c.kind != Nk.N_CLAUSE) { continue; }
                f.ind = 1;
                find(f);
                fch(f, '|');
                fsp(f);
                if (c.child_count > 0) { wp(f, c.children[0]); }
                fstr(f, " ->");
                if (c.child_count > 1)
                {
                    pfront_core::PNode* b = c.children[1];
                    if (b.kind == Nk.N_BLOCK && b.child_count > 0)
                    {
                        fnl(f);
                        f.ind = 3;
                        for (usz j = 0; j < b.child_count; j++) { stmt(f, b.children[j]); }
                        f.ind = 1;
                    }
                    else
                    {
                        fsp(f);
                        w(f, b);
                        if (!f.bol) { fnl(f); }
                    }
                }
                else { fnl(f); }
            }
            f.ind = 0;
        }
        case Nk.N_DECL_STRUCT:
        case Nk.N_DECL_UNION:
        {
            wattrs(f, n);
            find(f);
            fstr(f, "type ");
            fname(f, n);
            wtyparams(f, n);
            fstr(f, " = ");
            fstr(f, n.kind == Nk.N_DECL_STRUCT ? "struct" : "union");
            fnl(f);
            f.ind = 1;
            for (usz i = 0; i < n.child_count; i++)
            {
                pfront_core::PNode* fld = n.children[i];
                if (fld.kind == Nk.N_DOC) { wdoc(f, fld); f.ind = 1; continue; }
                if (fld.kind != Nk.N_DECL_FIELD) { continue; }
                find(f);
                fname(f, fld);
                fstr(f, " : ");
                wt(f, fld.type_ann);
                fnl(f);
            }
            f.ind = 0;
        }
        case Nk.N_DECL_ENUM:
        {
            wattrs(f, n);
            find(f);
            fstr(f, "enum ");
            fname(f, n);
            wtyparams(f, n);
            fnl(f);
            f.ind = 1;
            for (usz i = 0; i < n.child_count; i++)
            {
                pfront_core::PNode* v = n.children[i];
                if (v.kind == Nk.N_DOC) { wdoc(f, v); f.ind = 1; continue; }
                if (v.kind != Nk.N_DECL_VARIANT) { continue; }
                find(f);
                fch(f, '|');
                fsp(f);
                fname(f, v);
                if (v.child_count > 0)
                {
                    fch(f, '(');
                    for (usz j = 0; j < v.child_count; j++)
                    {
                        if (j > 0) { fstr(f, ", "); }
                        wt(f, v.children[j]);
                    }
                    fch(f, ')');
                }
                fnl(f);
            }
            f.ind = 0;
        }
        case Nk.N_DECL_NEWTYPE:
        {
            wattrs(f, n);
            find(f);
            fstr(f, "newtype ");
            fname(f, n);
            wtyparams(f, n);
            if (n.type_ann != null) { fstr(f, " = "); wt_bare(f, n.type_ann); }
            fnl(f);
        }
        case Nk.N_DECL_TYPE:
        {
            wattrs(f, n);
            find(f);
            fstr(f, "type ");
            fname(f, n);
            wtyparams(f, n);   // generic aliases: `type NonNull<T> = ...`
            if (n.type_ann != null) { fstr(f, " = "); wt_bare(f, n.type_ann); }
            fnl(f);
        }
        case Nk.N_DECL_CONST:
        case Nk.N_DECL_STATIC:
        {
            wattrs(f, n);
            find(f);
            fstr(f, n.kind == Nk.N_DECL_CONST ? "const " : "static ");
            if ((n.flags & pfront_core::NF_MUT) != 0) { fstr(f, "mut "); }
            fname(f, n);
            if (n.type_ann != null) { fstr(f, " : "); wt(f, n.type_ann); }
            if (n.child_count > 0) { fstr(f, " = "); w(f, n.children[0]); }
            fnl(f);
        }
        case Nk.N_DECL_EFFECT:
        {
            find(f);
            fstr(f, "effect ");
            fname(f, n);
            fnl(f);
            f.ind = 1;
            for (usz i = 0; i < n.child_count; i++)
            {
                pfront_core::PNode* op = n.children[i];
                if (op.kind == Nk.N_DOC) { wdoc(f, op); f.ind = 1; continue; }
                if (op.kind != Nk.N_DECL_EFFECT_OP) { continue; }
                find(f);
                fname(f, op);
                // The parser stores the op signature as CHILDREN, not in
                // type_ann: child 0 is the argument type, child 1 (when an
                // arrow was written) is N_TY_CONSTRAINT wrapping the result.
                // Reading type_ann here printed `name : _` for every op, which
                // reparsed as an unknown signature AIR 4 cannot lower -- fmt
                // must round-trip the real signature.
                if (op.child_count == 0)
                {
                    fnl(f);
                    continue;
                }
                fstr(f, " : ");
                wt(f, op.children[0]);
                if (op.child_count >= 2 && op.children[1].kind == Nk.N_TY_CONSTRAINT
                    && op.children[1].child_count >= 1)
                {
                    fstr(f, " -> ");
                    wt(f, op.children[1].children[0]);
                }
                fnl(f);
            }
            f.ind = 0;
        }
        case Nk.N_DECL_EXTERN_FN:
        {
            wattrs(f, n);
            // Canonical extern spelling is ALWAYS the paren form:
            // `extern fn read() -> i64`, `extern fn emit(x : i64) -> i64`.
            // The sig field holds the RETURN type (a bare ty-name for
            // `read() -> i64`); the parameters are N_DECL_PARAM children.
            find(f);
            fstr(f, "extern fn ");
            fname(f, n);
            // A sig WITH an effect row keeps the colon form (`extern fn
            // sink : i64 -> () ! [IO]`) -- the paren form drops the row on
            // reparse. Row-free sigs use the paren form.
            bool sig_row = n.type_ann != null && n.type_ann.kind == Nk.N_TY_FN
                && n.type_ann.child_count > 0
                && n.type_ann.children[n.type_ann.child_count - 1].kind == Nk.N_TY_EFFECT_ROW;
            if (sig_row)
            {
                fstr(f, " : ");
                wt_sig(f, n.type_ann);
                fnl(f);
                break;
            }
            fch(f, '(');
            bool firstp = true;
            for (usz i = 0; i < n.child_count; i++)
            {
                if (n.children[i].kind != Nk.N_DECL_PARAM) { continue; }
                if (!firstp) { fstr(f, ", "); }
                firstp = false;
                wp_or_w(f, n.children[i]);
            }
            fch(f, ')');
            if (n.type_ann != null) { fstr(f, " -> "); wt(f, n.type_ann); }
            fnl(f);
        }
        case Nk.N_DECL_INTERFACE:
        case Nk.N_DECL_IMPL:
        {
            wattrs(f, n);
            // irdl rule blocks arrive as an (anonymous) interface whose
            // children are clauses: [op-path, bindings, action].
            bool has_rules = false;
            for (usz i = 0; i < n.child_count; i++)
            {
                if (n.children[i].kind == Nk.N_CLAUSE) { has_rules = true; }
            }
            if (has_rules)
            {
                find(f);
                fstr(f, "irdl");
                fnl(f);
                f.ind = 1;
                for (usz i = 0; i < n.child_count; i++)
                {
                    pfront_core::PNode* c = n.children[i];
                    if (c.kind != Nk.N_CLAUSE) { continue; }
                    find(f);
                    // Rule clause = [Dialect.op, bindings-array, guard*,
                    // action]. Guards keep the source comma
                    // (`D.op [a : T, b : T], b < 0 ↦ body`); binding
                    // idents carry their type annotation in type_ann even
                    // though they parse as array-expr idents, so re-emit it
                    // (`[a : i32, 0]` -- an untyped ident binding is
                    // refused on reparse).
                    usz act = c.child_count > 0 ? c.child_count - 1 : 0;
                    bool firstp = true;
                    for (usz j = 0; j + 1 < c.child_count; j++)
                    {
                        if (j == 1) { fsp(f); }
                        else if (!firstp) { fstr(f, ", "); }
                        firstp = false;
                        pfront_core::PNode* part = c.children[j];
                        if (part.kind == Nk.N_EXPR_ARRAY)
                        {
                            fch(f, '[');
                            for (usz k = 0; k < part.child_count; k++)
                            {
                                if (k > 0) { fstr(f, ", "); }
                                pfront_core::PNode* el = part.children[k];
                                if (el.kind == Nk.N_EXPR_IDENT && el.p.aux == 7)
                                {
                                    // `..rest` variadic operand (IRDL_VARIADIC_AUX)
                                    fstr(f, "..");
                                    fname(f, el);
                                }
                                else if (el.kind == Nk.N_EXPR_IDENT && el.type_ann != null)
                                {
                                    fname(f, el);
                                    fstr(f, " : ");
                                    wt(f, el.type_ann);
                                }
                                else { wp(f, el); }
                            }
                            fch(f, ']');
                        }
                        else { wp(f, part); }
                    }
                    fstr(f, " ↦ ");
                    if (act > 0) { w(f, c.children[act]); }
                    fnl(f);
                }
                f.ind = 0;
                break;
            }
            // `dialect` vs `interface`: the parser stamps dialect decls
            // with NF_SYNTHETIC (parse_dialect_decl). Opcode members may be
            // typed in BOTH forms, so untypedness is NOT the discriminator.
            find(f);
            fstr(f, (n.flags & pfront_core::NF_SYNTHETIC) != 0 ? "dialect " : "interface ");
            fname(f, n);
            fnl(f);
            f.ind = 1;
            for (usz i = 0; i < n.child_count; i++)
            {
                pfront_core::PNode* c = n.children[i];
                if (c.kind == Nk.N_DOC) { wdoc(f, c); f.ind = 1; continue; }
                if (c.kind != Nk.N_DECL_FIELD) { continue; }
                find(f);
                fstr(f, "opcode ");   // members are opcodes in BOTH dialects and interfaces
                fname(f, c);
                if (c.type_ann != null) { fstr(f, " : "); wt(f, c.type_ann); }
                fnl(f);
            }
            f.ind = 0;
        }
        case Nk.N_MODULE:
        {
            // A named `mod` block: module-path child + its declarations.
            find(f);
            fstr(f, "mod ");
            fname(f, n);
            fnl(f);
            f.ind = 1;
            for (usz i = 0; i < n.child_count; i++)
            {
                pfront_core::PNode* d = n.children[i];
                if (d.kind == Nk.N_MODULE_PATH || d.kind == Nk.N_PATH_SEG) { continue; }
                if (d.line == 0) { continue; }
                decl(f, d);
            }
            f.ind = 0;
        }
        case Nk.N_PROGRAM:
        {
            for (usz i = 0; i < n.child_count; i++) { decl(f, n.children[i]); }
        }
        case Nk.N_DECL_LET:
        {
            wattrs(f, n);
            // Top-level let (a module-level binding).
            find(f);
            stmt_inline(f, n);
            fnl(f);
        }
        default:
        {
            find(f);
            fstr(f, "-- fmt: unhandled decl ");
            fstr(f, pfront_core::kind_name(n.kind));
            fnl(f);
            f.unhandled = f.unhandled + 1;
        }
    }
}

// macro / rewrite / pgen: all N_DECL_FN + NF_SYNTHETIC.
fn void meta_decl(pfront_fmt::Fmt* f, pfront_core::PNode* n)
{
    find(f);
    if (n.p.aux == 2) { fstr(f, "pgen "); }
    else if (n.child_count > 0 && n.children[0].kind == Nk.N_CLAUSE) { fstr(f, "rewrite "); }
    else { fstr(f, "macro "); }
    fname(f, n);
    if (n.p.aux == 2) { wtyparams(f, n); fstr(f, " ->"); }
    else if (n.child_count > 0 && n.children[0].kind == Nk.N_CLAUSE) { fstr(f, " {"); }
    fnl(f);
    for (usz i = 0; i < n.child_count; i++)
    {
        pfront_core::PNode* c = n.children[i];
        if (c.kind == Nk.N_DOC) { wdoc(f, c); f.ind = 1; continue; }
        if (c.kind != Nk.N_CLAUSE)
        {
            if (c.kind == Nk.N_DECL_TYPEPARAM && n.p.aux == 2) { continue; }
            if (c.kind == Nk.N_TY_WHERE)
            {
                f.ind = 1;
                find(f);
                fstr(f, "where ");
                fname(f, c);
                fstr(f, c.p.aux == 1 ? " : " : " = ");
                wt(f, c.child_count > 0 ? c.children[0] : null);
                fnl(f);
                f.ind = 0;
                continue;
            }
            // macro expansion body / stray child
            f.ind = 1;
            find(f);
            w(f, c);
            fnl(f);
            f.ind = 0;
            continue;
        }
        // A rule: children are [bindings(pat-array)?, conditions..., action].
        // The last child is always the action. PGEN rules (aux == 2) keep the
        // three-line form (bindings line, `where [...]` line, action line) --
        // their one-line comma spelling does not reparse. rewrite/irdl rules
        // print ONE line, parts comma-joined (the corpus spelling:
        // `G.pick [a : i64, b : i64], b > 0 ↦ add(a, b)`).
        usz act = c.child_count > 0 ? c.child_count - 1 : 0;
        f.ind = 1;
        if (n.p.aux == 2)
        {
            for (usz j = 0; j + 1 < c.child_count; j++)
            {
                pfront_core::PNode* part = c.children[j];
                find(f);
                if (part.kind == Nk.N_EXPR_ARRAY) { fstr(f, "where "); w(f, part); }
                else { wp(f, part); }
                fnl(f);
                f.ind = 1;
            }
            find(f);
            fstr(f, " ↦ ");
            if (c.child_count > 0) { w(f, c.children[act]); }
            fnl(f);
            f.ind = 0;
        }
        else
        {
            // Rule clauses store the guard LAST despite its source
            // position: [pattern-parts..., action, guard?] (a rewrite rule
            // `| x * n, p(n) ↦ body` parses to [x*n, body, p(n)] -- the
            // guard is NOT an N_GUARD node here). With 3+ children the
            // action is children[count-2] and the last child is the guard;
            // guards join the pre-arrow parts after a comma.
            usz act2 = c.child_count >= 3 ? c.child_count - 2 : c.child_count - 1;
            find(f);
            bool firstg = true;
            for (usz j = 0; j < c.child_count; j++)
            {
                if (j == act2) { continue; }
                if (!firstg) { fstr(f, ", "); }
                firstg = false;
                wp(f, c.children[j]);
            }
            fstr(f, " ↦ ");
            if (act2 < c.child_count) { w(f, c.children[act2]); }
            fnl(f);
            f.ind = 0;
        }
f.ind = 0;
    }
    if (n.child_count > 0 && n.children[0].kind == Nk.N_CLAUSE && n.p.aux != 2)
    {
        find(f);
        fch(f, '}');
        fnl(f);
    }
    f.ind = 0;
}

// ── Module entry ────────────────────────────────────────────────────────────

fn void Fmt.top(Fmt* f, pfront_core::PNode* prog)
{
    if (prog == null) { return; }
    if (prog.kind == Nk.N_PROGRAM || prog.kind == Nk.N_MODULE)
    {
        for (usz i = 0; i < prog.child_count; i++)
        {
            pfront_core::PNode* d = prog.children[i];
            // Line 0 marks synthesized nodes (the implicit prelude import).
            if (d.line == 0) { continue; }
            decl(f, d);
        }
    }
    else
    {
        decl(f, prog);
    }
}
