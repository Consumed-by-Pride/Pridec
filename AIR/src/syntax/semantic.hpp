#pragma once
#include "document.hpp"
namespace air4::syntax {
// Editor-facing semantic token projection. Tokens include comments and
// literals; whitespace and EOF are omitted. Roles override lexical classes.
string semantic_tokens(const Snapshot& doc);
// Nested selection ranges from the smallest syntax owner at byte outward to
// the file. Position is a byte offset, clamped only by Snapshot::locate.
string selection_ranges(const Snapshot& doc, size_t byte);
} // namespace air4::syntax
