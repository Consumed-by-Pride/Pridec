#include "facts.hpp"
#include <algorithm>
#include <array>
#include <map>
#include <set>

namespace air4 {
namespace {
uint64_t max_of(unsigned width) {
    if (width == 0)
        throw std::logic_error("range analysis saw an invalid width");
    // A pointer's width is ir.hpp's kPtrWidth: the interval over an address is
    // the full 64 bits, which keeps `Range::full` sound for `ptr` results.
    if (width > 64) return ~uint64_t{0};
    return width == 64 ? ~uint64_t{0} : (uint64_t{1} << width) - 1;
}
bool is_literal(const Value& v) { return !v.text.starts_with('%'); }
bool conversion(const string& op) {
    return op == "trunc" || op == "zext" || op == "sext" || op == "fpext" ||
           op == "fptrunc" || op == "sitofp" || op == "uitofp" || op == "fptosi" ||
           op == "fptoui" || op == "bitcast";
}
uint64_t literal_bits(std::string_view text) {
    if (text.empty())
        throw std::logic_error("range analysis saw an empty literal");
    uint64_t out = 0;
    for (char c : text) {
        if (c < '0' || c > '9')
            throw std::logic_error("range analysis saw a malformed literal");
        uint64_t digit = static_cast<uint64_t>(c - '0');
        if (out > (~uint64_t{0} - digit) / 10)
            throw std::logic_error("range analysis saw an overflowing literal");
        out = out * 10 + digit;
    }
    return out;
}
string quote(std::string_view text) {
    string out = "\"";
    for (char c : text) {
        unsigned char u = static_cast<unsigned char>(c);
        if (c == '"' || c == '\\')
            out += '\\', out += c;
        else if (u < 0x20 || u > 0x7e) {
            constexpr char hex[] = "0123456789abcdef";
            out += "\\u00";
            out += hex[u >> 4];
            out += hex[u & 15];
        } else
            out += c;
    }
    return out + "\"";
}
bool comparison(const string& op) { return op == "eq" || op == "ult" || op == "slt"; }
bool arithmetic(const string& op) { return op == "add" || op == "sub" || op == "mul"; }
bool bitwise(const string& op) { return op == "and" || op == "or" || op == "xor"; }
bool shift(const string& op) { return op == "shl" || op == "sar" || op == "shr"; }
} // namespace

Range Range::full(unsigned width) { return {0, max_of(width)}; }
Range range_union(Range a, Range b) { return {std::min(a.lo, b.lo), std::max(a.hi, b.hi)}; }
std::optional<Range> range_intersect(Range a, Range b) {
    Range out{std::max(a.lo, b.lo), std::min(a.hi, b.hi)};
    if (out.lo > out.hi)
        return {};
    return out;
}

namespace {
using Env = std::map<string, Range>;
// A comparison instruction names the value it tests and the constant it
// compares against. Only one side may be a literal for a single-edge fact.
struct Test {
    bool usable = false;
    string subject;
    uint64_t constant = 0;
    bool subject_left = false;
    string op;
    unsigned width = 0;
};
} // namespace

struct Facts::State {
    const Function& function;
    size_t limit;
    size_t used = 0;
    bool stopped = false;
    Flow flow;
    std::vector<Env> entries, exits, results;
    std::vector<bool> reached;
    std::map<string, unsigned> widths;
    std::map<string, size_t> labels;
    std::map<string, Test> tests;
    // A branch condition that is a boolean negation: sub(1, %t) or
    // sub(%t, 1) names the tested value %t it flips.
    std::map<string, string> negations;
    bool trap_proof;
    std::vector<size_t> rank;
    // Which branch slots are feasible after the block's bindings. Slots are
    // 0 (true) and 1 (false). A fixed condition enables exactly one slot.
    std::vector<std::array<bool, 2>> slots;

    bool charge(size_t units = 1) {
        if (stopped)
            return false;
        if (units > limit || used > limit - units) {
            stopped = true;
            return false;
        }
        used += units;
        return true;
    }
    static Test classify(const Binding& inst) {
        Test t;
        t.op = inst.op;
        if (!comparison(inst.op) || inst.args.size() != 2)
            return t;
        const auto& l = inst.args[0];
        const auto& r = inst.args[1];
        bool ll = is_literal(l), rl = is_literal(r);
        if (ll == rl)
            return t;
        // The constant-subject shortcut only knows integers: a decimal
        // literal cannot become an equality/orderedness constant.
        const Value& lit = ll ? l : r;
        if (lit.text.find_first_not_of("0123456789") != std::string_view::npos)
            return t;
        t.subject = ll ? r.text : l.text;
        t.subject_left = !ll;
        t.constant = literal_bits(lit.text);
        t.width = inst.width;
        t.usable = true;
        return t;
    }
    explicit State(const Function& f, size_t work_limit, bool proof)
        : function(f), limit(work_limit), flow(f), entries(f.blocks.size()), exits(f.blocks.size()),
          results(f.blocks.size()), reached(f.blocks.size()), trap_proof(proof),
          rank(f.blocks.size(), f.blocks.size()), slots(f.blocks.size(), {true, true}) {
        for (const auto& p : f.params)
            widths[p.name] = p.width;
        for (size_t i = 0; i < f.blocks.size(); ++i) {
            const auto& b = f.blocks[i];
            if (!labels.emplace(b.label, i).second)
                throw std::invalid_argument("duplicate block label in range analysis");
            for (const auto& p : b.params)
                widths[p.name] = p.width;
            for (const auto& inst : b.bindings) {
                widths[inst.name] = inst.result();
                // Several result names are the asm-only multi-output shape;
                // every extra is a typed result like the first.
                for (const auto& extra : inst.extras)
                    widths[extra] = inst.result();
                auto test = classify(inst);
                if (test.usable)
                    tests[inst.name] = std::move(test);
                else if (inst.op == "sub" && inst.args.size() == 2) {
                    // sub(1, %t) and sub(%t, 1) over integers are the
                    // negation of %t when %t is a boolean test; refine()
                    // looks the flipped slot up through this map.
                    bool one_left = is_literal(inst.args[0]) &&
                                    inst.args[0].text.find_first_not_of("0123456789") ==
                                        std::string_view::npos &&
                                    literal_bits(inst.args[0].text) == 1;
                    bool one_right = is_literal(inst.args[1]) &&
                                     inst.args[1].text.find_first_not_of("0123456789") ==
                                         std::string_view::npos &&
                                     literal_bits(inst.args[1].text) == 1;
                    if (one_left != one_right)
                        negations[inst.name] =
                            one_left ? inst.args[1].text : inst.args[0].text;
                }
            }
        }
        for (size_t i = 0; i < flow.order.size(); ++i)
            rank[flow.order[i]] = i;
    }
    unsigned width_of(const string& name) const {
        auto it = widths.find(name);
        if (it == widths.end())
            throw std::logic_error("range analysis saw an untyped value");
        return it->second;
    }
    Range range_in(const Env& env, const string& name) const {
        auto it = env.find(name);
        if (it != env.end())
            return it->second;
        // Verified dominance means the name is present; the full width is a
        // sound fallback if an environment was dropped for an unreachable edge.
        return Range::full(width_of(name));
    }
    Range range_of(const Env& env, const Value& v, unsigned expected) const {
        if (!is_literal(v))
            return range_in(env, v.text);
        // A decimal literal claims no integer range — floats stay unknown.
        if (v.text.find_first_not_of("0123456789") != std::string_view::npos)
            return Range::full(expected);
        uint64_t bits = literal_bits(v.text);
        if (bits > max_of(expected))
            throw std::logic_error("range analysis saw an out-of-range literal");
        return {bits, bits};
    }
    // A conversion keeps its value when the move is representable: widening
    // without reinterpretation, truncation that fits, sign extension of a
    // range that is entirely one side of the sign bit. Everything else —
    // float moves, bit reinterpretations, ranges that wrap — stays full.
    Range transfer_conversion(const Binding& inst, const Env& env) {
        if (!trap_proof || inst.args.size() != 1 || !is_int_width(inst.width))
            return Range::full(inst.result());
        const auto& source = inst.args[0];
        if (is_literal(source))
            return Range::full(inst.result());
        unsigned from = width_of(source.text);
        if (!is_int_width(from))
            return Range::full(inst.result());
        Range in = range_in(env, source.text);
        unsigned to = inst.width;
        if (inst.op == "zext" && from < to)
            return in;
        if (inst.op == "bitcast" && from == to)
            return in;
        if (inst.op == "trunc" && to < from) {
            if (in.hi <= max_of(to))
                return in;
            return Range::full(inst.result());
        }
        if (inst.op == "sext" && to > from) {
            uint64_t sign = uint64_t{1} << (from - 1);
            if (in.hi < sign)
                return in; // wholly non-negative: zero-extension
            if (in.lo >= sign) {
                uint64_t lift = max_of(to) - max_of(from);
                return {in.lo + lift, in.hi + lift};
            }
            return Range::full(inst.result());
        }
        return Range::full(inst.result());
    }
    Range transfer_instruction(const Binding& inst, const Env& env) {
        if (conversion(inst.op))
            return transfer_conversion(inst, env);
        if (inst.op.starts_with('@') ||
            (!comparison(inst.op) && !arithmetic(inst.op) && !bitwise(inst.op) && !shift(inst.op)))
            return Range::full(inst.result());
        if (inst.args.size() != 2)
            throw std::logic_error("range analysis saw a malformed instruction");
        unsigned width = inst.width;
        Range l = range_of(env, inst.args[0], width);
        Range r = range_of(env, inst.args[1], width);
        if (inst.op == "eq") {
            if (l.hi < r.lo || r.hi < l.lo)
                return {0, 0};
            if (l.singleton() && r.singleton())
                return {l.lo == r.lo ? uint64_t{1} : uint64_t{0}, 0};
            return {0, 1};
        }
        if (inst.op == "ult") {
            if (l.hi < r.lo)
                return {1, 1};
            if (l.lo >= r.hi)
                return {0, 0};
            return {0, 1};
        }
        if (inst.op == "slt") {
            // Signed result range from the unsigned operand intervals:
            // an interval wholly on one side of the sign bit converts
            // exactly; one straddling it carries no signed information.
            if (!is_int_width(width))
                return {0, 1};
            uint64_t sign = uint64_t{1} << (width - 1);
            auto pattern = [&](uint64_t p) -> int64_t {
                if (width >= 64)
                    return static_cast<int64_t>(p);
                if (p & sign)
                    return static_cast<int64_t>(p - (uint64_t{1} << width));
                return static_cast<int64_t>(p);
            };
            auto signed_range = [&](const Range& r) -> std::optional<std::pair<int64_t, int64_t>> {
                if (r.hi < sign)
                    return std::pair{static_cast<int64_t>(r.lo), static_cast<int64_t>(r.hi)};
                if (r.lo >= sign)
                    return std::pair{pattern(r.lo), pattern(r.hi)};
                return std::nullopt;
            };
            auto sa = signed_range(l), sb = signed_range(r);
            if (!sa || !sb)
                return {0, 1};
            if (sa->second < sb->first)
                return {1, 1};
            if (sa->first >= sb->second)
                return {0, 0};
            return {0, 1};
        }
        if (bitwise(inst.op) || shift(inst.op)) {
            // Conservative sound ranges for the C3 ops. Singletons fold
            // exactly (shift amounts saturate at the width); other cases
            // keep only bounds that hold for every operand pair.
            if (!is_int_width(width))
                return Range::full(inst.result());
            uint64_t wmax = max_of(width);
            if (l.singleton() && r.singleton()) {
                uint64_t v = 0;
                if (inst.op == "and") v = l.lo & r.lo;
                else if (inst.op == "or") v = l.lo | r.lo;
                else if (inst.op == "xor") v = l.lo ^ r.lo;
                else if (inst.op == "shl") v = r.lo >= width ? 0 : (l.lo << r.lo) & wmax;
                else if (inst.op == "shr") v = r.lo >= width ? 0 : (l.lo & wmax) >> r.lo;
                else { // sar
                    auto sv = [&](uint64_t p) -> int64_t {
                        if (width >= 64) return static_cast<int64_t>(p);
                        if (p & (uint64_t{1} << (width - 1)))
                            return static_cast<int64_t>(p - (uint64_t{1} << width));
                        return static_cast<int64_t>(p);
                    };
                    v = r.lo >= width ? (sv(l.lo) < 0 ? wmax : 0)
                                      : (uint64_t)(sv(l.lo) >> r.lo) & wmax;
                }
                return {v, v};
            }
            if (inst.op == "and")
                return {0, std::min(l.hi, r.hi)};
            if (inst.op == "or")
                return {std::max(l.lo, r.lo), wmax};
            if (inst.op == "xor")
                return {0, wmax};
            if (inst.op == "shl") {
                if (r.singleton() && r.lo < width && l.hi <= (wmax >> r.lo))
                    return {l.lo << r.lo, l.hi << r.lo};
                return Range::full(inst.result());
            }
            if (inst.op == "shr") {
                if (r.singleton())
                    return r.lo >= width ? Range{0, 0} : Range{l.lo >> r.lo, l.hi >> r.lo};
                return Range::full(inst.result());
            }
            // sar with a non-singleton amount: no useful bound yet.
            return Range::full(inst.result());
        }
        uint64_t max = max_of(width);
        if (l.singleton() && r.singleton()) {
            uint64_t value = inst.op == "add"   ? l.lo + r.lo
                             : inst.op == "sub" ? l.lo - r.lo
                                                : l.lo * r.lo;
            return {value & max, value & max};
        }
        if (inst.op == "add") {
            if (l.hi <= max - r.hi)
                return {l.lo + r.lo, l.hi + r.hi};
            return Range::full(width);
        }
        if (inst.op == "sub") {
            if (l.lo >= r.hi)
                return {l.lo - r.hi, l.hi - r.lo};
            return Range::full(width);
        }
        if (l.hi == 0 || r.hi == 0)
            return {0, 0};
        if (l.hi <= max / r.hi)
            return {l.lo * r.lo, l.hi * r.hi};
        return Range::full(width);
    }
    // Narrow the range of a tested subject for the slot selected by a branch.
    // The slot is 0 for the true edge and 1 for the false edge.
    void refine(Env& env, const string& condition, size_t slot) {
        auto it = tests.find(condition);
        if (it == tests.end()) {
            // The branch may test a negation: sub(1, %t) over booleans is
            // the flip of %t, so the slot %t itself sees is inverted.
            if (!trap_proof)
                return;
            auto negated = negations.find(condition);
            if (negated == negations.end())
                return;
            it = tests.find(negated->second);
            if (it == tests.end())
                return;
            slot ^= 1;
        }
        const auto& t = it->second;
        uint64_t max = max_of(t.width);
        if (t.constant > max)
            throw std::logic_error("range analysis saw an out-of-range comparison");
        std::optional<Range> allowed;
        bool unsigned_order = t.op == "ult";
        if (t.op == "slt") {
            // Signed order over bit patterns: within one sign class,
            // pattern order == signed order, so the unsigned refinement
            // applies verbatim. Across classes, half the slot/sign cases
            // are a single pattern interval (refined below); the rest
            // span two intervals and do not refine.
            if (!is_int_width(t.width))
                return;
            uint64_t sign = uint64_t{1} << (t.width - 1);
            auto cur = env.find(t.subject);
            if (cur == env.end())
                return;
            bool const_neg = t.constant >= sign;
            bool same_side = (cur->second.hi < sign && !const_neg) ||
                             (cur->second.lo >= sign && const_neg);
            if (same_side) {
                unsigned_order = true;
            } else if (t.subject_left) { // subject < K, mixed signs
                if (slot == 0 && const_neg && t.constant > sign)
                    allowed = Range{sign, t.constant - 1};
                else if (slot == 1 && !const_neg)
                    allowed = Range{t.constant, sign - 1};
            } else { // K < subject, mixed signs
                if (slot == 0 && !const_neg && t.constant + 1 < sign)
                    allowed = Range{t.constant + 1, sign - 1};
                else if (slot == 1 && const_neg)
                    allowed = Range{sign, t.constant};
            }
            if (!unsigned_order) {
                // No single interval, or one disjoint from the subject's
                // range (branch unreachable here): stay sound, no refine.
                if (!allowed || allowed->lo > cur->second.hi || cur->second.lo > allowed->hi)
                    return;
            }
        }
        if (unsigned_order) {
            bool select_true = slot == 0;
            if (t.subject_left) { // subject < k
                if (select_true) {
                    if (t.constant > 0)
                        allowed = Range{0, t.constant - 1};
                } else
                    allowed = Range{t.constant, max};
            } else { // k < subject
                if (select_true) {
                    if (t.constant < max)
                        allowed = Range{t.constant + 1, max};
                } else
                    allowed = Range{0, t.constant};
            }
        } else if (t.op == "eq") { // eq
            if (slot == 0)
                allowed = Range{t.constant, t.constant};
            else if (t.constant == 0)
                allowed = Range{1, max};
            else if (t.constant == max)
                allowed = Range{0, max - 1};
            // Removing an interior point is not one interval; no refinement.
        }
        if (!allowed)
            return;
        auto current = env.find(t.subject);
        if (current == env.end())
            return;
        auto narrowed = range_intersect(current->second, *allowed);
        if (narrowed)
            current->second = *narrowed;
        // An empty intersection means the edge is infeasible. Keep the range
        // full-width conservative rather than inventing a value; the edge
        // still transfers its arguments unchanged.
    }
    bool run_block(size_t block, const Env& start) {
        if (!charge(2 + function.blocks[block].bindings.size()))
            return false;
        const auto& b = function.blocks[block];
        Env env = start;
        auto& local = results[block];
        local.clear();
        for (const auto& inst : b.bindings) {
            Range range = transfer_instruction(inst, env);
            env[inst.name] = range;
            local[inst.name] = range;
        }
        exits[block] = env;
        slots[block] = {true, true};
        const auto& end = b.end;
        if (end.kind == Kind::Branch) {
            std::optional<uint64_t> known;
            if (is_literal(end.value))
                known = literal_bits(end.value.text);
            else {
                auto it = env.find(end.value.text);
                if (it != env.end() && it->second.singleton())
                    known = it->second.lo;
            }
            if (known) {
                if (*known > 1)
                    throw std::logic_error("range analysis saw a non-boolean condition");
                slots[block] = {*known == 1, *known == 0};
            }
        }
        return true;
    }
    bool merge_edge(size_t from, size_t slot, const Env& base) {
        const auto& end = function.blocks[from].end;
        if (end.kind != Kind::Branch && end.kind != Kind::Jump)
            return true;
        const auto& edge = end.edges.at(end.kind == Kind::Jump ? 0 : slot);
        auto target = labels.find(edge.label);
        if (target == labels.end())
            throw std::logic_error("range analysis saw an unknown block target");
        size_t succ = target->second;
        if (!charge(1 + edge.args.size()))
            return false;
        Env incoming = base;
        if (end.kind == Kind::Branch && !is_literal(end.value))
            refine(incoming, end.value.text, slot);
        const auto& params = function.blocks[succ].params;
        if (edge.args.size() != params.size())
            throw std::logic_error("range analysis saw an edge arity mismatch");
        for (size_t i = 0; i < params.size(); ++i) {
            // Edge arguments are read in the refined source environment: a
            // branch fact holds at the terminator and travels with the edge.
            Range arg = range_of(incoming, edge.args[i], params[i].width);
            auto pos = incoming.find(params[i].name);
            if (pos != incoming.end())
                arg = range_union(pos->second, arg);
            incoming[params[i].name] = arg;
        }
        if (!reached[succ]) {
            reached[succ] = true;
            entries[succ] = std::move(incoming);
            return true;
        }
        bool changed = false;
        bool back = rank[succ] <= rank[from];
        Env& merged = entries[succ];
        for (const auto& [name, range] : incoming) {
            auto pos = merged.find(name);
            if (pos == merged.end()) {
                merged[name] = range;
                changed = true;
                continue;
            }
            Range joined = range_union(pos->second, range);
            if (joined != pos->second) {
                // A back-edge that changes a value must widen it: an interval
                // union over an induction counter would never converge.
                pos->second = back ? Range::full(width_of(name)) : joined;
                changed = true;
            }
        }
        return changed;
    }
};

Facts::Facts(const Function& verified, size_t work_budget, bool trap_proof)
    : function(verified), work_limit(work_budget),
      state(std::make_unique<State>(verified, work_budget, trap_proof)) {
    auto& s = *state;
    Env start;
    for (const auto& p : verified.params)
        start[p.name] = Range::full(p.width);
    for (const auto& p : verified.blocks[0].params)
        start[p.name] = Range::full(p.width);
    s.reached[0] = true;
    s.entries[0] = start;
    std::vector<size_t> pending{0};
    std::vector<bool> queued(s.function.blocks.size());
    queued[0] = true;
    while (!pending.empty() && !s.stopped) {
        size_t block = pending.back();
        pending.pop_back();
        queued[block] = false;
        if (!s.run_block(block, s.entries[block]))
            break;
        const auto& end = s.function.blocks[block].end;
        if (end.kind == Kind::Branch) {
            for (size_t slot = 0; slot < 2; ++slot) {
                if (!s.slots[block][slot])
                    continue;
                auto label = end.edges.at(slot).label;
                size_t succ = s.labels.at(label);
                if (s.merge_edge(block, slot, s.exits[block]) && !queued[succ]) {
                    queued[succ] = true;
                    pending.push_back(succ);
                }
            }
        } else if (end.kind == Kind::Jump) {
            auto label = end.edges.at(0).label;
            size_t succ = s.labels.at(label);
            if (s.merge_edge(block, 0, s.exits[block]) && !queued[succ]) {
                queued[succ] = true;
                pending.push_back(succ);
            }
        }
        if (!s.charge(1))
            break;
    }
    // The work list can revisit a block whose successors already changed; a
    // fixed-point pass over reverse postorder closes remaining backward edges.
    if (!s.stopped) {
        bool changed = true;
        while (changed && !s.stopped) {
            changed = false;
            for (size_t block : s.flow.order) {
                if (!s.reached[block])
                    continue;
                if (!s.run_block(block, s.entries[block]))
                    break;
                const auto& end = s.function.blocks[block].end;
                if (end.kind == Kind::Branch) {
                    for (size_t slot = 0; slot < 2; ++slot) {
                        if (!s.slots[block][slot])
                            continue;
                        if (s.merge_edge(block, slot, s.exits[block]))
                            changed = true;
                    }
                } else if (end.kind == Kind::Jump) {
                    auto label = end.edges.at(0).label;
                    (void)s.labels.at(label);
                    if (s.merge_edge(block, 0, s.exits[block]))
                        changed = true;
                }
            }
        }
    }
    if (s.stopped) {
        // A partial environment is not a fact. Discard every entry.
        for (auto& env : s.entries)
            env.clear();
        for (auto& env : s.exits)
            env.clear();
        for (auto& env : s.results)
            env.clear();
        std::fill(s.reached.begin(), s.reached.end(), false);
    }
    work_used = s.used;
    stopped = s.stopped;
}
Facts::~Facts() = default;

std::optional<Range> Facts::at_block(size_t block, const string& name) const {
    if (stopped || block >= state->entries.size() || !state->reached[block])
        return {};
    auto it = state->entries[block].find(name);
    if (it == state->entries[block].end())
        return {};
    return it->second;
}
std::optional<Range> Facts::result_of(size_t block, const string& name) const {
    if (stopped || block >= state->results.size() || !state->reached[block])
        return {};
    auto it = state->results[block].find(name);
    if (it == state->results[block].end())
        return {};
    return it->second;
}
std::optional<Range> Facts::parameter(size_t block, size_t index) const {
    if (block >= state->function.blocks.size() ||
        index >= state->function.blocks[block].params.size())
        return {};
    return at_block(block, state->function.blocks[block].params[index].name);
}
bool Facts::reachable(size_t block) const {
    return !stopped && block < state->reached.size() && state->reached[block];
}
namespace {
string range_text(const Range& r) {
    return "[" + std::to_string(r.lo) + "," + std::to_string(r.hi) + "]";
}
} // namespace
string facts_report(const Module& verified_lair) {
    if (!verified_lair.low)
        throw std::invalid_argument("facts require LAIR; lower AIR first");
    string out = "{\"functions\":[";
    for (size_t fi = 0; fi < verified_lair.functions.size(); ++fi) {
        const auto& f = verified_lair.functions[fi];
        if (f.is_extern) continue; // signature only — no facts to report
        if (!out.empty() && out.back() != '[')
            out += ',';
        Facts facts(f);
        out += "{\"name\":" + quote(f.name);
        out += ",\"work\":" + std::to_string(facts.work());
        out += ",\"exhausted\":";
        out += facts.exhausted() ? "true" : "false";
        out += ",\"blocks\":[";
        for (size_t b = 0; b < f.blocks.size(); ++b) {
            if (b)
                out += ',';
            out += "{\"label\":" + quote(f.blocks[b].label) + ",\"reachable\":";
            out += facts.reachable(b) ? "true" : "false";
            out += ",\"parameters\":[";
            for (size_t i = 0; i < f.blocks[b].params.size(); ++i) {
                if (i)
                    out += ',';
                auto r = facts.parameter(b, i);
                out += r ? range_text(*r) : string("null");
            }
            out += "],\"results\":[";
            bool first = true;
            for (const auto& inst : f.blocks[b].bindings) {
                auto r = facts.result_of(b, inst.name);
                if (!r)
                    continue;
                if (!first)
                    out += ',';
                first = false;
                out += "{\"name\":" + quote(inst.name) + ",\"range\":" + range_text(*r) + "}";
            }
            out += "]}";
        }
        out += "]}";
    }
    return out + "]}\n";
}
} // namespace air4
