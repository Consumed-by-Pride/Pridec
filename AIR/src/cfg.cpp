#include "ir.hpp"
#include <algorithm>
#include <unordered_map>

namespace air4 {
Flow::Flow(const Function& f) : predecessors(f.blocks.size()) {
    std::unordered_map<string, size_t> labels;
    for (size_t i = 0; i < f.blocks.size(); ++i) {
        const auto& b = f.blocks[i];
        if (!labels.emplace(b.label, i).second) b.at.fail("duplicate block " + b.label);
    }
    vector<vector<size_t>> successors(f.blocks.size());
    for (size_t i = 0; i < f.blocks.size(); ++i) {
        const auto& end = f.blocks[i].end;
        for (const auto& edge : end.edges) {
            auto target = labels.find(edge.label);
            if (target == labels.end()) end.at.fail("unknown block " + edge.label);
            size_t j = target->second;
            if (!j) end.at.fail("cannot jump to ^entry");
            successors[i].push_back(j);
            predecessors[j].push_back(i);
        }
    }
    vector<bool> seen(f.blocks.size());
    vector<std::pair<size_t, size_t>> stack{{0, 0}};
    seen[0] = true;
    while (!stack.empty()) {
        auto& [i, slot] = stack.back();
        if (slot == successors[i].size()) {
            order.push_back(i);
            stack.pop_back();
        } else {
            size_t j = successors[i][slot++];
            if (!seen[j]) { seen[j] = true; stack.emplace_back(j, 0); }
        }
    }
    std::ranges::reverse(order);
}

// Immediate dominators by reverse-postorder iteration. No quadratic sets of
// dominators. Unreachable predecessors cannot constrain a reachable block.
vector<vector<size_t>> Flow::dominator_tree() const {
    const size_t n = predecessors.size();
    vector<size_t> idom(n, n), rank(n, n);
    for (size_t i = 0; i < order.size(); ++i) rank[order[i]] = i;
    idom[0] = 0;
    bool changed;
    do {
        changed = false;
        for (size_t b : order) {
            if (!b) continue;
            size_t a = n;
            for (size_t p : predecessors[b]) {
                if (idom[p] == n) continue;
                if (a == n) a = p;
                while (a != p) {
                    if (rank[a] > rank[p]) a = idom[a];
                    else p = idom[p];
                }
            }
            if (idom[b] != a) { idom[b] = a; changed = true; }
        }
    } while (changed);
    vector<vector<size_t>> children(n);
    for (size_t i : order) if (i) children[idom[i]].push_back(i);
    return children;
}
} // namespace air4
