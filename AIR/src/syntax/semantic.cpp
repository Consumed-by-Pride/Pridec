#include "semantic.hpp"
#include "names.hpp"
namespace air4::syntax {
namespace {
string semantic_class(const Snapshot& doc, size_t i) {
    const auto& token = doc.tokens()[i];
    const auto& role = doc.leaf(i).role;
    if (!role.empty()) {
        if (role == "function-name" || role == "module-name" || role == "callee")
            return "function";
        if (role == "parameter-name" || role == "result-name" || role == "value-use")
            return "variable";
        if (role == "join-name" || role == "consumer-name" || role == "block-name" ||
            role == "edge-target")
            return "label";
        if (role == "width")
            return "type";
        if (role == "opcode")
            return "operator";
        if (role == "visibility")
            return "modifier";
    }
    switch (token.tag) {
    case Tag::Comment:
        return "comment";
    case Tag::Integer:
    case Tag::Version:
        return "number";
    case Tag::Type:
        return "type";
    case Tag::Global:
    case Tag::Local:
    case Tag::Destination:
        return token.tag == Tag::Destination ? "label" : "variable";
    case Tag::Add:
    case Tag::Sub:
    case Tag::Mul:
    case Tag::Eq:
    case Tag::Ult:
    case Tag::Slt:
    case Tag::And:
    case Tag::Or:
    case Tag::Xor:
    case Tag::Shl:
    case Tag::Sar:
    case Tag::Shr:
    case Tag::Trunc:
    case Tag::Zext:
    case Tag::Sext:
    case Tag::Load:
    case Tag::Store:
    case Tag::Addr:
    case Tag::Stack:
    case Tag::VLoad:
    case Tag::VStore:
    case Tag::Fnptr:
    case Tag::Calli:
    case Tag::Fdiv:
    case Tag::Feq:
    case Tag::Flt:
    case Tag::Fle:
    case Tag::Fpext:
    case Tag::Fptrunc:
    case Tag::Sitofp:
    case Tag::Uitofp:
    case Tag::Fptosi:
    case Tag::Fptoui:
    case Tag::Bitcast:
    case Tag::Equal:
    case Tag::Arrow:
    case Tag::Bar:
        return "operator";
    case Tag::Air:
    case Tag::Lair:
    case Tag::Module:
    case Tag::Public:
    case Tag::Def:
    case Tag::Fn:
    case Tag::As:
    case Tag::Let:
    case Tag::Join:
    case Tag::In:
    case Tag::If:
    case Tag::Else:
    case Tag::Jump:
    case Tag::Trap:
    case Tag::Return:
    case Tag::Branch:
        return "keyword";
    default:
        return string(category(token.tag));
    }
}
string modifiers(const Snapshot& doc, size_t i) {
    auto role = doc.leaf(i).role;
    return role.ends_with("-name") || role == "result-name" ? "[\"declaration\"]" : "[]";
}
constexpr string_view legend[] = {"function", "variable", "label", "type", "operator",
                                  "modifier", "comment", "number", "keyword", "punctuation",
                                  "other"};
size_t type_index(string_view kind) {
    for (size_t i = 0; i < std::size(legend); ++i)
        if (kind == legend[i])
            return i;
    return std::size(legend) - 1;
}
size_t modifier_bits(const Snapshot& doc, size_t i) {
    auto role = doc.leaf(i).role;
    return role.ends_with("-name") || role == "result-name" ? 1 : 0;
}
} // namespace
string semantic_tokens(const Snapshot& doc) {
    Names names(doc);
    string out = "{\"legend\":[";
    for (size_t i = 0; i < std::size(legend); ++i) {
        if (i)
            out += ',';
        out += json_string(legend[i]);
    }
    out += "],\"modifierLegend\":[\"declaration\"],\"tokens\":[";
    vector<size_t> data;
    bool first = true;
    Point previous{};
    for (size_t i = 0; i < doc.tokens().size(); ++i) {
        const auto& token = doc.tokens()[i];
        if (trivia(token.tag) && token.tag != Tag::Comment)
            continue;
        if (token.tag == Tag::Eof || token.tag == Tag::Bad)
            continue;
        auto kind = semantic_class(doc, i);
        auto type = type_index(kind);
        auto bits = modifier_bits(doc, i);
        auto start = doc.point_at(token.span.begin);
        auto end = doc.point_at(token.span.end);
        if (end.row != start.row)
            throw std::logic_error("semantic token unexpectedly spans a line break");
        size_t delta_line = start.row - previous.row;
        size_t delta_start = delta_line ? start.units : start.units - previous.units;
        data.insert(data.end(), {delta_line, delta_start, end.units - start.units, type, bits});
        previous = start;
        if (!first)
            out += ',';
        first = false;
        out += "{\"index\":" + std::to_string(i);
        out += ",\"range\":" + range_json(token.span);
        out += ",\"text\":" + json_string(doc.lexeme(i));
        out += ",\"kind\":" + json_string(kind);
        out += ",\"kindIndex\":" + std::to_string(type);
        out += ",\"modifierBits\":" + std::to_string(bits);
        out += ",\"modifiers\":" + modifiers(doc, i);
        out += ",\"start\":" + point_json(start);
        out += ",\"length\":" + std::to_string(end.units - start.units);
        if (!doc.leaf(i).role.empty())
            out += ",\"role\":" + json_string(doc.leaf(i).role);
        if (auto binding = names.definition(i)) {
            out += ",\"binding\":{\"declarationToken\":" +
                   std::to_string(binding->token);
            out += string(",\"declaration\":") + (binding->token == i ? "true" : "false");
            out += ",\"references\":" + std::to_string(binding->references.size()) + "}";
        }
        out += '}';
    }
    out += "],\"data\":[";
    for (size_t i = 0; i < data.size(); ++i) {
        if (i)
            out += ',';
        out += std::to_string(data[i]);
    }
    out += "],\"tokenCount\":" + std::to_string(data.size() / 5);
    return out + ",\"encoding\":\"utf16-delta\"}\n";
}
string selection_ranges(const Snapshot& doc, size_t byte) {
    size_t token = doc.locate(byte);
    size_t owner = doc.leaf(token).owner;
    string out = "{\"byte\":" + std::to_string(byte);
    out += ",\"token\":{\"index\":" + std::to_string(token);
    out += ",\"range\":" + range_json(doc.tokens()[token].span);
    out += ",\"text\":" + json_string(doc.lexeme(token));
    out += ",\"kind\":" + json_string(category(doc.tokens()[token].tag));
    out += ",\"owner\":" + std::to_string(owner);
    out += ",\"ownerKind\":" + json_string(doc.nodes()[owner].kind);
    if (!doc.leaf(token).role.empty())
        out += ",\"role\":" + json_string(doc.leaf(token).role);
    out += "},\"chain\":[";
    bool first = true;
    size_t parent_steps = 0;
    std::optional<size_t> node = owner;
    while (node) {
        auto id = *node;
        if (!first)
            out += ',';
        first = false;
        out += "{\"node\":" + std::to_string(id);
        out += ",\"parentSteps\":" + std::to_string(parent_steps++);
        out += ",\"kind\":" + json_string(doc.nodes()[id].kind);
        out += ",\"range\":" + range_json(doc.extent(id));
        if (doc.branch(id).parent) {
            out += ",\"field\":" + json_string(doc.branch(id).field);
            out += ",\"parent\":" + std::to_string(*doc.branch(id).parent);
        }
        out += '}';
        node = doc.branch(id).parent;
    }
    return out + "]}\n";
}
} // namespace air4::syntax
