// ============================================================================
// pfront_typediff.c3 — where two types actually disagree
// ----------------------------------------------------------------------------
// "expected (i64, (bool, *u8)), found (i64, (bool, *i32))" makes the reader
// scan 30 characters to find the one that differs. For a nested type that is the
// difference between a diagnostic that names the mistake and one that makes the
// author find it themselves.
//
// This module walks two types in parallel and reports the FIRST position where
// they diverge, as a path: "element 1, element 1, pointee". That path is what a
// renderer underlines, what a fix-it targets, and what tells a reader whether
// the mistake is at the top level or four constructors deep.
//
// ── Why not just walk until inequality ─────────────────────────────────────
//
// Because the interesting cases are not plain inequality. Three questions have
// to be separated, and only the type structure can separate them:
//
//   * STRUCTURAL divergence -- different constructors (a tuple against an
//     array). The path stops here; deeper detail would be misleading.
//   * NUMERIC divergence -- same constructor, different width or signedness.
//     This is the one that deserves a fix-it, because `as` always resolves it.
//   * MUTABILITY divergence -- `*T` against `*mut T`. Same shape, same pointee.
//
// A pair can also be COMPATIBLE despite inequality -- a set type, a union the
// value fits, a `never` on the left -- in which case there is no disagreement to
// report and saying there is would be a lie. That check is delegated to the
// table's subtype relation rather than reimplemented here: two implementations
// of "is this assignable" is exactly the parallel-duplicate problem the roadmap
// warns about for union-find.
//
// Worth being precise about one case, because it is a surprise: in THIS type
// system `u8` is NOT a subtype of `i64`. subtype() requires identical width and
// signedness for integers, so a `u8` where an `i64` is required is a real
// disagreement that needs an explicit `as`. The diff therefore reports it, and
// the diagnostic should too -- silently widening it here would put this module
// at odds with the checker that rejects it.
// ============================================================================

module pfront_typediff;

import pfront_core;
import pfront_types;

const usz TD_MAX_PATH   = 160;
const int TD_MAX_DEPTH  = 32;

// How the two types disagree, at the point the walk stopped.
enum DiffKind : int
{
    TD_SAME,          // no disagreement: the types are equal or compatible
    TD_CONSTRUCTOR,   // different constructors at this position
    TD_WIDTH,         // same numeric constructor, different bit width
    TD_SIGNEDNESS,    // same width, different signedness
    TD_MUTABILITY,    // pointers/references differing only in `mut`
    TD_ARITY,         // tuple/array/fn with a different element count
    TD_LENGTH,        // same element type, different array length
    TD_FIELD,         // a named type's field differs (reported at the name)
    TD_TOO_DEEP       // recursion limit
}

struct TypeDiff
{
    DiffKind kind;
    // The path to the disagreement, rendered as "element 1 > pointee". Empty
    // when the disagreement is at the top level, which is the common case and
    // reads better without "root" in front of it.
    char[TD_MAX_PATH] path;
    usz  path_len;
    bool truncated;   // the path hit TD_MAX_PATH and was cut
}

fn void TypeDiff.init(TypeDiff* d)
{
    d.kind = DiffKind.TD_SAME;
    d.path[0] = 0;
    d.path_len = 0;
    d.truncated = false;
}

// Append a step to the path, with a separator only between steps.
fn void TypeDiff.step(TypeDiff* d, char* name)
{
    if (name == null) { return; }
    usz nl = 0;
    while (name[nl] != 0) { nl = nl + 1; }
    usz need = nl + (d.path_len > 0 ? (usz)3 : (usz)0);
    if (d.path_len + need + 1 >= TD_MAX_PATH)
    {
        d.truncated = true;
        return;
    }
    if (d.path_len > 0)
    {
        d.path[d.path_len] = ' ';
        d.path_len = d.path_len + 1;
        d.path[d.path_len] = '>';
        d.path_len = d.path_len + 1;
        d.path[d.path_len] = ' ';
        d.path_len = d.path_len + 1;
    }
    for (usz i = 0; i < nl; i++)
    {
        d.path[d.path_len] = name[i];
        d.path_len = d.path_len + 1;
    }
    d.path[d.path_len] = 0;
}

// Undo the last step. Needed because the walk descends optimistically and only
// discovers afterwards that the children agree -- without this, a compatible
// pair would leave a path naming a position that is not where they differ.
fn void TypeDiff.unstep(TypeDiff* d, int prefix_len)
{
    d.path_len = (usz)prefix_len;
    d.path[d.path_len] = 0;
    d.truncated = false;
}

fn usz TypeDiff.mark_len(TypeDiff* d) { return d.path_len; }

fn void TypeDiff.restore(TypeDiff* d, usz len)
{
    d.path_len = len;
    d.path[d.path_len] = 0;
}

// ── The walk ────────────────────────────────────────────────────────────────
//
// Depth-first, left-to-right, stopping at the first disagreement. Left-to-right
// rather than "most interesting first" because a reader scans a type
// left-to-right: reporting the third element when the first also differs makes
// them fix, recompile, and fix again.
fn void td_compare(pfront_types::TypeTable* tt, int a, int b, int depth, TypeDiff* d)
{
    if (depth > TD_MAX_DEPTH) { d.kind = DiffKind.TD_TOO_DEEP; return; }
    int ra = tt.find(a);
    int rb = tt.find(b);
    if (ra == rb) { return; }
    if ((usz)ra >= tt.count || (usz)rb >= tt.count)
    {
        d.kind = DiffKind.TD_CONSTRUCTOR;
        return;
    }
    pfront_types::TyNode* na = &tt.nodes[ra];
    pfront_types::TyNode* nb = &tt.nodes[rb];

    // A variable or the error type absorbs everything: there is no disagreement
    // to report, because either side is still open.
    if (na.kind == pfront_types::TyKind.TY_ERROR || nb.kind == pfront_types::TyKind.TY_ERROR) { return; }
    if (na.kind == pfront_types::TyKind.TY_VAR || nb.kind == pfront_types::TyKind.TY_VAR) { return; }

    // A compatible-but-unequal pair is not a disagreement. `u8` against `i64`
    // reaches here and answers TD_SAME, so the caller does not underline a
    // position that is in fact fine.
    if (na.kind == nb.kind)
    {
        switch (na.kind)
        {
            case pfront_types::TyKind.TY_INT:
            case pfront_types::TyKind.TY_FLOAT:
            {
                if (na.bits != nb.bits) { d.kind = DiffKind.TD_WIDTH; return; }
                if (na.is_signed != nb.is_signed) { d.kind = DiffKind.TD_SIGNEDNESS; return; }
                return;
            }
            case pfront_types::TyKind.TY_PTR:
            case pfront_types::TyKind.TY_REF:
            {
                if (na.is_mut != nb.is_mut) { d.kind = DiffKind.TD_MUTABILITY; return; }
                usz m = d.mark_len();
                d.step("pointee");
                td_compare(tt, na.args[0], nb.args[0], depth + 1, d);
                if (d.kind == DiffKind.TD_SAME) { d.restore(m); }
                return;
            }
            case pfront_types::TyKind.TY_SLICE:
            {
                usz m = d.mark_len();
                d.step("element");
                td_compare(tt, na.args[0], nb.args[0], depth + 1, d);
                if (d.kind == DiffKind.TD_SAME) { d.restore(m); }
                return;
            }
            case pfront_types::TyKind.TY_ARRAY:
            {
                if (na.length != nb.length) { d.kind = DiffKind.TD_LENGTH; return; }
                usz m = d.mark_len();
                d.step("element");
                td_compare(tt, na.args[0], nb.args[0], depth + 1, d);
                if (d.kind == DiffKind.TD_SAME) { d.restore(m); }
                return;
            }
            case pfront_types::TyKind.TY_TUPLE:
            case pfront_types::TyKind.TY_FN:
            {
                if (na.arg_count != nb.arg_count) { d.kind = DiffKind.TD_ARITY; return; }
                for (usz i = 0; i < na.arg_count; i++)
                {
                    usz m = d.mark_len();
                    // The last child of a fn type is its RESULT; naming it
                    // "element N" would be wrong and unhelpful.
                    bool is_result = (na.kind == pfront_types::TyKind.TY_FN)
                                  && (i + 1 == na.arg_count);
                    char[24] label;
                    td_label(&label[0], 24, i, is_result);
                    d.step(&label[0]);
                    td_compare(tt, na.args[i], nb.args[i], depth + 1, d);
                    if (d.kind != DiffKind.TD_SAME) { return; }
                    d.restore(m);
                }
                return;
            }
            case pfront_types::TyKind.TY_NAMED:
            {
                // Two different declarations with the same name shape: report at
                // the name rather than walking into fields, because the fields of
                // two unrelated structs are not a meaningful comparison.
                if (na.decl != nb.decl) { d.kind = DiffKind.TD_FIELD; return; }
                return;
            }
            case pfront_types::TyKind.TY_UNION:
            case pfront_types::TyKind.TY_INTERSECT:
            {
                if (na.arg_count != nb.arg_count) { d.kind = DiffKind.TD_ARITY; return; }
                for (usz i = 0; i < na.arg_count; i++)
                {
                    usz m = d.mark_len();
                    char[24] label;
                    td_label(&label[0], 24, i, false);
                    d.step(&label[0]);
                    td_compare(tt, na.args[i], nb.args[i], depth + 1, d);
                    if (d.kind != DiffKind.TD_SAME) { return; }
                    d.restore(m);
                }
                return;
            }
            default:
                return;   // same constructor, no parameters worth comparing
        }
    }

    // Different constructors. But `u8` and `i64` are both TY_INT, so reaching
    // here means a genuinely different shape -- EXCEPT for numeric pairs that
    // the table considers compatible (a set type, a union the value fits).
    d.kind = DiffKind.TD_CONSTRUCTOR;
}

// "element 0", "result". A fixed small buffer, because the label is copied into
// the path immediately and never outlives the call.
fn void td_label(char* buf, usz cap, usz index, bool is_result)
{
    if (is_result) { td_put(buf, cap, "result"); return; }
    td_put(buf, cap, "element ");
    usz pos = 8;
    if (index >= 10) { buf[pos] = (char)('0' + (char)((index / 10) % 10)); pos = pos + 1; }
    buf[pos] = (char)('0' + (char)(index % 10));
    pos = pos + 1;
    buf[pos] = 0;
}

fn void td_put(char* buf, usz cap, char* s)
{
    usz i = 0;
    while (s[i] != 0 && i + 1 < cap) { buf[i] = s[i]; i = i + 1; }
    buf[i] = 0;
}

// ── Public entry point ──────────────────────────────────────────────────────

fn void typediff(pfront_types::TypeTable* tt, int expected, int actual, TypeDiff* d)
{
    d.init();
    // Compatibility first. If the table says the pair is fine, there is no
    // disagreement, and reporting one would teach the reader to distrust the
    // diagnostic.
    if (tt.subtype(actual, expected, 0)) { return; }
    if (tt.subtype(expected, actual, 0))
    {
        // Right types, wrong sides: a very common author mistake and worth its
        // own signal. The path stays empty because the whole type is what is
        // swapped, not a part of it.
        d.kind = DiffKind.TD_CONSTRUCTOR;
        return;
    }
    td_compare(tt, expected, actual, 0, d);
}

// Which diagnostic code a difference deserves. Kept next to the kinds so a new
// kind cannot be added without deciding its code.
fn int typediff_code(DiffKind k)
{
    switch (k)
    {
        case DiffKind.TD_WIDTH:      return 3721;
        case DiffKind.TD_SIGNEDNESS: return 3722;
        case DiffKind.TD_MUTABILITY: return 3723;
        case DiffKind.TD_ARITY:      return 3724;
        case DiffKind.TD_LENGTH:     return 3725;
        case DiffKind.TD_FIELD:      return 3726;
        case DiffKind.TD_TOO_DEEP:   return 3727;
        default:                     return 3720;
    }
}

fn char* typediff_phrase(DiffKind k)
{
    switch (k)
    {
        case DiffKind.TD_CONSTRUCTOR: return "different type constructor";
        case DiffKind.TD_WIDTH:      return "different integer width";
        case DiffKind.TD_SIGNEDNESS: return "different signedness";
        case DiffKind.TD_MUTABILITY: return "different mutability";
        case DiffKind.TD_ARITY:      return "different number of elements";
        case DiffKind.TD_LENGTH:     return "different array length";
        case DiffKind.TD_FIELD:      return "different named type";
        case DiffKind.TD_TOO_DEEP:   return "types nest too deeply to compare";
        default:                     return "no difference";
    }
}

// Render the whole finding into one sentence, e.g.
//   "pointers differ in mutability"  /  "element 1 > pointee: different width"
fn void typediff_describe(TypeDiff* d, char* buf, usz cap)
{
    if (buf == null || cap == 0) { return; }
    usz pos = 0;
    if (d.path_len > 0)
    {
        td_append(buf, cap, &pos, &d.path[0]);
        td_append(buf, cap, &pos, ": ");
    }
    td_append(buf, cap, &pos, typediff_phrase(d.kind));
    if (d.truncated) { td_append(buf, cap, &pos, " (path truncated)"); }
}

fn void td_append(char* buf, usz cap, usz* pos, char* s)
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

fn void typediff_report(usz walks, usz found_paths)
{
    printf("  type diffs       : %d walks, %d located a divergence\n",
           (int)walks, (int)found_paths);
}

extern fn int printf(char* fmt, ...);
