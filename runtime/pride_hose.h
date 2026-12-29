/* Pride HOSE engine — the non-fiber half of the Hybrid Fiber + Prompt Engine
 * documented in docs/design/HOSE_AND_EFFECTS.md and bound in
 * stdlib/pride/effects.pie.
 *
 * This module implements the 22 `__pride_*` symbols that effects.pie
 * declares and runtime/pride_fiber.c does not provide (the four
 * `__pride_fiber_*` symbols live there):
 *
 *   §4a  algebraic effects    __pride_push_handler, __pride_pop_handler,
 *                             __pride_complete, __pride_perform,
 *                             __pride_resume, __pride_get_arm_arg
 *   §4c  prompt markers       __pride_prompt_install, __pride_prompt_unwind,
 *                             __pride_is_in_scope
 *   §4d  two-part conts       __pride_scoped_yield_in, __pride_scoped_yield_out,
 *                             __pride_split_cont, __pride_fuse_cont
 *   §4e  dynamic-winding      __pride_dynamic_wind_push/pop/enter/exit
 *   §4f  reader / local       __pride_local_bind, __pride_local_get
 *   §4g  effect-row evidence  __pride_evidence_push, __pride_evidence_pop,
 *                             __pride_perform_evidence
 *
 * plus §4e's companion `__pride_resume_evidence` (the one-shot consumer of
 * `__pride_perform_evidence`'s continuation handle).
 *
 * Every declaration here matches the `#extern("...") #cc(c)` binding in
 * stdlib/pride/effects.pie and the `#cc(c)` C ABI of the target.
 *
 * ── §4a: snapshot-based algebraic effects ──────────────────────────────────
 * One linear C stack; the live region is snapshotted to the heap when the
 * computation performs an operation. Protocol (the deleted legacy/pride1/codegen.c3,
 * in git history: IR_HANDLER / IR_HANDLER_COMPLETE / IR_EFFECT_OP / IR_RESUME):
 *
 *   uintptr_t t = __pride_push_handler(frame_id, nops, op_1, ..., op_n);
 *     0        → first return: run the computation
 *     op_i     → op `op_i - 1` was performed: run that arm
 *   The op tokens are the dispatch tokens (op_id + 1).
 *
 *   __pride_perform(op_id, nargs, arg_0, ...) finds the NEWEST frame that
 *   lists op_id + 1, stashes the arguments for __pride_get_arm_arg, and
 *   snapshots [SP, frame_top) so the arm can run at the handle site.
 *   __pride_resume(val) restores the snapshot and returns `val` from the
 *   `__pride_perform` call that suspended. It is a TAIL transfer: it never
 *   returns to the arm. One-shot per perform: a second resume of the same
 *   continuation panics.
 *   __pride_complete() pops the frame when the computation finishes
 *   normally; __pride_pop_handler() unwinds to the dispatched frame when an
 *   arm finishes without resuming.
 *
 * A computation may perform any number of operations in sequence; each
 * perform snapshots afresh. Handler frames nest LIFO (depth
 * PR_HOSE_HANDLER_MAX). The handler stack, prompt stack, local environment,
 * dynamic-wind stack and evidence vector are all __thread (one per OS
 * thread); a handler must be pushed and popped on the same thread.
 *
 * The snapshot engine needs the caller's stack pointer and a frame pointer,
 * so it is implemented for x86-64 (and falls back to a panic elsewhere);
 * `pr_hose_effects_supported()` reports which build this is.
 *
 * ── §4c: prompt markers ────────────────────────────────────────────────────
 * __pride_prompt_install(id) pushes a prompt (returns id);
 * __pride_prompt_unwind(id) pops entries down to and including the newest
 * entry with that id (an unknown id clears the stack); __pride_is_in_scope(id)
 * reports whether an active entry with that id is on the stack.
 *
 * ── §4d: two-part functorial continuations (k_in / k_out) ──────────────────
 * __pride_split_cont(frame) splits the dispatched frame's saved snapshot in
 * two halves (k_in, k_out) and returns a heap PrideContinuation; NULL means
 * the currently dispatched frame, or — outside any dispatch — an empty
 * continuation (non-NULL, both halves absent). __pride_fuse_cont(c)
 * concatenates the halves back into one buffer; NULL for a NULL
 * continuation. __pride_scoped_yield_in/out(prompt_id, op_id, val) check that
 * the prompt is in scope and then perform `op_id` with `val`.
 *
 * ── §4e: dynamic-winding ───────────────────────────────────────────────────
 * __pride_dynamic_wind_push(prompt_id, on_enter, on_exit, env) registers a
 * wind entry for a prompt (thunks are `void (*)(void*)`, may be NULL);
 * __pride_dynamic_wind_enter(prompt_id) calls on_enter(env) for every active
 * entry of that prompt in registration order; __pride_dynamic_wind_exit
 * calls on_exit(env) for them in reverse order; __pride_dynamic_wind_pop
 * deactivates entries from the top down to and including the newest with
 * that prompt id.
 *
 * ── §4f: reader / local environment ────────────────────────────────────────
 * __pride_local_bind(key, value_ptr, prompt_id) pushes a binding and returns
 * `key`; __pride_local_get(key) returns the value of the newest active
 * binding for `key`, or NULL. Bindings are scoped to the prompt marker
 * (HOSE_AND_EFFECTS): unwinding that prompt deactivates them, restoring the
 * outer binding for the key.
 *
 * ── §4g: effect-row evidence ───────────────────────────────────────────────
 * __pride_evidence_push(op_tag, handler_frame) pushes an evidence entry and
 * returns its index; __pride_evidence_pop(idx) deactivates entries from the
 * top down to and including `idx`. __pride_perform_evidence(op_tag, arg)
 * looks up the newest active entry for op_tag (panicking when unhandled) and
 * returns an opaque one-shot continuation handle recording the entry's
 * handler frame and `arg`; __pride_resume_evidence(cont, val) consumes that
 * handle (a second use panics) and returns `val`.
 */
#ifndef PRIDE_HOSE_H
#define PRIDE_HOSE_H

#include <stddef.h>
#include <stdint.h>

#define PR_HOSE_HANDLER_MAX 16        /* nested algebraic-effect handlers   */
#define PR_HOSE_MAX_OPS 32            /* arms per handler                   */
#define PR_HOSE_MAX_OP_ARGS 8         /* arguments per operation            */
#define PR_HOSE_SCRATCH_BYTES ((size_t)256 << 10) /* per-frame trampoline stack */
#define PR_HOSE_PROMPT_MAX 64         /* nested prompt markers              */
#define PR_HOSE_LOCAL_MAX 32          /* reader/local bindings              */
#define PR_HOSE_WIND_MAX 32           /* dynamic-wind entries               */
#define PR_HOSE_EVIDENCE_MAX 128      /* evidence entries                   */

/* 1 when this build's snapshot engine is available (x86-64), 0 otherwise. */
int pr_hose_effects_supported(void);

/* §4a algebraic effects */
uintptr_t __pride_push_handler(uint64_t frame_id, uint64_t nops, ...);
void __pride_pop_handler(void);
void __pride_complete(void);
void *__pride_perform(uint64_t op_id, uint64_t nargs, ...);
void *__pride_resume(void *val);
uint64_t __pride_get_arm_arg(uint64_t idx);

/* §4c prompt markers */
uint64_t __pride_prompt_install(uint64_t prompt_id);
void __pride_prompt_unwind(uint64_t prompt_id);
int __pride_is_in_scope(uint64_t prompt_id);

/* §4d two-part continuations */
void *__pride_scoped_yield_in(uint64_t prompt_id, uint64_t op_id, void *val);
void *__pride_scoped_yield_out(uint64_t prompt_id, uint64_t op_id, void *val);
void *__pride_split_cont(void *k_frame);
void *__pride_fuse_cont(void *cont);

/* §4e dynamic-winding */
void __pride_dynamic_wind_push(uint64_t prompt_id, void (*on_enter)(void *),
                               void (*on_exit)(void *), void *env);
void __pride_dynamic_wind_pop(uint64_t prompt_id);
void __pride_dynamic_wind_enter(uint64_t prompt_id);
void __pride_dynamic_wind_exit(uint64_t prompt_id);

/* §4f reader / local environment */
uint64_t __pride_local_bind(uint64_t key_id, void *value_ptr, uint64_t prompt_id);
void *__pride_local_get(uint64_t key_id);

/* §4g effect-row evidence */
uint64_t __pride_evidence_push(uint64_t op_tag, void *handler_frame);
void __pride_evidence_pop(uint64_t idx);
void *__pride_perform_evidence(uint64_t op_tag, void *arg);
void *__pride_resume_evidence(void *cont, void *val);

#endif /* PRIDE_HOSE_H */
