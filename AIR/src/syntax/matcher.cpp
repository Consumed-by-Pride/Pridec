#include "pattern.hpp"
namespace air4::syntax::pattern {
namespace {
bool value(string_view kind) { return kind == "reference" || kind == "literal"; }
bool operation(string_view kind) { return kind == "call" || kind == "binary"; }
bool equivalent(Tag tag, string_view a, string_view b) {
    return tag == Tag::CutOpen || tag == Tag::CutClose || a == b;
}
bool accepts(Sort sort, Tag tag) {
    switch (sort) {
    case Sort::Local:
        return tag == Tag::Local;
    case Sort::Global:
        return tag == Tag::Global;
    case Sort::Destination:
        return tag == Tag::Destination;
    case Sort::Number:
        return tag == Tag::Integer;
    case Sort::Type:
        return tag == Tag::Type;
    case Sort::Opcode:
        return primitive(tag);
    default:
        return false;
    }
}
bool accepts(Sort sort, string_view kind) {
    switch (sort) {
    case Sort::Body:
        return kind == "air.body";
    case Sort::Edge:
        return kind == "edge";
    case Sort::Operation:
        return operation(kind);
    case Sort::Value:
        return value(kind);
    case Sort::Arguments:
        return kind == "arguments";
    case Sort::Parameters:
        return kind == "parameters";
    default:
        return false;
    }
}
} // namespace
Span bytes(const Snapshot& doc, Interval span) {
    return {doc.tokens().at(span.first).span.begin, doc.tokens().at(span.limit - 1).span.end};
}
Matcher::Matcher(const Snapshot& input, const Program& pattern)
    : doc(input), program(pattern), next(input.tokens().size()) {
    if (doc.low() != program.low)
        throw std::invalid_argument("pattern language differs from document");
    next.back() = next.size() - 1;
    for (size_t i = next.size() - 1; i > 0; --i)
        next[i - 1] = trivia(doc.tokens()[i - 1].tag) ? next[i] : i - 1;
}
bool Matcher::charge(size_t cost) {
    if (cost >= remaining) {
        remaining = 0;
        return false;
    }
    remaining -= cost;
    return true;
}
bool Matcher::same(Interval a, Interval b) {
    auto i = a.first, j = b.first;
    while (i < a.limit && j < b.limit) {
        auto left = doc.tokens()[i], right = doc.tokens()[j];
        if (left.tag != right.tag || !charge(left.span.size()))
            return false;
        if (!equivalent(left.tag, doc.lexeme(i), doc.lexeme(j)))
            return false;
        i = next[i + 1];
        j = next[j + 1];
    }
    return i >= a.limit && j >= b.limit;
}
bool Matcher::literal(const Atom& atom, size_t token) {
    auto& actual = doc.tokens()[token];
    return actual.tag == atom.tag && charge(atom.word.size()) &&
           equivalent(atom.tag, atom.word, doc.lexeme(token));
}
std::optional<Interval> Matcher::capture(Sort sort, size_t start) const {
    if (accepts(sort, doc.tokens()[start].tag))
        return Interval{start, start + 1};
    auto& owner = doc.nodes()[doc.leaf(start).owner];
    if (owner.first == start && accepts(sort, owner.kind))
        return Interval{start, owner.limit};
    return {};
}
bool Matcher::bind(Match& match, size_t id, Interval value) {
    auto& previous = match.captures.at(id);
    if (previous)
        return same(*previous, value);
    previous = value;
    return true;
}
std::optional<Interval> Matcher::target(size_t id) const {
    auto& n = doc.nodes()[id];
    auto kind = n.kind;
    if (program.production == "lair.instr") {
        // The full parser stores an instruction's type on the binding. A
        // standalone instruction wraps both siblings in a synthetic node.
        if (kind != "lair.binding")
            return {};
        auto expression = doc.child(id, "operation"), width = doc.child(id, "instruction-type");
        if (!expression || !width)
            return {};
        return Interval{doc.nodes()[*expression].first, doc.nodes()[*width].limit};
    }
    if (program.production == "air.body" || program.production == "lair.cfg") {
        if (kind != program.production)
            return {};
        return Interval{n.first, n.limit};
    }
    if (program.production == "air.operation" || program.production == "lair.instr") {
        if (kind != "call" && kind != "binary")
            return {};
    } else if (kind != program.root) {
        if (program.code.size() != 1 || !program.code.front().variable)
            return {};
        auto sort = program.variables[*program.code.front().variable].sort;
        if (!accepts(sort, kind))
            return {};
    }
    return Interval{n.first, n.limit};
}
bool Matcher::execute(Match& match) {
    size_t i = match.range.first;
    for (auto& atom : program.code) {
        if (!charge() || i >= match.range.limit)
            return false;
        if (!atom.variable) {
            if (!literal(atom, i))
                return false;
            i = next[i + 1];
            continue;
        }
        auto id = *atom.variable;
        auto part = capture(program.variables[id].sort, i);
        if (!part || part->limit > match.range.limit || !bind(match, id, *part))
            return false;
        i = next[part->limit];
    }
    return i >= match.range.limit;
}
Results Matcher::search() {
    Results out;
    for (size_t id = 1; id < doc.nodes().size(); ++id) {
        if (!charge()) {
            out.limited = true;
            break;
        }
        auto candidate = target(id);
        if (!candidate)
            continue;
        Match m{id, *candidate, {}};
        m.captures.resize(program.variables.size());
        if (!execute(m))
            continue;
        if (out.matches.size() == 4096) {
            out.limited = true;
            break;
        }
        out.matches.push_back(std::move(m));
    }
    out.limited |= !remaining;
    return out;
}
} // namespace air4::syntax::pattern
