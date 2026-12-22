#include "index.hpp"

namespace air4::syntax {
namespace {
// Roles are syntactic, not resolved references. A reference to an absent
// function still has the role of a callee. No type or scope analysis here.
string_view global_role(string_view owner) {
    if (owner == "module")
        return "module-name";
    if (owner == "signature")
        return "function-name";
    if (owner == "call" || owner == "fnptr")
        return "callee";
    if (owner == "air.global" || owner == "lair.global" || owner == "gptr")
        return "storage-name";
    throw std::logic_error("unexpected global in syntax tree");
}
string_view destination_role(string_view owner) {
    if (owner == "join")
        return "join-name";
    if (owner == "return-consumer")
        return "consumer-name";
    if (owner == "lair.entry" || owner == "lair.block")
        return "block-name";
    if (owner == "cut")
        return "consumer-use";
    if (owner == "edge")
        return "edge-target";
    throw std::logic_error("unexpected destination in syntax tree");
}
string_view local_role(string_view owner) {
    if (owner == "reference")
        return "value-use";
    if (owner == "parameter")
        return "parameter-name";
    if (owner == "air.binding" || owner == "lair.binding")
        return "result-name";
    if (owner == "air.global" || owner == "lair.global")
        return "storage-name";
    throw std::logic_error("unexpected local in syntax tree");
}
string_view role(Tag tag, string_view owner) {
    switch (tag) {
    case Tag::Local:
        return local_role(owner);
    case Tag::Destination:
        return destination_role(owner);
    case Tag::Global:
        return global_role(owner);
    case Tag::Type:
        return "width";
    case Tag::Integer:
        return "magnitude";
    case Tag::Air:
    case Tag::Lair:
        return "language";
    case Tag::Version:
        return "version";
    case Tag::Public:
        return "visibility";
    case Tag::Call:
        return "opcode";
    default:
        return primitive(tag) || conversion(tag) || memory(tag) ? "opcode" : "";
    }
}

// Expose the difference between a child node's production and its use.
// For example, a reference and a literal may both be the left operand.
string_view field(string_view parent, string_view child, size_t ordinal) {
    if (child == "error" || child == "unparsed")
        return child;
    if (parent == "binary")
        return ordinal ? "rhs" : "lhs";
    if (parent == "conversion" || parent == "load" || parent == "fnptr")
        return "operand";
    if (parent == "calli")
        return ordinal ? "argument" : "target";
    if (parent == "if") {
        if (ordinal == 0)
            return "condition";
        return ordinal == 1 ? "then" : "else";
    }
    if (parent == "join") {
        if (ordinal == 0)
            return "parameters";
        return ordinal == 1 ? "continuation" : "initial";
    }
    if (parent == "branch") {
        if (ordinal == 0)
            return "condition";
        return ordinal == 1 ? "true-edge" : "false-edge";
    }
    if (parent == "true-slot" || parent == "false-slot" || parent == "jump")
        return "edge";
    if (parent == "cut" || parent == "return")
        return "value";
    if (parent == "signature" && child == "integer-type")
        return "result-type";
    if (parent == "parameter" || parent == "literal")
        return "type";
    if (parent == "arguments")
        return "argument";
    if (parent == "parameters")
        return "parameter";
    if (parent == "module")
        return "declaration";
    if (parent == "lair.cfg")
        return ordinal == 0 ? "entry" : "block";
    if (parent == "air.function" || parent == "lair.function")
        return ordinal == 0 ? "signature" : "body";
    if (parent == "air.binding" || parent == "lair.binding" || parent == "lair.instruction")
        return ordinal == 0 ? "operation" : "instruction-type";
    if (parent == "air.body" || parent == "lair.entry" || parent == "lair.block") {
        if (child == "parameters")
            return "parameters";
        if (child == "air.binding" || child == "lair.binding")
            return "binding";
        return "terminator";
    }
    return child;
}
} // namespace

Index::Index(const vector<Token>& tokens, const Trace& trace, bool damaged)
    : leaves(tokens.size()), branches(trace.all().size()) {
    const auto& nodes = trace.all();
    if (nodes.empty() || nodes.front().subtree_end != nodes.size() || nodes.front().first != 0 ||
        nodes.front().limit != tokens.size())
        throw std::logic_error("incomplete syntax root");
    parents(nodes);
    delimiters(tokens, damaged);
    for (size_t i = 0; i < tokens.size(); ++i) {
        auto& leaf = leaves[i];
        auto owner = nodes[leaf.owner].kind;
        if (owner != "error" && owner != "unparsed")
            leaf.role = role(tokens[i].tag, owner);
    }
}

void Index::parents(const vector<Node>& nodes) {
    // Visit direct children only and fill gaps. Every token is assigned
    // exactly once, even for deeply nested commands with many siblings.
    for (size_t i = 0; i < nodes.size(); ++i) {
        auto& n = nodes[i];
        if (n.first >= n.limit || n.limit > leaves.size() || n.subtree_end <= i ||
            n.subtree_end > nodes.size())
            throw std::logic_error("invalid syntax node range");
        size_t cursor = n.first;
        size_t ordinal = 0;
        for (size_t child = i + 1; child < n.subtree_end; child = nodes[child].subtree_end) {
            const auto& c = nodes[child];
            if (c.first < cursor || c.first >= c.limit || c.limit > n.limit ||
                c.subtree_end <= child || c.subtree_end > n.subtree_end)
                throw std::logic_error("overlapping syntax nodes");
            branches[child] = {i, field(n.kind, c.kind, ordinal++)};
            while (cursor < c.first)
                leaves[cursor++].owner = i;
            cursor = c.limit;
        }
        while (cursor < n.limit)
            leaves[cursor++].owner = i;
    }
}

void Index::delimiters(const vector<Token>& tokens, bool damaged) {
    // Delimiters wrap one production. Never link a broken argument list
    // to a sibling or to a delimiter in text skipped during recovery.
    vector<std::optional<size_t>> pending(branches.size());
    size_t unmatched = 0;
    for (size_t i = 0; i < tokens.size(); ++i) {
        auto& leaf = leaves[i];
        auto& open = pending[leaf.owner];
        auto field = branches[leaf.owner].field;
        if (field == "error" || field == "unparsed")
            continue;
        Tag expected;
        switch (tokens[i].tag) {
        case Tag::LeftBrace:
        case Tag::LeftParen:
        case Tag::CutOpen:
            open = i;
            ++unmatched;
            continue;
        case Tag::RightBrace:
            expected = Tag::LeftBrace;
            break;
        case Tag::RightParen:
            expected = Tag::LeftParen;
            break;
        case Tag::CutClose:
            expected = Tag::CutOpen;
            break;
        default:
            continue;
        }
        if (!open || tokens[*open].tag != expected) {
            if (damaged)
                continue;
            throw std::logic_error("unpaired delimiter in parsed file");
        }
        leaf.partner = *open;
        leaves[*open].partner = i;
        open.reset();
        --unmatched;
    }
    if (unmatched && !damaged)
        throw std::logic_error("missing delimiter in parsed file");
}
} // namespace air4::syntax
