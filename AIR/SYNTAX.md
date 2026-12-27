# AIR 4 syntax services

The [AIR](specs/air.md), [LAIR](../LAIR/README.md) and [shared lexical](specs/text.md) specifications define the language. These services inspect the current draft. They do **not** extend the grammar, perform verification, or authorize lowering of a partially parsed file. Use `build/air4 check` for a complete module.

## Try the parser on a single construct

```sh
printf '%s' 'let %x = add(%a, 1:i8);' | build/air4 fragment - air.binding
printf '%s' 'br %p, ^ok(1), ^ok(0);' | build/air4 fragment - lair.term
```

`fragment FILE|- PRODUCTION` calls the normal parser at the selected rule without inventing a module header, a dummy function, a return destination or a final command. The response has the [recovery tree schema](IMPLEMENTATION.md#damaged-files) with a `fragment` root. Leading and trailing trivia are included. A second construct is trailing input, not a second fragment. Bad syntax produces `syntaxValid:false`; an unknown production is a request error. These are the available entry points:

| AIR | LAIR | Contract |
|---|---|---|
| `air.type` | `lair.type` | One supported integer width. |
| `air.parameters` | `lair.parameters` | Typed parameters, including parentheses. |
| `air.arguments` | `lair.arguments` | Parenthesized operands in the selected language. |
| `air.value` | `lair.arg` | A reference or literal. Only the AIR literal carries a type. |
| `air.operation` | `lair.instr` | Right-hand side, no semicolon. Include the instruction type in LAIR. |
| `air.binding` | `lair.binding` | Complete binding including the semicolon. |
| `air.function` | `lair.function` | Complete declaration, optional `pub`. |
| `air.body` | `lair.cfg` | Braced body or CFG. |
| `air.cut` | `lair.term` | One cut or one LAIR terminator. |
| — | `lair.entry`, `lair.block`, `lair.edge` | One entry block, ordinary block or destination with arguments. |

## Inspect an incomplete module

```sh
printf '%s' 'air 4.0; module @m { def @f(%a:i8)->i8 as ^r { let %v = ad' | build/air4 complete -
printf '%s' 'air 4.0; module @m { def @f()->i8 as ^r { <7:i8|' | build/air4 explain -
printf '%s' 'air 4.0; module @m { def @f()->i8 as ^r { trap' | build/air4 repair -
build/air4 outline examples/sum.air
build/air4 lookup examples/tick.air 0
```

`complete`, `explain` and `lookup` accept an optional zero-based byte offset after the file (default EOF). Short ranges in these queries and in repair plans are half-open byte pairs `{start,end}`. They refer to the original bytes, not the canonical formatter output. `printf` avoids an unintended final newline in prefix queries.

- `complete` reports the legal next `expected` terminals and concrete `items`. Use `insert` with `replace` for the edit; `text` is the bare spelling. `blockedAt` means an earlier syntax error prevented reaching the cursor. A comment suppresses completions. The prefix predictor keeps complete words to the left committed and can replace a partial word or unresolved reference. Declaration suggestions are capped at 64 per role. Where a target is uniquely known, `signature` reports the zero-based argument slot, declared parameters and optional function result.
- Suggestions are ranked against up to 32 significant suffix tokens with a separate trivia budget. `suffix:complete` means the continuation matched through EOF, `prefix` means no conflict in the inspected window but not a complete file, and `conflict` means a mismatch. This is token-level guidance, not a checked edit. Unlike repair plans, completion suggestions are not re-lexed as a whole file.
- `explain` shows the predictive stack before the requested token (or the first earlier rejected token), open delimiters, possible lookaheads, rule expansions and the remaining continuation for each choice. An empty expansion is a nullable production. The top eight pending symbols are shown. `selected` refers to the observed token, not the rest of the file. A malformed comment can leave the significant-token prediction intact while `syntaxValid` is false.
- `outline` lists declaration and use token indices, duplicates, unresolved uses and multiline folds. `lookup` shows the token, its delimiter partner if any, its path to the root and binding links. Navigation uses a syntactic name index. It distinguishes AIR join parameters from names available in the initial body, excludes a result from its own RHS, and handles forward calls and block labels. **It does not compute LAIR dominance**; cross-block links and recommendations require independent verification. Incomplete bodies may have missing or ambiguous names.
- `repair` returns zero or more proposed edit sequences. Each returned sequence was applied in memory and the result accepted by the ordinary strict syntax reader. Nothing is written to disk. No type, scope, behavior or intent guarantee is implied. In particular a keyword correction may change the operation. The reader will not choose a new language or version for an unsupported header.

The predictor builds a small table from factored productions only when needed. It computes nullable, FIRST and FOLLOW sets and rejects conflicting alternatives. The cursor follows the actual pending continuation rather than suggesting every possible caller's follow token. This table is not a second acceptance gate: the recursive-descent rules with the explicit AIR body stack remain authoritative. When changing a production, update the Markdown EBNF, parser and predictive grammar together. `tests/grammar.py`, `tests/editor.py` and `tests/incremental.cpp` compare these paths.

Repair prioritizes closing a truncated prefix, diagnostic fixes and punctuation near the first mismatch. A bounded breadth-first search can combine punctuation edits at several failure sites. It explores at most 128 states, four edits deep, with a 65,536-token forward scan budget. A candidate that changes lexical boundaries must still pass the real parser. The full-file validation budget is 48 attempts and 32 MiB of candidate text, at most 32 edits per plan and six returned plans. Suppressed diagnostics disable search. `limited` flags resource cutoffs, not a proof that all other possible edits were considered.

## Patterns, summaries, metrics and rename

```sh
build/air4 match examples/sum.air air.operation 'add($a,$b)'
build/air4 rewrite examples/sum.air air.operation 'add($a,$b)' 'sub($a,$b)'
build/air4 summary examples/sum.air
build/air4 metrics examples/sum.air
build/air4 rename examples/sum.air 93 %count
build/air4 reindent FILE|- [WIDTH]
build/air4 diff FILE|- OTHER
build/air4 merge BASE|- OURS THEIRS
```

`match` returns every structural match with its range and captures. `rewrite` applies the replacement to every match and returns the candidate text, which must parse again through the same production. Patterns are written in the target language's own syntax; a capture hole can carry a sort such as `$x[local]` or `$b[number]`. A template that is not itself valid syntax for the production is rejected with the ordinary diagnostic.

`summary` lists each function's signature and body. `metrics` reports token and tree counts. Neither verifies types or lowers code.

`rename` takes a byte offset inside a declaration or one of its bound uses. It refuses to rename a damaged file, an unresolved or ambiguous name, or a replacement that would change another binding's resolution. The returned `edits` can be applied as a transaction; `text` is the complete candidate.

`reindent` rewrites only leading indentation from the syntax tree, two spaces per level by default or the optional width. It preserves every comment, token spacing, trailing text and the original line endings, including CRLF. A line continuing a parenthesized list is indented one level past its opener. A file whose syntax is not valid is refused, and the result is re-parsed to confirm the significant token sequence and tree kinds are unchanged. Unlike `fmt` it is not a canonical printer: it never drops comments or reflows lines.

`diff` compares two texts on their lossless token streams and reports the minimal bounded edit script as JSON: before-text byte ranges, removed and inserted text, and the changed-token distance. Applying the edits reproduces the target bytes exactly, trivia included. Inputs beyond 4096 tokens or a differing middle larger than 256 tokens per side degrade to one replacement hunk with `"limited":true`; either way the script is ordered, non-overlapping and exact. Ill-formed UTF-8 is refused because JSON strings must carry the removed and inserted bytes losslessly.

`merge` performs a three-way token merge in base coordinates. Non-overlapping edits from both sides are combined, identical edits collapse, and overlapping edits that disagree are listed as conflict ranges while a deterministic candidate text keeps one side. A missing exhaustive diff on either side marks the merge `"limited":true` with a whole-file conflict instead of guessing. Both commands are independent of document validity and never parse AIR or LAIR.

## Editor projections, call graph, lint and spacing

```sh
build/air4 semantic examples/guard.air       # role-aware token classifications
build/air4 select examples/guard.air 110     # nested ranges at a byte offset
build/air4 calls examples/guard.air          # caller/callee edges
build/air4 refs examples/guard.air 110        # declaration and all uses
build/air4 unresolved examples/guard.air       # unresolved/ambiguous name uses
build/air4 lint examples/guard.air           # non-fatal structural findings
build/air4 space examples/guard.air          # JSON spacing edits and candidate text
```

`semantic` returns token byte ranges, a stable classification legend, syntactic roles, declaration modifiers, resolved binding links and the flattened five-integer UTF-16 delta data used by language-server clients; trivia whitespace and EOF are omitted, comments are retained. `select` returns the token and its smallest owning syntax node at the requested byte, followed by every parent through the file; `parentSteps` counts the outward hops from the token owner. `refs` accepts a byte in a declaration or use and returns that binding's declaration and indexed uses; unresolved names remain explicit. `unresolved` lists unresolved or ambiguous name uses in the recovered index. `calls` indexes function declarations and `callee` roles, with per-function caller/callee node lists and recursion flags; ambiguous or missing targets remain explicitly unresolved. None of these projections performs type checking.

`lint` walks the recovered tree and returns sorted advisory findings without changing syntax validity. Current checks cover empty modules, unused joins, continuations only self-referenced from their own body, joins that have no producer cut (they may still be reached by jump), unused parameters/results, literal `if` conditions, literal `eq`/`ult` comparisons and excessive nested bodies. Parser and verifier errors remain separate; lint never upgrades a warning into acceptance or rejection.

`space` rewrites only horizontal gaps between same-line significant tokens. It preserves comments, line breaks, indentation and token bytes, and reports byte edits with the complete candidate. Newline/comment gaps and leading/trailing trivia are intentionally untouched. The result is parsed and compared against the original significant-token sequence, tree shape, fields and roles before it is returned; invalid syntax is refused. This is not a formatter and does not reflow lines.

## Optimization and facts

```sh
build/air4 optimize examples/sum.air
build/air4 facts ../LAIR/examples/guard.lair
```

`optimize` applies the optional metered [AIR-then-LAIR pipeline](specs/optimization.md) and prints canonical LAIR. For AIR input, it first propagates constants and aliases through structured scopes, folds and reassociates total arithmetic, reuses dominating pure expressions, and deletes unused pure bindings without flattening `if` or `join`. It then lowers and performs LAIR-local cleanup plus fact-driven comparison and branch simplification. Calls are never removed. LAIR input skips the AIR pass. `facts` prints unsigned-interval facts used by the LAIR stage, one entry per block. Neither command is used by `check`, `fmt` or `lower`.

## Incremental C / C3 clients

[air4_syntax.h](include/air4_syntax.h) declares the additive `AIR4_2` exports. [tests/document.c](tests/document.c) and [tests/abi.c3](tests/abi.c3) exercise the ABI. The older `AIR4_1` one-shot calls and action numbers are unchanged.

1. `air4_doc_open` copies the input. The document starts at revision zero, even for damaged text. Read `air4_doc_summary` for counts, revision and syntax validity. Keep operations on the same handle serialized.
2. `air4_doc_token`, `air4_doc_node` and `air4_doc_diagnostic` return borrowed, length-delimited views. The token partition includes trivia and exactly one EOF. A node's direct children start at `id + 1`; skip each child's subtree using `subtree_end` until reaching the parent's `subtree_end`. `SIZE_MAX` marks absent indices. The length of an empty slice may be zero with a null data pointer. Do not free borrowed bytes.
3. `air4_doc_position` maps bytes to zero-based line and UTF-16 column; `air4_doc_offset` reverses it. A point cannot split a scalar, surrogate pair or CRLF. Malformed bytes each consume one replacement unit. This differs from the one-based **byte** columns in ordinary diagnostics. Raw edit ranges can split bytes, allowing a client to repair damaged encodings.
4. `air4_doc_edit` accepts a nonempty, ordered, nonoverlapping batch in the **original revision's coordinates**. Insertions at the same point are concatenated in array order. An edit may use a borrowed fix from the current snapshot. Stale revisions and invalid ranges are rejected without invalidating views. A successful transaction advances the revision once, even if syntax is broken; reacquire all indices and views. No semantic state survives an edit.
5. `air4_doc_query` uses `AIR4_DOC_*` identifiers, **not** the `air4_process` action numbers. Query strings are independent allocations released with `air4_free`. `AIR4_DOC_STATUS` includes revision, changed region, production used and retained counts. `air4_doc_close` releases the handle.

### What is actually incremental?

For a valid base the reader first tries a grammar-equivalent leaf replacement, checking both neighboring tokens. A version or `^entry` is not an interchangeable identifier. Otherwise it selects the smallest supported enclosing production with intact exterior tokens. It reparses the exact slice with the original language and enclosing AIR depth. Only a clean, fully consumed fragment with matching boundaries can replace the old subtree. All subsequent spans, token intervals and preorder subtree ends are rebased.

If that fails, or the base was already damaged, the reader reparses the whole grammar. It can still reuse tokens outside the changed lines. It expands the re-lex window for CRLF and old lexical errors, including errors inside comments. Suppression forces a full rescan. The restart rule depends on there being **no multiline tokens**. Adding strings or block comments requires revisiting this assumption before enabling reuse for them.

`retainedTokens` and `retainedNodes` count reused parse records, not shared memory. Snapshots copy the text and rebase flat arrays; they rebuild the navigation and line indices. Worst-case edit time and space are still linear. This is not a rope, persistent tree or incremental verifier. None of these structures are allocated by normal `check`, `fmt` or `lower` requests.
