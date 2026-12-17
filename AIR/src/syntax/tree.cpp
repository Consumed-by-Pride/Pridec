#include "index.hpp"
#include <algorithm>
#include <locale>
#include <sstream>

namespace air4::syntax {
size_t Trace::open(string_view kind, size_t first) {
    size_t index = nodes.size();
    nodes.push_back({kind, first, first, index + 1});
    active.push_back(index);
    return index;
}

void Trace::close(size_t index, size_t limit) {
    // AIR bodies use explicit frames. A failed compound can unwind several
    // frames at once when the function rule closes. Retain consumed prefixes,
    // but drop speculative rules that never consumed any source tokens.
    while (!active.empty() && active.back() >= index) {
        size_t id = active.back();
        active.pop_back();
        auto& node = nodes[id];
        if (node.first >= limit) {
            nodes.resize(id);
        } else {
            node.limit = limit;
            node.subtree_end = nodes.size();
        }
    }
}

namespace {
// JSON strings represent Unicode, not arbitrary source bytes. Emit a byte
// override only when replacing a malformed subsequence would lose data.
bool malformed(string_view bytes) {
    while (!bytes.empty()) {
        auto length = scalar_size(bytes);
        if (!length)
            return true;
        bytes.remove_prefix(length);
    }
    return false;
}

// A point insertion belongs to the preceding token when possible. This also
// keeps missing semicolons attached to their statement instead of its sibling.
size_t anchor(const vector<Token>& tokens, Span span) {
    auto offset = span.begin;
    if (span.empty() && offset)
        --offset;
    auto it =
        std::upper_bound(tokens.begin(), tokens.end(), offset,
                         [](size_t pos, const Token& token) { return pos < token.span.begin; });
    return static_cast<size_t>(it - tokens.begin() - 1);
}

class Json {
    const Source& source;
    std::ostringstream out;

    void point(size_t offset) {
        Location position = source.position(offset);
        out << "{\"byte\":" << offset << ",\"line\":" << position.line
            << ",\"column\":" << position.column << '}';
    }

    void range(Span span) {
        out << "{\"start\":";
        point(span.begin);
        out << ",\"end\":";
        point(span.end);
        out << '}';
    }

    void diagnostic(const Diagnostic& d) {
        out << "{\"code\":" << json_string(d.code) << ",\"message\":" << json_string(d.message)
            << ",\"range\":";
        range(d.span);
        if (d.note) {
            out << ",\"note\":{\"message\":" << json_string(d.note->message) << ",\"range\":";
            range(d.note->span);
            out << '}';
        }
        if (d.fix) {
            out << ",\"fix\":{\"text\":" << json_string(d.fix->text) << ",\"range\":";
            range(d.fix->span);
            out << '}';
        }
        out << '}';
    }

    void token(const Token& t, const TokenInfo* info) {
        out << "{\"kind\":" << json_string(category(t.tag))
            << ",\"text\":" << json_string(source.text(t.span)) << ",\"range\":";
        range(t.span);
        auto bytes = source.text(t.span);
        if ((t.tag == Tag::Bad || t.tag == Tag::Comment) && malformed(bytes)) {
            constexpr char hex[] = "0123456789abcdef";
            out << ",\"rawHex\":\"";
            for (unsigned char c : bytes)
                out << hex[c >> 4] << hex[c & 15];
            out << '"';
        }
        if (info) {
            out << ",\"owner\":" << info->owner;
            if (info->partner)
                out << ",\"partner\":" << *info->partner;
            if (!info->role.empty())
                out << ",\"role\":" << json_string(info->role);
        }
        out << '}';
    }

    void node(const vector<Node>& nodes, size_t i, const vector<Token>& tokens,
              const NodeInfo& info) {
        const auto& n = nodes[i];
        out << "{\"kind\":" << json_string(n.kind) << ",\"firstToken\":" << n.first
            << ",\"endToken\":" << n.limit << ",\"range\":";
        range({tokens[n.first].span.begin, tokens[n.limit - 1].span.end});
        out << ",\"children\":[";

        for (size_t child = i + 1; child < n.subtree_end; child = nodes[child].subtree_end) {
            if (child != i + 1)
                out << ',';
            out << child;
        }
        out << ']';
        if (info.parent)
            out << ",\"parent\":" << *info.parent << ",\"field\":" << json_string(info.field);
        out << '}';
    }

  public:
    explicit Json(const Source& input) : source(input) {
        out.imbue(std::locale::classic());
        out.exceptions(std::ios::badbit | std::ios::failbit);
    }
    void tokens(const vector<Token>& list, const Index* index = nullptr) {
        out << '[';
        size_t offset = 0;
        for (const auto& t : list) {
            if (t.span.begin != offset)
                throw std::logic_error("discontinuous token stream");
            if (&t != &list.front())
                out << ',';
            token(t, index ? &index->token(&t - list.data()) : nullptr);
            offset = t.span.end;
        }
        if (offset != source.text().size())
            throw std::logic_error("unconsumed input");
        out << ']';
    }
    void tree(const vector<Token>& list, const Trace& trace, bool recover, const Index& index) {
        const auto& nodes = trace.all();
        out << "{\"tokens\":";
        tokens(list, &index);
        out << ",\"nodes\":[";
        for (size_t i = 0; i < nodes.size(); ++i) {
            if (i)
                out << ',';
            node(nodes, i, list, index.node(i));
        }
        out << ']';
        if (recover) {
            out << ",\"syntaxValid\":" << (source.failed() ? "false" : "true");
            out << ",\"diagnostics\":";
            diagnostics();
            out << ",\"diagnosticOwners\":[";
            for (const auto& d : source.diagnostics()) {
                if (&d != &source.diagnostics().front())
                    out << ',';
                out << index.token(anchor(list, d.span)).owner;
            }
            out << ']';
        }
        out << '}';
    }
    void diagnostics() {
        out << '[';
        for (const auto& d : source.diagnostics()) {
            if (&d != &source.diagnostics().front())
                out << ',';
            diagnostic(d);
        }
        out << ']';
    }
    string finish() {
        out << '\n';
        return std::move(out).str();
    }
};
} // namespace

string dump_tokens(const Source& source, const vector<Token>& tokens) {
    Json json(source);
    json.tokens(tokens);
    return json.finish();
}
string dump_tree(const Source& source, const vector<Token>& tokens, const Trace& trace,
                 bool recover, const Index* existing) {
    Json json(source);
    std::optional<Index> temporary;
    if (!existing) {
        temporary.emplace(tokens, trace, source.failed());
        existing = &*temporary;
    }
    json.tree(tokens, trace, recover, *existing);
    return json.finish();
}
string dump_diagnostics(const Source& source) {
    Json json(source);
    json.diagnostics();
    return json.finish();
}
} // namespace air4::syntax
