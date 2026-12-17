#pragma once
#include "names.hpp"
namespace air4::syntax {
// Caller/callee projection built from role-indexed function declarations and
// callee tokens. Unknown or ambiguous targets remain explicit unresolved
// edges; this is a navigation view, not a verifier result.
string call_graph(const Snapshot& doc);
// Resolve a declaration or reference at byte to one binding and list its
// declaration and every indexed use. Unresolved names are returned explicitly.
string symbol_references(const Snapshot& doc, size_t byte);
// List names without a unique visible declaration, including ambiguous
// duplicate spellings, from the recovered name index.
string unresolved_names(const Snapshot& doc);
} // namespace air4::syntax
