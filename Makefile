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

# C3 0.8.6 builds everything; the airtool LLVM emitter loads libLLVM dynamically.
C3_RUNTIME_ENV = PATH="$(LLVM23_BIN):$(LLVM23_DIR)/../llvm-runtime-lld-linux-x64/bin:$$PATH" LD_LIBRARY_PATH="$(LLVM23_LIBDIR)$${LD_LIBRARY_PATH:+:$$LD_LIBRARY_PATH}"

# The airtool LLVM emitter loads the LLVM-C API dynamically.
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
#             table, the LLVM text printer, the linter. `airtool` links this
#             half (the backend layer is being reworked against this boundary).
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
# emitter and the consumer in one process on purpose. The shipped binaries do
# NOT use it -- pfrontc is PFRONT_SRC, airtool is CONSUMER_SRC, and that
# difference is the boundary: pfrontc emits AIR and nothing else.
SOURCES   := $(PFRONT) $(PEAR_IR) $(THEORY)

# The slice of pfront that reads AIR text: what the AIR tools (airtool) link.
AIR_READ_CORE := pfront/pfront_core.c3 pfront/pear_ir/air_ir.c3 pfront/pear_ir/air_text.c3 \
             pfront/pear_ir/air_read.c3 pfront/pear_ir/air_facts.c3

# ── Top-level targets ───────────────────────────────────────────────────
.PHONY: test-modules all c3c air-boundary air-pass lint-pride test test-pfront test-conform test-fmt test-bounty test-grown test-tokei test-harness test-experiments test-subtype test-type-store test-air-contracts test-air test-air3 test-lowering airtool clean \
        runtime air-everything

all: $(BINARY)

# pfrontc ends at .air: no LLVM, no native codegen. The backend layer was
# removed at the owner's request and is being reworked against this boundary;
# AIR-side consumers live only in the airtool binary.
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
test: test-pfront test-conform test-fmt test-modules test-harness test-experiments test-subtype test-type-store test-air-contracts test-air test-air3 test-lowering test-bounty test-grown test-tokei check-targets

# Test the test infrastructure too: missing/crashing compilers must never
# produce a false EXPECT-CLEAN pass.
test-harness: $(BINARY)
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

# Module runtime pipeline: multi-file builds through the front end. (The
# end-to-end execution suite left with the backend layer; its .pie corpus is
# kept under tests/exec for the reworked backend and as frontend gate input.)
test-modules: $(BINARY)
	@echo "==> module pipeline (multi-file, runtime)"
	bash tests/modules/run.sh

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

# Reject stale/forged contracts at the actual AIR boundary.
test-air-contracts: c3c
	mkdir -p tmp/n3
	$(C3C) compile --stdlib $(C3C_LIB) $(filter-out pfront/pfront_main.c3,$(SOURCES)) tests/harness/air_contracts.c3 --max-stack-object-size 262144 -o tmp/n3/air-contracts
	./tmp/n3/air-contracts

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
	bash tests/air3/c/cdiff.sh ./pfrontc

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

test-lowering: $(BINARY) $(AIRTOOL)
	@echo "==> AIR lowering table (audit, verify)"
	bash tests/lowering/run.sh ./$(BINARY)

# Quick smoke: build + emit AIR for everything.pie kitchen sink
air-everything: $(BINARY)
	./$(BINARY) tmp/everything.pie --emit-air --strict-types || true

# ── Clean ───────────────────────────────────────────────────────────────
clean:
	rm -f $(BINARY)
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

# Canonical formatter gate: fmt -> reparse -> fmt∘fmt identity over the whole
# repo corpus (tests + examples + stdlib).
.PHONY: test-fmt
test-fmt: $(BINARY)
	bash tests/fmt/run.sh

# Bounty probes, frontend half: every probe must COMPILE to AIR cleanly
# (rc 0) or, for the negative ones, be REFUSED with a diagnostic — never a
# crash. (Behaviour/exit-code execution moved out with the backend layer.)
.PHONY: test-bounty
test-bounty: $(BINARY)
	bash tests/bounty/run.sh

# Grown regressions + the hunt battery (probes over AIR emission and the
# theory layer; no native execution).
.PHONY: test-grown
test-grown: $(BINARY)
	bash tests/grown/regress/run.sh
	bash tests/grown/hunt/run.sh
