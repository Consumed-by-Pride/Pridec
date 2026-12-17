#pragma once
#include "document.hpp"
namespace air4::syntax {
// Verify that candidate has the same significant-token sequence and the same
// tree shape as doc, ignoring only trivia boundaries. A rewrite that only
// moves whitespace or comments passes; one that changes any spelling, token
// kind, node kind, or significant-token span fails. Throws std::logic_error
// with a description of the first mismatch; callers treat that as an internal
// invariant violation, never as a user input error.
void check_equivalent(const Snapshot& doc, string_view candidate);
} // namespace air4::syntax
