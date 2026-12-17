#pragma once
#include "names.hpp"
namespace air4::syntax {
// Advisory structural diagnostics over the recovered syntax tree. This is
// deliberately separate from parser diagnostics and semantic verification:
// findings never make a document invalid and are safe on partial trees.
string lint(const Snapshot& doc, size_t nesting_limit = 8);
} // namespace air4::syntax
