# Architecture decisions · draft 0.2

## 1. Two file boundaries, not two views of an AST

```text
any source language → chosen front end → serialized AIR   ← handwritten AIR
                                               │
                            resolve declared dialects and lower
                                               │
                                               ▼
                                       serialized LAIR   ← direct SSA producer
                                               │
                                      independent tools
```

The decisive test: write the AIR file, terminate its producer, remove the source tree, then lower it in a fresh process using only the file and its declared dependencies. No resolver objects, implicit prelude, AST node handles, hidden type tables or producer-specific callbacks may be required. Draft core files are closed modules: no external dependencies at all. Future dependencies must be named and versioned; a missing definition must produce a diagnostic, not an invented default.

The existing 3.1 general and low paths can receive source trees separately. That is not the architecture to reproduce. In 4, LAIR is its own language, not an AIR header flag. A direct LAIR producer need not fabricate AIR. An AIR producer need not know how to assign registers or encode an object file.

## 2. AIR has a sequent-calculus kernel, not compulsory mathematical ceremony

Use a single meaning for a computation and its destination. A **producer** offers a value. A **consumer** says what to do with it. A **command** brings them together. Structured notation such as `let` makes common cases easy to read; it must elaborate to a specified core action, not acquire separate semantics in each tool. We start with a call-by-value fragment and named local continuations. A lazy language can later describe suspension explicitly; it must not silently change the meaning of an existing cut.

The design is inspired by λ̄μμ̃ but does not claim that this first fragment implements the entire calculus. In particular a local continuation is not yet a heap value, a resumable handler or a multi-shot continuation. Adding those requires explicit capture, lifetime and answer-type rules. We will not infer them from the shape of a label.

## 3. AIR searches locally; LAIR uses extended SSI and regions

AIR owns high-level transformations. Use RVSDG-inspired semantic regions to delimit value and effect dependencies, and temporary typed e-graphs for selected pure expressions. LAIR owns path refinements and concrete placement. Use a sparse extended-SSI view and an RVSDG-inspired region index over one block graph. Neither layer maintains a separate Sea of Nodes representation. [Optional work has one shared budget](specs/optimization.md); the direct translation requires none of these views.

### Why the LAIR file still uses block arguments

In static single assignment (SSA), each local name has one definition in the text. A loop can execute that definition many times. Different incoming values are supplied as block arguments rather than by a separate list of phi instructions. This is a good fit for lowering continuations: a call of a local continuation becomes an edge to a block.

LAIR targets roughly the abstraction level of modern LLVM IR, not LLVM's particular grammar, undefined behavior or implementation APIs. Neither reading nor verifying these files should require a specific external compiler. Target-dependent facts such as address size cannot be inferred from the reader's machine. They are out of the first slice.

## 4. Separate meaning, representation, evidence and policy

| Question | Example | Who answers it? |
|---|---|---|
| Meaning | Does overflow wrap or trap? | The operation specification. |
| Representation | How many bits encode the value? | The lowering contract and, when needed, an explicit layout. |
| Evidence | Is this access in bounds? | A checkable derivation, an assumption or an unresolved obligation, kept distinct. |
| Policy | Should an unresolved bound trigger a check or a build refusal? | The selected front end or user policy, subject to the operation's meaning. |

For example, a source value known to be an `i32` and not a boolean may keep its 32-bit representation. The complement of `bool` on its own does **not** imply a width. Erasing a predicate requires a representation decision. Eliminating a bounds check requires evidence about that access. Neither grants the other.

An optional discipline can impose stronger requirements on its own programs. Importing a library does not grant that library control over unrelated modules. Unresolved evidence cannot authorize optimizations. If the chosen operation promises a checked access, retaining a check is a legitimate fallback; silently substituting an unchecked access is not. A different front end may define a different source language, but it must say what it means using the declared IR contract.

## 5. Where design choices may change

The two independent verifiers check their own languages. Neither proves equivalence of an arbitrary translation. Use paired observations to test the lowering separately. Source-span metadata can improve a diagnostic but must never be required to reconstruct control flow. Generated names are not semantics. An optimization may change the graph if it preserves the selected contract, including traps and divergence.

No backend, runtime, Pfront changes or migration are part of this draft. Explore new syntax here while 3.1 continues to serve current users. Do not retrofit experimental 4.0 forms into the 3.1 reader.
