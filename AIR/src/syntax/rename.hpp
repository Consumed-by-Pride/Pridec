#pragma once
#include "document.hpp"
namespace air4::syntax {
// Lexical rename of one bound declaration. Renaming never repairs damaged
// syntax and never resolves an ambiguous spelling. The whole candidate file
// must reparse with the same token kinds, declarations and binding edges.
string rename_symbol(const Snapshot& doc, size_t byte, string_view name);
} // namespace air4::syntax
