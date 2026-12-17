#include "references.hpp"
#include <algorithm>
#include <map>
#include <set>
namespace air4::syntax {
namespace {
struct Edge {
    size_t token;
    size_t caller;
    std::optional<size_t> target;
};
string number_list(const std::set<size_t>& values) {
    string out = "[";
    bool first = true;
    for (auto value : values) {
        if (!first)
            out += ',';
        first = false;
        out += std::to_string(value);
    }
    return out + "]";
}
} // namespace
string call_graph(const Snapshot& doc) {
    Names names(doc);
    vector<const Declaration*> functions;
    std::map<size_t, size_t> function_at_node;
    for (const auto& declaration : names.declarations_list()) {
        if (doc.leaf(declaration.token).role != "function-name")
            continue;
        function_at_node.emplace(declaration.construct, functions.size());
        functions.push_back(&declaration);
    }

    vector<Edge> edges;
    vector<std::set<size_t>> callees(functions.size()), callers(functions.size());
    vector<size_t> unresolved_calls(functions.size(), 0);
    vector<bool> recursive(functions.size(), false);
    for (size_t token = 0; token < doc.tokens().size(); ++token) {
        if (doc.leaf(token).role != "callee")
            continue;
        auto caller_node = doc.function_at(token);
        if (!caller_node)
            continue;
        auto caller = function_at_node.find(*caller_node);
        if (caller == function_at_node.end())
            continue;
        std::optional<size_t> target_node;
        if (auto resolved = names.definition(token);
            resolved && doc.leaf(resolved->token).role == "function-name") {
            auto target = function_at_node.find(resolved->construct);
            if (target != function_at_node.end()) {
                target_node = resolved->construct;
                callees[caller->second].insert(*target_node);
                callers[target->second].insert(*caller_node);
            }
        }
        if (!target_node)
            ++unresolved_calls[caller->second];
        edges.push_back({token, *caller_node, target_node});
    }

    // Mark whole recursive components, not just direct self-calls. The
    // iterative Tarjan walk avoids call-stack growth on very large modules.
    vector<vector<size_t>> adjacency(functions.size());
    for (size_t i = 0; i < functions.size(); ++i)
        for (auto target_node : callees[i])
            adjacency[i].push_back(function_at_node.at(target_node));
    vector<size_t> discovery(functions.size(), SIZE_MAX), low(functions.size());
    vector<size_t> active, next_edge(functions.size(), 0), traversal;
    vector<bool> on_stack(functions.size(), false);
    size_t clock = 0;
    for (size_t start = 0; start < functions.size(); ++start) {
        if (discovery[start] != SIZE_MAX)
            continue;
        discovery[start] = low[start] = clock++;
        active.push_back(start);
        on_stack[start] = true;
        traversal.push_back(start);
        while (!traversal.empty()) {
            size_t current = traversal.back();
            if (next_edge[current] < adjacency[current].size()) {
                size_t target = adjacency[current][next_edge[current]++];
                if (discovery[target] == SIZE_MAX) {
                    discovery[target] = low[target] = clock++;
                    active.push_back(target);
                    on_stack[target] = true;
                    traversal.push_back(target);
                } else if (on_stack[target])
                    low[current] = std::min(low[current], discovery[target]);
                continue;
            }
            traversal.pop_back();
            if (!traversal.empty()) {
                size_t parent = traversal.back();
                low[parent] = std::min(low[parent], low[current]);
            }
            if (low[current] != discovery[current])
                continue;
            vector<size_t> component;
            do {
                auto member = active.back();
                active.pop_back();
                on_stack[member] = false;
                component.push_back(member);
            } while (component.back() != current);
            bool cyclic = component.size() > 1 ||
                          callees[current].contains(functions[current]->construct);
            if (cyclic)
                for (auto member : component)
                    recursive[member] = true;
        }
    }

    string out = "{\"functionCount\":" + std::to_string(functions.size());
    out += ",\"edgeCount\":" + std::to_string(edges.size());
    out += ",\"functions\":[";
    for (size_t i = 0; i < functions.size(); ++i) {
        if (i)
            out += ',';
        const auto& declaration = *functions[i];
        out += "{\"name\":" + json_string(doc.lexeme(declaration.token));
        out += ",\"range\":" + range_json(doc.tokens()[declaration.token].span);
        out += ",\"node\":" + std::to_string(declaration.construct);
        out += ",\"token\":" + std::to_string(declaration.token);
        out += ",\"functionRange\":" + range_json(doc.extent(declaration.construct));
        out += ",\"arity\":";
        out += declaration.arity ? std::to_string(*declaration.arity) : "null";
        out += ",\"callees\":" + number_list(callees[i]);
        out += ",\"callers\":" + number_list(callers[i]);
        out += ",\"unresolvedCalls\":" + std::to_string(unresolved_calls[i]);
        bool self_recursive = callees[i].contains(declaration.construct);
        out += string(",\"recursive\":") + (recursive[i] ? "true" : "false");
        out += string(",\"selfRecursive\":") + (self_recursive ? "true}" : "false}");
    }
    out += "],\"edges\":[";
    for (size_t i = 0; i < edges.size(); ++i) {
        if (i)
            out += ',';
        const auto& edge = edges[i];
        out += "{\"token\":" + std::to_string(edge.token);
        out += ",\"calleeName\":" + json_string(doc.lexeme(edge.token));
        out += ",\"call\":" + range_json(doc.tokens()[edge.token].span);
        out += ",\"caller\":" + std::to_string(edge.caller);
        auto caller = function_at_node.find(edge.caller);
        if (caller != function_at_node.end())
            out += ",\"callerName\":" +
                   json_string(doc.lexeme(functions[caller->second]->token));
        if (edge.target) {
            auto target = function_at_node.find(*edge.target);
            out += ",\"target\":" + std::to_string(*edge.target);
            if (target != function_at_node.end())
                out += ",\"targetName\":" +
                       json_string(doc.lexeme(functions[target->second]->token));
        } else
            out += ",\"unresolved\":true";
        out += '}';
    }
    return out + "]}\n";
}
string symbol_references(const Snapshot& doc, size_t byte) {
    Names names(doc);
    size_t token = doc.locate(byte);
    const auto& info = doc.leaf(token);
    string out = "{\"byte\":" + std::to_string(byte);
    if (auto declaration = names.definition(token)) {
        out += ",\"symbol\":true,\"name\":" + json_string(doc.lexeme(declaration->token));
        out += ",\"declaration\":{\"token\":" + std::to_string(declaration->token);
        out += ",\"role\":" + json_string(doc.leaf(declaration->token).role);
        out += ",\"range\":" + range_json(doc.tokens()[declaration->token].span);
        if (declaration->function)
            out += ",\"function\":" + std::to_string(*declaration->function);
        if (declaration->scope)
            out += ",\"scope\":{\"node\":" + std::to_string(*declaration->scope) +
                   ",\"range\":" + range_json(doc.extent(*declaration->scope)) + "}";
        if (declaration->arity)
            out += ",\"arity\":" + std::to_string(*declaration->arity);
        out += "}";
        out += ",\"uses\":[";
        for (size_t i = 0; i < declaration->references.size(); ++i) {
            if (i)
                out += ',';
            auto use = declaration->references[i];
            out += "{\"token\":" + std::to_string(use);
            out += ",\"role\":" + json_string(doc.leaf(use).role);
            out += ",\"range\":" + range_json(doc.tokens()[use].span) + "}";
        }
        out += "]";
        return out + "}\n";
    }
    auto role = info.role;
    bool reference = role == "value-use" || role == "callee" || role == "consumer-use" ||
                     role == "edge-target";
    if (reference) {
        out += ",\"symbol\":true,\"unresolved\":true";
        out += ",\"name\":" + json_string(doc.lexeme(token));
        out += ",\"role\":" + json_string(role);
        out += ",\"range\":" + range_json(doc.tokens()[token].span);
    } else
        out += ",\"symbol\":false";
    return out + "}\n";
}
string unresolved_names(const Snapshot& doc) {
    Names names(doc);
    string out = "{\"syntaxValid\":" + string(doc.valid() ? "true" : "false");
    const auto& unresolved = names.unresolved_list();
    out += ",\"count\":" + std::to_string(unresolved.size());
    out += ",\"names\":[";
    for (size_t i = 0; i < unresolved.size(); ++i) {
        if (i)
            out += ',';
        auto token = unresolved[i];
        out += "{\"token\":" + std::to_string(token);
        out += ",\"name\":" + json_string(doc.lexeme(token));
        out += ",\"role\":" + json_string(doc.leaf(token).role);
        out += ",\"range\":" + range_json(doc.tokens()[token].span);
        out += ",\"reason\":\"unresolved-or-ambiguous\"";
        if (auto function = doc.function_at(token))
            out += ",\"function\":" + std::to_string(*function);
        out += '}';
    }
    return out + "]}\n";
}
} // namespace air4::syntax
