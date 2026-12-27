#pragma once
#include "ir.hpp"

namespace air4 {
// ── C backend (scalar integer subset) ───────────────────────────────────────
// AIR 4 is a value language: every binding names a value, every transfer carries
// arguments, and lowering turns the structured bodies into blocks with edges.
// That shape translates to C almost mechanically — a block becomes a label, an
// edge becomes parameter assignments and a `goto`, and a binding becomes an
// assignment to a function-scope variable. What it does NOT translate without a
// decision is anything with a memory model or a foreign boundary: `stack`,
// `addr`, `load`, `store`, `gptr`, inline `asm`, indirect `calli`/`fnptr`, and
// the float widths, whose semantics in this tree live in the interpreter's
// toy memory and in the emitter's target model rather than in AIR.
//
// So the backend translates a subset and REFUSES the rest by name, one reason
// per module, so a gate can count what it covered instead of pretending.
string cbackend_refusal(const Module& m);

// Emit one C translation unit for `m`. Lowers first when `m.low` is false, and
// verifies before and after. Throws std::invalid_argument when
// `cbackend_refusal` is non-empty.
string cbackend(Module m);
} // namespace air4
