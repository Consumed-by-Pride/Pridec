#include "../result.hpp"
#include "air4_syntax.h"
#include "diff.hpp"
#include "document.hpp"
#include "guard.hpp"
#include "metrics.hpp"
#include "lint.hpp"
#include "names.hpp"
#include "pattern.hpp"
#include "read.hpp"
#include "reindent.hpp"
#include "rename.hpp"
#include "references.hpp"
#include "repair.hpp"
#include "space.hpp"
#include "semantic.hpp"
#include "summary.hpp"

struct air4_document {
    air4::syntax::Document state;
    explicit air4_document(std::string_view source) : state(source) {}
};

namespace {
using namespace air4::syntax;
air4_span span(Span range) { return {range.begin, range.end}; }
air4_bytes bytes(string_view text) { return {text.data(), text.size()}; }

using air4::abi::protect;
std::string dispatch(const Document& document, int query, size_t byte) {
    auto& current = document.get();
    switch (query) {
    case AIR4_DOC_STATUS:
        return document.status();
    case AIR4_DOC_TREE:
        return current.tree();
    case AIR4_DOC_DIAGNOSTICS:
        return dump_diagnostics(current.input());
    case AIR4_DOC_COMPLETE:
        return complete(current, byte);
    case AIR4_DOC_LOOKUP:
        return lookup(current, byte);
    case AIR4_DOC_OUTLINE:
        return structure(current);
    case AIR4_DOC_EXPLAIN:
        return explain(current, byte);
    case AIR4_DOC_REPAIR:
        return Repair(current).run();
    case AIR4_DOC_SUMMARY:
        return summarize(current);
    case AIR4_DOC_METRICS:
        return metrics_json(current);
    case AIR4_DOC_SEMANTIC_TOKENS:
        return semantic_tokens(current);
    case AIR4_DOC_SELECTION_RANGE:
        return selection_ranges(current, byte);
    case AIR4_DOC_CALL_GRAPH:
        return call_graph(current);
    case AIR4_DOC_LINT:
        return lint(current);
    case AIR4_DOC_REFERENCES:
        return symbol_references(current, byte);
    case AIR4_DOC_UNRESOLVED_NAMES:
        return unresolved_names(current);
    default:
        throw std::invalid_argument("unknown syntax query");
    }
}
} // namespace

extern "C" int air4_doc_open(const char* source, size_t length, air4_document** out) {
    if (!out)
        return AIR4_INVALID;
    *out = nullptr;
    if (!source)
        return AIR4_INVALID;
    return protect([&] { *out = new air4_document(string_view(source, length)); });
}

extern "C" void air4_doc_close(air4_document* doc) { delete doc; }

extern "C" int air4_doc_summary(const air4_document* doc, air4_summary* out) {
    if (!doc || !out)
        return AIR4_INVALID;
    const auto& current = doc->state.get();
    *out = {doc->state.revision(),
            current.text().size(),
            current.tokens().size(),
            current.nodes().size(),
            current.input().diagnostics().size(),
            current.valid()};
    return AIR4_OK;
}

extern "C" int air4_doc_edit(air4_document* doc, uint64_t revision, const air4_change* edits,
                             size_t count) {
    if (!doc || !edits || !count || revision != doc->state.revision())
        return AIR4_INVALID;
    return protect([&] {
        std::vector<Change> changes;
        changes.reserve(count);
        for (size_t i = 0; i < count; ++i) {
            auto& edit = edits[i];
            auto range = edit.range;
            string_view text;
            if (edit.text.size) {
                if (!edit.text.data)
                    throw std::invalid_argument("null replacement bytes");
                text = string_view(edit.text.data, edit.text.size);
            }
            changes.push_back({{range.start, range.end}, text});
        }
        doc->state.apply(revision, changes);
    });
}

extern "C" int air4_doc_token(const air4_document* doc, size_t index, air4_token_view* out) {
    if (!doc || !out)
        return AIR4_INVALID;
    auto& current = doc->state.get();
    if (index >= current.tokens().size())
        return AIR4_INVALID;
    return protect([&] {
        auto& token = current.tokens()[index];
        auto& leaf = current.leaf(index);
        *out = {span(token.span),
                bytes(current.lexeme(index)),
                bytes(category(token.tag)),
                bytes(leaf.role),
                leaf.owner,
                leaf.partner.value_or(SIZE_MAX)};
    });
}

extern "C" int air4_doc_node(const air4_document* doc, size_t index, air4_node_view* out) {
    if (!doc || !out)
        return AIR4_INVALID;
    auto& current = doc->state.get();
    if (index >= current.nodes().size())
        return AIR4_INVALID;
    return protect([&] {
        auto& node = current.nodes()[index];
        auto& branch = current.branch(index);
        *out = {span(current.extent(index)),
                bytes(node.kind),
                bytes(branch.field),
                branch.parent.value_or(SIZE_MAX),
                node.subtree_end,
                node.first,
                node.limit};
    });
}

extern "C" int air4_doc_diagnostic(const air4_document* doc, size_t index,
                                   air4_diagnostic_view* out) {
    if (!doc || !out)
        return AIR4_INVALID;
    auto& reports = doc->state.get().input().diagnostics();
    if (index >= reports.size())
        return AIR4_INVALID;
    const auto& error = reports[index];
    *out = {};
    out->range = span(error.span);
    out->code = bytes(error.code);
    out->message = bytes(error.message);
    if (error.note) {
        out->has_note = 1;
        out->note_range = span(error.note->span);
        out->note = bytes(error.note->message);
    }
    if (error.fix) {
        out->has_fix = 1;
        out->fix = {span(error.fix->span), bytes(error.fix->text)};
    }
    return AIR4_OK;
}

extern "C" int air4_doc_position(const air4_document* doc, size_t byte, size_t* row,
                                 size_t* units) {
    if (!doc || !row || !units || row == units)
        return AIR4_INVALID;
    return protect([&] {
        auto point = doc->state.get().point_at(byte);
        *row = point.row;
        *units = point.units;
    });
}

extern "C" int air4_doc_offset(const air4_document* doc, size_t row, size_t units, size_t* byte) {
    if (!doc || !byte)
        return AIR4_INVALID;
    return protect([&] { *byte = doc->state.get().byte_at({row, units}); });
}

extern "C" int air4_doc_query(const air4_document* doc, int query, size_t byte, char** out) {
    return air4::abi::respond(out, [&] {
        if (!doc)
            throw std::invalid_argument("missing syntax document");
        auto result = dispatch(doc->state, query, byte);
        return air4::abi::copy_result(out, result, AIR4_OK);
    });
}

extern "C" int air4_fragment(const char* production, const char* source, size_t length,
                             char** out) {
    return air4::abi::respond(out, [&] {
        if (!production || !source)
            throw std::invalid_argument("missing fragment request");
        auto result = inspect_fragment(production, {source, length});
        return air4::abi::copy_result(out, result, AIR4_OK);
    });
}

extern "C" int air4_doc_rename(const air4_document* doc, size_t byte, const char* replacement,
                               char** out) {
    return air4::abi::respond(out, [&] {
        if (!doc || !replacement)
            throw std::invalid_argument("missing rename request");
        return air4::abi::copy_result(
            out, air4::syntax::rename_symbol(doc->state.get(), byte, replacement), AIR4_OK);
    });
}

extern "C" int air4_doc_reindent(const air4_document* doc, size_t width, char** out) {
    return air4::abi::respond(out, [&] {
        if (!doc)
            throw std::invalid_argument("missing reindent document");
        return air4::abi::copy_result(out, air4::syntax::reindent(doc->state.get(), width),
                                      AIR4_OK);
    });
}

extern "C" int air4_doc_space(const air4_document* doc, char** out) {
    return air4::abi::respond(out, [&] {
        if (!doc)
            throw std::invalid_argument("missing spacing document");
        return air4::abi::copy_result(out, air4::syntax::space_report_json(doc->state.get()),
                                      AIR4_OK);
    });
}

extern "C" int air4_diff(const char* before, size_t before_length, const char* after,
                         size_t after_length, char** out) {
    return air4::abi::respond(out, [&] {
        if (!before || !after)
            throw std::invalid_argument("missing diff input");
        return air4::abi::copy_result(
            out, air4::syntax::diff_json({before, before_length}, {after, after_length}), AIR4_OK);
    });
}

extern "C" int air4_merge(const char* base, size_t base_length, const char* ours,
                          size_t ours_length, const char* theirs, size_t theirs_length,
                          char** out) {
    return air4::abi::respond(out, [&] {
        if (!base || !ours || !theirs)
            throw std::invalid_argument("missing merge input");
        return air4::abi::copy_result(out,
                                      air4::syntax::merge_json({base, base_length},
                                                               {ours, ours_length},
                                                               {theirs, theirs_length}),
                                      AIR4_OK);
    });
}

extern "C" int air4_doc_pattern(const air4_document* doc, const char* production,
                                const char* pattern, const char* replacement, char** out) {
    return air4::abi::respond(out, [&] {
        if (!doc || !production || !pattern)
            throw std::invalid_argument("missing pattern request");
        std::optional<string_view> text;
        if (replacement)
            text = replacement;
        auto result = air4::syntax::pattern::query(doc->state.get(), production, pattern, text);
        return air4::abi::copy_result(out, result, AIR4_OK);
    });
}
