#include "lint.hpp"
#include <algorithm>
namespace air4::syntax {
namespace {
struct Finding {
    string code;
    string message;
    Span range;
    string severity = "warning";
    size_t node = 0;
};
void add(vector<Finding>& out, const Snapshot& doc, string code, string message, size_t node) {
    out.push_back({std::move(code), std::move(message), doc.extent(node), "warning", node});
}
void add_token(vector<Finding>& out, const Snapshot& doc, string code, string message,
               size_t token) {
    out.push_back({std::move(code), std::move(message), doc.tokens()[token].span, "warning",
                   doc.leaf(token).owner});
}
string finding_json(const Finding& finding) {
    string item = "{\"code\":" + json_string(finding.code);
    item += ",\"severity\":" + json_string(finding.severity);
    item += ",\"message\":" + json_string(finding.message);
    item += ",\"range\":" + range_json(finding.range);
    item += ",\"node\":" + std::to_string(finding.node) + "}";
    return item;
}
std::optional<string_view> first_word(const Snapshot& doc, size_t node) {
    const auto& n = doc.nodes()[node];
    for (size_t i = n.first; i < n.limit; ++i)
        if (!trivia(doc.tokens()[i].tag) && doc.tokens()[i].tag != Tag::Eof)
            return doc.lexeme(i);
    return {};
}
bool constant_condition(const Snapshot& doc, size_t node, string_view& value) {
    if (doc.nodes()[node].kind != "literal")
        return false;
    auto text = first_word(doc, node);
    if (!text || (*text != "0" && *text != "1"))
        return false;
    value = *text;
    return true;
}
int compare_decimal(string_view left, string_view right) {
    while (left.size() > 1 && left.front() == '0')
        left.remove_prefix(1);
    while (right.size() > 1 && right.front() == '0')
        right.remove_prefix(1);
    if (left.size() != right.size())
        return left.size() < right.size() ? -1 : 1;
    if (left == right)
        return 0;
    return left < right ? -1 : 1;
}
bool literal_comparison(const Snapshot& doc, size_t node, string& op, bool& result) {
    if (doc.nodes()[node].kind != "binary")
        return false;
    auto lhs = doc.child(node, "lhs"), rhs = doc.child(node, "rhs");
    if (!lhs || !rhs || doc.nodes()[*lhs].kind != "literal" ||
        doc.nodes()[*rhs].kind != "literal")
        return false;
    std::optional<size_t> opcode;
    for (size_t token = doc.nodes()[node].first; token < doc.nodes()[node].limit; ++token)
        if (doc.leaf(token).role == "opcode") {
            opcode = token;
            break;
        }
    if (!opcode)
        return false;
    op = string(doc.lexeme(*opcode));
    if (op != "eq" && op != "ult")
        return false;
    auto left = first_word(doc, *lhs), right = first_word(doc, *rhs);
    if (!left || !right)
        return false;
    auto decimal = [](string_view text) {
        return !text.empty() && std::all_of(text.begin(), text.end(),
                                             [](char c) { return c >= '0' && c <= '9'; });
    };
    if (!decimal(*left) || !decimal(*right))
        return false;
    auto order = compare_decimal(*left, *right);
    result = op == "eq" ? order == 0 : order < 0;
    return true;
}
size_t body_depth(const Snapshot& doc, size_t node) {
    size_t depth = 0;
    auto parent = doc.branch(node).parent;
    while (parent) {
        if (doc.nodes()[*parent].kind == "air.body")
            ++depth;
        parent = doc.branch(*parent).parent;
    }
    return depth + 1;
}
} // namespace
string lint(const Snapshot& doc, size_t nesting_limit) {
    if (nesting_limit == 0 || nesting_limit > 128)
        throw std::invalid_argument("lint nesting limit must be between 1 and 128");
    vector<Finding> findings;
    Names names(doc);
    const auto& nodes = doc.nodes();
    for (size_t i = 0; i < nodes.size(); ++i) {
        if (nodes[i].kind == "module") {
            bool declaration = false;
            for (size_t child = i + 1; child < nodes[i].subtree_end;
                 child = nodes[child].subtree_end) {
                if (doc.branch(child).parent == i) {
                    declaration = true;
                    break;
                }
                if (nodes[child].subtree_end <= child)
                    break;
            }
            if (!declaration)
                add(findings, doc, "LINT_EMPTY_MODULE", "module contains no declarations", i);
        }
        if (nodes[i].kind == "binary") {
            string op;
            bool value = false;
            if (literal_comparison(doc, i, op, value))
                add(findings, doc, "LINT_CONSTANT_COMPARISON",
                    op + " has literal operands and is always " + (value ? "true" : "false"), i);
        }
        if (nodes[i].kind == "if") {
            auto condition = doc.child(i, "condition");
            if (condition) {
                string_view value;
                if (constant_condition(doc, *condition, value))
                    add(findings, doc, "LINT_CONSTANT_CONDITION",
                        "if condition is the constant " + string(value), *condition);
            }
        }
        if (nodes[i].kind == "air.body" && body_depth(doc, i) == nesting_limit + 1)
            add(findings, doc, "LINT_DEEP_NESTING",
                "body nesting exceeds the configured limit of " +
                    std::to_string(nesting_limit),
                i);
    }
    for (const auto& declaration : names.declarations_list()) {
        auto role = doc.leaf(declaration.token).role;
        if (role == "join-name") {
            if (declaration.references.empty()) {
                add_token(findings, doc, "LINT_UNUSED_JOIN",
                          "join " + string(doc.lexeme(declaration.token)) +
                              " has no incoming control-flow references",
                          declaration.token);
                continue;
            }
            bool cut = false;
            for (auto reference : declaration.references)
                cut |= doc.leaf(reference).role == "consumer-use";
            if (!cut)
                add_token(findings, doc, "LINT_JOIN_NO_CUT",
                          "join " + string(doc.lexeme(declaration.token)) +
                              " has no producer cut; it may still be reached by jump",
                          declaration.token);
            auto continuation = doc.child(declaration.construct, "continuation");
            auto initial = doc.child(declaration.construct, "initial");
            if (continuation && initial) {
                bool entered = false, self_only = false;
                const auto& start = nodes[*initial];
                const auto& body = nodes[*continuation];
                for (auto reference : declaration.references) {
                    entered |= start.first <= reference && reference < start.limit;
                    self_only |= body.first <= reference && reference < body.limit;
                }
                if (self_only && !entered)
                    add(findings, doc, "LINT_UNREACHABLE_JOIN_CONTINUATION",
                        "join continuation refers to itself but the initial body never enters it",
                        *continuation);
            }
        } else if (role == "parameter-name" && declaration.references.empty()) {
            add_token(findings, doc, "LINT_UNUSED_PARAMETER",
                      "parameter " + string(doc.lexeme(declaration.token)) +
                          " is never referenced in its scope",
                      declaration.token);
        } else if (role == "result-name" && declaration.references.empty()) {
            add_token(findings, doc, "LINT_UNUSED_RESULT",
                      "result " + string(doc.lexeme(declaration.token)) +
                          " is never referenced",
                      declaration.token);
        }
    }
    std::stable_sort(findings.begin(), findings.end(), [](const Finding& a, const Finding& b) {
        if (a.range.begin != b.range.begin)
            return a.range.begin < b.range.begin;
        if (a.range.end != b.range.end)
            return a.range.end < b.range.end;
        return a.code < b.code;
    });
    string out = "{\"syntaxValid\":" + string(doc.valid() ? "true" : "false");
    out += ",\"count\":" + std::to_string(findings.size());
    out += ",\"findings\":[";
    for (size_t i = 0; i < findings.size(); ++i) {
        if (i)
            out += ',';
        out += finding_json(findings[i]);
    }
    out += "]}\n";
    return out;
}
} // namespace air4::syntax
