#pragma once
#include "document.hpp"
namespace air4::syntax {
// Minimal single-edit list turning one text into another, computed on the
// lossless token streams. Edits are ordered, non-overlapping and use the
// before-text byte coordinates; applying them reproduces the target bytes
// exactly, including trivia. The search is bounded: token counts and edit
// distance have fixed caps, and when either is exceeded the result is a
// single replacement hunk with limited=true rather than an exhaustive diff.
struct Edit {
    Span before, after;
};
struct Difference {
    vector<Edit> edits;
    bool limited = false;
    size_t distance = 0; // changed token count on the bounded path
};
Difference compare_text(string_view before, string_view after);
string diff_json(string_view before, string_view after);
// Result of a three-way token merge. Clean means every edit from both sides
// could be applied without overlapping; conflicts lists the base ranges that
// both sides changed incompatibly.
struct MergeEdit {
    Span before;
    string inserted;
};
struct Merge {
    bool clean = false;
    bool limited = false;
    vector<MergeEdit> edits; // base coordinates, literal replacement text
    vector<Span> conflicts;
    string text; // base text with all nonconflicting edits applied
};
Merge merge_text(string_view base, string_view ours, string_view theirs);
string merge_json(string_view base, string_view ours, string_view theirs);
} // namespace air4::syntax
