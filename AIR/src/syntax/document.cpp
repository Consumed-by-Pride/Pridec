#include "document.hpp"
#include "parser.hpp"
#include <algorithm>
#include <limits>

namespace air4::syntax {
Snapshot::Snapshot(string text) : bytes(std::move(text)), source(bytes) {}

std::unique_ptr<Snapshot> Snapshot::parse(string text) {
    auto result = std::unique_ptr<Snapshot>(new Snapshot(std::move(text)));
    result->parse_all();
    result->finish();
    return result;
}

void Snapshot::parse_all() {
    Parser(source, Product::SyntaxOnly, &trace, &stream).module();
    update = {"file", {{0, 0}, {0, bytes.size()}}, 0, 0};
}

void Snapshot::finish() {
    // Validate the splice before publication. The source owns no offsets
    // from the previous snapshot, even when the old file used CRLF.
    if (stream.empty() || stream.back().tag != Tag::Eof ||
        stream.back().span.begin != bytes.size() || !stream.back().span.empty())
        throw std::logic_error("snapshot missing EOF");
    index.emplace(stream, trace, !valid());
    for (const auto& token : stream) {
        if (!trivia(token.tag)) {
            lair = token.tag == Tag::Lair;
            break;
        }
    }
}

string Snapshot::tree() const { return dump_tree(source, stream, trace, true, &*index); }

size_t Snapshot::locate(size_t byte) const {
    if (byte > bytes.size())
        throw std::invalid_argument("byte outside document");
    auto it = std::upper_bound(stream.begin(), stream.end(), byte,
                               [](size_t offset, const Token& t) { return offset < t.span.begin; });
    return static_cast<size_t>(it - stream.begin() - 1);
}

Span Snapshot::extent(size_t node) const {
    auto& n = nodes().at(node);
    return {stream[n.first].span.begin, stream[n.limit - 1].span.end};
}

string_view Snapshot::lexeme(size_t token) const { return source.text(stream.at(token).span); }

std::optional<size_t> Snapshot::ancestor(size_t node, string_view kind) const {
    for (;;) {
        if (nodes().at(node).kind == kind)
            return node;
        auto parent = branch(node).parent;
        if (!parent)
            return {};
        node = *parent;
    }
}

std::optional<size_t> Snapshot::child(size_t node, string_view field) const {
    auto limit = nodes().at(node).subtree_end;
    for (size_t i = node + 1; i < limit; i = nodes()[i].subtree_end) {
        if (branch(i).field == field)
            return i;
    }
    return {};
}

std::optional<size_t> Snapshot::function_at(size_t token) const {
    return ancestor(leaf(token).owner, low() ? "lair.function" : "air.function");
}

Document::Document(string_view text) : current(Snapshot::parse(string(text))) {}

void Document::apply(uint64_t expected, std::span<const Change> changes) {
    if (expected != version)
        throw std::invalid_argument("stale document revision");
    if (version == std::numeric_limits<uint64_t>::max())
        throw std::invalid_argument("document revision exhausted");
    auto next = current->edit(changes);
    current.swap(next);
    ++version;
}

string range_json(Span span) {
    return "{\"start\":" + std::to_string(span.begin) + ",\"end\":" + std::to_string(span.end) +
           "}";
}

string Document::status() const {
    const auto& info = current->last_update();
    string result = "{\"revision\":" + std::to_string(version);
    result += ",\"bytes\":" + std::to_string(current->text().size());
    result += ",\"syntaxValid\":";
    result += current->valid() ? "true" : "false";
    result += ",\"production\":" + json_string(info.production);
    result += ",\"before\":" + range_json(info.region.before);
    result += ",\"after\":" + range_json(info.region.after);
    result += ",\"retainedTokens\":" + std::to_string(info.retained_tokens);
    result += ",\"retainedNodes\":" + std::to_string(info.retained_nodes);
    return result + "}\n";
}
} // namespace air4::syntax
