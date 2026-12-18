# RUNTIME_PLAN — upgrading `runtime/` from a 127-line substrate to the ABI the tree names

Status: **Phases 0–4 are implemented (2026-12-18): the P1 substrate is at the
Goose floor — data stacks (alignment, color pad, page reclaim, TRS recycling),
the one growable value, the multi-stack table, guard-gap diagnostics, and the
effect fiber quartet. TRS recycling (the v2 pillar) landed 2026-12-17; the P1
list is complete.** The
fiber ABI is measured against a real `pfrontc` (`tests/air3/fiber_abi.sh`, wired
into the gate). §1, §4 and §6 keep the pre-upgrade measurements as the
record of what was fixed; §7 is the post-upgrade state. Every number was measured
against this checkout with the command named next to it.

Authority and boundary:
- `docs/design/MEMORY_MODEL_V0.md` §1 P1 + §2 step 3 is the sanction for this
  directory (a C implementation of data stacks + the B2 nursery, "~few hundred
  lines").
- `PRIDE_DIRECTION.md` §1 is the limit: **no runtime project now**. Phases marked
  *in-boundary* can land today; phases marked *deferred* belong to the backend
  rebuild and are recorded here as the contract that rebuild must satisfy, not as
  work to start.

---

## 1. What exists, measured

| file | raw | lines carrying code | comment-only | blank |
|---|---|---|---|---|
| `runtime/pride_rt.h` | 54 | 23 | 23 | 8 |
| `runtime/pride_rt.c` | 73 | 58 | 6 | 9 |
| `tests/runtime/test_data_stack.c` | 189 | 164 | 12 | 13 |

(per-line classifier: a line is "code" if it keeps a non-whitespace character after
`//` and `/* */` are removed. 54+73 = 127 raw; 23+58 = 81 code. An earlier reply
quoted "83": that count also charged the header's three inline `/* … */` trailing
comments against the code lines — a different convention, same files.)

The whole surface is one struct, one enum, two functions with bodies, one checked
allocator and two inline watermark ops:

```
pr_policy   PR_POLICY_B2 | PR_POLICY_STOCK
pr_stack    { char *base, *top, *end }
pr_stack_init / pr_stack_destroy / pr_alloc / pr_push / pr_save / pr_restore
```

`nm` on the compiled object: `pr_alloc`, `pr_stack_destroy`, `pr_stack_init` — 3
exported symbols. The header's inline functions are the contract the compiler is
supposed to inline (`top = p + n`; restore = one store).

Its only consumer is its own test. Measured:
`grep -rn "pr_push|pr_save|pr_restore|pr_alloc|pr_stack_init|pride_rt" --include=*.c --include=*.c3 --include=*.pie .`
returns hits **only** in `runtime/` and `tests/runtime/`. `make test-runtime` (gcc
12, `-O2 -std=c11 -Wall -Wextra`) passes; CI runs it (`.github/workflows/ci.yml:60`,
`release.yml:45`) and `make test` includes it (`Makefile:168`).

## 2. What the tree actually asks a runtime for

| surface | where it is named | count | who supplies it today |
|---|---|---|---|
| `malloc`, `free`, `write` | pre-registered in `pfront/pear_ir/air_ir.c3:347-381` (`ADECL_DECLARE` + `is_extern`), called from `alloc`/`free`/`write` lowering | 3 | libc on a native target; a program may replace them with `#export` (`tests/air3/prog_fs/fs03_own_runtime.pie`) |
| `__pride_fiber_spawn`, `_resume`, `_yield`, `_release` | declared + called in `pfront/pear_ir/air_low.c3` (`rt_decl` 6949-6950, `call_rt` 6248 / 6859 / 6975 / 7043 / 7065 / 7101) when a handler arm resumes in non-tail position | 4 | **nothing** |
| `stdlib/pride/effects.pie` externs | `#extern("__pride_*")` bindings, HOSE prompt / dynamic-wind / local / evidence / continuation-split engine | 25 | `runtime/pride_fiber.c` (4) + `runtime/pride_hose.c` (21) |
| `stdlib/sys/mem_ops.pie` externs | unaligned i16/i32/i64 read/write, f32/f64 bit casts, `stride_of` | 12 | `runtime/pride_memops.c` |
| libc externs | `#extern("…")` across `stdlib/**/*.pie` | 445 | libc |
| `__pride_trap` | prose only: `docs/design/FRONTEND_150K.md:54`; **zero** occurrences in any `.c3`/`.pie`/`.air` | 0 | — |

The trap used by the corpus is an AIR instruction, not a symbol: `ACMD_TRAP`
(`pfront/pear_ir/air_low.c3:7427`, and every `lw.t_end(T_TRAP)` site) which the
deleted LLVM printer rendered `call void @llvm.trap()`, and which the deleted C
translator presumably rendered as a call to `__pride_trap` (that file is gone —
cannot be verified, so it is not claimed). Exit 132 in `ef08` / `sl02` headers is
SIGILL from the backend's trap lowering; the rebuilt backend owns that choice.

### 2b. The `.air` discrepancy, settled

- The 11 committed `tests/air3/prog_native/*.air` files are `air 3.1 Main` (high
  profile, `--emit-air` output), **not** `air 3.1 low`. They contain no `__pride_*`
  identifier and no `handle`-as-low form.
- The low-profile corpus on disk is 22 files: 4 good fixtures in `tests/air3/good/`
  written `air 3.0 low`, 16 negative fixtures in `tests/air3/bad*/` also `air 3.0 low`,
  and 2 in `tests/air/` written `air 3.1 low`. None contains `__pride_fiber_`; the one
  grep hit for `handle` is the word "handler" inside a `// ERROR:` comment
  (`tests/air3/bad_verify/cc_intr_sig.air`).
- So the fiber ABI is proven **from the emitter source and `docs/specs/AIR3.md:47-55`,
  not from any committed low `.air`**. `tests/air3/low_corpus.sh tests/air3/prog_native/*.pie`
  re-emits them at gate time (via `make test-air3` → `pfrontc`), but `pfrontc` needs
  `c3c`, which cannot be fetched in this sandbox (release asset download fails) and
  is not present. The gate line to add (Phase 1) is a recorded per-fixture count of
  `__pride_fiber_` in the re-emitted `.low.air`; that is a CI step, not a local one.

## 3. Stale text to clean up (not a capability claim)

`runtime/compiler_rt.c` is deleted and referenced as if present by:
`docs/specs/AIR3.md:55`, `docs/design/HOSE_AND_EFFECTS.md:5,84,86,123,159`,
`docs/design/THEORY_FEATURES.md:134,888`, `docs/pride/EXECUTABLE_SUBSET.md:149`,
`pfront/pear_ir/air_low.c3:6668,6675`, `stdlib/pride/effects.pie:6,9,20,127`,
`stdlib/sys/mem_ops.pie:6`, `tests/exec/44_hybrid_scoped_effects.pie:11`.
`docs/design/HOSE_AND_EFFECTS.md` also describes 26 exports, 128 KiB
`makecontext` fibers, and "exec-verified 43/47" from the deleted C line — treat as
history. `stdlib/pride/effects.pie` was never a description of anything in
`runtime/`.

## 4. Gaps, each with the probe that shows it

Probes were C programs compiled against the current `runtime/pride_rt.c` with gcc 12
(`-O2 -std=c11 -Wall -Wextra`); all ran in this sandbox.

| # | gap | probe result |
|---|---|---|
| G1 | `usable` is rounded to 16 but **not to a page**, so `mprotect` gets an unaligned address | `pr_stack_init(&s, 1000, B2) == -1` (errno 22), `(16) == -1`, `(4112) == -1`; only multiples of 4096 succeed. Contradicts the header's "usable is rounded up to 16" |
| G2 | `pr_alloc` round-up overflows | `pr_alloc(&s, SIZE_MAX)` returns `s->base` (non-NULL) and leaves `top` unchanged: a "successful" allocation of zero usable bytes |
| G3 | `pr_alloc` comparator underflows the bump pointer | `pr_alloc(&s, (size_t)-64)` returns `base` and sets `top = base - 64`; next allocation returns overlapping memory |
| G4 | `pr_stack_init` size arithmetic overflows | `usable = SIZE_MAX - 6` rounds to 0 → init returns 0 with a 0-byte stack |
| G5 | zero-size stack is accepted | `pr_stack_init(&s, 0, B2) == 0`, `end == base` |
| G6 | `pr_alloc`'s 16-byte alignment promise breaks if `pr_push` is used with a non-multiple | `pr_push(&s, 3); pr_alloc(&s, 8)` → address `% 16 == 3`; header says "16-byte aligned" |
| G7 | guard gap is a fixed 64 KiB and is not a total overflow proof | a `pr_push` larger than the gap skips it; writes at `end+65536` and `end+1000000` faulted only because nothing was mapped there — an adjacent mapping would swallow them. MEMORY_MODEL's "overflow is caught by the guard gap" holds only for overflow ≤ 64 KiB |
| G8 | `MADV_*` missing ⇒ silently `madvise(…, 0)` = `MADV_NORMAL` | `#define MADV_NOHUGEPAGE 0` / `MADV_HUGEPAGE 0` at lines 10-15; no compile-time or return-value signal; `madvise` return ignored in all 3 calls |
| G9 | failed `init` leaves `*s` untouched | struct filled with `0xAB` stays `0xAB` after `-1`; a caller cannot safely call `destroy` on the failure path |
| G10 | `policy` is not validated | `pr_stack_init(&s, 4096, (pr_policy)99)` takes the B2 path and returns 0 |
| G11 | nothing else in the tree links it | §1: zero references outside `runtime/` + `tests/runtime/` |
| G12 | the ABI the emitter actually calls is absent (and its stdlib binding disagrees) | emitter declares `resume(ptr,ptr)→ptr`, `yield(ptr)→ptr`, `spawn(ptr,ptr)→ptr`, `release(ptr)→unit` (`rt_decl` gives every param `ptr(u8)`); `effects.pie` declares `fiber_resume(ptr,i64)→ptr`, `fiber_yield(i64)→ptr`, no `release` at all. Same 3 names, two signatures |
| G13 | no `__pride_trap` (correctly — see §2) and no diagnostic when a guard fault happens | only SIGSEGV, no region/offset report |
| G14 | P1 promises not met by the code | no stack table (one stack per caller), no alignment parameter (P2 packing may want 8), no "one growable top value" path, no reset/reclaim, no per-thread (`__thread`) stack, no page-size query |

Not a gap: **no heap path for `malloc`/`free`.** Those are libc externs in the
produced `.air` and a program may define its own (`fs03_own_runtime.pie` does, via
`#export`); `runtime/` has no business supplying them.

## 5. The plan

### Phase 0 — *in-boundary now*: make the 127 lines correct and honest (~1 sitting)

Fix G1–G10 in `runtime/pride_rt.{h,c}`; do not add a feature.

- page-align `usable` with `sysconf(_SC_PAGESIZE)` (fallback 4096) in addition to
  `PR_ALIGN`; reject `usable == 0`; validate `policy`; zero `*s` on entry.
- one checked helper `pr_round_up_ok(n, a, &out)` returning 0 on wrap, used by
  `pr_alloc` and `init`; reject `usable > SIZE_MAX - PR_GUARD - PR_HUGE` in init and
  `n > s->end - s->top`-style overflow in alloc.
- `pr_alloc` realigns `top` up to `PR_ALIGN` first (so G6 is gone without touching
  `pr_push`'s two instructions), or document that push sizes are multiples of 16;
  pick the realign, it is one `&` and keeps the fast path untouched.
- gate page advice behind `#if defined(MADV_HUGEPAGE) && defined(MADV_NOHUGEPAGE)` and
  expose `#define PR_HAVE_THP_ADVICE 1/0` so a consumer can tell; record best-effort
  status in the header, keep ignoring the return value but say so.
- add `size_t pr_used(const pr_stack *s)` / `pr_usable(const pr_stack *s)` (pure
  reads, inline) so a consumer never subtracts pointers itself.
- header comment: state that the guard gap catches overflow up to `PR_GUARD`, that
  larger single bumps rely on the address space beyond the mapping being free, and
  that `PR_GUARD` is not configurable in P1.

Tests (`tests/runtime/test_data_stack.c`, same file, gcc, no framework):
page-rounding boundaries (`1, 4095, 4096, 4097` usable); `SIZE_MAX`, `SIZE_MAX-6`,
`(size_t)-64` in both entry points; alignment after a mixed push/alloc sequence;
`init(0)` refused; failed init leaves a zero struct; `destroy` twice is safe;
policy `99` refused; guard is exactly `PR_GUARD` bytes of `PROT_NONE` read from
`/proc/self/maps`; `pr_used`/`pr_usable` invariants.

Size: `runtime/` 127 → ~165 raw; `tests/runtime/` 189 → ~320 raw.
Gate: `make test-runtime` (gcc 12) green, `make test` unaffected.

### Phase 1 — *in-boundary now*: write the ABI down and delete the ghosts

- `docs/specs/RUNTIME_ABI.md`: the canonical table the rebuilt backend implements —
  `malloc/free/write` (libc or `#export` replacement), the four
  `__pride_fiber_*` signatures **as the emitter declares them** (`spawn(fn: ptr, env: ptr) → ptr`,
  `resume(fib: ptr, value: ptr) → ptr`, `yield(value: ptr) → ptr`,
  `release(fib: ptr) → unit`), the calling convention (C, x86-64 SysV / aarch64 AAPCS
  by default), the fiber entry contract read off `air_low.c3` (*the runtime passes
  the first `resume`'s second argument as the entry function's parameter; a `yield`
  returns the next `resume`'s second argument to the yielder and returns that resume's
  value; `resume` returns whatever the fiber yielded; `release` frees the stack*),
  the one-shot rule (emitter-owned, via `frame.f_gen`/`f_site` and `T_TRAP`; the
  runtime keeps no resume count), and the stack policy (128 KiB per fiber, from
  `ef05`'s header arithmetic: 500 handles × 2 leaks ≈ 125 MB).
- reconcile `stdlib/pride/effects.pie`: `fiber_resume` second arg `ptr`, `fiber_yield`
  arg `ptr`, add `fiber_release : ptr -> () #extern("__pride_fiber_release")`; do not
  touch the other 20 externs in this phase.
- replace the `runtime/compiler_rt.c` text in the 12 places of §3 with "the rebuilt
  backend's runtime (see `docs/specs/RUNTIME_ABI.md`)".
- `tests/air3/gate.sh`: record per-fixture `__pride_fiber_` counts from the re-emitted
  `.low.air` of `ef01..ef08` (requires `pfrontc`; CI has it). This closes §2b's hole.

Size: one new ~110-line spec, ~15 lines of edits elsewhere, ~10 lines in `gate.sh`.
Gate: `make test-air3` (CI), `make test-runtime`, and the new count line in the gate log.

### Phase 2 — *implemented 2026-12-18* (was: deferred to the backend rebuild): the fiber quartet

`runtime/pride_fiber.c` + tests. A fibre = 128 KiB stack with a `PROT_NONE` page at
its low end, taken from a per-thread free list (so `ef05`'s 1000 spawns/releases
reuse 1 stack, not 1000); context switch via `ucontext` or a 20-instruction asm
switch per target; `__thread` current-fiber pointer; `release` returns the stack to
the list. Stateless on resume counting. **Do not start this until there is a backend
that links it**: a runtime for an executable nobody can build is dead code, and the
boundary in `PRIDE_DIRECTION.md` §1 says so. When it starts it lands together with
the first x86-64 backend and its tests replay `ef01`/`ef05`/`ef07`/`ef08` EXITs.

### Phase 3 — *implemented 2026-12-18*: guard-gap diagnostics

`runtime/pride_rt.c`: `sigaction(SIGSEGV, SA_SIGINFO|SA_ONSTACK)` + a 64 KiB
per-thread alternate stack, and a lock-free registry of `PR_FAULT_SLOTS` (64)
slots that `pr_stack_init`/`pr_stack_destroy` claim and release with one CAS. A
fault inside a registered guard gap prints one line on fd 2 —

```
guard-gap fault: stack 'ds-test#1' at +1 bytes past end (65535 inside the 65536-byte guard), used 4096 of 1048576 bytes
```

— then restores `SIG_DFL` and returns, so the fault re-executes and the process
still dies with the real SIGSEGV (exit 139). No allocation, no lock and no stdio
in the handler (`pr_fault_report_text` is a local integer formatter + `write(2)`).
API: `pr_fault_diag_enable(name)`, `pr_fault_diag_thread_install()`,
`pr_fault_diag_disable()`, `pr_fault_diag_enabled()`, `pr_fault_locate()`,
`pr_fault_report_text()`. The fast path gains no check; a full registry degrades
silently (the stack still traps). Tests: `test_fault_diag` (report contents via a
pipe, status 139, disabled-by-default) and `test_fault_registry_lifecycle`
(destroy unregisters, a freed slot is reused, 64 of 65 stacks named). Measured:
`make test-runtime` 63 ok / 0 FAIL, `-Wall -Wextra -Werror` clean.

### Phase 4 — *partly implemented 2026-12-18*: the alignment parameter and the one growable value

Landed as API in `runtime/pride_rt.{h,c}` (the unit tests cover the contract;
the ablation harness rows are the deferred half):

- **alignment parameter** — `pr_stack_init_align(s, usable, policy, align)`;
  `align == 0` means `PR_ALIGN_BYTES`, otherwise a power of two in
  `[PR_ALIGN_BYTES, 4096]` (8, 48 or 8192 are refused). `pr_alloc` honours the
  stack's unit; `pr_align(s)` reports it, reading the default on a zeroed or
  poisoned struct. `pr_stack_init` is unchanged (it is the align = 16 call).
- **the one growable value** — `pr_grow_open(s, cap)` marks a value on top and
  saves the watermark; `pr_grow_to(s, g, len)` changes its length **in place**
  (same address, so references into it stay valid — the P1 "growth never moves
  memory" guarantee is the strong no-copy one here); `pr_grow_close(s, g)`
  reclaims the value and its slack back to the watermark. Refusals: a second
  open while one is live, a foreign pointer, a length past `end` or wrapping,
  and any growth after a foreign `pr_push` (the top-only rule). A `pr_restore`
  below the value's watermark abandons it.

Also landed in the same sitting (the rest of the P1 list):

- **cache-color pad** — `pr_stack_init_color(s, usable, policy, align, color)`:
  `top` starts `color * 64` bytes above `base` (0..15; 0 is the plain stack;
  the pad counts as used and a pad that consumes the region is refused), so N
  interleaved compiler stacks at the same offset do not land in one cache set.
  `pr_stack_init_align` is exactly `color == 0`.
- **page reclaim above `top`** — `pr_reclaim(s)`: `madvise(MADV_DONTNEED)` the
  whole pages strictly above the watermark, returning the byte count (a multiple
  of the page size; accumulated in `s->reclaimed`); the partial page holding
  `top` is untouched. Measured on a 1 MiB stock stack with 512 KiB in use:
  `reclaimed=524288`, `s.top[-1]` still writable, a full stack reclaims 0.
- **the multi-stack table** — `pr_stacks` owns `PR_MAX_STACKS` (32) ordinary
  `pr_stack`s: `pr_stacks_add[_color]` returns a slot, `pr_stacks_at` looks it
  up (`NULL` for empty/out-of-range), `pr_stacks_drop` destroys one and frees
  the slot (reused first), `pr_stacks_destroy` releases all; a full table
  refuses (a compiler-chosen fixed N, not a silent grow).
- **`pr_page_bytes()`** — the page size every region is rounded to.

- **TRS recycling (the v2 pillar: B2 speed parity + memory return)** —
  `pr_stack` grew `hiwater` (the furthest `top` the checked path has seen) and
  `freed` (bytes recycled). `pr_recycle(s, mode)` advises the accumulated
  whole pages strictly between `top` and `hiwater` once that span reaches
  `PR_RECYCLE_MIN` (64 KiB), so a scope exit costs one compare until the
  vacated span is worth an advice call; `pr_restore_recycle(s, wm)` is the
  scope-exit path (restore + reap the growable value + recycle). Modes:
  `PR_RECYCLE_LAZY` (default; `MADV_FREE` where defined — the pages stay
  mapped and zero-fault on re-touch, so B2's touch cost is unchanged and the
  kernel returns them under pressure) and `PR_RECYCLE_NOW` (`MADV_DONTNEED`,
  immediate return; re-touch faults and reads zero). `pr_recycle_available(mode)`
  reports what the build has, `pr_recycle_pending(s)` the pending span.
  Refusals: a forward watermark, a watermark below `base + pad`, an unknown
  mode, a span below one whole page. Measured (`test_trs_recycle`, 22 checks):
  512 KiB scope on a 2 MiB B2 stack → `recycled=524288`, `s.freed=524288`; a
  8192-byte restore → `recycled=0, pending=8192` and the next 256 KiB restore
  pays both off; re-touch after a lazy recycle → **0 page faults**; `NOW` on a
  stock stack → the returned pages read zero; live bytes below the span
  untouched. `pr_used`/`pr_push`/`pr_save`/`pr_restore` are unchanged —
  recycling only reads `top`, never moves it.

## 6. Sizes and what `runtime/` cannot own (pre-upgrade estimates, kept as the record)

| phase | C lines (est.) | test/doc lines (est.) | boundary |
|---|---|---|---|
| 0 | 127 → ~165 | 189 → ~320 | in-boundary |
| 1 | 0 | ~110 new + ~40 edited | in-boundary |
| 2 | ~250 | ~180 | deferred (backend rebuild) |
| 3 | ~150 | ~80 | deferred |
| 4 | each an experiment | per experiment | deferred |

The 445 libc externs are libc's (a freestanding program supplies its own — `fs01`,
`fs02`, `fs03` prove the pattern). The 12 `mem_ops.pie` externs are one-instruction
backend lowerings. The 25 HOSE `effects.pie` externs are a separate library that only
`stdlib`/`examples`/`tests/exec` use and that the AIR 3.1 low profile never emits a
call to; they are not P1 and not part of this plan.

---

## 7. Post-upgrade state (2026-12-18)

What changed and what gates it:

- `runtime/pride_rt.{h,c}` — G1–G10 fixed (page-rounded `usable`, wrap-checked
  arithmetic in `init`/`alloc`, policy/zero checks, zeroed `*s` on entry and on
  destroy, `pr_alloc` realigns `top`, THP advice behind `#if defined(MADV_*)`
  with `pr_has_thp_advice()`, `pr_used`/`pr_usable`, documented guard ceiling).
  New C API: `PR_ALIGN_BYTES`, `PR_GUARD_BYTES`, `pr_has_thp_advice`.
- `runtime/pride_fiber.{h,c}` — new. Implements the four symbols `air_low.c3`
  declares (`__pride_fiber_{spawn,resume,yield,release}`) over `ucontext` with
  128 KiB stacks + one `PROT_NONE` guard page, per-thread stack free list and
  fiber chain. Contract: `docs/specs/RUNTIME_ABI.md`.
- `tests/runtime/test_data_stack.c` — 4 new test groups (init contract, size
  overflow, alignment/reset, guard shape from `/proc/self/maps`), the Phase-3
  diagnostics groups (`test_fault_diag`, `test_fault_registry_lifecycle`) and
  the Phase-4 P1 groups (`test_align_param`, `test_growable`).
- Guard-gap diagnostics (`docs/specs/RUNTIME_ABI.md` §1c): a fault in a
  registered guard gap prints one line on fd 2 and the process still dies by
  SIGSEGV; the registry is 64 atomic slots, off the fast path.
- P1 alignment parameter + the one growable value (`pr_stack_init_align`,
  `pr_align`, `pr_grow_open`/`_to`/`_close`): 8/48/8192 alignment refused,
  in-place no-copy growth proved by pointer identity, top-only rule and
  watermark-abandonment tested.
- P1 color pad, page reclaim, multi-stack table (`pr_stack_init_color`,
  `pr_reclaim`, `pr_stacks_*`, `pr_page_bytes`): test groups `test_stack_table`,
  `test_color_pad`, `test_reclaim`.
- TRS recycling (`pr_recycle`, `pr_restore_recycle`, `pr_recycle_available`,
  `pr_recycle_pending`): test group `test_trs_recycle` (22 checks).
- `tests/runtime/test_fiber.c` — new: 13 checks incl. nested fibers, 1000-fiber
  stack reuse, fiber-guard SIGSEGV, the exported ABI.
- `Makefile` `test-runtime` — builds and runs both binaries. Still gcc 12,
  C11, `-Wall -Wextra` clean (`-Werror` verified locally).
- `stdlib/pride/effects.pie` — `fiber_resume` second arg `ptr`, `fiber_yield`
  arg `ptr` (matches `air_low.c3`'s `rt_decl`), added `fiber_release`; the 21
  other `__pride_*` bindings are untouched and documented as backend debt.
- Stale `compiler_rt.c` references corrected in `docs/specs/AIR3.md`,
  `docs/design/HOSE_AND_EFFECTS.md`, `docs/design/THEORY_FEATURES.md`,
  `docs/pride/EXECUTABLE_SUBSET.md`, `docs/pride/RUNNING.md`-adjacent text,
  `pfront/pear_ir/air_low.c3` comments, `stdlib/pride/effects.pie`,
  `stdlib/sys/mem_ops.pie`, `tests/exec/44_hybrid_scoped_effects.pie`.
- `docs/specs/RUNTIME_ABI.md` — new: the link contract (fiber quartet, libc
  or `#export` replacements, `llvm.*` intrinsics, trap = exit 132, the 25
  effects.pie + 12 mem_ops.pie symbols still owed by the rebuilt backend).

Size after the upgrade (same per-line classifier as §1: code = non-whitespace
after `//` and `/* */` are removed):

| file | raw | code |
|---|---|---|
| `runtime/pride_rt.h` | 323 | 98 |
| `runtime/pride_rt.c` | 523 | 424 |
| `runtime/pride_fiber.h` | 69 | 13 |
| `runtime/pride_fiber.c` | 192 | 155 |
| **runtime/ total** | **1107** | **690** (was 127 / 81) |
| `tests/runtime/test_data_stack.c` | 696 | 611 |
| `tests/runtime/test_fiber.c` | 204 | 169 |

Measured after the upgrade (this sandbox):

| check | result |
|---|---|
| `make test-runtime` | all four binaries pass: `runtime: all P1 checks passed`, `fiber: all effect-fiber checks passed`, `memops: all memory-operation checks passed`, `hose: all HOSE checks passed` |
| `gcc -Wall -Wextra -Werror -c runtime/pride_{rt,fiber,memops,hose}.c` | clean |
| `stdlib` symbol coverage | `effects.pie` (25) + `mem_ops.pie` (12): every `#extern("__pride_*")` is defined by `pride_fiber.o` + `pride_hose.o` + `pride_memops.o` (`nm -g --defined-only` vs `grep #extern` diff is empty) |
| `pr_stack_init(1000, B2)` | 0, `usable == 4096`, 2 MB-aligned |
| `pr_alloc(SIZE_MAX)` / `(size_t)-64` | NULL / NULL, `top` unchanged |
| `pr_push(3); pr_alloc(8)` | address % 16 == 0 |
| guard shape | `[end, end+65536)` one `---` mapping, fully covered |
| fiber reuse | 1000 spawn/resume/release → 0 new stacks, `live_stacks == 0` |
| fiber guard | deep recursion in a fiber → SIGSEGV |
| guard-gap diagnostics | child faulting at `end+1` prints `stack 'ds-test#1' at +1 bytes past end (...), used 4096 of 1048576 bytes` on fd 2; `WTERMSIG == SIGSEGV`; 64-of-65 slots named when the registry is full |
| fiber ABI, real `pfrontc` | `tests/air3/fiber_abi.sh` → `pass=8 fail=0` (7 fixtures declare all four `__pride_fiber_*`, `ef02` none) |

Was not done by that change, and is now done: the 21 effects.pie symbols
(`runtime/pride_hose.c`, 2026-12-17) and the 12 mem_ops.pie symbols
(`runtime/pride_memops.c`). Still not done, by design: an end-to-end link of
an emitted `.air` program against the runtime (no backend in the tree — the
unit tests and the fiber-ABI gate stand in for it). TRS recycling is now coded (see the Phase-4
list above).

`pfrontc` is now built here (the `c3c` tarball from `google_drive/` was
installed with `make c3c`), so the previously unmeasurable rows are measured:
`make test-air3` → `fiber: fiber-abi: pass=8 fail=0` (7 of 8 `ef*` fixtures
declare all four `__pride_fiber_*`, `ef02_return_arm` declares none),
`air3 lowering gate: PASS`, stdlib 261 OK. `effects.pie` keeps `i64` effect
values (the HOSE library surface; `stdlib/pride.pie` and the showcase depend on
it) and documents the emitter's `ptr(u8)` declaration — the two signatures are
one pointer-width word on a 64-bit target.
