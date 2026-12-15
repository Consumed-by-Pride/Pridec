#pragma once
#include "document.hpp"

namespace air4::syntax {
// A proposal references the original snapshot, never the result of an
// earlier edit. Callers decide whether to apply a complete candidate.
struct Proposal {
    vector<Fix> edits;
    string_view origin;
};

bool punctuation_only(Tag tag);

class Repair {
    const Snapshot& doc;
    size_t attempts = 0;
    size_t remaining_bytes = 0;
    bool limited = false;
    vector<Proposal> tested;
    vector<size_t> successful;

    bool try_plan(Proposal plan);
    void reported();
    void predicted();
    void closing_sequence();
    void search();
    string render() const;

  public:
    explicit Repair(const Snapshot& snapshot) : doc(snapshot) {}
    string run();
};
} // namespace air4::syntax
