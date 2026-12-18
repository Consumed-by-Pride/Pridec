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

# Toolchain resolution, in order of preference. Every agent wasted real effort
# here, so the rule is: a toolchain that is already on disk wins, and the
# workspace tarball (committed at google_drive/c3-binaries.tar.gz, 0.8.7) is the
# fallback. Downloading is the LAST resort and needs network access this sandbox
# usually does not have.
#
#   make pfrontc              # 0.8.7 from the workspace tarball, no network
#   make pfrontc C3C=... C3C_LIB=...   # explicit, still supported
C3C_LOCAL_CANDIDATES := $(HOME)/.cache/c3tool/c3c087 $(HOME)/.cache/c3tool/c3c086 $(HOME)/c3bin/c3c $(HOME)/.cache/c3src/build-llvm23-clang/c3c
C3C_LOCAL   := $(firstword $(foreach f,$(C3C_LOCAL_CANDIDATES),$(if $(wildcard $(f)),$(f))))
C3C       ?= $(if $(C3C_LOCAL),$(C3C_LOCAL),$(HOME)/.cache/c3tool/c3c087)
C3C_LIB_LOCAL := $(firstword $(foreach d,$(HOME)/c3lib087 $(HOME)/c3lib086 $(HOME)/.cache/c3src/src/lib $(HOME)/c3lib,$(if $(wildcard $(d)/std),$(d))))
C3C_LIB   ?= $(if $(C3C_LIB_LOCAL),$(C3C_LIB_LOCAL),$(HOME)/c3lib087)
C3_TARBALL := google_drive/c3-binaries.tar.gz
C3C_VER   := v0.8.7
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
# bug. Verified both ways: see the 2026-08 agent report (legacy/A2A/ was
# deleted with the other agent-coordination notes; the finding stands).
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
             pfront/pear_ir/air_lint.c3 pfront/pear_ir/air_vlow.c3
# Independent, opt-in AIR 4.0 text emitter. It does not import the AIR 3.1 IR.
AIR4_EMIT := pfront/pear_ir/air4_emit.c3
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
PEAR_IR   := $(AIR_CORE) $(AIR_EMIT) $(AIR_MID) $(AIR_USE) $(AIR4_EMIT)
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
.PHONY: test-modules all c3c air-boundary air-pass lint-pride test test-pfront test-conform test-fmt test-bounty test-grown test-tokei test-harness test-experiments test-subtype test-type-store test-air-contracts test-air test-air3 test-lowering airtool air4-checker pieparser clean \
        air-everything

all: $(BINARY)

# pfrontc ends at .air: no LLVM, no native codegen. The backend layer was
# removed at the owner's request and is being reworked against this boundary;
# AIR-side consumers live only in the airtool binary.
# The compiler proper: front end + theory + the AIR it EMITS. No verifier, no LLVM
# text printer. `air_roundtrip` is the single consumer-side module it links, and
# only because --air-roundtrip is a self-test of the writer that has to read its
# own output back.
# pfrontc ends at the .air emission: no C/C3/LLVM transpiler is linked, so
# nothing below the .air boundary exists in the compiler binary.
PFRONT_SRC := $(PFRONT) $(THEORY) $(AIR_CORE) $(AIR_EMIT) $(AIR4_EMIT) pfront/pear_ir/air_facts.c3
$(BINARY): $(PFRONT_SRC) | c3c
	$(C3_RUNTIME_ENV) $(C3C) compile --stdlib $(C3C_LIB) $(PFRONT_SRC) --max-stack-object-size 262144 -o $(BINARY)

# ── Bootstrap c3c if missing ────────────────────────────────────────────
c3c:
	@set -eu; \
	if [ ! -x "$(C3C)" ] || [ ! -d "$(C3C_LIB)/std" ]; then \
	  if [ -f "$(C3_TARBALL)" ]; then \
	    echo "==> installing c3c from workspace tarball $(C3_TARBALL) (no network needed)"; \
	    rm -rf /tmp/c3tb; mkdir -p /tmp/c3tb; \
	    tar xzf "$(C3_TARBALL)" -C /tmp/c3tb; \
	    mkdir -p "$$(dirname $(C3C))" "$(C3C_LIB)"; \
	    cp /tmp/c3tb/c3/c3c "$(C3C)"; chmod +x "$(C3C)"; \
	    rm -rf "$(C3C_LIB)/std"; cp -r /tmp/c3tb/c3/lib/std "$(C3C_LIB)/std"; \
	    rm -rf /tmp/c3tb; \
	    echo "==> installed c3c -> $(C3C) and stdlib -> $(C3C_LIB)/std"; \
	  else \
	  echo "==> fetching c3c $(C3C_VER) (network required)"; \
	  mkdir -p $$(dirname $(C3C)) $(C3C_LIB) /tmp/c3i; \
	  (cd /tmp/c3i && curl -fsSL $(C3C_URL) -o c3.tgz && tar -xzf c3.tgz) || { echo "failed to download/extract c3c $(C3C_VER)" >&2; exit 1; }; \
	  cp /tmp/c3i/c3/c3c $(C3C); chmod +x $(C3C); \
	  rm -rf $(C3C_LIB)/std; cp -r /tmp/c3i/c3/lib/std $(C3C_LIB)/std; \
	  rm -rf /tmp/c3i; \
	  fi; \
	fi
	@$(C3C) --version >/dev/null && echo "c3c available: $(C3C)"

# ── Tests ───────────────────────────────────────────────────────────────
test: test-vision test-pfront test-conform test-fmt test-modules test-harness test-experiments test-subtype test-type-store test-air-contracts test-air test-air3 test-lowering test-bounty test-grown test-tokei test-runtime

# The goal sentence exists in exactly one place -- the owner's words -- and is
# quoted in the four files a new agent is told to read. This checks it is still
# there, verbatim and correctly punctuated, because unmeasured text drifts.
.PHONY: test-vision
test-vision:
	@echo "==> the goal is still the goal"
	bash tests/vision/run.sh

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

# `pieparser` is the focused source-to-AIR4 command. It delegates parsing,
# resolution and diagnostics to Pfront; there is deliberately no second parser.
pieparser: $(BINARY)
	@test -x ./pieparser || { echo "pieparser launcher is missing or not executable" >&2; exit 1; }

# Build the independent AIR4 verifier from the checked-in AIR source tree.
air4-checker:
	$(MAKE) -C AIR build/air4

# Optional AIR 4 vertical slice. The checker is built here, not assumed to
# exist as an ignored workspace artifact or user-provided executable.
.PHONY: test-pfront-air4
test-pfront-air4: pieparser air4-checker
	PIEPARSER=./pieparser PFRONTC=./$(BINARY) AIR4=$${AIR4:-./AIR/build/air4} bash tests/pfront/air4/run.sh

# Full corpus gate. This is deliberately separate from the passing slice tests
# until every clean source in Pfront/conformance lowers and verifies as AIR 4.
.PHONY: test-pfront-air4-coverage
test-pfront-air4-coverage: pieparser air4-checker
	PIEPARSER=./pieparser PFRONTC=./$(BINARY) AIR4=$${AIR4:-./AIR/build/air4} python3 tests/pfront/air4/coverage.py

test-conform: $(BINARY)
	@echo "==> conformance"
	bash conformance/run.sh

# Module runtime pipeline: multi-file builds through the front end. (The
# end-to-end execution suite left with the backend layer; its .pie corpus is
# kept under tests/exec for the reworked backend and as frontend gate input.)
test-modules: $(BINARY)
	@echo "==> module pipeline (multi-file, emission + verify)"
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

.PHONY: test-air-syntax
test-air-syntax: $(AIRTOOL)
	bash tests/air/syntax31.sh $(AIRTOOL)

# AIR 3.1 text contract: hand-written good/bad .air, the corpus emitted by pfrontc
# (canonical re-print, validity ledger) and the write->read round trip.
test-air: $(BINARY) $(AIRTOOL) test-air-syntax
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
	@echo "==> AIR 3.0 low profile (fixture contract: good verified, bad refused)"
	bash tests/air3/run.sh $(AIRTOOL)
	@echo "==> AIR 3.0 lowering gate (pfrontc --emit-air-low -> air_vlow verify/lint, nothing executed)"
	bash tests/air3/gate.sh

test-lowering: $(BINARY) $(AIRTOOL)
	@echo "==> AIR lowering table (audit, verify)"
	bash tests/lowering/run.sh ./$(BINARY)
	@echo "==> bounds proof contract"
	bash tests/air/bounds/run.sh ./$(BINARY) ./$(AIRTOOL)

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

# P1 substrate (data stacks + B2n2 page policy): docs/design/MEMORY_MODEL_V0.md
# step 3. Page policy derived from Goose (Apache-2.0), see runtime/pride_rt.h.
.PHONY: test-runtime
CC ?= gcc
test-runtime:
	$(CC) -O2 -std=c11 -Wall -Wextra -Iruntime -o /tmp/pride_rt_test \
		tests/runtime/test_data_stack.c runtime/pride_rt.c
	/tmp/pride_rt_test
	$(CC) -O2 -std=c11 -Wall -Wextra -Iruntime -o /tmp/pride_fiber_test \
		tests/runtime/test_fiber.c runtime/pride_fiber.c
	/tmp/pride_fiber_test
	$(CC) -O2 -std=c11 -Wall -Wextra -Iruntime -o /tmp/pride_memops_test \
		tests/runtime/test_memops.c runtime/pride_memops.c
	/tmp/pride_memops_test
	$(CC) -O2 -std=c11 -Wall -Wextra -Iruntime -o /tmp/pride_hose_test \
		tests/runtime/test_hose.c runtime/pride_hose.c
	/tmp/pride_hose_test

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
