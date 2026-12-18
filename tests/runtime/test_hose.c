/* HOSE engine tests: the 22 non-fiber __pride_* symbols stdlib/pride/effects.pie
 * declares, restored in runtime/pride_hose.c. C11, no framework; built by
 * `make test-runtime`. */
#define _GNU_SOURCE
#include "pride_hose.h"

#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static int failures;

#define CHECK(cond, name)                                                     \
    do {                                                                      \
        if (cond) printf("ok   %s\n", name);                                  \
        else { printf("FAIL %s\n", name); failures++; }                       \
    } while (0)

/* ---- prompt markers (§4c) ---- */
static void test_prompts(void) {
    int pid = 42;
    CHECK(__pride_is_in_scope(pid) == 0, "prompt: nothing installed initially");
    CHECK(__pride_prompt_install(pid) == (uint64_t)pid, "prompt: install returns the id");
    CHECK(__pride_is_in_scope(pid) == 1, "prompt: installed id is in scope");
    CHECK(__pride_is_in_scope(pid + 1) == 0, "prompt: another id is not in scope");
    __pride_prompt_install(43);
    CHECK(__pride_is_in_scope(pid) && __pride_is_in_scope(43),
          "prompt: two prompts are both in scope");
    __pride_prompt_unwind(43);
    CHECK(__pride_is_in_scope(pid) && !__pride_is_in_scope(43),
          "prompt: unwinding the inner prompt leaves the outer one");
    __pride_prompt_unwind(pid);
    CHECK(!__pride_is_in_scope(pid), "prompt: unwinding removes the id");
}

/* ---- dynamic-winding (§4e) ---- */
static char wind_log[64];
static void wind_add(char c, void *env) {
    (void)env;
    size_t n = strlen(wind_log);
    if (n + 1 < sizeof wind_log) { wind_log[n] = c; wind_log[n + 1] = 0; }
}
static void wind_enter(void *env) { wind_add((char)(uintptr_t)env, env); }
static void wind_exit(void *env) { wind_add((char)((uintptr_t)env - 32), env); }

static void test_dynamic_wind(void) {
    wind_log[0] = 0;
    __pride_dynamic_wind_push(100, wind_enter, wind_exit, (void *)(uintptr_t)'a');
    __pride_dynamic_wind_push(100, wind_enter, wind_exit, (void *)(uintptr_t)'b');
    __pride_dynamic_wind_enter(100);
    CHECK(strcmp(wind_log, "ab") == 0, "wind: enter fires on_enter in registration order");
    wind_log[0] = 0;
    __pride_dynamic_wind_exit(100);
    CHECK(strcmp(wind_log, "BA") == 0, "wind: exit fires on_exit in reverse order");
    __pride_dynamic_wind_pop(100);
    wind_log[0] = 0;
    __pride_dynamic_wind_enter(100);
    CHECK(strcmp(wind_log, "a") == 0, "wind: pop deactivates the newest matching entry only");
    __pride_dynamic_wind_pop(100);
    wind_log[0] = 0;
    __pride_dynamic_wind_enter(100);
    CHECK(strcmp(wind_log, "") == 0, "wind: all entries of the prompt are gone after pop");
    /* NULL thunks are legal (no-ops) */
    __pride_dynamic_wind_push(7, NULL, NULL, NULL);
    __pride_dynamic_wind_enter(7);
    __pride_dynamic_wind_exit(7);
    __pride_dynamic_wind_pop(7);
    CHECK(1, "wind: NULL thunks are safe no-ops");
}

/* ---- reader / local environment (§4f) ---- */
static void test_local_env(void) {
    __pride_prompt_install(200);
    CHECK(__pride_local_bind(1, (void *)0x1234, 200) == 1,
          "local: bind returns the key");
    CHECK(__pride_local_get(1) == (void *)0x1234, "local: get returns the bound value");
    CHECK(__pride_local_get(2) == NULL, "local: missing key is NULL");
    __pride_local_bind(1, (void *)0x5678, 200);
    CHECK(__pride_local_get(1) == (void *)0x5678,
          "local: the newest binding for a key wins");
    __pride_prompt_unwind(200);
    CHECK(__pride_local_get(1) == NULL,
          "local: unwinding the prompt deactivates its bindings");
    __pride_dynamic_wind_pop(0);
}

/* ---- two-part continuations (§4d) ---- */
static void test_continuations(void) {
    void *c = __pride_split_cont(NULL);
    CHECK(c != NULL, "cont: split outside a dispatch yields a non-NULL handle");
    void *fused = __pride_fuse_cont(c);
    CHECK(fused != NULL, "cont: fuse yields a buffer");
    CHECK(__pride_fuse_cont(NULL) == NULL, "cont: fuse(NULL) is NULL");
    free(c);
    free(fused);
}

/* ---- evidence (§4g) ---- */
static void test_evidence(void) {
    int frame1 = 1, frame2 = 2;
    uint64_t e1 = __pride_evidence_push(30, &frame1);
    uint64_t e2 = __pride_evidence_push(31, &frame2);
    CHECK(e2 == e1 + 1, "evidence: push returns successive indices");
    void *c = __pride_perform_evidence(30, (void *)0xaa);
    CHECK(c != NULL, "evidence: perform returns a continuation handle");
    CHECK(__pride_resume_evidence(c, (void *)0xbb) == (void *)0xbb,
          "evidence: resume hands back the value");
    free(c);
    __pride_evidence_pop(e2);
    __pride_evidence_pop(e1);
    /* a popped entry is unhandled: perform in a child dies with SIGABRT */
    pid_t pid = fork();
    if (pid == 0) {
        (void)__pride_perform_evidence(30, NULL);
        _exit(0);
    }
    int st = 0;
    waitpid(pid, &st, 0);
    CHECK(WIFSIGNALED(st) && WTERMSIG(st) == SIGABRT,
          "evidence: an unhandled op_tag panics (SIGABRT)");
}

/* ---- §4a algebraic effects: snapshot, dispatch, tail resume ---- */

/* The codegen protocol, written in C: push_handler double-returns a dispatch
 * token; tok == 0 runs the computation, tok == op+1 runs the arm, which
 * tail-resumes (never returns). One operation per perform; the arm returns
 * `arg * 10 + 1`. */
__attribute__((noinline, optimize("no-omit-frame-pointer")))
static uintptr_t handle_ask_once(uint64_t x) {
    uintptr_t tok = __pride_push_handler(1, 1, 1 /* op_id 0 -> token 1 */);
    if (tok == 0) {
        uintptr_t r = (uintptr_t)__pride_perform(0, 1, (uint64_t)x);
        __pride_complete();
        return r;
    }
    uint64_t a = __pride_get_arm_arg(0);
    __pride_resume((void *)(uintptr_t)(a * 10 + 1));
    return 0; /* not reached: resume is a tail transfer */
}

/* Two operations in sequence from one handler: each perform snapshots
 * afresh, so a computation may perform repeatedly. */
__attribute__((noinline, optimize("no-omit-frame-pointer")))
static uintptr_t handle_ask_twice(uint64_t x) {
    uintptr_t tok = __pride_push_handler(2, 1, 1);
    if (tok == 0) {
        uintptr_t r1 = (uintptr_t)__pride_perform(0, 1, (uint64_t)x);
        uintptr_t r2 = (uintptr_t)__pride_perform(0, 1, (uint64_t)(x + 1));
        __pride_complete();
        return r1 + r2;
    }
    uint64_t a = __pride_get_arm_arg(0);
    __pride_resume((void *)(uintptr_t)(a * 10 + 1));
    return 0;
}

/* An abortive arm: finishes without resuming; pop_handler unwinds the frame. */
__attribute__((noinline, optimize("no-omit-frame-pointer")))
static uintptr_t handle_abort(uint64_t x) {
    uintptr_t tok = __pride_push_handler(3, 1, 1);
    if (tok == 0) {
        (void)__pride_perform(0, 1, (uint64_t)x);
        __pride_complete();
        return 0; /* abandoned by the abortive arm */
    }
    uint64_t a = __pride_get_arm_arg(0);
    __pride_pop_handler();
    return a + 7; /* the arm's own answer */
}

static void test_algebraic_effects(void) {
    if (!pr_hose_effects_supported()) {
        printf("skip effects: not an x86-64 build\n");
        return;
    }
    uintptr_t r = handle_ask_once(5);
    CHECK(r == 51, "effects: perform suspends, resume returns the arm's value to it");
    uintptr_t r2 = handle_ask_twice(3);
    CHECK(r2 == 31 + 41, "effects: a computation may perform twice in sequence");
    uintptr_t r3 = handle_abort(4);
    CHECK(r3 == 11, "effects: an arm that does not resume returns its own answer");
    /* after the abortive arm the handler stack is empty: a fresh handler works */
    uintptr_t r4 = handle_ask_once(1);
    CHECK(r4 == 11, "effects: pop_handler unwound the abandoned frame");

    /* an unhandled operation panics in the child */
    fflush(stdout);
    pid_t pid = fork();
    if (pid == 0) {
        (void)__pride_perform(9, 1, (uint64_t)1);
        _exit(0);
    }
    int st = 0;
    waitpid(pid, &st, 0);
    CHECK(WIFSIGNALED(st) && WTERMSIG(st) == SIGABRT,
          "effects: an unhandled operation panics (SIGABRT)");
}

/* ---- unsupported engine guard: arm-argument bounds and resume-twice ---- */
static void test_protocol_errors(void) {
    if (!pr_hose_effects_supported()) return;
    /* resume outside an arm panics */
    fflush(stdout);
    pid_t pid = fork();
    if (pid == 0) {
        (void)__pride_resume(NULL);
        _exit(0);
    }
    int st = 0;
    waitpid(pid, &st, 0);
    CHECK(WIFSIGNALED(st) && WTERMSIG(st) == SIGABRT,
          "effects: resume outside an arm panics (SIGABRT)");
    /* get_arm_arg outside an arm panics */
    pid = fork();
    if (pid == 0) {
        (void)__pride_get_arm_arg(0);
        _exit(0);
    }
    waitpid(pid, &st, 0);
    CHECK(WIFSIGNALED(st) && WTERMSIG(st) == SIGABRT,
          "effects: get_arm_arg outside an arm panics (SIGABRT)");
}

int main(void) {
    printf("     hose: snapshot engine %s\n",
           pr_hose_effects_supported() ? "available (x86-64)" : "unavailable");
    test_prompts();
    test_dynamic_wind();
    test_local_env();
    test_continuations();
    test_evidence();
    test_algebraic_effects();
    test_protocol_errors();
    if (failures) {
        printf("hose: %d failure(s)\n", failures);
        return 1;
    }
    printf("hose: all HOSE checks passed\n");
    return 0;
}
