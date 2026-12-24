# .pieh — Pride Native Headers (design spec v0, proposal)

> **PARKED — 2026-12-24.** The owner asked whether C-style headers are
> redundant or worth building before v0.0.1. Measured against the tree, the
> native alternative already exists, half-built, with 0% adoption — so this
> design is parked in favour of that track. What decided it:
>
> 1. **`pub` already ships.** `parse_decl` accepts contextual `pub` on 13
>    declaration kinds (`NF_PUB` = "exported from its module");
>    `pfront_sema.c3` enforces cross-module access (E3050) and
>    private-type-in-public-signature leaks (E3051, enforced even in
>    permissive mode) behind `--strict-vis`. Nothing in the corpus uses it:
>    sampled files are 100% non-pub references (fmt 345/345, vec 157/157,
>    tokei/main 55/55). Principle #5 below (header membership = the export
>    list) would collide with this finished-but-unadopted mechanism — two
>    export stories is worse than one.
> 2. **The contract is now derived, not hand-written:** `pfrontc
>    --emit-api` prints the parsed tree's signatures, attributes and
>    visibility with bodies omitted — a view that cannot drift from the
>    impl because there is no second copy of the signatures to disagree
>    with. That removes the need for the conformance checker (E-PH003/004):
>    drift becomes unrepresentable rather than detected.
> 3. **The motivating C-binding pilot needed no new file kind:** a bodyless
>    `#extern` declaration in a plain `.pie` already compiles, and
>    `examples/tokei/c.pie` now replaces the four copy-pasted `printf`
>    declarations behind `use c`.
> 4. **Phases 2–3 remain valid later:** fingerprinting and separate
>    compilation still apply once the backend exists — but their boundary
>    should derive from `pub` (and the emitted interface), not from a
>    hand-written `.pieh`, and Phase 3 needs new AIR syntax, which is
>    frozen pending owner discussion (`OWNER_ANSWERS.md`).
>
> The proposal below is preserved verbatim for the record. If a
> hand-authored contract file is still wanted after `--emit-api` and the
> `--strict-vis` adoption track have lived with the codebase, revisit it
> then with evidence.


_Status: PROPOSAL, designed 2026-12-24 for the owner. Not implemented.
Grounding: keyword audit of `pfront_lex.c3` — `export`, `extern`,
`inline`, `macro` are already reserved; `opaque`, `abi`, `repr`, `pub`
are FREE (not keywords anywhere). This design spends the free words and
reuses the reserved ones; it invents no `pub`/`private` syntax._

## 0. The name

Candidates:

| Extension | Verdict |
|-----------|---------|
| **`.pieh`** ✅ recommended | `.pie` + `h`. Instantly understood ("the header facet of a .pie module"), same lexer/parser family, tooling globs `*.pie*` catch it for highlighting. Pronounced "pie-aitch". |
| `.pnh` | Short, brandable ("Pride Native Header"), but cryptic — reads as an abbreviation of nothing, harder to discover, easy to confuse with unrelated formats. Pure taste; no technical advantage. |
| `.ph` | Collides with pH/PHP-adjacent expectations. No. |
| `.prh` / `.piah` | Worse on both axes. No. |

**Decision needed (owner): `.pieh` vs `.pnh`.** `.pieh` is the engineering
pick; `.pnh` is the branding pick. Either is one-line change in the loader.

## 1. Principles (what makes it Pride-native, not C-copied)

1. **A header is a module facet, not a text inclusion.** No preprocessor,
   no `#include`, no include guards, no macro leakage, order-independent.
   `use vec` loads the interface facet of module `vec`; names stay qualified.
2. **Hand-authored, like `.h`.** The `.pieh` file is the human-written API
   contract — the source of truth for "what this module promises."
   (A `--emit-header-stub` generator may draft one from an impl, but the
   checked-in `.pieh` is canonical. This reverses the earlier
   generated-header idea, per owner direction 2026-12-24.)
3. **Pairing by stem.** `vec.pieh` + `vec.pie` in the same directory are
   ONE module (`mod vec` in both). The loader pairs them; a `.pieh`
   without a `.pie` is a valid header-only module (C bindings, extern libs).
4. **Declaration-only, parser-enforced.** Same lexer, same parser, with a
   mode flag. Bodies are a *parse error* in a header (except the two
   marked exceptions in §3) — not a lint, not a convention.
5. **Everything in the header is exported; nothing else is.** No `pub`
   needed inside a `.pieh`. In the `.pie`, any declaration not listed in
   the header is module-private. The impl cannot export beyond the header.
6. **The compiler checks conformance.** Header/impl signature match is a
   hard gate (the anti-drift mechanism C lacks). Every header declaration
   needs exactly one impl or an `#extern` binding.
7. **ABI is explicit.** Layout promises and a version/fingerprint live in
   the header. Changing a non-opaque layout is a breaking change the
   compiler can *detect*, not discover at link time.

## 2. Grammar sketch (header mode)

```ebnf
header_file = { header_decl } ;
header_decl = mod_decl
            | abi_decl                      -- abi pride/1
            | use_decl                      -- imports allowed, namespaced
            | type_decl                     -- struct (full or opaque), enum,
                                            --   alias, union, newtype
            | fn_sig                        -- signature only, NO clauses
            | effect_decl | interface_decl  -- declarations are API
            | dialect_decl                  -- opcodes/regions are API
            | const_decl                    -- literal value IS the API
            | extern_decl                   -- static storage, no initializer
            | header_meta_def               -- rewrite/pgen definitions (§3)
            | header_inline_def             -- #inline generic bodies (§3)
            ;

fn_sig   = "fn" ident [generic] ":" type "->" type [effects] [attr*] ;
           -- identical surface syntax to impl signatures;
           -- a following "|" clause in header mode = error E-PH001

opaque   = [ "opaque" ] ("struct" | "type" ident "=" "struct") ... ;
           -- `opaque` is a free word today → new contextual keyword.
           -- fields hidden from importers; impl completes the type.
```

### Example — `vec.pieh` (header) beside `vec.pie` (impl)

```pride
-- vec.pieh — hand-authored API contract
mod vec
abi pride/1

opaque struct Vec<T>

struct Handle
  raw : ptr
  len : usz

fn push : (*Vec<T>, T) -> () ! [Alloc]
fn len : *Vec<T> -> usz
fn with_cap : (usz, usz) -> *Vec<i64>

const MAGIC : u64 = 0x5645_4343   -- wait, illustrative hex; value folds at use sites
effect Tick   -- (example only; effects usually live in owner modules)
```

```pride
-- vec.pie — implementation; conformance-checked against vec.pieh
mod vec

struct Vec<T>                -- completes the opaque declaration
  data : *[T]
  n    : usz
  cap  : usz

fn push : (*Vec<T>, T) -> () ! [Alloc]
  | (v, x) -> ...            -- body allowed HERE

fn helper : i64 -> i64       -- not in header → module-private, invisible outside
  | x -> x * 2i64
```

### C-binding header (the printf dedup that motivated this)

Today `fn printf : (ptr, ...) -> i32 #extern("printf") #cc(c)` is
copy-pasted into 4 tokei files. As a header-only module:

```pride
-- c.pieh
mod c
abi pride/1

fn printf : (ptr, ...) -> i32 #extern("printf") #cc(c)
fn malloc : usz -> ptr #extern("malloc") #cc(c)
fn free : ptr -> () #extern("free") #cc(c)
```

Consumers write `use c` once. No impl file needed — `#extern` *is* the impl.

## 3. The two legal "bodies" in a header (Pride-specific, unlike C)

1. **Generic/`#inline` definitions** — Pride monomorphises generics in the
   frontend (`theory_poly.c3`), so—exactly like C++ templates in `.hpp`—a
   generic body must be visible at instantiation. A header may contain a
   *generic* fn **with clauses** iff marked `#inline` (existing attribute,
   `x07_meta_attrs.pie`). Semantics: header definition, instantiated per
   use site; in a future separate-compilation world, duplicates are
   discarded at link (vague-linkage style).
2. **Meta definitions** — `rewrite` rule sets and `pgen` matchers *are*
   their bodies (lhs `↦` rhs), and consumers apply them at their own
   `|>` sites. Exported MSP definitions are therefore legal header
   content, like declarations. Dialect *declarations* (`dialect/opcode`)
   are API; `irdl` lowering maps are backend-facing and stay in the impl.

Non-generic fn clauses, statements, mutable-global initializers in a
header = hard errors.

## 4. Conformance, fingerprint, errors

- **Fingerprint**: canonical hash over exported signatures + const values
  + layout attrs (`#packed/#align`) + opaque markers + `abi` version,
  computed by the compiler — never hand-written in the file. Recorded in
  compile artifacts (future: AIR module metadata). Consumer-vs-impl
  fingerprint mismatch = stale-header error, even across separate compiles.
- **Opaque types**: layout excluded from fingerprint and from importers;
  removing `opaque` (i.e. publishing layout) is itself a fingerprint change.
- **Diagnostics** (new E-PH* family proposed):
  - `E-PH001` body in header (fn clause / statement / initializer)
  - `E-PH002` header declaration with no impl and no `#extern`
  - `E-PH003` impl signature ≠ header signature (show both spans)
  - `E-PH004` impl exports a name absent from the header
  - `E-PH005` consumer touches fields of an opaque type
  - `E-PH006` stale fingerprint (header changed since consumer compiled)

## 5. Implementation phases (parallel track with the backend)

| Phase | Work | Depends on |
|-------|------|-----------|
| 0 | Spec freeze (this doc, owner decisions below); parser `HEADER` mode; E-PH001 corpus tests | nothing |
| 1 | Loader pairing (`use vec` → `vec.pieh`+`vec.pie`); conformance checker impl↔header (E-PH002/003/004); `c.pieh` pilot replacing the 4 printf copies | Phase 0 |
| 2 | `abi` line + fingerprint computation + `--check-header`, `--fingerprint` CLI; opaque enforcement (E-PH005) | Phase 1 |
| 3 | Separate compilation: consumer compiles against `.pieh` alone; AIR gains external-module declarations; linker matches fingerprints (E-PH006) | backend |
| 4 | Tooling: `--emit-header-stub`, LSP go-to-def into headers, C-`.h` subset importer → `.pieh` | Phases 1–3 |

Phases 0–2 are pure frontend work — runnable in parallel with backend
iterations, and they *de-risk* the backend (per-module AIR objects in
Phase 3 need exactly this boundary).

## 6. Open decisions for the owner

1. Extension: `.pieh` (recommended) vs `.pnh`.
2. Pairing: same-stem same-dir always, or allow `use vec` with header in
   an `include/` root separate from impl root? (Same-stem v0 recommended.)
3. Generic bodies: `#inline`-in-header (recommended) vs impl-only bodies
   with whole-program monomorphisation forever.
4. `abi` versioning: `abi pride/1` (ABI-generation counter) vs semver
   per module (`abi vec/2.1`)? Generation counter recommended for v0.
5. Default values in header fn signatures? (Rust-style defaults affect
   fingerprint; recommend NO in v0.)
6. Should `mod x` inside a header be allowed to differ from file stem
   (path-based modules like `mod os.linux`)? Recommend: stem must match
   last segment of the `mod` path, like today's file resolution.
