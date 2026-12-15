#pragma once
#include "document.hpp"
namespace air4::syntax {
// Normalize horizontal spacing between significant tokens while preserving
// comments, line breaks, leading indentation and every token byte. Gaps that
// contain a newline or comment are left untouched, as is a line's first gap.
struct SpaceOptions {
    bool space_after_commas = true;
    bool tight_colons = true;   // preserve literal and declaration colon forms
    bool around_arrows = true;  // one space on each side of '->'
    bool around_equal = true;   // one space on each side of '='
    bool around_bar = true;     // one space on each side of '|'
    size_t limit = 32 * 1024 * 1024;
};
struct SpaceEdit {
    Span range;
    string text;
};
struct SpaceReport {
    vector<SpaceEdit> edits;
    string text;
    size_t skipped = 0; // same-line gap pairs left alone were comments/newlines
};
SpaceReport normalize_space(const Snapshot& doc, const SpaceOptions& options = {});
string space_report_json(const Snapshot& doc, const SpaceOptions& options = {});
} // namespace air4::syntax
