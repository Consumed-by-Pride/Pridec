#include "ir.hpp"
#include <algorithm>
#include <unordered_map>
#include <iterator>

namespace air4 {
namespace {
struct Builder {
    Function& f;
    vector<Block> output;
    std::unordered_map<string, string> destinations;

    size_t block(const Params& params = {}) {
        auto i = output.size();
        auto& b = output.emplace_back();
        b.label = i ? "^b" + std::to_string(i) : "^entry";
        b.params = params;
        return i;
    }
    void emit(size_t src, size_t dst) {
        auto& b = f.blocks[src];
        auto& out = output[dst];
        out.at = b.at;
        std::ranges::move(b.bindings, std::back_inserter(out.bindings));
        auto& e = b.end;
        switch (e.kind) {
        case Kind::Join: {
            // Allocate before either body: feedback can target the join itself.
            auto id = block(e.params);
            destinations.emplace(e.dest, output[id].label);
            emit(e.first, id);
            emit(e.second, dst);
            return;
        }
        case Kind::If: {
            auto yes = block(), no = block();
            e.kind = Kind::Branch;
            e.edges = {{output[yes].label, {}}, {output[no].label, {}}};
            emit(e.first, yes);
            emit(e.second, no);
            output[dst].end = std::move(e);
            return;
        }
        case Kind::Cut:
            if (e.dest == f.exit) e.kind = Kind::Return;
            else {
                e.kind = Kind::Jump;
                e.edges.push_back({destinations.at(e.dest), {e.value}});
            }
            break;
        case Kind::Jump:
            for (auto& edge : e.edges) edge.label = destinations.at(edge.label);
            break;
        case Kind::Trap: break;
        default: throw std::logic_error("unexpected transfer");
        }
        out.end = std::move(e);
    }
    void run() {
        emit(0, block());
        f.exit.clear();
        f.blocks = std::move(output);
        auto flow = Flow(f);
        vector<bool> reachable(f.blocks.size());
        for (auto i : flow.order) reachable[i] = true;
        vector<Block> kept;
        for (size_t i = 0; i < f.blocks.size(); ++i)
            if (reachable[i]) kept.push_back(std::move(f.blocks[i]));
        f.blocks = std::move(kept);
    }
};
} // namespace
void lower(Module& m) {
    if (m.low) throw std::invalid_argument("lower requires AIR input");
    for (auto& f : m.functions) {
        if (f.is_extern) continue; // signature only — no body to restructure
        Builder{f, {}, {}}.run();
    }
    m.low = true;
    verify(m);
}
} // namespace air4
