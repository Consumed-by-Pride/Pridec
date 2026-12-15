#pragma once
#include "document.hpp"
#include "lexer.hpp"

namespace air4::syntax {
// Fallback for damaged or nonlocal changes: parse the whole grammar but
// re-scan only the necessary lines. A lexer checkpoint is safe after an
// unchanged physical newline because AIR has no multiline tokens.
class Relex {
    const Snapshot& old;
    Source& next;
    size_t prefix = 0;
    size_t suffix = 0;
    size_t cursor = 0;
    size_t restart = 0;
    size_t resume = 0;
    size_t previous_resume = 0;
    size_t delivered = 0;
    void cover_errors(Span& affected) const;
    size_t left_boundary(size_t offset) const;
    size_t right_boundary(size_t offset) const;
    Token reuse();

  public:
    Relex(const Snapshot& old, Source& changed, Impact change);
    Token pull(Lexer& lexer);
    Update summary() const;
};
} // namespace air4::syntax
