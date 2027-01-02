# ============================================================================
# Makefile — Pride compiler (pfront)
# ============================================================================
# Pride is a self-hostable untyped systems language with classical-sequent-
# calculus (λ̄μμ̃) at its core. This Makefile builds `pfrontc`, the current
# compiler driver. (The previous monolithic `pride` driver that emitted LLVM
# directly was retired with legacy/pride1/ and survives in git history only.)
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
# Raised stack-object limit for the big tables in pfront. c3c 0.6.2 (the
# reachable build behind scripts/c3c-062-shim.py) has no such flag and
# prints its help instead of compiling; the shim empties this default, and
# a 0.6.2 run of the test suite passes C3_STACK_FLAG= explicitly.
C3_STACK_FLAG ?= --max-stack-object-size 262144
C3C_URL   := https://github.com/c3lang/c3c/releases/download/$(C3C_VER)/c3-linux-static.tar.gz

BINARY    := pfrontc

# C3 0.8.6 builds everything; the LLVM 23 paths are kept for the toolchain's
# own dynamic links (the retired airtool LLVM emitter used them too).
C3_RUNTIME_ENV = PATH="$(LLVM23_BIN):$(LLVM23_DIR)/../llvm-runtime-lld-linux-x64/bin:$$PATH" LD_LIBRARY_PATH="$(LLVM23_LIBDIR)$${LD_LIBRARY_PATH:+:$$LD_LIBRARY_PATH}"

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

# ── Sources ──────────────────────────────────────────────────────────────
PFRONT    := $(wildcard pfront/*.c3)
# ── the AIR boundary ────────────────────────────────────────────────────────
# The AIR layer is cut in two, and the two halves may not import each other:
#
# The AIR 3.1 producer/consumer split retired to legacy/ in rung 14b. What
# stays here is the shared floor the front end itself uses (air_ir types,
# air_text helpers, air_util stats -- pfront_check/resolve/theory_opt import
# them) plus the AIR 4 emitter, which is the only writer left.
AIR_CORE  := pfront/pear_ir/air_ir.c3 pfront/pear_ir/air_text.c3 pfront/pear_ir/air_util.c3
# The AIR 4 text emitter: THE writer (FILE.air). It imports only front-end
# modules, never the 3.1 IR. The AIR 4 reader + verifier sit beside it: the
# compiler reads its own output back and checks the interchange contract
# before publishing it (Phase 5: AIR becomes an analysis site).
AIR4_EMIT := pfront/pear_ir/air4_emit.c3 pfront/pear_ir/air4_read.c3 pfront/pear_ir/air4_verify.c3 pfront/pear_ir/air4_write.c3 pfront/pear_ir/air4_pass.c3 pfront/pear_ir/air4_llvm.c3
PEAR_IR   := $(AIR_CORE) $(AIR4_EMIT)
# The theory layer is core: its modules (theory_*.c3) live directly in pfront/
# and are picked up by PFRONT's wildcard. There is no separate theory source
# list any more -- TheoryPipeline is wired in pfront_main.c3 like any other
# front-end stage.
# The union of both sides. Only the harness builds want this: they exercise the
# emitter and the consumer in one process on purpose. The shipped binary does
# NOT use it -- pfrontc is PFRONT_SRC.
SOURCES   := $(PFRONT) $(PEAR_IR) $(THEORY)

# ── Top-level targets ───────────────────────────────────────────────────
.PHONY: all toolchain codes test-stdlib c3c lint-pride test test-exec test-pfront test-roundtrip test-conform test-fmt test-bounty test-grown test-tokei test-harness test-experiments test-subtype test-subtype-tt-kinds test-runtime test-abi-gate test-opt-gate air-baseline air4-checker pieparser clean

# `make` builds the whole toolchain, not just the front end: the five tools a
# release archive carries. `make pfrontc` is still there for the compiler alone
# (it is what the C3-only harnesses rebuild in a loop, and rebuilding the AIR
# side on every one of those would double their cost).
all: toolchain

toolchain: $(BINARY) air4-checker aireval-tool pieparser
	@echo "==> toolchain: pfrontc, air4, aireval, pieparser, pride-run"
	@./pfrontc --version | head -1
	@./AIR/build/air4 --version | head -1
	@./AIR/build/aireval --version | head -1
	@./pieparser --version | head -1
	@./pride-run --version | head -1

# pfrontc emits .air by default, and (since the 2026-01-02 re-scope) LLVM
# bitcode on request: `--emit-bc IN.air -o OUT.bc` lowers the verified
# in-memory model through the LLVM C API (LLVMWriteBitcodeToFile) -- no
# textual LLVM IR, no middle formats. The compiler links the LLVM 23.1.8
# static archives directly, staged in the workspace (never committed) at
# LLVM23_STATIC_DIR; the LLVM tools the test gate invokes live in its bin/.
# AIR-side consumers below .air live only in the retired airtool binary
# (legacy/tools/air/).
# The static LLVM archives depend on each other circularly, and the link
# driver scans each archive in order, so the list is repeated three times --
# anything fewer leaves undefined references (see the 2026-01-02 build).
LLVM23_STATIC_DIR ?= google_drive/llvm23
LLVM_TOOLS_BIN    ?= $(LLVM23_STATIC_DIR)/bin
LLVM_CAPI       := LLVMCore LLVMBitWriter LLVMBitReader LLVMAnalysis \
                   LLVMBinaryFormat LLVMBitstreamReader LLVMDebugInfoDWARF \
                   LLVMDebugInfoDWARFLowLevel LLVMDemangle LLVMMC LLVMMCParser \
                   LLVMObject LLVMProfileData LLVMRemarks LLVMSupport \
                   LLVMTargetParser LLVMTextAPI
LLVM_LIBS       := $(foreach l,$(LLVM_CAPI),-l $l) $(foreach l,$(LLVM_CAPI),-l $l) \
                   $(foreach l,$(LLVM_CAPI),-l $l)
# system zlib/zstd runtime (no -dev symlinks on this box): GNU-ld's literal
# filename search form; the LLVM archives reference them
LLVM_Z          := -l :libz.so.1 -l :libzstd.so.1

PFRONT_SRC := $(PFRONT) $(THEORY) $(AIR_CORE) $(AIR4_EMIT)
$(BINARY): $(PFRONT_SRC) | c3c
	$(C3_RUNTIME_ENV) $(C3C) compile --stdlib $(C3C_LIB) $(PFRONT_SRC) $(C3_STACK_FLAG) \
	  -L $(LLVM23_STATIC_DIR)/lib $(LLVM_LIBS) $(LLVM_Z) -l stdc++ -o $(BINARY)

# ── Bootstrap c3c if missing ────────────────────────────────────────────
c3c:
	@set -eu; \
	if [ ! -x "$(C3C)" ] || [ ! -d "$(C3C_LIB)/std" ]; then \
	  if [ -f "$(C3_TARBALL)" ] && [ "$$(wc -c < "$(C3_TARBALL)")" -lt 1000000 ]; then \
	    echo "$(C3_TARBALL) is only $$(wc -c < "$(C3_TARBALL)") bytes: not the 49 MB toolchain tarball." >&2; \
	    echo "Delete it and stage the real c3-binaries.tar.gz." >&2; \
	    exit 1; \
	  fi; \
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
	  (cd /tmp/c3i && curl -fsSL $(C3C_URL) -o c3.tgz && tar -xzf c3.tgz) || { \
	    echo "" >&2; \
	    echo "could not fetch c3c $(C3C_VER) from $(C3C_URL)" >&2; \
	    echo "" >&2; \
	    echo "Two ways to fix this, in order of preference:" >&2; \
	    echo "  1. stage the toolchain tarball at $(C3_TARBALL) (49 MB," >&2; \
	    echo "     c3-linux.tar.gz from the c3c $(C3C_VER) release); no network is used then." >&2; \
	    echo "  2. run this target where release assets are reachable. The download" >&2; \
	    echo "     redirects github.com -> release-assets.githubusercontent.com, and" >&2; \
	    echo "     some sandboxes allow github.com and block that host (curl exit 35)." >&2; \
	    echo "     c3c is not on PyPI or npm; building it needs LLVM headers." >&2; \
	    exit 1; \
	  }; \
	  cp /tmp/c3i/c3/c3c $(C3C); chmod +x $(C3C); \
	  rm -rf $(C3C_LIB)/std; cp -r /tmp/c3i/c3/lib/std $(C3C_LIB)/std; \
	  rm -rf /tmp/c3i; \
	  fi; \
	fi
	@$(C3C) --version >/dev/null && echo "c3c available: $(C3C)"

# ── Tests ───────────────────────────────────────────────────────────────
test: test-vision test-version test-codes test-docs test-syntax-doc test-exec-table test-stdlib test-run test-exec test-pfront test-roundtrip test-conform test-fmt test-harness test-experiments test-subtype test-subtype-tt-kinds test-bounty test-grown test-tokei test-runtime test-abi-gate test-opt-gate test-pfront-air4-coverage test-pfront-air4-read test-pfront-air4-rewrite test-pfront-air4-llvm

# The version is written down in C3 by hand and stamped into the AIR tools from
# VERSION at build time, so the copies are compared here: a bump that misses one
# fails a gate instead of shipping two banners.
.PHONY: test-version
test-version:
	@echo "==> the version agrees everywhere"
	@bash scripts/version-check.sh

# The diagnostic index is generated from the call sites, so it cannot drift:
# `make codes` rewrites it, `make test-codes` (inside `make test`) fails when the
# committed copy is stale.
.PHONY: test-codes
codes:
	@python3 tools/error_index.py --write
test-codes:
	@echo "==> diagnostic index extractor"
	@python3 tests/tools/test_error_index.py -q
	@echo "==> diagnostic index is current"
	@python3 tools/error_index.py

# A link into a moved file is how documentation rots: nothing reads it, so the
# text stays and the target goes. Files that legitimately describe an older tree
# carry the `> **Historical` banner and are reported, not silently skipped.
.PHONY: test-docs
test-docs:
	@echo "==> documentation links resolve"
	@python3 tools/doc_links.py

# `docs/pride/SYNTAX.md` claims to reproduce the parser's operator and keyword
# tables. This gate reads those tables out of the front end and fails on drift,
# so the doc cannot quietly trail the emitter again. No compiler needed.
.PHONY: test-syntax-doc
test-syntax-doc:
	@echo "==> syntax book matches the front end"
	@python3 tests/pfront/test_syntax_doc.py

# The stdlib claim ("261 modules, 0 errors") is a gate, and its warning count
# only ratchets down (tests/stdlib/warnings.floor).
.PHONY: test-stdlib
test-stdlib:
	@echo "==> stdlib compiles"
	@bash tests/stdlib/run.sh

# The command a user meets first has to keep computing. This is the cheapest
# end-to-end proof in the tree: source -> AIR 4 -> LAIR -> interpreter, with a
# base case and a recursive value pinned, so a lowering that verifies but
# computes the wrong thing fails here.
.PHONY: test-run
test-run:
	@echo "==> pride-run computes"
	@out=$$(./pride-run examples/fib.pie fib 0 10); \
	 printf '%s\n' "$$out" | grep -qx '@fib(0) = 0' || { echo "pride-run: fib(0) is not 0" >&2; exit 1; }; \
	 printf '%s\n' "$$out" | grep -qx '@fib(10) = 55' || { echo "pride-run: fib(10) is not 55" >&2; exit 1; }; \
	out=$$(./pride-run --optimize examples/fib.pie fib 0 10); \
	 printf '%s\n' "$$out" | grep -qx '@fib(10) = 55' || { echo "pride-run --optimize: fib(10) is not 55" >&2; exit 1; }; \
	 printf 'pride-run: fib(0) = 0, fib(10) = 55 (plain and --optimize) — PASS\n'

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

# Values, not just refusals: tests/exec is the corpus a backend will one day
# run as processes, and until this target existed none of it had an expected
# value. tests/exec/values.tsv is the oracle and it is written by hand from the
# programs' semantics -- recording the interpreter's own output would make the
# gate circular.
test-exec: $(BINARY)
	@echo "==> execution corpus value tables"
	bash tests/exec/run.sh

# The printer's promise: what `--print-src` writes is still a program. Prints
# every input, compiles the print, and holds the pass count at a recorded floor
# (tests/pfront/roundtrip.floor). The CI workflows ran this on their own; it is
# a merge gate in this file too, because release gates and merge gates are the
# same gates.
# The exec value table has to be checkable without the compiler, or the oracle
# rots silently between sessions: every row must name a program that exists, a
# function that program declares, and a value count that matches the row shape.
.PHONY: test-exec-table
test-exec-table:
	@echo "==> exec value table matches the corpus"
	@python3 tools/exec_table.py

test-roundtrip: $(BINARY)
	@echo "==> printer round-trip"
	bash tests/pfront/roundtrip.sh

test-pfront: $(BINARY)
	@echo "==> tests/pfront harness self-test"
	bash tests/pfront/selftest.sh
	@echo "==> tests/pfront hardening"
	bash tests/pfront/hardening.sh
	@echo "==> parser depth guard"
	python3 tests/pfront/test_depth_limit.py
	@echo "==> printer operator coverage"
	python3 tests/pfront/test_printer_operators.py
	@echo "==> tests/pfront scale (name table)"
	bash tests/pfront/scale.sh
	@echo "==> tests/pfront regression"
	bash tests/pfront/run.sh
	@echo "==> --emit-api contract view"
	bash tests/emitapi/run.sh

# `pieparser` is the focused source-to-AIR4 command. It delegates parsing,
# resolution and diagnostics to Pfront; there is deliberately no second parser.
pieparser: $(BINARY)
	@test -x ./pieparser || { echo "pieparser launcher is missing or not executable" >&2; exit 1; }

# Build the independent AIR4 verifier from the checked-in AIR source tree.
air4-checker:
	$(MAKE) -C AIR build/air4

# tests/aireval.cpp runs an emitted AIR program (lowered, then evaluated by the
# optimizer harness's independent oracle). It is what lets the AIR 4 slice
# assert RESULTS, not just text, for anything the emitter changes.
aireval-tool:
	$(MAKE) -C AIR build/aireval

# Optional AIR 4 vertical slice. The checker is built here, not assumed to
# exist as an ignored workspace artifact or user-provided executable.
.PHONY: test-pfront-air4 aireval-tool
test-pfront-air4: pieparser air4-checker aireval-tool
	PIEPARSER=./pieparser PFRONTC=./$(BINARY) AIR4=$${AIR4:-./AIR/build/air4} \
	  AIRVAL=$${AIRVAL:-./AIR/build/aireval} bash tests/pfront/air4/run.sh

# Full corpus gate: every valid source in Pfront/conformance/stdlib must
# lower and verify as AIR 4. It failed while any valid source was refused;
# the corpus now meets it (506/506 Pfront+conformance valid at last count),
# so it runs as part of `make test` and blocks CI like every other gate.
.PHONY: test-pfront-air4-coverage
test-pfront-air4-coverage: pieparser air4-checker
	PIEPARSER=./pieparser PFRONTC=./$(BINARY) AIR4=$${AIR4:-./AIR/build/air4} python3 tests/pfront/air4/coverage.py

# Read-back gate: every emitted artifact is read back and verified by the
# IN-COMPILER reader (air4_read.c3 + air4_verify.c3, `pfrontc --verify-air`),
# plus 69 hand-written probes pinning the lexer, the parser and the verifier
# rules (BOM, NUL, version spelling, literal range, escapes, shadowing, the
# typing matrix, join scoping, call signatures). This is Phase 5's thesis as
# a gate: AIR becomes an analysis site the compiler itself owns.
.PHONY: test-pfront-air4-read
test-pfront-air4-read: $(BINARY) pieparser
	PIEPARSER=./pieparser PFRONTC=./$(BINARY) python3 tests/pfront/air4/reader.py

# Rewrite gate: the Phase 5 loop as a gate. Every emitted artifact is run
# through `pfrontc --air-opt` (read -> verify -> simplify -> write ->
# re-read -> re-verify -> publish); the result must be a byte-identical fixed
# point of a second pass and accepted by the independent C++ checker. 14
# probes pin the pass (fold chains with exact literals, shift saturation,
# sext/trunc patterns, select copy-prop, ordered ops kept, asm operands
# pinned) and the writer's every form.
.PHONY: test-pfront-air4-rewrite
test-pfront-air4-rewrite: $(BINARY) pieparser air4-checker
	PIEPARSER=./pieparser PFRONTC=./$(BINARY) AIR4=$${AIR4:-./AIR/build/air4} python3 tests/pfront/air4/rewrite.py

# LLVM bitcode gate: every verified artifact the coverage gate emits (the
# same 847 sources) is lowered by `pfrontc --emit-bc` and verified by REAL
# LLVM tools (`opt -verify-each`, `llvm-dis` for the probe needles; the
# backend itself uses the LLVM C API, so these are the same LLVM doing the
# checking). 14 probes pin the exact lowering (flags-free arithmetic,
# guarded shifts, internal linkage, volatile memory, blobs, vararg promotion,
# store-result substitution, trap -> unreachable, asm refused with a named
# diagnostic). Nothing ships that LLVM itself refuses.
.PHONY: test-pfront-air4-llvm
test-pfront-air4-llvm: $(BINARY) pieparser
	PIEPARSER=./pieparser PFRONTC=./$(BINARY) LLVM23_BIN=$(LLVM_TOOLS_BIN) python3 tests/pfront/air4/llvm.py

test-conform: $(BINARY)
	@echo "==> conformance"
	bash conformance/run.sh

# Cross-cutting probes for theory contracts, diagnostics, and module loading.
test-experiments: $(BINARY)
	@echo "==> theory experiments"
	bash legacy/experiments/run.sh

test-subtype: $(BINARY)
	@echo "==> semantic subtype specification"
	./$(BINARY) --subtype-selftest

# Stage-2 gate of the TypeTable subtype plan: the decision procedure over the
# new kinds (options, structural records, recursive types) must agree with the
# engine (through the bridge) and with the flat relation wherever it decides.
test-subtype-tt-kinds: c3c
	mkdir -p tmp/n3
	@if $(C3C) --version 2>&1 | grep -q '0\.6\.2'; then \
	  python3 scripts/c3c-062-shim.py --dest tmp/shim32 --extra tests/harness/subtype_tt_kinds.c3 >/dev/null; \
	  rm -f tmp/shim32/pfront/pfront_main.c3; \
	  $(C3C) compile --stdlib $(C3C_LIB) tmp/shim32/pfront/*.c3 tmp/shim32/pfront/pear_ir/*.c3 tmp/shim32/tests/harness/subtype_tt_kinds.c3 $(C3_STACK_FLAG) -o tmp/n3/subtype-tt-kinds; \
	else \
	  $(C3C) compile --stdlib $(C3C_LIB) $(filter-out pfront/pfront_main.c3,$(SOURCES)) tests/harness/subtype_tt_kinds.c3 $(C3_STACK_FLAG) -o tmp/n3/subtype-tt-kinds; \
	fi
	./tmp/n3/subtype-tt-kinds

# The documents a program is written from, checked by the rules they teach.
# Static only: no compiler, no LLVM, so this runs anywhere.
lint-pride:
	python3 scripts/pride-lint.py --docs docs/pride
	python3 scripts/pride-lint.py --no-compile examples/pride/template.pie

# ── Clean ───────────────────────────────────────────────────────────────
clean:
	rm -f $(BINARY)
	# Generated AIR only. `find . -name "*.air" -delete` once reached the
	# tracked fixtures under tests/air/ and tests/air3/ (now legacy/tests/),
	# destroying 41 files. Clean removes what the build produced, never a
	# source:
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
	$(CC) -O2 -std=c11 -Wall -Wextra -Iruntime -o /tmp/pride_abi_test \
		tests/runtime/test_abi.c runtime/pride_abi.c
	/tmp/pride_abi_test

# Extern-resolution gate: every `extern def` in emitted corpus .air must
# resolve to runtime/, the libc allowlist, or the owed ledger
# (docs/specs/RUNTIME_ABI.md §1). Needs pfrontc; emission runs in parallel.
.PHONY: test-abi-gate
test-abi-gate: $(BINARY)
	python3 tests/abi/gate.py

# Middle-end gate (rung 17): every emitted .air optimizes through
# air4's two passes and the LAIR output verifies, per-file binding
# counts never rise against tests/opt/BASELINE.tsv, and the corpus
# shows net movement -- a disabled pass moves nothing and fails here.
.PHONY: test-opt-gate
test-opt-gate: $(BINARY) air4-checker
	PIEPARSER=./pieparser PFRONTC=./$(BINARY) AIR4=$${AIR4:-./AIR/build/air4} python3 tests/opt/gate.py

# Regenerate the checked-in optimizer baseline; a diff means the
# committed TSV is stale (commit the regenerated file as the review).
.PHONY: air-baseline
air-baseline: $(BINARY) air4-checker
	PIEPARSER=./pieparser PFRONTC=./$(BINARY) AIR4=$${AIR4:-./AIR/build/air4} python3 tests/opt/gate.py --write-baseline
	@git diff --quiet -- tests/opt/BASELINE.tsv || \
	  { echo "BASELINE.tsv was stale; regenerated. Commit it."; exit 1; }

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
