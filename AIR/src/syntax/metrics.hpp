#pragma once
#include "document.hpp"
namespace air4::syntax {
// Deterministic structural metrics for a recovered syntax tree. These are
// descriptive counts only: no parser-performance or semantic claim follows.
struct Metrics {
    size_t tokens = 0, significant = 0, comments = 0, newlines = 0;
    size_t nodes = 0, bindings = 0, declarations = 0, bodies = 0, blocks = 0;
    size_t max_depth = 0, max_tokens_in_node = 0, max_bindings_in_body = 0;
    size_t errors = 0, diagnostics = 0, bytes = 0;
    size_t control_edges = 0, calls = 0, primitives = 0;
};
Metrics measure(const Snapshot& doc);
string metrics_json(const Snapshot& doc);
} // namespace air4::syntax
