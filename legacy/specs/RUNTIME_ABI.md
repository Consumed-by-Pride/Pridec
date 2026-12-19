# RUNTIME_ABI — the symbols a native backend must provide for an emitted `.air`

Status: **contract, not a promise that a backend exists.** The AIR 3.1 low
profile is the campaign boundary; nothing below it executes yet. This file
records what a rebuilt backend has to link in, what is already implemented in
`runtime/`, and — separated out — what the deleted `runtime/compiler_rt.c`
used to supply.

Every signature below is read off the producer source, not from a plan:
`pfront/pear_ir/air_ir.c3:347-381` (`malloc`/`free`/`write`),
`pfront/pear_ir/air_low.c3:6949-6950` (`rt_decl`), `air_low.c3:6769`
(`Low.rt_decl`: every parameter of a runtime declaration is `ptr(u8)` except
where a return type is given).

## 1. What `runtime/` provides today

Implemented in `runtime/pride_rt.c` (P1 data stacks), `runtime/pride_fiber.c`
(effect fibers), both C11 + POSIX, both built and tested by `make test-runtime`.

### 1a. Effect fibers — the four symbols `air_low` calls

| symbol | AIR declaration | C type | what it does |
|---|---|---|---|
| `__pride_fiber_spawn` | `(ptr, ptr) -> ptr` | `void *(*)(void *(*)(void *), void *)` | create a suspended fiber; entry `fn(env) -> ptr`; NULL on OOM |
| `__pride_fiber_resume` | `(ptr, ptr) -> ptr` | `void *(*)(void *, void *)` | run `fib` with `value` until it yields or finishes; returns the yielded value or the entry's result. On a finished fiber returns the same result again |
| `__pride_fiber_yield` | `(ptr) -> ptr` | `void *(*)(void *)` | suspend the running fiber, hand `value` to its resumer; on the next resume, returns that resume's argument. Outside a fiber: a no-op returning `value` |
| `__pride_fiber_release` | `(ptr) -> unit` | `void (*)(void *)` | return the fiber's stack and control block to the pool; NULL is a no-op |

Semantics the lowering relies on (`air_low.c3` `handle_fib`, `lower_drive`,
`lower_thunk`, `lower_yielder`):

1. `spawn` runs nothing. The **first** `resume(fib, v)` starts the entry with
   `v` as its parameter; `env` is used only when `v` is NULL. (The lowering
   expects this: the driver passes `frame.f_env[nenv]` — the thunk's
   environment — on every resume, including the first.)
2. The body's thunk runs on the fiber, stores its result in `frame.f_bres`,
   sets `frame.f_st`, and returns. The driver then calls `release`.
3. A request (`perform`) calls the yielder, which stores arguments and the
   operation number in the frame, sets the global `__hreq`, and calls
   `yield`. The driver runs the arm on the handler's own stack, outside the
   handler (deep semantics).
4. `resume k v` inside an arm stores `v` in the frame and drives the fiber
   again; the value of `resume` is the value of that drive.
5. A request for an **outer** handler: the inner driver yields its own fiber
   and resumes it after the outer one has been answered.
6. **One-shot** is enforced by the AIR (`frame.f_gen` / `f_site` / `f_rp`,
   `resume_do` at `air_low.c3:6210-6300`, `T_TRAP` at the stale branch). The
   runtime keeps no resume count; a second resume of a finished fiber just
   returns the stored result.
7. A fiber stack is `PR_FIBER_STACK_BYTES` = 128 KiB (`ef05_many_handles_abort.pie`
   header: "500 handles × 2 leaked stacks would be ~125 MB"), with one
   `PROT_NONE` page below it. Releases go to a per-thread free list, so a
   spawn/release loop of any length reuses one stack (measured:
   `tests/runtime/test_fiber.c` 1000 iterations → 0 new stacks after the first).

Calling convention: the C ABI of the target (x86-64 SysV / aarch64 AAPCS64).
The runtime is single-threaded per `__thread` state; a fiber may only be
resumed by the thread that spawned it. `yield`/`resume` switch stacks via
`ucontext` (`swapcontext`); no assembly, no pthreads.

### 1b. P1 data stacks (`runtime/pride_rt.h`)

Not an `.air` symbol surface — it is the substrate MEMORY_MODEL_V0 pillar P1
calls for, with the B2n2 page policy, gated by `make test-runtime`:

```
pr_stack_init(pr_stack*, size_t usable, pr_policy)   // page-rounded usable + 64 KiB PROT_NONE guard
pr_stack_init_align(pr_stack*, size_t usable, pr_policy, size_t align)  // align 0 -> 16; pow2 in [16, 4096]
pr_stack_init_color(pr_stack*, size_t usable, pr_policy, size_t align, unsigned color)
                                                      // same, top starts color*64 bytes above base (color < 16)
pr_stack_destroy(pr_stack*)
pr_alloc(pr_stack*, size_t n)                         // checked, aligned to pr_align(s), NULL on overflow/full
pr_push(pr_stack*, size_t n)                          // inline: top = p + n  (no check)
pr_save / pr_restore                                  // inline watermark; restore below a growable value abandons it
pr_used / pr_usable / pr_align / pr_has_thp_advice / pr_page_bytes
pr_grow_open(pr_stack*, size_t cap)                   // the one growable value, on top, at the watermark
pr_grow_to(pr_stack*, char *g, size_t len)            // in place: same address, no copy; NULL on refusal
pr_grow_close(pr_stack*, char *g)                     // reclaim the value and its slack
pr_reclaim(pr_stack*)                                 // madvise(MADV_DONTNEED) the whole pages above top
pr_recycle(pr_stack*, pr_recycle_mode)                // TRS: advise the vacated whole pages at the high-water mark
pr_restore_recycle(pr_stack*, char *wm)               // scope exit: restore + reap growable + recycle (LAZY)
pr_recycle_available(mode) / pr_recycle_pending(s)    // build capability / pending span
pr_stacks_init / pr_stacks_add[_color] / pr_stacks_at / pr_stacks_drop / pr_stacks_destroy
                                                      // fixed PR_MAX_STACKS (32) table of stacks
```

The guard catches a single overflow up to `PR_GUARD_BYTES` (64 KiB); a larger
bump skips it. A backend emitting bump pushes must therefore keep any single
push ≤ `PR_GUARD_BYTES`, or check.

### 1c. Guard-gap diagnostics (`runtime/pride_rt.h`, Phase 3 of RUNTIME_PLAN)

Optional, **off until enabled**, and it adds no check to the fast path. When
enabled, a SIGSEGV whose `si_addr` is inside a registered stack's guard gap
prints one line to fd 2 and then restores `SIG_DFL`, so the process dies with
the genuine signal (exit 139) and a core dump still has the fault address:

```
guard-gap fault: stack 'ds-test#1' at +1 bytes past end (65535 inside the 65536-byte guard), used 4096 of 1048576 bytes
```

```
pr_fault_diag_enable(name)          // SIGSEGV SA_SIGINFO|SA_ONSTACK + 64 KiB alt stack (per-thread install)
pr_fault_diag_thread_install()      // alt stack only, for other threads
pr_fault_diag_disable()             // back to SIG_DFL
pr_fault_diag_enabled()
pr_fault_locate(addr, &report)      // pure, lock-free classify against the live registry
pr_fault_report_text(&report, buf, cap)   // signal-safe integer formatter (no stdio)
```

The registry is a fixed `PR_FAULT_SLOTS` (64) array; `pr_stack_init` claims a
slot with one CAS and `pr_stack_destroy` releases it. A full registry degrades
silently (the stack still traps, it just is not named). The handler allocates
nothing and takes no lock: it reads the registry with relaxed loads, formats
into a stack buffer and `write(2)`s it. `report.used` is a diagnostic snapshot
of `owner->top` at fault time, not a synchronised read (the owner must be
quiescent when destroyed).

## 2. Provided by libc, or by the program itself

`malloc(i64) -> ptr(u8)`, `free(ptr(u8)) -> unit`, `write(i32, ptr(u8), i64) -> i64`
are pre-registered in `air_ir.c3` as `extern declare`. On a hosted target they
resolve to libc. A program can replace any symbol with `#export("name")`
(`tests/air3/prog_fs/fs03_own_runtime.pie` supplies `malloc`, `free`, `memcpy`,
`memset` and `_start`); `air_vlow.c3:1219` drops a declaration when the module
defines the symbol. A freestanding program (`prog_fs/fs01..fs03`) supplies its
own `_start` and needs none of the above.

`llvm.*` names are LLVM intrinsics (`air_low.c3:4067` `Low.intrinsic`;
`llvm.{s,u}{add,sub}.sat.iN` from `+|`/`-|`). A non-LLVM consumer must
implement the names it sees.

Traps are an AIR instruction (`ACMD_TRAP` → `llvm.trap()` in the deleted LLVM
printer), not a runtime symbol. The corpus headers pin exit 132 (SIGILL) for
them (`ef08`, `sl02`); whatever the backend emits (`ud2`, `__builtin_trap`,
`raise(SIGILL)`) must give that.

## 3. Library bindings in `runtime/` (formerly owed by the rebuilt backend)

Both `#extern` symbol lists below are now implemented in `runtime/`:

- `stdlib/pride/effects.pie` (25): the four fiber symbols
  (`__pride_fiber_{spawn,resume,yield,release}`) in `runtime/pride_fiber.c`,
  and the other 21 in `runtime/pride_hose.c` — `__pride_push_handler`,
  `__pride_pop_handler`, `__pride_complete`, `__pride_perform`,
  `__pride_resume`, `__pride_get_arm_arg`, `__pride_prompt_install`,
  `__pride_prompt_unwind`, `__pride_is_in_scope`, `__pride_scoped_yield_in`,
  `__pride_scoped_yield_out`, `__pride_split_cont`, `__pride_fuse_cont`,
  `__pride_dynamic_wind_{push,pop,enter,exit}`, `__pride_local_bind`,
  `__pride_local_get`, `__pride_evidence_push`, `__pride_evidence_pop`,
  `__pride_perform_evidence` (plus `__pride_resume_evidence`, which the engine
  exports but `effects.pie` does not bind). The snapshot engine is x86-64-only;
  `pr_hose_effects_supported()` reports 1 there and the other ops panic.
- `stdlib/sys/mem_ops.pie` (12) in `runtime/pride_memops.c`:
  `__pride_read_unaligned_i{16,32,64}`, `__pride_write_unaligned_i{16,32,64}`,
  `__pride_f32_{to,from}_bits`, `__pride_f64_{to,from}_bits`,
  `__pride_f64_nan`, `__pride_stride_of`.

These are still not emitted by the AIR 3.1 low profile — the lowering emits
`handle`/`perform` directly with the fiber quartet above — so a backend that
only targets emitted `.air` does not need them; a backend that also implements
the HOSE library bindings links `runtime/pride_hose.c` and
`runtime/pride_memops.c`.
- 445 `#extern` libc names across `stdlib/` — libc's, unchanged.

## 4. Verification status

| what | how it is checked here |
|---|---|
| `pride_rt.c` | `make test-runtime` (gcc 12, `-O2 -std=c11 -Wall -Wextra`), `tests/runtime/test_data_stack.c`: checksum, full refusal, guard SIGSEGV, huge pages (`/proc/self/smaps`), fault counts, page rounding, size-overflow refusal, alignment after a mixed push/alloc, failed-init/destroy state, guard shape from `/proc/self/maps` |
| `pride_fiber.c` | same target, `tests/runtime/test_fiber.c`: first-resume argument, finished-fiber idempotence, yield/resume round-trip, nested fibers, 1000-fiber reuse (stack accounting), stack overflow SIGSEGV on the fiber guard, outside-fiber no-ops, the four exported symbols |
| `pride_hose.c` | same target, `tests/runtime/test_hose.c`: prompt install/unwind/scope, dynamic-wind enter/exit order + NULL thunks, local bind/get/unwind, `split_cont`/`fuse_cont`, evidence push/perform/resume, and the snapshot engine end to end — single and repeated `perform`, abortive arm, unhandled-op / resume-outside-arm / bad-arm-arg panics (forked children assert SIGABRT) |
| `pride_memops.c` | same target, `tests/runtime/test_memops.c`: unaligned i16/i32/i64 at every offset 1..5, little-endian byte order, f32/f64 bit round-trips against IEEE-754 patterns, canonical quiet NaN, `stride_of` |
| the emitter's declarations | `air_low.c3:6949-6950` `rt_decl`; compiled, not yet linked into a running AIR program (no backend in the tree) |
| `__pride_fiber_*` in emitted `.air` | **measured** with a real `pfrontc` (`make c3c && make pfrontc`): `tests/air3/fiber_abi.sh` re-emits `ef01..ef08` and checks the exact set of `extern declare __pride_fiber_*` lines — 7 fixtures declare all four, `ef02_return_arm` (tail-only) declares none. Wired into `tests/air3/gate.sh` (`fiber: fiber-abi: pass=8 fail=0`), run by `make test-air3` |
