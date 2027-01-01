// ============================================================================
// pfront_resolve.c3 — Pride front-end: module loader + name resolver (part 3)
// ----------------------------------------------------------------------------
// This is the component the old front end never had. It does three jobs:
//
//   1. MODULE LOADING — maps a dotted path (`pride.core.mem`) to a file on
//      disk, reads it, lexes it, parses it, and caches it. Load-once, with
//      cycle detection, so a diamond import graph costs one parse per module.
//
//   2. EXPORT COLLECTION — walks each parsed module and records its public
//      declarations into the module's export table, keyed by (name_id, ns).
//
//   3. RESOLUTION — walks every function body binding each identifier to its
//      declaration, across module boundaries. Every N_EXPR_IDENT ends up with
//      `.resolved` pointing at a real decl, or a reported error. There is no
//      silent-success path: an unresolvable `use` is a hard error, which is
//      precisely the defect that let 253 stdlib modules "pass" before.
//
// Search-path semantics for `use a.b.c`, tried in order:
//      <root>/a/b/c.pie
//      <root>/a/b/c/mod.pie
//      <root>/a/b/c/c.pie
//      <root>/a.b.c.pie
// for each configured root, in registration order.
// ============================================================================

module pfront_resolve;

import pfront_lex;
import libc;
import pfront_core;
import air_text;
import pfront_source;
import pfront_parse;

alias Node  = pfront_core::PNode;
alias Nk    = pfront_core::NodeKind;
alias Arena = pfront_core::Arena;
alias Mod   = pfront_core::Module;
alias Sym   = pfront_core::Symbol;

extern fn void* malloc(usz size);
extern fn void  free(void* ptr);
extern fn int   printf(char* fmt, ...);
alias CFile = void*;
extern fn CFile fopen(char* path, char* mode);
extern fn int   fclose(CFile stream);
extern fn usz   fread(void* ptr, usz size, usz nmemb, CFile stream);
extern fn int   fseek(CFile stream, long offset, int whence);
extern fn long  ftell(CFile stream);

const int SEEK_SET_V = 0;
const int SEEK_END_V = 2;

const usz MAX_MODULES  = 1024;
const usz MAX_ROOTS    = 16;
const usz MAX_SCOPES   = 512;
const usz PATH_MAX_LEN = 1024;
const usz MAX_IFACE_FNS = 4096;
Node*[MAX_IFACE_FNS] g_iface_fns;   // every interface method declaration seen so far (the bare-call fallback `m(x)` for `x.m()`)
usz g_iface_nfns = 0;

// ── Loader ──────────────────────────────────────────────────────────────────
struct Loader
{
    Arena*                 arena;
    pfront_core::Interner* interner;
    pfront_core::DiagBag*  diags;

    char*[MAX_ROOTS]       roots;
    usz                    root_count;

    Mod*[MAX_MODULES]      modules;
    usz                    module_count;

    // Load stack, for cycle detection and error reporting.
    uint[64]               loading;
    usz                    loading_depth;

    usz                    files_read;
    usz                    parse_failures;
    bool                   verbose;

    // Optional source map: when present, every file read is registered so the
    // renderer can turn a byte offset back into a file/line/column + snippet.
    pfront_source::SourceMap* smap;
}

fn void Loader.init(Loader* l, Arena* a, pfront_core::Interner* it,
                    pfront_core::DiagBag* d)
{
    l.arena = a;
    l.interner = it;
    l.diags = d;
    l.root_count = 0;
    l.module_count = 0;
    l.loading_depth = 0;
    l.files_read = 0;
    l.parse_failures = 0;
    l.verbose = false;
    l.smap = null;
}

fn void Loader.attach_source_map(Loader* l, pfront_source::SourceMap* m)
{
    l.smap = m;
}

fn bool Loader.add_root(Loader* l, char* path)
{
    if (l.root_count >= MAX_ROOTS) { return false; }
    l.roots[l.root_count] = path;
    l.root_count = l.root_count + 1;
    return true;
}

fn usz cstr_len(char* s)
{
    if (s == null) { return 0; }
    usz n = 0;
    while (s[n] != 0) { n = n + 1; }
    return n;
}

// Build "<root>/<a>/<b>/<c><suffix>" from a dotted module name.
fn usz build_path(char* out, usz cap, char* root, char* dotted, usz dlen,
                  char* suffix, bool dots_to_slash)
{
    usz pos = 0;
    usz rlen = cstr_len(root);
    for (usz i = 0; i < rlen && pos < cap - 1; i++) { out[pos] = root[i]; pos = pos + 1; }
    if (pos > 0 && out[pos - 1] != '/' && pos < cap - 1) { out[pos] = '/'; pos = pos + 1; }
    for (usz i = 0; i < dlen && pos < cap - 1; i++)
    {
        char c = dotted[i];
        if (c == '.' && dots_to_slash) { c = '/'; }
        out[pos] = c;
        pos = pos + 1;
    }
    usz slen = cstr_len(suffix);
    for (usz i = 0; i < slen && pos < cap - 1; i++) { out[pos] = suffix[i]; pos = pos + 1; }
    out[pos] = 0;
    return pos;
}

// Appends "/<last-segment>.pie" — supports the a/b/c/c.pie convention.
fn usz build_path_lastseg(char* out, usz cap, char* root, char* dotted, usz dlen)
{
    usz pos = build_path(out, cap, root, dotted, dlen, "", true);
    usz last = 0;
    for (usz i = 0; i < dlen; i++) { if (dotted[i] == '.') { last = i + 1; } }
    if (pos < cap - 1) { out[pos] = '/'; pos = pos + 1; }
    for (usz i = last; i < dlen && pos < cap - 1; i++) { out[pos] = dotted[i]; pos = pos + 1; }
    char* sfx = ".pie";
    for (usz i = 0; i < 4 && pos < cap - 1; i++) { out[pos] = sfx[i]; pos = pos + 1; }
    out[pos] = 0;
    return pos;
}

fn bool file_exists(char* path)
{
    CFile f = fopen(path, "rb");
    if (f == null) { return false; }
    fclose(f);
    return true;
}

fn char* Loader.read_file(Loader* l, char* path, usz* out_len)
{
    CFile f = fopen(path, "rb");
    if (f == null) { return null; }
    fseek(f, 0, SEEK_END_V);
    long fsize = ftell(f);
    fseek(f, 0, SEEK_SET_V);
    if (fsize < 0) { fclose(f); return null; }
    char* buf = (char*)l.arena.alloc((usz)fsize + 1, 1);
    if (buf == null) { fclose(f); return null; }
    usz got = fread((void*)buf, 1, (usz)fsize, f);
    fclose(f);
    buf[got] = 0;
    *out_len = got;
    l.files_read = l.files_read + 1;
    if (l.smap != null) { l.smap.add_file(path, buf, got); }
    return buf;
}

fn Mod* Loader.find_module(Loader* l, uint name_id)
{
    for (usz i = 0; i < l.module_count; i++)
    {
        if (l.modules[i].name_id == name_id) { return l.modules[i]; }
    }
    return null;
}

fn Mod* Loader.new_module(Loader* l, uint name_id, char* path)
{
    if (l.module_count >= MAX_MODULES) { return null; }
    Mod* m = (Mod*)l.arena.alloc(Mod::size, 8);
    if (m == null) { return null; }
    m.init(name_id, path);
    m.load_order = (int)l.module_count;
    l.modules[l.module_count] = m;
    l.module_count = l.module_count + 1;
    return m;
}

// Resolve a dotted module name to an on-disk file, trying each layout.
fn char* Loader.locate(Loader* l, char* dotted, usz dlen)
{
    for (usz r = 0; r < l.root_count; r++)
    {
        char* buf = (char*)l.arena.alloc(PATH_MAX_LEN, 1);
        if (buf == null) { return null; }

        build_path(buf, PATH_MAX_LEN, l.roots[r], dotted, dlen, ".pie", true);
        if (file_exists(buf)) { return buf; }

        build_path(buf, PATH_MAX_LEN, l.roots[r], dotted, dlen, "/mod.pie", true);
        if (file_exists(buf)) { return buf; }

        build_path_lastseg(buf, PATH_MAX_LEN, l.roots[r], dotted, dlen);
        if (file_exists(buf)) { return buf; }

        build_path(buf, PATH_MAX_LEN, l.roots[r], dotted, dlen, ".pie", false);
        if (file_exists(buf)) { return buf; }
    }
    return null;
}

fn bool Loader.is_loading(Loader* l, uint name_id)
{
    for (usz i = 0; i < l.loading_depth; i++)
    {
        if (l.loading[i] == name_id) { return true; }
    }
    return false;
}

// Load (or return cached) a module by interned dotted name.
fn Mod* Loader.load(Loader* l, uint name_id, int line, int col, char* requester)
{
    if (name_id == 0) { return null; }

    Mod* existing = l.find_module(name_id);
    if (existing != null)
    {
        if (existing.state == pfront_core::ModState.MOD_LOADING)
        {
            l.diags.error(pfront_core::Phase.PH_MODULE, 2001, line, col,
                          "circular module dependency", requester);
            return existing;
        }
        return existing;
    }

    if (l.is_loading(name_id))
    {
        l.diags.error(pfront_core::Phase.PH_MODULE, 2001, line, col,
                      "circular module dependency", requester);
        return null;
    }

    char* dotted = l.interner.text(name_id);
    usz   dlen   = l.interner.text_len(name_id);
    char* path   = l.locate(dotted, dlen);
    if (path == null)
    {
        l.diags.error_hint(pfront_core::Phase.PH_MODULE, 2002, line, col,
                           "cannot find module for this import",
                           "checked <root>/a/b/c.pie, /mod.pie, /c.pie and a.b.c.pie",
                           requester);
        return null;
    }

    Mod* m = l.new_module(name_id, path);
    if (m == null) { return null; }
    m.state = pfront_core::ModState.MOD_LOADING;
    if (l.loading_depth < 64)
    {
        l.loading[l.loading_depth] = name_id;
        l.loading_depth = l.loading_depth + 1;
    }

    usz src_len = 0;
    char* src = l.read_file(path, &src_len);
    if (src == null)
    {
        l.diags.error(pfront_core::Phase.PH_MODULE, 2003, line, col,
                      "module file exists but could not be read", path);
        m.state = pfront_core::ModState.MOD_FAILED;
        if (l.loading_depth > 0) { l.loading_depth = l.loading_depth - 1; }
        return m;
    }
    m.source = src;
    m.source_len = src_len;

    pfront_lex::Lexer* lx = (pfront_lex::Lexer*)malloc(pfront_lex::Lexer::size);
    if (lx == null) { m.state = pfront_core::ModState.MOD_FAILED; return m; }
    lx.init(src, src_len);

    pfront_parse::Parser* ps = (pfront_parse::Parser*)malloc(pfront_parse::Parser::size);
    if (ps == null) { free((void*)lx); m.state = pfront_core::ModState.MOD_FAILED; return m; }
    ps.init(lx, l.arena, l.interner, l.diags, m, path);
    Node* ast = ps.parse_program();
    m.ast = ast;

    // Surface lexer diagnostics through the same bag.
    int ld = lx.get_diag_count();
    for (int i = 0; i < ld; i++)
    {
        pfront_lex::Diagnostic d = lx.get_diag(i);
        l.diags.error(pfront_core::Phase.PH_LEX, 2010, d.line, d.col, d.msg, path);
    }

    free((void*)ps);
    free((void*)lx);

    m.state = pfront_core::ModState.MOD_PARSED;
    if (l.loading_depth > 0) { l.loading_depth = l.loading_depth - 1; }

    // Recursively load whatever this module imports.
    l.load_imports_of(m);
    return m;
}

fn void Loader.load_imports_of(Loader* l, Mod* m)
{
    if (m == null || m.ast == null) { return; }
    l.walk_imports(m, m.ast, 0);
}

// Search an AST tree for an inline `mod` node with the given name_id.
// Used by the loader as a fallback when a `use` target is not found on disk.
// (Ported from arena/ab4be01a-pridec e215ebe.)
// Find an inline `mod` by name anywhere in `root`, without needing a Loader.
// Used at resolve time as a last resort: a `mod` written in this file is in
// scope for the whole file even when a same-named function shadows its alias.
fn Node* find_inline_mod_in(Node* root, uint name_id, int depth)
{
    if (root == null || depth > 32) { return null; }
    if (root.kind == Nk.N_MODULE && root.name_id == name_id) { return root; }
    for (usz i = 0; i < root.child_count; i++)
    {
        Node* found = find_inline_mod_in(root.children[i], name_id, depth + 1);
        if (found != null) { return found; }
    }
    return null;
}

fn Node* Loader.find_inline_mod(Loader* l, Node* root, uint name_id)
{
    if (root == null) { return null; }
    if (root.kind == Nk.N_MODULE && root.name_id == name_id) { return root; }
    for (usz i = 0; i < root.child_count; i++)
    {
        Node* found = l.find_inline_mod(root.children[i], name_id);
        if (found != null) { return found; }
    }
    return null;
}

fn void Loader.walk_imports(Loader* l, Mod* m, Node* n, int depth)
{
    if (n == null || depth > 64) { return; }
    if (n.kind == Nk.N_USE)
    {
        // Try an inline `mod` declared in this module's AST first. Inline
        // mods are not on disk, so the loader can't find them; checking the
        // AST before load() avoids a spurious E2002 for them.
        Node* inline_mod = l.find_inline_mod(m.ast, n.name_id);
        if (inline_mod != null)
        {
            n.resolved = inline_mod;
        }
        else
        {
            Mod* dep = l.load(n.name_id, n.line, n.col, m.path);
            if (dep != null)
            {
                m.add_import(dep);
                n.resolved = dep.ast;
            }
        }
    }
    for (usz i = 0; i < n.child_count; i++)
    {
        l.walk_imports(m, n.children[i], depth + 1);
    }
}

// Load a root file directly by path (the file named on the command line).
// ── Module table accessors ──────────────────────────────────────────────────
// The driver emits an executable for the whole PROGRAM (every loaded module),
// not just the entry file, so it needs to walk the module table without
// depending on the loader's internals.
fn usz Loader.module_total(Loader* l)
{
    if (l == null) return 0;
    return l.module_count;
}

fn PNode* Loader.module_ast_at(Loader* l, usz i)
{
    if (l == null || i >= l.module_count) return null;
    return l.modules[i].ast;
}

fn char* Loader.module_path_at(Loader* l, usz i)
{
    if (l == null || i >= l.module_count) return null;
    return l.modules[i].path;
}

fn Mod* Loader.load_entry(Loader* l, char* path)
{
    usz src_len = 0;
    char* src = l.read_file(path, &src_len);
    if (src == null)
    {
        l.diags.error(pfront_core::Phase.PH_MODULE, 2004, 0, 0,
                      "cannot open input file", path);
        return null;
    }
    uint nid = l.interner.intern(path, cstr_len(path));
    Mod* m = l.new_module(nid, path);
    if (m == null) { return null; }
    m.source = src;
    m.source_len = src_len;
    m.state = pfront_core::ModState.MOD_LOADING;

    pfront_lex::Lexer* lx = (pfront_lex::Lexer*)malloc(pfront_lex::Lexer::size);
    if (lx == null) { return null; }
    lx.init(src, src_len);
    pfront_parse::Parser* ps = (pfront_parse::Parser*)malloc(pfront_parse::Parser::size);
    if (ps == null) { free((void*)lx); return null; }
    ps.init(lx, l.arena, l.interner, l.diags, m, path);
    m.ast = ps.parse_program();

    int ld = lx.get_diag_count();
    for (int i = 0; i < ld; i++)
    {
        pfront_lex::Diagnostic d = lx.get_diag(i);
        l.diags.error(pfront_core::Phase.PH_LEX, 2010, d.line, d.col, d.msg, path);
    }
    free((void*)ps);
    free((void*)lx);
    m.state = pfront_core::ModState.MOD_PARSED;

    // Implicit prelude: inject a synthetic glob-import of `prelude` at the end
    // of every module's top-level form list BEFORE we walk imports, so the
    // module loader sees it and resolves it along with user-declared imports.
    // Skip when the module being loaded IS prelude (avoid a circular import).
    // We identify prelude by the source path ending in "/prelude.pie" or
    // being exactly "prelude.pie", because `m.name_id` at this point is the
    // interned FILE PATH (the dotted module name is assigned later when we
    // encounter the `mod …;` decl inside).
    {
        bool is_prelude = false;
        if (path != null)
        {
            usz pl = 0; while (path[pl] != 0) pl = pl + 1;
            // path ends with "/prelude.pie" or == "prelude.pie"
            char* suf = (char*)"prelude.pie"; usz sl = 11;
            if (pl >= sl)
            {
                bool ok = true;
                for (usz i = 0; i < sl; i++)
                { if (path[pl - sl + i] != suf[i]) { ok = false; break; } }
                if (ok && (pl == sl || path[pl - sl - 1] == '/')) { is_prelude = true; }
            }
        }
        if (!is_prelude)
        {
            uint prelude_id = l.interner.intern((char*)"prelude", 7);
            PNode* use_prelude = l.arena.node(pfront_core::NodeKind.N_USE, 0, 0);
            use_prelude.name_id = prelude_id;
            use_prelude.flags = pfront_core::NF_GLOB; // glob import (prelude::*)
            l.arena.add_child(m.ast, use_prelude);
        }
    }

    l.load_imports_of(m);
    return m;
}

// ── Resolver ────────────────────────────────────────────────────────────────
struct Resolver
{
    Arena*                 arena;
    pfront_core::Interner* interner;
    pfront_core::DiagBag*  diags;
    Loader*                loader;

    pfront_core::Scope*    scopes;      // current scope (linked via .parent)
    pfront_core::Scope*[MAX_SCOPES] pool;
    usz                    pool_used;

    Mod*                   cur_module;
    char*                  cur_file;
    Node*                  cur_fn;
    // The type ALIAS currently being resolved, so its right-hand side
    // cannot resolve to the alias itself. See resolve_path_type.
    Node*                  cur_type_decl;
    int                    loop_depth;
    int                    handler_depth;

    usz                    resolved_count;
    usz                    unresolved_count;
    usz                    builtin_hits;

    /*
     Depth of the resolve_expr / resolve_stmt mutual recursion.

     The PARSER's MAX_DEPTH does not cover this. `a + b + c + ...` is a
     LEFT-associative chain: flat to the parser, which never nests more
     than a couple of levels on it, but a tree 5,000 deep to any walker
     that recurses on children. pfrontc segfaulted on a 5,000-term chain
     with the stack trace alternating resolve_expr / resolve_stmt all the
     way down, having reported no error at all.
    */
    int                    expr_depth;
    bool                   depth_reported;
}

/*
 Hard ceiling on the resolver's recursion.

 Measured at the default 8 MB stack: this walk dies somewhere between
 4,000 and 5,000 levels. 2,000 is comfortably under that and far above
 anything real -- the standard library's deepest expression is 401 levels
 and the torture-scale test file reaches 800.

 Hitting it is reported once, as an error, and the subtree is left
 unresolved rather than crashing the process.
*/
const int MAX_EXPR_DEPTH = 2000;

fn bool Resolver.init(Resolver* r, Arena* a, pfront_core::Interner* it,
                      pfront_core::DiagBag* d, Loader* l)
{
    r.arena = a;
    r.interner = it;
    r.diags = d;
    r.loader = l;
    r.scopes = null;
    r.pool_used = 0;
    r.cur_module = null;
    r.cur_file = null;
    r.cur_fn = null;
    r.cur_type_decl = null;
    r.loop_depth = 0;
    r.expr_depth = 0;
    r.depth_reported = false;
    r.handler_depth = 0;
    r.resolved_count = 0;
    r.unresolved_count = 0;
    r.builtin_hits = 0;
    return true;
}

fn void Resolver.push_scope(Resolver* r, Node* owner)
{
    pfront_core::Scope* s = (pfront_core::Scope*)r.arena.alloc(pfront_core::Scope::size, 8);
    if (s == null) { return; }
    s.init(r.scopes, owner);
    r.scopes = s;
}

fn void Resolver.pop_scope(Resolver* r)
{
    if (r.scopes != null) { r.scopes = r.scopes.parent; }
}

fn Node* Resolver.iface_method_named(Resolver* r, uint name_id)
{
    for (usz i = 0; i < g_iface_nfns; i++) { if (g_iface_fns[i].name_id == name_id) { return g_iface_fns[i]; } }
    return null;
}
fn Sym* Resolver.declare(Resolver* r, uint name_id, pfront_core::SymKind k,
                         int ns, Node* decl, bool is_pub)
{
    if (name_id == 0) { return null; }
    Sym* s = (Sym*)r.arena.alloc(Sym::size, 8);
    if (s == null) { return null; }
    s.name_id = name_id;
    s.kind = k;
    s.ns = ns;
    s.decl = decl;
    s.owner = r.cur_module;
    s.next = null;
    s.is_pub = is_pub;
    s.used = false;
    s.depth = 0;
    if (r.scopes != null)
    {
        Sym* prev = r.scopes.lookup_local(name_id, ns);
        if (prev != null && prev.decl != decl)
        {
            // Function clauses and overloads legitimately repeat a name; only
            // flag genuinely conflicting value bindings in the same scope.
            // A source definition of a name the compiler pre-declares
            // (`type byte = u8` in the prelude over the builtin `byte`) is
            // the intended override, not a shadowing accident. Before this
            // every compile printed two W3010s from stdlib/prelude.pie.
            // The compiler also PRE-DECLARES six effects (IO, Alloc, Panic,
            // Unsafe, Div, State) so that `! [IO]` resolves before any `effect`
            // block is seen. A user `effect IO` is then the intended override of
            // the stub, exactly like `type byte = u8` over the builtin `byte` --
            // but the exemption listed only builtin TYPES and FNS, so declaring
            // the standard `IO` effect produced
            //   W3010 "this binding shadows an earlier one in the same scope"
            // on a scope that contains nothing but the new declaration. Any
            // fixture declaring IO, or the stdlib itself, got that warning for
            // doing the ordinary thing.
            bool over_builtin = prev.kind == pfront_core::SymKind.SYM_BUILTIN_TYPE
                             || prev.kind == pfront_core::SymKind.SYM_BUILTIN_FN
                             || (prev.kind == pfront_core::SymKind.SYM_EFFECT && prev.decl == null);
            /*
             A `pgen`/rewrite reaches its own type parameters through two
             declarations of the SAME node: the block declares them for the
             signature, then each rule's scope declares them again so the rule
             body sees them. Neither declaration is a shadowing accident --
             there is one `T`, written once, and the reader has no second
             binding to look for. Any symbol re-declared from the same
             declaration is that rewrite, not a conflict.
            */
            if (prev.kind == k && prev.decl != null && prev.decl == decl) { over_builtin = true; }
            if (k != pfront_core::SymKind.SYM_FN && prev.kind != pfront_core::SymKind.SYM_FN && !over_builtin)
            {
                /*
                 Repeating a name in ONE pattern (`| (a, a) ->`) is not shadowing:
                 both binders are simultaneous, so the second makes the first
                 unreadable and the pattern is ambiguous. That is a duplicate
                 binding, and saying "shadows an earlier one" sends the reader to
                 look for two scopes that do not exist. Distinguish by position
                 on the same line and the same pattern container.
                */
                bool same_pattern = decl != null && prev.decl != null
                                 && decl.kind == Nk.N_PAT_IDENT
                                 && prev.decl.kind == Nk.N_PAT_IDENT
                                 && decl.line == prev.decl.line
                                 && decl.parent != null && decl.parent == prev.decl.parent;
                r.diags.warn(pfront_core::Phase.PH_RESOLVE, 3010,
                             decl == null ? 0 : decl.line,
                             decl == null ? 0 : decl.col,
                             same_pattern ? "duplicate binding in one pattern"
                                          : "this binding shadows an earlier one in the same scope",
                             r.cur_file);
            }
        }
        r.scopes.insert(s);
    }
    if (decl != null)
    {
        decl.sym = s;
        decl.flags = decl.flags | pfront_core::NF_RESOLVED;
    }
    return s;
}

// ── Builtins ────────────────────────────────────────────────────────────────
// Primitive type names and intrinsic functions are pre-declared in the root
// scope so `i64`, `bool`, `printf` etc. resolve without a prelude file.
fn void Resolver.install_builtins(Resolver* r)
{
    char*[27] tynames = {
        "i8", "i16", "i32", "i64", "i128",
        "u8", "u16", "u32", "u64", "u128",
        "f32", "f64", "bool", "char", "str",
        "usz", "isz", "unit", "never", "void",
        "byte", "rune", "ptr", "any",
        // `null` is a TYPE as well as a literal: the singleton set holding
        // only the null pointer. Semantic subtyping needs it by name —
        // spec §13.1's canonical example is `T ∩ ¬null`, and without this
        // the resolver rejected it as an unknown type name even once the
        // parser accepted it.
        "null",
        // Compile-time values of the MSP stage, spec §16: a `rewrite` block
        // has type Rewrite, a `rule` declaration type Rule. Neither exists
        // at runtime, but `let r : Rewrite = rewrite ...` -- the spec's
        // own example -- must not fail with "unknown type name".
        "Rewrite", "Rule"
    };
    for (usz i = 0; i < 27; i++)
    {
        uint id = r.interner.intern(tynames[i], cstr_len(tynames[i]));
        r.declare(id, pfront_core::SymKind.SYM_BUILTIN_TYPE, pfront_core::NS_TYPE, null, true);
    }
    char*[10] fnnames = {
        "printf", "malloc", "free", "memcpy", "memset",
        "len", "cap", "panic", "print", "println"
    };
    for (usz i = 0; i < 10; i++)
    {
        uint id = r.interner.intern(fnnames[i], cstr_len(fnnames[i]));
        r.declare(id, pfront_core::SymKind.SYM_BUILTIN_FN, pfront_core::NS_VALUE, null, true);
    }
    char*[6] effnames = { "IO", "Alloc", "Panic", "Unsafe", "Div", "State" };
    for (usz i = 0; i < 6; i++)
    {
        uint id = r.interner.intern(effnames[i], cstr_len(effnames[i]));
        r.declare(id, pfront_core::SymKind.SYM_EFFECT, pfront_core::NS_TYPE, null, true);
    }
}

// ── Pass 1: hoist declarations into scope (so order does not matter) ────────
fn void Resolver.hoist_decls(Resolver* r, Node* container)
{
    if (container == null) { return; }
    for (usz i = 0; i < container.child_count; i++)
    {
        Node* d = container.children[i];
        if (d == null) { continue; }
        r.hoist_one(d);
    }
}

fn void Resolver.hoist_one(Resolver* r, Node* d)
{
    bool pub = (d.flags & pfront_core::NF_PUB) != 0;
    switch (d.kind)
    {
        case N_DECL_FN:
        case N_DECL_EXTERN_FN:
            r.declare(d.name_id, pfront_core::SymKind.SYM_FN, pfront_core::NS_VALUE, d, pub);
        case N_DECL_STRUCT:
        case N_DECL_UNION:
            r.declare(d.name_id, pfront_core::SymKind.SYM_TYPE, pfront_core::NS_TYPE, d, pub);
        case N_DECL_ENUM:
        {
            r.declare(d.name_id, pfront_core::SymKind.SYM_TYPE, pfront_core::NS_TYPE, d, pub);
            // Variants live in the value namespace so `Some(x)` resolves.
            for (usz i = 0; i < d.child_count; i++)
            {
                Node* v = d.children[i];
                if (v != null && v.kind == Nk.N_DECL_VARIANT)
                {
                    r.declare(v.name_id, pfront_core::SymKind.SYM_VARIANT,
                              pfront_core::NS_VALUE, v, pub);
                }
            }
        }
        case N_DECL_TYPE:
            r.declare(d.name_id, pfront_core::SymKind.SYM_TYPE, pfront_core::NS_TYPE, d, pub);
        case N_DECL_NEWTYPE:
        {
            /*
             A newtype is BOTH a type and a value constructor: `Meters(n)` builds
             one and `Meters(d)` in a pattern takes one apart (the two directions
             the conformance fixtures and docs/pride/AI_BRIEF.md use). Declaring
             only the type made `Meters(n)` resolve to a type in value position --
             "this value is called but is not a function" -- and made the
             destructuring pattern "unresolved name". The cast form `n as Meters`
             already worked, because that reads the TYPE namespace.
            */
            r.declare(d.name_id, pfront_core::SymKind.SYM_TYPE, pfront_core::NS_TYPE, d, pub);
            r.declare(d.name_id, pfront_core::SymKind.SYM_TYPE, pfront_core::NS_VALUE, d, pub);
        }
        case N_DECL_EFFECT:
        {
            r.declare(d.name_id, pfront_core::SymKind.SYM_EFFECT, pfront_core::NS_TYPE, d, pub);
            for (usz i = 0; i < d.child_count; i++)
            {
                Node* op = d.children[i];
                if (op != null && op.kind == Nk.N_DECL_EFFECT_OP)
                {
                    r.declare(op.name_id, pfront_core::SymKind.SYM_EFFECT_OP,
                              pfront_core::NS_VALUE, op, pub);
                }
            }
        }
        case N_DECL_INTERFACE:
        {
            r.declare(d.name_id, pfront_core::SymKind.SYM_INTERFACE, pfront_core::NS_TYPE, d, pub);
            // the interface's methods can be called as `m(x, ..)` as well as `x.m(..)`; remember them for the fallback
            for (usz i = 0; i < d.child_count; i++)
            {
                Node* m = d.children[i];
                if (m != null && m.kind == Nk.N_DECL_FN && m.name_id != 0 && g_iface_nfns < MAX_IFACE_FNS)
                { g_iface_fns[g_iface_nfns] = m; g_iface_nfns = g_iface_nfns + 1; }
            }
        }
        case N_DECL_CONST:
        case N_DECL_STATIC:
            r.declare(d.name_id, pfront_core::SymKind.SYM_VALUE, pfront_core::NS_VALUE, d, pub);
        case N_DECL_LET:
        {
            if (d.name_id != 0)
            {
                r.declare(d.name_id, pfront_core::SymKind.SYM_VALUE, pfront_core::NS_VALUE, d, pub);
            }
        }
        case N_MODULE:
        {
            /*
             A `mod NAME` block declares a module: its functions are reachable as
             `NAME::fn(...)`. Recursing into the body alone put the functions in
             scope but never bound `NAME`, so the qualified call failed to resolve
             -- "unresolved name" on the module head -- for every in-file module.
             The symbol carries the module NODE as its decl and the current
             container as its owner, which is the shape `resolve_path_value` looks
             for (SYM_MODULE + owner.find_export).
            */
            /*
             Bind the module name in the CONTAINER's scope, not in the module's
             own -- and AFTER recursing, because `hoist_decls` runs in the
             module's scope and would otherwise overwrite the alias with the
             module's own view of itself. Before this, `a` was visible only
             inside `mod a`, so a sibling's `a::f(x)` was still unresolved.
            */
            r.hoist_decls(d);
            if (d.name_id != 0)
            {
                /*
                 `owner` stays null ON PURPOSE. try_resolve_qualified_call has
                 two module branches: an owner-carrying alias goes through
                 `Mod*.find_export`, and a NULL-owner alias is the INLINE `mod`
                 case whose members are looked up in the AST it carries as
                 `decl`. An in-file `mod` is the second kind -- it has no Mod* --
                 so setting an owner here sent every `a::f(x)` down the first
                 branch, where find_export had nothing to search.
                */
                r.declare(d.name_id, pfront_core::SymKind.SYM_MODULE,
                          pfront_core::NS_TYPE, d, pub);
            }
        }
        default:
            break;
    }
}

// ── Import binding: pull a dependency's exports into this scope ─────────────
fn void Resolver.bind_imports(Resolver* r, Node* container)
{
    if (container == null) { return; }
    for (usz i = 0; i < container.child_count; i++)
    {
        Node* n = container.children[i];
        if (n == null) { continue; }
        if (n.kind == Nk.N_USE) { r.bind_one_import(n); }
        else if (n.kind == Nk.N_MODULE) { r.bind_imports(n); }
    }
}

fn void Resolver.bind_one_import(Resolver* r, Node* use_node)
{
    Mod* dep = r.loader.find_module(use_node.name_id);
    if (dep == null || dep.ast == null)
    {
        // INLINE-MOD FALLBACK. walk_imports may have resolved this `use` to
        // an inline `mod` declared in the same AST (not on disk). Bind the
        // alias as a module symbol and bring the mod's declarations into
        // scope. The alias lands in NS_TYPE, where try_resolve_qualified_call's
        // alias path looks for SYM_MODULE candidates.
        // (Ported from arena/ab4be01a-pridec e215ebe, adapted to this line's
        // NS_TYPE alias lookup.)
        Node* inline_mod = null;
        if (use_node.resolved != null && use_node.resolved.kind == Nk.N_MODULE)
        {
            inline_mod = use_node.resolved;
        }
        if (inline_mod != null)
        {
            for (usz i = 0; i < inline_mod.child_count; i++)
            {
                Node* d = inline_mod.children[i];
                if (d == null || !pfront_core::is_decl(d.kind) || d.name_id == 0) { continue; }
                int ns = pfront_core::NS_VALUE;
                pfront_core::SymKind k = pfront_core::SymKind.SYM_VALUE;
                if (d.kind == Nk.N_DECL_FN || d.kind == Nk.N_DECL_EXTERN_FN)
                {
                    k = pfront_core::SymKind.SYM_FN;
                }
                else
                {
                    k = pfront_core::SymKind.SYM_TYPE;
                    ns = pfront_core::NS_TYPE;
                }
                Sym* s = (Sym*)r.arena.alloc(Sym::size, 8);
                if (s == null) { continue; }
                s.name_id = d.name_id;
                s.kind = k;
                s.ns = ns;
                s.decl = d;
                s.owner = null;
                s.next = null;
                s.is_pub = true;
                s.used = false;
                if (r.scopes != null) { r.scopes.insert(s); }
            }
            if (!(use_node.flags & pfront_core::NF_GLOB))
            {
                uint bind_name = use_node.p.aux != 0 ? (uint)use_node.p.aux : use_node.name_id;
                Sym* ms = (Sym*)r.arena.alloc(Sym::size, 8);
                if (ms != null)
                {
                    ms.name_id = bind_name;
                    ms.kind = pfront_core::SymKind.SYM_MODULE;
                    ms.ns = pfront_core::NS_TYPE;
                    ms.decl = inline_mod;
                    ms.owner = null;
                    ms.next = null;
                    ms.is_pub = false;
                    ms.used = false;
                    if (r.scopes != null) { r.scopes.insert(ms); }
                }
                use_node.flags = use_node.flags | pfront_core::NF_RESOLVED;
            }
            return;
        }
        // HARD ERROR. The old front end silently swallowed this and exited 0,
        // which is what let 253 broken stdlib modules look healthy.
        char* nm = r.interner.text(use_node.name_id);
        r.diags.error_hint(pfront_core::Phase.PH_RESOLVE, 3001,
                           use_node.line, use_node.col,
                           "unresolved import: this module could not be loaded",
                           "check the module name and that the file exists on the search path",
                           r.cur_file);
        return;
    }

    bool is_glob = (use_node.flags & pfront_core::NF_GLOB) != 0;
    bool has_items = false;
    for (usz i = 0; i < use_node.child_count; i++)
    {
        if (use_node.children[i] != null && use_node.children[i].kind == Nk.N_USE_ITEM)
        {
            has_items = true;
        }
    }

    if (has_items)
    {
        for (usz i = 0; i < use_node.child_count; i++)
        {
            Node* item = use_node.children[i];
            if (item == null || item.kind != Nk.N_USE_ITEM) { continue; }
            bool found = false;
            for (int ns = 0; ns < pfront_core::NS_COUNT; ns++)
            {
                Sym* s = dep.find_export(item.name_id, ns);
                if (s != null)
                {
                    uint bind_as = item.p.aux != 0 ? (uint)item.p.aux : item.name_id;
                    r.rebind(bind_as, s);
                    item.resolved = s.decl;
                    found = true;
                }
            }
            if (!found)
            {
                r.diags.error(pfront_core::Phase.PH_RESOLVE, 3002, item.line, item.col,
                              "this name is not exported by the imported module", r.cur_file);
            }
        }
        return;
    }

    // Glob or plain module import: bring every export into scope. A plain
    // `use a.b` also makes `b.name` work via the module symbol.
    for (usz b = 0; b < pfront_core::MOD_EXPORT_BUCKETS; b++)
    {
        Sym* cur = dep.exports[b];
        while (cur != null)
        {
            r.rebind(cur.name_id, cur);
            cur = cur.next;
        }
    }
    if (!is_glob)
    {
        // Bind the last path segment as a module alias for qualified access.
        Node* path = use_node.child(0);
        if (path != null && path.child_count > 0)
        {
            Node* last = path.children[path.child_count - 1];
            uint bind_name = use_node.p.aux != 0 ? (uint)use_node.p.aux : last.name_id;
            Sym* ms = (Sym*)r.arena.alloc(Sym::size, 8);
            if (ms != null)
            {
                ms.name_id = bind_name;
                ms.kind = pfront_core::SymKind.SYM_MODULE;
                ms.ns = pfront_core::NS_TYPE;
                ms.decl = dep.ast;
                ms.owner = dep;
                ms.next = null;
                ms.is_pub = false;
                ms.used = false;
                if (r.scopes != null) { r.scopes.insert(ms); }
            }
        }
    }
}

// Insert an existing symbol under a (possibly different) name in this scope.
fn void Resolver.rebind(Resolver* r, uint name_id, Sym* src)
{
    if (r.scopes == null || src == null || name_id == 0) { return; }
    Sym* s = (Sym*)r.arena.alloc(Sym::size, 8);
    if (s == null) { return; }
    s.name_id = name_id;
    s.kind = src.kind;
    s.ns = src.ns;
    s.decl = src.decl;
    s.owner = src.owner;
    s.next = null;
    s.is_pub = false;
    s.used = false;
    r.scopes.insert(s);
}

// ── Export collection ───────────────────────────────────────────────────────
fn void Resolver.collect_exports(Resolver* r, Mod* m)
{
    if (m == null || m.ast == null) { return; }
    r.collect_exports_from(m, m.ast, 0);
}

fn void Resolver.collect_exports_from(Resolver* r, Mod* m, Node* n, int depth)
{
    if (n == null || depth > 32) { return; }
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* d = n.children[i];
        if (d == null) { continue; }
        if (d.kind == Nk.N_MODULE) { r.collect_exports_from(m, d, depth + 1); continue; }
        if (!pfront_core::is_decl(d.kind)) { continue; }
        // Pride treats module-level declarations as exported unless the file
        // marks otherwise; `pub` is honoured when present.
        int ns = pfront_core::NS_VALUE;
        pfront_core::SymKind k = pfront_core::SymKind.SYM_VALUE;
        switch (d.kind)
        {
            case N_DECL_FN:
            case N_DECL_EXTERN_FN:
                k = pfront_core::SymKind.SYM_FN; ns = pfront_core::NS_VALUE;
            case N_DECL_STRUCT:
            case N_DECL_UNION:
            case N_DECL_TYPE:
            case N_DECL_NEWTYPE:
                k = pfront_core::SymKind.SYM_TYPE; ns = pfront_core::NS_TYPE;
            case N_DECL_ENUM:
                k = pfront_core::SymKind.SYM_TYPE; ns = pfront_core::NS_TYPE;
            case N_DECL_EFFECT:
                k = pfront_core::SymKind.SYM_EFFECT; ns = pfront_core::NS_TYPE;
            case N_DECL_INTERFACE:
                k = pfront_core::SymKind.SYM_INTERFACE; ns = pfront_core::NS_TYPE;
            case N_DECL_CONST:
            case N_DECL_STATIC:
            case N_DECL_LET:
                k = pfront_core::SymKind.SYM_VALUE; ns = pfront_core::NS_VALUE;
            default:
                continue;
        }
        if (d.name_id == 0) { continue; }
        Sym* s = (Sym*)r.arena.alloc(Sym::size, 8);
        if (s == null) { continue; }
        s.name_id = d.name_id;
        s.kind = k;
        s.ns = ns;
        s.decl = d;
        s.owner = m;
        s.next = null;
        s.is_pub = true;
        s.used = false;
        m.add_export(s);

        // Enum variants and effect ops are exported alongside their parent.
        if (d.kind == Nk.N_DECL_ENUM)
        {
            for (usz j = 0; j < d.child_count; j++)
            {
                Node* v = d.children[j];
                if (v == null || v.kind != Nk.N_DECL_VARIANT || v.name_id == 0) { continue; }
                Sym* vs = (Sym*)r.arena.alloc(Sym::size, 8);
                if (vs == null) { continue; }
                vs.name_id = v.name_id;
                vs.kind = pfront_core::SymKind.SYM_VARIANT;
                vs.ns = pfront_core::NS_VALUE;
                vs.decl = v;
                vs.owner = m;
                vs.next = null;
                vs.is_pub = true;
                vs.used = false;
                m.add_export(vs);
            }
        }
        if (d.kind == Nk.N_DECL_EFFECT)
        {
            for (usz j = 0; j < d.child_count; j++)
            {
                Node* op = d.children[j];
                if (op == null || op.kind != Nk.N_DECL_EFFECT_OP || op.name_id == 0) { continue; }
                Sym* os = (Sym*)r.arena.alloc(Sym::size, 8);
                if (os == null) { continue; }
                os.name_id = op.name_id;
                os.kind = pfront_core::SymKind.SYM_EFFECT_OP;
                os.ns = pfront_core::NS_VALUE;
                os.decl = op;
                os.owner = m;
                os.next = null;
                os.is_pub = true;
                os.used = false;
                m.add_export(os);
            }
        }
    }
}

// ── Pattern binding ─────────────────────────────────────────────────────────
fn void Resolver.bind_pattern(Resolver* r, Node* pat)
{
    if (pat == null) { return; }
    switch (pat.kind)
    {
        case N_PAT_IDENT:
        {
            // A bare uppercase name is ambiguous between a nullary enum
            // variant and a binder; the parser tagged it PAT_MAYBE_VARIANT
            // and left the decision to us, because only scope knows.
            //
            // Look the name up as a variant FIRST. If it is one, restore the
            // refutable-pattern reading. If it is not, fall through and bind
            // it — which is what makes `| (a, b, c, M, N, K) ->` work.
            if (pat.p.aux == pfront_parse::PAT_MAYBE_VARIANT)
            {
                Sym* v = r.scopes == null
                       ? null
                       : r.scopes.lookup(pat.name_id, pfront_core::NS_VALUE);
                // A newtype names a value constructor too, and `| Meters(d) -> d`
                // takes one apart. Treat it exactly like a variant pattern: the
                // subpattern binds the representation.
                bool is_variant = v != null && v.decl != null
                               && (v.decl.kind == Nk.N_DECL_VARIANT || v.decl.kind == Nk.N_DECL_NEWTYPE);
                if (!is_variant)
                {
                    Sym* tv = r.scopes == null
                            ? null
                            : r.scopes.lookup(pat.name_id, pfront_core::NS_TYPE);
                    is_variant = tv != null && tv.decl != null
                              && tv.decl.kind == Nk.N_DECL_VARIANT;
                }
                if (is_variant)
                {
                    pat.kind = Nk.N_PAT_VARIANT;
                    pat.flags = pat.flags | pfront_core::NF_REFUTABLE;
                    Node* path = pat.child(0);
                    if (path != null) { r.resolve_path_value(path, pat); }
                    return;
                }
                // Binder after all: the path child was only the variant
                // reading, so drop it rather than leave a stray unresolved
                // module-path hanging off a binding.
                pat.child_count = 0;
            }
            r.declare(pat.name_id, pfront_core::SymKind.SYM_VALUE,
                      pfront_core::NS_VALUE, pat, false);
            if (pat.type_ann != null) { r.resolve_type(pat.type_ann); }
        }
        case N_PAT_VARIANT:
        {
            // First child is the path naming the variant; the rest are subpatterns.
            Node* path = pat.child(0);
            if (path != null) { r.resolve_path_value(path, pat); }
            for (usz i = 1; i < pat.child_count; i++) { r.bind_pattern(pat.children[i]); }
        }
        case N_PAT_STRUCT:
        {
            /*
             Two spellings, and the field list does not start at the same
             index in both:

                 Point { x, y }   child 0 is the PATH, fields from 1
                 { x, y }         no path, fields from 0

             The anonymous form is what spec §8 uses for every example
             (the type is already known from the scrutinee). Assuming a
             path meant the first field was skipped as if it were one, so
             its binder was never declared and every use in the arm body
             came out unresolved.
            */
            usz first = 0;
            Node* path = pat.child(0);
            if (path != null && path.kind != Nk.N_PAT_FIELD
                && path.kind != Nk.N_PAT_REST)
            {
                r.resolve_path_type(path, pat);
                first = 1;
            }
            for (usz i = first; i < pat.child_count; i++)
            {
                Node* f = pat.children[i];
                if (f == null) { continue; }
                if (f.kind == Nk.N_PAT_FIELD) { r.bind_pattern(f.child(0)); }
                else { r.bind_pattern(f); }
            }
        }
        case N_PAT_LITERAL:
        {
            for (usz i = 0; i < pat.child_count; i++) { r.resolve_expr(pat.children[i]); }
        }
        default:
        {
            for (usz i = 0; i < pat.child_count; i++) { r.bind_pattern(pat.children[i]); }
            if (pat.type_ann != null) { r.resolve_type(pat.type_ann); }
        }
    }
}

// ── Type resolution ─────────────────────────────────────────────────────────
fn void Resolver.resolve_type(Resolver* r, Node* t)
{
    if (t == null) { return; }
    switch (t.kind)
    {
        case N_TY_NAME:
        {
            if (t.name_id == 0) { break; }
            Sym* s = r.scopes == null ? null : r.scopes.lookup(t.name_id, pfront_core::NS_TYPE);
            if (s != null)
            {
                t.resolved = s.decl;
                t.sym = s;
                s.used = true;
                t.flags = t.flags | pfront_core::NF_RESOLVED;
                r.resolved_count = r.resolved_count + 1;
                if (s.kind == pfront_core::SymKind.SYM_BUILTIN_TYPE)
                {
                    r.builtin_hits = r.builtin_hits + 1;
                }
            }
            else
            {
                r.unresolved_count = r.unresolved_count + 1;
                r.diags.error_hint(pfront_core::Phase.PH_RESOLVE, 3003, t.line, t.col,
                                   "unknown type name",
                                   "declare it, or import the module that defines it",
                                   r.cur_file);
            }
        }
        case N_TY_ANYTYPE:
        {
            // §11.9: parse_fn_decl absorbs anytype in a signature into a
            // fresh type parameter, so a marker that still exists here sat in
            // a non-parameter position (a let annotation, a struct field, a
            // fn return outside the two fn forms). Refuse it here, not in
            // lowering: the position, not the type, is the mistake.
            r.unresolved_count = r.unresolved_count + 1;
            r.diags.error_hint(pfront_core::Phase.PH_RESOLVE, 3011, t.line, t.col,
                               "anytype is only valid as a function parameter type",
                               "write the record shape { x : i64, ... } here, or move anytype into a fn signature",
                               r.cur_file);
            break;
        }
        case N_TY_PATH:
            r.resolve_path_type(t, t);
        case N_TY_EFFECT_ROW:
        {
            for (usz i = 0; i < t.child_count; i++)
            {
                Node* e = t.children[i];
                if (e == null || e.kind != Nk.N_TY_EFFECT_ELEM) { continue; }
                if (e.p.aux == 1) { continue; }   // open-row tail variable
                Sym* s = r.scopes == null ? null : r.scopes.lookup(e.name_id, pfront_core::NS_TYPE);
                if (s != null) { e.resolved = s.decl; e.sym = s; s.used = true; }
            }
        }
        case N_TY_FORALL:
        case N_TY_EXISTS:
        {
            /*
             A quantifier BINDS its type variables over the body, so the
             body must be resolved in a scope where they exist. Falling
             through to the generic recursion below resolved the body in
             the enclosing scope, and `∀ A . A -> A` reported `A` as an
             unknown type name — twice.
            */
            r.push_scope(t);
            for (usz i = 0; i < t.child_count; i++)
            {
                Node* c = t.children[i];
                if (c != null && c.kind == Nk.N_DECL_TYPEPARAM && c.name_id != 0)
                {
                    r.declare(c.name_id, pfront_core::SymKind.SYM_TYPEPARAM,
                              pfront_core::NS_TYPE, c, true);
                }
            }
            for (usz i = 0; i < t.child_count; i++)
            {
                Node* c = t.children[i];
                if (c != null && c.kind != Nk.N_DECL_TYPEPARAM) { r.resolve_type(c); }
            }
            r.pop_scope();
        }
        case N_TY_TYPEOF:
        {
            // The operand is an expression, resolved in the enclosing
            // scope; the type itself is inferred from it later.
            for (usz i = 0; i < t.child_count; i++) { r.resolve_expr(t.children[i]); }
        }
        case N_TY_REFINE:
        {
            // The bound is an ordinary expression (`(> 0)`), resolved in
            // the enclosing scope.
            for (usz i = 0; i < t.child_count; i++) { r.resolve_expr(t.children[i]); }
        }
        case N_TY_ARRAY:
        {
            // children[0] is the element type; every further child is a SIZE
            // EXPRESSION (`alloc [i64; v.cap * 2i64]`, `Tensor<T; d1, d2>`).
            // The default recursion resolved sizes as TYPES, which is a no-op
            // for expressions, so `v` inside a computed size stayed unresolved
            // and lowering refused the whole access path (B09).
            if (t.child_count > 0) { r.resolve_type(t.children[0]); }
            for (usz i = 1; i < t.child_count; i++)
            {
                if (t.children[i] != null) { r.resolve_expr(t.children[i]); }
            }
        }
        case N_TY_STRUCT:
        {
            // §11.9: `{ x : i64, y : i64 }` -- resolve every field's type,
            // then synthesize ONE private nominal struct declaration for the
            // record shape (cached by structural signature, so the same shape
            // written twice is one declaration) and rewrite this node into a
            // plain N_TY_NAME bound to it. Downstream, the parameter is an
            // ordinary struct; only the registry knows it is structural, and
            // the monomorphiser uses that to specialise per call site.
            for (usz i = 0; i < t.child_count; i++)
            {
                Node* f = t.children[i];
                if (f != null && f.type_ann != null) { r.resolve_type(f.type_ann); }
            }
            // structural signature: every field name and its full type shape.
            // Openness is part of the shape: `{ x : i64, .. }` and the closed
            // `{ x : i64 }` are different parameters and never share a decl.
            char[4096] kb; usz kn = 0;
            if ((t.flags & pfront_core::NF_OPENROW) != 0 && kn + 1 < 4000) { kb[kn] = '.'; kn++; kb[kn] = '.'; kn++; }
            // Field order is not part of a row's identity: `{ x, y }` and
            // `{ y, x }` are one shape (the engine's records are sorted by name
            // too). Signature and declaration both take the fields in name-id
            // order, so their arguments line up. Past 256 fields the order is
            // left as written and the row is never shared.
            usz[256] ord;
            usz nord = 0;
            bool ordered = true;
            for (usz i = 0; i < t.child_count; i++)
            {
                if (t.children[i] == null) { continue; }
                if (nord >= 256) { ordered = false; break; }
                usz j = nord;
                while (j > 0 && t.children[ord[j - 1]].name_id > t.children[i].name_id)
                {
                    ord[j] = ord[j - 1];
                    j--;
                }
                ord[j] = i;
                nord++;
            }
            usz total = ordered ? nord : t.child_count;
            for (usz q = 0; q < total && kn < 4000; q++)
            {
                usz ix = ordered ? ord[q] : q;
                Node* f = t.children[ix];
                if (f == null) { continue; }
                char* fnm = r.interner.text(f.name_id);
                for (usz j = 0; fnm != null && fnm[j] != 0 && kn < 4000; j++) { kb[kn] = fnm[j]; kn++; }
                if (kn < 4000) { kb[kn] = ':'; kn++; }
                kn = r.ty_sig(f.type_ann, &kb[0], kn, 4000, 0);
                if (kn < 4000) { kb[kn] = ';'; kn++; }
            }
            kb[kn < 4096 ? kn : 4095] = 0;
            // A signature that reached the buffer cap is incomplete, so two
            // different rows could agree on its prefix. Such a row gets its own
            // declaration and is never shared.
            bool shareable = kn < 3990 && ordered;
            // already synthesized for this shape?
            PNode* decl = null;
            for (usz i = 0; shareable && i < pfront_core::g_anon_n; i++)
            {
                char* en = r.interner.text(pfront_core::g_anon_decl[i].name_id);
                if (en != null && air_text::streq(en, &kb[0])) { decl = pfront_core::g_anon_decl[i]; break; }
            }
            if (decl == null)
            {
                decl = r.arena.node(Nk.N_DECL_STRUCT, t.line, t.col);
                if (decl == null) { break; }
                decl.name_id = r.interner.intern(&kb[0], kn);
                decl.flags = decl.flags | pfront_core::NF_STRUCTURAL;
                decl.flags = decl.flags | (t.flags & pfront_core::NF_OPENROW);
                for (usz q = 0; q < total; q++)
                {
                    usz ix = ordered ? ord[q] : q;
                    Node* f = t.children[ix];
                    if (f == null || f.kind != Nk.N_DECL_FIELD) { continue; }
                    Node* fc = r.arena.node(Nk.N_DECL_FIELD, f.line, f.col);
                    if (fc == null) { continue; }
                    fc.name_id = f.name_id;
                    fc.flags = f.flags;
                    fc.type_ann = f.type_ann;   // type nodes are immutable and shared
                    r.arena.add_child(decl, fc);
                }
                // attach to the file root so every pass sees a real
                // declaration. The module's AST root is the authority here: a
                // parent walk from `t` stops at the N_TY_FN because type
                // annotations carry no parent link, and appending to that made
                // sig_of read the synthesized struct as a second parameter.
                Node* root = r.cur_module != null ? r.cur_module.ast : t;
                if (root == t)
                {
                    int hops = 0;
                    while (root.parent != null && hops < 64) { root = root.parent; hops++; }
                }
                r.arena.add_child(root, decl);
                pfront_core::anon_register(t, decl);
            }
            // the type node becomes a plain name bound to the declaration
            t.kind = NodeKind.N_TY_NAME;
            t.name_id = decl.name_id;
            t.resolved = decl;
            t.flags = t.flags | pfront_core::NF_RESOLVED;
            t.child_count = 0;
            t.children = null;
            t.child_cap = 0;
            t.type_slot = null;
            break;
        }
        default:
        {
            for (usz i = 0; i < t.child_count; i++) { r.resolve_type(t.children[i]); }
        }
    }
}

// the structural signature of a TYPE NODE: kind letter, the bound name for
// N_TY_NAME (so [i64;4] and [i64;8] differ), and the children recursively
fn usz Resolver.ty_sig(Resolver* r, Node* ty, char* buf, usz kn, usz cap, int depth)
{
    if (ty == null || depth > 12) { if (kn < cap) { buf[kn] = '?'; kn++; } return kn; }
    if (kn >= cap - 2) { return kn; }
    /*
     An alias is its target: `{ a : Alias }` and `{ a : i64 }` are one shape,
     because the mapper reads an alias through its type annotation.
    */
    if (ty.kind == Nk.N_TY_NAME && ty.resolved != null
        && ty.resolved.kind == Nk.N_DECL_TYPE && ty.resolved.type_ann != null)
    {
        return r.ty_sig(ty.resolved.type_ann, buf, kn, cap, depth + 1);
    }
    buf[kn] = (char)('('); kn++;
    buf[kn] = (char)((int)ty.kind & 0xFF); kn++;
    if (ty.kind == Nk.N_TY_NAME)
    {
        /*
         A primitive has no resolved declaration, so its name is the only thing
         that tells `i64` from `bool`. Writing nothing for it gave every row of
         the same field names one key: `{ x : i64 }` and `{ x : bool }` shared a
         declaration and unified (E3100 was silent for them).
        */
        uint nid = ty.resolved != null ? ty.resolved.name_id : ty.name_id;
        char* tn = r.interner.text(nid);
        for (usz j = 0; tn != null && tn[j] != 0 && kn < cap; j++) { buf[kn] = tn[j]; kn++; }
    }
    for (usz i = 0; i < ty.child_count && kn < cap; i++)
    {
        kn = r.ty_sig(ty.children[i], buf, kn, cap, depth + 1);
        if (ty.children[i] == null) { continue; }
        // a fixed array's size expression: only a literal's VALUE is part of
        // the shape; anything else makes the two types incomparable
        if (ty.kind == Nk.N_TY_ARRAY && i >= 1)
        {
            Node* sze = ty.children[i];
            if (kn < cap) { buf[kn] = '='; kn++; }
            if (sze.kind == Nk.N_EXPR_INT && kn < cap) { kn += (usz)libc::snprintf(&buf[kn], cap - kn, "%ld", sze.p.ival); }
            else if (kn < cap) { buf[kn] = 'e'; kn++; }
        }
    }
    if (kn < cap) { buf[kn] = (char)(')'); kn++; }
    return kn;
}


/*
 Resolve `base.field` to the field's declaration, when the base's type is
 known from a declaration.

 Deliberately shallow: it follows the base to whatever declared it, then
 one type-alias or newtype hop, then looks the field up by name. Anything
 it cannot see through is left unresolved, which is the status quo -- an
 untyped language must not reject on a field it cannot prove.
*/
fn Node* resolver_type_decl_of(Node* ty)
{
    Node* cur = ty;
    int hops = 0;
    while (cur != null && hops < 8)
    {
        hops = hops + 1;
        if (cur.resolved != null) { return cur.resolved; }
        if (cur.kind == Nk.N_TY_PTR || cur.kind == Nk.N_TY_REF
            || cur.kind == Nk.N_TY_SLICE || cur.kind == Nk.N_TY_ARRAY)
        {
            cur = cur.child(0);
            continue;
        }
        break;
    }
    return null;
}

fn void Resolver.resolve_field_access(Resolver* r, Node* e)
{
    if (e == null || e.name_id == 0) { return; }
    if (e.resolved != null) { return; }
    if (e.p.aux == 1) { return; }              // numeric tuple index
    Node* base = e.child(0);
    if (base == null) { return; }

    Node* bty = base.type_ann;
    if (bty == null && base.resolved != null) { bty = base.resolved.type_ann; }
    Node* decl = resolver_type_decl_of(bty);

    int hops = 0;
    while (decl != null && hops < 8)
    {
        hops = hops + 1;
        if (decl.kind == Nk.N_DECL_STRUCT || decl.kind == Nk.N_DECL_UNION)
        {
            for (usz i = 0; i < decl.child_count; i++)
            {
                Node* f = decl.children[i];
                if (f == null || f.kind != Nk.N_DECL_FIELD) { continue; }
                if (f.name_id == e.name_id) { e.resolved = f; return; }
            }
            return;
        }
        if ((decl.kind == Nk.N_DECL_TYPE || decl.kind == Nk.N_DECL_NEWTYPE)
            && decl.type_ann != null)
        {
            Node* nxt = resolver_type_decl_of(decl.type_ann);
            if (nxt == null || nxt == decl) { return; }
            decl = nxt;
            continue;
        }
        return;
    }
}

fn void Resolver.resolve_path_type(Resolver* r, Node* path, Node* site)
{
    if (path == null) { return; }
    // Head segment may name a module; the tail names the type inside it.
    if (path.child_count == 0)
    {
        if (path.name_id != 0)
        {
            Sym* s = r.scopes == null ? null : r.scopes.lookup(path.name_id, pfront_core::NS_TYPE);
            if (s != null) { site.resolved = s.decl; site.sym = s; s.used = true; }
        }
        return;
    }
    Node* head = path.children[0];
    if (head == null) { return; }
    // `str.string.String` parses as [module-path(str.string), String]: the
    // head is itself a path node with name_id 0, so flatten the module
    // segments out of it before the symbol lookup.
    Node*[8] segs;
    usz ns = 0;
    if (head.kind == Nk.N_MODULE_PATH || head.kind == Nk.N_TY_PATH)
    {
        for (usz i = 0; i < head.child_count && ns < 8; i++)
        {
            if (head.children[i] != null) { segs[ns] = head.children[i]; ns = ns + 1; }
        }
    }
    else { segs[0] = head; ns = 1; }
    if (ns == 0) { return; }
    Sym* hs = r.scopes == null ? null : r.scopes.lookup(segs[0].name_id, pfront_core::NS_TYPE);
    // The head segment can collide with a builtin of the same name (the
    // `str` type shares the type namespace with the `str` module), so a
    // miss on kind walks the bucket for the module symbol.
    if (hs != null && hs.kind != pfront_core::SymKind.SYM_MODULE)
    {
        Sym* alt = hs.next;
        while (alt != null)
        {
            if (alt.name_id == segs[0].name_id && alt.kind == pfront_core::SymKind.SYM_MODULE) { hs = alt; break; }
            alt = alt.next;
        }
    }
    if (hs != null && hs.kind == pfront_core::SymKind.SYM_MODULE && path.child_count >= 2)
    {
        Node* last = path.children[path.child_count - 1];

        // Two imports can bind the SAME short alias:
        //     use vec.raw      -- exports RawVec
        //     use str.raw      -- exports utf8 helpers, no RawVec
        // Both insert a module symbol named `raw`, so `raw.RawVec` finds
        // whichever the scope returns first. Stopping there reported
        // "this module does not export that type" even though a later
        // candidate did export it — which is exactly what broke
        // stdlib/str/string.pie and every module that transitively used it.
        //
        // Walk the whole alias chain and take the first candidate that
        // actually has the name. Ambiguity is resolved by availability,
        // which is the only sensible rule when the alias is a suffix.
        Sym* cand = hs;
        while (cand != null)
        {
            if (cand.kind == pfront_core::SymKind.SYM_MODULE && cand.owner != null)
            {
                // A path with intermediate segments (str.string.String):
                // at each level probe the flat export of the FINAL name
                // first — modules re-export their files' types, which is
                // how fs.file.File resolves through fs — else descend the
                // next segment as a submodule.
                Mod* mod = cand.owner;
                Sym* ts = null;
                usz k = 1;
                while (true)
                {
                    ts = mod.find_export(last.name_id, pfront_core::NS_TYPE);
                    if (ts != null) { break; }
                    if (k >= ns) { break; }
                    Sym* sub = mod.find_export(segs[k].name_id, pfront_core::NS_TYPE);
                    if (sub == null || sub.kind != pfront_core::SymKind.SYM_MODULE || sub.owner == null) { break; }
                    mod = sub.owner;
                    k = k + 1;
                }
                if (ts != null)
                {
                    site.resolved = ts.decl;
                    site.sym = ts;
                    ts.used = true;
                    cand.used = true;
                    site.flags = site.flags | pfront_core::NF_RESOLVED;
                    r.resolved_count = r.resolved_count + 1;
                    return;
                }
            }
            cand = cand.next;
        }
        // A miss here is NOT an error: the loader walk and the in-scope
        // fallback below still get their turn (air4's ty_from_node has a
        // last-segment scan of its own, and erroring here refused files
        // that lowered cleanly — 75_local_shadows_module, 96_session).
    }
    // The head never entered this scope (`str.string.String` with no
    // `use str...` in the file): walk the longest module prefix through
    // the loader — the same longest-prefix walk the value side uses — and
    // take the type from that module's exports.
    if (path.child_count >= 2)
    {
        Node* last = path.children[path.child_count - 1];
        char[512] buf;
        for (usz take = ns; take >= 1; take--)
        {
            usz pos = 0;
            for (usz i = 0; i < take; i++)
            {
                if (i > 0 && pos < 511) { buf[pos] = '.'; pos = pos + 1; }
                char* seg = r.interner.text(segs[i].name_id);
                usz sl = r.interner.text_len(segs[i].name_id);
                for (usz j = 0; j < sl && pos < 511; j++) { buf[pos] = seg[j]; pos = pos + 1; }
            }
            buf[pos] = 0;
            uint modname = r.interner.intern(&buf[0], pos);
            Mod* dep = r.loader.find_module(modname);
            if (dep == null && r.loader.locate(&buf[0], pos) != null)
            {
                // Not loaded yet (`vec.Vec` from str.pie): load on demand,
                // the same way `use` does — locate first so a wrong prefix
                // guess stays silent.
                dep = r.loader.load(modname, site.line, site.col, r.cur_file);
            }
            if (dep != null)
            {
                Sym* ts = dep.find_export(last.name_id, pfront_core::NS_TYPE);
                // The name may live in a submodule of the prefix module
                // (`vec.Vec` — Vec is declared in vec/vec.pie, which the
                // loader pulled in with vec.pie): sweep the loaded
                // `prefix.*` modules for it.
                if (ts == null)
                {
                    for (usz m = 0; m < r.loader.module_count && ts == null; m++)
                    {
                        Mod* candm = r.loader.modules[m];
                        if (candm == null || candm == dep) { continue; }
                        char* dn = r.interner.text(candm.name_id);
                        usz dl = r.interner.text_len(candm.name_id);
                        if (dn == null || dl <= pos + 1) { continue; }
                        bool match = true;
                        for (usz j = 0; j < pos; j++)
                        {
                            if (dn[j] != buf[j]) { match = false; break; }
                        }
                        if (!match || dn[pos] != '.') { continue; }
                        ts = candm.find_export(last.name_id, pfront_core::NS_TYPE);
                    }
                }
                if (ts != null)
                {
                    site.resolved = ts.decl;
                    site.sym = ts;
                    ts.used = true;
                    site.flags = site.flags | pfront_core::NF_RESOLVED;
                    r.resolved_count = r.resolved_count + 1;
                    return;
                }
            }
        }
    }
    /*
     Fall back to resolving the final segment in the current scope.

     NEVER to the declaration we are inside. `type File = fs.file.File`
     puts `File` in scope as a type, so looking up the LAST segment of
     the right-hand side finds the alias being defined and makes it point
     at itself. Following that later is an infinite regress, and the one
     place it mattered -- `f.fd` on a value of that alias in
     stdlib/io.pie -- reported a field miss on a struct that plainly has
     the field.

     `r.cur_type_decl` is the declaration whose right-hand side is being
     resolved, and skipping it makes the lookup fall through to the outer
     scope, which is where a genuinely different type of the same name
     would live.
    */
    Node* last2 = path.children[path.child_count - 1];
    if (last2 != null && last2.name_id != 0)
    {
        Sym* s = r.scopes == null ? null : r.scopes.lookup(last2.name_id, pfront_core::NS_TYPE);
        /*
         `next` is the raw BUCKET chain, so it holds unrelated names that
         merely hash together -- walking it blindly resolved `File` to a
         function called `iov_total_len`. Filter on the name and the type
         namespace, and if nothing else matches, leave the site
         unresolved rather than pointing it at the wrong declaration.
        */
        if (s != null && s.decl != null && s.decl == r.cur_type_decl)
        {
            Sym* alt = s.next;
            while (alt != null)
            {
                if (alt.name_id == last2.name_id && alt.ns == pfront_core::NS_TYPE
                    && alt.decl != r.cur_type_decl)
                {
                    break;
                }
                alt = alt.next;
            }
            s = alt;
        }
        if (s != null)
        {
            site.resolved = s.decl;
            site.sym = s;
            s.used = true;
            site.flags = site.flags | pfront_core::NF_RESOLVED;
            r.resolved_count = r.resolved_count + 1;
        }
    }
}

fn void Resolver.resolve_path_value(Resolver* r, Node* path, Node* site)
{
    if (path == null || path.child_count == 0) { return; }
    Node* head = path.children[0];
    Node* last = path.children[path.child_count - 1];
    if (head == null || last == null) { return; }

    if (path.child_count >= 2)
    {
        Sym* hs = r.scopes == null ? null : r.scopes.lookup(head.name_id, pfront_core::NS_TYPE);
        if (hs != null && hs.kind == pfront_core::SymKind.SYM_MODULE)
        {
            Mod* dep = hs.owner;
            if (dep != null)
            {
                Sym* vs = dep.find_export(last.name_id, pfront_core::NS_VALUE);
                if (vs != null)
                {
                    site.resolved = vs.decl;
                    site.sym = vs;
                    vs.used = true;
                    site.flags = site.flags | pfront_core::NF_RESOLVED;
                    r.resolved_count = r.resolved_count + 1;
                    return;
                }
            }
        }
        // Enum.Variant — head names the enum type, last names the variant.
        if (hs != null && hs.decl != null && hs.decl.kind == Nk.N_DECL_ENUM)
        {
            for (usz i = 0; i < hs.decl.child_count; i++)
            {
                Node* v = hs.decl.children[i];
                if (v != null && v.kind == Nk.N_DECL_VARIANT && v.name_id == last.name_id)
                {
                    site.resolved = v;
                    site.flags = site.flags | pfront_core::NF_RESOLVED;
                    r.resolved_count = r.resolved_count + 1;
                    return;
                }
            }
        }
        // Effect.op
        Sym* es = r.scopes == null ? null : r.scopes.lookup(head.name_id, pfront_core::NS_TYPE);
        if (es != null && es.decl != null && es.decl.kind == Nk.N_DECL_EFFECT)
        {
            for (usz i = 0; i < es.decl.child_count; i++)
            {
                Node* op = es.decl.children[i];
                if (op != null && op.kind == Nk.N_DECL_EFFECT_OP && op.name_id == last.name_id)
                {
                    site.resolved = op;
                    site.flags = site.flags | pfront_core::NF_RESOLVED;
                    r.resolved_count = r.resolved_count + 1;
                    return;
                }
            }
        }
    }

    Sym* s = r.scopes == null ? null : r.scopes.lookup(last.name_id, pfront_core::NS_VALUE);
    if (s != null)
    {
        site.resolved = s.decl;
        site.sym = s;
        s.used = true;
        site.flags = site.flags | pfront_core::NF_RESOLVED;
        r.resolved_count = r.resolved_count + 1;
        return;
    }
    r.unresolved_count = r.unresolved_count + 1;
    r.diags.error_hint(pfront_core::Phase.PH_RESOLVE, 3005, site.line, site.col,
                       "undefined name",
                       "check spelling, or import the module that defines it",
                       r.cur_file);
}

// Flatten a left-leaning N_EXPR_FIELD chain into its name segments.
// `os.linux.malloc` -> ["os", "linux", "malloc"]. Returns 0 if the chain is
// not purely name-shaped (e.g. `f(x).y`, which is a real field access).
fn usz flatten_chain(Node* e, uint* out, usz cap)
{
    if (e == null) { return 0; }
    if (e.kind == Nk.N_EXPR_IDENT)
    {
        if (cap < 1 || e.name_id == 0) { return 0; }
        out[0] = e.name_id;
        return 1;
    }
    if (e.kind != Nk.N_EXPR_FIELD || e.p.aux == 1 || e.name_id == 0) { return 0; }
    usz n = flatten_chain(e.child(0), out, cap);
    if (n == 0 || n >= cap) { return 0; }
    out[n] = e.name_id;
    return n + 1;
}

// A LOCAL VALUE BINDING SHADOWS A MODULE NAME.
//
// `stdlib/target/` makes `target` a module, and `pride/rewrite.pie` has
//     fn unify_terms : (*RuleUnifier, *AstTerm, *AstTerm) -> bool
//       | (u, pat, target) -> ... target.tag ...
// The module reading is tried first (that is what makes `os.linux.malloc(n)`
// work), so `target.tag` was read as "member `tag` of module `target`" and
// reported E3004 -- but only in a build that also loaded stdlib/target/*.
// The file was clean on its own, which is the hardest kind of failure to
// place. Ordinary lexical scoping settles it: if the first segment names a
// value in scope, the chain is a field access, not a module path.
fn bool Resolver.seg_is_local_value(Resolver* r, uint seg)
{
    if (r.scopes == null) { return false; }
    Sym* v = r.scopes.lookup(seg, pfront_core::NS_VALUE);
    if (v == null) { return false; }
    // A module alias bound by `use` also lands in scope; it is exactly what
    // the module path SHOULD match, so it must not count as shadowing.
    if (v.kind == pfront_core::SymKind.SYM_MODULE) { return false; }
    // A module-level FUNCTION imported by `use` lands in NS_VALUE too:
    // `use os.linux` brings fn mmap into scope, and jit.pie's
    // `mmap.mmap_anon(sz, flags)` means the os.mmap MODULE (alias mmap),
    // never a method call on the 6-arg mmap fn. A receiver that names a
    // module-level fn is not a local value; only genuine locals (params,
    // let/const/static -- SYM_VALUE) shadow the module reading.
    if (v.kind == pfront_core::SymKind.SYM_FN) { return false; }
    return true;
}

// Try to read a field chain as <module-path>.<member>. Returns true when the
// chain resolved as a qualified module member.
fn bool Resolver.try_resolve_module_chain(Resolver* r, Node* e)
{
    uint[16] segs;
    usz n = flatten_chain(e, &segs[0], 16);
    if (n < 2) { return false; }
    if (r.seg_is_local_value(segs[0])) { return false; }

    // The member is the last segment; everything before it is the module path.
    // Try the longest prefix first so `a.b.c.f` prefers module `a.b.c`.
    char[512] buf;
    for (usz take = n - 1; take >= 1; take--)
    {
        usz pos = 0;
        for (usz i = 0; i < take; i++)
        {
            if (i > 0 && pos < 511) { buf[pos] = '.'; pos = pos + 1; }
            char* seg = r.interner.text(segs[i]);
            usz sl = r.interner.text_len(segs[i]);
            for (usz j = 0; j < sl && pos < 511; j++) { buf[pos] = seg[j]; pos = pos + 1; }
        }
        buf[pos] = 0;
        uint modname = r.interner.intern(&buf[0], pos);
        Mod* dep = r.loader.find_module(modname);
        if (dep != null)
        {
            uint member = segs[n - 1];
            for (int ns = 0; ns < pfront_core::NS_COUNT; ns++)
            {
                Sym* s = dep.find_export(member, ns);
                if (s != null)
                {
                    e.resolved = s.decl;
                    e.sym = s;
                    s.used = true;
                    e.flags = e.flags | pfront_core::NF_RESOLVED;
                    r.resolved_count = r.resolved_count + 1;
                    if (s.decl != null) { s.decl.flags = s.decl.flags | pfront_core::NF_USED; }
                    // Flag the RECEIVER chain too. `os` in `os.linux.PROT_READ`
                    // names a module and has no declaration to point at, so
                    // without this it was reported as an unresolved identifier
                    // even though the whole chain resolved. The qualified-CALL
                    // path already did this; the value path did not, which is
                    // why `os.linux.malloc(n)` looked clean but
                    // `os.linux.PROT_READ` did not.
                    mark_chain_resolved(e.child(0));
                    return true;
                }
            }
            // The module exists but has no such member: report precisely here
            // rather than letting it fall through to a vague "unresolved name".
            r.unresolved_count = r.unresolved_count + 1;
            r.diags.error(pfront_core::Phase.PH_RESOLVE, 3004, e.line, e.col,
                          "this module does not export that name", r.cur_file);
            return true;
        }
        if (take == 1) { break; }
    }

    // ALIAS path (mirrors try_resolve_qualified_call): the first segment
    // may be a `use` alias, which never matches a module's literal dotted
    // name — `use os.linux.syscalls` binds the alias `syscalls`, and
    // `syscalls.NR_CLOSE` is a value chain, not a call. Without this the
    // chain stayed unbound and the emitter refused the module head as a
    // value ("identifier is not a local binding") the moment multi-arg
    // extern sites began evaluating their arguments at all.
    if (n >= 2)
    {
        Sym* cand = r.scopes == null
                  ? null
                  : r.scopes.lookup(segs[0], pfront_core::NS_TYPE);
        while (cand != null)
        {
            if (cand.kind == pfront_core::SymKind.SYM_MODULE && cand.owner != null)
            {
                for (int ns = 0; ns < pfront_core::NS_COUNT; ns++)
                {
                    Sym* s = cand.owner.find_export(segs[n - 1], ns);
                    if (s != null)
                    {
                        e.resolved = s.decl;
                        e.sym = s;
                        s.used = true;
                        cand.used = true;
                        e.flags = e.flags | pfront_core::NF_RESOLVED;
                        r.resolved_count = r.resolved_count + 1;
                        if (s.decl != null) { s.decl.flags = s.decl.flags | pfront_core::NF_USED; }
                        mark_chain_resolved(e.child(0));
                        return true;
                    }
                }
            }
            else if (cand.kind == pfront_core::SymKind.SYM_MODULE && cand.owner == null
                     && cand.decl != null && cand.decl.kind == Nk.N_MODULE)
            {
                // INLINE MOD: no Mod* owner, the members live in the AST.
                Node* member = find_decl_by_name(cand.decl, segs[n - 1], 0);
                if (member != null)
                {
                    e.resolved = member;
                    e.sym = cand;
                    cand.used = true;
                    e.flags = e.flags | pfront_core::NF_RESOLVED;
                    r.resolved_count = r.resolved_count + 1;
                    member.flags = member.flags | pfront_core::NF_USED;
                    mark_chain_resolved(e.child(0));
                    return true;
                }
            }
            cand = cand.next;
        }
    }
    return false;
}

// `recv.member(args)` where `recv` is a module PATH rather than a value.
//
// The receiver arrives as a left-leaning N_EXPR_FIELD chain (`os.linux` is
// field-access 'linux' over ident 'os'), or as a bare ident for the
// single-segment case (`linux.malloc`). Flatten it, then try the longest
// module prefix first so `a.b.c` prefers module `a.b.c` over module `a.b`.
//
// Returns true when the call resolved as a qualified module member, in which
// case the caller must NOT try to resolve the receiver as a value — doing so
// is what produced the spurious "unresolved name" on `os` itself.
fn bool Resolver.try_resolve_qualified_call(Resolver* r, Node* call, Node* recv)
{
    uint[16] segs;
    usz n = flatten_chain(recv, &segs[0], 16);
    if (n < 1) { return false; }
    // See seg_is_local_value: a parameter or local named like a module makes
    // this a METHOD call on a value, not a module-qualified call.
    if (r.seg_is_local_value(segs[0])) { return false; }

    char[512] buf;
    for (usz take = n; take >= 1; take--)
    {
        usz pos = 0;
        for (usz i = 0; i < take; i++)
        {
            if (i > 0 && pos < 511) { buf[pos] = '.'; pos = pos + 1; }
            char* seg = r.interner.text(segs[i]);
            usz sl = r.interner.text_len(segs[i]);
            for (usz j = 0; j < sl && pos < 511; j++) { buf[pos] = seg[j]; pos = pos + 1; }
        }
        buf[pos] = 0;
        uint modname = r.interner.intern(&buf[0], pos);
        Mod* dep = r.loader.find_module(modname);
        if (dep != null)
        {
            for (int ns = 0; ns < pfront_core::NS_COUNT; ns++)
            {
                Sym* s = dep.find_export(call.name_id, ns);
                if (s != null)
                {
                    call.resolved = s.decl;
                    call.sym = s;
                    s.used = true;
                    call.flags = call.flags | pfront_core::NF_RESOLVED;
                    r.resolved_count = r.resolved_count + 1;
                    if (s.decl != null)
                    {
                        s.decl.flags = s.decl.flags | pfront_core::NF_USED;
                    }
                    // The receiver chain must ALSO carry a value: air_low's
                    // qualified-call test reads `recv.resolved.kind ==
                    // N_MODULE` to keep the module path out of the argument
                    // list. Leaving it null sent every `module.fn(args)`
                    // through the UFCS path, which prepends the module path
                    // as argument 0 -- "wrong number of arguments: fn" for
                    // anything with a fixed arity (bits.gcd(48, 18) was the
                    // report; every zero-arg call looked fine by accident).
                    // dep.ast is the N_MODULE root: exactly the marker the
                    // lowerer already understood.
                    if (dep.ast != null) { recv.resolved = dep.ast; }
                    // Mark the receiver chain resolved too, so the unresolved
                    // sweep and the did-you-mean pass skip it.
                    mark_chain_resolved(recv);
                    return true;
                }
            }
            // The module exists under this literal name but exports no such
            // member. Do NOT report yet: the receiver may be a local ALIAS
            // that happens to collide with a real module name.
            //
            //     use vec.vec        -- binds the alias `vec`
            //     vec.vec_len(v)     -- means vec.vec::vec_len
            //
            // A program that also loads a top-level module literally called
            // `vec` made the literal-name lookup win, and every call through
            // the alias failed with "does not export that name". The file was
            // clean on its own and broke only in a large graph — the worst
            // kind of failure to diagnose, because the broken file is correct.
            //
            // Fall through to the alias path below and only report if that
            // fails too.
            break;
        }
        if (take == 1) { break; }
    }

    // ALIAS path. The receiver's first segment may be a module alias bound by
    // a `use`, which is not the same thing as a module whose literal name
    // matches. Walk every alias with that spelling — several `use`s can bind
    // the same short name — and take the first whose module exports the
    // member.
    if (n >= 1)
    {
        Sym* cand = r.scopes == null
                  ? null
                  : r.scopes.lookup(segs[0], pfront_core::NS_TYPE);
        while (cand != null)
        {
            if (cand.kind == pfront_core::SymKind.SYM_MODULE && cand.owner != null)
            {
                for (int ns = 0; ns < pfront_core::NS_COUNT; ns++)
                {
                    Sym* s = cand.owner.find_export(call.name_id, ns);
                    if (s != null)
                    {
                        call.resolved = s.decl;
                        call.sym = s;
                        s.used = true;
                        cand.used = true;
                        call.flags = call.flags | pfront_core::NF_RESOLVED;
                        r.resolved_count = r.resolved_count + 1;
                        if (s.decl != null)
                        {
                            s.decl.flags = s.decl.flags | pfront_core::NF_USED;
                        }
                        // The alias path needs the same receiver marker the
                        // literal-name path above sets: air_low's qualified-
                        // call test reads `recv.resolved.kind == N_MODULE`
                        // and the UFCS fallback PREPENDS the receiver as
                        // argument 0. `use pride.effects` + `effects.fiber_spawn(a, b)`
                        // resolved the member fine but left the receiver
                        // null, so the module path was passed as a value --
                        // "wrong number of arguments: __pride_fiber_spawn"
                        // for every 2-arg extern, and "wrong number of
                        // arguments: assume" when the shifted call fell
                        // into the dyn path. The alias Sym's decl is the
                        // module's AST root (an aggregate N_PROGRAM root
                        // for the stdlib umbrella modules, N_MODULE for
                        // leaf modules) -- both are module namespaces.
                        if (cand.decl != null && (cand.decl.kind == Nk.N_MODULE || cand.decl.kind == Nk.N_PROGRAM))
                        {
                            recv.resolved = cand.decl;
                        }
                        mark_chain_resolved(recv);
                        return true;
                    }
                }
            }
            else if (cand.kind == pfront_core::SymKind.SYM_MODULE && cand.owner == null
                     && cand.decl != null && cand.decl.kind == Nk.N_MODULE)
            {
                // INLINE MOD: no Mod* owner, the members live in the AST.
                Node* member = find_decl_by_name(cand.decl, call.name_id, 0);
                if (member != null)
                {
                    call.resolved = member;
                    call.sym = cand;
                    cand.used = true;
                    call.flags = call.flags | pfront_core::NF_RESOLVED;
                    r.resolved_count = r.resolved_count + 1;
                    member.flags = member.flags | pfront_core::NF_USED;
                    // Same receiver marker as the owner branch above: an
                    // inline `mod` alias must also keep the module path out
                    // of the argument list (air_low's qualified-call test).
                    if (cand.decl != null && (cand.decl.kind == Nk.N_MODULE || cand.decl.kind == Nk.N_PROGRAM))
                    {
                        recv.resolved = cand.decl;
                    }
                    mark_chain_resolved(recv);
                    return true;
                }
            }
            cand = cand.next;
        }
        /*
         LAST RESORT: an in-file `mod` whose name did not land in the scope the
         call is resolved from. Module names and functions frequently share a
         spelling (`mod a` + `a::f`), so a name that resolves to FUNCTION `a`
         shadows the module alias and this lookup never reaches the module
         branches above. The declaration is still in the AST, so look members up
         there: a `mod` is in scope for the whole file it is written in.
        */
        if (n == 1 && r.cur_module != null && r.cur_module.ast != null)
        {
            Node* im = find_inline_mod_in(r.cur_module.ast, segs[0], 0);
            if (im != null)
            {
                Node* member = find_decl_by_name(im, call.name_id, 0);
                if (member != null)
                {
                    call.resolved = member;
                    call.flags = call.flags | pfront_core::NF_RESOLVED;
                    r.resolved_count = r.resolved_count + 1;
                    member.flags = member.flags | pfront_core::NF_USED;
                    recv.resolved = im;
                    mark_chain_resolved(recv);
                    return true;
                }
            }
        }
        // An alias existed but no candidate exported the member: that IS the
        // error, and blaming the member rather than the receiver is right.
        if (r.scopes != null
            && r.scopes.lookup(segs[0], pfront_core::NS_TYPE) != null)
        {
            Sym* first = r.scopes.lookup(segs[0], pfront_core::NS_TYPE);
            if (first.kind == pfront_core::SymKind.SYM_MODULE)
            {
                r.unresolved_count = r.unresolved_count + 1;
                r.diags.error(pfront_core::Phase.PH_RESOLVE, 3004,
                              call.line, call.col,
                              "this module does not export that name",
                              r.cur_file);
                mark_chain_resolved(recv);
                return true;
            }
        }
    }
    return false;
}

// Find a declaration (fn/var/type) with the given name inside a module
// subtree — the inline-`mod` analogue of Mod.find_export. Nested inline mods
// are searched too, depth-bounded.
fn Node* find_decl_by_name(Node* n, uint name_id, int depth)
{
    if (n == null || depth > 16) { return null; }
    if (n != null && pfront_core::is_decl(n.kind) && n.name_id == name_id) { return n; }
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* f = find_decl_by_name(n.children[i], name_id, depth + 1);
        if (f != null) { return f; }
    }
    return null;
}

// Flag every node of a receiver chain as resolved. The chain names a module,
// not a value, so there is no declaration to point at — but leaving the nodes
// unflagged makes later passes report them as unresolved identifiers.
fn void mark_chain_resolved(Node* n)
{
    if (n == null) { return; }
    n.flags = n.flags | pfront_core::NF_RESOLVED;
    if (n.kind == Nk.N_EXPR_FIELD || n.kind == Nk.N_EXPR_PATH)
    {
        for (usz i = 0; i < n.child_count; i++) { mark_chain_resolved(n.children[i]); }
    }
}

// ── Expression resolution ───────────────────────────────────────────────────
fn void Resolver.resolve_expr(Resolver* r, Node* e)
{
    r.expr_depth = r.expr_depth + 1;
    if (r.expr_depth > MAX_EXPR_DEPTH)
    {
        if (!r.depth_reported)
        {
            r.diags.error(pfront_core::Phase.PH_RESOLVE, 1002,
                          e == null ? 0 : e.line, e == null ? 0 : e.col,
                          "expression nests too deeply to resolve", r.cur_file);
            r.depth_reported = true;
        }
        r.expr_depth = r.expr_depth - 1;
        return;
    }
    r.resolve_expr_inner(e);
    r.expr_depth = r.expr_depth - 1;
}

// `sizeof(X)` / `alignof(X)` where X is a bare name that is NOT a type but IS a
// value with a declared type (a static, a const, a typed let): the operand
// becomes that declared type, so the size is the value's type size. Returns
// false, leaving the operand a type, in every other case.
// Rewrites `T.sizeof` / `T.alignof` into the sizeof / alignof operator on the
// type T. Only when the base is a type name and not a value, so a field that
// happens to be called `sizeof` on a value is left alone.
fn bool Resolver.type_size_query(Resolver* r, Node* e)
{
    if (e.child_count == 0 || e.children[0] == null || r.scopes == null) { return false; }
    Node* base = e.children[0];
    if (base.kind != Nk.N_EXPR_IDENT || base.name_id == 0) { return false; }
    char* fname = r.interner.text(e.name_id);
    usz flen = r.interner.text_len(e.name_id);
    bool is_size = flen == 6 && fname[0] == 's' && fname[1] == 'i' && fname[2] == 'z' && fname[3] == 'e'
                && fname[4] == 'o' && fname[5] == 'f';
    bool is_align = flen == 7 && fname[0] == 'a' && fname[1] == 'l' && fname[2] == 'i' && fname[3] == 'g'
                 && fname[4] == 'n' && fname[5] == 'o' && fname[6] == 'f';
    if (!is_size && !is_align) { return false; }
    if (r.scopes.lookup(base.name_id, pfront_core::NS_TYPE) == null) { return false; }
    if (r.scopes.lookup(base.name_id, pfront_core::NS_VALUE) != null) { return false; }
    Node* ty = r.arena.node(Nk.N_TY_NAME, e.line, e.col);
    ty.name_id = base.name_id;
    e.kind = is_size ? Nk.N_EXPR_SIZEOF : Nk.N_EXPR_ALIGNOF;
    e.type_ann = ty;
    e.child_count = 0;
    return true;
}

fn bool Resolver.sizeof_value_operand(Resolver* r, Node* e)
{
    Node* t = e.type_ann;
    if (t == null || t.kind != Nk.N_TY_NAME || t.name_id == 0) { return false; }
    if (r.scopes == null) { return false; }
    if (r.scopes.lookup(t.name_id, pfront_core::NS_TYPE) != null) { return false; }
    Sym* s = r.scopes.lookup(t.name_id, pfront_core::NS_VALUE);
    if (s == null || s.decl == null || s.decl.type_ann == null) { return false; }
    s.used = true;
    if (s.decl != null) { s.decl.flags = s.decl.flags | pfront_core::NF_USED; }
    e.type_ann = s.decl.type_ann;
    return true;
}

fn void Resolver.resolve_value_name(Resolver* r, Node* e)
{
    if (e == null || e.name_id == 0) { return; }
    Sym* s = r.scopes == null ? null : r.scopes.lookup(e.name_id, pfront_core::NS_VALUE);
    if (s == null)
    {
        // A bare uppercase name may denote a type used as a value
        // (constructor position), so try the type namespace too.
        s = r.scopes == null ? null : r.scopes.lookup(e.name_id, pfront_core::NS_TYPE);
    }
    if (s != null)
    {
        e.resolved = s.decl;
        e.sym = s;
        s.used = true;
        e.flags = e.flags | pfront_core::NF_RESOLVED;
        r.resolved_count = r.resolved_count + 1;
        if (s.kind == pfront_core::SymKind.SYM_BUILTIN_FN)
        {
            r.builtin_hits = r.builtin_hits + 1;
        }
        if (s.decl != null) { s.decl.flags = s.decl.flags | pfront_core::NF_USED; }
    }
    else if (r.iface_method_named(e.name_id) != null)
    {
        // `area(x)` where `area` is an interface method: bound to the
        // interface declaration, lowered as `x.area()`.
        Node* im = r.iface_method_named(e.name_id);
        e.resolved = im;
        e.flags = e.flags | pfront_core::NF_RESOLVED;
        r.resolved_count = r.resolved_count + 1;
        im.flags = im.flags | pfront_core::NF_USED;
    }
    else
    {
        r.unresolved_count = r.unresolved_count + 1;
        r.diags.error_hint(pfront_core::Phase.PH_RESOLVE, 3005, e.line, e.col,
                           "undefined name",
                           "check spelling, or import the module that defines it",
                           r.cur_file);
    }
}

fn void Resolver.resolve_expr_inner(Resolver* r, Node* e)
{
    if (e == null) { return; }
    switch (e.kind)
    {
        case N_DECL_FN:
        {
            /*
             A `rewrite` used as an EXPRESSION, spec §16:
                 let arith : Rewrite = rewrite
                   | x + 0 ↦ x

             The parser produces the same synthetic N_DECL_FN as the
             declaration form, but as a `let` initializer it arrives here
             rather than at resolve_stmt, so resolve_fn — and with it the
             per-rule metavariable binding — was never reached. Every rule
             metavariable came out unresolved, on the spec's own example.

             Routing to resolve_fn makes the two spellings behave
             identically, which is the point of them producing the same
             node.
            */
            r.resolve_fn(e);
        }
        case N_EXPR_IDENT:
            r.resolve_value_name(e);
        case N_EXPR_SELF:
        {
            // The keyword spelling is also a binder name (`| self -> ...`).
            // Give the expression the same symbol lookup as an ordinary value
            // reference so type inference and unused-name analysis see that
            // parameter rather than a fresh, unbound type.
            if (e.name_id == 0) { e.name_id = r.interner.intern((char*)"self", 4); }
            r.resolve_value_name(e);
        }

        case N_EXPR_PATH:
            r.resolve_path_value(e, e);

        case N_EXPR_FIELD:
        {
            // `T.sizeof` and `T.alignof`: a type name with a size query. When the
            // base names a type and not a value, the field access becomes the
            // sizeof/alignof operator on that type, exactly as `sizeof(T)` is.
            if (r.type_size_query(e)) { r.resolve_expr(e); break; }
            // `os.linux.malloc` parses as a chain of field accesses, but the
            // prefix may name a MODULE rather than a value. Try to interpret
            // the chain as a qualified name first; only if that fails do we
            // treat it as a genuine field access on a value.
            if (r.try_resolve_module_chain(e)) { break; }
            r.resolve_expr(e.child(0));
            /*
             Link the access to the FIELD DECLARATION when the base's type
             is known.

             pfront_check.c3 already does this, but pearc does not run the
             checker -- it runs loader, parser and resolver, then hands the
             AST to a1. So a fact established only in the checker is
             invisible to lowering, and `load.field` came out with no type
             at all. Doing it here makes it available to BOTH consumers,
             and the checker's own lookup then finds `resolved` already
             set and agrees with it.
            */
            r.resolve_field_access(e);
        }

        case N_EXPR_METHOD:
        {
            // `a.b.f(x)` is ambiguous in surface syntax: it is either a METHOD
            // call on the value `a.b`, or a call to `f` exported by the MODULE
            // `a.b`. The parser cannot tell them apart, so it always builds
            // N_EXPR_METHOD and resolution decides.
            //
            // Try the module reading FIRST, because a module path is an exact
            // match against the loaded-module table while the value reading is
            // a scope lookup that would fail and emit "unresolved name" for a
            // perfectly valid call. `os.linux.malloc(n)` is the canonical
            // case, and it appears throughout the stdlib.
            Node* recv = e.child(0);
            if (recv != null && e.name_id != 0
                && r.try_resolve_qualified_call(e, recv))
            {
                // Receiver is a module path — do NOT resolve it as a value.
                // Arguments still need resolving.
                for (usz i = 1; i < e.child_count; i++)
                {
                    r.resolve_expr(e.children[i]);
                }
                break;
            }
            // UFCS (B01): the receiver is a VALUE, so look the method name up
            // as a plain function. Binding it here lets air-low lower
            // `q.area()` as `area(q)` — the receiver becomes the first
            // argument — and `Type.method(inst)` the same way with the type
            // name acting as disambiguation only. A failed lookup keeps the
            // old behaviour (air-low reports the unsupported method form).
            //
            // Nominal methods win: `p.area()` must not bind a free `area`
            // when some impl or interface declares a method of that name,
            // because the receiver's type decides which one is meant and
            // binding here dropped the impl method from the program. The
            // receiver's type is not known during resolution, so any such
            // declaration in a loaded module keeps the free function out.
            if (e.name_id != 0 && !r.impl_method_named(e.name_id))
            {
                Sym* fs = r.scopes == null ? null : r.scopes.lookup(e.name_id, pfront_core::NS_VALUE);
                if (fs != null && fs.decl != null
                    && (fs.decl.kind == Nk.N_DECL_FN || fs.decl.kind == Nk.N_DECL_EXTERN_FN)
                    && !(fs.decl.parent != null && fs.decl.parent.kind == Nk.N_DECL_INTERFACE))
                {
                    e.resolved = fs.decl;
                    fs.used = true;
                    r.resolved_count = r.resolved_count + 1;
                }
            }
            // A call that binds to nothing (no free function of that name in
            // scope, and no impl or interface method declaring it) has no
            // meaning. It used to lower to a silent `trap`, so report it here.
            // `Type.Variant(x)` and `Type.f(x)` have a type name as receiver;
            // those forms are resolved by their own paths, not by this check.
            // A BUILTIN PRIMITIVE receiver (i64::nosuch(x)) has no such other
            // path: no variants, no inherent methods, nothing any later stage
            // could bind. Leaving it exempt sent the call to the emitter's
            // unresolved-call trap, which folds a silent zero into the AIR --
            // wrong code with errors=0. Primitive receivers lose the
            // exemption; every user-declared type keeps it.
            Node* urecv = e.child_count >= 1 ? e.children[0] : null;
            Sym* urecv_sym = urecv != null && urecv.name_id != 0 && r.scopes != null
                ? r.scopes.lookup(urecv.name_id, pfront_core::NS_TYPE) : null;
            bool recv_is_type = urecv_sym != null
                && urecv_sym.kind != pfront_core::SymKind.SYM_BUILTIN_TYPE;
            if (e.name_id != 0 && e.resolved == null && !recv_is_type
                && !r.impl_method_named(e.name_id))
            {
                r.unresolved_count = r.unresolved_count + 1;
                r.diags.error_hint(pfront_core::Phase.PH_RESOLVE, 3005, e.line, e.col,
                                   "no method or function of this name for the receiver",
                                   "check spelling, or declare the function or method",
                                   r.cur_file);
            }
            for (usz i = 0; i < e.child_count; i++) { r.resolve_expr(e.children[i]); }
        }

        case N_EXPR_STRUCT_LIT:
        {
            Node* nm = e.child(0);
            if (nm != null && nm.name_id != 0)
            {
                Sym* s = r.scopes == null ? null : r.scopes.lookup(nm.name_id, pfront_core::NS_TYPE);
                if (s != null)
                {
                    e.resolved = s.decl;
                    nm.resolved = s.decl;
                    s.used = true;
                    r.resolved_count = r.resolved_count + 1;
                }
                else
                {
                    /*
                     STRUCT UPDATE, spec §9: `let v2 = v { x: 99.0 }`.

                     The head is a VALUE, not a type — the new struct copies
                     `v` and overrides the listed fields. Looking only in the
                     TYPE namespace reported "unknown struct type in literal"
                     for the documented update syntax.

                     Fall back to the value namespace before erroring; the
                     node keeps its N_EXPR_STRUCT_LIT kind either way, and
                     what the head resolves to is what distinguishes a
                     literal from an update.
                    */
                    Sym* vs = r.scopes == null ? null
                            : r.scopes.lookup(nm.name_id, pfront_core::NS_VALUE);
                    if (vs != null)
                    {
                        e.resolved = vs.decl;
                        nm.resolved = vs.decl;
                        nm.sym = vs;
                        nm.flags = nm.flags | pfront_core::NF_RESOLVED;
                        vs.used = true;
                        r.resolved_count = r.resolved_count + 1;
                        // Field initialisers still need resolving.
                        for (usz fi = 1; fi < e.child_count; fi++)
                        {
                            r.resolve_expr(e.children[fi]);
                        }
                        break;
                    }
                    r.unresolved_count = r.unresolved_count + 1;
                    r.diags.error(pfront_core::Phase.PH_RESOLVE, 3006, e.line, e.col,
                                  "unknown struct type in literal", r.cur_file);
                }
            }
            for (usz i = 1; i < e.child_count; i++)
            {
                Node* fi = e.children[i];
                if (fi != null) { r.resolve_expr(fi.child(0)); }
            }
        }

        case N_EXPR_IF:
        {
            r.resolve_expr(e.child(0));
            r.push_scope(e);
            r.resolve_expr(e.child(1));
            r.pop_scope();
            if (e.child_count >= 3)
            {
                r.push_scope(e);
                r.resolve_expr(e.child(2));
                r.pop_scope();
            }
        }

        case N_EXPR_WHILE:
        {
            r.resolve_expr(e.child(0));
            r.loop_depth = r.loop_depth + 1;
            r.push_scope(e);
            r.resolve_expr(e.child(1));
            r.pop_scope();
            r.loop_depth = r.loop_depth - 1;
        }

        case N_EXPR_FOR:
        {
            r.resolve_expr(e.child(1));      // iterable, resolved outside the body scope
            r.loop_depth = r.loop_depth + 1;
            r.push_scope(e);
            r.bind_pattern(e.child(0));
            r.resolve_expr(e.child(2));
            r.pop_scope();
            r.loop_depth = r.loop_depth - 1;
        }

        case N_EXPR_MATCH:
        {
            r.resolve_expr(e.child(0));
            for (usz i = 1; i < e.child_count; i++)
            {
                Node* arm = e.children[i];
                if (arm == null) { continue; }
                r.push_scope(arm);
                r.bind_pattern(arm.child(0));
                for (usz j = 1; j < arm.child_count; j++)
                {
                    r.resolve_expr(arm.children[j]);
                }
                r.pop_scope();
            }
        }

        case N_EXPR_HANDLE:
        {
            r.handler_depth = r.handler_depth + 1;
            r.resolve_expr(e.child(0));
            for (usz i = 1; i < e.child_count; i++)
            {
                Node* arm = e.children[i];
                if (arm == null) { continue; }
                r.push_scope(arm);
                // child 0 is the effect path; remaining leading children are binders
                for (usz j = 0; j < arm.child_count; j++)
                {
                    Node* c = arm.children[j];
                    if (c == null) { continue; }
                    if (j == 0 && c.kind == Nk.N_MODULE_PATH) { r.resolve_path_value(c, arm); continue; }
                    if (pfront_core::is_pattern(c.kind)) { r.bind_pattern(c); }
                    else { r.resolve_expr(c); }
                }
                r.pop_scope();
            }
            r.handler_depth = r.handler_depth - 1;
        }

        case N_EXPR_WITH:
        {
            // The resource is evaluated in the outer scope; only after it has
            // resolved do we introduce the with-binder for the governed body.
            if (e.child_count > 1 && e.children[1] != null) { r.resolve_expr(e.children[1]); }
            r.push_scope(e);
            if (e.child_count > 0 && e.children[0] != null) { r.bind_pattern(e.children[0]); }
            if (e.child_count > 2 && e.children[2] != null) { r.resolve_expr(e.children[2]); }
            r.pop_scope();
        }

        case N_EXPR_LAMBDA:
        {
            r.push_scope(e);
            for (usz i = 0; i < e.child_count; i++)
            {
                Node* c = e.children[i];
                if (c == null) { continue; }
                if (c.kind == Nk.N_DECL_PARAM)
                {
                    r.bind_pattern(c.child(0));
                    if (c.type_ann != null) { r.resolve_type(c.type_ann); }
                }
                else if (c.kind == Nk.N_CLAUSE)
                {
                    r.push_scope(c);
                    r.bind_pattern(c.child(0));
                    for (usz j = 1; j < c.child_count; j++) { r.resolve_expr(c.children[j]); }
                    r.pop_scope();
                }
                else { r.resolve_expr(c); }
            }
            if (e.type_ann != null) { r.resolve_type(e.type_ann); }
            r.pop_scope();
        }

        case N_BLOCK:
        {
            r.push_scope(e);
            // Hoist nested declarations so mutual recursion inside a block works.
            for (usz i = 0; i < e.child_count; i++)
            {
                Node* c = e.children[i];
                if (c != null && (c.kind == Nk.N_DECL_FN || c.kind == Nk.N_DECL_STRUCT
                               || c.kind == Nk.N_DECL_ENUM || c.kind == Nk.N_DECL_TYPE))
                {
                    r.hoist_one(c);
                }
            }
            for (usz i = 0; i < e.child_count; i++) { r.resolve_stmt(e.children[i]); }
            r.pop_scope();
        }

        case N_EXPR_CAST:
        {
            r.resolve_expr(e.child(0));
            if (e.type_ann != null) { r.resolve_type(e.type_ann); }
        }

        case N_EXPR_ALLOC:
        case N_EXPR_SIZEOF:
        case N_EXPR_ALIGNOF:
        case N_EXPR_OFFSETOF:
        case N_EXPR_TRANSMUTE:
        {
            // `sizeof(buf)` names a VALUE whose declared type gives the size.
            if ((e.kind == N_EXPR_SIZEOF || e.kind == N_EXPR_ALIGNOF)
                && r.sizeof_value_operand(e)) { /* operand rebound */ }
            if (e.type_ann != null) { r.resolve_type(e.type_ann); }
            for (usz i = 0; i < e.child_count; i++) { r.resolve_expr(e.children[i]); }
        }

        case N_EXPR_GENERIC_CALL:
        {
            // B03: explicit instantiation `f<T>(args)`. Resolve the callee,
            // check the type-argument count against the callee's declared
            // type parameters, then rewrite the node into a plain
            // N_EXPR_CALL so inference and lowering keep one call path.
            // NOTE: this case is deliberately separate from the
            // ALLOC/SIZEOF/ALIGNOF/OFFSETOF/TRANSMUTE group above -- that
            // group only resolves, while this one rewrites node kind and
            // children; sharing a body would corrupt every alloc.
            if (e.child_count >= 1) { r.resolve_expr(e.child(0)); }
            Node* tg = null;
            for (usz i = 1; i < e.child_count; i++)
            {
                if (e.children[i] != null && e.children[i].kind == Nk.N_TY_GENERIC) { tg = e.children[i]; break; }
            }
            if (tg != null) { r.resolve_type(tg); }
            for (usz i = 0; i < e.child_count; i++)
            {
                Node* c = e.children[i];
                if (c != null && c.kind != Nk.N_TY_GENERIC) { r.resolve_expr(c); }
            }
            Node* callee = e.child_count >= 1 ? e.child(0) : null;
            Node* decl = callee != null ? callee.resolved : null;
            if (decl != null)
            {
                usz ntp = 0;
                for (usz i = 0; i < decl.child_count; i++)
                {
                    Node* c = decl.children[i];
                    if (c != null && c.kind == Nk.N_DECL_TYPEPARAM) { ntp = ntp + 1; }
                }
                usz ng = tg != null ? tg.child_count : 0;
                // A non-generic callee given explicit type arguments accepts
                // them as redundant annotation and drops them (the ledger's
                // B03 repro declares `pairify : (i64, i64) -> (i64, i64)`
                // and calls `pairify<i64>(...)` expecting it to run).
                if (ntp != ng && !(ntp == 0 && ng > 0))
                {
                    r.unresolved_count = r.unresolved_count + 1;
                    r.diags.error(pfront_core::Phase.PH_RESOLVE, 3040, e.line, e.col,
                                  ng > ntp ? "too many type arguments for this generic function"
                                           : "too few type arguments for this generic function",
                                  r.cur_file);
                }
            }
            else if (callee == null || !(callee.flags & pfront_core::NF_RESOLVED))
            {
                // The callee itself failed to resolve (its own case already
                // reported); just keep the counts honest here.
                r.unresolved_count = r.unresolved_count + 1;
            }
            // Rewrite: [callee, tyg, a1..an] -> [callee, a1..an].
            if (tg != null)
            {
                for (usz i = 2; i < e.child_count; i++) { e.children[i - 1] = e.children[i]; }
                e.child_count = e.child_count - 1;
            }
            e.kind = Nk.N_EXPR_CALL;
            break;
        }
        default:
        {
            for (usz i = 0; i < e.child_count; i++)
            {
                Node* c = e.children[i];
                if (c == null) { continue; }
                if (pfront_core::is_pattern(c.kind)) { r.bind_pattern(c); }
                else { r.resolve_stmt(c); }
            }
            if (e.type_ann != null) { r.resolve_type(e.type_ann); }
        }
    }
}

fn void Resolver.resolve_stmt(Resolver* r, Node* s)
{
    if (s == null) { return; }
    switch (s.kind)
    {
        case N_DECL_LET:
        {
            // Initializer is resolved BEFORE the binder enters scope, so
            // `let x = x` refers to an outer x rather than itself.
            for (usz i = 1; i < s.child_count; i++) { r.resolve_expr(s.children[i]); }
            if (s.type_ann != null) { r.resolve_type(s.type_ann); }
            r.bind_pattern(s.child(0));
        }
        case N_DECL_CONST:
        case N_DECL_STATIC:
        {
            for (usz i = 0; i < s.child_count; i++) { r.resolve_expr(s.children[i]); }
            if (s.type_ann != null) { r.resolve_type(s.type_ann); }
            r.declare(s.name_id, pfront_core::SymKind.SYM_VALUE, pfront_core::NS_VALUE, s, false);
        }
        case N_DECL_FN:
            r.resolve_fn(s);
        case N_STMT_BREAK:
        case N_STMT_CONTINUE:
        {
            if (r.loop_depth == 0)
            {
                r.diags.error(pfront_core::Phase.PH_RESOLVE, 3007, s.line, s.col,
                              "break/continue used outside a loop", r.cur_file);
            }
            for (usz i = 0; i < s.child_count; i++) { r.resolve_expr(s.children[i]); }
        }
        case N_STMT_ASSIGN:
        case N_STMT_COMPOUND_ASSIGN:
        {
            r.resolve_expr(s.child(0));
            r.resolve_expr(s.child(1));
            // Assigning to an immutable binding is a real error worth catching
            // here, while we still have the declaration in hand.
            Node* lhs = s.child(0);
            if (lhs != null && lhs.kind == Nk.N_EXPR_IDENT && lhs.resolved != null)
            {
                Node* d = lhs.resolved;
                bool mutable = (d.flags & pfront_core::NF_MUT) != 0;
                // ADVISORY, not an error. Pride is untyped and assumes the
                // developer knows what they are doing; mutability is
                // documentation, not a gate. This site was missed when the
                // other mutability checks were demoted (E3330/E3331/E3332 in
                // pfront_check.c3) and was still failing builds on every
                // module-level lazy-init table in the stdlib.
                if (!mutable && d.kind == Nk.N_DECL_LET)
                {
                    r.diags.advisory_hint(pfront_core::Phase.PH_RESOLVE, 3008,
                                          s.line, s.col,
                                          "immutable binding: assignment to a binding not declared `mut`",
                                          "Pride allows this; `let mut` documents the intent",
                                          r.cur_file);
                }
            }
        }
        default:
            r.resolve_expr(s);
    }
}

// A `rewrite` block is parsed as a synthetic N_DECL_FN whose clauses are
// RULES, not function arms. In a rule, a bare lowercase identifier is a
// PATTERN METAVARIABLE that matches any subterm — it is not a reference to
// something in scope:
//
//     rewrite arith
//       | x + 0 ↦ x        -- `x` binds here, it does not resolve
//
// Resolving those as ordinary identifiers reported "unresolved name" for
// every metavariable in every rule, which made the whole documented rewrite
// syntax unusable. theory_trs matches them structurally and never consults
// the symbol table, so binding them locally is both correct and sufficient.
fn bool is_rewrite_decl(Node* f)
{
    if (f == null || f.kind != Nk.N_DECL_FN) { return false; }
    if ((f.flags & pfront_core::NF_SYNTHETIC) == 0) { return false; }
    // A rewrite block has clauses but no signature; a real function always
    // carries a type annotation.
    return f.type_ann == null;
}

// Declare every identifier appearing in a rule as a metavariable, so later
// occurrences on the right-hand side resolve to the same binder.
/*
 Free identifiers in a `pgen`/rewrite rule are the rule's metavariables: the
 LHS pattern names what to match, and everything else that is not a pattern
 binder is a metavariable the rule may use freely.

 The LHS is therefore the ONE place that does not get metavariables -- its
 names are bound by the pattern itself (bind_pattern), as ordinary binders.
 Declaring them here first made `[x : T]` declare `x` as a metavariable and
 then rebind it as a pattern binder, which the shadowing rule read as two
 bindings of one name in one scope: W3010 on a rule that writes `x` once.
 Patterns are recognised by kind, so the walk skips the LHS subtree while
 still reaching the guard, the `where` clause and the replacement.
*/
fn void Resolver.bind_metavars(Resolver* r, Node* n, int depth)
{
    if (n == null || depth > 200) { return; }
    if (pfront_core::is_pattern(n.kind)) { return; }
    if (n.kind == Nk.N_EXPR_IDENT && n.name_id != 0)
    {
        Sym* existing = r.scopes == null
                      ? null
                      : r.scopes.lookup(n.name_id, pfront_core::NS_VALUE);
        if (existing == null)
        {
            r.declare(n.name_id, pfront_core::SymKind.SYM_VALUE,
                      pfront_core::NS_VALUE, n, false);
        }
    }
    for (usz i = 0; i < n.child_count; i++)
    {
        r.bind_metavars(n.children[i], depth + 1);
    }
}

fn void Resolver.resolve_fn(Resolver* r, Node* f)
{
    if (f == null) { return; }
    Node* saved_fn = r.cur_fn;
    r.cur_fn = f;
    r.push_scope(f);

    if (is_rewrite_decl(f))
    {
        /*
         A `pgen` is parsed as the same synthetic N_DECL_FN as a rewrite
         but CAN carry type parameters:

             pgen mul_to_shift<T : Int> →
               [x : T, n : T] where [...] ↦ ...

         The rewrite path declared none, so `T` in the rule body was an
         unknown type name. Declare them in the block's own scope, before
         the per-rule scopes, so every rule sees them.
        */
        for (usz i = 0; i < f.child_count; i++)
        {
            Node* c = f.children[i];
            if (c != null && c.kind == Nk.N_DECL_TYPEPARAM && c.name_id != 0)
            {
                r.declare(c.name_id, pfront_core::SymKind.SYM_TYPEPARAM,
                          pfront_core::NS_TYPE, c, true);
            }
        }
        // One scope per rule: `x` in one rule is unrelated to `x` in the next.
        for (usz i = 0; i < f.child_count; i++)
        {
            Node* rule = f.children[i];
            if (rule == null || rule.kind != Nk.N_CLAUSE) { continue; }
            r.push_scope(rule);
            // The LHS pattern binds its own names (bind_pattern below); every
            // other child of the rule is where metavariables live.
            r.bind_pattern(rule.child(0));
            for (usz j = 1; j < rule.child_count; j++)
            {
                r.bind_metavars(rule.children[j], 0);
            }
            for (usz j = 1; j < rule.child_count; j++)
            {
                r.resolve_expr(rule.children[j]);
            }
            r.pop_scope();
        }
        r.pop_scope();
        r.cur_fn = saved_fn;
        return;
    }

    // Type parameters first, so the signature can mention them.
    for (usz i = 0; i < f.child_count; i++)
    {
        Node* c = f.children[i];
        if (c != null && c.kind == Nk.N_DECL_TYPEPARAM)
        {
            r.declare(c.name_id, pfront_core::SymKind.SYM_TYPEPARAM,
                      pfront_core::NS_TYPE, c, false);
        }
    }
    if (f.type_ann != null) { r.resolve_type(f.type_ann); }

    for (usz i = 0; i < f.child_count; i++)
    {
        Node* c = f.children[i];
        if (c == null) { continue; }
        switch (c.kind)
        {
            case N_DECL_TYPEPARAM:
                break;
            case N_DECL_PARAM:
            {
                if (c.type_ann != null) { r.resolve_type(c.type_ann); }
                r.bind_pattern(c.child(0));
            }
            case N_CLAUSE:
            {
                r.push_scope(c);
                r.bind_pattern(c.child(0));
                attach_param_types(f, c);
                for (usz j = 1; j < c.child_count; j++)
                {
                    Node* cc = c.children[j];
                    if (cc == null) { continue; }
                    if (cc.kind == Nk.N_GUARD) { r.resolve_expr(cc.child(0)); }
                    else { r.resolve_expr(cc); }
                }
                r.pop_scope();
            }
            case N_TY_EFFECT_ROW:
                r.resolve_type(c);
            case N_TY_WHERE:
                r.resolve_type(c);
            case N_DOC:
                break;
            default:
                r.resolve_expr(c);
        }
    }
    r.pop_scope();
    r.cur_fn = saved_fn;
}


/*
 Give each parameter PATTERN the type the SIGNATURE declares for it.

 Pride writes parameter types in the signature -- `fn f : (*S, i64) -> u8`
 -- and the names in a separate clause head -- `| (p, n) -> ...`. The two
 were never connected, so a `pat-ident` carried no type at all.

 That is why pfront_check.c3's field resolution was DEAD: it asks for
 `base.type_ann.resolved`, the base of `p.b` resolves to the `pat-ident`
 for `p`, and that pattern had no type_ann. Measured before this change:
 `field access : 0 lookups (0 hit, 0 miss)` on EVERY one of the 258
 standard-library modules, while stdlib/io.pie alone performs 325 field
 accesses. A pass that has never run once is not a pass.

 The shapes are regular, which is what makes this safe to do positionally:

   ty-fn                      clause
     <param type>               <pattern>
     ty-constraint              <body...>
       <result type>

 and for several parameters the param type is a `ty-tuple` whose children
 line up one-for-one with a `pat-tuple`'s children.

 Deliberately CONSERVATIVE. It attaches nothing unless the arity matches
 exactly, and it never overwrites a type_ann that is already there. Pride
 is untyped by design and the compiler must not start rejecting programs
 over a mismatch -- a clause whose pattern count disagrees with the
 signature is legal and simply gets no types, exactly as before.
*/
fn void attach_one_param_type(Node* pat, Node* ty)
{
    if (pat == null || ty == null) { return; }
    if (pat.type_ann != null) { return; }      // never overwrite
    pat.type_ann = ty;
}

fn void attach_param_types(Node* f, Node* clause)
{
    if (f == null || clause == null) { return; }
    if (f.type_ann == null || f.type_ann.kind != Nk.N_TY_FN) { return; }
    if (f.type_ann.child_count < 1) { return; }

    Node* ptype = f.type_ann.child(0);
    if (ptype == null || ptype.kind == Nk.N_TY_CONSTRAINT) { return; }

    // The clause's leading children are its patterns.
    usz npat = 0;
    for (usz i = 0; i < clause.child_count; i++)
    {
        Node* c = clause.children[i];
        if (c == null || !pfront_core::is_pattern(c.kind)) { break; }
        npat = npat + 1;
    }
    if (npat == 0) { return; }

    if (npat == 1)
    {
        Node* only = clause.child(0);
        if (only == null) { return; }
        /*
         `| (p, q) -> e` is ONE pat-tuple, and the signature's `(A, B)` is
         one ty-tuple. Line the two up element-wise when both are tuples
         of the same width; otherwise the single pattern takes the whole
         parameter type, which is right for `| p -> e` with `: *S -> u8`.
        */
        if (only.kind == Nk.N_PAT_TUPLE && ptype.kind == Nk.N_TY_TUPLE
            && only.child_count == ptype.child_count)
        {
            for (usz i = 0; i < only.child_count; i++)
            {
                attach_one_param_type(only.children[i], ptype.children[i]);
            }
            return;
        }
        attach_one_param_type(only, ptype);
        return;
    }

    // Several sibling patterns against a ty-tuple of the same width.
    if (ptype.kind == Nk.N_TY_TUPLE && ptype.child_count == npat)
    {
        for (usz i = 0; i < npat; i++)
        {
            attach_one_param_type(clause.children[i], ptype.children[i]);
        }
    }
}

// ── Top-level driver ────────────────────────────────────────────────────────
// True when a top-level declaration in `n` can be the callee of `x.name(...)`
// other than a free function: a method of an impl or interface, or a field of
// a struct (a function-valued field is called through the receiver). Those
// blocks are top-level declarations of a module.
fn bool decl_has_impl_method(Node* n, uint name)
{
    if (n == null) { return false; }
    for (usz i = 0; i < n.child_count; i++)
    {
        Node* blk = n.children[i];
        if (blk != null && blk.kind == Nk.N_DECL_STRUCT)
        {
            for (usz j = 0; j < blk.child_count; j++)
            {
                Node* f = blk.children[j];
                if (f != null && f.kind == Nk.N_DECL_FIELD && f.name_id == name) { return true; }
            }
        }
        if (blk == null || (blk.kind != Nk.N_DECL_IMPL && blk.kind != Nk.N_DECL_INTERFACE)) { continue; }
        for (usz j = 0; j < blk.child_count; j++)
        {
            Node* m = blk.children[j];
            if (m != null && m.kind == Nk.N_DECL_FN && m.name_id == name) { return true; }
        }
    }
    return false;
}

fn bool Resolver.impl_method_named(Resolver* r, uint name)
{
    if (r.cur_module != null && decl_has_impl_method(r.cur_module.ast, name)) { return true; }
    if (r.loader == null) { return false; }
    for (usz i = 0; i < r.loader.module_count; i++)
    {
        Mod* m = r.loader.modules[i];
        if (m != null && decl_has_impl_method(m.ast, name)) { return true; }
    }
    return false;
}

fn void Resolver.resolve_module(Resolver* r, Mod* m)
{
    if (m == null || m.ast == null) { return; }
    if (m.state == pfront_core::ModState.MOD_RESOLVED) { return; }
    m.state = pfront_core::ModState.MOD_RESOLVED;

    Mod* saved = r.cur_module;
    char* saved_file = r.cur_file;
    r.cur_module = m;
    r.cur_file = m.path;

    r.push_scope(m.ast);
    r.install_builtins();
    r.bind_imports(m.ast);
    r.hoist_decls(m.ast);

    for (usz i = 0; i < m.ast.child_count; i++)
    {
        Node* d = m.ast.children[i];
        if (d == null) { continue; }
        switch (d.kind)
        {
            case N_DECL_FN:
            case N_DECL_EXTERN_FN:
                r.resolve_fn(d);
            case N_DECL_STRUCT:
            case N_DECL_UNION:
            {
                r.push_scope(d);
                for (usz j = 0; j < d.child_count; j++)
                {
                    Node* fl = d.children[j];
                    if (fl == null) { continue; }
                    if (fl.kind == Nk.N_DECL_TYPEPARAM)
                    {
                        r.declare(fl.name_id, pfront_core::SymKind.SYM_TYPEPARAM,
                                  pfront_core::NS_TYPE, fl, false);
                    }
                }
                for (usz j = 0; j < d.child_count; j++)
                {
                    Node* fl = d.children[j];
                    if (fl != null && fl.kind == Nk.N_DECL_FIELD && fl.type_ann != null)
                    {
                        r.resolve_type(fl.type_ann);
                    }
                }
                r.pop_scope();
            }
            case N_DECL_ENUM:
            {
                r.push_scope(d);
                for (usz j = 0; j < d.child_count; j++)
                {
                    Node* v = d.children[j];
                    if (v == null) { continue; }
                    if (v.kind == Nk.N_DECL_TYPEPARAM)
                    {
                        r.declare(v.name_id, pfront_core::SymKind.SYM_TYPEPARAM,
                                  pfront_core::NS_TYPE, v, false);
                    }
                }
                for (usz j = 0; j < d.child_count; j++)
                {
                    Node* v = d.children[j];
                    if (v == null || v.kind != Nk.N_DECL_VARIANT) { continue; }
                    for (usz k = 0; k < v.child_count; k++)
                    {
                        Node* pt = v.children[k];
                        if (pt != null && pfront_core::is_type(pt.kind)) { r.resolve_type(pt); }
                        else if (pt != null) { r.resolve_expr(pt); }
                    }
                }
                r.pop_scope();
            }
            case N_DECL_TYPE:
            case N_DECL_NEWTYPE:
            {
                r.push_scope(d);
                for (usz j = 0; j < d.child_count; j++)
                {
                    Node* tp = d.children[j];
                    if (tp != null && tp.kind == Nk.N_DECL_TYPEPARAM)
                    {
                        r.declare(tp.name_id, pfront_core::SymKind.SYM_TYPEPARAM,
                                  pfront_core::NS_TYPE, tp, false);
                    }
                }
                // Mark the alias so its own right-hand side cannot resolve
                // back to it: `type File = fs.file.File` otherwise makes
                // File point at File. See resolve_path_type.
                Node* saved_td = r.cur_type_decl;
                r.cur_type_decl = d;
                if (d.type_ann != null) { r.resolve_type(d.type_ann); }
                r.cur_type_decl = saved_td;
                r.pop_scope();
            }
            case N_DECL_EFFECT:
            {
                r.push_scope(d);
                for (usz j = 0; j < d.child_count; j++)
                {
                    Node* op = d.children[j];
                    if (op == null || op.kind != Nk.N_DECL_EFFECT_OP) { continue; }
                    for (usz k = 0; k < op.child_count; k++)
                    {
                        r.resolve_type(op.children[k]);
                    }
                }
                r.pop_scope();
            }
            case N_DECL_INTERFACE:
            case N_DECL_IMPL:
            {
                r.push_scope(d);
                // `Self` names the implementing type and is in scope for the
                // whole body:
                //     interface Add
                //       fn add : (Self, Self) -> Self
                // Nothing declared it, so every mention resolved to nothing
                // and reported "unknown type name" — which made every
                // interface in the stdlib fail on its own signature.
                //
                // Bind it to the declaration itself. For an `impl` that is
                // the concrete type; for an `interface` it is the abstract
                // one, which is exactly the distinction `Self` expresses.
                uint self_id = r.interner.intern("Self", 4);
                r.declare(self_id, pfront_core::SymKind.SYM_TYPE,
                          pfront_core::NS_TYPE, d, false);
                for (usz j = 0; j < d.child_count; j++)
                {
                    Node* c = d.children[j];
                    if (c == null) { continue; }
                    if (c.kind == Nk.N_DECL_FN) { r.resolve_fn(c); }
                    else if (pfront_core::is_type(c.kind)) { r.resolve_type(c); }
                }
                r.pop_scope();
            }
            case N_DECL_LET:
            case N_DECL_CONST:
            case N_DECL_STATIC:
            {
                for (usz j = 0; j < d.child_count; j++)
                {
                    Node* c = d.children[j];
                    if (c != null && !pfront_core::is_pattern(c.kind)) { r.resolve_expr(c); }
                }
                if (d.type_ann != null) { r.resolve_type(d.type_ann); }
                // A top-level `let` carries its annotation on the PATTERN
                // (`let x : T = ...` -> pat-ident : T), which only the
                // statement-level N_DECL_LET case resolves via bind_pattern.
                // The top-level pass used to skip it, so an enum-typed
                // global's `Color` stayed unresolved and lowered as an
                // empty type (B07c, P015). Resolve ONLY the annotation here
                // — calling bind_pattern would declare a second symbol whose
                // decl is the pattern node, and lookups would then find that
                // instead of the N_DECL_LET the global read path requires.
                Node* lp = d.child(0);
                if (d.kind == Nk.N_DECL_LET && lp != null && lp.type_ann != null)
                {
                    r.resolve_type(lp.type_ann);
                }
            }
            case N_USE:
            case N_DOC:
                break;
            case N_MODULE:
            {
                /*
                 An in-file `mod NAME` is resolved TWICE on purpose:

                   1. in a scope of its own, so its body resolves against its own
                      declarations (correct for resolution), and
                   2. again in the CONTAINER's scope, so the declarations are also
                      visible to siblings that never import anything.

                 Only the second pass makes `a::f(x)` -- and a plain `f(x)` from a
                 sibling -- resolve; without it the module's contents existed only
                 inside itself and every cross-module reference in one file failed
                 with "undefined name". Name binding is idempotent, and `declare`
                 compares declarations, so the repeat records usage rather than
                 raising W3010 against itself.
                */
                /*
                 The body resolves ONCE, in a scope of its own, so its clauses see
                 their own declarations. Its contents are then NOT re-declared in
                 the container -- doing that resolved every clause a second time,
                 rebinding the parameter patterns to fresh symbols and losing the
                 `used` mark the first pass had set, so `| n -> n` reported W4001
                 "unused binding" on a parameter that was returned.
                 What the container needs is only the MODULE NAME: a sibling's
                 `a::f(x)` then resolves through try_resolve_qualified_call's
                 inline-mod branch, which looks the member up in the AST this
                 symbol carries.
                */
                r.push_scope(d);
                r.hoist_decls(d);
                for (usz j = 0; j < d.child_count; j++)
                {
                    Node* c = d.children[j];
                    if (c != null && c.kind == Nk.N_DECL_FN) { r.resolve_fn(c); }
                }
                r.pop_scope();
                /*
                 Make the MODULE NAME visible to the container, which the symbol
                 has to be created in -- r.scopes is the module's own scope inside
                 the block above. Prepending to the container scope copies its
                 bindings so nothing already resolved there changes; the module
                 symbol then lives in BOTH the container and the popped scope,
                 which is harmless because a name can only resolve to it.
                */
                if (d.name_id != 0 && r.scopes != null)
                {

                    r.declare(d.name_id, pfront_core::SymKind.SYM_MODULE,
                              pfront_core::NS_TYPE, d, false);
                }
            }
            default:
                r.resolve_stmt(d);
        }
    }
    r.pop_scope();
    r.cur_module = saved;
    r.cur_file = saved_file;
}

// Resolve every loaded module, dependencies first.
fn void Resolver.resolve_all(Resolver* r)
{
    // Collect exports for every module before resolving any of them, so that
    // import order does not matter and cycles still see each other's symbols.
    for (usz i = 0; i < r.loader.module_count; i++)
    {
        r.collect_exports(r.loader.modules[i]);
    }
    // Resolve in reverse load order: dependencies were appended after their
    // requester, so this visits leaves first.
    usz n = r.loader.module_count;
    for (usz i = n; i > 0; i--)
    {
        r.resolve_module(r.loader.modules[i - 1]);
    }
}

// ── Reporting ───────────────────────────────────────────────────────────────
fn void Resolver.report(Resolver* r)
{
    printf("  modules loaded   : %d\n", (int)r.loader.module_count);
    printf("  files read       : %d\n", (int)r.loader.files_read);
    printf("  names resolved   : %d\n", (int)r.resolved_count);
    printf("  names unresolved : %d\n", (int)r.unresolved_count);
    printf("  builtin hits     : %d\n", (int)r.builtin_hits);
}

fn void Loader.report(Loader* l)
{
    printf("  === module graph (%d modules) ===\n", (int)l.module_count);
    for (usz i = 0; i < l.module_count; i++)
    {
        Mod* m = l.modules[i];
        char* nm = l.interner.text(m.name_id);
        printf("    [%d] %s  (%d imports, %d bytes)\n",
               (int)i, nm == null ? (char*)"<entry>" : nm,
               (int)m.import_count, (int)m.source_len);
    }
}
