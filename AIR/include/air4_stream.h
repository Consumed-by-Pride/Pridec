#ifndef PRIDE_AIR4_STREAM_H
#define PRIDE_AIR4_STREAM_H
#include "air4.h"
#ifdef __cplusplus
extern "C" {
#endif
/* The specification recognizer retains neither source bytes nor an IR.
 * A stream belongs to one caller. Feed zero or more arbitrary byte chunks;
 * finish supplies EOF. A rejected input is a successful inspection, not
 * an API error. Query at any time for pending/accepted/rejected status.
 * On INTERNAL discard the stream. Free every returned string with air4_free. */
typedef struct air4_stream air4_stream;
int air4_stream_open(size_t trace_limit, air4_stream** out);
int air4_stream_feed(air4_stream* stream, const char* chunk, size_t length);
int air4_stream_finish(air4_stream* stream);
int air4_stream_report(const air4_stream* stream, char** out);
void air4_stream_close(air4_stream* stream);
#ifdef __cplusplus
}
#endif
#endif
