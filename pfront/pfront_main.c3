// ============================================================================
// pfront_main.c3 — driver for the new front end (part 4)
// ----------------------------------------------------------------------------
// Usage:
//   pfront <file.pie> [options]
//     -I <dir>      add a module search root (repeatable)
//     --dump-ast    print the resolved AST
//     --dump-mods   print the module graph
//     --quiet       diagnostics + summary only
//     --sweep <dir> compile every .pie under <dir>, print ok/fail totals
//
// Exit codes:
//   0  clean
//   1  warnings only
//   2  errors  <- unresolved imports land here, unlike the old front end
// ============================================================================

module pfront_main;

// The version every Pride tool reports. `VERSION` at the repository root is the
// canonical copy: this constant, `air4`'s compile-time stamp and the release
// tag are checked against it by `make test-version` (part of `make test`) and
// by the release workflow, so a bump that misses one of them fails a gate
// instead of shipping a lying banner.
const String PRIDE_VERSION = "0.0.1-alpha.1";

import pfront_lex;
import pfront_core;
import pfront_defassign;
import pfront_pureresult;
import pfront_parse;
import pfront_resolve;
import pfront_ext;
import pfront_exhaust;
import pfront_sema;
import pfront_flow;
import pfront_ovf;
import theory_check;
import pfront_fmt;
import theory_irdl;
import theory_egraph;
import pfront_source;
import pfront_types;
import pfront_obligation;
import theory_gate;
import pfront_typequery;
import pfront_typetrail;
import pfront_infer;
import pfront_narrow;
import pfront_check;
import pfront_dump;
import pfront_constfold;
import pfront_interp;
import pfront_sccp;
import air4_emit;
import air4_verify;
import air4_read;
import air4_write;
import air4_pass;
import air4_llvm;
import theory_subtype_tt;

bool g_air_failed = false;       // AIR allocation/lowering failed; no usable .air was published
extern fn void* malloc(usz size);
extern fn void  free(void* ptr);
extern fn int   printf(char* fmt, ...);
extern fn int   strncmp(char* a, char* b, usz n);
extern fn void* opendir(char* path);
extern fn int   closedir(void* dir);
extern fn int   remove(char* path);
extern fn long  clock();
const long STAGE_CLOCKS_PER_MS = 1000;   // clock() ticks per ms (Linux: 1e6/s)
extern fn int   fork();
extern fn int   waitpid(int pid, int* status, int options);
extern fn void  exit(int code);
extern fn void* fopen(char* path, char* mode);
extern fn int   fseek(void* stream, long offset, int whence);
extern fn long  ftell(void* stream);
extern fn usz   fread(void* ptr, usz size, usz nmemb, void* stream);
extern fn int   fwrite(void* ptr, usz size, usz n, void* f);
extern fn char* fgets(char* buf, int n, void* stream);
extern fn int   fclose(void* stream);

// Module-scoped consts are not re-exported across modules in this dialect;
// air_roundtrip.c3 redeclares the same value for the same reason. Keep the two
// in step with air.c3's AIR_PATH_MAX.
const usz PF_AIR_PATH_MAX = 4096;

alias Node = pfront_core::PNode;
alias Nk   = pfront_core::NodeKind;

fn usz slen(char* s)
{
    if (s == null) { return 0; }
    usz n = 0;
    while (s[n] != 0) { n = n + 1; }
    return n;
}

fn bool streq(char* a, char* b)
{
    usz la = slen(a);
    usz lb = slen(b);
    if (la != lb) { return false; }
    for (usz i = 0; i < la; i++) { if (a[i] != b[i]) { return false; } }
    return true;
}

// remove_stale_artifact — delete the .air a REFUSED emit would have written.
//
// The artifact is only written for a program that compiled, which is right. But
// returning early left the previous run's artifact untouched: same path, same
// size, nothing to tell it apart. Nothing in the tree compares mtimes, so a
// consumer opens FILE.air and reads a program that does not match the source it
// just failed to compile.
//
// `suffix` is ".air" for the 2.2 artifact and ".low.air" for the 3.0 one; both
// replace the source extension, and neither appends to it. Returns true when a
// stale file was actually removed, so the caller can say so.
fn bool remove_stale_artifact(char* path, char* suffix)
{
    // `-` means stdout: no file exists, and remove("-") must not run.
    if (path == null || path[0] == 0) { return false; }
    if (path[0] == '-' && path[1] == 0) { return false; }
    char[PF_AIR_PATH_MAX] buf;
    usz n = 0; usz dot = 0; bool has_dot = false;
    while (path[n] != 0 && n < PF_AIR_PATH_MAX - 16)
    {
        if (path[n] == '.') { dot = n; has_dot = true; }
        if (path[n] == '/') { has_dot = false; }
        n = n + 1;
    }
    usz stem = has_dot ? dot : n;
    usz sfx = slen(suffix);
    if (stem + sfx + 1 >= PF_AIR_PATH_MAX) { return false; }
    for (usz i = 0; i < stem; i++) { buf[i] = path[i]; }
    for (usz i = 0; i <= sfx; i++) { buf[stem + i] = suffix[i]; }
    return remove(&buf[0]) == 0;
}

// ── AST dump ────────────────────────────────────────────────────────────────
fn void indent_by(int n)
{
    for (int i = 0; i < n; i++) { printf("  "); }
}

fn void dump_node(Node* n, pfront_core::Interner* it, int depth)
{
    if (n == null || depth > 40) { return; }
    indent_by(depth);
    printf("%s", pfront_core::kind_name(n.kind));
    if (n.name_id != 0)
    {
        char* nm = it.text(n.name_id);
        if (nm != null) { printf(" '%s'", nm); }
    }
    if (n.kind == Nk.N_EXPR_INT) { printf(" = %llu", n.p.ival); }
    if (n.kind == Nk.N_EXPR_BOOL) { printf(" = %s", n.p.ival != 0 ? "true" : "false"); }
    if (n.resolved != null)
    {
        printf("  -> %s", pfront_core::kind_name(n.resolved.kind));
        if (n.resolved.name_id != 0)
        {
            char* rn = it.text(n.resolved.name_id);
            if (rn != null) { printf(" '%s'", rn); }
        }
    }
    else if (n.kind == Nk.N_EXPR_IDENT)
    {
        // A module-path segment (the `lib` in `lib.add(x)`) names a MODULE,
        // not a value, so it has no declaration to point at. The resolver
        // flags it NF_RESOLVED to say "handled, deliberately no target".
        // Printing UNRESOLVED for it made a correct build look broken.
        if ((n.flags & pfront_core::NF_RESOLVED) != 0) { printf("  [module]"); }
        else { printf("  [UNRESOLVED]"); }
    }
    if ((n.flags & pfront_core::NF_PUB) != 0) { printf(" +pub"); }
    if ((n.flags & pfront_core::NF_MUT) != 0) { printf(" +mut"); }
    printf("  (%d:%d)\n", n.line, n.col);
    if (n.type_ann != null)
    {
        indent_by(depth + 1);
        printf(": type\n");
        dump_node(n.type_ann, it, depth + 2);
    }
    for (usz i = 0; i < n.child_count; i++)
    {
        dump_node(n.children[i], it, depth + 1);
    }
}

// ── AST integrity check ─────────────────────────────────────────────────────
// Verifies the invariants the parser promises, so a structural bug shows up
// here rather than as mysterious behaviour three passes downstream.
struct Verifier
{
    usz nodes;
    usz bad_parent;
    usz null_children;
    usz unresolved_idents;
    usz resolved_idents;
    usz orphan_types;
    int max_depth;
}

fn void Verifier.init(Verifier* v)
{
    v.nodes = 0;
    v.bad_parent = 0;
    v.null_children = 0;
    v.unresolved_idents = 0;
    v.resolved_idents = 0;
    v.orphan_types = 0;
    v.max_depth = 0;
}

fn void Verifier.walk(Verifier* v, Node* n, Node* expect_parent, int depth)
{
    if (n == null) { return; }
    if (depth > 200) { return; }
    v.nodes = v.nodes + 1;
    if (depth > v.max_depth) { v.max_depth = depth; }
    if (expect_parent != null && n.parent != expect_parent) { v.bad_parent = v.bad_parent + 1; }
    if (n.kind == Nk.N_EXPR_IDENT)
    {
        // A module-path PREFIX (`os` in `os.linux.malloc(n)`) names a module,
        // not a value, so it has no declaration to point `resolved`/`sym` at.
        // The resolver records that it was accounted for by setting
        // NF_RESOLVED (see mark_chain_resolved). Counting purely on the two
        // pointers reported 3,389 phantom "unresolved" identifiers across the
        // stdlib while the compiler emitted ZERO errors -- a number that
        // invited exactly the wrong conclusion about front-end health.
        bool accounted = n.resolved != null || n.sym != null
                      || (n.flags & pfront_core::NF_RESOLVED) != 0;
        if (!accounted) { v.unresolved_idents = v.unresolved_idents + 1; }
        else { v.resolved_idents = v.resolved_idents + 1; }
    }
    if (pfront_core::is_type(n.kind) && n.kind == Nk.N_TY_NAME)
    {
        if (n.resolved == null && n.sym == null) { v.orphan_types = v.orphan_types + 1; }
    }
    for (usz i = 0; i < n.child_count; i++)
    {
        if (n.children[i] == null) { v.null_children = v.null_children + 1; continue; }
        v.walk(n.children[i], n, depth + 1);
    }
    if (n.type_ann != null) { v.walk(n.type_ann, null, depth + 1); }
}

fn void Verifier.report(Verifier* v)
{
    printf("  ast nodes        : %d\n", (int)v.nodes);
    printf("  max depth        : %d\n", v.max_depth);
    printf("  idents resolved  : %d\n", (int)v.resolved_idents);
    printf("  idents unresolved: %d\n", (int)v.unresolved_idents);
    printf("  unbound ty-names : %d\n", (int)v.orphan_types);
    printf("  broken parents   : %d\n", (int)v.bad_parent);
    printf("  null children    : %d\n", (int)v.null_children);
}

// ── Compile one file ────────────────────────────────────────────────────────
struct RunResult
{
    usz errors;
    usz warnings;
    usz modules;
    usz nodes;
    usz resolved;
    usz unresolved;
    bool ok;
}

bool g_do_fix = false;

// ── --fix: apply the diagnostics' machine-applicable edits ──────────────────
// Phase 3a slice 2. Slice 1 gave every suggestion a structured carrier
// (Diag.fixit_*); this consumes it: the edits are applied to the INPUT FILE
// and the result written back in place. Imports are never rewritten -- a fix
// belongs to the file the owner pointed the compiler at -- and an edit whose
// region overlaps one already claimed is skipped rather than spliced.
struct FixEdit
{
    usz      off;      // byte offset of the region, in the input file
    usz      width;    // bytes replaced (0 = pure insertion)
    char[160] text;    // replacement text
    usz      tlen;
    int      line;
    int      col;
    bool     skipped;
}

const usz FIX_MAX_EDITS = 64;

fn void fix_apply(pfront_core::DiagBag* d, pfront_source::SourceMap* m, char* path)
{
    // The input file as the SourceMap holds it: its text, line table, length.
    pfront_source::SourceFile* sf = null;
    for (usz i = 0; i < m.file_count; i++)
    {
        pfront_source::SourceFile* f = &m.files[i];
        if (path_eq(f.path, path)) { sf = f; break; }
    }
    if (sf == null) { printf("fix: input file is not in the source map; nothing to fix\n"); return; }

    FixEdit[FIX_MAX_EDITS] edits;
    usz ne = 0;
    for (usz i = 0; i < d.count && ne < FIX_MAX_EDITS; i++)
    {
        pfront_core::Diag* dg = &d.items[i];
        if (!dg.has_fixit || dg.fixit_text == null) { continue; }
        if (!path_eq(dg.file, path)) { continue; }
        if (dg.fixit_line <= 0) { continue; }
        usz li = (usz)(dg.fixit_line - 1);
        if (li >= sf.line_count) { continue; }
        uint ls = sf.line_start(li);
        uint le = sf.line_end(li);
        // fixit_col is the same 1-based BYTE column the diagnostics record.
        usz off = (usz)ls + (usz)(dg.fixit_col > 0 ? dg.fixit_col - 1 : 0);
        if (off > (usz)le) { off = le; }
        if (off + dg.fixit_width > sf.len) { continue; }
        usz tl = 0;
        while (dg.fixit_text[tl] != 0 && tl < 159) { tl = tl + 1; }
        edits[ne].off = off;
        edits[ne].width = (usz)dg.fixit_width;
        pfront_core::memcpy(&edits[ne].text[0], dg.fixit_text, tl);
        edits[ne].text[tl] = 0;
        edits[ne].tlen = tl;
        edits[ne].line = dg.fixit_line;
        edits[ne].col = dg.fixit_col;
        edits[ne].skipped = false;
        ne = ne + 1;
    }
    if (ne == 0) { printf("fix: nothing machine-applicable to apply\n"); return; }

    // Highest offset first: applying back to front keeps every earlier
    // offset valid, and `cur_end` fences the region a previous (later-in-file)
    // edit already claimed.
    for (usz i = 1; i < ne; i++)
    {
        FixEdit key = edits[i];
        usz j = i;
        while (j > 0 && edits[j - 1].off < key.off) { edits[j] = edits[j - 1]; j = j - 1; }
        edits[j] = key;
    }
    usz delta = 0;
    for (usz i = 0; i < ne; i++) { delta = delta + edits[i].tlen - edits[i].width; }
    usz new_len = sf.len + delta;
    char* buf = (char*)malloc(new_len + 1);
    if (buf == null) { printf("fix: out of memory\n"); return; }

    usz cur_end = sf.len;   // source bytes after this are already copied
    usz cur_w = new_len;    // write cursor in the new buffer
    usz applied = 0;
    usz skipped = 0;
    for (usz i = 0; i < ne; i++)
    {
        FixEdit* e = &edits[i];
        if (e.off + e.width > cur_end) { e.skipped = true; skipped = skipped + 1; continue; }
        usz tail = cur_end - (e.off + e.width);
        if (tail > 0) { pfront_core::memcpy(&buf[cur_w - tail], &sf.text[e.off + e.width], tail); }
        cur_w = cur_w - tail;
        if (e.tlen > 0) { pfront_core::memcpy(&buf[cur_w - e.tlen], &e.text[0], e.tlen); }
        cur_w = cur_w - e.tlen;
        cur_end = e.off;
        applied = applied + 1;
    }
    if (cur_end > 0) { pfront_core::memcpy(&buf[0], &sf.text[0], cur_end); }

    void* f = fopen(path, "wb");
    if (f == null)
    {
        printf("fix: cannot write %s\n", path);
        free((void*)buf);
        return;
    }
    fwrite(&buf[0], 1, new_len, f);
    fclose(f);
    free((void*)buf);
    if (skipped > 0)
    {
        printf("fix: applied %d edit(s), skipped %d (overlap) in %s\n",
               (int)applied, (int)skipped, path);
    }
    else
    {
        printf("fix: applied %d edit(s) to %s\n", (int)applied, path);
    }
    for (usz i = 0; i < ne; i++)
    {
        FixEdit* e = &edits[i];
        if (e.skipped) { continue; }
        printf("  line %d:%d %s (%d bytes)", e.line, e.col,
               e.width == 0 ? "insert" : e.tlen == 0 ? "delete" : "replace",
               (int)(e.tlen - e.width));
        if (e.tlen > 0) { printf(" -> `%s`", &e.text[0]); }
        printf("\n");
    }
}

// Diagnostics record (line, col) in the file they came from. Convert that back
// into a global span so the renderer can locate the snippet. Falls back to a
// zero span when the file is not in the map, which the renderer handles.
fn pfront_source::Span span_for_diag(pfront_source::SourceMap* m, pfront_core::Diag* d)
{
    if (m == null || d.file == null) { return pfront_source::span_empty(); }
    for (usz i = 0; i < m.file_count; i++)
    {
        pfront_source::SourceFile* f = &m.files[i];
        if (!path_eq(f.path, d.file)) { continue; }
        if (d.line <= 0) { return pfront_source::span_empty(); }
        usz li = (usz)(d.line - 1);
        if (li >= f.line_count) { return pfront_source::span_empty(); }
        uint ls = f.line_start(li);
        uint le = f.line_end(li);
        // d.col is a 1-based BYTE column as recorded by the lexer.
        uint off = ls + (uint)(d.col > 0 ? d.col - 1 : 0);
        if (off > le) { off = le; }
        uint start = f.base_offset + off;
        // Highlight to the end of the current token-ish run for a useful caret.
        uint stop = off;
        while (stop < le)
        {
            char ch = f.text[stop];
            bool wordy = (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')
                      || (ch >= '0' && ch <= '9') || ch == '_';
            if (!wordy) { break; }
            stop = stop + 1;
        }
        if (stop == off) { stop = off + 1 <= le ? off + 1 : le; }
        return pfront_source::span_make(start, f.base_offset + stop);
    }
    return pfront_source::span_empty();
}

fn bool path_eq(char* a, char* b)
{
    if (a == null || b == null) { return false; }
    usz i = 0;
    while (a[i] != 0 && b[i] != 0)
    {
        if (a[i] != b[i]) { return false; }
        i = i + 1;
    }
    return a[i] == 0 && b[i] == 0;
}

// Upper bound on imported module roots handed to the AIR 4 emitter.
const usz MAX_IMP = 1024;

// ── Module search roots ─────────────────────────────────────────────────────
// The loader resolves an import by trying, for each root: <root>/a/b/c.pie,
// <root>/a/b/c/mod.pie, <root>/a/b/c and the last-segment form. Roots used to
// be the literal strings "." and "stdlib" — relative to the PROCESS cwd — so
// compiling a file from any directory other than the repo root could not find
// `prelude`. That mattered more than it looks: the loader injects a synthetic
// `use 'prelude'` into every module it reads, so a file with NO imports at all
// reported two import errors (E2002 cannot find module / E3001 unresolved
// import) when run from /tmp, and a binary was still produced.
//
// dir_of returns the directory part of a path as "<dir>", "." when there is no
// separator (a bare filename is in the cwd), and "" when path is null.
fn char* dir_of(char* path)
{
    if (path == null) { return (char*)""; }
    long cut = -1;
    long i = 0;
    while (path[i] != 0) { if (path[i] == '/') { cut = i; } i++; }
    if (cut < 0) { return (char*)"."; }
    if (cut == 0) { return (char*)"/"; }
    // NOTE: a static buffer would be clobbered by a second call, so copy.
    char* out = (char*)malloc((usz)cut + 1);
    if (out == null) { return (char*)"."; }
    long j = 0;
    while (j < cut) { out[j] = path[j]; j++; }
    out[cut] = 0;
    return out;
}

// join2 — "<a>/<b>", allocated. ""
fn char* join2(char* a, char* b)
{
    if (a == null) { return (char*)""; }
    if (b == null) { b = (char*)""; }
    long la = 0; while (a[la] != 0) { la++; }
    long lb = 0; while (b[lb] != 0) { lb++; }
    bool slash = (la > 0 && a[la - 1] != '/');
    char* out = (char*)malloc((usz)(la + lb + 2));
    if (out == null) { return (char*)""; }
    long j = 0;
    while (j < la) { out[j] = a[j]; j++; }
    if (slash) { out[j] = '/'; j++; }
    long k = 0;
    while (k < lb) { out[j + k] = b[k]; k++; }
    out[j + lb] = 0;
    return out;
}

// add_root_unique — add a root unless null/empty or already present, so the
// search order stays predictable.
fn void add_root_unique(pfront_resolve::Loader* ld, char** roots, usz* n, char* r)
{
    if (ld == null || r == null || r[0] == 0) { return; }
    for (usz i = 0; i < *n; i++)
    {
        char* a = roots[i]; char* b = r;
        usz j = 0; bool eq = true;
        while (a[j] != 0 && b[j] != 0) { if (a[j] != b[j]) { eq = false; break; } j++; }
        if (eq && a[j] == 0 && b[j] == 0) { return; }
    }
    if (*n >= 16) { return; }
    roots[*n] = r; *n = *n + 1;
    ld.add_root(r);
}

// Shared, pre-parsed compiler state for --batch: arena, interner,
// diagnostics bag, loader and source map are created once and inherited by
// every forked child copy-on-write, so the implicit stdlib chain
// (prelude -> mem -> os.linux -> os.linux.syscalls) is parsed once per
// PROCESS instead of once per file. Children mutate only their own copies.
struct CompileState
{
    pfront_core::Arena*       arena;
    pfront_core::Interner*    it;
    pfront_core::DiagBag*     diags;
    pfront_resolve::Loader*   ld;
    pfront_source::SourceMap* smap;
}

fn CompileState* cs_create(char*[] roots, usz root_count)
{
    CompileState* cs = (CompileState*)malloc(CompileState::size);
    if (cs == null) { return null; }
    cs.smap = null;
    cs.arena = (pfront_core::Arena*)malloc(pfront_core::Arena::size);
    if (cs.arena == null) { free((void*)cs); return null; }
    if (!cs.arena.init()) { free((void*)cs.arena); free((void*)cs); return null; }
    cs.it = (pfront_core::Interner*)malloc(pfront_core::Interner::size);
    if (cs.it == null)
    {
        cs.arena.destroy();
        free((void*)cs.arena);
        free((void*)cs);
        return null;
    }
    cs.it.init(cs.arena);
    cs.diags = (pfront_core::DiagBag*)malloc(pfront_core::DiagBag::size);
    if (cs.diags == null)
    {
        cs.arena.destroy();
        free((void*)cs.arena);
        free((void*)cs.it);
        free((void*)cs);
        return null;
    }
    cs.diags.init();
    cs.ld = (pfront_resolve::Loader*)malloc(pfront_resolve::Loader::size);
    if (cs.ld == null)
    {
        cs.arena.destroy();
        free((void*)cs.arena);
        free((void*)cs.it);
        free((void*)cs.diags);
        free((void*)cs);
        return null;
    }
    cs.ld.init(cs.arena, cs.it, cs.diags);
    cs.smap = (pfront_source::SourceMap*)malloc(pfront_source::SourceMap::size);
    if (cs.smap != null) { cs.smap.init(cs.arena); cs.ld.attach_source_map(cs.smap); }
    for (usz i = 0; i < root_count; i++) { cs.ld.add_root(roots[i]); }
    return cs;
}

fn void cs_destroy(CompileState* cs)
{
    if (cs == null) { return; }
    free((void*)cs.ld);
    free((void*)cs.diags);
    free((void*)cs.it);
    cs.arena.destroy();
    free((void*)cs.arena);
    free((void*)cs);
}

// Parse the implicit stdlib chain once, before any fork. Only the roots the
// invocation shares (user -I plus the conventional ". stdlib" pair) are
// installed here; each child still adds its own file-directory and exe roots
// in the original order, so single-file resolution semantics are unchanged.
fn CompileState* cs_prewarm(char*[] roots, usz root_count)
{
    CompileState* cs = cs_create(roots, root_count);
    if (cs == null) { return null; }
    uint prelude_id = cs.it.intern((char*)"prelude", 7);
    pfront_core::Module* m = cs.ld.load(prelude_id, 0, 0, (char*)"batch prewarm");
    if (m == null || cs.diags.error_count > 0)
    {
        printf("batch: cannot pre-load the stdlib chain from the given roots\n");
        printf("batch: run from the repository root or pass -I <stdlib dir>\n");
        cs_destroy(cs);
        return null;
    }
    return cs;
}

// Post-compile summary + exit code, shared by the single-file path and each
// --batch child so both report identically.
fn int finish_run(RunResult rr, char* input, bool fmt_out, bool quiet)
{
    // --fmt and --emit-api are views: their output IS the result, so neither
    // gets a summary trailer.
    if (!fmt_out && !g_emit_api)
    {
        if (!quiet)
        {
            printf("=== summary ===\n");
            printf("  modules   : %d\n", (int)rr.modules);
            printf("  errors    : %d\n", (int)rr.errors);
            printf("  warnings  : %d\n", (int)rr.warnings);
        }
        else
        {
            printf("%s: errors=%d warnings=%d modules=%d\n",
                   input, (int)rr.errors, (int)rr.warnings, (int)rr.modules);
        }
    }
    if (rr.errors > 0) { return 2; }
    if (g_air_failed) { return 3; }
    if (rr.warnings > 0) { return 1; }
    return 0;
}

fn RunResult compile_one(char* path, char*[] roots, usz root_count, char* exe_dir,
                         bool dump_ast, bool dump_mods, bool verify, bool quiet,
                         bool rich, int context_lines, bool strict_types,
                         bool report_dead, bool strict_vis, bool run_theory,
                         bool lint, bool optimize, int opt_level,
                         bool emit_ast, bool emit_sexp, bool time_passes,
                         bool dump_cfg, bool emit_air4, bool emit_cps, bool emit_dtree,
                         bool fmt_out, bool print_src, char* out_path,
                         bool deny_leaks, CompileState* pre)
{
    RunResult rr;
    rr.errors = 0; rr.warnings = 0; rr.modules = 0;
    rr.nodes = 0; rr.resolved = 0; rr.unresolved = 0; rr.ok = false;
    // --time-passes: coarse stage wall clock, printed as each stage ends.
    long stg_t = time_passes ? clock() : 0;
    if (time_passes) { printf("=== stage timing (ms) ===\n"); }

    CompileState* cs = pre;
    bool owns_state = false;
    if (cs == null)
    {
        cs = cs_create(roots, root_count);
        if (cs == null) { return rr; }
        owns_state = true;
    }
    pfront_core::Arena* arena = cs.arena;
    pfront_core::Interner* it = cs.it;
    pfront_core::DiagBag* diags = cs.diags;
    pfront_resolve::Loader* ld = cs.ld;
    pfront_source::SourceMap* smap = cs.smap;
    // Pride is untyped. Type/mutability advice is OFF unless `--lint` asks.
    diags.advisories = lint;

    // Promotion is the final semantic verdict, not a reporting-only epilogue:
    // it must run before either AIR profile decides whether the source compiled.
    theory_gate::Gate tg;
    tg.init();
    tg.attach(diags);
    tg.deny_leaks = deny_leaks;
    theory_gate::GateVerdict tgv = theory_gate::GateVerdict.GATE_QUIET;
    bool tg_promoted = false;

    // Shared roots were installed by cs_create; the per-file roots below are
    // added on top in the original order.
    char*[16] extra; usz extra_n = 0;
    add_root_unique(ld, &extra[0], &extra_n, dir_of(path));
    // The entry's PARENT directory, last of the source roots: a multi-file
    // app laid out as `tokei/{main,model,scanner,...}.pie` names its parts
    // `tokei.model` ... so `use tokei.model` from inside tokei/ needs the
    // app ROOT (the parent) on the search path, not the file's own
    // directory. examples/tokei was exactly this shape: running any part
    // from its own directory reported "cannot find module for this import"
    // for all five sibling imports while the app compiled fine from the
    // parent. Low priority -- every earlier root wins a name collision.
    {
        char* ed = dir_of(path);
        if (ed != null && ed[0] != 0)
        {
            char* pd = dir_of(ed);
            if (pd != null && pd[0] != 0) { add_root_unique(ld, &extra[0], &extra_n, pd); }
        }
    }
    if (exe_dir != null && exe_dir[0] != 0)
    {
        add_root_unique(ld, &extra[0], &extra_n, join2(exe_dir, "stdlib"));
        add_root_unique(ld, &extra[0], &extra_n, join2(exe_dir, "../stdlib"));
        add_root_unique(ld, &extra[0], &extra_n, exe_dir);
    }

    pfront_core::Module* entry = ld.load_entry(path);
    if (time_passes)
    {
        printf("  %-16s %5d ms\n", "load", (int)((clock() - stg_t) / STAGE_CLOCKS_PER_MS));
        stg_t = clock();
    }

    // --fmt: canonical source printing. Runs BEFORE resolution so the printed
    // form keeps source sugar (generic instantiation, pgen rules, rewrite
    // blocks) that resolution rewrites away. Only a clean parse formats --
    // a file with errors falls through to the normal reporting path, which
    // exits 2 with the usual diagnostics and NO formatted output.
    if (fmt_out)
    {
        if (diags.error_count == 0 && entry != null && entry.ast != null)
        {
            pfront_fmt::Fmt fm;
            fm.init(it);
            fm.top(entry.ast);
            printf("%.*s", (int)fm.len, fm.out);
            int u = fm.unhandled;
            fm.deinit();
            if (u > 0)
            {
                printf("fmt: %d unhandled node kind(s) printed as marker comments\n", u);
                rr.ok = false;
                rr.errors = 1;
                return rr;
            }
            rr.ok = true;
            return rr;
        }
        // errors>0: fall through -- the pipeline below reports them, rc=2.
    }

    // --emit-api: the contract view. Like --fmt it runs on the parsed tree
    // before resolution: NF_PUB and the attribute table are parse-time facts,
    // and the contract must show what the SOURCE promises. Parse errors fall
    // through to the normal reporting path (rc=2) with no partial contract.
    if (g_emit_api)
    {
        if (diags.error_count == 0 && entry != null && entry.ast != null)
        {
            pfront_dump::emit_api(entry.ast, it, path);
            printf("%s", pfront_dump::print_buffer());
            rr.ok = true;
            return rr;
        }
        // errors>0: fall through
    }

    pfront_resolve::Resolver* rs =
        (pfront_resolve::Resolver*)malloc(pfront_resolve::Resolver::size);
    if (rs != null)
    {
        rs.init(arena, it, diags, ld);
        rs.resolve_all();
        rr.resolved = rs.resolved_count;
        rr.unresolved = rs.unresolved_count;
    }

    if (dump_mods) { ld.report(); }

    if (dump_ast && entry != null && entry.ast != null)
    {
        printf("=== AST (%s) ===\n", path);
        dump_node(entry.ast, it, 0);
    }

    // Only the AST VERIFIER is optional (`--no-verify`). Everything below —
    // effect inference, semantics, the theory layer, lowering, emission — is
    // mandatory and used to sit inside this guard, which made --no-verify
    // silently skip compilation while still reporting success (audit H5).
    if (entry != null && entry.ast != null)
    {
        if (verify)
        {
            Verifier v;
            v.init();
            v.walk(entry.ast, null, 0);
            if (!quiet)
            {
                printf("=== AST verification ===\n");
                v.report();
            }
            rr.nodes = v.nodes;
        }

        // Effect inference, lints and exhaustiveness run over the resolved
        // tree. They need `.resolved` populated, hence their position here.
        pfront_ext::EffectPass ep;
        ep.init();
        ep.run(entry.ast);

        pfront_ext::Linter lt;
        lt.init(diags, it, path);
        lt.walk(entry.ast, 0);

        pfront_ext::ExhaustCheck xc;
        xc.init(diags, path);
        xc.walk(entry.ast, 0);

        // Maranget usefulness: unreachable arms and non-exhaustive matches.
        // Heap-allocated: the pattern and witness pools are large.
        pfront_exhaust::Exhaust* mx = (pfront_exhaust::Exhaust*)malloc(pfront_exhaust::Exhaust::size);
        if (mx != null)
        {
            mx.init(diags, path);
            mx.run(entry.ast);
            free((void*)mx);
        }

        // ---- semantic analyses (SCC, visibility, usefulness, cycles) ----
        // The SCC graph carries large CSR arrays; heap-allocate it rather
        // than putting ~150 KB on the stack.
        pfront_sema::ModuleGraph* mg =
            (pfront_sema::ModuleGraph*)malloc(pfront_sema::ModuleGraph::size);
        if (mg != null) { mg.build(ld); }

        pfront_sema::VisibilityCheck vc;
        vc.init(diags, it, path);
        vc.enforce = strict_vis;
        vc.walk(entry.ast, entry, 0);

        pfront_sema::PatternAnalysis pa;
        pa.init(diags, it, path);
        pa.walk(entry.ast, 0);

        // ---- type inference (fills type_slot / NF_TYPED) ----
        pfront_types::TypeTable* tt =
            (pfront_types::TypeTable*)malloc(pfront_types::TypeTable::size);
        pfront_obligation::ObligationSet* obls_check = null;
        pfront_infer::Inferencer* inf = null;
        if (tt != null)
        {
            tt.init();
            inf = (pfront_infer::Inferencer*)malloc(pfront_infer::Inferencer::size);
            // The obligation set is the inferencer's decision log. It is a
            // separate allocation because it is large (see OB_MAX) and because
            // the checker may later share the same queue.
            pfront_obligation::ObligationSet* obls =
                (pfront_obligation::ObligationSet*)malloc(pfront_obligation::ObligationSet::size);
            /*
             Attach the undo log. Every union-find write now records its old
             value, so a failed or speculative unification can be rewound instead
             of leaving the table holding a binding that nothing justified.
            */
            pfront_typetrail::TypeTrail* trail =
                (pfront_typetrail::TypeTrail*)malloc(pfront_typetrail::TypeTrail::size);
            if (trail != null)
            {
                trail.init(tt);
                tt.trail = trail;
            }
            if (obls != null)
            {
                obls.init(tt);
                if (trail != null) { obls.trail = trail; }
                obls_check = obls;
            }
            pfront_typequery::QueryTable* tq =
                (pfront_typequery::QueryTable*)malloc(pfront_typequery::QueryTable::size);
            if (tq != null) { tq.init(tt); }
            if (inf != null)
            {
                inf.init(tt, diags, it, path);
                inf.obls = obls;
                inf.queries = tq;
                inf.strict = strict_types;
                inf.run(entry.ast);
            }
        }

        // ---- substantive checking: traits, coercions, narrowing, access ----
        pfront_check::Checker* ckr =
            (pfront_check::Checker*)malloc(pfront_check::Checker::size);
        if (ckr != null && tt != null)
        {
            ckr.init(arena, tt, diags, it, path);
            ckr.obls = obls_check;
            ckr.strict = strict_types;
            ckr.run(entry.ast);
        }

        // A full type table or obligation set drops checks silently (intern returns
        // the error type, add returns OB_NO_ID). That is an unsound result, so it
        // is an error: the program was not fully checked.
        bool tt_full = tt != null && tt.count >= pfront_types::MAX_TYPES;
        bool obl_full = obls_check != null && obls_check.overflow;
        bool name_full = pfront_core::g_intern_overflow;
        if (tt_full || obl_full || name_full)
        {
            diags.error_hint(pfront_core::Phase.PH_RESOLVE, 3800, 1, 1,
                             "type or obligation table is full: checks were dropped",
                             "split the program into smaller modules", path);
        }

        pfront_sema::ConstEval ce;
        ce.init(diags, path);
        pfront_interp::Interp ip;
        ip.init(&ce, arena);
        ce.interp = &ip;   // constfold receives &ce, so every fold site sees calls
        ce.walk(entry.ast, 0);

        // ---- call graph, recursion, reachability, effect fixpoint ----
        pfront_flow::CallGraph* cg =
            (pfront_flow::CallGraph*)malloc(pfront_flow::CallGraph::size);
        pfront_sema::SccGraph* cg_scc =
            (pfront_sema::SccGraph*)malloc(pfront_sema::SccGraph::size);
        int eff_rounds = 0;
        if (cg != null)
        {
            cg.init();
            cg.build(entry.ast, it);
            cg.compute_reachability();
            if (cg_scc != null) { cg.compute_recursion(cg_scc); }
            eff_rounds = cg.propagate_effects();
            if (report_dead) { cg.report_dead(diags, it, path); }
        }

        // ---- overflow narrowing notes (after inference: reads cached types;
        // SEV_NOTE only — never moves the exit code) ----
        pfront_ovf::Ovf ov;
        ov.init(tt, diags, path);
        ov.run(entry.ast);
        ov.report();

        // ---- intra-procedural control flow ----
        pfront_flow::FlowAnalysis fa;
        fa.init(diags, it, path);
        fa.run(entry.ast);

        pfront_sema::TypeCycleCheck tcc;
        tcc.init(diags, it, path);
        tcc.walk(entry.ast, 0);

        // ---- TREE-LEVEL CONSTANT FOLDING (real rewrites) ----
        // This pass lives HERE (between sema and the theory layer) so it
        // simplifies the tree before analyses run. It does real mutation:
        // 2+3->5, if-true->then, dead branches dropped, *1/+0 killed, etc.
        pfront_constfold::Folder cf;
        int  cf_folded = 0;
        int  cf_identities = 0;
        int  cf_killed = 0;
        // (cf_folded/identities/killed declared above — kept initialized to 0;
        //  post-sccp constfold run adds to the same totals.)
        if (optimize && entry.ast != null)
        {
            cf.init(arena, diags, it, &ce, path);
            cf.max_iter = 6;
            cf.run(entry.ast);
            cf_folded = cf.folded;
            cf_identities = cf.identities;
            cf_killed = cf.branches_killed;
        }

        if (time_passes)
        {
            printf("  %-16s %5d ms\n", "sema", (int)((clock() - stg_t) / STAGE_CLOCKS_PER_MS));
            stg_t = clock();
        }
        // ---- theory layer: MSP/CMTT, TRS, IRDL, PGL, effects, UB, sorts ----
        theory_check::TheoryPipeline* tp =
            (theory_check::TheoryPipeline*)malloc(theory_check::TheoryPipeline::size);
        bool theory_ok = false;
        if (tp != null && run_theory)
        {
            tp.tt = tt;
            theory_ok = tp.init(arena, diags, it, path);
            if (theory_ok)
            {
                tp.strict_sorts = strict_types;
                tp.timing = time_passes;
                tp.dump_cfg = dump_cfg;
                tp.emit_cps = emit_cps;
                tp.emit_dtree = emit_dtree;
                tp.optimize = optimize;
                if (tp.crdt != null) { tp.crdt.split_enabled = optimize; }   // the reduction split is an -O transform
                tp.opt_level = opt_level;
                /*
                 The theory gate's policy for this build. It is set here,
                 before the pass list runs, because the gate's verdict is read
                 in tp.report() at the end of the same run: a flag applied
                 afterwards would be a flag that never affects anything.
                */
                if (tp.tgate != null) { tp.tgate.deny_leaks = deny_leaks; }
                entry.ast = tp.run(entry.ast);
            }
        }
        // Dialect elaboration is semantics, not an optional analysis: without the
        // theory layer a dialect use would reach AIR as an unresolved method
        // call that compiles to a placeholder value. Run it here when the
        // pipeline above did not.
        if (!theory_ok && entry.ast != null)
        {
            theory_irdl::DialectTable* dtab =
                (theory_irdl::DialectTable*)malloc(theory_irdl::DialectTable::size);
            if (dtab != null)
            {
                dtab.init(arena, diags, it, path);
                entry.ast = dtab.elaborate(entry.ast);
                free((void*)dtab);
            }
        }
        if (time_passes)
        {
            printf("  %-16s %5d ms\n", "theory", (int)((clock() - stg_t) / STAGE_CLOCKS_PER_MS));
            stg_t = clock();
        }
        // ---- SCCP (sparse conditional constant propagation) — real rewrites ----
        // Sccp is heap-allocated: its l_key/l_val/worklist arrays exceed C3's
        // default 64 KB stack-object limit.
        pfront_sccp::Sccp* sccp =
            (pfront_sccp::Sccp*)malloc(pfront_sccp::Sccp::size);
        int sccp_consts = 0;
        int sccp_subs = 0;
        int sccp_ifs = 0;
        int sccp_loops = 0;
        if (sccp != null && optimize && entry.ast != null)
        {
            sccp.init(arena);
            entry.ast = sccp.run_program(entry.ast);
            sccp_consts = (int)sccp.consts_found;
            sccp_subs = (int)sccp.substitutions;
            sccp_ifs = (int)sccp.ifs_folded;
            sccp_loops = (int)sccp.loops_killed;
            free((void*)sccp);
        }
        else if (sccp != null) { free((void*)sccp); }

        // Run constfold again AFTER SCCP substitution to clean up identities
        // introduced by replaced constants (e.g. (5+3)->8, x+0->x).
        if (optimize && entry.ast != null)
        {
            cf.init(arena, diags, it, &ce, path);
            cf.max_iter = 4;
            cf.run(entry.ast);
            cf_folded = cf_folded + cf.folded;
            cf_identities = cf_identities + cf.identities;
            cf_killed = cf_killed + cf.branches_killed;
        }

        if (optimize && !quiet)
        {
            printf("  const-fold       : %d folded, %d identities, %d branches killed\n",
                   cf_folded, cf_identities, cf_killed);
            printf("  sccp             : %d consts, %d substituted, %d ifs folded, %d dead loops\n",
                   sccp_consts, sccp_subs, sccp_ifs, sccp_loops);
        }

        // ---- semantic batch: definite assignment + pure-result ----
        // Both run on the FINAL tree (post-SCCP/constfold): they must see the
        // program that will be lowered, not a pre-rewrite approximation.
        if (entry.ast != null && diags.error_count == 0)
        {
            pfront_defassign::DefAssign da;
            da.init(arena, diags, it, path);
            da.run(entry.ast);
            if (!quiet) { da.report(); }

            pfront_pureresult::PureResult pr;
            pr.init(arena, diags, it, path);
            pr.lint = lint;
            pr.run(entry.ast);
            if (!quiet) { pr.report(); }
        }

        // Recompute effect/capture facts after the LAST AST mutation.
        if (theory_ok && tp != null) { tp.finalize_quals(entry.ast); }

        // The FINAL tree: after rewriting, partial evaluation, e-graph
        // extraction and the optimizer. This is what the middle end will
        // consume, so it is the tree worth looking at.
        if (emit_ast)
        {
            pfront_dump::emit_ast(entry.ast, it, path, emit_sexp);
        }

        if (print_src)
        {
            if (out_path != null)
            {
                // A file keeps the printed source out of the diagnostic
                // stream, which is what makes the round-trip gate able to
                // measure the printer rather than its own stdout filter.
                if (!pfront_dump::print_source_to_file(entry.ast, it, out_path))
                {
                    printf("error: cannot write '%s'\n", out_path);
                }
            }
            else
            {
                usz n = pfront_dump::print_source(entry.ast, it);
                printf("%s", pfront_dump::print_buffer());
                if (!quiet)
                {
                    printf("%% printed %d bytes of source from the final tree\n", (int)n);
                }
            }
        }

        // The theory passes above record proved failures as advisories. Promote
        // the finished bag NOW, before either AIR profile computes its emit gate;
        // doing this in the epilogue publishes contract artifacts for programs
        // the compiler has already decided to reject.
        if (!tg_promoted)
        {
            tgv = tg.promote();
            tg_promoted = true;
        }

        // program actually compiled. Reporting errors and still leaving an
        // executable behind makes "it built, so it must be fine" wrong — and the
        // stale binary then gets run by whatever called the compiler. Air/AST
        // dumps below stay unconditional: they are diagnostics, and they are
        // most useful on input that failed.
        if (time_passes)
        {
            printf("  %-16s %5d ms\n", "opt", (int)((clock() - stg_t) / STAGE_CLOCKS_PER_MS));
            stg_t = clock();
        }
        bool emit_ok = (diags.error_count == 0);
        // Every other loaded module's root: the AIR 4 emitter resolves effect
        // operations declared in an imported module through these.
        Node*[MAX_IMP] imp_roots;
        usz imp_n = 0;
        for (usz mi = 0; mi < ld.module_count && imp_n < MAX_IMP; mi++)
        {
            if (ld.modules[mi] != null && ld.modules[mi].ast != null && ld.modules[mi].ast != entry.ast)
            {
                imp_roots[imp_n] = ld.modules[mi].ast;
                imp_n++;
            }
        }
        // --print-src is a VIEW: its output (stdout, or -o FILE) IS the
        // result. Since run 14b an explicit -o is also the AIR destination,
        // so emitting here would overwrite the printed source with AIR —
        // which is exactly what broke tests/pfront/roundtrip.sh after
        // d8ba11b. Views don't publish artifacts (--fmt and --emit-api
        // return even earlier for the same reason).
        if (emit_air4 && !print_src)
        {
            if (emit_ok)
            {
                // AIR 4 text is THE .air artifact: one writer, one extension,
                // no frozen predecessor to protect. An explicit -o (and each
                // --batch line's destination) wins over the default path
                // beside the source.
                if (out_path != null)
                {
                    int a4e2 = air4_emit::emit(entry.ast, it, path, out_path, &imp_roots[0], imp_n);
                    if (a4e2 != 0) { g_air_failed = true; }
                }
                else
                {
                char[4096] air4p;
                usz pl = 0; usz dot = 0; bool has_dot = false;
                while (path[pl] != 0 && pl < 4000)
                {
                    if (path[pl] == '.') { dot = pl; has_dot = true; }
                    if (path[pl] == '/') { has_dot = false; }
                    pl++;
                }
                if (pl == 4000 && path[pl] != 0)
                {
                    if (remove_stale_artifact(path, (char*)".air"))
                        { printf("air4: removed the stale .air left by an earlier run\n"); }
                    printf("air4: source path is too long to form a .air path\n");
                    g_air_failed = true;
                }
                else
                {
                    usz stem = has_dot ? dot : pl;
                    for (usz i = 0; i < stem; i++) { air4p[i] = path[i]; }
                    char* suf4 = ".air";
                    for (usz i = 0; i < 5; i++) { air4p[stem + i] = suf4[i]; }
                    int a4errs = air4_emit::emit(entry.ast, it, path, &air4p[0], &imp_roots[0], imp_n);
                    if (a4errs != 0) { g_air_failed = true; }
                }
                }
            }
            else
            {
                if (out_path != null)
                {
                    if (remove(out_path) == 0)
                        { printf("air4: removed the stale .air left by an earlier run\n"); }
                }
                else if (remove_stale_artifact(path, (char*)".air"))
                    { printf("air4: removed the stale .air left by an earlier run\n"); }
                printf("air4: %d error(s) -- refusing to emit AIR 4; no .air written\n", (int)diags.error_count);
                g_air_failed = true;
            }
        }
        pfront_ext::Stats st;
        st.init();
        st.walk(entry.ast, 0);

        // Attach did-you-mean hints by matching each unresolved identifier
        // against the names actually in scope for its module.
        pfront_ext::Suggester sug;
        sug.init(it);
        suggest_for_unresolved(entry.ast, &sug, it, diags, path, 0);

        if (!quiet)
        {
            printf("=== effects ===\n");
            ep.report();
            printf("=== lints ===\n");
            lt.report();
            xc.report();
            printf("=== types ===\n");
            if (tt != null) { tt.report(); }
            if (inf != null) { inf.report(); }
            if (ckr != null) { ckr.report(); }
            printf("=== semantics ===\n");
            if (mg != null) { mg.report(ld); }
            vc.report();
            pa.report();
            ce.report();
            ip.report();
            tcc.report();
            if (cg != null) { cg.report(it); }
            printf("  effect fixpoint  : %d rounds\n", eff_rounds);
            fa.report();
            if (theory_ok && tp != null) { tp.report(); }
    
            printf("=== ast statistics ===\n");
            st.report(it);
            sug.report();
            if (dump_ast) { st.report_histogram(12); }
        }
        if (cg_scc != null) { free((void*)cg_scc); }
        if (cg != null) { free((void*)cg); }
        if (ckr != null) { free((void*)ckr); }
        if (inf != null) { free((void*)inf); }
        if (tt != null) { free((void*)tt); }
        if (theory_ok && tp != null) { tp.destroy(); }
        if (tp != null) { free((void*)tp); }
        if (mg != null) { free((void*)mg); }
    }

    // Inputs that failed to produce an entry AST never reached the pre-emission
    // point above. Still apply the gate once so the summary reflects its verdict.
    if (!tg_promoted)
    {
        tgv = tg.promote();
        tg_promoted = true;
    }
    if (!quiet && !fmt_out)
    {
        printf("=== theory gate ===\n");
        tg.report(tgv);
    }

    rr.errors = diags.error_count;
    rr.warnings = diags.warning_count;
    rr.modules = ld.module_count;
    rr.ok = diags.error_count == 0;

    if (!quiet && diags.count > 0)
    {
        printf("=== diagnostics (%d) ===\n", (int)diags.count);
        if (smap != null && rich)
        {
            pfront_source::Renderer rend;
            rend.init(smap);
            rend.show_snippets = true;
            rend.context_lines = context_lines;
            for (usz i = 0; i < diags.count; i++)
            {
                pfront_core::Diag* d = &diags.items[i];
                rend.render(d, span_for_diag(smap, d));
            }
            rend.summary();
        }
        else { diags.dump(); }
    }
    if (g_do_fix && smap != null)
    {
        fix_apply(diags, smap, path);
    }
    if (!quiet && rs != null)
    {
        printf("=== resolution ===\n");
        rs.report();
    }

    if (time_passes)
    {
        printf("  %-16s %5d ms\n", "emit+report", (int)((clock() - stg_t) / STAGE_CLOCKS_PER_MS));
    }
    if (rs != null) { free((void*)rs); }
    if (owns_state) { cs_destroy(cs); }
    return rr;
}

// --batch <list>: compile every source in <list> inside ONE process. The
// stdlib chain is pre-parsed once (cs_prewarm) and each file runs in a
// fork()ed child that inherits that state copy-on-write, so the ~20 ms
// per-file chain parse is paid once instead of N times. List lines are
// "src.pie" or "src.pie<TAB>out.air"; a missing destination uses the
// single-file default. --jobs N runs up to N children at a time.
fn int run_batch(char* list_path, int jobs, char*[] roots, usz root_count,
                 char* exe_dir, bool dump_ast, bool dump_mods, bool verify,
                 bool quiet, bool rich, int context_lines, bool strict_types,
                 bool report_dead, bool strict_vis, bool run_theory, bool lint,
                 bool optimize, int opt_level, bool emit_ast, bool emit_sexp,
                 bool time_passes, bool dump_cfg, bool emit_air4, bool emit_cps,
                 bool emit_dtree, bool fmt_out, bool print_src, char* out_path,
                 bool deny_leaks)
{
    void* f = fopen(list_path, (char*)"r");
    if (f == null) { printf("batch: cannot open %s\n", list_path); return 2; }
    CompileState* cs = cs_prewarm(roots, root_count);
    if (cs == null) { fclose(f); return 2; }
    if (jobs < 1) { jobs = 1; }
    char[4096] line;
    int running = 0;
    int worst = 0;
    int count = 0;
    while (fgets(&line[0], 4096, f) != null)
    {
        usz n = 0;
        while (line[n] != 0) { n = n + 1; }
        while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r'))
        {
            line[n - 1] = 0;
            n = n - 1;
        }
        if (n == 0 || line[0] == '#') { continue; }
        char* src = &line[0];
        char* dst = null;
        for (usz i = 0; i < n; i++)
        {
            if (line[i] == '\t') { line[i] = 0; dst = &line[i + 1]; break; }
        }
        while (running >= jobs)
        {
            int st = 0;
            int pid = waitpid(-1, &st, 0);
            if (pid > 0)
            {
                running = running - 1;
                int rc = (st >> 8) & 0xff;
                if ((st & 0x7f) != 0) { rc = 2; }
                if (rc > worst) { worst = rc; }
            }
            else { running = 0; }
        }
        int pid = fork();
        if (pid < 0) { printf("batch: fork failed\n"); worst = 2; break; }
        if (pid == 0)
        {
            // The child never reads the list: drop its inherited copy of the
            // FILE and fd first. glibc's exit-time stdio cleanup on an
            // inherited read stream seeks the SHARED open-file description
            // (fork shares the kernel offset), which rewound the parent's
            // position and made fgets re-serve the previous line.
            fclose(f);
            RunResult rr = compile_one(src, roots, root_count, exe_dir,
                                       dump_ast, dump_mods, verify, quiet, rich,
                                       context_lines, strict_types, report_dead,
                                       strict_vis, run_theory, lint, optimize,
                                       opt_level, emit_ast, emit_sexp, time_passes,
                                       dump_cfg, emit_air4, emit_cps, emit_dtree,
                                       fmt_out, print_src, dst, deny_leaks, cs);
            exit(finish_run(rr, src, fmt_out, quiet));
        }
        running = running + 1;
        count = count + 1;
    }
    fclose(f);
    while (running > 0)
    {
        int st = 0;
        int pid = waitpid(-1, &st, 0);
        if (pid < 0) { break; }
        running = running - 1;
        int rc = (st >> 8) & 0xff;
        if ((st & 0x7f) != 0) { rc = 2; }
        if (rc > worst) { worst = rc; }
    }
    cs_destroy(cs);
    if (count == 0) { printf("batch: no inputs in %s\n", list_path); return 2; }
    return worst;
}

// print_usage — the flag list, in one place. It used to be a blob inside the
// "no arguments" branch, which meant `--help` printed "error: no input file",
// and the list had drifted out of date (--emit-exe, --emit-air, -O0..-O3,
// --subtype-selftest and friends were missing).
// --emit-api: set by the flag, read by the per-file compile path (same
// module-level pattern as pfront_core's pending-attribute table).
bool g_emit_api;

fn void print_usage()
{
    printf("pfront — Pride front end (parse + resolve + module load + AIR 4 emission)\n");
    printf("usage: pfront <file.pie> [-I dir] [options]\n");
    printf("  input must be a file; directory module roots are supplied with -I <dir>\n");
    printf("  -I <dir>          add a module search root (repeatable; defaults are . and stdlib)\n");
    printf("  modules resolve by file name: use mm searches for mm.pie or mm/mm.pie\n");
    printf("  -O0 | -O1 | -O2 | -O3   optimisation level for the middle end (default -O2)\n");
    printf("  --no-opt          disable the optimiser (same as -O0 for the middle end)\n");
    printf("  --emit-air4       accepted alias: AIR 4 text is written to FILE.air by default; unsupported constructs are refused\n");
    printf("  --emit-ast        print the annotated AST with pass flags (pure, readonly, reduction, indep, ...)\n");
    printf("  --print-src       re-emit the tree as .pie SOURCE (-o FILE writes it)\n");
    printf("  --emit-api        print the module contract: signatures, no bodies; `pub` = exported\n");
    printf("  --emit-sexp       print the AST as s-expressions\n");
    printf("  --emit-cps        print every function's CPS term after eta/beta contraction\n");
    printf("  --emit-dtree      print the decision DAG compiled for every match / clause set\n");
    printf("  --dump-ast        print the resolved AST\n");
    printf("  --dump-mods       print the module graph\n");
    printf("  --dump-cfg        print the control-flow graph of every function\n");
    printf("  --context <n>     lines of context around each diagnostic (max 8)\n");
    printf("  --plain           one-line diagnostics (no snippets)\n");
    printf("  --strict-types    report type mismatches as errors (also implies --refuse)\n");
    printf("  --deny-leaks      a provable leak fails the build (exit 2), not just a warning\n");
    printf("  --refuse          proven theory findings (E3060, E3061, E3100, E3104, E3111, E3290, E3293, E3705, E40xx gate, E4240, E4243, E4274) fail the build (exit 2); default is to report them as warnings\n");
    printf("  --dead-code       warn about functions no entry point reaches\n");
    printf("                    main/pub/extern are roots; no roots means a library (no warning)\n");
    printf("  --strict-vis      enforce pub/private across module boundaries\n");
    printf("  --no-theory       skip the MSP/TRS/IRDL/effects theory layer\n");
    printf("  --no-verify       skip AST verification\n");
    printf("  --lint            surface advisory notes (purity, reductions, read-only params, ...)\n");
    printf("  --fix             apply the diagnostics' machine-applicable edits to the input file in place\n");
    printf("  --time-passes     report wall time per pass\n");
    printf("  --batch <list>    compile every line of <list> in one process:\n");
    printf("                    \"src.pie\" or \"src.pie<TAB>out.air\" per line; the\n");
    printf("                    stdlib chain is parsed once, then fork() per file\n");
    printf("                    (no -o; batch exit = max per-file code)\n");
    printf("  --jobs <n>        batch only: up to n children in flight (default 1)\n");
    printf("  --subtype-selftest  run the semantic-subtyping spec and exit with the failure count\n");
    printf("  --quiet           summary only\n");
    printf("  --help            this message\n");
    printf("  --version         print the version and exit\n");
}

fn void print_version()
{
    printf("pfront (Pridec) %s\n", PRIDE_VERSION);
    printf("  PEAR: Pride's Engine for Abstractive Representations\n");
    printf("  front end + theory layer + AIR lowering (ends at .air; the native backends are separate programs)\n");
}

// Linux getrlimit/setrlimit: resource 3 = RLIMIT_STACK, rlim_t = ulong.
struct RLimit { ulong rlim_cur; ulong rlim_max; }
extern fn int getrlimit(int resource, RLimit* rlim);
extern fn int setrlimit(int resource, RLimit* rlim);

fn int main(String[] args)
{
    // AIR4 lowering recurses ~41 KiB per AST level (measured; see MAX_NEST
    // in air4_emit.c3) and its guard allows 800 levels = ~33 MiB, past the
    // default 8 MiB soft stack -- raise the soft limit (clamped by the hard
    // limit, which is unlimited on typical systems) before any lowering runs.
    {
        RLimit rl;
        if (getrlimit(3, &rl) == 0)
        {
            ulong want = 64u * 1024u * 1024u;
            if (rl.rlim_max < want) { want = rl.rlim_max; }
            if (rl.rlim_cur < want) { rl.rlim_cur = want; setrlimit(3, &rl); }
        }
    }
    if (args.len < 2)
    {
        print_usage();
        return 2;
    }
    // `--help` used to fall through to "error: no input file": the flag loop
    // ignores unknown arguments starting with '-', so asking for help looked
    // like forgetting an input file. Asking for help is not an error.
    if (streq((char*)args[1].ptr, "--help") || streq((char*)args[1].ptr, "-h"))
    {
        print_usage();
        return 0;
    }
    if (streq((char*)args[1].ptr, "--version") || streq((char*)args[1].ptr, "-V"))
    {
        print_version();
        return 0;
    }

    char*[16] roots;
    usz root_count = 0;
    char* input = null;
    char* verify_air_path = null;
    char* air_opt_path = null;
    char* emit_ll_path = null;
    bool dump_ast = false;
    bool dump_mods = false;
    bool quiet = false;
    bool verify = true;
    bool rich = true;
    int  context_lines = 0;
    bool strict_types = false;
    bool report_dead = false;
    bool strict_vis = false;
    bool run_theory = true;
    bool deny_leaks = false;
    bool lint = false;
    bool emit_ast = false;
    bool emit_sexp = false;
    bool print_src = false;
    char* out_path = null;
    bool emit_air4 = true;   // FILE.air (AIR 4) is written by default
    bool fmt_out = false;
    bool time_passes = false;
    char* batch_list = null;
    int batch_jobs = 1;
    bool subtype_selftest = false;
    bool theory_metadata_selftest = false;
    bool dump_cfg = false;
    bool emit_cps = false;
    bool emit_dtree = false;
    bool optimize = true;
    int  opt_level = 2;

    for (usz i = 1; i < args.len; i++)
    {
        char* a = (char*)args[i].ptr;
        if (streq(a, "-I"))
        {
            if (i + 1 < args.len && root_count < 16)
            {
                roots[root_count] = (char*)args[i + 1].ptr;
                root_count = root_count + 1;
                i = i + 1;
            }
            else
            {
                printf("error: -I requires a module directory (maximum 16 roots)\n");
                return 2;
            }
        }
        else if (streq(a, "--help") || streq(a, "-h")) { print_usage(); return 0; }
        else if (streq(a, "--version") || streq(a, "-V")) { print_version(); return 0; }
        else if (streq(a, "--dump-ast"))  { dump_ast = true; }
        else if (streq(a, "--dump-mods")) { dump_mods = true; }
        else if (streq(a, "--quiet"))     { quiet = true; }
        // Runs the semantic-subtyping decision procedure against its own
        // specification (the case table in theory_subtype_tt.c3) and exits
        // with the number of failed cases. No input file required.
        else if (streq(a, "--subtype-selftest")) { subtype_selftest = true; }
        else if (streq(a, "--theory-metadata-selftest")) { theory_metadata_selftest = true; }
        else if (streq(a, "--no-verify")) { verify = false; }
        else if (streq(a, "--plain"))     { rich = false; }
        else if (streq(a, "--check-air4")) { air4_emit::g_air4_check = true; }
        // Read an existing .air artifact back through the in-compiler reader
        // and verify the interchange contract; exits with the error count.
        // No compilation happens: this is the standalone analysis site.
        else if (streq(a, "--verify-air"))
        {
            if (i + 1 < args.len) { verify_air_path = (char*)args[i + 1].ptr; i = i + 1; }
            else { printf("error: --verify-air requires a path\n"); return 2; }
        }
        // The Phase 5 rewrite loop as a tool: read IN.air, verify it, run the
        // in-memory simplification pass, write canonical text, then re-read
        // and re-verify THAT before publishing. Exits non-zero on any refusal.
        else if (streq(a, "--air-opt"))
        {
            if (i + 1 < args.len) { air_opt_path = (char*)args[i + 1].ptr; i = i + 1; }
            else { printf("error: --air-opt requires a path\n"); return 2; }
        }
        // The first slice of the LLVM path: read an .air artifact, verify it,
        // lower it to textual LLVM IR from the in-memory model -- exact AIR
        // semantics, no invented facts -- and publish OUT.ll.
        else if (streq(a, "--emit-ll"))
        {
            if (i + 1 < args.len) { emit_ll_path = (char*)args[i + 1].ptr; i = i + 1; }
            else { printf("error: --emit-ll requires a path\n"); return 2; }
        }

        else if (streq(a, "--strict-types")) { strict_types = true; pfront_core::g_theory_refuse = true; }
        else if (streq(a, "--dead-code"))    { report_dead = true; }
        else if (streq(a, "--strict-vis"))   { strict_vis = true; }
        else if (streq(a, "--no-theory"))    { run_theory = false; }
        // Freeing twice, using after free and overwriting a live owner are
        // undefined, so the ownership theory refuses them (exit 2) without
        // being asked. A leak is wasteful rather than undefined: it is reported
        // either way, but only fails the build when the owner says so.
        else if (streq(a, "--deny-leaks"))   { deny_leaks = true; }
        else if (streq(a, "--refuse"))       { pfront_core::g_theory_refuse = true; }
        else if (streq(a, "--lint"))         { lint = true; }
        else if (streq(a, "--fix"))          { g_do_fix = true; }
        else if (streq(a, "--emit-ast"))     { emit_ast = true; }
        else if (streq(a, "--emit-sexp"))    { emit_ast = true; emit_sexp = true; }
        else if (streq(a, "--print-src"))    { print_src = true; quiet = true; }
        else if (streq(a, "-o") || streq(a, "--out"))
        {
            if (i + 1 < args.len) { out_path = (char*)args[i + 1].ptr; i = i + 1; }
            else { printf("error: -o requires a path\n"); return 2; }
        }
        else if (streq(a, "--batch"))
        {
            if (i + 1 < args.len) { batch_list = (char*)args[i + 1].ptr; i = i + 1; }
            else { printf("error: --batch requires a list file\n"); return 2; }
        }
        else if (streq(a, "--jobs"))
        {
            if (i + 1 >= args.len) { printf("error: --jobs requires a number\n"); return 2; }
            char* jv = (char*)args[i + 1].ptr;
            int jn = 0;
            usz ji = 0;
            while (jv[ji] >= '0' && jv[ji] <= '9')
            {
                jn = jn * 10 + ((int)jv[ji] - 48);
                ji = ji + 1;
            }
            if (ji == 0 || jn < 1 || jn > 256)
            {
                printf("error: --jobs expects a number in 1..256\n");
                return 2;
            }
            batch_jobs = jn;
            i = i + 1;
        }
        else if (streq(a, "--emit-air4"))    { emit_air4 = true; }
        else if (streq(a, "--fmt"))          { fmt_out = true; quiet = true; }
        else if (streq(a, "--emit-api"))     { g_emit_api = true; quiet = true; }
        else if (streq(a, "--emit-air") || streq(a, "--emit-air-low") || streq(a, "--emit-air-pretty") || streq(a, "--air-audit") || streq(a, "--air-roundtrip"))
        {
            // The 2.0/3.1 writers retired to legacy/; AIR 4 writes FILE.air by
            // default, so a stale script asking for the old flag gets a loud
            // answer instead of silence it might mistake for success.
            printf("error: '%s' was removed: AIR 4 text is written to FILE.air by default (the 2.0/3.1 writers retired to legacy/).\n", a);
            return 2;
        }
        else if (streq(a, "--emit-bc") || streq(a, "--emit-exe"))
        {
            // The hard split: this binary ends at `.air` and links no LLVM. The
            // old flags fail loudly instead of being ignored, so a stale script
            // cannot believe it built something.
            printf("error: '%s' was removed: pfrontc stops at .air (see legacy/specs/AIR.md).\n", a);
            printf("       native code: scripts/pie-exe.sh FILE.pie [-O2]   or   pear1c FILE.air --emit-exe\n");
            return 2;
        }
        else if (streq(a, "--time-passes"))  { time_passes = true; }
        else if (streq(a, "--dump-cfg"))     { dump_cfg = true; }
        else if (streq(a, "--emit-cps"))     { emit_cps = true; }
        else if (streq(a, "--emit-dtree"))   { emit_dtree = true; }
        else if (streq(a, "--no-opt"))       { optimize = false; }
        else if (streq(a, "-O0")) { opt_level = 0; optimize = false; }
        else if (streq(a, "-O1")) { opt_level = 1; }
        else if (streq(a, "-O2")) { opt_level = 2; }
        else if (streq(a, "-O3")) { opt_level = 3; }
        else if (streq(a, "--context"))
        {
            if (i + 1 < args.len)
            {
                char* v = (char*)args[i + 1].ptr;
                int nctx = 0;
                usz k = 0;
                while (v[k] >= '0' && v[k] <= '9')
                {
                    // Saturate while parsing, so a long decimal cannot overflow.
                    if (nctx < 8) { nctx = nctx * 10 + (int)(v[k] - '0'); }
                    if (nctx > 8) { nctx = 8; }
                    k = k + 1;
                }
                if (k == 0 || v[k] != 0)
                {
                    printf("error: --context requires a non-negative integer\n");
                    return 2;
                }
                context_lines = nctx;
                i = i + 1;
            }
            else
            {
                printf("error: --context requires a non-negative integer\n");
                return 2;
            }
        }
        else if (a[0] != '-')             { input = a; }
        else
        {
            printf("error: unknown option '%s'\n", a);
            return 2;
        }
    }

    if (emit_ll_path != null)
    {
        if (out_path == null)
        {
            printf("error: --emit-ll requires -o OUT.ll\n");
            return 2;
        }
        void* lf = fopen(emit_ll_path, "rb");
        if (lf == null)
        {
            printf("error: --emit-ll: cannot open '%s'\n", emit_ll_path);
            return 2;
        }
        (void)fseek(lf, 0, 2);
        long lsz = ftell(lf);
        (void)fseek(lf, 0, 0);
        if (lsz < 0)
        {
            fclose(lf);
            printf("error: --emit-ll: cannot size '%s'\n", emit_ll_path);
            return 2;
        }
        char* lbuf = (char*)malloc((usz)lsz + 1);
        if (lbuf == null)
        {
            fclose(lf);
            printf("error: --emit-ll: out of memory\n");
            return 2;
        }
        usz lread = (usz)fread(lbuf, (usz)1, (usz)lsz, lf);
        fclose(lf);
        pfront_core::Arena* la = (pfront_core::Arena*)malloc(pfront_core::Arena::size);
        if (la == null || !la.init())
        {
            printf("error: --emit-ll: arena init failed\n");
            free(lbuf);
            if (la != null) { free(la); }
            return 2;
        }
        A4Module* lm = null;
        A4Diag* ldiags = null;
        usz ldn = 0;
        A4Stats lst;
        lst.defs = 0; lst.exts = 0; lst.globals = 0; lst.instrs = 0; lst.ends = 0;
        if (!air4_read::air4_read_module(la, lbuf, lread, &lm, &ldiags, &ldn, &lst))
        {
            printf("air4 llvm : %s: read failed\n", emit_ll_path);
            for (usz k = 0; k < ldn; k++)
            {
                printf("air4 llvm :   %s:%d:%d: %s\n", emit_ll_path, ldiags[k].line, ldiags[k].col, ldiags[k].msg);
            }
            la.destroy();
            free(la);
            free(lbuf);
            return 1;
        }
        A4VDiag* llvdiags = null;
        usz llvdn = 0;
        usz llchecks = 0;
        usz llerrors = 0;
        if (!air4_verify::air4_verify_module(lm, la, &llvdiags, &llvdn, &llchecks, &llerrors))
        {
            printf("air4 llvm : %s: verification failed (%d errors)\n", emit_ll_path, (int)llerrors);
            for (usz k = 0; k < llvdn; k++)
            {
                printf("air4 llvm :   %s:%d:%d: %s\n", emit_ll_path, llvdiags[k].line, llvdiags[k].col, llvdiags[k].msg);
            }
            la.destroy();
            free(la);
            free(lbuf);
            return 1;
        }
        air4_write::WBuf llbuf;
        char[192] lerr;
        if (!air4_llvm::air4_llvm_module(lm, &llbuf, &lerr[0], 192))
        {
            printf("air4 llvm : %s: refused: %s\n", emit_ll_path, &lerr[0]);
            la.destroy();
            free(la);
            free(lbuf);
            return 1;
        }
        void* lof = fopen(out_path, "wb");
        if (lof == null)
        {
            printf("error: --emit-ll: cannot write '%s'\n", out_path);
            air4_write::air4_write_free(&llbuf);
            la.destroy();
            free(la);
            free(lbuf);
            return 2;
        }
        fwrite(llbuf.data, (usz)1, llbuf.len, lof);
        fclose(lof);
        printf("air4 llvm : %s -> %s: %d defs, %d externs, %d globals, %d checks, 0 errors\n",
               emit_ll_path, out_path, (int)lst.defs, (int)lst.exts, (int)lst.globals, (int)llchecks);
        air4_write::air4_write_free(&llbuf);
        la.destroy();
        free(la);
        free(lbuf);
        return 0;
    }
    if (air_opt_path != null)
    {
        if (out_path == null)
        {
            printf("error: --air-opt requires -o OUT.air\n");
            return 2;
        }
        void* af = fopen(air_opt_path, "rb");
        if (af == null)
        {
            printf("error: --air-opt: cannot open '%s'\n", air_opt_path);
            return 2;
        }
        (void)fseek(af, 0, 2);
        long asz = ftell(af);
        (void)fseek(af, 0, 0);
        if (asz < 0)
        {
            fclose(af);
            printf("error: --air-opt: cannot size '%s'\n", air_opt_path);
            return 2;
        }
        char* abuf = (char*)malloc((usz)asz + 1);
        if (abuf == null)
        {
            fclose(af);
            printf("error: --air-opt: out of memory\n");
            return 2;
        }
        usz aread = (usz)fread(abuf, (usz)1, (usz)asz, af);
        fclose(af);

        pfront_core::Arena* oa = (pfront_core::Arena*)malloc(pfront_core::Arena::size);
        if (oa == null || !oa.init())
        {
            printf("error: --air-opt: arena init failed\n");
            free(abuf);
            if (oa != null) { free(oa); }
            return 2;
        }
        A4Module* om = null;
        A4Diag* odiags = null;
        usz odn = 0;
        A4Stats ost;
        ost.defs = 0; ost.exts = 0; ost.globals = 0; ost.instrs = 0; ost.ends = 0;
        if (!air4_read::air4_read_module(oa, abuf, aread, &om, &odiags, &odn, &ost))
        {
            printf("air4 opt : %s: read failed\n", air_opt_path);
            for (usz k = 0; k < odn; k++)
            {
                printf("air4 opt :   %s:%d:%d: %s\n", air_opt_path, odiags[k].line, odiags[k].col, odiags[k].msg);
            }
            oa.destroy();
            free(oa);
            free(abuf);
            return 1;
        }
        A4VDiag* vdiags = null;
        usz vdn = 0;
        usz vchecks = 0;
        usz verrors = 0;
        if (!air4_verify::air4_verify_module(om, oa, &vdiags, &vdn, &vchecks, &verrors))
        {
            printf("air4 opt : %s: verification failed (%d errors)\n", air_opt_path, (int)verrors);
            for (usz k = 0; k < vdn; k++)
            {
                printf("air4 opt :   %s:%d:%d: %s\n", air_opt_path, vdiags[k].line, vdiags[k].col, vdiags[k].msg);
            }
            oa.destroy();
            free(oa);
            free(abuf);
            return 1;
        }
        air4_pass::A4PStats pst;
        air4_pass::air4_simplify(om, &pst);
        air4_write::WBuf wb;
        if (!air4_write::air4_write_module(om, &wb))
        {
            printf("air4 opt : %s: out of memory writing\n", air_opt_path);
            oa.destroy();
            free(oa);
            free(abuf);
            return 2;
        }
        // The loop must close: what the writer produced is read back and
        // verified before anything is published.
        pfront_core::Arena* ra = (pfront_core::Arena*)malloc(pfront_core::Arena::size);
        if (ra == null || !ra.init())
        {
            printf("error: --air-opt: arena init failed (re-read)\n");
            air4_write::air4_write_free(&wb);
            oa.destroy();
            free(oa);
            free(abuf);
            if (ra != null) { free(ra); }
            return 2;
        }
        A4Module* rm = null;
        A4Diag* rdiags = null;
        usz rdn = 0;
        A4Stats rst;
        rst.defs = 0; rst.exts = 0; rst.globals = 0; rst.instrs = 0; rst.ends = 0;
        bool rok = air4_read::air4_read_module(ra, wb.data, wb.len, &rm, &rdiags, &rdn, &rst);
        A4VDiag* rvdiags = null;
        usz rvdn = 0;
        usz rvchecks = 0;
        usz rverrors = 0;
        bool rvok = rok && air4_verify::air4_verify_module(rm, ra, &rvdiags, &rvdn, &rvchecks, &rverrors);
        if (!rvok)
        {
            printf("air4 opt : %s: the rewritten text does not verify (%d errors) -- nothing published\n",
                   air_opt_path, (int)rverrors);
            for (usz k = 0; k < rdn; k++)
            {
                printf("air4 opt :   %s:%d:%d: %s\n", air_opt_path, rdiags[k].line, rdiags[k].col, rdiags[k].msg);
            }
            for (usz k = 0; k < rvdn; k++)
            {
                printf("air4 opt :   %s:%d:%d: %s\n", air_opt_path, rvdiags[k].line, rvdiags[k].col, rvdiags[k].msg);
            }
            ra.destroy();
            free(ra);
            air4_write::air4_write_free(&wb);
            oa.destroy();
            free(oa);
            free(abuf);
            return 1;
        }
        ra.destroy();
        free(ra);
        void* of = fopen(out_path, "wb");
        if (of == null)
        {
            printf("error: --air-opt: cannot write '%s'\n", out_path);
            air4_write::air4_write_free(&wb);
            oa.destroy();
            free(oa);
            free(abuf);
            return 2;
        }
        fwrite(wb.data, (usz)1, wb.len, of);
        fclose(of);
        printf("air4 opt : %s -> %s: %d instrs -> %d instrs (%d folded, %d dropped), %d checks, 0 errors%s\n",
               air_opt_path, out_path, (int)pst.instrs_before, (int)pst.instrs_after,
               (int)pst.folded, (int)pst.dropped, (int)rvchecks,
               pst.full ? " [some functions skipped: too many names]" : "");
        air4_write::air4_write_free(&wb);
        oa.destroy();
        free(oa);
        free(abuf);
        return 0;
    }
    if (verify_air_path != null)
    {
        void* vf = fopen(verify_air_path, "rb");
        if (vf == null)
        {
            printf("error: --verify-air: cannot open '%s'\n", verify_air_path);
            return 2;
        }
        (void)fseek(vf, 0, 2);
        long vsz = ftell(vf);
        (void)fseek(vf, 0, 0);
        if (vsz < 0)
        {
            fclose(vf);
            printf("error: --verify-air: cannot size '%s'\n", verify_air_path);
            return 2;
        }
        char* vbuf = (char*)malloc((usz)vsz + 1);
        if (vbuf == null)
        {
            fclose(vf);
            printf("error: --verify-air: out of memory\n");
            return 2;
        }
        usz vread = (usz)fread(vbuf, (usz)1, (usz)vsz, vf);
        fclose(vf);
        int vres = air4_verify::air4_check_text(verify_air_path, vbuf, vread);
        free(vbuf);
        return vres;
    }
    if (subtype_selftest)
    {
        int fails = theory_subtype_tt::tt_selftest();
        return fails;
    }
    if (theory_metadata_selftest)
    {
        int fails = theory_egraph::metadata_selftest();
        printf("theory metadata preservation: %s (%d failures)\n",
               fails == 0 ? "PASS" : "FAIL", fails);
        return fails;
    }
    if (input == null && batch_list == null) { printf("error: no input file\n"); return 2; }
    if (input != null)
    {
        void* input_dir = opendir(input);
        if (input_dir != null)
        {
            (void)closedir(input_dir);
            printf("error: input is a directory; pass a source file and use -I for module roots\n");
            return 2;
        }
    }

    if (root_count == 0)
    {
        roots[0] = (char*)".";
        roots[1] = (char*)"stdlib";
        root_count = 2;
    }

    // Where does this compiler live? A shipped layout is
    // <prefix>/bin/pfrontc with <prefix>/stdlib/prelude.pie, so the prefix is
    // both the binary's own directory and its parent. argv[0] is enough: when it
    // is a bare name (found through PATH) the cwd is used, which is what the
    // default roots already cover.
    char* exe_dir = dir_of(args.len > 0 ? (char*)args[0].ptr : null);

    if (batch_list != null)
    {
        if (out_path != null)
        {
            printf("error: -o is per-file; put a TAB then the destination on each --batch line\n");
            return 2;
        }
        return run_batch(batch_list, batch_jobs, roots[..], root_count, exe_dir,
                         dump_ast, dump_mods, verify, quiet, rich,
                         context_lines, strict_types, report_dead, strict_vis,
                         run_theory, lint, optimize, opt_level, emit_ast,
                         emit_sexp, time_passes, dump_cfg, emit_air4, emit_cps,
                         emit_dtree, fmt_out, print_src, out_path, deny_leaks);
    }

    RunResult rr = compile_one(input, roots[..], root_count, exe_dir,
                               dump_ast, dump_mods, verify, quiet,
                               rich, context_lines, strict_types, report_dead, strict_vis, run_theory,
                               lint, optimize, opt_level, emit_ast, emit_sexp, time_passes, dump_cfg, emit_air4, emit_cps, emit_dtree, fmt_out, print_src, out_path,
                               deny_leaks, null);

    return finish_run(rr, input, fmt_out, quiet);
}

// Collect the names a module declares, so suggestions come from real symbols
// rather than the whole intern table.
fn usz collect_decl_names(Node* n, uint* out, usz cap, usz count, int depth)
{
    if (n == null || depth > 60 || count >= cap) { return count; }
    if (pfront_core::is_decl(n.kind) && n.name_id != 0)
    {
        bool dup = false;
        for (usz i = 0; i < count; i++) { if (out[i] == n.name_id) { dup = true; } }
        if (!dup) { out[count] = n.name_id; count = count + 1; }
    }
    for (usz i = 0; i < n.child_count; i++)
    {
        count = collect_decl_names(n.children[i], out, cap, count, depth + 1);
    }
    return count;
}

fn void suggest_for_unresolved(Node* root, pfront_ext::Suggester* sug,
                               pfront_core::Interner* it,
                               pfront_core::DiagBag* diags,
                               char* file, int depth)
{
    uint[512] names;
    usz n = collect_decl_names(root, &names[0], 512, 0, 0);
    if (n == 0) { return; }
    walk_suggest(root, sug, &names[0], n, it, diags, file, 0);
}

fn void walk_suggest(Node* node, pfront_ext::Suggester* sug,
                     uint* names, usz name_count,
                     pfront_core::Interner* it, pfront_core::DiagBag* diags,
                     char* file, int depth)
{
    if (node == null || depth > 200) { return; }
    if (node.kind == Nk.N_EXPR_IDENT && node.resolved == null
        && node.sym == null && node.name_id != 0)
    {
        uint m = sug.best_match(node.name_id, names, name_count);
        if (m != 0)
        {
            char* cand = it.text(m);
            if (cand != null)
            {
                diags.add(pfront_core::Severity.SEV_NOTE,
                          pfront_core::Phase.PH_RESOLVE, 3005,
                          node.line, node.col,
                          "a similarly named declaration exists", cand, file);
            }
        }
    }
    for (usz i = 0; i < node.child_count; i++)
    {
        walk_suggest(node.children[i], sug, names, name_count, it, diags, file, depth + 1);
    }
}
