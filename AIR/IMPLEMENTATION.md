# AIR 4 implementation map

C++23, standard library only. All code lives here, independently of the 3.1 build.

| Path | Responsibility |
|---|---|
| `include/air4.h` | Versioned public C ABI for C3 and other hosts. |
| `src/ir.hpp` | Private module, typed values, lexical bodies, CFG blocks and transfers. |
| `src/syntax/{source,unicode,token,lexer}.*` | UTF-8, byte spans, line map, token definitions, pull-based lossless scanning. |
| `src/syntax/{read,cursor,parser}.*` | Request entry points, token cursor, syntax trace and synchronization. |
| `src/syntax/{module,values,instructions}.cpp` | Header, declarations, lists, scalar operations and shared transfers. |
| `src/syntax/{air,lair}.cpp` | Explicit AIR body stack and LAIR block/terminator grammar. |
| `src/syntax/{suggest,delimiters}.cpp` | Contextual spelling suggestions and delimiter recovery. |
| `src/syntax/{tree,index}.*` | Concrete syntax tree, navigation, syntactic roles and JSON serialization. |
| `src/syntax/{document,coordinates,fragment,reparse,relex}.*` | Owning snapshots, fragment parsing, edit boundaries, subtree splicing and token reuse. |
| `src/syntax/{grammar,predict,explain,complete}.*` | Prefix prediction, grammar traces and suffix-ranked terminal suggestions. |
| `src/syntax/{names,navigate,signature}.*` | Syntactic scopes, token navigation, outlines and argument positions. |
| `src/syntax/{repair,search}.*` | Checked edit plans, bounded punctuation search. |
| `src/syntax/{pattern_lexer,pattern,matcher,rewrite}.*` | Pattern templates with typed capture holes, structural matching and checked rewriting. |
| `src/syntax/{summary,metrics}.*` | Deterministic JSON projections of declarations, statements, blocks and tree counts. |
| `src/syntax/reindent.*` | Leading-whitespace-only reindentation from the recovered tree; preserves comments and line endings. |
| `src/syntax/diff.*` | Bounded token-level diff over lossless token streams and a three-way token merge in base coordinates. |
| `src/syntax/rename.*` | Scope-aware identifier rename with full reparse and index comparison. |
| `src/syntax/{batch,reparse}.*` | Multi-island edit splicing into the existing tree. |
| `include/air4_syntax.h`, `src/syntax/host.cpp` | Native syntax views, revisioned edits, JSON queries and fragments. |
| `src/syntax/{ebnf,automaton,alphabet,rules,lr,stream,stack,witness,guard}.*` | Independent DFA lexer and LR recognizer built from the Markdown EBNF, with streaming chunks. |
| `src/air_optimize.cpp`, `src/optimize.*` | Optional metered structured-AIR pass followed by LAIR cleanup/facts behind `air4 optimize`; never runs on the default path. |
| `src/facts.*` | Forward unsigned-interval facts for verified LAIR: branch refinements, block-parameter hulls, loop widening and work metering. |
| `src/verify.cpp` | Shared signature and width checks, AIR lexical scopes, LAIR SSA availability. |
| `src/lower.cpp` | Reference AIR → LAIR transformation. |
| `src/write.cpp` | Canonical text for either language. |
| `src/api.cpp`, `src/main.cpp` | C boundary and CLI client. |
| `tests/` | C linkage and executable conformance tests. |
| `src/cbackend.cpp`, `src/cbackend_main.cpp` | AIR 4 → C for the scalar-integer subset that has one, and a refusal by name for everything else; `air4c` prints the C, one `uint64_t` function per AIR function. |
| `tests/cbackend_refusal.cpp` | Pins the refusal table: one module per construct the subset does not cover, including the ones a `.air` file cannot easily spell (`asm`, `calli`, a multi-result binding, an unlowered transfer), each required to name its construct. |
| `tests/aireval.cpp` | Evaluates one function of an emitted program over an argument sweep: lowers the text, then runs it with the optimizer harness's independent oracle. The only way to compare two emitter shapes on RESULTS (and on dynamic step count) instead of on text; `make aireval-tool`. |

## The C backend

`air4c` writes one C translation unit for the part of AIR 4 that is the same on
every machine it could be compiled for: integer arithmetic on values of a known
width, direct calls, the four transfers, and traps. It is not a compiler for the
language, and it does not pretend to be: a module is either translated in full
or refused in full, and the refusal names the construct that caused it. Silent
partial support would be worse than none, because a translated module that
dropped an effect would look like an answer.

| Translated | Why it is in the subset |
|---|---|
| `add sub mul and or xor shl shr sar slt ult eq` | Widths are explicit and the result is defined by masking, exactly as `tests/aireval.cpp` defines it. |
| `trunc zext sext` | Widening and narrowing of a value whose bits are known; no memory is involved. |
| `select` | A choice between two values the block already computed, with the interpreter's `!= 0` test. |
| `call @f(…)` | A direct call to a function this module defines or declares extern with the same scalar signature. |
| `⟨value \| ^dest⟩`, `return`, `jump`, `if`, `trap` | The four transfers, including block parameters: an edge assigns its arguments, then jumps. |

Everything else is refused by name, and each refusal has the same reason: the
target the C is compiled for is not the machine the interpreter models.

| Refused | The reason in the message |
|---|---|
| `load vload store vstore stack addr gptr` | The interpreter's cell map is not a target memory model. |
| `asm` | Inline assembly is the target's language, not AIR's. |
| `calli`, function pointers | The callee is a value, and a C function pointer needs a signature per call site. |
| `f32 f64` and pointer-width values | The subset carries integers of a known width; floats and pointers have no interpreter-defined bit pattern. |
| globals, variadics | Neither has a cell-per-call model to translate into. |
| `if`/`join`/`cut` in AIR form | The backend takes LAIR: `air4c` lowers first, so these reach it as blocks and jumps. |
| a call to an `extern` function | There is no body to link against, so the C would not compile; saying so here is better than a link error later. |
| a binding with extra results | Extra results are asm output lists, and zeroing them would be a silent wrong answer. |

The emitted C keeps one `uint64_t` per AIR value, pre-masked the way the
interpreter keeps it, and one label per block. An edge assigns the destination's
parameters before it jumps, which is what "block arguments" mean once the text is
gone. Values are never assumed to be in range: `air_shl` and friends take the
width as a parameter and reproduce the interpreter's rule that a shift at or past
the width is zero rather than undefined, and a trap is a `setjmp`/`longjmp` pair
so it can cross the C frames of the calls in between.

`tests/cbackend.sh` judges it. It compiles the generated C with
`-Wall -Wextra -Wpedantic -Werror` and runs every case in
`tests/cbackend/cases.tsv` twice: once through the generated program, once
through `build/aireval`. The two printed lines must be identical, which makes the
gate a differential test between two implementations of the same semantics rather
than a record of either one. It compares 1227 calls over 11 modules — the AIR
examples, the same three programs in LAIR (the path with no lowering), the
backend's own fixtures, and the arity fixture — and a floor file (`800`, ratchet
only) catches a change that quietly stops covering cases. Cases that also carry a
literal carry arithmetic written out by hand, including the values
`examples/README.md` publishes and both exhaustive `i8` sweeps (256 inputs each
for `@tick` and `@checked_square`); `@digits(999999) = 54` is a literal only,
because the interpreter's step budget cannot reach the answer.

The gate also refuses to be vacuous. `--self-check` runs it against two
deliberately wrong backends (`tests/cbackend/fake/`): one answers `0` to
everything with the right labels, the other claims to translate everything. Each
must be rejected, for its own reason, or the gate fails. The census at the end
requires every AIR 4 and LAIR module in this tree to be translated except the
four negative controls (`tests/cbackend/refuse_{memory,float,ptr,extern}.air`),
each of which must be refused by name with no output written.
`tests/cbackend_refusal.cpp` covers the rest of the table from C++ directly.

An owning module stores names as strings and child bodies as indices into a per-function arena. No references into the caller's input survive a request. AIR and LAIR share scalar instructions, not control semantics: the reader builds lexical bodies for AIR and labeled blocks for LAIR. Verification annotates AIR with operand widths for lowering. Check the resulting graph again independently. No optimization data structures on this path.

## Inspecting syntax

The CLI buffers the input once. The parser pulls tokens from the same lexer for all actions. A four-entry window holds the current significant token plus up to three more, enough to distinguish `^target():` from `^target();` during LAIR recovery. Comments and whitespace do not occupy window entries. Ordinary parsing never materializes the full token stream. This is bounded **token lookahead**, not constant total memory: the input and line map still scale with the file.

`check`, `fmt` and `lower` build owning IR, not a concrete tree. `diagnostics` retains neither; it discards completed bodies, blocks and bindings. `tree` and `recover` retain the original token stream and syntax nodes, not owning IR. They allocate an additional navigation index and the JSON output can be much larger than the input. Syntax recovery never implies acceptance. The reader discards a failed module before verification. Recovery synchronizes at list separators, statements, sibling bodies, blocks and declarations; a broken header can stop parsing immediately rather than guessing a language.

| CLI / action | Successful output |
|---|---|
| `tokens` / 3 | Array of `{kind,text,range}` including whitespace, comments and final empty EOF. Concatenate `text` to reproduce the input. Only lexical errors fail this request. |
| `tree` / 4 | `{tokens,nodes}` for syntactically valid text, even with unresolved names. A lexical or parse error fails the request. |
| `diagnostics` / 5 | Array of syntax diagnostics, **not** verifier results. Status OK even on malformed input. An empty array means it parsed. |
| `recover` / 6 | Best-effort `{syntaxValid,diagnostics,diagnosticOwners,tokens,nodes}` for editors. Status OK also on malformed input. |

A range is `[start,end)`; each point has a zero-based `byte` offset and one-based `line` and byte `column`. CRLF counts as one newline, as do lone CR and LF. The reader rejects malformed UTF-8 and embedded NUL even in comments. Diagnostics have `code`, `message`, `range`, optional `note` (message and range), and optional `fix` (replacement text and range). Empty replacement deletes; empty range inserts. Suggestions are local, not automatically applied or guaranteed to resolve other errors. Reports are ordered by byte offset, including when lexical lookahead discovers a later error first. At most 32 are returned, plus `S099` if more were suppressed. `L` codes come from the lexer, `P` from the parser.

Tree indices are zero-based. Node 0 covers the entire file. Each node has a production `kind`, source `range`, token interval `[firstToken,endToken)` and ordered `children` (node indices). Non-root nodes add `parent` and `field`: for example an `if` has `condition`, `then`, `else`; a `join` has `parameters`, `continuation`, `initial` in source order. A token's `owner` is its innermost node. Paired delimiters have a `partner` token index. Selected tokens have a syntactic `role` such as `callee` or `parameter-name`; this does not establish that a name resolves. The JSON schema is a draft, not a frozen serialization of compiler internals.

### Queries, patterns, summaries and rename

The document API adds these queries on the current snapshot:

- `AIR4_DOC_OUTLINE`, `LOOKUP`, `EXPLAIN`, `COMPLETE` and `REPAIR` expose the services in [SYNTAX.md](SYNTAX.md).
- `AIR4_DOC_SUMMARY` projects each function's name, parameters, result and body. AIR bodies list `statements`; LAIR bodies list `blocks`. A damaged file still produces JSON with `syntaxValid:false`, so a client can show what survived.
- `AIR4_DOC_METRICS` reports token, comment, newline, node, binding, block, control and error counts plus maximum depth. Counts describe the recovered tree only.
- `AIR4_DOC_SEMANTIC_TOKENS` produces byte-ranged token classifications and roles; `AIR4_DOC_SELECTION_RANGE` returns nested owner ranges at a byte offset.
- `AIR4_DOC_CALL_GRAPH` projects function declarations and call edges from the name index, including caller/callee sets and recursion flags; unresolved edges are retained. `AIR4_DOC_REFERENCES` resolves the binding at a byte and lists its declaration and uses, or returns an explicit unresolved-name result. `AIR4_DOC_UNRESOLVED_NAMES` enumerates names without a unique visible declaration, including ambiguous duplicate spellings.
- `AIR4_DOC_LINT` returns sorted, non-fatal structural findings over the recovered tree.
- `air4_doc_space` proposes whitespace-only edits, preserving comments, newlines and indentation. It reparses the candidate and checks significant token spellings, tree shape, fields and roles before returning the JSON edit list and text.
- `air4_doc_pattern(doc, production, pattern, replacement, out)` matches or rewrites inside one production. Capture holes are written `$name` or `$name[sort]`; the pattern is parsed as real syntax after substituting a representative for each hole, so the holes must fit the declared sort. Declared sorts are `op`, `number`, `local`, `global`, `type`, `dest` and `value`. A rewrite is parsed as full text through the production and the resulting fragment is spliced, then re-read; a replacement that introduces a comment, a second token or a different arity is rejected. Matching is structural, not textual.
- `air4_doc_rename(doc, byte, replacement, out)` renames one bound declaration and every use linked to it by the name index. `byte` may point at the declaration or any bound use. The replacement must be one token with the original sigil. The candidate is reparsed, the tree shape must match, and the complete name index must agree, so a collision or shadowing change is rejected.

`air4 optimize FILE|-` runs the optional [AIR-then-LAIR pipeline](specs/optimization.md) on verified input. AIR input gets a structured pass before lowering; LAIR input skips directly to the LAIR cleanup. Work and scratch-space budgets are metered per pass; exhaustion discards that pass's candidate. The default `check`, `fmt` and `lower` paths do not call optimization. The LAIR stage derives the range facts below from the verified graph: a comparison proven constant folds, and a branch on a proven bit becomes a jump. Facts are discarded after the pass; nothing caches them between runs.

`air4 facts FILE|-` prints the facts for every function of a verified module (AIR input is lowered first). This is an inspection view of the analysis, not a verifier result.

### Range facts

`Facts` computes inclusive unsigned intervals over a verified LAIR function. Each reachable block entry records a range for every value available there: a function parameter starts at its full width, an instruction result gets the interval its operands imply, and a block parameter takes the interval hull of the edge arguments that reach it. A comparison that names a constant compares the other operand with it; along the outgoing edge selected by that comparison, the tested operand is narrowed to the matching half of its domain. On a merge, intervals are joined by hull, so a block reached from two differently narrowed edges gets the wider interval, never one arm's. A repeated edge that changes a value widens that value to its full width: an interval union over a loop counter would not converge, and no fact may depend on an unchecked back-edge. An unreachable block has no facts, and a condition already proven constant enables only the edge it selects.

The analysis is metered. If the work allowance runs out mid-pass, every query answers unknown rather than exposing a partial environment. Widths come from the verifier: an arithmetic result is bounded using the modular rules for `add`, `sub` and `mul`; only results that cannot wrap keep a narrow interval.

### Damaged files

For valid syntax, `recover` returns the same tokens and nodes as `tree`. On failure, inspect `syntaxValid` first. A recovered production may be incomplete. `error` nodes cover tokens skipped to resume at a grammar boundary; `unparsed` covers a remaining suffix when recognition stops. Missing punctuation is reported as a zero-width insertion, not a fabricated source token. Only delimiters in the same production are paired. `diagnosticOwners[i]` is the node owning the first byte of diagnostic `i`, or the preceding byte for an insertion when available. This is an anchor, not a claim about the cause of the error.

The scanner still consumes the suffix after a bad header or exhausted diagnostic budget. Ill-formed UTF-8 cannot be represented directly in JSON strings. `text` substitutes U+FFFD for invalid bytes; if `rawHex` is present it encodes the **entire original token**, including any valid bytes. A byte-exact reconstruction from the JSON object `doc` is:

```python
original = b''.join(bytes.fromhex(t['rawHex']) if 'rawHex' in t else t['text'].encode('utf8')
                    for t in doc['tokens'])
```

### Syntax regression gates

- `make test`: `tests/syntax.cpp` compares pull lexing with the archived stream, syntax-only and owning parser diagnostics, node ownership, delimiter symmetry, truncations, all single-byte values in two contexts, long magnitudes, wide graphs and the AIR depth limit. `tests/inspect.py` checks the JSON API and the distinction between accepted syntax and verified IR.
- `tests/grammar.py` (included in `make test`) reads the actual Markdown EBNF for both languages and the common type/parameter rules. It independently tokenizes with regular expressions, computes possible parse endpoints and compares full-file acceptance through the C ABI. Fixed seeds exercise every current production and explicit choice, then deletions, duplication, replacements and multiple simultaneous edits. This is bounded testing, not a proof of grammar equivalence. The test harness uses Python's standard library; the CLI and shared library do not.
- `tests/incremental.cpp` compares an edited snapshot to a fresh parse of the same bytes, including all indices and JSON diagnostics. `tests/editor.py` exercises each fragment entry, checks predictive transitions across the six examples, and applies returned repair plans before checking syntax again.
- `make -j4 test-syntax-coverage` builds a separate GCC-instrumented copy under `build/gcov`, runs `make test`, checks that every syntax `.cpp` ran and counts distinct gcov source lines (including header definitions). This is line coverage, not branch coverage or proof of reachability.
- `make test-syntax-sanitize`: builds both C++ syntax and incremental probes separately with AddressSanitizer, UndefinedBehaviorSanitizer and standard-library assertions. Does not replace the regular library.
- `make syntax-scale`: creates a temporary AIR module with 150,000 bindings and measures peak resident memory and wall time per Linux child process for `diagnostics` and `check`. For comparisons run `python3 tests/scale.py --bindings 150000 /path/to/baseline build/air4`. Use identical build flags and the same machine. No timing threshold or generated workload is checked in.

## Calling from C3

The Linux shared library `build/libair4.so` keeps the two original functions versioned `AIR4_1` and adds the [syntax document API](SYNTAX.md) under `AIR4_2`. [The header](include/air4.h) is the ABI contract. The caller provides a borrowed buffer and byte length, not necessarily a C string, plus a pointer to an output pointer. C3 declarations:

```c3
extern fn int air4_process(int action, char* source, usz len, char** output);
extern fn void air4_free(char* text);
```

Actions 0/1/2 are check/format/lower. A zero status means success; 1 is invalid input or request, 2 internal failure. On success check returns a null pointer, while format and lower return NUL-terminated text. On failure the output is a diagnostic if available. Release it with `air4_free` in either case. The caller retains its input. No C++ exceptions, allocator types or AST pointers cross the ABI. Link against `-l air4`; see [the C3 smoke test](tests/abi.c3) and `make test-c3` for an actual client.

Diagnostics count columns in bytes starting at 1. The reference reader currently has a protective budget of 256 nested AIR bodies; exhausting it is a reader limitation, not a language rule. The LAIR graph and dominance walks use explicit stacks. The direct translator deliberately does not try to reproduce block spellings in handwritten LAIR. Compare observable results, not generated labels.
