#pragma once
#include "document.hpp"
namespace air4::syntax {
// Project a recovered tree into a smaller, still validated description.
// This is not a reachability proof or a workflow scheduler. It only groups
// direct children of bodies/blocks into source-order steps. Conditions,
// continuations and bindings remain visible; executed order is not claimed.
string summarize(const Snapshot& doc);
} // namespace air4::syntax
