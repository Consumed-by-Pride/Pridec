#ifndef PRIDE_AIR4_SYNTAX_H
#define PRIDE_AIR4_SYNTAX_H
#include "air4.h"
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

/* AIR4_2 is additive. Use air4_process for one-shot compilation. Syntax
 * documents are private to their owner; serialize operations on one handle.
 * Text slices below are length-delimited, never implicitly NUL terminated. */
typedef struct air4_document air4_document;
typedef struct {
    const char* data;
    size_t size;
} air4_bytes;
typedef struct {
    size_t start, end;
} air4_span;
typedef struct {
    air4_span range;
    air4_bytes text;
} air4_change;

typedef struct {
    uint64_t revision;
    size_t byte_count, token_count, node_count, diagnostic_count;
    int syntax_valid;
} air4_summary;

/* Token and node indices start at zero. SIZE_MAX denotes no parent/match.
 * Borrowed views live through the next successful edit or close, whichever
 * comes first. Copy any data you need to keep before either operation. */
typedef struct {
    air4_span range;
    air4_bytes text, kind, role;
    size_t owner, partner;
} air4_token_view;
typedef struct {
    air4_span range;
    air4_bytes kind, field;
    size_t parent, subtree_end, first_token, end_token;
} air4_node_view;
typedef struct {
    air4_span range;
    air4_bytes code, message;
    int has_note, has_fix;
    air4_span note_range;
    air4_bytes note;
    air4_change fix;
} air4_diagnostic_view;

/* Opening copies the input and returns revision zero. Damaged syntax is a
 * valid document; query syntax_valid separately. Output structs are caller
 * allocated. On a failed operation, ignore their contents. */
int air4_doc_open(const char* source, size_t len, air4_document** out);
void air4_doc_close(air4_document* doc);
int air4_doc_summary(const air4_document* doc, air4_summary* out);
/* Original byte coordinates, ordered and nonoverlapping. Equal-offset
 * insertions preserve input order. A failed edit leaves all views intact. */
int air4_doc_edit(air4_document* doc, uint64_t expected_revision, const air4_change* changes,
                  size_t count);
int air4_doc_token(const air4_document* doc, size_t index, air4_token_view* out);
int air4_doc_node(const air4_document* doc, size_t index, air4_node_view* out);
int air4_doc_diagnostic(const air4_document* doc, size_t index, air4_diagnostic_view* out);
/* Editor positions: zero-based row and UTF-16 code unit column. Reject a
 * split scalar, surrogate pair or CRLF. Each invalid byte counts as one unit. */
int air4_doc_offset(const air4_document* doc, size_t row, size_t units, size_t* byte);
int air4_doc_position(const air4_document* doc, size_t byte, size_t* row, size_t* units);

/* Rename one bound declaration and its references at byte. replacement is a
 * NUL-terminated single token with the original sigil. Returns JSON edits and
 * rewritten text; never modifies the document. */
int air4_doc_rename(const air4_document* doc, size_t byte, const char* replacement, char** out);

/* Rewrite leading indentation only, keeping every comment and token byte.
 * width is the spaces per level (0..16). Requires valid syntax and returns
 * the complete candidate text. */
int air4_doc_reindent(const air4_document* doc, size_t width, char** out);

/* normalize inter-token horizontal spacing, preserving comments, line
 * breaks and indentation. Requires valid syntax; returns JSON edits and the
 * candidate text. Never modifies the document. */
int air4_doc_space(const air4_document* doc, char** out);

/* Token-level text diff and three-way merge, independent of any document.
 * Inputs are borrowed byte buffers. Diffs use before-text byte coordinates;
 * merge edits carry literal replacement text. Results are JSON allocated
 * like query outputs. Neither validates AIR or LAIR syntax. */
int air4_diff(const char* before, size_t before_length, const char* after, size_t after_length,
              char** out);
int air4_merge(const char* base, size_t base_length, const char* ours, size_t ours_length,
               const char* theirs, size_t theirs_length, char** out);

enum {
    AIR4_DOC_STATUS,
    AIR4_DOC_TREE,
    AIR4_DOC_DIAGNOSTICS,
    AIR4_DOC_COMPLETE,
    AIR4_DOC_LOOKUP,
    AIR4_DOC_OUTLINE,
    AIR4_DOC_REPAIR,
    AIR4_DOC_EXPLAIN,
    AIR4_DOC_SUMMARY,
    AIR4_DOC_METRICS,
    AIR4_DOC_SEMANTIC_TOKENS,
    AIR4_DOC_SELECTION_RANGE,
    AIR4_DOC_CALL_GRAPH,
    AIR4_DOC_LINT,
    AIR4_DOC_REFERENCES,
    AIR4_DOC_UNRESOLVED_NAMES
};
/* Queries return independent JSON strings or text errors, freed by air4_free.
 * Only COMPLETE, EXPLAIN, LOOKUP, SELECTION_RANGE and REFERENCES read byte.
 * Query IDs are not air4_process actions. */
int air4_doc_query(const air4_document* doc, int query, size_t byte, char** out);
/* NUL-terminated production and pattern. NULL replacement returns match JSON;
 * a template returns rewritten source. Neither modifies the document. */
int air4_doc_pattern(const air4_document* doc, const char* production, const char* pattern,
                     const char* replacement, char** out);
/* Explicit, NUL-terminated production name such as "air.body". Returns
 * recovery JSON; a malformed fragment is a successful inspection request. */
int air4_fragment(const char* production, const char* source, size_t len, char** out);
#ifdef __cplusplus
}
#endif
#endif
