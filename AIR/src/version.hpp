// The version every AIR-side tool reports.
//
// The canonical copy is `VERSION` at the repository root; `AIR/Makefile` reads
// it and stamps it here at compile time, so there is no second copy to drift.
// A build with no VERSION beside it (a bare source drop) reports "unknown"
// rather than inventing a number.
#pragma once

#ifndef PRIDE_VERSION
#define PRIDE_VERSION "unknown"
#endif

namespace air4 {
inline constexpr const char* pride_version = PRIDE_VERSION;
} // namespace air4
