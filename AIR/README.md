# AIR 4 · a language for describing computation

**Draft 0.2 — standalone C++23 reference core, not frozen.** This directory is the independent development area for AIR 4.0 and [LAIR 4.0](LAIR/README.md). The production compiler's default output is AIR 4.0 text (the AIR 3.1 path is retired under `legacy/`). Do not pass these examples to the archived 3.1 reader.

An intermediate representation (IR) is a language between the one a programmer writes and the one a machine executes. Here there are two because they answer different questions:

| Language | Question | What a reader sees |
|---|---|---|
| **AIR** · Abstractive Intermediate Representation | What does the computation mean, and where does its answer go? | Values, operations, continuations, cuts, semantic extensions. |
| **LAIR** · Lowered Abstractive Intermediate Representation | Which concrete values are computed, in which blocks, along which edges? | Typed instructions, explicit control flow and block arguments. |

Pride is the first intended producer, not a required dependency. Someone writing a small language can emit AIR, or emit LAIR directly if they already know the representations and control flow. A handwritten file has exactly the same obligations as compiler output.

**How they optimize:** the opt-in path first folds and reuses safe pure expressions while AIR's structured regions remain explicit (including cut elimination and tree rewrites); after lowering, LAIR applies jump threading, dominance-aware cleanup, a per-block e-graph and branch facts. The default path runs neither optimizer. See the [optimization design](specs/optimization.md), the [LAIR optimizer stages](LAIR/README.md#optimization-stage) and the [range-facts analysis](LAIR/analysis.md).

## Try it (Linux, from this directory)

```sh
make -j4                   # C++23 CLI, the C backend and the shared library; no Pfront or LLVM
build/air4 check examples/guard.air
build/air4 fmt LAIR/examples/sum.lair
build/air4 lower examples/sum.air | build/air4 check -
build/air4 optimize examples/sum.air | build/air4 check -  # opt-in AIR pass, then LAIR cleanup
build/air4 facts LAIR/examples/guard.lair                # branch-refined interval facts
build/air4 tokens examples/tick.air       # JSON, includes comments and exact whitespace
build/air4 tree LAIR/examples/sum.lair    # JSON, no type checking
build/air4 diagnostics examples/tick.air  # JSON array of syntax errors ([] here)
build/air4 semantic examples/guard.air    # semantic token classifications
build/air4 select examples/guard.air 110  # nested syntax ranges at a byte
build/air4 calls examples/guard.air       # caller/callee graph
build/air4 refs examples/guard.air 110     # references to one binding
build/air4 unresolved examples/guard.air    # unresolved/ambiguous names
build/air4 lint examples/guard.air        # advisory structural findings
build/air4 space examples/guard.air       # proposed whitespace edits + text
printf 'air 4.0; module @m {' | build/air4 recover -  # partial tree and diagnostics
printf '%s' 'add(%a, 1:i8)' | build/air4 fragment - air.operation
printf '%s' 'air 4.0; module @m {' | build/air4 complete -
make test                  # a C compiler, Bash and Python 3 (the C backend's output is compiled)
make test-syntax-sanitize  # optional: ASan + UBSan
make -j4 test-syntax-coverage  # optional: GCC/gcov line coverage
make syntax-scale          # optional: Linux peak memory and elapsed time
make test-c3 C3C=c3c       # optional: C3 compiler on PATH or absolute path
```

`check` is silent on success. `fmt` and `lower` verify before printing to stdout; `lower` additionally verifies the resulting LAIR graph. `-` reads stdin. Exit 0 means success, 1 invalid input, 2 usage, I/O or internal error. Failures go to stderr. `diagnostics` and `recover` are queries: malformed text returns a successful JSON report on stdout; use `check` as the validation gate. Use a separate output path; shell redirection truncates files before the tool starts.

`build/air4c` translates the scalar-integer part of a module to C, and says so by
name when a module is outside it:

```sh
build/air4c examples/sum.air -o /tmp/sum.c   # one C file, one function per AIR function
cc -std=c11 -O1 /tmp/sum.c -o /tmp/sum
/tmp/sum @sum 92682                          # @sum(92682) = 55607
build/air4c examples/guard.air --fn          # the functions it can answer for
```

`bash tests/cbackend.sh` compiles what it prints and compares every case with
`build/aireval`; see [the implementation map](IMPLEMENTATION.md#the-c-backend)
for the subset and the refusal table.

See [syntax services](SYNTAX.md) for incremental edits, fragments, completions, checked repairs, semantic token and selection projections, call-graph queries, advisory lint and comment-preserving spacing edits; see the [implementation map and C ABI](IMPLEMENTATION.md) for embedding. The reference implements the full draft core — both optimizer stages (including the per-block LAIR e-graph), range-facts analysis, and the syntax services — and one backend: `air4c`, which translates the scalar-integer subset of lowered AIR to C and refuses everything else by name ([what it covers](IMPLEMENTATION.md#the-c-backend)). It has no dialects beyond the kernel, and the bounded evaluator stays test-only: the backend is judged against it, not shipped in place of it.

## Read your first pair

Consider an unsigned counter. Increment it unless it has reached 255. At 255, leave it alone. In AIR, `%x` is a value, `^done` is a place to send an answer, and `⟨value | destination⟩` sends it there. This last operation is called a **cut**.

```air
air 4.0;
module @Counter {
  pub def @tick(%x: i8) -> i8 as ^done {
    let %full = eq(%x, 255:i8);
    if %full {
      ⟨%x | ^done⟩
    } else {
      let %next = add(%x, 1:i8);
      ⟨%next | ^done⟩
    }
  }
}
```

LAIR gives each path a name. `br` selects one path; `ret` returns the answer. Integer widths are explicit; `i8` describes eight bits, not signedness.

```lair
lair 4.0;
module @Counter {
  pub fn @tick(%x: i8) -> i8 {
  ^entry:
    %full = eq %x, 255 : i8;
    br %full, ^full(), ^step();
  ^full():
    ret %x;
  ^step():
    %next = add %x, 1 : i8;
    ret %next;
  }
}
```

Try 254, 255 and 0 by hand. The answers are 255, 255 and 1. Unconditionally adding one would give **0** for the second input. A file can parse and type-check perfectly yet implement the wrong counter. That is why each pair has an observable contract as well as a grammar.

## Reading map

1. [Architecture and decisions](ARCHITECTURE.md) — why a calculus and a control-flow graph, and where policy lives.
2. [Shared text conventions](specs/text.md) — how to tokenize either language.
3. [AIR kernel](specs/air.md) — grammar, binding, evaluation and the sequent-calculus interpretation.
4. [LAIR core](LAIR/README.md) — instructions, SSA, branches and verification.
5. [Lowering contract](specs/lowering.md) — a translation that needs no source AST.
6. [Extensions](specs/extensions.md) — how an independent dialect can define meaning without owning the compiler.
7. [Conformance workbook](examples/README.md) — three paired specimens, expected results and rejection tests.
8. [Development and retirement gates](ROADMAP.md) — what must happen before replacing 3.1.

### How to use this draft

**Core** means a requirement within the first design slice, not a claim of implementation. **Proposal** means a direction to test, not accepted grammar. The filenames and headers name the intended major release. Until freeze, compare drafts by repository revision as well as version. There is no new compiler flag or promised compatibility between draft revisions.

The first slice is only integers, direct calls, control flow and traps. It is intentionally small enough to specify from text to observable behavior. It is not the eventual limit of either language. In particular, a universal IR must not confuse “not expressible in this first slice” with “invalid in every source language.”
