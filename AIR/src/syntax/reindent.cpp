#include "reindent.hpp"
#include "equiv.hpp"
#include <algorithm>
namespace air4::syntax {
namespace {
// Enclosing body-like productions. Their count is the line's indentation
// level, minus the token that opens or closes a body: an opening brace and a
// closing brace sit on the level of the construct they delimit, while the
// body's interior sits one level deeper.
size_t depth_of(const Snapshot& doc, size_t owner, size_t token) {
    size_t level = 0;
    std::optional<size_t> current = owner;
    while (current) {
        const auto& n = doc.nodes()[*current];
        // lair.cfg is not counted: it spans all blocks, each of which has
        // its own entry/block container.
        bool body = n.kind == "module" || n.kind == "air.body" || n.kind == "lair.entry" ||
                    n.kind == "lair.block";
        bool interior = body && token > n.first && token + 1 < n.limit;
        // A LAIR block label begins a block at the CFG's level rather than
        // inside the previous block's interior.
        if (interior && (n.kind == "lair.cfg" || n.kind == "lair.entry")) {
            for (size_t c = *current + 1; c < n.limit;) {
                const auto& child = doc.nodes()[c];
                if ((child.kind == "lair.entry" || child.kind == "lair.block") &&
                    child.first == token)
                    interior = false;
                auto next = child.subtree_end;
                c = next > c ? next : c + 1;
            }
        }
        if (interior)
            ++level;
        current = doc.branch(*current).parent;
    }
    return level;
}
// A line continuing an argument or parameter list that started on an earlier
// line is indented one level below its opener's line. Any other token uses
// its syntactic body depth, so block labels and checks stay aligned with
// their siblings. The opener must be the last significant token on its line.
vector<size_t> continuation_depths(const Snapshot& doc) {
    vector<size_t> depth(doc.tokens().size(), SIZE_MAX);
    vector<std::pair<size_t, size_t>> stack; // opener token, base depth
    for (size_t i = 0; i < doc.tokens().size(); ++i) {
        if (!stack.empty())
            depth[i] = stack.back().second + 1;
        auto partner = doc.leaf(i).partner;
        if (!partner)
            continue;
        if (*partner > i) {
            // Only a parenthesized group whose opener ends its line produces
            // continuation indentation.
            bool group = doc.tokens()[i].tag == Tag::LeftParen;
            if (!group)
                continue;
            bool multiline = doc.point_at(doc.tokens()[i].span.begin).row !=
                             doc.point_at(doc.tokens()[*partner].span.end).row;
            if (!multiline)
                continue;
            stack.push_back({i, depth_of(doc, doc.leaf(i).owner, i)});
        } else if (!stack.empty() && stack.back().first == *partner)
            stack.pop_back();
    }
    return depth;
}
} // namespace
string reindent(const Snapshot& doc, size_t width, size_t limit) {
    if (!doc.valid())
        throw std::invalid_argument("reindent requires valid syntax");
    if (width > 16)
        throw std::invalid_argument("indent width must be at most 16");
    if (doc.text().size() > limit)
        throw std::invalid_argument("reindent input exceeds byte limit");
    const auto& text = doc.text();
    auto continuation = continuation_depths(doc);
    string out;
    out.reserve(text.size() + 1024);
    size_t offset = 0;
    while (offset < text.size()) {
        auto end = offset;
        while (end < text.size() && text[end] != '\n' && text[end] != '\r')
            ++end;
        size_t content = offset;
        while (content < end && (text[content] == ' ' || text[content] == '\t'))
            ++content;
        if (content == end) {
            // A whitespace-only line keeps no indentation.
        } else {
            auto token = doc.locate(content);
            size_t level = 0;
            bool is_closer = doc.leaf(token).partner && *doc.leaf(token).partner < token;
            if (continuation[token] != SIZE_MAX && !is_closer)
                level = continuation[token];
            else
                level = depth_of(doc, doc.leaf(token).owner, token);
            out.append(level * width, ' ');
            out.append(text.substr(content, end - content));
        }
        if (end < text.size()) {
            if (text[end] == '\r' && end + 1 < text.size() && text[end + 1] == '\n') {
                out.append("\r\n");
                offset = end + 2;
            } else {
                out.push_back(text[end]);
                offset = end + 1;
            }
        } else
            offset = end;
    }
    // Reindentation may split or merge whitespace tokens, but every
    // significant token and the whole recovered tree must match.
    check_equivalent(doc, out);
    return out;
}
} // namespace air4::syntax
