# ============================================================================
# Makefile — Pride compiler (pfront)
# ============================================================================
# Pride is a self-hostable untyped systems language with classical-sequent-
# calculus (λ̄μμ̃) at its core. This Makefile builds `pfrontc`, the current
# compiler driver. (The previous monolithic `pride` driver that emitted LLVM
# directly is preserved under legacy/pride1/ for archaeology; it is not built
# by default.)
#
# Requirements:
#   c3c 0.8.4     — C3 compiler (https://c3-lang.org)
#                   Auto-fetched to ~/c3bin/c3c by `make c3c` if missing.
#
# Targets:
#   make              build ./pfrontc
#   make c3c          fetch c3c if missing (idempotent)
#   make test         build + run all test suites
#   make clean        remove build outputs + temporary AIR files in tmp/
#   make legacy       build the legacy pride1 compiler under legacy/pride1/
# ============================================================================

C3C       ?= $(if $(wildcard $(HOME)/.cache/c3src/build-llvm23-clang/c3c),$(HOME)/.cache/c3src/build-llvm23-clang/c3c,$(HOME)/c3bin/c3c)
C3C_LIB   ?= $(if $(wildcard $(HOME)/.cache/c3src/src/lib/std),$(HOME)/.cache/c3src/src/lib,$(HOME)/c3lib)
C3C_VER   := v0.8.4
C3C_URL   := https://github.com/c3lang/c3c/releases/download/$(C3C_VER)/c3-linux-static.tar.gz

BINARY    := pfrontc

# C3 0.8.4 and PEAR2 load LLVM/LLD dynamically in the reproducible setup.
C3_RUNTIME_ENV = PATH="$(LLVM23_BIN):$(LLVM23_DIR)/../llvm-runtime-lld-linux-x64/bin:$$PATH" LD_LIBRARY_PATH="$(LLVM23_LIBDIR)$${LD_LIBRARY_PATH:+:$$LD_LIBRARY_PATH}"

# PEAR backend links against the LLVM-C API.
#
# Use LLVM **23**. v0.8.4 replaced `default<O2>` with a hand-written pass
# pipeline whose attribute enum values are LLVM-23 numbering; against LLVM 19
# the compiler links fine but every -O1/-O2 build dies inside
# InstCombinePass::run -> CallBase::getArgOperandWithAttribute ("out of bounds
# memory access") — i.e. optimisation is broken in a way that looks like a code
# bug. Verified both ways: see legacy/A2A/from_agent3.md report #3.
#
# If only LLVM 19 is installed, overriding works, but expect -O1/-O2 to crash:
#     make LLVM_LIB=LLVM-19
LLVM23_DIR  ?= $(if $(wildcard $(HOME)/.cache/llvm23/node_modules/llvm-runtime-clang-linux-x64/lib/libLLVM.so.23.1),$(HOME)/.cache/llvm23/node_modules/llvm-runtime-clang-linux-x64,$(HOME)/.cache/llvm23)
LLVM23_LIBDIR ?= $(if $(wildcard $(LLVM23_DIR)/lib/libLLVM-23.so),$(LLVM23_DIR)/lib,$(LLVM23_DIR))
ifeq ($(wildcard $(LLVM23_LIBDIR)/libLLVM-23.so),)
LLVM_LIBDIR ?= /usr/lib/x86_64-linux-gnu
LLVM_LIB    ?= LLVM-19
else
LLVM_LIBDIR ?= $(LLVM23_LIBDIR)
LLVM_LIB    ?= LLVM-23
endif
LDFLAGS     := -L $(LLVM_LIBDIR) -l $(LLVM_LIB)

# ── Sources ──────────────────────────────────────────────────────────────
PFRONT    := $(wildcard pfront/*.c3)
# ── the AIR boundary ────────────────────────────────────────────────────────
# The AIR layer is cut in two, and the two halves may not import each other:
#
#   AIR_EMIT  what PRODUCES an AirModule: the front end's lowerings, the pass
#             driver, and the printer. `pfrontc` links exactly this half plus
#             PFRONT/THEORY, so the compiler never contains a backend.
#   AIR_USE   what READS an AirModule: the text reader, the verifier, the facts
#             table, the LLVM text printer, the linter. `pear2c` and `airtool`
#             link this half.
#   AIR_CORE  the shared floor: IR types, text helpers, utilities. Both sides.
#   AIR_MID   reads a module, rewrites it, writes it back. Only the tools link it.
#
# Files used to be swept in with a wildcard, which is how `pfrontc` came to
# contain air_ll (a 68 KB LLVM IR printer it can never call) and how a new file
# silently landed on whichever side happened to build it. Every file is now
# named on exactly one side, and tests/air/boundary.sh fails the build when a
# module on one side imports a module on the other.
AIR_CORE  := pfront/pear_ir/air_ir.c3 pfront/pear_ir/air_text.c3 pfront/pear_ir/air_util.c3
AIR_EMIT  := pfront/pear_ir/air_low.c3 pfront/pear_ir/air_lower.c3 pfront/pear_ir/air_emit.c3 \
             pfront/pear_ir/air_scope.c3 pfront/pear_ir/air_types.c3 pfront/pear_ir/air_audit.c3 \
             pfront/pear_ir/air_fold.c3 pfront/pear_ir/air_write.c3 pfront/pear_ir/air.c3
AIR_USE   := pfront/pear_ir/air_read.c3 pfront/pear_ir/air_verify.c3 \
             pfront/pear_ir/air_lint.c3 pfront/pear_ir/air_ll.c3 pfront/pear_ir/air_c3.c3 \
             pfront/pear_ir/air_c.c3
# MID is neither side: it reads a module, rewrites it, and writes it back, so it
# needs both. It splits into three kinds, and the difference matters:
#
#   air_facts    analysis that WRITES facts into the module (memory_readonly,
#                no_capture); every emitter reads them, so `pfrontc` links it.
#   air_pass     the pass driver: reads AIR, rewrites AIR. Tools only today.
#   air_roundtrip the write/read fidelity check. It lowers a program before it has
#                anything to round-trip, so it needed the emitter AND the reader --
#                which is why it left `pfrontc` entirely. `--air-roundtrip` is now
#                `airtool roundtrip`.
#
# Adding a pass to the compiler (`pfrontc --opt=`) means putting air_pass in
# PFRONT_SRC deliberately. That is the point of the list being explicit.
AIR_MID   := pfront/pear_ir/air_pass.c3 pfront/pear_ir/air_facts.c3 \
             pfront/pear_ir/air_roundtrip.c3
PEAR_IR   := $(AIR_CORE) $(AIR_EMIT) $(AIR_MID) $(AIR_USE)
# The theory layer is core: its modules (theory_*.c3) live directly in pfront/
# and are picked up by PFRONT's wildcard. There is no separate theory source
# list any more -- TheoryPipeline is wired in pfront_main.c3 like any other
# front-end stage.
# The union of both sides. Only the harness builds want this: they exercise the
# emitter and the consumer in one process on purpose. The two shipped binaries do
# NOT use it -- pfrontc is PFRONT_SRC, pear2c is PEAR2_SRC, and that difference is
# the boundary.
SOURCES   := $(PFRONT) $(PEAR_IR) $(THEORY)

# The slice of pfront that reads AIR text: what a backend (pear1c, airtool) links.
AIR_READ_CORE := pfront/pfront_core.c3 pfront/pear_ir/air_ir.c3 pfront/pear_ir/air_text.c3 \
             pfront/pear_ir/air_read.c3 pfront/pear_ir/air_facts.c3

# ── Top-level targets ───────────────────────────────────────────────────
.PHONY: test-modules all c3c air-boundary air-pass lint-pride probe-pear2 test-pear2-corpus probe-pear2-corpus test-pear2-stdlib test test-pfront test-conform test-exec test-pear test-pear2 test-pear2-exec check-pear2 test-harness test-experiments test-subtype test-type-store test-llvm-attrs test-air-contracts test-air test-air3 test-lowering airtool pear2c lairc check-lair test-lair legacy-pear test-legacy clean legacy \
        runtime air-everything

all: $(BINARY)

# pfrontc ends at .air: no LLVM, no backend. Native code is pear1c (legacy/pear1) or PEAR 2.
# The compiler proper: front end + theory + the AIR it EMITS. No verifier, no LLVM
# text printer. `air_roundtrip` is the single consumer-side module it links, and
# only because --air-roundtrip is a self-test of the writer that has to read its
# own output back.
# air_read and air_c are here because pfrontc --emit-c reads back the .low.air it
# just wrote and hands it to air_c -- the same contract the standalone airc obeys,
# so a program that compiles here also compiles from the .air alone.
PFRONT_SRC := $(PFRONT) $(THEORY) $(AIR_CORE) $(AIR_EMIT) pfront/pear_ir/air_facts.c3 \
              pfront/pear_ir/air_read.c3 pfront/pear_ir/air_c.c3
$(BINARY): $(PFRONT_SRC) | c3c
	$(C3_RUNTIME_ENV) $(C3C) compile --stdlib $(C3C_LIB) $(PFRONT_SRC) --max-stack-object-size 262144 -o $(BINARY)

# ── Bootstrap c3c if missing ────────────────────────────────────────────
c3c:
	@set -eu; \
	if [ ! -x "$(C3C)" ] || [ ! -d "$(C3C_LIB)/std" ]; then \
	  echo "==> fetching c3c $(C3C_VER)"; \
	  mkdir -p $$(dirname $(C3C)) $(C3C_LIB) /tmp/c3i; \
	  (cd /tmp/c3i && curl -fsSL $(C3C_URL) -o c3.tgz && tar -xzf c3.tgz) || { echo "failed to download/extract c3c $(C3C_VER)" >&2; exit 1; }; \
	  cp /tmp/c3i/c3/c3c $$(dirname $(C3C))/c3c; \
	  cp /tmp/c3i/c3/c3fmt $$(dirname $(C3C))/cfmt 2>/dev/null || true; \
	  chmod +x $$(dirname $(C3C))/c3c; \
	  rm -rf $(C3C_LIB)/std; \
	  cp -r /tmp/c3i/c3/lib/std $(C3C_LIB)/std; \
	  rm -f $(C3C_LIB)/std/std; \
	  rm -rf /tmp/c3i; \
	fi
	@$(C3C) --version >/dev/null && echo "c3c available: $(C3C)"

# ── Tests ───────────────────────────────────────────────────────────────
test: test-pfront test-conform test-pear test-pear2 test-exec test-modules test-harness test-experiments test-subtype test-type-store test-llvm-attrs test-air-contracts test-air test-air3 test-lowering

# Test the test infrastructure too: missing/crashing compilers must never
# produce a false EXPECT-CLEAN pass.
test-harness: $(BINARY) $(PEAR1)
	python3 -m unittest discover -s tests/harness -p 'test_*.py'

test-pfront: $(BINARY)
	@echo "==> tests/pfront harness self-test"
	bash tests/pfront/selftest.sh
	@echo "==> tests/pfront hardening"
	bash tests/pfront/hardening.sh
	@echo "==> tests/pfront lowering audit"
	bash tests/pfront/audit.sh
	@echo "==> tests/pfront regression"
	bash tests/pfront/run.sh

test-conform: $(BINARY)
	@echo "==> conformance"
	bash conformance/run.sh

# PEAR backend (pfrontc -> .air -> legacy pear1c) smoke tests: scalar recursion, loops,
# if/else, mutable rebinding, indexed byte stores/loads.
test-pear: $(BINARY) $(PEAR1)
	@echo "==> PEAR exec (pfrontc -> .air -> legacy pear1c)"
	bash tests/exec/pear/run.sh

# Execution suite: the only target that runs a COMPILED binary and checks its
# result. Covers the emit configuration matrix (-O0/-O1/-O2/-O3) plus per-case
# stdout/exit-code assertions; known-broken cases are tracked in
# tests/exec/XFAIL.tsv. Override the tier with PEAR_OPT=-O0.
test-modules: $(BINARY)
	@echo "==> module pipeline (multi-file, runtime)"
	bash tests/modules/run.sh

test-exec: $(BINARY) $(PEAR1)
	@echo "==> exec suite (pfrontc -> .air -> pear1c -> native -> run)"
	bash tests/exec/run.sh

# Cross-cutting probes for theory contracts, diagnostics, and module loading.
test-experiments: $(BINARY)
	@echo "==> theory experiments"
	bash legacy/experiments/run.sh

test-subtype: $(BINARY)
	@echo "==> semantic subtype specification"
	./$(BINARY) --subtype-selftest

# Standalone C3 unit uses the same real modules, with only the CLI main removed.
# Exercise record ownership/index/budget safety at the nbe merge boundary.
test-type-store: c3c
	mkdir -p tmp/n3
	$(C3C) compile --stdlib $(C3C_LIB) $(filter-out pfront/pfront_main.c3,$(SOURCES)) tests/harness/type_store_records.c3 --max-stack-object-size 262144 -o tmp/n3/type-store-records
	./tmp/n3/type-store-records

# Check actual LLVM semantic attributes before any optimizer can infer them.
test-llvm-attrs: c3c
	mkdir -p tmp/n3
	$(C3C) compile --stdlib $(C3C_LIB) $(filter-out pfront/pfront_main.c3,$(SOURCES)) legacy/pear1/pear.c3 legacy/pear1/pear_link.c3 tests/harness/llvm_attributes.c3 --max-stack-object-size 262144 $(LDFLAGS) -o tmp/n3/llvm-attributes
	./tmp/n3/llvm-attributes

# Reject stale/forged contracts at the actual AIR boundary.
test-air-contracts: c3c
	mkdir -p tmp/n3
	$(C3C) compile --stdlib $(C3C_LIB) $(filter-out pfront/pfront_main.c3,$(SOURCES)) tests/harness/air_contracts.c3 --max-stack-object-size 262144 -o tmp/n3/air-contracts
	./tmp/n3/air-contracts

# ── Legacy PEAR 1 (AIR text -> LLVM 23 -> native) ───────────────────────
# The old backend, frozen, as its own program reading `.air`. It reads the
# files pfrontc writes; PEAR 2 reads the same files. Links LLVM; pfrontc does not.
PEAR1_SRC := legacy/pear1/pear.c3 legacy/pear1/pear_link.c3 legacy/pear1/pear1c_main.c3
PEAR1     := legacy/pear1/pear1c
legacy-pear: $(PEAR1)
$(PEAR1): $(PEAR1_SRC) $(AIR_READ_CORE) | c3c
	mkdir -p legacy/pear1
	$(C3C) compile --stdlib $(C3C_LIB) $(PEAR1_SRC) $(AIR_READ_CORE) --max-stack-object-size 262144 $(LDFLAGS) -o $(PEAR1)

# AIR 3.1 text tools: `airtool check|fmt|verify FILE.air`. No LLVM, no theory layer:
# only the IR, the text reader/writer and the validity rules.
# The consumer side plus the tools that drive it. `airtool` reads and writes AIR
# text and runs the pass pipeline; it needs both the printer (it can write) and
# the reader (it can read), which is why it links AIR_CORE + AIR_EMIT + AIR_USE.
# `airtool` is the one binary that lives on both sides: it reads AIR, runs passes
# and writes AIR, and `air_roundtrip` lowers a program before it has anything to
# round-trip. What the lowerings need from the front end is exactly pfront_core
# and pfront_lex (they walk a PNode tree), not the parser, the theory layer or
# the driver -- so the tool links those two and stays free of pfront_main.
CONSUMER_SRC := pfront/pfront_core.c3 pfront/pfront_lex.c3 $(AIR_CORE) $(AIR_EMIT) $(AIR_MID) $(AIR_USE) tools/air/airtool.c3
AIRTOOL   := tmp/airtool
airtool: $(AIRTOOL)
$(AIRTOOL): $(CONSUMER_SRC) | c3c
	mkdir -p tmp
	$(C3C) compile --stdlib $(C3C_LIB) $(CONSUMER_SRC) --max-stack-object-size 262144 -o $(AIRTOOL)

# PEAR 2 bootstrap backend. It is a separate executable and links the shared
# AIR reader/verifier plus LLVM 23; it does not link PEAR 1 or pfrontc.
PEAR2_BIN := legacy/pear2/pear2c
PEAR2_SRC := pfront/pfront_core.c3 $(AIR_CORE) $(AIR_USE) pfront/pear_ir/air_facts.c3 legacy/pear2/pear2_types.c3 legacy/pear2/pear2_memory.c3 legacy/pear2/pear2_match.c3 legacy/pear2/pear2_control.c3 legacy/pear2/pear2_calls.c3 legacy/pear2/pear2_letrec.c3 legacy/pear2/pear2_opt.c3 legacy/pear2/pear2_cfg.c3 legacy/pear2/pear2_x64.c3 legacy/pear2/pear2_elf.c3 legacy/pear2/pear2_native.c3 legacy/pear2/pear2c_main.c3
PEAR2_LDFLAGS ?= -L $(LLVM23_LIBDIR) -l LLVM-23
# The npm runtime layout and the apt layout differ: one puts the binaries in
# `bin/` beside `lib/`, the other has `bin/` at the top. Resolving the directory
# that actually contains clang is what makes `make test-pear2` runnable instead of
# passing `PEAR2_CLANG=/clang` and failing with "LLVM clang not found".
LLVM23_BIN ?= $(if $(wildcard $(LLVM23_DIR)/bin/clang),$(LLVM23_DIR)/bin,$(if $(wildcard $(LLVM23_DIR)/llvm-runtime-clang-linux-x64/bin/clang),$(LLVM23_DIR)/llvm-runtime-clang-linux-x64/bin,$(LLVM23_DIR)/bin))
PEAR2_CLANG ?= $(LLVM23_BIN)/clang
pear2c: $(PEAR2_BIN)
	ln -sf $(PEAR2_BIN) pear2c
$(PEAR2_BIN): $(PEAR2_SRC) | c3c
	@test -f "$(LLVM23_LIBDIR)/libLLVM-23.so" || { echo "PEAR2 requires LLVM 23 C API at $(LLVM23_LIBDIR); set LLVM23_DIR"; exit 1; }
	$(C3_RUNTIME_ENV) $(C3C) compile --stdlib $(C3C_LIB) $(PEAR2_SRC) --max-stack-object-size 262144 $(PEAR2_LDFLAGS) -o $(PEAR2_BIN)

PEAR2_OPT_TEST := tmp/pear2-opt-test
PEAR2_OPT_TEST_SRC := pfront/pfront_core.c3 pfront/pear_ir/air_ir.c3 legacy/pear2/pear2_opt.c3 tests/legacy/pear2/opt_test.c3
$(PEAR2_OPT_TEST): $(PEAR2_OPT_TEST_SRC) | c3c
	mkdir -p tmp
	$(C3_RUNTIME_ENV) $(C3C) compile --stdlib $(C3C_LIB) $(PEAR2_OPT_TEST_SRC) --max-stack-object-size 262144 -o $(PEAR2_OPT_TEST)

# ── LAIR driver (docs/legacy/pear2/LAIR.md) ────────────────────────────────────────
# `lairc` is the standalone AIR -> LAIR -> .ll/.bc driver behind a flag. It
# links the AIR reader half plus the LAIR files and NOTHING else: no LLVM, no
# pear2 -- so `make check-lair` survives a machine with only c3c. The .bc step
# is scripts/ll-bc.py (ctypes over libLLVM), mirroring scripts/ll-exe.py.
LAIR_SRC := pfront/pear_ir/air_util.c3 legacy/lair/lair_ir.c3 legacy/lair/lair_lower.c3 \
            legacy/lair/lair_verify.c3 legacy/lair/lair_write.c3 legacy/lair/lair_ll.c3 legacy/lair/lairc_main.c3
LAIRC := legacy/lair/lairc
lairc: $(LAIRC)
	ln -sf $(LAIRC) lairc
$(LAIRC): $(LAIR_SRC) $(AIR_READ_CORE) | c3c
	$(C3C) compile --stdlib $(C3C_LIB) $(AIR_READ_CORE) $(LAIR_SRC) --max-stack-object-size 262144 -o $(LAIRC)

# Parse -> lower -> verify: the slice gate, no LLVM involved.
check-lair: $(LAIRC)
	bash tests/legacy/lair/gate.sh --check

# The same gate plus .ll execution: exit status through ll-exe.py.
test-lair: $(LAIRC)
	bash tests/legacy/lair/gate.sh

test-pear2: $(PEAR2_BIN) $(PEAR2_OPT_TEST)
	$(C3_RUNTIME_ENV) ./$(PEAR2_OPT_TEST)
	$(C3_RUNTIME_ENV) C3C="$(C3C)" LLVM23_BIN="$(LLVM23_BIN)" LLVM23_LIBDIR="$(LLVM23_LIBDIR)" PEAR2_CLANG="$(PEAR2_CLANG)" bash tests/legacy/pear2/run.sh ./$(PEAR2_BIN)
	# The native backend needs no LLVM at all: object, ld, exit status.
	bash tests/legacy/pear2/native.sh ./$(PEAR2_BIN)

test-pear2-exec: $(BINARY) $(PEAR2_BIN) $(PEAR2_OPT_TEST) pear2c
	$(C3_RUNTIME_ENV) ./$(PEAR2_OPT_TEST)
	$(C3_RUNTIME_ENV) LLVM23_BIN="$(LLVM23_BIN)" LLVM23_LIBDIR="$(LLVM23_LIBDIR)" PEAR2_CLANG="$(PEAR2_CLANG)" BACKEND=./pear2c bash tests/exec/run.sh
	$(C3_RUNTIME_ENV) LLVM23_BIN="$(LLVM23_BIN)" LLVM23_LIBDIR="$(LLVM23_LIBDIR)" PEAR2_CLANG="$(PEAR2_CLANG)" BACKEND=./pear2c bash tests/exec/pear/run.sh

# The capability gate: ask the backend, fixture by fixture, which functions it
# can actually lower. --probe runs the real emitter and creates no LLVM context,
# so this answers "can the backend compile this program" without a toolchain at
# run time.
#
# The gate fails when a *positive* fixture stops lowering. A `reject_*` fixture
# that lowers is reported but does not fail the gate: those fixtures are pinned
# in tests/legacy/pear2/run.sh, which also covers the rejects that only fire after
# lowering (ABI and verifier checks), and duplicating that authority here would
# turn this measurement into a second, weaker copy of run.sh.
probe-pear2: $(PEAR2_BIN)
	@log=$$(mktemp); ok=0; refused=0; leak=0; bad=0; \
	for f in tests/legacy/pear2/*.air; do \
	    case "$$f" in \
	        */reject_*|*/unsupported_main.air) expect_refusal=1 ;; \
	        *) expect_refusal=0 ;; \
	    esac; \
	    ./$(PEAR2_BIN) "$$f" --probe >"$$log" 2>&1; rc=$$?; \
	    if [ "$$rc" = 0 ]; then \
	        ok=$$((ok+1)); \
	        if [ "$$expect_refusal" = 1 ]; then leak=$$((leak+1)); echo "NOTE: $$f lowers now (it was a refusal pin; run.sh is authoritative)"; fi; \
	    elif [ "$$rc" = 3 ]; then \
	        refused=$$((refused+1)); \
	        if [ "$$expect_refusal" = 0 ]; then bad=$$((bad+1)); echo "FAIL: $$f does not lower"; cat "$$log"; fi; \
	    else \
	        bad=$$((bad+1)); echo "FAIL: $$f probe exited $$rc (expected 0 or 3)"; cat "$$log"; \
	    fi; \
	done; rm -f "$$log"; \
	echo "probe-pear2: $$ok fixture(s) lower completely, $$refused refused, $$leak refusal pin(s) that now lower, $$bad regression(s)"; \
	[ "$$bad" = 0 ]

# Syntax/type-check PEAR2 and the structural optimizer harness without linking
# LLVM, then run LLVM-independent arithmetic model tests. This does not replace
# executing the optimizer or backend fixtures.
check-pear2: | c3c
	$(C3C) compile -C --no-entry --stdlib $(C3C_LIB) pfront/pfront_core.c3 $(AIR_CORE) $(AIR_USE) pfront/pear_ir/air_facts.c3 legacy/pear2/pear2_types.c3 legacy/pear2/pear2_memory.c3 legacy/pear2/pear2_match.c3 legacy/pear2/pear2_control.c3 legacy/pear2/pear2_calls.c3 legacy/pear2/pear2_letrec.c3 legacy/pear2/pear2_opt.c3 legacy/pear2/pear2_cfg.c3 legacy/pear2/pear2_x64.c3 legacy/pear2/pear2_elf.c3 legacy/pear2/pear2_native.c3 legacy/pear2/pear2c_main.c3 --max-stack-object-size 262144
	$(C3C) compile -C --stdlib $(C3C_LIB) pfront/pfront_core.c3 pfront/pear_ir/air_ir.c3 legacy/pear2/pear2_opt.c3 tests/legacy/pear2/opt_test.c3 --max-stack-object-size 262144
	bash -n tests/legacy/pear2/run.sh
	bash -n tests/legacy/pear2/native.sh
	python3 tests/legacy/pear2/signed_division_model_test.py

# The transpilation targets. Both air_c3 (-> C3) and air_c (-> C) are consumers
# of AIR, so they type-check in the same link as every other consumer
# (CONSUMER_SRC already contains AIR_USE), and their textual contracts are checked
# without a producer:
#   * every tag either handles is a tag air_ll handles too (the consumers may not
#     disagree about what the low profile is);
#   * C3: no emitted template contains `goto`, and the type names printed exist in
#     c3c v0.8.4, the tag pinned above;
#   * C: the emitted prelude declares every __pride_ name the emitter prints.
check-targets: | c3c
	$(C3C) compile -C --no-entry --stdlib $(C3C_LIB) $(CONSUMER_SRC) --max-stack-object-size 262144
	python3 tests/air3/test_c3_target.py
	python3 tests/air3/test_c_target.py
	python3 tests/air3/test_c_target.py --emit-prelude-check

# The C target's OUTPUT is executed, not just inspected: the C text for every
# awkward AIR form, plus the prelude extracted from the emitter's own literals,
# compiled with gcc at -Werror, ASan and UBSan. Needs a C compiler and nothing
# else -- no c3c, no pfrontc, no .air fixture.
test-c-target:
	bash tests/air3/c/run.sh
	bash tests/air3/c/opt/run.sh

# The documents a program is written from, checked by the rules they teach.
# Static only: no compiler, no LLVM, so this runs anywhere.
lint-pride:
	python3 scripts/pride-lint.py --docs docs/pride
	python3 scripts/pride-lint.py --no-compile examples/pride/template.pie

# AIR middle end: the pass driver and its passes (no LLVM, no front end).
air-boundary:
	bash tests/air/boundary.sh

air-pass: $(AIRTOOL)
	bash tests/air/pass.sh

# AIR 3.1 text contract: hand-written good/bad .air, the corpus emitted by pfrontc
# (canonical re-print, validity ledger) and the write->read round trip.
test-air: $(BINARY) $(AIRTOOL)
	@echo "==> AST->AIR dispatch coverage (source only; runs before anything is built)"
	python3 tests/air/test_kind_coverage.py
	python3 tests/air/test_pattern_fail_closed.py
	python3 tests/air/test_write_result.py
	python3 tests/air/test_clause_signature.py
	python3 tests/air/test_shortcircuit_sharing.py
	python3 tests/air/test_decl_cap.py
	python3 tests/air/test_depth_limit.py
	python3 tests/air/test_lambda_param_cap.py
	python3 tests/air/test_variant_name.py
	python3 tests/air/test_type_ann_plumbing.py
	@echo "==> AIR boundary (emit side may not import consume side)"
	bash tests/air/boundary.sh
	@echo "==> AIR 3.1 text contract"
	bash tests/air/run.sh ./$(BINARY) $(AIRTOOL)

# AIR lowering table: one feature per program in tests/lowering, audit + verify + native exit code,
# with the known-failing cases recorded exactly (tests/lowering/KNOWN.tsv).
# AIR 3.0 low profile: hand-written good/bad .air + the reference consumer (.air -> .ll -> executable)
test-air3: $(BINARY) $(AIRTOOL)
	@echo "==> AIR 3.0 -> C3 target (source only; no producer, no compiler)"
	python3 tests/air3/test_c3_target.py
	@echo "==> AIR 3.0 low profile (reference consumer)"
	bash tests/air3/run.sh $(AIRTOOL)
	@echo "==> AIR 3.0 lowering gate (pfrontc --emit-air-low -> LLVM -> run)"
	bash tests/air3/gate.sh

test-lowering: $(BINARY) $(AIRTOOL) $(PEAR1)
	@echo "==> AIR lowering table (audit, verify, native exit code)"
	bash tests/lowering/run.sh ./$(BINARY)

# PEAR 2 against the *real* corpus: every .pie program through pfrontc ->
# pear2c -> LLVM -> run, with the same headers and the same status vocabulary as
# tests/air3/low_corpus.sh. That script drives the same programs through
# `airtool emit-ll` (the reference consumer); this one drives them through the
# backend this repository is actually shipping. A program that passes there and
# not here is a pear2c gap, and the run prints the list.
test-pear2-corpus: $(PEAR2_BIN) $(BINARY) $(AIRTOOL)
	@echo "==> PEAR 2 corpus (pfrontc -> pear2c -> LLVM -> run)"
	bash tests/legacy/pear2/corpus.sh $(CORPUS_ARGS)

# The same measurement without LLVM in the loop: does pear2c lower what the front
# end produced? Needs only the binaries.
probe-pear2-corpus: $(PEAR2_BIN) $(BINARY) $(AIRTOOL)
	@echo "==> PEAR 2 corpus (lowering only)"
	bash tests/legacy/pear2/corpus.sh --probe $(CORPUS_ARGS)

# The scale half: all 260 stdlib modules as libraries (33,192 lines). The
# reference consumer already does every one of them; this says how many pear2c
# can, which is the number that decides whether a large program is possible.
test-pear2-stdlib: $(PEAR2_BIN) $(BINARY) $(AIRTOOL)
	@echo "==> PEAR 2 stdlib sweep (260 modules)"
	bash tests/legacy/pear2/corpus.sh --lib

# Quick smoke: build + emit AIR for everything.pie kitchen sink
air-everything: $(BINARY)
	./$(BINARY) tmp/everything.pie --emit-air --strict-types || true

# ── Legacy pride1 ───────────────────────────────────────────────────────
legacy:
	$(MAKE) -C legacy/pride1 -f Makefile.old

# ── Clean ───────────────────────────────────────────────────────────────
clean:
	rm -f $(BINARY) $(PEAR2_BIN) pear2c
	# Generated AIR only. `find . -name "*.air" -delete` used to reach
	# tests/air/ and tests/air3/, destroying 41 tracked fixtures -- after which
	# `make test-air` and `make test-air3` could not run until the files were
	# restored with git. Clean removes what the build produced, never a source:
	# the check below refuses to finish if any tracked file is missing.
	rm -f tmp/*.air tmp/*.low.air
	find tmp -name "*.air" -delete 2>/dev/null || true
	@missing=$$(git ls-files -d '*.air' 2>/dev/null); \
	 if [ -n "$$missing" ]; then \
	   echo "clean: refusing to report success -- tracked files are missing:"; \
	   echo "$$missing" | sed 's/^/  /'; \
	   echo "restore with: git checkout -- ."; exit 1; \
	 fi
	@echo "clean: tracked sources untouched"

# A large multi-module Pride application and language-fixture stress workload.
.PHONY: test-tokei gen-tokei-stress
test-tokei: pfrontc
	python3 tests/tokei/test_fixtures.py
	./tests/tokei/run.sh

# examples/tokei/stress.pie is generated: its value is the number of functions,
# not their content. Regenerate and diff to prove the checked-in file is current
# -- a stale one silently shrinks the workload without failing anything.
gen-tokei-stress:
	python3 tools/gen_tokei_stress.py
	@git diff --quiet -- examples/tokei/stress.pie || \
	  { echo "stress.pie was stale; regenerated. Commit it."; exit 1; }
