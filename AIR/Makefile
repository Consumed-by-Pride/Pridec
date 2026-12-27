CXXFLAGS ?= -O2 -g
# The version comes from VERSION at the repository root: stamped into every
# translation unit here, so `air4 --version` and `aireval --version` cannot
# disagree with the tag (`make test-version` checks the front end's copy too).
PRIDE_VERSION := $(shell cat ../VERSION 2>/dev/null || echo unknown)
CPPFLAGS += -Iinclude -Ibuild -DPRIDE_VERSION='"$(PRIDE_VERSION)"'
FLAGS = -std=c++23 -Wall -Wextra -Wpedantic -fPIC -MMD -MP
LIB := $(patsubst src/%.cpp,build/%.o,$(wildcard src/syntax/*.cpp)) $(addprefix build/, verify.o cfg.o lower.o write.o api.o optimize.o air_optimize.o facts.o cbackend.o)

.PHONY: all test clean
all: build/air4 build/air4c build/libair4.so

build build/syntax:
	mkdir -p $@

build/%.o: src/%.cpp | build/syntax
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) $(FLAGS) -c $< -o $@

build/libair4.so: $(LIB) src/exports.map
	$(CXX) $(LDFLAGS) -shared -Wl,--version-script=src/exports.map $(LIB) -o $@

build/air4: build/main.o $(LIB)
	$(CXX) $(LDFLAGS) $^ -o $@

build/abi build/document: build/%: tests/%.c include/air4.h include/air4_syntax.h build/libair4.so
	$(CC) $(CPPFLAGS) $(CFLAGS) -std=c11 -Wall -Wextra $< -Lbuild -lair4 -Wl,-rpath,'$$ORIGIN' $(LDFLAGS) -o $@

build/behavior: tests/behavior.cpp src/ir.hpp $(LIB)
	$(CXX) $(CPPFLAGS) -Isrc $(CXXFLAGS) -std=c++23 -Wall -Wextra -Wpedantic $< $(LIB) $(LDFLAGS) -o $@

build/syntax-test: tests/syntax.cpp $(LIB)
	$(CXX) $(CPPFLAGS) -Isrc $(CXXFLAGS) $(FLAGS) $< $(LIB) $(LDFLAGS) -o $@

# The test binaries are named like their objects (build/optimize.o), so their
# -MMD output needs its own file: written to build/optimize.d it would erase
# the object's dependencies and silently link a stale object after a header
# change.
build/optimize: tests/optimize.cpp src/optimize.hpp $(LIB)
	$(CXX) $(CPPFLAGS) -Isrc $(CXXFLAGS) $(FLAGS) -MF build/optimize.bin.d $< $(LIB) $(LDFLAGS) -o $@

build/facts: tests/facts.cpp src/facts.hpp $(LIB)
	$(CXX) $(CPPFLAGS) -Isrc $(CXXFLAGS) $(FLAGS) -MF build/facts.bin.d $< $(LIB) $(LDFLAGS) -o $@

# tests/aireval.cpp is a tool, not a test: it evaluates an emitted program so
# emitter shapes can be compared on results instead of on text. Built with the
# rest so it cannot rot, but it is not run by `make test` (there is nothing to
# run it against until a fixture is named).
build/aireval: tests/aireval.cpp src/optimize.hpp $(LIB)
	$(CXX) $(CPPFLAGS) -Isrc $(CXXFLAGS) $(FLAGS) -MF build/aireval.bin.d $< $(LIB) $(LDFLAGS) -o $@

# The backend is a tool like aireval: it prints C for a module, and the gate that
# judges it (tests/cbackend.sh) compiles that C and compares it with aireval.
build/air4c: src/cbackend_main.cpp src/cbackend.hpp $(LIB)
	$(CXX) $(CPPFLAGS) -Isrc $(CXXFLAGS) $(FLAGS) -MF build/air4c.bin.d $< $(LIB) $(LDFLAGS) -o $@

# The refusal table is a contract, so it has a unit test of its own: the shell
# gate reads modules from text, and the constructs a test file cannot spell (asm,
# calli, a multi-result binding, an unlowered transfer) are pinned here.
build/cbackend-refusal: tests/cbackend_refusal.cpp src/cbackend.hpp $(LIB)
	$(CXX) $(CPPFLAGS) -Isrc $(CXXFLAGS) $(FLAGS) -MF build/cbackend-refusal.bin.d $< $(LIB) $(LDFLAGS) -o $@

build/incremental build/stream: build/%: tests/%.cpp $(LIB)
	$(CXX) $(CPPFLAGS) -Isrc $(CXXFLAGS) $(FLAGS) $< $(LIB) $(LDFLAGS) -o $@

test: all build/stream build/document build/abi build/behavior build/syntax-test build/incremental build/optimize build/facts build/aireval build/air4c build/cbackend-refusal
	./build/syntax-test
	./build/incremental
	./build/stream
	./build/abi
	./build/document
	bash tests/check.sh
	python3 tests/inspect.py
	python3 tests/editor.py
	python3 tests/pattern.py
	python3 tests/grammar.py
	./build/behavior
	./build/optimize
	bash tests/aireval.sh
	bash tests/cbackend.sh
	bash tests/cbackend.sh --self-check
	./build/cbackend-refusal
	./build/facts

clean:
	rm -rf build

-include $(wildcard build/*.d build/syntax/*.d)

C3C ?= c3c
.PHONY: optimize-test
optimize-test: build/optimize
	./build/optimize

.PHONY: test-c3
test-c3: build/libair4.so
	cd build && $(C3C) compile ../tests/abi.c3 -L . -l air4 -o abi-c3
	LD_LIBRARY_PATH="$(CURDIR)/build:$${LD_LIBRARY_PATH}" ./build/abi-c3

.PHONY: test-syntax-sanitize syntax-scale
# Separate from normal objects: never mix instrumented and release libraries.
SANFLAGS = -Isrc -std=c++23 -O0 -g -D_GLIBCXX_ASSERTIONS -fno-omit-frame-pointer -fsanitize=address,undefined
SANLIB := $(patsubst src/syntax/%.cpp,build/san/%.o,$(wildcard src/syntax/*.cpp))
build/san:
	mkdir -p $@
build/san/%.o: src/syntax/%.cpp | build/san
	$(CXX) $(CPPFLAGS) $(SANFLAGS) -MMD -MP -c $< -o $@
build/%-sanitized: tests/%.cpp $(SANLIB)
	$(CXX) $(CPPFLAGS) $(SANFLAGS) -no-pie $< $(SANLIB) -o $@

test-syntax-sanitize: build/stream-sanitized build/syntax-sanitized build/incremental-sanitized build/facts-sanitized build/optimize-sanitized
	UBSAN_OPTIONS=halt_on_error=1 ./build/syntax-sanitized
	UBSAN_OPTIONS=halt_on_error=1 ./build/incremental-sanitized
	UBSAN_OPTIONS=halt_on_error=1 ./build/stream-sanitized
	UBSAN_OPTIONS=halt_on_error=1 ./build/facts-sanitized
	UBSAN_OPTIONS=halt_on_error=1 ./build/optimize-sanitized

-include $(wildcard build/san/*.d)

syntax-scale: build/air4
	python3 tests/scale.py

# Isolate counters, generated reports and instrumented objects from normal tests.
.PHONY: test-syntax-coverage
test-syntax-coverage: | build
	rm -rf build/gcov
	mkdir build/gcov
	cp -R Makefile src include tests examples LAIR specs build/gcov/
	$(MAKE) -C build/gcov test CXX=g++ CXXFLAGS='-O0 -g --coverage' LDFLAGS=--coverage
	cd build/gcov && python3 tests/line_coverage.py

build/spec.inc: src/extract.awk specs/text.md specs/air.md LAIR/README.md | build
	awk -f $^ > $@.tmp && mv $@.tmp $@
build/syntax/ebnf.o build/san/ebnf.o: build/spec.inc

build/facts-sanitized: tests/facts.cpp src/facts.cpp src/facts.hpp src/verify.cpp src/cfg.cpp src/ir.hpp $(SANLIB)
	$(CXX) $(CPPFLAGS) -Isrc $(SANFLAGS) -no-pie tests/facts.cpp src/facts.cpp src/verify.cpp src/cfg.cpp $(SANLIB) -o $@
build/optimize-sanitized: tests/optimize.cpp src/optimize.cpp src/air_optimize.cpp src/facts.cpp src/facts.hpp src/lower.cpp src/write.cpp src/verify.cpp src/cfg.cpp src/ir.hpp $(SANLIB)
	$(CXX) $(CPPFLAGS) -Isrc $(SANFLAGS) -no-pie tests/optimize.cpp src/optimize.cpp src/air_optimize.cpp src/facts.cpp src/lower.cpp src/write.cpp src/verify.cpp src/cfg.cpp $(SANLIB) -o $@
