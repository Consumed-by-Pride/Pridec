#ifndef PRIDE_AIR4_H
#define PRIDE_AIR4_H
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif

enum { AIR4_CHECK = 0, AIR4_FORMAT = 1, AIR4_LOWER = 2,
       AIR4_TOKENS = 3, AIR4_TREE = 4, AIR4_DIAGNOSTICS = 5, AIR4_RECOVER = 6 };
enum { AIR4_OK = 0, AIR4_INVALID = 1, AIR4_INTERNAL = 2 };

/* Borrow exactly len UTF-8 bytes for the duration of this call. Pass a writable
 * out pointer. On success *out is canonical text or JSON (NULL for CHECK); on error
 * it is a diagnostic, or NULL if allocation failed. Free either with air4_free.
 * No shared error state, exceptions, STL objects or caller-side deallocation. */
/* TOKENS lexes only; TREE parses only. DIAGNOSTICS returns a JSON array
 * with OK even for malformed input. RECOVER returns JSON with syntaxValid,
 * diagnostics and a best-effort tree. None of these actions run verification. */
int air4_process(int action, const char *source, size_t len, char **out);
void air4_free(char *text);

#ifdef __cplusplus
}
#endif
#endif
