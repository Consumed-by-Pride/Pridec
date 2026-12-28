#include "automaton.hpp"
#include <algorithm>
namespace air4::syntax::spec {
namespace {
struct Arc {
    unsigned first, last;
    Id target;
};
struct Vertex {
    vector<Id> epsilon;
    vector<Arc> arcs;
    Id accept = absent;
};
// Thompson construction from the lexical subset of the shared EBNF.
class Builder {
    const Book& book = specification(false);
    vector<Vertex> graph{1};
    std::set<string_view> active;
    Id vertex() {
        graph.emplace_back();
        return graph.size() - 1;
    }
    void link(Id a, Id b) { graph[a].epsilon.push_back(b); }
    void range(Id a, Id b, unsigned first, unsigned last) {
        graph[a].arcs.push_back({first, last, b});
    }
    void byte(Id a, Id b, unsigned char c) { range(a, b, c, c); }
    void word(Id a, Id b, string_view s) {
        for (size_t i = 0; i < s.size(); ++i) {
            auto next = i + 1 == s.size() ? b : vertex();
            byte(a, next, s[i]);
            a = next;
        }
    }
    void emit(Id a, Id b, Id expr) {
        auto& e = book.expr(expr);
        switch (e.form) {
        case Form::Reference:
            rule(a, b, e.value);
            break;
        case Form::Literal:
            word(a, b, e.value);
            break;
        case Form::Range:
            range(a, b, book.expr(e.children[0]).value[0], book.expr(e.children[1]).value[0]);
            break;
        case Form::Choice:
            for (auto child : e.children)
                emit(a, b, child);
            break;
        case Form::Sequence:
            for (size_t i = 0; i < e.children.size(); ++i) {
                auto next = i + 1 == e.children.size() ? b : vertex();
                emit(a, next, e.children[i]);
                a = next;
            }
            break;
        case Form::Optional:
            link(a, b);
            emit(a, b, e.children.front());
            break;
        case Form::Repeat: {
            auto start = vertex(), end = vertex();
            link(a, start);
            link(start, b);
            emit(start, end, e.children.front());
            link(end, start);
            break;
        }
        }
    }
    void rule(Id a, Id b, string_view name) {
        if (!lexical(name) || !active.insert(name).second)
            throw std::invalid_argument("recursive or non-lexical expression: " + string(name));
        emit(a, b, book.rule(name).root);
        active.erase(name);
    }
    void comment(Id a, Id b) {
        word(a, b, "//");
        // One UTF-8 scalar at a time. The comment state is accepting only
        // between scalars. Neither surrogate encodings nor NUL can pass.
        range(b, b, 1, 9);
        range(b, b, 11, 12);
        range(b, b, 14, 127);
        auto one = vertex(), two = vertex(), three = vertex();
        range(one, b, 128, 191);
        range(two, one, 128, 191);
        range(three, two, 128, 191);
        range(b, one, 0xc2, 0xdf);
        range(b, two, 0xe1, 0xec);
        range(b, two, 0xee, 0xef);
        range(b, three, 0xf1, 0xf3);
        auto guarded = [&](unsigned lead, unsigned low, unsigned high, Id tail) {
            auto via = vertex();
            byte(b, via, lead);
            range(via, tail, low, high);
        };
        guarded(0xe0, 0xa0, 0xbf, one);
        guarded(0xed, 0x80, 0x9f, one);
        guarded(0xf0, 0x90, 0xbf, two);
        guarded(0xf4, 0x80, 0x8f, two);
    }
    void string_pattern(Id a, Id b) {
        // `"` then any run of bytes that is neither a raw quote, a raw
        // newline nor a bare backslash (a backslash always pairs with one
        // of `\" \\ \n \t \r`), then the closing quote. The accepting
        // state sits after the closer; a rejected byte leaves the start
        // state to the caller's invalid path.
        auto open = vertex();
        byte(a, open, '"');
        auto body = vertex();
        link(open, body);
        // Escaped byte: backslash plus one of the six escape letters.
        auto esc = vertex();
        byte(body, esc, '\\');
        for (char c : {'"', '\\', 'n', 't', 'r', '0'})
            byte(esc, body, c);
        // Plain byte: everything except quote, backslash, CR and LF.
        range(body, body, 1, 9);
        range(body, body, 11, 12);
        range(body, body, 14, 33);
        range(body, body, 35, 91);
        range(body, body, 93, 126);
        // UTF-8 scalars ride through untouched.
        auto one = vertex(), two = vertex(), three = vertex();
        range(one, body, 128, 191);
        range(two, one, 128, 191);
        range(three, two, 128, 191);
        range(body, one, 0xc2, 0xdf);
        range(body, two, 0xe1, 0xec);
        range(body, two, 0xee, 0xef);
        range(body, three, 0xf1, 0xf3);
        auto guarded = [&](unsigned lead, unsigned low, unsigned high, Id tail) {
            auto via = vertex();
            byte(body, via, lead);
            range(via, tail, low, high);
        };
        guarded(0xe0, 0xa0, 0xbf, one);
        guarded(0xed, 0x80, 0x9f, one);
        guarded(0xf0, 0x90, 0xbf, two);
        guarded(0xf4, 0x80, 0x8f, two);
        byte(body, b, '"');
    }
    void pattern(Id a, Id b, const Terminal& t) {
        if (t.literal) {
            word(a, b, t.name);
            if (t.name == "⟨")
                byte(a, b, '<');
            if (t.name == "⟩")
                byte(a, b, '>');
        } else if (t.name == "string")
            string_pattern(a, b);
        else if (lexical(t.name))
            rule(a, b, t.name);
        else if (t.name == "space") {
            for (char c : {' ', '\t'}) {
                byte(a, b, c);
                byte(b, b, c);
            }
        } else if (t.name == "newline") {
            byte(a, b, '\r');
            byte(a, b, '\n');
            word(a, b, "\r\n");
        } else if (t.name == "comment")
            comment(a, b);
        else if (t.name == "word") {
            rule(a, b, "letter");
            rule(b, b, "letter");
            rule(b, b, "digit");
        } else if (t.name == "invalid") {
            // Keep a malformed numeric suffix from becoming two valid terminals.
            rule(a, b, "digit");
            rule(b, b, "digit");
            rule(b, b, "letter");
            byte(b, b, '.');
        } else
            throw std::logic_error("unhandled lexical terminal");
    }
    using Subset = vector<Id>;
    Subset closure(Subset seeds) const {
        vector<bool> seen(graph.size());
        Subset out;
        while (!seeds.empty()) {
            auto i = seeds.back();
            seeds.pop_back();
            if (seen[i])
                continue;
            seen[i] = true;
            out.push_back(i);
            for (auto successor : graph[i].epsilon)
                seeds.push_back(successor);
        }
        std::ranges::sort(out);
        return out;
    }

  public:
    explicit Builder(const Alphabet& alphabet) {
        for (Id i = 1; i < alphabet.size(); ++i) {
            auto start = vertex(), end = vertex();
            link(0, start);
            graph[end].accept = i;
            pattern(start, end, alphabet[i]);
        }
    }
    vector<State> compile() const {
        std::map<Subset, Id> ids;
        vector<Subset> subsets;
        vector<State> states;
        auto intern = [&](Subset seed) {
            auto key = closure(std::move(seed));
            auto [it, fresh] = ids.emplace(key, ids.size());
            if (fresh) {
                subsets.push_back(std::move(key));
                states.emplace_back();
            }
            return it->second;
        };
        intern({0});
        for (Id id = 0; id < subsets.size(); ++id) {
            std::array<Subset, 256> moves;
            for (auto v : subsets[id]) {
                states[id].accept = std::min(states[id].accept, graph[v].accept);
                for (auto edge : graph[v].arcs)
                    for (unsigned c = edge.first; c <= edge.last; ++c)
                        moves[c].push_back(edge.target);
            }
            for (unsigned c = 0; c < 256; ++c)
                if (!moves[c].empty()) {
                    auto target = intern(std::move(moves[c]));
                    states[id].edges[c] = target;
                }
        }
        if (states.front().accept != absent)
            throw std::invalid_argument("empty token pattern");
        return states;
    }
};
} // namespace
Machine::Machine(const Alphabet& alphabet) : states(Builder(alphabet).compile()) { minimize(); }
void Machine::minimize() {
    // Refine partitions by output token and successor partition. Keep a
    // missing transition distinct from a consuming rejecting state: only
    // the former commits a token at a chunk boundary.
    vector<Id> group(states.size());
    size_t count = 1;
    for (;;) {
        std::map<std::array<Id, 257>, Id> partition;
        vector<Id> next;
        for (const auto& state : states) {
            std::array<Id, 257> key;
            key[256] = state.accept;
            for (unsigned c = 0; c < 256; ++c) {
                auto target = state.edges[c];
                key[c] = target == absent ? absent : group[target];
            }
            next.push_back(partition.emplace(key, partition.size()).first->second);
        }
        group.swap(next);
        if (partition.size() == count)
            break;
        count = partition.size();
    }
    vector<State> compact(count);
    for (Id i = 0; i < states.size(); ++i) {
        auto& out = compact[group[i]];
        out = states[i];
        for (auto& target : out.edges)
            if (target != absent)
                target = group[target];
    }
    states.swap(compact);
}
} // namespace air4::syntax::spec
