#pragma once
#include "document.hpp"
namespace air4::syntax {
// Rewrite leading indentation only. Every other byte (comments, trailing
// spaces, line endings, token spacing) is preserved verbatim. Indentation is
// derived from the innermost node whose opening brace starts the line or the
// enclosing body/block node, two spaces per syntax level. A file that does
// not parse cleanly is rejected rather than guessed.
string reindent(const Snapshot& doc, size_t width = 2, size_t limit = 32 * 1024 * 1024);
} // namespace air4::syntax
