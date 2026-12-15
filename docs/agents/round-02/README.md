# Round 02

Five units. Three fix real defects found while preparing the large-project cards;
two write large programs to find more.

| file | type | in one line |
|---|---|---|
| `agent-006.md` | bug | multi-parameter functions are silently mis-parsed; error points at the body |
| `agent-007.md` | bug | `p.p.T` — the nested wrapper the round-01 fix does not reach |
| `agent-008.md` | bug | named alias (`UserId`) and negated (`!T`) types in value position |
| `agent-009.md` | project | an 800–1500 line interpreter |
| `agent-010.md` | project | an 800–1500 line effects-driven event system |

Supporting files, and **why they exist**:

- `skeleton.pie` — 108 lines, `errors=0`, 13 functions, `verify-low: 0 error(s)`.
  Every construct the large-project units may use. They start from this.
- `feasibility-example.pie` — 379 lines, 65 functions, `verify-low: 0 error(s)`.
  Proof that the 800-line target is reachable and a style reference.

## Why the two project cards ship code

Round 01's lesson: agents spend their budget discovering language rules that the
repository does not state anywhere. Four rules blocked every large program:

1. multi-parameter functions need **both** a tuple type and a tuple pattern
2. enum payloads are **i64-valued** — structs must be boxed behind `*T`
3. higher-order code passes functions **by name**; `|x|` in a `let` does not parse
4. `.len` needs `type Str = str`; it is refused on a raw `str` local

Rule 1 is agent 006's unit. Rules 2–4 are permanent facts about the language, so
they belong in the cards rather than in an agent's afternoon.

## Numbering

Continues from round 01 (`001`–`005`). Round 03 starts at `011`. A rerun keeps its
number with a `-r2` branch suffix.
