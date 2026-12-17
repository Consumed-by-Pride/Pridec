#include "air4_syntax.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

static void visit(air4_document* doc, const char* input, size_t size) {
    air4_summary summary;
    assert(air4_doc_summary(doc, &summary) == AIR4_OK);
    assert(summary.byte_count == size);
    size_t cursor = 0;
    air4_token_view t;
    for (size_t i = 0; i < summary.token_count; ++i) {
        assert(air4_doc_token(doc, i, &t) == 0);
        assert(t.range.start == cursor && t.range.end <= size);
        assert(t.text.size == t.range.end - cursor);
        assert(memcmp(input + cursor, t.text.data, t.text.size) == 0);
        assert(t.owner < summary.node_count);
        if (t.partner != SIZE_MAX) {
            air4_token_view mate;
            assert(air4_doc_token(doc, t.partner, &mate) == 0);
            assert(mate.partner == i && mate.owner == t.owner);
        }
        cursor = t.range.end;
    }
    assert(cursor == size && t.text.size == 0);
    assert(air4_doc_token(doc, summary.token_count, &t) == AIR4_INVALID);
    air4_node_view node;
    for (size_t i = 0; i < summary.node_count; ++i) {
        assert(air4_doc_node(doc, i, &node) == 0);
        assert(i < node.subtree_end && node.subtree_end <= summary.node_count);
        assert(node.first_token < node.end_token && node.end_token <= summary.token_count);
        assert(i ? node.parent < i : node.parent == SIZE_MAX);
    }
    assert(air4_doc_node(doc, summary.node_count, &node) == AIR4_INVALID);
    for (int q = AIR4_DOC_STATUS; q <= AIR4_DOC_METRICS; ++q) {
        char* result = NULL;
        assert(air4_doc_query(doc, q, size, &result) == 0 && result);
        air4_free(result);
    }
}

static void invalid_requests(void) {
    air4_document* doc = NULL;
    air4_summary summary;
    air4_token_view token;
    air4_node_view node;
    air4_diagnostic_view diagnostic;
    size_t row, units, byte;
    char* out = NULL;
    assert(air4_doc_open(NULL, 0, &doc) == AIR4_INVALID);
    assert(air4_doc_open("", 0, NULL) == AIR4_INVALID);
    assert(air4_doc_summary(NULL, &summary) == AIR4_INVALID);
    assert(air4_doc_summary(NULL, NULL) == AIR4_INVALID);
    assert(air4_doc_edit(NULL, 0, NULL, 0) == AIR4_INVALID);
    assert(air4_doc_token(NULL, 0, &token) == AIR4_INVALID);
    assert(air4_doc_node(NULL, 0, &node) == AIR4_INVALID);
    assert(air4_doc_diagnostic(NULL, 0, &diagnostic) == AIR4_INVALID);
    assert(air4_doc_position(NULL, 0, &row, &units) == AIR4_INVALID);
    assert(air4_doc_position(NULL, 0, NULL, &units) == AIR4_INVALID);
    assert(air4_doc_position(NULL, 0, &row, &row) == AIR4_INVALID);
    assert(air4_doc_offset(NULL, 0, 0, &byte) == AIR4_INVALID);
    assert(air4_doc_offset(NULL, 0, 0, NULL) == AIR4_INVALID);
    assert(air4_doc_query(NULL, AIR4_DOC_STATUS, 0, &out) == AIR4_INVALID);
    assert(air4_fragment(NULL, "", 0, &out) == AIR4_INVALID);
    assert(air4_fragment("air.body", NULL, 0, &out) == AIR4_INVALID);
    assert(air4_doc_rename(NULL, 0, "%x", &out) == AIR4_INVALID);
    assert(air4_doc_rename(NULL, 0, NULL, &out) == AIR4_INVALID);
    assert(air4_doc_reindent(NULL, 2, &out) == AIR4_INVALID);
    assert(air4_doc_space(NULL, &out) == AIR4_INVALID);
    assert(air4_diff(NULL, 0, "", 0, &out) == AIR4_INVALID);
    assert(air4_diff("", 0, NULL, 0, &out) == AIR4_INVALID);
    assert(air4_merge(NULL, 0, "", 0, "", 0, &out) == AIR4_INVALID);
    assert(air4_merge("", 0, NULL, 0, "", 0, &out) == AIR4_INVALID);
    assert(air4_merge("", 0, "", 0, NULL, 0, &out) == AIR4_INVALID);
    assert(air4_doc_pattern(NULL, "air.body", "", NULL, &out) == AIR4_INVALID);
    assert(air4_doc_pattern(NULL, NULL, "", NULL, &out) == AIR4_INVALID);
    assert(air4_doc_pattern(NULL, "air.body", NULL, NULL, &out) == AIR4_INVALID);
    assert(air4_doc_open("air 4.0;module @m{}", 19, &doc) == AIR4_OK);
    air4_change null_text = {{0, 0}, {NULL, 1}};
    assert(air4_doc_edit(doc, 0, &null_text, 1) == AIR4_INVALID);
    assert(air4_doc_summary(doc, NULL) == AIR4_INVALID);
    assert(air4_doc_token(doc, 0, NULL) == AIR4_INVALID);
    assert(air4_doc_node(doc, 0, NULL) == AIR4_INVALID);
    assert(air4_doc_diagnostic(doc, 0, NULL) == AIR4_INVALID);
    assert(air4_doc_position(doc, 0, NULL, &units) == AIR4_INVALID);
    assert(air4_doc_position(doc, 0, &row, &row) == AIR4_INVALID);
    assert(air4_doc_offset(doc, 0, 0, NULL) == AIR4_INVALID);
    assert(air4_doc_query(doc, -1, 0, &out) == AIR4_INVALID);
    assert(air4_doc_rename(doc, 0, NULL, &out) == AIR4_INVALID);
    assert(air4_doc_reindent(doc, 2, &out) == AIR4_OK);
    air4_free(out);
    out = NULL;
    assert(air4_doc_space(doc, &out) == AIR4_OK);
    air4_free(out);
    out = NULL;
    assert(air4_doc_pattern(doc, NULL, "", NULL, &out) == AIR4_INVALID);
    assert(air4_doc_pattern(doc, "air.body", NULL, NULL, &out) == AIR4_INVALID);
    air4_doc_close(doc);
}

int main(void) {
    invalid_requests();
    char input[] = "//🌍\r\nair 4.0; module @m {";
    size_t len = sizeof(input) - 1;
    air4_document* doc = NULL;
    assert(air4_doc_open(input, len, &doc) == 0);
    visit(doc, input, len);
    memset(input, 0, sizeof(input)); /* no borrowed input remains */
    size_t row, units, offset;
    assert(air4_doc_position(doc, 6, &row, &units) == 0 && row == 0 && units == 4);
    assert(air4_doc_position(doc, 3, &row, &units) == 1);
    assert(air4_doc_position(doc, 7, &row, &units) == 1);
    assert(air4_doc_position(doc, len + 1, &row, &units) == 1);
    assert(air4_doc_offset(doc, 0, 3, &offset) == 1);
    assert(air4_doc_offset(doc, 0, 5, &offset) == 1);
    assert(air4_doc_offset(doc, 1, 0, &offset) == 0 && offset == 8);
    assert(air4_doc_offset(doc, 2, 0, &offset) == 1);
    air4_diagnostic_view error;
    assert(air4_doc_diagnostic(doc, 0, &error) == 0 && error.has_fix && error.has_note);
    assert(air4_doc_diagnostic(doc, 1, &error) == 1);
    air4_change invalid[] = {{{1, 3}, {NULL, 0}}, {{2, 3}, {NULL, 0}}};
    assert(air4_doc_edit(doc, 0, invalid, 2) == 1);
    assert(air4_doc_edit(doc, 1, &error.fix, 1) == 1);
    assert(air4_doc_edit(doc, 0, &error.fix, 1) == 0); /* borrowed replacement */
    air4_summary summary;
    assert(air4_doc_summary(doc, &summary) == 0 && summary.revision == 1 && summary.syntax_valid);
    const char prefix[] = "def @f()->i8 as ^r {";
    const char body[] = "<7:i8|^r>}";
    air4_change edits[] = {{{len, len}, {prefix, sizeof(prefix) - 1}},
                           {{len, len}, {body, sizeof(body) - 1}}};
    assert(air4_doc_edit(doc, 1, edits, 2) == 0);
    const char text[] = "//🌍\r\nair 4.0; module @m {def @f()->i8 as ^r {<7:i8|^r>}}";
    visit(doc, text, sizeof(text) - 1);
    assert(air4_doc_summary(doc, &summary) == 0 && summary.revision == 2 && summary.syntax_valid);
    char* owned = NULL;
    assert(air4_doc_query(doc, AIR4_DOC_TREE, 0, &owned) == 0);
    air4_doc_close(doc);
    assert(strstr(owned, "function-name"));
    air4_free(owned);
    air4_document* malformed = NULL;
    const char invalid_utf8[] = {(char)0xff};
    assert(air4_doc_open(invalid_utf8, sizeof(invalid_utf8), &malformed) == AIR4_OK);
    assert(air4_doc_position(malformed, 1, &row, &units) == AIR4_OK);
    assert(air4_doc_offset(malformed, 0, 1, &offset) == AIR4_OK && offset == 1);
    air4_doc_close(malformed);
    air4_doc_close(NULL);
    puts("Native syntax views, lifetime, UTF-16 and transaction checks: PASS");
}
