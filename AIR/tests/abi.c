#include "air4.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

int main(void) {
    const char input[] = "air 4.0; module @C { def @f() -> i8 as ^k { <7:i8 | ^k> } }extra";
    char *out = NULL, *error = NULL;
    size_t len = strlen(input) - 5; /* input does not end at NUL */
    assert(air4_process(AIR4_LOWER, input, len, &out) == AIR4_OK);
    assert(out && strstr(out, "ret 7;"));
    assert(air4_process(AIR4_CHECK, input, strlen(input), &error) == AIR4_INVALID);
    assert(error && strstr(error, "trailing"));
    air4_free(error);
    assert(air4_process(AIR4_CHECK, out, strlen(out), &error) == AIR4_OK);
    assert(!error);
    air4_free(out);
    assert(air4_process(AIR4_CHECK, NULL, 0, &error) == AIR4_INVALID);
    air4_free(error);
    air4_free(NULL);
    assert(air4_process(AIR4_CHECK, input, len, NULL) == AIR4_INVALID);
    assert(air4_process(AIR4_RECOVER, input, strlen(input), &out) == AIR4_OK);
    assert(out && strstr(out, "\"syntaxValid\":false") && strstr(out, "unparsed"));
    air4_free(out);
    assert(air4_process(AIR4_RECOVER + 1, input, len, &error) == AIR4_INVALID);
    air4_free(error);
    puts("C ABI: PASS");
}
