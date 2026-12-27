// AIR -> LAIR: the reference translation (specs/lowering.md, draft 0.1).
//
// This is deliberately the smallest interesting translation in the tree: a
// verified AIR module becomes a LAIR module with the same names, signatures,
// widths and behavior, by flattening structured bodies into labeled blocks.
// No binding is reordered, folded or dropped; only transfers change shape:
//
//   join ^k(params) { K } in { C }  ->  a new block for K (allocated first, so
//                                       backedges can target it), C stays in
//                                       the current block
//   if c { A } else { B }           ->  br c, ^yes(), ^no()  (two fresh blocks)
//   <v | ^exit>                     ->  ret v
//   <v | ^k>                        ->  jump ^K(v)
//   jump ^k(args)                   ->  jump ^K(args)   (labels remapped)
//   trap;                           ->  trap;
//
// The procedure in the spec has four steps and this file follows them in
// order: (1) signatures and the entry/return mapping are module-level and
// mostly implicit — extern functions keep their signature and gain no body,
// and the `as` destination becomes `ret`, never a block; (2) bindings move
// wholesale into the current block, evaluation order untouched; (3) terminal
// commands translate per the table, with join blocks allocated before either
// body so feedback resolves; (4) structurally unreachable blocks are pruned
// and the result is verified independently before it leaves this file.
//
// Two robustness properties the previous recursive version did not have:
// emission runs on an explicit task stack, so nesting depth is bounded by
// the reader's body budget, not by the C++ call stack; and every diagnostic
// carries the source location of the transfer that caused it, instead of a
// bare std::logic_error / std::out_of_range from deep inside the walk.

#include "ir.hpp"
#include <algorithm>
#include <unordered_map>
#include <utility>
#include <vector>

namespace air4 {
namespace {

// One unit of unfinished lowering work. `Emit` translates AIR block `src`
// into LAIR block `dst`; `FinishBranch` installs a prepared Branch end into
// `dst` after both arms have been emitted. A LIFO stack of these tasks
// reproduces the old recursive depth-first walk exactly: allocation order
// (entry, then ^b1, ^b2, ... in the order bodies are entered), binding order
// and edge construction are unchanged, which the corpus diff in the gate
// scripts pins byte for byte.
struct Task {
    enum class What { Emit, FinishBranch } what;
    size_t src = 0; // Emit: index into Function::blocks (AIR side)
    size_t dst = 0; // Emit/FinishBranch: index into output (LAIR side)
    End end;        // FinishBranch: the Branch end, prepared at allocation
};

struct Lowerer {
    Function& f;
    vector<Block> output;
    // Step 2's destination map: AIR join/destination names to the LAIR block
    // that implements each. The function's own exit "destination" is absent
    // by design — a cut to it becomes `ret`, never a jump to a block.
    std::unordered_map<string, size_t> destinations;

    // Fresh block names are index-derived (^entry, then ^b1, ^b2, ... in
    // allocation order), never copied from AIR labels, so an author who
    // names a join ^entry or ^b1 cannot collide with generated blocks:
    // author names live only as keys in `destinations`, never as labels.
    size_t new_block(const Params& params = {}) {
        const size_t i = output.size();
        auto& b = output.emplace_back();
        b.label = i == 0 ? "^entry" : "^b" + std::to_string(i);
        b.params = params;
        return i;
    }

    const string& resolve(const Location& at, const string& dest) {
        const auto it = destinations.find(dest);
        if (it == destinations.end())
            at.fail("unknown destination " + dest + " in AIR body");
        return output[it->second].label;
    }

    // Translate one AIR block into LAIR block `dst`, pushing any child-body
    // work onto `stack`. References into `output` are never held across a
    // new_block() call: allocation may reallocate the vector.
    void emit_one(size_t src, size_t dst, vector<Task>& stack) {
        Block& body = f.blocks[src];
        output[dst].at = body.at;
        // Step 2: bindings move wholesale, in order, before any transfer
        // work. Lowering never reorders evaluation.
        std::ranges::move(body.bindings, std::back_inserter(output[dst].bindings));
        End& e = body.end;
        switch (e.kind) {
        case Kind::Join: {
            // Step 3: allocate the join block BEFORE translating either
            // body, so the continuation body (and any backedge from the
            // current body) can resolve jumps to it immediately.
            const size_t joined = new_block(e.params);
            destinations.emplace(e.dest, joined);
            // LIFO: push the continuation first so the join body — the
            // first body of the recursive formulation — runs next.
            stack.push_back(Task{Task::What::Emit, e.second, dst, {}});
            stack.push_back(Task{Task::What::Emit, e.first, joined, {}});
            return;
        }
        case Kind::If: {
            const size_t yes = new_block();
            const size_t no = new_block();
            End br;
            br.at = e.at;
            br.kind = Kind::Branch;
            br.value = e.value;
            br.edges = {{output[yes].label, {}}, {output[no].label, {}}};
            // The Branch end lands in `dst` only after both arms exist.
            stack.push_back(Task{Task::What::FinishBranch, 0, dst, std::move(br)});
            stack.push_back(Task{Task::What::Emit, e.second, no, {}});
            stack.push_back(Task{Task::What::Emit, e.first, yes, {}});
            return;
        }
        case Kind::Cut:
            if (e.dest == f.exit) {
                e.kind = Kind::Return;
            } else {
                const string target = resolve(e.at, e.dest);
                e.kind = Kind::Jump;
                e.edges.push_back({target, {e.value}});
            }
            break;
        case Kind::Jump:
            for (auto& edge : e.edges)
                edge.label = resolve(e.at, edge.label);
            break;
        case Kind::Trap:
            break;
        default:
            // Branch/Return(Kind) are LAIR terminators; verified AIR never
            // reaches this arm. Say where, instead of aborting the process
            // with an unlocated logic_error as the old switch did.
            e.at.fail("unexpected transfer: LAIR-only terminator in AIR input");
        }
        output[dst].end = std::move(e);
    }

    void run() {
        // A verified non-extern function always has an entry block. An
        // empty body is left untouched here so the verifier — not a crash
        // in the translator — is what judges it.
        if (f.blocks.empty())
            return;
        vector<Task> stack;
        stack.push_back(Task{Task::What::Emit, 0, new_block(), {}});
        while (!stack.empty()) {
            Task task = std::move(stack.back());
            stack.pop_back();
            if (task.what == Task::What::FinishBranch) {
                output[task.dst].end = std::move(task.end);
                continue;
            }
            emit_one(task.src, task.dst, stack);
        }
        f.exit.clear();
        f.blocks = std::move(output);
        // Step 4: prune structurally unreachable blocks. Reachability
        // follows both edges of a conditional (Flow, not evaluation), so
        // this is not constant folding: an unused join whose body captures
        // outer values disappears only because no path can enter it.
        const Flow flow(f);
        vector<bool> reachable(f.blocks.size(), false);
        for (const size_t i : flow.order)
            reachable[i] = true;
        vector<Block> kept;
        kept.reserve(f.blocks.size());
        for (size_t i = 0; i < f.blocks.size(); ++i)
            if (reachable[i])
                kept.push_back(std::move(f.blocks[i]));
        f.blocks = std::move(kept);
    }
};

} // namespace

void lower(Module& m) {
    if (m.low)
        throw std::invalid_argument("lower requires AIR input");
    for (auto& function : m.functions) {
        // Step 1: extern functions are signatures only — nothing to flatten,
        // and their declarations must survive byte-for-byte in spirit.
        if (function.is_extern)
            continue;
        Lowerer{function, {}, {}}.run();
    }
    m.low = true;
    // The translated graph is checked again, independently, before any
    // caller sees it: lowering is a producer, not a proof.
    verify(m);
}

} // namespace air4
