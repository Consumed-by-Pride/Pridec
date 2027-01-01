#!/usr/bin/env bash
# pfront regression suite.
#
# Each case is a .pie file plus an EXPECT_<name> line giving the number of
# diagnostics the case should report in its OWN file. Cases that are supposed
# to produce errors (type cycles, non-exhaustive matches) assert the count,
# so a silent regression to "no diagnostics" fails the suite.
set -u
cd "$(dirname "$0")/../.." || exit 1
source tests/harness/pfront_case.sh
# PFRONT_BIN lets a caller point the suite at a stub (see the self-test in
# tests/pfront/selftest.sh); PF_BIN is honored for backwards compatibility.
# It defaults to the tree's compiler so `make test-pfront` is unchanged.
BIN=${PFRONT_BIN:-${PF_BIN:-./pfrontc}}
[ -x "$BIN" ] || { echo "build ./pfront first"; exit 2; }

declare -A EXPECT=(
  [01_match_inline]=0        # match arms on one line, `|` not bitwise-or
  [02_bitor_in_arm]=0        # `a | b` IS bitwise-or inside a clause body
  [03_continuation]=0        # trailing-operator line continuation
  [04_let_block_init]=0      # `let n =` + indented if/else block
  [05_then_brace]=0          # `then { ... } else { ... }`
  [06_if_then_multiline]=0   # `if c then` / `else` at hanging indent
  [07_crossmod]=0            # cross-module `use` resolution
  [08_typecycle]=2           # two mutually recursive by-value structs
  [09_nonexhaustive]=0       # warning only, not an error
  [10_consteval]=0           # BASE*4 folds across const references
  [11_const_divzero]=1       # div-by-zero in a const IS an error
  [12_utf8_cols]=2           # two unresolved names; checks UTF-8 caret alignment
  [13_typemismatch]=0        # permissive by default; see STRICT block below
  [14_arity]=0
  [15_array_cycle]=1         # struct holding [Self; N] IS infinite-sized
  [16_cast_trunc]=0          # `300 as u8` folds to 44, no diagnostic
  [17_recursion]=0           # mutual + self recursion, 3 dead functions
  [18_flow]=0                # nested loops, depth 2, no missing return
  [19_selfinit]=1            # `let x = x + 1` -> resolver reports unresolved
  [20_do_block]=0            # `while c do { ... break ... }` body must attach
  [21_nested_init_if]=0      # `let q = if/else` must not swallow the next `let`
  [22_visibility]=0          # only the pub symbol is referenced
  [23_kw_field_name]=0       # `JitMemory { region: ... }` -- `region` is a keyword
  [24_kw_module_type]=0      # `meta.Metadata` -- `meta` is a keyword
  [25_qualified_struct_lit]=0 # `thing.Thing { ... }` qualified struct literal
  [26_effects_perform]=0     # effect decl + `perform E.op()` parses and registers
  [27_ub_outside_unsafe]=1   # `ub!` outside `unsafe` IS an error
  [28_stage_escape]=1        # cross-stage variable escape IS an error
  [29_splice_stage0]=1       # splice with no enclosing quotation IS an error
  [30_gradual_sort]=0        # calling a non-function warns (permissive default)
  [31_trs_rule]=0            # rewrite block collects and fires
  [32_irdl_dialect]=1        # dialect use with NO lowering rule is rejected (E3212), not compiled to a placeholder
  [32b_irdl_lowering]=0      # same dialect with an irdl rule lowers cleanly
  [33_comptime_let]=0        # `let x = comptime 3*4` must evaluate, not swallow
  [34_exhaustive_witness]=0  # missing variant -> warning with a named witness
  [35_egraph_rewrite]=0      # e-graph builds classes and saturates
  [36_dup_field]=1           # two fields with the same name
  [37_dup_discriminant]=1    # two variants sharing an explicit discriminant
  [38_immutable_assign]=0    # UNTYPED: assigning to a non-mut `let` is ACCEPTED
  [39_ptr_field_write]=0     # `c.buf = v` through a pointer is LEGAL
  [40_interval_divzero]=1    # symbolic execution proves the divisor is 0 on the path: an error
  [41_decided_branch]=0      # `x=5; if x > 100` proven always false (note)
  [42_opt_algebraic]=0       # x*1, x+0, x-x, x*0 -- all optimized away
  [43_opt_dce]=0             # code after `return` is deleted
  [44_opt_purity]=0          # impure initializer is NEVER deleted
  [45_opt_branch]=0          # `if false` and `while 0` collapse
  [46_liveness_loop]=0       # loop-carried vars are non-local (need phi)
  [47_liveness_local]=0      # straight-line vars are all block-local
  [48_opt_cascade]=0         # fold -> flatten -> unreachable, all in one run
  [49_kw_tail_binder]=0      # `tail` as a BINDER and as a tail-call annotation
  [50_qualified_call]=0      # `os.linux.malloc(n)` -- 3-segment module call
  [51_semi_fields]=0         # `a : u64; b : u64` semicolon fields + `fn K : T = v`
  [52_kw_handle_arg]=0       # `handle` as an ordinary argument name
  [53_resume_juxtapose]=0    # `resume v` juxtaposition (v.md 10.3), not just resume(v)
  [54_upper_binder]=0        # bare uppercase pattern: binder vs nullary variant
  [55_array_repeat]=0        # `[v; n]` array-repeat form, incl. inside struct literals
  [56_while_then]=0          # `while c then body` alongside `do` and `if..then`
  [57_mut_tuple_pat]=0       # `let (mut a, mut b) = ...` per-element mut
  [58_kw_stage_field]=0      # `stage` as field/value AND as a staging block
  [59_cast_bitor]=0          # `x as i64 | y` is bitwise-or, not a union type
  [60_wrapped_cond]=0        # wrapped condition + else, body shallower than continuation
  [61_nested_inline_else]=0  # nested `if ... else <inline>` + outer else ladder
  [62_polymorphism]=0        # generic inference: T inferred per call site
  [63_modsys]=0              # mod/use: nested paths, cross-module calls resolve
  [64_then_stmt_kw]=0        # `then break` / `then continue` / `-> return v`
  [65_op_continuation]=0     # trailing-operator continuation in assign/let/chain
  [66_inline_let_chain]=0    # `| s -> let n = ...; use(n)` semicolon chain
  [67_interface_self]=0      # `Self` in scope; inline single-method interface
  [68_brace_semi_close]=0    # `else ();` followed by `}` closes the block
  [69_alias_collision]=0     # alias `pkg` vs real module `pkg` in one graph
  [70_comment_in_braces]=0   # `--` comment on the first line inside {} or ()
  [71_elseif_init]=0          # `let x = if/else if/else` chain; next stmt must NOT nest
  [72_implicit_block_leak]=0 # stale implicit_block must not eat the initializer's DEDENT
  [73_soft_then_kw]=0        # soft keyword `then` vs. tail/handle/stage lookahead
  [74_hanging_indent_stack]=0 # lexer realign must not destroy enclosing levels
  [75_local_shadows_module]=0 # a local binding shadows a same-named module
  [76_numeric_suffix_hex]=0   # width/sign suffixes on hex literals
  [77_field_types]=0          # struct field types reach the IR
  [100_field_miss_struct]=1   # reject by default: unknown field on a struct (E3104)
  [101_field_scalar]=1        # reject by default: field access on a scalar (E3100)
  [102_struct_literal_unknown]=1  # reject by default: unknown field in a struct literal (E3104)
  [132_struct_lit_fields]=1   # unknown struct-literal field is an error (E3104); missing field stays advisory
  [134_struct_pattern_field]=1 # unknown struct-pattern field is an error (E3104)
  [145_row_field_miss]=1      # structural row miss: one error (E3705), decided by the checker
  [104_quote_at_stage_escape]=1  # cross-stage escape through `at Stage` (E3202)
  [105_effect_row_undeclared]=1  # a written row must list callee effects (E3290), rejected by default
  [157_row_value_escape]=1    # a function value performing effects its expected row does not list (E3293): warning by default, error under --refuse
  [158_row_value_ok]=0        # the same flow with rows contained, open, or unwritten: no finding
  [159_row_latent_unannotated]=1  # a call through an unannotated local carries its row from the inferred type (E3290 / W3290)
  [160_row_latent_declared]=0  # the same call with the row declared by the caller: no finding
  [161_clause_body_let]=1  # a let written as a clause body is type-checked: its annotation's row is compared (E3293)
  [162_paren_row_fmt]=1  # a paren-form declaration's row is kept by the formatter and enforced (E3290 / W3290)
  [163_row_open_tail]=0     # an open tail (`..`, named and anonymous) in a written row covers
  [166_pruned_ssa]=0        # pruned SSA: the dead variable's phi is suppressed by the
                            # liveness facts; the live variable's phi is placed
  [167_attr_lowerings]=0    # the attribute lowerings: symbol from the attr table, cc
                            # comment on the extern def, aligned stride, packed promise
  [168_parser_recovery]=5   # one error per broken construct; every declaration
                            # after each of them still parses
  [169_reaching_copies]=0   # the shared dataflow engine's available-copies
                            # must-analysis: cross-block forwarding counts stay
                            # sound (the diverging-arms probe forwards nothing)
  [170_defassign]=2         # definite assignment is refusal-gated: one E3060
                            # (uninitialised read) + one E3061 (compound read)
                            # under --refuse; sovereign default is warnings
  [164_diag_labels]=1       # field miss (E3104) refuses by default; the label and the fix are
                            # rendered with it (see diag_rich below)
                            # rendered with it (see diag_rich below)
                            # any superset: the signature check reads the interned EffRow,
                            # whose open flag is part of its identity
  [106_nonregular_type]=1     # non-regular generic recursion never terminates under monomorphisation (E4243); List<T> stays clean
  [102_semantic_types]=2      # written-type assignments the set algebra refutes (E3111); reject by default
  [107_uninhabited_let]=3     # provably empty written intersections/negations (E3111); reject by default.
                               # The third is ¬(*i32 ∪ i32) ∩ i32: the engine could not translate the
                               # pointer complement and skipped it; the TypeTable procedure refutes it directly.
  [146_row_empty_field]=0     # closed row with an uninhabited field <: any row with the same labels (engine, via ST_RECORD)
  [147_row_nonempty_field]=0  # {x : i32} and {x : i32 ∩ ¬bool} are the same values: accepted (engine)
  [150_row_alias_shape]=0     # an alias inside a row is its target: { x : Al } is { x : i64 }
  [151_row_label_order]=0     # closed rows are sets of labels: { x, y } and { y, x } are one shape
  [152_row_empty_source_wider]=0  # an empty closed row (uninhabited field) <: any row, labels or not
  [155_row_nested_named]=0    # a row-valued field is compared as a row: named nesting accepted
  [108_set_intersect_reject]=1  # u64 returned as (i64 ∩ u64): the algebra proves it empty (E3111)
  [113_set_negation_reject]=1   # 5i64 passed as ¬i64: the algebra proves it excluded (E3111)
  [78_inline_then_chain_siblings]=0  # if/then/else-if/then chains don't swallow sibling fns
  [79_trs_scoped]=0           # rewrite rules fire only at `|>`, never elsewhere
  [80_trs_guards]=0           # spec §16: guards, log2 folding, ++, |> and |>*
  [81_trs_confluence]=0       # non-confluence / non-termination are WARNINGS, not errors
  [82_symexe_paths]=2         # 82a div-by-zero + 82d assert: proved on a feasible path, so errors
  [83_nbe_normalise]=0        # NbE: β/δ/η on the λ-fragment; effects, capture, mut respected
  [84_eclass_analysis]=0      # e-class constant analysis folds through saturation; W4034 on unsound rules
  [85_ub_poison]=0            # UB lattice: poison is UB when USED; use point + origin reported
  [86_sct_termination]=0      # size-change termination: proved / not proved / proved loop
  # alloc/free ownership. The theory layer REFUSES this file now: double free,
  # use-after-free and overwrite-while-owned are undefined, so the ownership
  # gate promotes them to errors (W4160/61/66 -> E...). The leak (W4162) and
  # the path-dependent notes stay warnings/notes -- a leak is wasteful, not
  # undefined, and `--deny-leaks` is what promotes it (see 98_ownership_gate).
  [87_ownership]=6            # 2 double free + 3 use-after-free + 1 overwrite
  [98_ownership_gate]=3       # double free + proven div-by-zero + uninhabited enum; leak withheld
  [95_mu]=1                   # enum Stream: every constructor embeds another copy by value, so it has no value
  [88_handlers]=2             # effect handlers: undeclared performs (E3290 x2), resume discipline, dead arms, arity
  [89_closures]=0             # closures: free vars by binder, escape, mutable capture boxing, stale capture, arity
  [90_cps]=0                  # CPS: tail verdicts, `tail` misuse, joins, loops as continuations, contification
  [91_matching]=0             # decision trees: complete enum switch, DAG sharing, or-rows, guards, dense switch, verification
  [94_strata]=4               # type strata: alias cycles (Loop, Ping, Pong) and non-regular recursion (Nest) are errors; variant/negative diagnosed
  [93_commute]=0              # commutativity: reductions (counter/maxmin), LWW pins order, FNV mixed monoids, impure call, heap write, NF_INDEPENDENT
  [92_quals]=0                # qualifiers: purity fixpoint, param writes via callees, read-only params, discarded pure results
  [142_self_binding_type]=1    # one unbound `self` expression; two type mismatches are advisory
  [143_with_binding_type]=1    # one out-of-scope with-binder reference; three type mismatches are advisory
  [144_air_refusal_not_published]=1 # one proven double free; output gates must honor it
  [264_msp_code_type]=0      # CMTT: quote types as □ τ; eval/run eliminate it
  [265_msp_box_run]=0        # CMTT: box[Γ] capture + run/unbox yield the payload
  [266_msp_box_closure]=2    # CMTT: uncaptured var in box[Γ] -> E3203 + E3202
  [267_msp_ctfe_eval]=1      # CMTT: eval/run/unbox fold at CTFE; dynamic body -> E3280
  [268_msp_trs_builtins]=0   # TRS: new builtins (gcd, is_even/is_odd/is_zero/is_one) fold in guards/rhs
  [269_msp_runtime_eval]=0   # MSP: runtime is the dual of eval (residualises, does not fold)
)

# ---------------------------------------------------------------------------
# SEMI-PRUNED LIVENESS
# The whole point of semi-pruned SSA is the SPLIT: variables that cross a
# control-flow edge need a phi, variables that do not are block-local. A pass
# that classified everything one way would still "run" but be worthless, so
# both directions are asserted against contrasting inputs.

# ---------------------------------------------------------------------------
# OPTIMIZER
# Each entry asserts a MINIMUM count for one optimizer statistic. A pass that
# silently stops firing is the failure mode these catch -- the node counts
# alone would not, because another pass could mask the regression.
#   field = the grep key, want = minimum value
declare -A OPT_FIELD=(
  [42_opt_algebraic]="algebraic"
  [43_opt_dce]="dead code"
  [45_opt_branch]="branches"
)
declare -A OPT_MIN=(
  [42_opt_algebraic]=4       # n*1, +0, b-b, n*0
  [43_opt_dce]=2             # 2 statements after `return`
  [45_opt_branch]=1          # `if 1 > 100` folds to the else arm
)

# Cases that must produce errors ONLY under --strict-types. Running them twice
# proves the permissive default stays quiet and the strict mode actually fires.
declare -A STRICT=(
  [14_arity]=0               # UNTYPED: arity is advice, never an error
  [100_field_miss_struct]=1  # unknown field on a nominal struct: ONE E3104 under --strict-types (the inferencer's; was doubled)
  [145_row_field_miss]=1     # structural row miss: ONE E3705 under --strict-types (was E3104 + E3705)
  [148_row_extra_labels_set]=1  # closed rows with different labels, set-shaped query: E3100 under --strict-types only
  [149_row_field_type_mismatch]=1  # same field name, different primitive field type: E3100 under --strict-types (was silent)
  [153_row_width_up]=1        # closed rows are exact: adding a label is a different shape, E3100 under --strict-types
  [154_row_width_down]=1      # closed rows are exact: dropping a label is a different shape, E3100 under --strict-types
  [156_row_order_type_mismatch]=1  # reordering labels does not hide a field-type mismatch, E3100 under --strict-types
)

# ---------------------------------------------------------------------------
# UNTYPED-LANGUAGE POLICY
# Pride assumes the developer knows what they are doing. A type mismatch, an
# arity difference or a write to a non-`mut` binding must NEVER fail a build.
# The analyses still run (their facts drive the optimizer) but they speak only
# under `--lint`, and then only as warnings.
#
# Each entry asserts BOTH halves: 0 errors ever, and >=N warnings with --lint.
declare -A ADVISORY=(
  [13_typemismatch]=1        # bool parameter given an i64 argument
  [14_arity]=1               # 2-parameter function called with 1 argument
  [38_immutable_assign]=1    # assigning to a binding not declared `mut`
  [261_no_effect_assume]=1   # C12: statement-position assume lowers to nothing (W4062)
  [262_helper_in_loop]=1     # C12: bitwise helper inside a loop (W4063)
  [263_dup_load]=1           # C12: same address loaded twice in one expression (W4064)
)

pass=0; fail=0
for f in tests/pfront/*.pie; do
  name=$(basename "$f" .pie)
  want=${EXPECT[$name]:-0}
  # A compiler that dies produces no diagnostics at all, so counting matching
  # lines alone would score a crashed run as "expected 0 errors, got 0" -- every
  # CLEAN case would pass and the suite would report health while the compiler
  # was broken. tests/harness/pfront_case.sh enforces the compiler's contract
  # (exit 0 clean, 1 or 2 for reported diagnostics, a well-formed summary whose
  # counts match the diagnostics actually printed) and refuses to score a run
  # that did not finish.
  # --refuse: these expectations are the refusal contract (exit 2). The default
  # build is sovereign and reports proofs as warnings; that is checked below.
  pf_out=$("$BIN" "$f" -I tests/pfront -I stdlib -I . --refuse 2>&1); rc=$?
  if ! pfront_check_case_result "$pf_out" "$rc" "$f"; then
    fail=$((fail+1)); printf '  FAIL  %-26s %s\n' "$name" "$PFRONT_CASE_FAILURE"
    continue
  fi
  got=$PFRONT_CASE_ERRORS
  if [ "$got" = "$want" ]; then
    pass=$((pass+1)); printf '  PASS  %-26s (%s errors)\n' "$name" "$got"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s expected %s, got %s\n' "$name" "$want" "$got"
  fi
done

# Sovereign default: a fixture whose only findings are theory proofs exits 1
# (warnings) with no error lines when `--refuse` is not given. The same fixture
# exits 2 under --refuse (the loop above). Fixtures with a syntax, structure or
# const-eval error are not listed: those stay errors by default.
SOVEREIGN=(100_field_miss_struct 101_field_scalar 102_semantic_types 102_struct_literal_unknown 145_row_field_miss 170_defassign
  105_effect_row_undeclared 157_row_value_escape 159_row_latent_unannotated 161_clause_body_let 162_paren_row_fmt 163_row_open_tail 106_nonregular_type 164_diag_labels 165_attr_check 107_uninhabited_let 108_set_intersect_reject 148_row_extra_labels_set 149_row_field_type_mismatch
  153_row_width_up 154_row_width_down 156_row_order_type_mismatch
  113_set_negation_reject 132_struct_lit_fields 134_struct_pattern_field 40_interval_divzero
  82_symexe_paths 87_ownership 88_handlers 94_strata 95_mu 98_ownership_gate
  144_air_refusal_not_published)
for name in "${SOVEREIGN[@]}"; do
  out=$("$BIN" "tests/pfront/$name.pie" -I tests/pfront -I stdlib -I . 2>&1); rc=$?
  errs=$(printf '%s\n' "$out" | grep -c "error\[")
  if [ "$rc" = 1 ] && [ "$errs" = 0 ]; then
    pass=$((pass+1)); printf '  PASS  %-26s (sovereign: warnings, rc 1)\n' "$name"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s sovereign: expected rc 1 and 0 errors, got rc %s and %s errors\n' "$name" "$rc" "$errs"
  fi
done

for name in "${!STRICT[@]}"; do
  want=${STRICT[$name]}
  got=$("$BIN" "tests/pfront/$name.pie" --strict-types 2>&1 | grep -c "error\[")
  if [ "$got" = "$want" ]; then
    pass=$((pass+1)); printf '  PASS  %-26s (strict: %s errors)\n' "$name" "$got"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s strict: expected %s, got %s\n' "$name" "$want" "$got"
  fi
done

# Untyped-language policy: never an error, advisory only under --lint.
for name in "${!ADVISORY[@]}"; do
  want=${ADVISORY[$name]}
  # half 1: zero errors even with every VISIBILITY switch on.
  #
  # `--strict-types` intentionally excluded. It used to be here, and it was a
  # no-op: `inf.strict` had one writer and no readers, so the flag changed
  # nothing and this assertion could not fail. Once the flag was actually
  # wired, this loop and STRICT asserted opposite things about the same
  # three fixtures (ADVISORY demanded 0 errors under --strict-types, STRICT
  # demanded 1). The two half-requirements are now separated by which switch
  # does what: --strict-types PROMOTES shape mismatches, --strict-vis does
  # not, and this half stays about visibility.
  errs=$("$BIN" "tests/pfront/$name.pie" --strict-vis 2>&1 | grep -c "error\[")
  # half 2: --lint surfaces at least `want` warnings
  warns=$("$BIN" "tests/pfront/$name.pie" --lint 2>&1 | grep -c "warning\[")
  if [ "$errs" = "0" ] && [ "$warns" -ge "$want" ]; then
    pass=$((pass+1)); printf '  PASS  %-26s (untyped: 0 err, %s advisory)\n' "$name" "$warns"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s untyped: want 0 err/>=%s warn, got %s/%s\n' "$name" "$want" "$errs" "$warns"
  fi
done

# C12 honesty lints have a negative half: a value-position assume, a
# literal divisor and distinct fields are all patterns the lints must
# NOT fire on (264_honesty_quiet). Silence under --lint, or the
# advisory is noisy enough to be useless.
hon=$("$BIN" tests/pfront/264_honesty_quiet.pie -I tests/pfront -I stdlib -I . --lint 2>&1)
hon_bad=$(echo "$hon" | grep -c 'W406[234]')
if [ "$hon_bad" = "0" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (no W4062/W4063/W4064 on the quiet fixture)\n' "honesty_quiet"
else
  fail=$((fail+1)); printf '  FAIL  %-26s %s unexpected honesty lints\n' "honesty_quiet" "$hon_bad"
fi

# Optimizer: assert each pass actually fires.
for name in "${!OPT_FIELD[@]}"; do
  field=${OPT_FIELD[$name]}
  want=${OPT_MIN[$name]}
  line=$("$BIN" "tests/pfront/$name.pie" 2>&1 | grep "  $field ")
  got=$(echo "$line" | grep -oE '[0-9]+' | head -1)
  got=${got:-0}
  if [ "$got" -ge "$want" ]; then
    pass=$((pass+1)); printf '  PASS  %-26s (opt %s: %s>=%s)\n' "$name" "$field" "$got" "$want"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s opt %s: want >=%s, got %s\n' "$name" "$field" "$want" "$got"
  fi
done

# STRUCTURAL assertion for the `let x = <if/else if/else>` initializer bug.
#
# An error count alone is too weak: the failure mode was that the statement
# AFTER the initializer got REPARENTED INSIDE it, which is still 0 errors in
# any file where the swallowed name happens to resolve anyway. An s-expression
# substring is also too weak (verified: the buggy and fixed trees share the
# same tail). Assert the INDENT DEPTH instead -- in the clause block, the
# trailing `ident 'a'` must sit at exactly the same depth as `let 'a'`, i.e.
# be its SIBLING. With the bug present it is two levels deeper and UNRESOLVED.
d_let=$("$BIN" tests/pfront/71_elseif_init.pie --dump-ast --plain --quiet 2>&1 \
        | sed -n "/fn 'chain3'/,/fn 'chain4'/p" | grep "let 'a'" \
        | sed 's/[^ ].*//' | head -1 | wc -c)
d_use=$("$BIN" tests/pfront/71_elseif_init.pie --dump-ast --plain --quiet 2>&1 \
        | sed -n "/fn 'chain3'/,/fn 'chain4'/p" | grep "ident 'a'  ->" \
        | sed 's/[^ ].*//' | head -1 | wc -c)
unres=$("$BIN" tests/pfront/71_elseif_init.pie --dump-ast --plain --quiet 2>&1 \
        | sed -n "/fn 'chain3'/,/fn 'chain4'/p" | grep -c "UNRESOLVED")
if [ "${d_let:-0}" -gt 1 ] && [ "$d_let" = "$d_use" ] && [ "$unres" = "0" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (else-if init: use is a sibling, depth %s)\n' "elseif_init" "$d_let"
else
  fail=$((fail+1)); printf '  FAIL  %-26s else-if init: let depth=%s use depth=%s unresolved=%s\n' "elseif_init" "$d_let" "$d_use" "$unres"
fi

# Back-to-back initializers: `two_inits` must show TWO sibling `let`s at the
# same depth, not one nested inside the other's initializer.
tw=$("$BIN" tests/pfront/71_elseif_init.pie --dump-ast --plain --quiet 2>&1 \
     | sed -n "/fn 'two_inits'/,/fn 'multi_stmt'/p")
dd=$(echo "$tw" | grep "let 'd'" | sed 's/[^ ].*//' | head -1 | wc -c)
de=$(echo "$tw" | grep "let 'e'" | sed 's/[^ ].*//' | head -1 | wc -c)
tw_unres=$(echo "$tw" | grep -c "UNRESOLVED")
if [ "${dd:-0}" -gt 1 ] && [ "$dd" = "$de" ] && [ "$tw_unres" = "0" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (else-if init: 2 sibling initializers at depth %s)\n' "elseif_init2" "$dd"
else
  fail=$((fail+1)); printf '  FAIL  %-26s else-if init: d=%s e=%s unresolved=%s\n' "elseif_init2" "$dd" "$de" "$tw_unres"
fi

# STRUCTURAL assertion for the stale-`implicit_block` leak (wyhash.pie).
#
# Same reparenting failure class as 71: the statement after the initializer
# was pulled INSIDE it, so assert depths rather than error counts. In `wy`
# the trailing `a + b + s` and the `let s` must both be siblings of the
# tuple `let`, and nothing in the function may be UNRESOLVED.
wy=$("$BIN" tests/pfront/72_implicit_block_leak.pie --dump-ast --plain --quiet 2>&1 \
     | sed -n "/fn 'wy'/,/fn 'wy2'/p")
d_tup=$(echo "$wy" | grep -n "pat-tuple" | head -1 | cut -d: -f1)
dl_let=$(echo "$wy" | grep "let  (" | sed 's/[^ ].*//' | head -1 | wc -c)
dl_s=$(echo "$wy" | grep "let 's'" | sed 's/[^ ].*//' | head -1 | wc -c)
wy_unres=$(echo "$wy" | grep -c "UNRESOLVED")
if [ "${dl_let:-0}" -gt 1 ] && [ "$dl_let" = "$dl_s" ] && [ "$wy_unres" = "0" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (implicit_block: siblings at depth %s)\n' "implicit_leak" "$dl_let"
else
  fail=$((fail+1)); printf '  FAIL  %-26s implicit_block: tuple-let=%s let-s=%s unresolved=%s\n' "implicit_leak" "$dl_let" "$dl_s" "$wy_unres"
fi

# All three shapes in the file (continuation in branch 1, branch 2, and with
# no tuple pattern) must resolve every name.
leak_unres=$("$BIN" tests/pfront/72_implicit_block_leak.pie --dump-ast --plain --quiet 2>&1 | grep -c "UNRESOLVED")
if [ "$leak_unres" = "0" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (implicit_block: 0 unresolved across 3 shapes)\n' "implicit_leak2"
else
  fail=$((fail+1)); printf '  FAIL  %-26s implicit_block: %s unresolved\n' "implicit_leak2" "$leak_unres"
fi

# Soft keyword `then` (spec 25) must not be mistaken for the start of a
# tail-call annotation, a handler head, or a staging block -- AND the real
# `tail f(x)` annotation must survive. Assert BOTH halves: zero unresolved
# names anywhere in the file, and the `call tail` flag still on tail_call.
then_unres=$("$BIN" tests/pfront/73_soft_then_kw.pie --dump-ast --plain --quiet 2>&1 | grep -c "UNRESOLVED")
then_tail=$("$BIN" tests/pfront/73_soft_then_kw.pie --emit-ast --quiet 2>&1 \
            | sed -n "/fn 'tail_call'/,/fn 'handle_then'/p" | grep -c "call tail")
if [ "$then_unres" = "0" ] && [ "$then_tail" = "1" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (soft `then`: 0 unresolved, tail annotation kept)\n' "soft_then"
else
  fail=$((fail+1)); printf '  FAIL  %-26s soft then: unresolved=%s tail-annot=%s (want 0/1)\n' "soft_then" "$then_unres" "$then_tail"
fi

# LEXER: the hanging-indent realign must not destroy an enclosing block
# level. When it did, the closing DEDENT was never emitted and the NEXT
# top-level function was silently parsed INSIDE the previous one -- with
# zero diagnostics, which is why an error count cannot catch this. Count
# top-level declarations instead.
hi_fns=$("$BIN" tests/pfront/74_hanging_indent_stack.pie --dump-ast --plain --quiet 2>&1 | grep -cE "^  fn ")
if [ "$hi_fns" = "6" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (hanging indent: all 6 fns top-level)\n' "indent_stack"
else
  fail=$((fail+1)); printf '  FAIL  %-26s hanging indent: %s top-level fns, want 6\n' "indent_stack" "$hi_fns"
fi

# The same shape in the real stdlib file that exposed it: convert_fast.pie
# must export all four of its functions.
cf_fns=$("$BIN" stdlib/fmt/parse_float/convert_fast.pie -I stdlib --dump-ast --plain --quiet 2>&1 | grep -cE "^  fn ")
if [ "$cf_fns" = "4" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (convert_fast: 4 fns visible)\n' "indent_stack2"
else
  fail=$((fail+1)); printf '  FAIL  %-26s convert_fast: %s fns, want 4\n' "indent_stack2" "$cf_fns"
fi

# 78_inline_then_chain_siblings: three fns must all appear at top level
# (2-space indent in the AST dump). The layout_elseif_nest bug made the
# third fn nest inside the first.
it_fns=$("$BIN" tests/pfront/78_inline_then_chain_siblings.pie --dump-ast --plain --quiet 2>&1 | grep -cE "^  fn ")
if [ "$it_fns" = "3" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (inline-then chains: all 3 fns top-level)\n' "inline_then_siblings"
else
  fail=$((fail+1)); printf '  FAIL  %-26s inline-then chains: %s top-level fns, want 3\n' "inline_then_siblings" "$it_fns"
fi

# A local value binding must shadow a module of the same name, AND the
# module-alias path must keep working. This only reproduces when the graph
# actually loads the colliding module, so resolve against -I stdlib and
# assert on field accesses reaching their binder.
sh=$("$BIN" tests/pfront/75_local_shadows_module.pie -I stdlib --dump-ast --plain --quiet 2>&1)
sh_unres=$(echo "$sh" | grep -c "UNRESOLVED")
sh_bound=$(echo "$sh" | grep -c "ident 'target'  -> pat-ident 'target'")
if [ "$sh_unres" = "0" ] && [ "$sh_bound" -ge 2 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (local shadows module: %s bound, 0 unresolved)\n' "shadow_module" "$sh_bound"
else
  fail=$((fail+1)); printf '  FAIL  %-26s shadow: unresolved=%s target-bound=%s (want 0/>=2)\n' "shadow_module" "$sh_unres" "$sh_bound"
fi

# WHOLE-GRAPH check: every stdlib module loaded into ONE compilation unit.
# This is the configuration that exposed both the alias/module collision and
# the local/module collision -- each file was clean alone and broke only here.
cat > /tmp/pfront_megaload.pie <<'MEGA'
mod megaload
MEGA
find stdlib -name '*.pie' | sort | while read -r m; do
  head -1 "$m" | sed -n 's/^mod /use /p'
done >> /tmp/pfront_megaload.pie
printf '\nfn main : i64 -> i64\n  | x -> x\n' >> /tmp/pfront_megaload.pie
mega=$("$BIN" /tmp/pfront_megaload.pie -I stdlib --plain --quiet 2>&1)
mega_err=$(echo "$mega" | grep -oE 'errors=[0-9]+' | cut -d= -f2)
mega_mod=$(echo "$mega" | grep -oE 'modules=[0-9]+' | cut -d= -f2)
if [ "${mega_err:-99}" = "0" ] && [ "${mega_mod:-0}" -ge 250 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (megaload: %s modules, 0 errors)\n' "megaload" "$mega_mod"
else
  fail=$((fail+1)); printf '  FAIL  %-26s megaload: %s errors over %s modules\n' "megaload" "$mega_err" "$mega_mod"
fi

# Every identifier in the standard library must be ACCOUNTED FOR: bound to a
# declaration, or flagged as a module-path segment. A module prefix (`os` in
# `os.linux.PROT_READ`) has no declaration to point at, and the value path
# used to leave it unflagged -- reporting 3,389 phantom unresolved names
# across the stdlib while emitting zero errors. Sweep a representative set
# of heavy modules and require a clean zero.
sweep_unres=0
for m in stdlib/mem.pie stdlib/io.pie stdlib/ast.pie stdlib/fmt/parse_float.pie \
         stdlib/hash/wyhash.pie stdlib/os/linux/io_uring.pie stdlib/pride/rewrite.pie; do
  u=$("$BIN" "$m" -I stdlib --plain 2>&1 | grep 'idents unresolved' | grep -oE '[0-9]+')
  sweep_unres=$((sweep_unres + ${u:-0}))
done
if [ "$sweep_unres" = "0" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (7 heavy modules: 0 unaccounted idents)\n' "ident_accounting"
else
  fail=$((fail+1)); printf '  FAIL  %-26s %s unaccounted identifiers\n' "ident_accounting" "$sweep_unres"
fi

# ── ADVERSARIAL STRESS FILES ────────────────────────────────────────────
#
# tests/pfront/stress/ exercises spec features with little or no stdlib
# coverage. They were written to BREAK the front end and did: s01 found 7
# bugs and s02 found 9, none of which the 258-module stdlib sweep could
# reach because the stdlib never uses those constructs.
#
# Both must stay at zero errors. Warnings are allowed (unused bindings in
# a file whose point is syntax coverage).
for sf in tests/pfront/stress/*.pie; do
  [ -e "$sf" ] || continue
  sname=$(basename "$sf" .pie)
  serr=$("$BIN" "$sf" -I stdlib -I . --plain --quiet 2>&1 | grep -oE 'errors=[0-9]+' | cut -d= -f2)
  if [ "${serr:-1}" = "0" ]; then
    pass=$((pass+1)); printf '  PASS  %-26s (stress: 0 errors)\n' "$sname"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s stress: %s errors\n' "$sname" "$serr"
    "$BIN" "$sf" -I stdlib -I . --plain 2>&1 | grep 'error \[' | sed 's/^/      /' | head -6
  fi
done

# Specific constructs the stress files proved were broken. Asserted
# individually so a regression names the feature, not just "s01 failed".
#
#   ¬null          spec §13.1's canonical `T ∩ ¬null` did not parse: `null`
#                  lexes as a literal, so the type atom parser rejected it
#   A<B<C<T>>>     `>>` lexed as a right-shift, the C++ problem
#   ∀ / ∃          quantified types had no parse rule at all
#   (> 0)          refinement predicates had no parse rule at all
#   (A -> B)       a parenthesised function type did not parse
#   where          function where-clauses had no parse rule at all
cat > /tmp/pf_ty.pie <<'PIE'
mod t
type A<X> = X
type B<X> = X
type C<X> = X
type NonNull<T> = T ∩ ¬null
type Deep<T>    = A<B<C<T>>>
type Ident      = ∀ X . X -> X
type Some       = ∃ X . X ∩ ¬null
type Pos        = i32 ∩ (> 0)
type Higher     = (i64 -> i64) -> i64
fn wf<X> : X -> i64
  where Y = X ∩ ¬null
  | _ -> 0i64
PIE
tyerr=$("$BIN" /tmp/pf_ty.pie --plain --quiet 2>&1 | grep -oE 'errors=[0-9]+' | cut -d= -f2)
if [ "${tyerr:-1}" = "0" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (lattice, nested generics, quantifiers, refinements, where)\n' "type_algebra"
else
  fail=$((fail+1)); printf '  FAIL  %-26s %s errors\n' "type_algebra" "$tyerr"
  "$BIN" /tmp/pf_ty.pie --plain 2>&1 | grep 'error \[' | sed 's/^/      /'
fi

#   rewrite as a value, `++` composition, `|>` and `|>` with `*`
#   ~Tree/~Data/~Bytes must NOT be treated as a staging level
#   pgen header arrow and `where [conditions]` list
#   irdl operand types, and irdl must stop at the next declaration
cat > /tmp/pf_meta.pie <<'PIE'
mod t
let r1 : Rewrite = rewrite
  | x + 0i64 ↦ x
let r2 : Rewrite = rewrite
  | x * 1i64 ↦ x
let both : Rewrite = r1 ++ r2
pgen pg<T> →
  [x : T] where [x + 0i64] ↦ x
dialect D
  opcode add_i32
  region entry
irdl
  D.add_i32 [a : i32, b : i32] ↦ a
fn after_irdl : i64 -> i64
  | x ->
    let t = ~Tree (x + 1i64)
    let d = ~Data x
    let b = ~Bytes x
    let f = x |> r1*
    let g = x |> r1 |> r2*
    x
PIE
merr=$("$BIN" /tmp/pf_meta.pie --plain --quiet 2>&1 | grep -oE 'errors=[0-9]+' | cut -d= -f2)
# `after_irdl` must survive as a TOP-LEVEL function: an un-braced `irdl`
# block used to run to end of file and swallow everything after it.
# (`pgen` is also a synthetic fn node, so count the named one.)
mfns=$("$BIN" /tmp/pf_meta.pie --plain --dump-ast --quiet 2>&1 | grep -cE "^  fn 'after_irdl'")
if [ "${merr:-1}" = "0" ] && [ "$mfns" = "1" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (rewrite values, ++, |>*, sigils, pgen, irdl)\n' "metaprogramming"
else
  fail=$((fail+1)); printf '  FAIL  %-26s %s errors, after_irdl present=%s (want 0/1)\n' "metaprogramming" "$merr" "$mfns"
  "$BIN" /tmp/pf_meta.pie --plain 2>&1 | grep 'error \[' | sed 's/^/      /'
fi

# A reification sigil must NOT bump the stage level. `~Tree (x + y)` over
# outer locals is spec §18's own example; treating it as a quotation
# reported every local as a cross-stage escape, and tripped the CMTT level
# guard inside `comptime`.
cat > /tmp/pf_sigil.pie <<'PIE'
mod t
let ar : Rewrite = rewrite
  | x + 0i64 ↦ x
fn f : (i64, i64) -> i64
  | (x, y) ->
    let node = ~Tree (x + y * 3i64)
    comptime
      let folded = ~Tree (1i64 + 2i64 + 3i64) |> ar*
      folded
    x
PIE
sigerr=$("$BIN" /tmp/pf_sigil.pie --plain --quiet 2>&1 | grep -oE 'errors=[0-9]+' | cut -d= -f2)
if [ "${sigerr:-1}" = "0" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (sigils are stage-neutral, comptime accepts them)\n' "sigil_not_stage"
else
  fail=$((fail+1)); printf '  FAIL  %-26s %s errors\n' "sigil_not_stage" "$sigerr"
  "$BIN" /tmp/pf_sigil.pie --plain 2>&1 | grep 'error \[' | sed 's/^/      /'
fi

# But a REAL staging construct must still be policed: `stage` and `quote`
# defer evaluation, so an outer local inside one IS an escape. If this
# stops firing, the sigil fix went too far and disabled the check.
cat > /tmp/pf_escape.pie <<'PIE'
mod t
fn f : i64 -> i64
  | x ->
    stage 1
      x + 1i64
PIE
esc=$("$BIN" /tmp/pf_escape.pie --plain 2>&1 | grep -c 'E3202')
if [ "$esc" -ge 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (real cross-stage escape still caught)\n' "stage_escape_kept"
else
  fail=$((fail+1)); printf '  FAIL  %-26s E3202 no longer fires on a genuine escape\n' "stage_escape_kept"
fi

# Constructs s03 proved were broken. `impl ... for` in particular has ZERO
# stdlib uses, so nothing else can catch a regression in it.
#
#   type X = struct   spec §9's primary spelling; the stdlib only writes
#                     the bare `struct X` form, so this never parsed
#   #align/#packed    struct attributes were never consumed
#   { x, y }          anonymous struct patterns (§8 uses them everywhere)
#   v { x: 1 }        struct UPDATE syntax — only the uppercase literal
#                     form checked for a following brace
#   | a | b ->        or-patterns in a function clause
#   | n, guard ->     comma guards (only the `if` spelling worked)
#   impl I for T      `for` is a keyword, not a 3-char identifier
#   poison/freeze/invariant/offsetof
cat > /tmp/pf_data.pie <<'PIE'
mod t
type V = struct #align(16)
  x : i64
  y : i64
interface S
  fn show : Self -> i64
impl S for V
  fn show : Self -> i64
    | _ -> 1i64
fn after_impl : i64 -> i64
  | _ -> 0i64
fn upd : V -> V
  | v -> v { x: 1i64 }
fn pat : V -> i64
  | { x, y } -> x + y
fn orpat : i64 -> bool
  | 1i64 | 2i64 | 3i64 -> true
  | _ -> false
fn guard : i64 -> i64
  | n, n < 0i64 -> 0i64
  | _ -> 1i64
fn ubops : i64 -> i64
  | n ->
    invariant n > 0i64
    let f = freeze n
    let o = offsetof(V, y)
    f + o
fn deref_line : i64 -> i64
  | n ->
    let a = &n
    *a
PIE
derr=$("$BIN" /tmp/pf_data.pie --plain --quiet 2>&1 | grep -oE 'errors=[0-9]+' | cut -d= -f2)
# `after_impl` must be TOP-LEVEL: the impl block used to run to end of file
# and nest every later declaration inside itself.
dfn=$("$BIN" /tmp/pf_data.pie --plain --dump-ast --quiet 2>&1 | grep -cE "^  fn 'after_impl'")
if [ "${derr:-1}" = "0" ] && [ "$dfn" = "1" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (type=struct, attrs, impl-for, patterns, update, UB ops)\n' "structs_impl"
else
  fail=$((fail+1)); printf '  FAIL  %-26s %s errors, after_impl top-level=%s\n' "structs_impl" "$derr" "$dfn"
  "$BIN" /tmp/pf_data.pie --plain 2>&1 | grep 'error \[' | sed 's/^/      /' | head -6
fi

# NO ORPHAN NODE KINDS.
#
# A NodeKind that is declared and named but never PRODUCED looks
# implemented and is not. That is precisely how `typeof` hid: it built an
# unnamed N_TY_NAME whose expression child the resolver never visited, so
# the operand came out unresolved while the file still reported 0 errors.
#
# Two kinds (N_EXPR_PIPELINE, N_EXPR_AWAIT) had no producer AND no
# consumer and were deleted. The rest must all have a producer.
#
# Exemptions are listed explicitly with a reason, so adding one is a
# deliberate act rather than an oversight.
orphans=""
for k in $(grep -oE "^\s+N_[A-Z0-9_]+," pfront/pfront_core.c3 | tr -d ' ,'); do
  case "$k" in
    # Structural markers, produced by the loader rather than the parser.
    N_PROGRAM|N_INVALID|N_KIND_COUNT) continue ;;
    # Aliases the parser deliberately never emits: an assignment is always
    # N_STMT_ASSIGN, a qualified name is always N_MODULE_PATH.
    N_STMT_EXPR|N_EXPR_PATH|N_EXPR_ASSIGN) continue ;;
    # `loop` is not in the spec's 79-keyword list; kept as a reserved slot.
    N_EXPR_LOOP) continue ;;
  esac
  if ! grep -q "Nk\.$k" pfront/pfront_parse.c3 && ! grep -q "Nk\.$k" pfront/pfront_ext.c3 \
     && ! grep -q "NodeKind\.$k" pfront/pfront_parse.c3; then
    orphans="$orphans $k"
  fi
done
if [ -z "$orphans" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (every node kind has a producer)\n' "no_orphan_kinds"
else
  fail=$((fail+1)); printf '  FAIL  %-26s declared but never produced:%s\n' "no_orphan_kinds" "$orphans"
fi

# `typeof(e)` must resolve its OPERAND as an expression. It produced an
# unnamed N_TY_NAME, so the operand was never visited and came out
# unresolved — with the file still reporting zero errors, because an
# unresolved name inside a type annotation is only a note.
cat > /tmp/pf_typeof.pie <<'PIE'
mod t
fn f : i64 -> i64
  | n ->
    let t : typeof(n) = n
    t
PIE
tof=$("$BIN" /tmp/pf_typeof.pie --plain --dump-ast --quiet 2>&1)
t_unres=$(echo "$tof" | grep -c "UNRESOLVED")
t_kind=$(echo "$tof" | grep -c "ty-typeof")
if [ "$t_unres" = "0" ] && [ "$t_kind" = "1" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (typeof operand resolved)\n' "typeof_operand"
else
  fail=$((fail+1)); printf '  FAIL  %-26s unresolved=%s ty-typeof=%s\n' "typeof_operand" "$t_unres" "$t_kind"
fi

# The purity interlock: exactly ONE of two dead stores may be removed. The
# other has a function call as its initializer and MUST survive. This is the
# single most important correctness property of the DCE pass.
purity=$("$BIN" tests/pfront/44_opt_purity.pie 2>&1 | grep "dead stores" | grep -oE '[0-9]+ dead stores' | grep -oE '^[0-9]+')
purity=${purity:-0}
if [ "$purity" = "1" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (purity: 1 pure store removed, impure kept)\n' "44_opt_purity"
else
  fail=$((fail+1)); printf '  FAIL  %-26s purity: want exactly 1 dead store, got %s\n' "44_opt_purity" "$purity"
fi

# --emit-ast / --emit-sexp must render the FINAL (optimized) tree, not the
# parse tree. 43_opt_dce has 2 statements after `return`; if the emitter were
# printing the pre-optimization tree they would still be there.
sexp=$("$BIN" tests/pfront/43_opt_dce.pie --emit-sexp --quiet 2>&1 | grep '^(fn')
if [ -n "$sexp" ] && ! echo "$sexp" | grep -q "after"; then
  pass=$((pass+1)); printf '  PASS  %-26s (emit-sexp: dead code absent)\n' "emit_ast"
else
  fail=$((fail+1)); printf '  FAIL  %-26s emit-sexp wrong: %s\n' "emit_ast" "$sexp"
fi

# Folded constants must be marked SYN so a reader can tell compiler output
# from source text.
syn=$("$BIN" tests/pfront/42_opt_algebraic.pie --emit-ast --quiet 2>&1 | grep -c "SYN")
if [ "$syn" -ge 2 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (emit-ast: %s synthetic marked)\n' "emit_syn" "$syn"
else
  fail=$((fail+1)); printf '  FAIL  %-26s emit-ast: want >=2 SYN, got %s\n' "emit_syn" "$syn"
fi

# Semi-pruned: a loop must produce non-local variables (they cross the back
# edge), straight-line code must produce none.
nl_loop=$("$BIN" tests/pfront/46_liveness_loop.pie 2>&1 | grep "semi-pruned" | grep -oE '[0-9]+ non-local' | grep -oE '^[0-9]+')
nl_str=$("$BIN" tests/pfront/47_liveness_local.pie 2>&1 | grep "semi-pruned" | grep -oE '[0-9]+ non-local' | grep -oE '^[0-9]+')
loc_str=$("$BIN" tests/pfront/47_liveness_local.pie 2>&1 | grep "semi-pruned" | grep -oE '[0-9]+ block-local' | grep -oE '^[0-9]+')
if [ "${nl_loop:-0}" -ge 2 ] && [ "${nl_str:-9}" = "0" ] && [ "${loc_str:-0}" -ge 3 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (semi-pruned: loop=%s non-local, straight=%s/%s local)\n' "liveness" "$nl_loop" "$nl_str" "$loc_str"
else
  fail=$((fail+1)); printf '  FAIL  %-26s semi-pruned: loop=%s (want>=2), straight nonlocal=%s (want 0), local=%s (want>=3)\n' "liveness" "$nl_loop" "$nl_str" "$loc_str"
fi

# The loop CFG must contain a real back edge: the body block's successor is
# the loop header. Without it, liveness would converge in one iteration and
# every loop-carried variable would be misclassified as local.
backedge=$("$BIN" tests/pfront/46_liveness_loop.pie --dump-cfg 2>&1 | grep -cE "b3 +body +succ=\[b2\]")
iters=$("$BIN" tests/pfront/46_liveness_loop.pie 2>&1 | grep -oE '[0-9]+ iters' | grep -oE '^[0-9]+' | sort -n | tail -1)  # engine prints one summary per function; the honest probe takes the max
if [ "$backedge" -ge 1 ] && [ "${iters:-0}" -ge 2 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (back edge present, %s dataflow iters)\n' "cfg_backedge" "$iters"
else
  fail=$((fail+1)); printf '  FAIL  %-26s back edge=%s iters=%s\n' "cfg_backedge" "$backedge" "$iters"
fi

# Pass COMPOSITION. Each pass exposing work for the next is the whole reason
# the pipeline iterates to a fixpoint. This asserts the full cascade:
#   fold `1>0` -> take the then-arm -> flatten it into the parent
#   -> the spliced `return` makes the following statements unreachable.
# Asserting only the final node count would pass even if one link broke.
casc=$("$BIN" tests/pfront/48_opt_cascade.pie 2>&1)
c_br=$(echo "$casc" | grep "branches" | grep -oE '[0-9]+' | head -1)
c_fl=$(echo "$casc" | grep "cleanup" | grep -oE '[0-9]+' | head -1)
c_un=$(echo "$casc" | grep "dead code" | grep -oE '[0-9]+' | head -1)
c_sx=$("$BIN" tests/pfront/48_opt_cascade.pie --emit-sexp --quiet 2>&1 | grep '^(fn')
# 2026-10-26 triage: the constant-if is killed before the const-fold branch
# counter stage, so "fold>=1" measured a stale label. Assert the semantics:
# flatten+unreachable counters fire AND the final tree is exactly the
# constant-selected then-arm (no `after`, no branch).
if [ "${c_fl:-0}" -ge 1 ] && [ "${c_un:-0}" -ge 2 ] \
   && echo "$c_sx" | grep -q "(return (ident n" \
   && ! echo "$c_sx" | grep -q "after"; then
  pass=$((pass+1)); printf '  PASS  %-26s (cascade: %s fold, %s flatten, %s unreachable)\n' "opt_cascade" "$c_br" "$c_fl" "$c_un"
else
  fail=$((fail+1)); printf '  FAIL  %-26s cascade: fold=%s flatten=%s unreach=%s sexp=%s\n' "opt_cascade" "$c_br" "$c_fl" "$c_un" "$c_sx"
fi

# POLYMORPHISM: the pass must actually SOLVE, not just count. Assert every
# call is fully inferred and no bogus conflicts are reported -- `pair<A,B>`
# regressed to "1 conflict" when the parameter tuple was matched positionally.
poly=$("$BIN" tests/pfront/62_polymorphism.pie --plain 2>&1)
p_full=$(echo "$poly" | grep "inference " | grep -oE '[0-9]+ fully' | grep -oE '^[0-9]+' | head -1)
p_conf=$(echo "$poly" | grep -c "problems ")
p_sub=$(echo "$poly" | grep "substitution " | grep -oE '[0-9]+ nodes' | grep -oE '^[0-9]+' | head -1)
if [ "${p_full:-0}" -ge 3 ] && [ "${p_conf:-1}" = "0" ] && [ "${p_sub:-0}" -ge 4 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (poly: %s inferred, %s nodes substituted)\n' "polymorphism" "$p_full" "$p_sub"
else
  fail=$((fail+1)); printf '  FAIL  %-26s poly: inferred=%s problems=%s subst=%s\n' "polymorphism" "$p_full" "$p_conf" "$p_sub"
fi

# MODULE SYSTEM. The whole reason pfront exists: the legacy front end lexed
# and parsed `use` but never opened a second file, so 4/257 stdlib modules
# compiled. Assert the loader actually pulls in dependencies AND that the
# cross-module calls bind to real declarations.
ms=$("$BIN" tests/pfront/63_modsys.pie -I tests/pfront -I stdlib -I . --quiet 2>&1)
ms_mods=$(echo "$ms" | grep -oE 'modules=[0-9]+' | grep -oE '[0-9]+')
ms_bound=$("$BIN" tests/pfront/63_modsys.pie -I tests/pfront -I stdlib -I . --dump-ast --quiet 2>&1 \
           | grep -cE "method '(add|triple)' +-> fn")
if [ "${ms_mods:-0}" -ge 3 ] && [ "${ms_bound:-0}" -ge 2 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (%s modules loaded, %s cross-module calls bound)\n' "modsys" "$ms_mods" "$ms_bound"
else
  fail=$((fail+1)); printf '  FAIL  %-26s modules=%s bound=%s (want >=3, >=2)\n' "modsys" "$ms_mods" "$ms_bound"
fi

# ── SYNTAX SUITE: written from the SPEC, not from the implementation ────
#
# tests/pfront/syntax/ exists because every earlier test was written
# against constructs the compiler already handled, so a construct the spec
# lists and nothing exercises stayed broken indefinitely. These files are
# generated from section 24's operator table and section 7's control-flow
# list. On their first run they found eight defects, four of them silent
# miscompiles rather than parse errors.
for f in tests/pfront/syntax/x*.pie; do
  [ -e "$f" ] || continue
  name=$(basename "$f" .pie)
  errs=$(./pfrontc -I stdlib "$f" 2>&1 | grep -cE "error\[")
  if [ "$errs" = "0" ]; then
    pass=$((pass+1)); printf '  PASS  %-26s %s\n' "syntax_$name" "(parses clean)"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s %s\n' "syntax_$name" "($errs parse errors)"
    ./pfrontc -I stdlib "$f" 2>&1 | grep "error\[" | head -3 | sed 's/^/      /'
  fi
done

# A continuation line indented deeper than its statement must not end the
# enclosing block. The parser absorbed the INDENT but never counted it, so the
# matching DEDENT reached the block parser and closed the clause body: every
# statement after the continuation was ejected from the function and reported
# as an unresolved name AT THE USE SITE, while the binder sat inside it.
#
# "parses clean" does not catch this — the ejected statement is still valid at
# top level. Assert the SHAPE: every expression must stay inside its `fn`.
cont_sexp=$(printf 'mod t\nfn f : ptr -> i64\n  | path ->\n      let a = path\n      let d = 1i64\n        + 2i64\n      (a as i64) + d\n' > /tmp/pf_cont.pie; ./pfrontc /tmp/pf_cont.pie --emit-sexp 2>/dev/null)
# A top-level `(ident d)` (or any ident) sitting beside `(fn f` means the body
# was split. The whole function must be a single balanced form.
cont_toplevel=$(printf '%s\n' "$cont_sexp" | grep -cE '^\((ident|cast|add|int) ')
cont_ok=$(printf '%s\n' "$cont_sexp" | grep -c '^(fn f')
if [ "$cont_ok" = "1" ] && [ "$cont_toplevel" = "0" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s %s\n' "syntax_continuation_scope" "(deeper continuation keeps the body intact)"
else
  fail=$((fail+1)); printf '  FAIL  %-26s %s\n' "syntax_continuation_scope" "fn=$cont_ok stray-toplevel=$cont_toplevel (want 1/0)"
  printf '%s\n' "$cont_sexp" | head -6 | sed 's/^/      /'
fi

# `not x` and `¬x` are LOGICAL negation. Both lowered to bitwise
# complement (AUO_BNOT) because only TOKEN_BANG was mapped, so `not true`
# became ~1 = -2 rather than false. Assert the opcode, since the parse was
# always fine and only the lowering was wrong.
  # WIDE CONSTRUCTS: no fixed-size buffer may silently drop operands.
  # pfrontc port of the pearc check (the backend is gone; the contract is
  # read back from the 2.0 .air artifact the frontend itself emits).
  # All-value calls/tuples/arrays/records are UNBOUNDED since the operand
  # growth fix; a call mixing compound arguments caps at 16, and wider is
  # an HONEST refusal (legacy/tests/lowering/wide_refut.pie pins the diagnostic).
  wc_status=skip
  # AIR 4 text: widths must read back from FILE.air (the default artifact).
  # KNOWN GAP (rung-14b discovery, minimal repro in docs/dev/AIR4_NEEDS.md):
  # `tuple |> fn | t -> ...` and `[...] |> fn | a -> ...` -- a pipe whose RHS
  # is a LAMBDA -- lower to a join/trap stub that returns 0:ptr with the wrong
  # def return type, so tup20/arr20 cannot be asserted yet. The named-fn pipe
  # (`5i64 |> h`) is correct; the width properties below cover call/record/
  # match through paths that do lower.
  ./pfrontc -I stdlib tests/pfront/syntax/x13_wide_constructs.pie --quiet >/dev/null 2>&1
  wc_rc=$?
  if [ "$wc_rc" -le 1 ] && [ -f tests/pfront/syntax/x13_wide_constructs.air ]; then
    wc_status=$(python3 - tests/pfront/syntax/x13_wide_constructs.air <<'PYCHK'
import sys, re
s = open(sys.argv[1]).read()
def seg(name):
    i = s.find("def @" + name + "(")
    if i < 0: return ""
    j = s.find("\n  def @", i + 5)
    return s[i:j if j > i else len(s)]
ok = True
def need(cond, what):
    global ok
    if not cond:
        ok = False
        print("    missing: " + what)
c = seg("call20")
m = re.search(r"call @take20\(([^)]*)\)", c)
n_args = len(m.group(1).split(",")) if m else -1
need(n_args == 20, "call20 must carry 20 arguments, got %d" % n_args)
n = seg("nested")
need(n.count("call @take16(") >= 4, "nested must contain 4 take16 sites (re-entrancy), got %d" % n.count("call @take16("))
mc = re.findall(r"call @take16\(([^)]*)\)", n)
need(bool(mc) and len(mc[-1].split(",")) == 16, "the outer nested call must carry 16 arguments")
mk = seg("make20")
need(mk.count("store(") >= 20, "make20 must store 20 record fields, got %d" % mk.count("store("))
mm = seg("m80")
need(len(re.findall(r"eq\(%x,", mm)) == 80, "m80 must test 80 case arms, got %d" % len(re.findall(r"eq\(%x,", mm)))
print("ok" if ok else "bad")
PYCHK
)
    rm -f tests/pfront/syntax/x13_wide_constructs.air
  fi
  if [ "$wc_status" = "ok" ]; then
    pass=$((pass+1)); printf '  PASS  %-26s %s\n' "wide_constructs" "(AIR4 artifact: call=20, nested re-entrant, record=20, arms=80; tup/arr lambda-pipe known gap)"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s %s\n' "wide_constructs" "status=$wc_status (widths must read back from the .air)"
  fi

if [ -x ./pearc ]; then
  nt=$(printf 'mod t\nfn f : bool -> bool\n  | p -> not p\nfn g : bool -> bool\n  | p -> ¬ p\n' > /tmp/pf_not.pie; ./pearc /tmp/pf_not.pie 2>&1)
  n_not=$(echo "$nt" | grep -c 'op=not')
  n_bnot=$(echo "$nt" | grep -c 'op=bnot')
  if [ "$n_not" = "2" ] && [ "$n_bnot" = "0" ]; then
    pass=$((pass+1)); printf '  PASS  %-26s %s\n' "syntax_not_is_logical" "(not/¬ lower to op=not, not bnot)"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s %s\n' "syntax_not_is_logical" "op=not:$n_not op=bnot:$n_bnot (want 2/0)"
  fi

  # `and`/`or` are core keywords (section 25). Only && and || were mapped,
  # so the keyword spellings lowered to AIR_UNKNOWN.
  ao=$(printf 'mod t\nfn f : (bool,bool) -> bool\n  | (p,q) -> p and q\nfn g : (bool,bool) -> bool\n  | (p,q) -> p or q\n' > /tmp/pf_ao.pie; ./pearc /tmp/pf_ao.pie 2>&1)
  if echo "$ao" | grep -q 'op=land' && echo "$ao" | grep -q 'op=lor' && ! echo "$ao" | grep -q 'unknown'; then
    pass=$((pass+1)); printf '  PASS  %-26s %s\n' "syntax_and_or_keywords" "(and/or lower like &&/||)"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s %s\n' "syntax_and_or_keywords" "keyword and/or did not lower"
  fi

  # `for` must become a REAL loop, not a hole. Assert the induction
  # variable is bounded by the range: `for i in 0..16` gives i in [0,16] at
  # the header and [0,15] in the body, which is the fact that removes a
  # bounds check. Before this, `for` lowered to AIR_UNKNOWN.
  printf 'mod t\nfn f : i64 -> i64\n  | u ->\n    let mut s = 0i64\n    for i in 0i64..16i64\n      s = s + i\n    s\n' > /tmp/pf_for.pie
  ./pearc /tmp/pf_for.pie > /tmp/pf_for.air 2>/dev/null
  if [ -x ./pear_a2 ] && ./pear_a2 /tmp/pf_for.air 2>/dev/null | grep -qE 'sigma .*\[range=0\.\.15( |\])'; then
    pass=$((pass+1)); printf '  PASS  %-26s %s\n' "syntax_for_is_a_loop" "(for i in 0..16 proves i in [0,15] in body)"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s %s\n' "syntax_for_is_a_loop" "for did not lower to a bounded loop"
  fi

  # do-while runs its BODY FIRST. With the entry edge pointing at the
  # header the body was hoisted into the entry block and ran once
  # regardless of the condition -- a miscompile, not an imprecision.
  printf 'mod t\nfn f : i64 -> i64\n  | n ->\n    let mut i = 0i64\n    do\n      i = i + 1i64\n    while i < n\n    i\n' > /tmp/pf_dw.pie
  dw=$(./pearc /tmp/pf_dw.pie 2>/dev/null)
  dw_entry=$(echo "$dw" | grep -oE 'entry=\S+' | head -1 | cut -d= -f2)
  # Match the block HEADER by prefix: a block line may carry a `; pred=`
  # suffix, so an exact-string compare finds nothing.
  dw_tgt=$(echo "$dw" | awk -v e="$dw_entry" '$1=="block" && $2==e {f=1} f && $1=="jump" {print $2; exit}')
  dw_body=$(echo "$dw" | awk -v b="$dw_tgt" '$1=="block" && $2==b {f=1;next} f && $1=="end" {exit} f')
  if echo "$dw_body" | grep -q 'op=add' && ! echo "$dw_body" | grep -q 'op=lt'; then
    pass=$((pass+1)); printf '  PASS  %-26s %s\n' "syntax_dowhile_posttest" "(entry jumps to the body, not the test)"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s %s\n' "syntax_dowhile_posttest" "do-while ran its test first"
  fi

  # Multi-clause dispatch is Pride's PRIMARY function syntax (section 6.1)
  # and only the first clause used to be lowered, so the spec's own
  # `fact` example compiled to `fn fact = 1`. Assert the dispatch exists:
  # a test against 0, a recursive call, and a phi joining the two arms.
  printf 'mod t\nfn fact : i64 -> i64\n  | 0i64 -> 1i64\n  | n -> n * fact(n - 1i64)\n' > /tmp/pf_fact.pie
  fa=$(./pearc /tmp/pf_fact.pie 2>&1)
  if echo "$fa" | grep -q 'op=eq' && echo "$fa" | grep -q 'name=fact' && echo "$fa" | grep -q 'phi '; then
    printf '  PASS  %-26s %s\n' "syntax_multiclause" "(fact dispatches: test, recurse, join)"
  else
    printf '  FAIL  %-26s %s\n' "syntax_multiclause" "only the first clause was lowered"
    pass=$((pass-1)); fail=$((fail+1))
  fi
  pass=$((pass+1))

  # A guard must GATE its arm. N_GUARD appeared nowhere in a1, so a
  # guarded arm ran unconditionally -- a miscompile, not a missing
  # optimisation. Both spellings (comma and `if`) must produce a branch on
  # the guard expression.
  printf 'mod t\nfn f : i64 -> i64\n  | n ->\n    match n\n      | x, x > 100i64 -> 1i64\n      | _ -> 2i64\n' > /tmp/pf_grd.pie
  gd=$(./pearc /tmp/pf_grd.pie 2>&1)
  if echo "$gd" | grep -q 'op=gt' && echo "$gd" | grep -q 'branch '; then
    printf '  PASS  %-26s %s\n' "syntax_guard_gates_arm" "(guard becomes a real branch)"
    pass=$((pass+1))
  else
    printf '  FAIL  %-26s %s\n' "syntax_guard_gates_arm" "guard was dropped; arm runs unconditionally"
    fail=$((fail+1))
  fi

  # `assert` must become a real conditional trap, not an opaque node.
  # Lowering it as branch+trap is what lets a2's branch folding delete it
  # once the range analysis proves the condition -- with no assert-specific
  # code in a2 at all.
  printf 'mod t\nfn f : i64 -> i64\n  | n ->\n    assert n > 0i64\n    n\n' > /tmp/pf_as.pie
  asrt=$(./pearc /tmp/pf_as.pie 2>&1)
  if echo "$asrt" | grep -q 'branch ' && echo "$asrt" | grep -q 'trap'; then
    printf '  PASS  %-26s %s\n' "syntax_assert_is_branch_trap" "(assert lowers to branch + trap)"
    pass=$((pass+1))
  else
    printf '  FAIL  %-26s %s\n' "syntax_assert_is_branch_trap" "assert did not become a conditional trap"
    fail=$((fail+1))
  fi

  # A struct pattern's fields go through N_PAT_FIELD. a1 treated that
  # wrapper as a pattern, hit the default arm and dropped the test, so
  # `| { x: 0, y }` matched every P. Assert the field comparison exists.
  printf 'mod t\nstruct P\n  x : i64\n  y : i64\nfn f : P -> i64\n  | p ->\n    match p\n      | { x: 0i64, y } -> y\n      | { x, y } -> x + y\n' > /tmp/pf_sp.pie
  sp=$(./pearc /tmp/pf_sp.pie 2>&1)
  if echo "$sp" | grep -q 'op=eq' && echo "$sp" | grep -q 'field=x'; then
    printf '  PASS  %-26s %s\n' "syntax_struct_pattern_tests" "(field pattern tests x, name serialised)"
    pass=$((pass+1))
  else
    printf '  FAIL  %-26s %s\n' "syntax_struct_pattern_tests" "struct pattern field test was dropped"
    fail=$((fail+1))
  fi

  # freeze and assume share a node kind and MUST NOT collapse: assume
  # yields no value, freeze does. Emitting one for the other leaves a
  # consumer with a null operand or an unused promise.
  printf 'mod t\nfn f : i64 -> i64\n  | n -> freeze n\nfn g : i64 -> i64\n  | n ->\n    assume n > 0i64\n    n\n' > /tmp/pf_fz.pie
  fz=$(./pearc /tmp/pf_fz.pie 2>&1)
  if echo "$fz" | grep -q '= freeze ' && echo "$fz" | grep -q '= assume '; then
    printf '  PASS  %-26s %s\n' "syntax_freeze_vs_assume" "(distinct opcodes, not collapsed)"
    pass=$((pass+1))
  else
    printf '  FAIL  %-26s %s\n' "syntax_freeze_vs_assume" "freeze and assume collapsed"
    fail=$((fail+1))
  fi

  # `handle` did not parse AT ALL. `|` is both bitwise-or and the arm
  # separator, and the computation is parsed with a function that
  # continues across the layout, so `handle c(n)` swallowed the `|` of the
  # first arm as an operator. Assert the handler structure survives into
  # the IR.
  printf 'mod t\neffect E\n  op : i64 -> i64\nfn c : i64 -> i64 ! [E]\n  | n -> perform E.op(n)\nfn f : i64 -> i64\n  | n ->\n    handle c(n)\n      | E.op v k -> k v\n' > /tmp/pf_h.pie
  perr=$(./pfrontc /tmp/pf_h.pie 2>&1 | grep -c "error\[")
  hh=$(./pearc /tmp/pf_h.pie 2>&1)
  if [ "$perr" = "0" ] && echo "$hh" | grep -q 'handle.arm' && echo "$hh" | grep -q 'perform'; then
    printf '  PASS  %-26s %s\n' "syntax_handle_parses" "(handler arms survive to AIR)"
    pass=$((pass+1))
  else
    printf '  FAIL  %-26s %s\n' "syntax_handle_parses" "handle broke ($perr parse errors)"
    fail=$((fail+1))
  fi

  # Continuations resume by JUXTAPOSITION (section 10.3): `k v` calls k
  # with v. It was implemented nowhere -- `k v` parsed as two separate
  # expressions, so the arm body was just `k` and the argument escaped the
  # arm and surfaced as an unresolved name outside it.
  #
  # The guard matters as much as the feature: `then` is a soft keyword
  # lexed as IDENT, so the first version of this rule turned
  # `if a > b then a else b` into `(b then) a` and broke every inline if.
  printf 'mod t\neffect E\n  op : i64 -> i64\nfn c : i64 -> i64 ! [E]\n  | n -> perform E.op(n)\nfn f : i64 -> i64\n  | n ->\n    handle c(n)\n      | E.op v k -> k v\nfn g : (i64,i64) -> i64\n  | (a,b) -> if a > b then a else b\n' > /tmp/pf_jx.pie
  jx=$(./pfrontc /tmp/pf_jx.pie 2>&1 | grep -c "error\[")
  jxa=$(./pfrontc --dump-ast /tmp/pf_jx.pie 2>&1)
  if [ "$jx" = "0" ] && echo "$jxa" | grep -q "ident 'k'  -> pat-ident 'k'"; then
    printf '  PASS  %-26s %s\n' "syntax_juxtaposition" "(k v is a call; then/else unaffected)"
    pass=$((pass+1))
  else
    printf '  FAIL  %-26s %s\n' "syntax_juxtaposition" "juxtaposition broken ($jx errors)"
    fail=$((fail+1))
  fi

  # Attributes on their OWN LINE are the spec's primary spelling (6.3) and
  # only the trailing-on-the-signature form was handled, so `#inline` on
  # the next line was parsed as an expression and reported unresolved.
  printf 'mod t\nfn hot : i64 -> i64\n  #inline #noinline\n  | n -> n * 2i64\n' > /tmp/pf_at.pie
  if [ "$(./pfrontc /tmp/pf_at.pie 2>&1 | grep -c 'error\[')" = "0" ]; then
    printf '  PASS  %-26s %s\n' "syntax_attrs_own_line" "(attributes on their own line parse)"
    pass=$((pass+1))
  else
    printf '  FAIL  %-26s %s\n' "syntax_attrs_own_line" "own-line attributes rejected"
    fail=$((fail+1))
  fi

  # `~Tree e` is REIFICATION: it describes e, it does not evaluate it.
  # Assert both halves -- the reification is recorded AND the quoted
  # addition is absent. Lowering the body would run code the program never
  # asked for and would duplicate any effect inside it.
  printf 'mod t\nfn f : (i64,i64) -> i64\n  | (x,y) ->\n    let node = ~Tree (x + y)\n    x\n' > /tmp/pf_q.pie
  qq=$(./pearc /tmp/pf_q.pie 2>&1)
  if echo "$qq" | grep -q 'name=~Tree' && ! echo "$qq" | grep -q 'op=add'; then
    printf '  PASS  %-26s %s\n' "syntax_quote_not_evaluated" "(~Tree reified, body not executed)"
    pass=$((pass+1))
  else
    printf '  FAIL  %-26s %s\n' "syntax_quote_not_evaluated" "quotation lowered its body as code"
    fail=$((fail+1))
  fi

  # The compiler's own OUTPUT must be valid text.
  #
  # A diagnostic hint is stored as a bare char* and printed with %s long
  # after the producing call returns, so a hint rendered into a STACK
  # buffer prints whatever later overwrote that frame. Two places did
  # exactly that -- theory_pglcert.c3's non-exhaustiveness witness and
  # theory_bidi.c3's modal mismatch -- and the first emitted raw pointer
  # bytes into stdout, making the compiler's output invalid UTF-8.
  #
  # Checked as a PROPERTY of every syntax file rather than as one case:
  # the bug only shows when enough stack traffic separates the render
  # from the print, so a small input prints plausible text and hides it.
  nonascii=0
  for f in tests/pfront/syntax/x*.pie; do
    [ -e "$f" ] || continue
    if ./pfrontc -I stdlib "$f" 2>&1 | LC_ALL=C grep -qP '[\x80-\xff]'; then
      # Genuine UTF-8 in a source echo is fine; raw control bytes are not.
      if ./pfrontc -I stdlib "$f" 2>&1 | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1; then
        : # valid UTF-8, e.g. the unicode-operator file echoing its own source
      else
        nonascii=$((nonascii+1))
        printf '        %s emits invalid UTF-8\n' "$f"
      fi
    fi
  done
  if [ "$nonascii" = "0" ]; then
    printf '  PASS  %-26s %s\n' "syntax_output_is_text" "(no diagnostic prints a dead stack buffer)"
    pass=$((pass+1))
  else
    printf '  FAIL  %-26s %s\n' "syntax_output_is_text" "$nonascii files emit corrupted diagnostics"
    fail=$((fail+1))
  fi

  # MALFORMED INPUT MUST NOT CRASH.
  #
  # pfront documents three exits: 0 clean, 1 warnings, 2 errors. Anything
  # else is a crash, and a compiler that segfaults on bad input cannot be
  # run over a corpus to find out what else is wrong.
  #
  # The corpus in tests/pfront/fuzz/ is deliberately hostile: unterminated
  # strings and block comments, unbalanced brackets in both directions, a
  # NUL byte mid-file, bare CR line endings, mixed tabs and spaces, a
  # 400-digit integer, 500 stacked unary minuses, non-ASCII identifiers,
  # an invalid UTF-8 sequence, a self-referential type and a
  # self-referential struct.
  fz_bad=0
  for f in tests/pfront/fuzz/*.pie; do
    [ -e "$f" ] || continue
    ./pfrontc "$f" >/tmp/pf_fz.out 2>&1
    rc=$?
    if [ "$rc" -gt 2 ]; then
      fz_bad=$((fz_bad+1)); printf '        %s -> rc=%s\n' "$(basename "$f")" "$rc"
    fi
    if ! iconv -f UTF-8 -t UTF-8 /tmp/pf_fz.out >/dev/null 2>&1; then
      fz_bad=$((fz_bad+1)); printf '        %s -> corrupt output\n' "$(basename "$f")"
    fi
  done
  fz_n=$(ls tests/pfront/fuzz/*.pie 2>/dev/null | wc -l)
  if [ "$fz_bad" = "0" ] && [ "$fz_n" -ge 20 ]; then
    printf '  PASS  %-26s %s\n' "fuzz_no_crash" "($fz_n malformed inputs, 0 crashes)"
    pass=$((pass+1))
  else
    printf '  FAIL  %-26s %s\n' "fuzz_no_crash" "$fz_bad of $fz_n inputs crashed or corrupted output"
    fail=$((fail+1))
  fi

  # PGL DECISION TREES must actually be BUILT, and must not cry wolf.
  #
  # PgenCompiler was allocated, initialised and reported, and
  # build_from_clauses was called from nowhere: every compilation of every
  # file printed "pgl trees: 0 built" and could not print anything else.
  #
  # Once wired up it reported redundant clauses on correct code, so both
  # directions are asserted. A checker that flags valid matches is worse
  # than one that runs never -- it trains readers to ignore it.
  pgt=0; pgr=0
  for f in stdlib/*.pie stdlib/*/*.pie; do
    [ -e "$f" ] || continue
    o=$(./pfrontc -I stdlib "$f" 2>/dev/null)
    a=$(echo "$o" | grep -oE 'pgl trees        : [0-9]+' | grep -oE '[0-9]+$')
    b=$(echo "$o" | grep -oE '[0-9]+ redundant' | grep -oE '[0-9]+')
    pgt=$((pgt + ${a:-0})); pgr=$((pgr + ${b:-0}))
  done
  if [ "$pgt" -ge 5 ] && [ "$pgr" = "0" ]; then
    printf '  PASS  %-26s %s\n' "pgl_trees_built" "($pgt trees over the stdlib, 0 false redundancies)"
    pass=$((pass+1))
  else
    printf '  FAIL  %-26s %s\n' "pgl_trees_built" "trees=$pgt false_redundant=$pgr"
    fail=$((fail+1))
  fi

  # ...and it must still catch a clause that genuinely cannot fire. Three
  # shapes, because each needs a different key to be distinguished:
  # a clause after a catch-all, a duplicate literal, a duplicate variant.
  printf 'mod t\nfn f : i64 -> i64\n  | n ->\n    match n\n      | _ -> 1i64\n      | 2i64 -> 2i64\n' > /tmp/pf_red1.pie
  printf 'mod t\nfn f : i64 -> i64\n  | n ->\n    match n\n      | 1i64 -> 1i64\n      | 1i64 -> 2i64\n      | _ -> 3i64\n' > /tmp/pf_red2.pie
  printf 'mod t\nenum E\n  A\n  B\nfn f : E -> i64\n  | e ->\n    match e\n      | E.A -> 1i64\n      | E.A -> 2i64\n      | E.B -> 3i64\n' > /tmp/pf_red3.pie
  caught=0
  for rf in /tmp/pf_red1.pie /tmp/pf_red2.pie /tmp/pf_red3.pie; do
    n=$(./pfrontc "$rf" 2>&1 | grep -oE '[0-9]+ redundant' | grep -oE '[0-9]+')
    [ "${n:-0}" -ge 1 ] && caught=$((caught+1))
  done
  if [ "$caught" = "3" ]; then
    printf '  PASS  %-26s %s\n' "pgl_catches_dead_clause" "(catch-all, dup literal, dup variant)"
    pass=$((pass+1))
  else
    printf '  FAIL  %-26s %s\n' "pgl_catches_dead_clause" "only $caught of 3 dead clauses detected"
    fail=$((fail+1))
  fi

  # Quotations must SHARE structurally.
  #
  # Two identical `~Tree (a + b)` describe one tree and should be one
  # object. The sigil path returned early -- correctly, to stop sigils
  # being treated as a stage bump, since they are reification not staging
  # -- and took quotes.intern with it. So "quote sharing: 0 unique, 0
  # deduplicated" was printed for programs full of sigils, while the
  # staging counter on the line above reported them.
  printf 'mod t\nfn f : (i64,i64) -> i64\n  | (a,b) ->\n    let q1 = ~Tree (a + b)\n    let q2 = ~Tree (a + b)\n    let q3 = ~Tree (a * b)\n    a\n' > /tmp/pf_qs.pie
  qs=$(./pfrontc /tmp/pf_qs.pie 2>&1 | grep -oE 'quote sharing    : [0-9]+ unique, [0-9]+ dedup')
  qu=$(echo "$qs" | grep -oE ': [0-9]+ unique' | grep -oE '[0-9]+')
  qd=$(echo "$qs" | grep -oE '[0-9]+ dedup' | grep -oE '[0-9]+')
  if [ "${qu:-0}" = "2" ] && [ "${qd:-0}" = "1" ]; then
    printf '  PASS  %-26s %s\n' "quote_sharing" "(3 quotes -> 2 unique, 1 shared)"
    pass=$((pass+1))
  else
    printf '  FAIL  %-26s %s\n' "quote_sharing" "unique=$qu dedup=$qd (want 2/1)"
    fail=$((fail+1))
  fi

  # IRDL dialect USES must be recognised and checked.
  #
  # split_dialect_call only matched N_EXPR_CALL over N_EXPR_FIELD, and the
  # parser builds N_EXPR_METHOD for `T.add(a, b)` -- it cannot tell a
  # method call on a value from a call to a dialect member, so it always
  # emits a method node. Every dialect call written the ordinary way was
  # therefore invisible: "6 opcodes, 0 uses validated", with arity
  # checking, unknown-opcode diagnosis and emit_asm lowering all
  # unreachable for real source.
  #
  # Validation also ran AFTER the rewriter, comptime folding and partial
  # evaluation had rebuilt the tree, so calls that survived the shape
  # check were still missed. It runs against the source tree now.
  printf 'mod t\ndialect T\n  opcode add\n  opcode mul\nfn f : (i64,i64) -> i64\n  | (a,b) -> T.add(a, b)\nfn g : (i64,i64) -> i64\n  | (a,b) -> T.mul(a, b)\n' > /tmp/pf_irdl.pie
  iu=$(./pfrontc /tmp/pf_irdl.pie 2>&1 | grep -oE '[0-9]+ uses validated' | grep -oE '[0-9]+')
  # ...and an opcode the dialect does not declare must be REJECTED.
  printf 'mod t\ndialect T\n  opcode add\nfn f : (i64,i64) -> i64\n  | (a,b) -> T.nosuch(a, b)\n' > /tmp/pf_irdl2.pie
  ib=$(./pfrontc /tmp/pf_irdl2.pie 2>&1 | grep -c 'E3210')
  if [ "${iu:-0}" -ge 2 ] && [ "$ib" -ge 1 ]; then
    printf '  PASS  %-26s %s\n' "irdl_uses_validated" "($iu uses seen, unknown opcode rejected)"
    pass=$((pass+1))
  else
    printf '  FAIL  %-26s %s\n' "irdl_uses_validated" "validated=$iu unknown_rejected=$ib (want >=2 and >=1)"
    fail=$((fail+1))
  fi

  # The TERM REWRITER must converge, and must not rewrite its own rules.
  #
  # Three compounding bugs made a two-rule chain take 32,768 firings and
  # never reach a fixpoint:
  #
  #   * normalize() walked the `rewrite` block itself, so the rewriter
  #     matched its own left-hand sides and rewrote the RULES into their
  #     right-hand sides -- corrupting the rule set, not just looping
  #   * after each root rewrite it re-normalised every child, re-walking
  #     an already-normal subtree once per step
  #   * top_key's new bands sat at 1,000,000 while theory_trs indexes a
  #     1024-bucket discrimination table with that value and clamps, so
  #     every literal, variant and call collapsed into one bucket
  #
  # `foo(x) -> bar(x)` and `bar(x) -> x` is the whole test: two rules, one
  # term. Anything above a handful of firings means it is not converging.
  printf 'mod t\nlet r : Rewrite = rewrite\n  | foo(x) ↦ bar(x)\n  | bar(x) ↦ x\nfn f : i64 -> i64\n  | n -> foo(n)\nfn foo : i64 -> i64\n  | x -> x\nfn bar : i64 -> i64\n  | x -> x\n' > /tmp/pf_trs.pie
  fr=$(./pfrontc /tmp/pf_trs.pie 2>&1 | grep -oE '[0-9]+ firings' | grep -oE '[0-9]+')
  # Threshold is 2, not "small": the correct answer for two rules on one
  # term is exactly two firings. Allowing 16 let the rule-body fix be
  # reverted (6 firings) while the test still passed, which is a test
  # that measures the wrong thing.
  if [ "${fr:-99999}" -le 2 ]; then
    printf '  PASS  %-26s %s\n' "trs_converges" "(2-rule chain in $fr firings)"
    pass=$((pass+1))
  else
    printf '  FAIL  %-26s %s\n' "trs_converges" "$fr firings -- not converging"
    fail=$((fail+1))
  fi

  # ...and it must still FIRE. A rewriter that converges by doing nothing
  # would pass the check above.
  printf 'mod t\nlet r : Rewrite = rewrite\n  | zero_add(x) ↦ x\nfn zero_add : i64 -> i64\n  | x -> x\nfn use_it : i64 -> i64\n  | n -> zero_add(n) |> r\n' > /tmp/pf_trs2.pie
  f2=$(./pfrontc /tmp/pf_trs2.pie 2>&1 | grep -oE '[0-9]+ firings' | grep -oE '[0-9]+')
  if [ "${f2:-0}" -ge 1 ]; then
    printf '  PASS  %-26s %s\n' "trs_still_fires" "($f2 firing on a matching term)"
    pass=$((pass+1))
  else
    printf '  FAIL  %-26s %s\n' "trs_still_fires" "the rewriter fired nothing at all"
    fail=$((fail+1))
  fi

  # Distinct CALL patterns are distinct constructors. `emit_msg(m)` and
  # `recv_msg(m)` can never match the same term, and top_key returned the
  # node KIND for both -- so essentially every rule set with more than one
  # call-headed rule was reported as having a redundant rule.
  printf 'mod t\nlet r : Rewrite = rewrite\n  | foo(x) ↦ x\n  | bar(x) ↦ x\nfn f : i64 -> i64\n  | n -> n\n' > /tmp/pf_ck.pie
  printf 'mod t\nlet r : Rewrite = rewrite\n  | foo(x) ↦ x\n  | foo(y) ↦ y\nfn f : i64 -> i64\n  | n -> n\n' > /tmp/pf_ck2.pie
  ck=$(./pfrontc /tmp/pf_ck.pie 2>&1 | grep -oE '[0-9]+ redundant' | grep -oE '[0-9]+')
  ck2=$(./pfrontc /tmp/pf_ck2.pie 2>&1 | grep -oE '[0-9]+ redundant' | grep -oE '[0-9]+')
  if [ "${ck:-1}" = "0" ] && [ "${ck2:-0}" -ge 1 ]; then
    printf '  PASS  %-26s %s\n' "trs_call_keys" "(distinct callees separate, duplicate caught)"
    pass=$((pass+1))
  else
    printf '  FAIL  %-26s %s\n' "trs_call_keys" "distinct=$ck duplicate=$ck2 (want 0 and >=1)"
    fail=$((fail+1))
  fi

  # GIVING UP MUST BE VISIBLE.
  #
  # The rewriter counts depth_exceeded when it abandons a subterm past
  # TRS_MAX_DEPTH and fuel_exhausted when it runs out of budget. Both were
  # recorded and never printed, so a rewrite that silently stopped early
  # was indistinguishable from one that reached a normal form. Same class
  # as D6's silent truncation, in a different file.
  #
  # Asserted in both directions: a term just inside the limit reports
  # nothing, and one past it says so.
  # Generated with awk rather than a nested heredoc: a heredoc inside a
  # heredoc does not expand here and silently produced empty files, which
  # made this check pass on nothing.
  gen_deep() {
    n=$1; out=$2
    { printf 'mod t\nlet r : Rewrite = rewrite\n  | wrap(x) \xe2\x86\xa6 x\nfn wrap : i64 -> i64\n  | x -> x\nfn deep : i64 -> i64\n  | n -> '
      awk -v k="$n" 'BEGIN{for(i=0;i<k;i++) printf "wrap("; printf "n"; for(i=0;i<k;i++) printf ")"; printf "\n"}'
    } > "$out"
  }
  gen_deep 380 /tmp/pf_deep_ok.pie
  gen_deep 450 /tmp/pf_deep_bad.pie
  d_ok=$(./pfrontc /tmp/pf_deep_ok.pie 2>&1 | grep -c 'INCOMPLETE')
  d_bad=$(./pfrontc /tmp/pf_deep_bad.pie 2>&1 | grep -c 'INCOMPLETE')
  if [ "$d_ok" = "0" ] && [ "$d_bad" -ge 1 ]; then
    printf '  PASS  %-26s %s\n' "trs_reports_giving_up" "(silent truncation is now reported)"
    pass=$((pass+1))
  else
    printf '  FAIL  %-26s %s\n' "trs_reports_giving_up" "clean=$d_ok truncated=$d_bad (want 0 and >=1)"
    fail=$((fail+1))
  fi

  # An anonymous function is a VALUE and must lower to a real function.
  #
  # `fn | x -> e` parsed, resolved and type-checked, and a1 had no rule
  # for it: N_EXPR_LAMBDA appeared in build.c3 only as a scope boundary,
  # never as a lowering case. `let g = fn | x -> x + 1` produced three
  # holes and the call through `g` invoked an AIR_UNKNOWN.
  printf 'mod t\nfn f : i64 -> i64\n  | n ->\n    let g = fn | x -> x + 1i64\n    g(n)\n' > /tmp/pf_lam.pie
  lam_h=$(./pearc --stats /tmp/pf_lam.pie 2>/dev/null | grep -oE 'unsupported      : [0-9]+' | grep -oE '[0-9]+$')
  lam_o=$(./pearc /tmp/pf_lam.pie 2>/dev/null)
  # The lambda must become its own function with a lowered body, and the
  # use site must hold a reference to it -- not an opaque unknown.
  if [ "${lam_h:-9}" = "0" ] && echo "$lam_o" | grep -q 'func.ref' \
     && echo "$lam_o" | grep -q 'op=add'; then
    printf '  PASS  %-26s %s\n' "lambda_lowers" "(anonymous fn becomes a real function)"
    pass=$((pass+1))
  else
    printf '  FAIL  %-26s %s\n' "lambda_lowers" "holes=$lam_h; lambda did not lower"
    fail=$((fail+1))
  fi

  # No construct in the syntax suite may leave a lowering hole.
  #
  # The exit status is checked FIRST and separately. `${n:-0}` treats a
  # missing number as zero, and a crash produces no number -- so this
  # assertion read "0 holes, PASS" for a file that segfaulted. x09 did
  # exactly that: pearc died with SIGSEGV on it and the suite called it
  # clean. A crash is now its own failure, and it cannot be mistaken for
  # coverage.
  sh=0
  crashed=""
  for f in tests/pfront/syntax/x*.pie; do
    [ -e "$f" ] || continue
    out=$(./pearc -I stdlib --stats "$f" 2>/dev/null)
    rc=$?
    if [ "$rc" -ge 2 ]; then crashed="$crashed $(basename "$f")(rc=$rc)"; continue; fi
    n=$(echo "$out" | grep -oE 'unsupported      : [0-9]+' | grep -oE '[0-9]+$')
    if [ -z "$n" ]; then crashed="$crashed $(basename "$f")(no-stats)"; continue; fi
    sh=$((sh + n))
  done
  if [ -n "$crashed" ]; then
    fail=$((fail+1)); printf '  FAIL  %-26s %s\n' "syntax_lowering_no_crash" "pearc failed on:$crashed"
  else
    pass=$((pass+1)); printf '  PASS  %-26s %s\n' "syntax_lowering_no_crash" "(every syntax file lowers without crashing)"
  fi
  # FIELD TYPES must reach the IR, and the pass must actually RUN.
  #
  # `field access` reported 0 lookups on all 258 stdlib modules -- not
  # merely unwired but actively switched off, because the inferencer
  # cached a TypeId in the same integer that marks a numeric tuple index.
  # Assert the lookups happen, that a narrow field bounds the value, that
  # a wide one does not over-claim, and that a tuple index still works.
  ft_out=$(./pfrontc tests/pfront/77_field_types.pie -I stdlib 2>&1)
  ft_look=$(echo "$ft_out" | grep -oE 'field access     : [0-9]+' | grep -oE '[0-9]+$')
  ft_hit=$(echo "$ft_out" | grep -oE '\([0-9]+ hit' | grep -oE '[0-9]+')
  # The miss now lives in its own fixture: an unknown field is rejected, and
  # the lookup must still be counted as a miss (not skipped).
  ft_miss_out=$(./pfrontc tests/pfront/100_field_miss_struct.pie -I stdlib 2>&1)
  ft_miss=$(echo "$ft_miss_out" | grep -oE '[0-9]+ miss' | grep -oE '[0-9]+')
  ft_air=$(./pearc tests/pfront/77_field_types.pie 2>/dev/null)
  ft_ok=1
  [ "${ft_look:-0}" -ge 4 ] || ft_ok=0
  [ "${ft_hit:-0}" -ge 3 ] || ft_ok=0
  # An UNKNOWN field must be looked up and MISSED, not skipped. This is
  # the half the p.aux collision destroyed: it made the checker return
  # before looking anything up, so the miss was invisible.
  [ "${ft_miss:-0}" = "1" ] || ft_ok=0
  echo "$ft_air" | grep -q 'field=b .*range=0\.\.255 w=8'   || ft_ok=0
  echo "$ft_air" | grep -q 'field=h .*range=0\.\.65535 w=16' || ft_ok=0
  echo "$ft_air" | grep -qE 'field=big .*range='             && ft_ok=0
  if [ "$ft_ok" = "1" ]; then
    pass=$((pass+1)); printf '  PASS  %-26s %s\n' "field_types_reach_ir" "($ft_look lookups, $ft_hit hit, $ft_miss miss; u8 -> [0,255])"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s %s\n' "field_types_reach_ir" "lookups=$ft_look hit=$ft_hit miss=$ft_miss (want >=4 / >=3 / 1)"
    echo "$ft_air" | grep 'load\.field' | sed 's/^/      /' | head -4
  fi

  # And over the REAL library, where the number is what makes it credible.
  ftl=0; ftm=0
  for f in $(find stdlib -name '*.pie' | sort); do
    o=$(./pfrontc "$f" -I stdlib 2>&1)
    l=$(echo "$o" | grep -oE 'field access     : [0-9]+' | grep -oE '[0-9]+$')
    m=$(echo "$o" | grep -oE '[0-9]+ miss' | grep -oE '[0-9]+')
    ftl=$((ftl + ${l:-0})); ftm=$((ftm + ${m:-0}))
  done
  if [ "$ftl" -ge 4000 ] && [ "$ftm" = "0" ]; then
    pass=$((pass+1)); printf '  PASS  %-26s %s\n' "stdlib_fields_resolve" "($ftl lookups, $ftm misses; was 0 lookups)"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s %s\n' "stdlib_fields_resolve" "lookups=$ftl misses=$ftm (want >=4000 / 0)"
  fi

  # GRAMMAR FUZZ CORPUS: 168 files of hostile but token-shaped input.
  #
  # Kept in the tree rather than regenerated, because a corpus that
  # changes every run cannot regress. These found the irdl progress loop
  # and the operator-named-function bug; both fixtures are in
  # tests/pfront/fuzz/ alongside.
  #
  # Three properties, in increasing strength:
  #   1. neither binary exits on a signal or hangs;
  #   2. everything a1 lowers VERIFIES;
  #   3. AIR_UNKNOWN appears only where pfront already reported an error
  #      -- i.e. no lowering holes on input the front end accepted.
  gf_sig=0; gf_verr=0; gf_hole=0; gf_n=0
  for f in tests/pfront/fuzz/grammar/*.pie; do
    [ -e "$f" ] || continue
    gf_n=$((gf_n+1))
    ( ulimit -v 3000000; timeout 25 ./pfrontc "$f" -I stdlib --plain --quiet >/dev/null 2>&1 )
    [ $? -ge 124 ] && gf_sig=$((gf_sig+1))
    out=$( ( ulimit -v 3000000; timeout 25 ./pearc --verify "$f" -I stdlib 2>/dev/null ) )
    rc=$?
    if [ $rc -ge 124 ]; then gf_sig=$((gf_sig+1)); continue; fi
    e=$(echo "$out" | grep 'errors / warnings' | sed -E 's/.*: *([0-9]+) *\/.*/\1/')
    u=$(echo "$out" | grep -oE 'unsupported      : [0-9]+' | grep -oE '[0-9]+$')
    gf_verr=$((gf_verr + ${e:-0}))
    if [ "${u:-0}" != "0" ]; then
      pe=$(./pfrontc "$f" -I stdlib --plain --quiet 2>&1 | grep -oE 'errors=[0-9]+' | grep -oE '[0-9]+')
      [ "${pe:-0}" = "0" ] && gf_hole=$((gf_hole+1))
    fi
  done
  if [ "$gf_sig" = "0" ] && [ "$gf_verr" = "0" ] && [ "$gf_hole" = "0" ]; then
    pass=$((pass+1)); printf '  PASS  %-26s %s\n' "grammar_fuzz_corpus" "($gf_n files: 0 signals, 0 verify errors, 0 holes on clean input)"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s %s\n' "grammar_fuzz_corpus" "signals=$gf_sig verify_errors=$gf_verr holes_on_clean=$gf_hole of $gf_n"
  fi

  # A NON-TERMINATING rewrite rule must be refused, not merely fuelled.
  #
  # `pgen _ -> x` registers the rule `_ -> x`: it matches EVERY term and
  # rewrites each to something strictly larger, so every firing creates
  # more work than it removes. Fuel bounded the FIRINGS (200,000 of them
  # on a four-line file) but not the MEMORY, because each firing leaves a
  # bigger term behind: 2.8 MB -> 77 MB on four lines, and ~1.4 GB then
  # OOM-killed on a 2 KB fuzzed file.
  #
  # Found by fuzzing, then located with --time-passes, which put 98% of
  # the time in trs-rewrite -- NOT in the pgen tree builder the file
  # looked like it was about. Var-headed AND size-increasing rules are
  # now rejected at registration.
  #
  # Measured with peak RSS from /proc, not `ulimit -v`: that limit is not
  # enforced for this binary here, so a ulimit-based test passes no
  # matter what.
  peak_of() {
    "$@" >/dev/null 2>&1 &
    local pid=$! peak=0 cur
    while kill -0 $pid 2>/dev/null; do
      cur=$(awk '/VmHWM/{print $2}' /proc/$pid/status 2>/dev/null)
      [ -n "$cur" ] && [ "$cur" -gt "$peak" ] && peak=$cur
      sleep 0.02
    done
    echo "$peak"
  }
  nt_min=$(peak_of ./pfrontc tests/pfront/fuzz/f_trs_nonterminating_min.pie -I stdlib --plain --quiet)
  nt_big=$(peak_of ./pfrontc tests/pfront/fuzz/f_trs_nonterminating.pie -I stdlib --plain --quiet)
  nt_rej=$(./pfrontc tests/pfront/fuzz/f_trs_nonterminating_min.pie -I stdlib 2>&1 | grep -c 'rules REJECTED')
  nt_fire=$(./pfrontc tests/pfront/fuzz/f_trs_nonterminating_min.pie -I stdlib 2>&1 | grep -oE 'rewriting        : [0-9]+' | grep -oE '[0-9]+$')
  io_peak=$(peak_of ./pfrontc stdlib/io.pie -I stdlib --plain --quiet)
  if [ "${nt_min:-999999}" -lt 20000 ] && [ "${nt_big:-999999}" -lt 20000 ] \
     && [ "${nt_rej:-0}" = "1" ] && [ "${nt_fire:-1}" = "0" ] \
     && [ "${io_peak:-999999}" -lt 120000 ]; then
    pass=$((pass+1)); printf '  PASS  %-26s %s\n' "trs_rejects_nonterminating" "(${nt_min} kB / ${nt_big} kB, 0 firings; io.pie ${io_peak} kB)"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s %s\n' "trs_rejects_nonterminating" "min=${nt_min}kB big=${nt_big}kB rejected=$nt_rej firings=$nt_fire io=${io_peak}kB"
  fi

  # PROGRESS: no block scanner may loop without consuming a token.
  #
  # `irdl` followed by `{ *` is eight characters and hung pfrontc until
  # the OOM killer took it -- 3.7 million iterations in five seconds, all
  # on the same token, allocating an AST node each time. parse_irdl_decl
  # was the one block scanner without an `else { break; }`, so a token
  # that parse_module_path could not consume left the loop exactly where
  # it started.
  #
  # Found by fuzzing, so the fuzz input that found it is kept alongside
  # the minimal case. Both are run under a MEMORY CAP as well as a
  # timeout: an infinite loop that allocates shows up as rc=137 rather
  # than rc=124 depending on which limit it hits first, and either is a
  # failure.
  pg_bad=""
  for f in tests/pfront/fuzz/f_irdl_minimal.pie tests/pfront/fuzz/f_irdl_progress.pie; do
    [ -e "$f" ] || continue
    ( ulimit -v 2000000; timeout 15 ./pfrontc "$f" -I stdlib --plain --quiet >/dev/null 2>&1 )
    rc=$?
    [ "$rc" -ge 124 ] && pg_bad="$pg_bad $(basename "$f")(rc=$rc)"
  done
  if [ -z "$pg_bad" ]; then
    pass=$((pass+1)); printf '  PASS  %-26s %s\n' "parser_makes_progress" "(irdl block cannot spin on one token)"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s %s\n' "parser_makes_progress" "hung or OOMed on:$pg_bad"
  fi

  # DEEP INPUT MUST NOT CRASH THE COMPILER.
  #
  # A left-associative chain `a + b + c + ...` is FLAT to the parser --
  # MAX_DEPTH never fires -- and a tree N deep to every walker that
  # recurses on children. Both pfront's resolver (resolve_expr /
  # resolve_stmt, mutually recursive) and a1's lowering walk had no guard
  # at all, and both died on a signal with no diagnostic: pfrontc
  # segfaulted at ~5,000 terms, pearc at ~900.
  #
  # Generated here rather than committed as a fixture because the sizes
  # are the point and a 20,000-term file is not worth versioning. The
  # requirement is not that these COMPILE -- refusing them is fine -- but
  # that the compiler always exits cleanly and says why.
  dc_bad=""
  for n in 900 1500 5000 20000; do
    awk -v n="$n" 'BEGIN{
      printf "mod deepchain\nfn f : (i64) -> i64\n  | n -> n";
      for (i = 1; i < n; i++) printf " + n";
      printf "\n" }' > /tmp/pf_deepchain.pie
    ./pfrontc /tmp/pf_deepchain.pie --plain --quiet >/dev/null 2>&1
    rc1=$?
    ./pearc /tmp/pf_deepchain.pie >/dev/null 2>&1
    rc2=$?
    [ "$rc1" -ge 128 ] && dc_bad="$dc_bad pfront@$n(rc=$rc1)"
    [ "$rc2" -ge 128 ] && dc_bad="$dc_bad pearc@$n(rc=$rc2)"
  done
  if [ -z "$dc_bad" ]; then
    pass=$((pass+1)); printf '  PASS  %-26s %s\n' "deep_chain_no_crash" "(900..20000 terms: no signal, always a diagnostic)"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s %s\n' "deep_chain_no_crash" "crashed on:$dc_bad"
  fi

  # A phi must have exactly one operand per predecessor, everywhere in the
  # syntax suite. This is the property the 64-cap violated, and it is
  # cheap enough to check over every file rather than one fixture.
  pm_bad=0
  for f in tests/pfront/syntax/x*.pie; do
    [ -e "$f" ] || continue
    ./pearc -I stdlib "$f" 2>/dev/null | awk '
      /^func /{fn=$2}
      /^  block /{blk=$2; np=0; if (match($0,/pred=[A-Za-z0-9,]+/)) {
          s=substr($0,RSTART+5,RLENGTH-5); np=split(s,a,",") } preds[fn" "blk]=np }
      /= phi /{n=gsub(/%[0-9]+@/,"&"); if (n != preds[fn" "blk]) print "BAD" }
    ' | grep -q BAD && pm_bad=$((pm_bad+1))
  done
  if [ "$pm_bad" = "0" ]; then
    pass=$((pass+1)); printf '  PASS  %-26s %s\n' "phi_operand_arity" "(every phi covers every predecessor)"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s %s\n' "phi_operand_arity" "$pm_bad syntax files have a phi short of its predecessors"
  fi

  if [ "$sh" = "0" ]; then
    pass=$((pass+1)); printf '  PASS  %-26s %s\n' "syntax_no_lowering_holes" "(every syntax file lowers with 0 unknowns)"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s %s\n' "syntax_no_lowering_holes" "$sh AIR_UNKNOWN across the syntax suite"
  fi

  # The width a literal DECLARES must be the width it CARRIES, and the
  # value must fit it. Asserting the widths themselves, not just that the
  # file parses: the hex bug parsed perfectly and produced w=6.
  ns=$(./pearc -I stdlib tests/pfront/76_numeric_suffix_hex.pie 2>/dev/null)
  ns_ok=1
  echo "$ns" | grep -q 'ival=8317987319222330741 .*w=64' || ns_ok=0   # 0x..u64, f in mantissa
  echo "$ns" | grep -q 'ival=3735928559 .*w=64'          || ns_ok=0   # 0xdeadbeefu64
  echo "$ns" | grep -q 'ival=31 .*w=64'                  || ns_ok=0   # 0x1fi64
  echo "$ns" | grep -q 'ival=200 .*w=8'                  || ns_ok=0   # 200u8
  echo "$ns" | grep -q 'ival=4294967295 .*w=32'          || ns_ok=0   # 4294967295u32
  if [ "$ns_ok" = "1" ]; then
    pass=$((pass+1)); printf '  PASS  %-26s %s\n' "numeric_suffix_widths" "(hex mantissa never mistaken for a suffix)"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s %s\n' "numeric_suffix_widths" "a literal carries the wrong declared width"
    echo "$ns" | grep -E 'ival=(8317987319222330741|3735928559|31|200|4294967295) ' | sed 's/^/      /'
  fi

  # And the whole standard library must be free of values that do not fit
  # their own declared width. This was 4,969 before the suffix, boolean
  # signedness and u64 representation fixes; it is the metric that says
  # the width fact can actually be TRUSTED by a later stage.
  wx=0
  for f in $(find stdlib -name '*.pie' | sort); do
    n=$(./pearc --verify "$f" 2>/dev/null | grep -oE 'width exceeded: [0-9]+' | grep -oE '[0-9]+$')
    wx=$((wx + ${n:-0}))
  done
  if [ "$wx" = "0" ]; then
    pass=$((pass+1)); printf '  PASS  %-26s %s\n' "stdlib_width_sound" "(0 values exceed their declared width; was 4969)"
  else
    fail=$((fail+1)); printf '  FAIL  %-26s %s\n' "stdlib_width_sound" "$wx values exceed their own declared width"
  fi
fi

# ---------------------------------------------------------------------------
# TERM REWRITING (spec §16). Rules are VALUES applied at `|>`; the verdicts
# (termination by LPO, confluence by critical pairs) are real analyses.
# Structural assertions: an error count would pass a rewriter that silently
# did nothing, and the original bug was a rewriter that did far too much.
trs_ast() { "$BIN" "tests/pfront/$1.pie" --emit-ast --quiet 2>&1; }

# 79: `zero` keeps 0; `a` becomes 1; the rule's own lhs is still 0.
z=$(trs_ast 79_trs_scoped | sed -n "/fn 'zero'/,/fn 'main'/p" | grep -c "int 0i64")
a=$(trs_ast 79_trs_scoped | sed -n "/let 'a'/,/binary +/p" | grep -c "int 1i64")
l=$(trs_ast 79_trs_scoped | sed -n "/let 'opt'/,/let 'a'/p" | grep -c "int 0i64")
if [ "$z" -ge 1 ] && [ "$a" = "1" ] && [ "$l" -ge 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (scoped: zero keeps 0, a=1, rule lhs intact)\n' "trs_scoped"
else
  fail=$((fail+1)); printf '  FAIL  %-26s scoped: zero0=%s a1=%s lhs0=%s (want >=1/1/>=1)\n' "trs_scoped" "$z" "$a" "$l"
fi

# 80: a = n << 3 (guard evaluated, log2(8) folded), b = m, c = m * 3 untouched.
a=$(trs_ast 80_trs_guards | sed -n "/let 'a'/,/let 'b'/p" | grep -c "binary <<")
a3=$(trs_ast 80_trs_guards | sed -n "/let 'a'/,/let 'b'/p" | grep -c "int 3")
b=$(trs_ast 80_trs_guards | sed -n "/let 'b'/,/let 'c'/p" | grep -c "binary")
c=$(trs_ast 80_trs_guards | sed -n "/let 'c'/,/binary +/p" | grep -c "binary \*")
v=$("$BIN" tests/pfront/80_trs_guards.pie 2>&1 | grep -c "trs full .*termination PROVED")
if [ "$a" = "1" ] && [ "$a3" = "1" ] && [ "$b" = "0" ] && [ "$c" = "1" ] && [ "$v" = "1" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (guards: a=n<<3, b=m, c untouched, LPO proved)\n' "trs_guards"
else
  fail=$((fail+1)); printf '  FAIL  %-26s guards: shl=%s three=%s b_binary=%s c_mul=%s lpo=%s\n' "trs_guards" "$a" "$a3" "$b" "$c" "$v"
fi

# 81: exactly one non-confluence warning (bad), one termination note (grow),
#     `ok` reported confluent with joinable pairs, `bad` NOT confluent.
out=$("$BIN" tests/pfront/81_trs_confluence.pie 2>&1)
w=$(echo "$out" | grep -c "warning\[W4031\]")
n=$(echo "$out" | grep -c "note\[N4032\]")
okc=$(echo "$out" | grep -c "trs ok .*=> confluent")
badc=$(echo "$out" | grep -c "trs bad .*NOT confluent")
d=$(trs_ast 81_trs_confluence | sed -n "/let 'd'/,/binary +  @/p" | grep -c "int 14\|binary +")
if [ "$w" = "1" ] && [ "$n" = "1" ] && [ "$okc" = "1" ] && [ "$badc" = "1" ] && [ "$d" -ge 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (W4031 x1, N4032 x1, ok confluent, bad not, ++ applied)\n' "trs_confluence"
else
  fail=$((fail+1)); printf '  FAIL  %-26s confluence: W4031=%s N4032=%s ok=%s bad=%s d=%s\n' "trs_confluence" "$w" "$n" "$okc" "$badc" "$d"
fi

# Cloning and E-graph extraction must preserve type/resolution metadata.
meta=$("$BIN" --theory-metadata-selftest 2>&1)
if echo "$meta" | grep -q 'theory metadata preservation: PASS'; then
  pass=$((pass+1)); printf '  PASS  %-26s (clone + extraction metadata)\n' "theory_metadata"
else
  fail=$((fail+1)); printf '  FAIL  %-26s %s\n' "theory_metadata" "$meta"
fi

# The TypeTable decision procedure follows resolved transparent primitive
# aliases -- including beneath negation, where the old set engine preserved
# unknown (the third W3292 is that coverage gain: ¬Alias ∩ i32 now decides,
# while the opaque pointer complement stays silent as it must). The two
# written cases the algebra refutes are E3111 by default (EXPECT, reject by
# default); the annotations are advisory under --lint only.
sub=$("$BIN" tests/pfront/107_uninhabited_let.pie -I stdlib -I . --no-opt --lint 2>&1)
sub_default=$("$BIN" tests/pfront/107_uninhabited_let.pie -I stdlib -I . --no-opt 2>&1)
sub_w=$(echo "$sub" | grep -c 'warning\[W3292\]')
sub_default_w=$(echo "$sub_default" | grep -c 'warning\[W3292\]')
sub_alias_w=$(echo "$sub" | grep -c 'warning\[W3291\]')
sub_default_alias_w=$(echo "$sub_default" | grep -c 'warning\[W3291\]')
sub_proc=$(echo "$sub" | grep -c 'type procedure   : 6 queries, 4 proved empty, 1 refuted')
if [ "$sub_w" = "3" ] && [ "$sub_default_w" = "0" ] \
   && [ "$sub_alias_w" = "1" ] && [ "$sub_default_alias_w" = "0" ] \
   && [ "$sub_proc" = "1" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (transparent aliases + conservative opaque complement; lint only)\n' "subtype_annotation"
else
  fail=$((fail+1)); printf '  FAIL  %-26s binding=%s/%s alias=%s/%s proc=%s\n' \
    "subtype_annotation" "$sub_w" "$sub_default_w" \
    "$sub_alias_w" "$sub_default_alias_w" "$sub_proc"
fi

# 31/35 must actually FIRE at their `|>` sites.
f31=$("$BIN" tests/pfront/31_trs_rule.pie 2>&1 | grep -oE '[0-9]+ firings' | grep -oE '^[0-9]+')
f35=$(trs_ast 35_egraph_rewrite | sed -n "/fn 'f'/,\$p" | grep -c "binary <<")
if [ "${f31:-0}" -ge 1 ] && [ "$f35" = "1" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (31 fires %s, 35 normalises to n << 1)\n' "trs_fires" "$f31"
else
  fail=$((fail+1)); printf '  FAIL  %-26s 31 firings=%s 35 shl=%s\n' "trs_fires" "${f31:-0}" "$f35"
fi

# Symbolic execution + the two sibling flow analyses (narrow, absint) on
# tests/pfront/82_symexe_paths.pie. Every line below is a TRUTH about that
# file: what must be said, and — just as important — what must stay silent.
sx=$("$BIN" tests/pfront/82_symexe_paths.pie -I stdlib -I . --refuse 2>&1)
sx_ok=1
sx_why=""
need() { echo "$sx" | grep -q "$1" || { sx_ok=0; sx_why="$sx_why missing[$2]"; }; }
deny() { echo "$sx" | grep -q "$1" && { sx_ok=0; sx_why="$sx_why noise[$2]"; }; }
need '82_symexe_paths.pie:15:27: error\[E4055\].*divisor is 0 when a != 0' "E4055 a%z with witness"
need '82_symexe_paths.pie:29:5: error\[E4057\].*when n > 10'                "E4057 assert on path"
need '82_symexe_paths.pie:8:27: note\[N4056\].*requires x > 5'                "N4056 nested contradiction"
deny '82_symexe_paths.pie:8:[0-9]*: error\[E4055\]'                          "E4055 on pruned path"
deny '82_symexe_paths.pie:22:[0-9]*: error\[E4055\]'                         "E4055 y/x with x!=0"
deny '82_symexe_paths.pie:38:[0-9]*: note\[N4056\]'                            "N4056 after break-loop"
deny '82_symexe_paths.pie:50:[0-9]*: note\[N4056\]'                            "N4056 after rejoin"
deny '82_symexe_paths.pie:8:10: warning\[W4120\]'                              "narrow: then-facts leaked into else"
deny '82_symexe_paths.pie:42:[0-9]*: warning\[W4120\]'                         "narrow: while exit ignores break"
deny '82_symexe_paths.pie:50:[0-9]*: warning\[W4120\]'                         "narrow: else sees then"
deny '82_symexe_paths.pie:15:17: warning\[W4130\]'                             "absint: 10/a after a==0 return"
if [ $sx_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (E4055/E4057/N4056 with witnesses; no noise on pruned paths)\n' "symexe_paths"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "symexe_paths" "$sx_why"
fi

# Normalisation by evaluation on tests/pfront/83_nbe_normalise.pie: the shape
# of each function's normal form, including the reductions that must NOT
# happen (capture, mut) and the ones that must be done carefully (effects).
nb=$("$BIN" tests/pfront/83_nbe_normalise.pie -I stdlib -I . --emit-ast --quiet 2>&1)
# `sed -n "/start/,/end/p"` needs BOTH ends: called with one argument the range
# never closes and `$2` under `set -u` aborts the whole script. A missing end
# means "to the end of the dump", which is what the one-argument callers want.
sect() { local _end="${2:-}"; if [ -n "$_end" ]; then echo "$nb" | sed -n "/^  fn '$1'/,/^  fn '$_end'/p"; else echo "$nb" | sed -n "/^  fn '$1'/,\$p"; fi; }
nb_ok=1; nb_why=""
# Called as `chk $(cond && echo 1) "label"`. When cond is false the substitution
# yields nothing, so $1 is empty and $2 is the LABEL -- but the label then lands
# in $1 and $2 is unbound, which under `set -u` aborts the run instead of
# reporting the failed check. `:-` on both keeps the failure a failure.
chk() { [ "${1:-}" = "1" ] || { nb_ok=0; nb_why="$nb_why ${2:-}"; }; }
pc=$(sect pure_chain once)
chk $([ "$(echo "$pc" | grep -c "lambda")" = 0 ] && [ "$(echo "$pc" | grep -c "int 7i64")" = 1 ] && [ "$(echo "$pc" | grep -c "int 10i64")" = 1 ] && echo 1) "pure_chain->7+k(10),no lambdas"
on=$(sect once ordered)
chk $([ "$(echo "$on" | grep -c "ident 'read'")" = 1 ] && [ "$(echo "$on" | grep -c "let 'x'")" = 1 ] && echo 1) "once:read() bound by ONE let"
od=$(sect ordered capture | grep -n "int 1i64\|int 2i64" | head -2 | cut -d: -f1 | tr '\n' ' ')
chk $([ "$(sect ordered capture | grep -c "ident 'emit'")" = 2 ] && [ "$(echo $od | awk '{print ($1<$2)?1:0}')" = 1 ] && echo 1) "ordered:emit(1) before emit(2), each once"
chk $([ "$(sect capture mutable | grep -c "ident 'addn'")" -ge 1 ] && echo 1) "capture:beta refused, call kept"
chk $([ "$(sect mutable eta | grep -c "ident 'g'")" -ge 2 ] && echo 1) "mutable:mut lambda never inlined"
chk $([ "$(sect eta escape | grep -c "ident 'emit'")" = 1 ] && [ "$(sect eta escape | grep -c "lambda")" = 0 ] && echo 1) "eta:e(7)->emit(7)"
es=$(sect escape use)
chk $([ "$(echo "$es" | grep -c "lambda")" = 1 ] && [ "$(echo "$es" | grep -c "int 5i64")" = 1 ] && [ "$(echo "$es" | grep -c "ident 'n'")" = 0 ] && echo 1) "escape:closure materialised with n:=5"
nbr=$("$BIN" tests/pfront/83_nbe_normalise.pie -I stdlib -I . 2>&1 | grep "nbe-rewrites")
chk $(echo "$nbr" | grep -q "refused: 1 capture" && echo 1) "exactly one capture refusal counted"
if [ $nb_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (beta/delta/eta real; effects once+ordered; capture+mut refused)\n' "nbe_normalise"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "nbe_normalise" "$nb_why"
fi

# E-class analysis: `x + 5` must come out of the e-graph (the TRS cannot
# normalise under commutativity), the fold must be the ANALYSIS's, and the
# unsound set must be reported as a contradiction rather than extracted.
ea=$("$BIN" tests/pfront/84_eclass_analysis.pie -I stdlib -I . --emit-ast --quiet 2>&1 | sed -n "/let 'r'/,/let 'wrong'/p")
er=$("$BIN" tests/pfront/84_eclass_analysis.pie -I stdlib -I . 2>&1)
ea_ok=1; ea_why=""
echo "$ea" | grep -q "int 5" || { ea_ok=0; ea_why="$ea_why no-x+5"; }
[ "$(echo "$ea" | grep -c "int 2i64\|int 3i64")" = 0 ] || { ea_ok=0; ea_why="$ea_why 2,3-survive"; }
echo "$er" | grep -q "eclass-analysis .*[1-9][0-9]* folds" || { ea_ok=0; ea_why="$ea_why no-analysis-fold"; }
echo "$er" | grep -q "warning\[W4034\].*constants 0 and 2" || { ea_ok=0; ea_why="$ea_why no-W4034"; }
echo "$er" | grep -q "1 contradictions" || { ea_ok=0; ea_why="$ea_why contradiction-count"; }
if [ $ea_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (x+5 via saturation+analysis fold; unsound set -> W4034)\n' "eclass_analysis"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "eclass_analysis" "$ea_why"
fi

# UB lattice: poison flows through bindings and arithmetic; the USE is the
# diagnostic point, with the origin and the binding it came through. A
# re-tagged `mut` must be silent; statements after `ub!` are dead.
ub=$("$BIN" tests/pfront/85_ub_poison.pie -I stdlib -I . 2>&1)
ub_ok=1; ub_why=""
uneed() { echo "$ub" | grep -q "$1" || { ub_ok=0; ub_why="$ub_why missing[$2]"; }; }
udeny() { echo "$ub" | grep -q "$1" && { ub_ok=0; ub_why="$ub_why noise[$2]"; }; }
uneed '85_ub_poison.pie:11:12: warning\[W4140\].*branch condition.*from `poison` at 7:17 via `q`'  "branch via q"
uneed '85_ub_poison.pie:13:12: warning\[W4140\].*call argument.*via `bad`'                          "call arg"
uneed '85_ub_poison.pie:15:19: warning\[W4141\]: shift by 8 on a 8-bit value is poison'              "shift width"
uneed '85_ub_poison.pie:18:12: warning\[W4140\].*from a poison shift at 15:19 via `m`'               "shift poison via mut"
udeny '85_ub_poison.pie:21:[0-9]*: warning\[W4140\]'                                                  "re-tagged mut reported"
uneed '85_ub_poison.pie:23:15: warning\[W4140\].*written to memory'                                   "store of poison"
uneed '85_ub_poison.pie:25:43: warning\[W4140\].*branch condition'                                    "lambda body scanned"
uneed '85_ub_poison.pie:27:16: note\[N4142\]: 2 statements after this `ub!` can never run'           "dead after ub!"
udeny '85_ub_poison.pie:9:[0-9]*: warning\[W4140\]'                                                   "arithmetic on poison is not yet UB"
if [ $ub_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (poison tracked to its USE with origin; mut re-tag silent; dead after ub!)\n' "ub_poison"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "ub_poison" "$ub_why"
fi

# Size-change termination: structural descent and BOUNDED integer descent
# prove termination; an unbounded `n - 1` does not (fact(-1) loops); every
# argument unchanged with no guard is a proved loop; a shadowing local is
# not the parameter.
sct=$("$BIN" tests/pfront/86_sct_termination.pie -I stdlib -I . --lint 2>&1)
sct_ok=1; sct_why=""
sneed() { echo "$sct" | grep -q "$1" || { sct_ok=0; sct_why="$sct_why missing[$2]"; }; }
sdeny() { echo "$sct" | grep -q "$1" && { sct_ok=0; sct_why="$sct_why noise[$2]"; }; }
sneed '86_sct_termination.pie:11:1: note\[N4151\]: recursion of `len` terminates.*structural descent'   "structural"
sneed '86_sct_termination.pie:16:1: note\[N4151\]: recursion of `fib` terminates'                       "bounded by early return"
sneed '86_sct_termination.pie:25:18: note\[N4152\]: recursion of `fact` is not proved.*nothing bounds it below' "unbounded decrement"
sneed '86_sct_termination.pie:29:14: warning\[W4150\]: this call to `spin` passes every parameter unchanged' "proved loop"
sneed '86_sct_termination.pie:32:1: note\[N4151\]: recursion of `ack` terminates'                       "lexicographic via closure"
sneed '86_sct_termination.pie:41:1: note\[N4151\]: recursion of `halve` terminates'                     "halving with n>0"
sneed '86_sct_termination.pie:48:1: note\[N4151\]: recursion of `ev` terminates'                        "mutual recursion"
sneed '86_sct_termination.pie:64:11: note\[N4152\]: recursion of `swap` is not proved.*rearranged'      "rotation is not descent"
sneed '86_sct_termination.pie:72:13: note\[N4152\]: recursion of `shadow` is not proved'                "shadowing local is not the param"
sneed 'sct-verdicts     : 6 terminating, 3 not proved, 1 proved loops, 0 unknown'                       "verdict counts"
sdeny '86_sct_termination.pie:\(6[0-9]\|7[0-9]\):[0-9]*: warning\[W4150\]'                              "guarded/changed call called a loop"
if [ $sct_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (structural + bounded descent proved; unbounded/rotating not; unchanged self-call = loop)\n' "sct_termination"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "sct_termination" "$sct_why"
fi
# the proofs are --lint advisories; the default build stays quiet about them
if "$BIN" tests/pfront/86_sct_termination.pie -I stdlib -I . 2>&1 | grep -q 'N4151'; then
  fail=$((fail+1)); printf '  FAIL  %-26s N4151 emitted without --lint\n' "sct_quiet"
else
  pass=$((pass+1)); printf '  PASS  %-26s (termination proofs only under --lint)\n' "sct_quiet"
fi

# Ownership of `alloc`-ed blocks: exactly one `free` on every path, nothing
# after it. Aliases share the resource; escapes (call arg, return) are not
# leaks; defer releases at scope exit; a loop body re-frees an outer block.
own=$("$BIN" tests/pfront/87_ownership.pie -I stdlib -I . --refuse 2>&1)
own_ok=1; own_why=""
oneed() { echo "$own" | grep -q "$1" || { own_ok=0; own_why="$own_why missing[$2]"; }; }
odeny() { echo "$own" | grep -q "$1" && { own_ok=0; own_why="$own_why noise[$2]"; }; }
oneed '87_ownership.pie:20:7: error\[E4160\]: `p` is freed here but was already freed at 19:7'            "double free"
oneed '87_ownership.pie:27:7: error\[E4161\]: `p` is used here but was freed at 26:7'                     "use after free"
oneed '87_ownership.pie:35:11: note\[N4165\]: `p` allocated at 32:21 may leak.*`if` at 33:7 takes its then branch' "path-dependent leak"
oneed '87_ownership.pie:41:12: warning\[W4162\]: `p` allocated at 40:21 is never freed'                   "leak"
oneed '87_ownership.pie:49:7: error\[E4161\]: `p` is used here but was freed at 48:7'                     "free through alias"
oneed '87_ownership.pie:65:7: error\[E4160\]: `p` is freed here and again by the `defer` at 63:7'         "defer + free"
oneed '87_ownership.pie:73:9: note\[N4163\]: `p` may be freed twice: this `free` is inside the `while` at 72:7' "loop-carried double free"
oneed '87_ownership.pie:80:9: error\[E4166\]: `p` is reassigned here while it still owns'                 "overwritten while owned"
oneed '87_ownership.pie:87:7: error\[E4161\]: `p` is used here but was freed at 86:7'                     "param use after free"
odeny '87_ownership.pie:1[0-3]:[0-9]*: \(warning\|note\|error\)\[[WNE]416'                            "the good case reported"
odeny '87_ownership.pie:5[2-8]:[0-9]*: \(warning\|note\|error\)\[[WNE]416'                            "escape reported as leak"
odeny '87_ownership.pie:8[6-7]:[0-9]*: \(warning\|error\)\[[WE]4162\]'                                "parameter reported as leak"
oneed 'ownership-bugs   : 2 double free, 3 use-after-free, 1 leaks, 1 overwritten-while-owned, 3 path-dependent notes' "counts"
# The gate is what makes those counts consequential: six findings are undefined,
# so they are errors, exit is 2, and the leak is withheld by name because a leak
# is defined. If this line says "clean" the gate lost its findings; if it says
# "0 withheld" it promoted something it should not have.
oneed 'theory-gate      : reject (2 double free, 3 use-after-free, 0 leak, 1 overwrite, 0 div-zero, 0 assert-fail, 0 uninhabited; 0 advised: warnings, --refuse makes them errors; 4 withheld: 1 leaks, 3 notes, 0 outside-fn, 0 duplicate)' "gate verdict"
if [ $own_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (double free / UAF / leak / defer / alias / loop / overwrite; escapes and params quiet)\n' "ownership"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "ownership" "$own_why"
fi

# (The `audit_instrument` case retired with the AIR 3.1 `--air-audit` lowering
# audit: the script moved to legacy/tests/pfront/, and the AIR 4 corpus gate --
# 497/497 lowered + `air4 check` -- supersedes what it guarded.)

# The ownership gate's POLICY, which is the part that has to be right.
#
# One source, three invocations. Default (sovereign): every proof is a warning,
# the build passes with rc 1. `--deny-leaks`: the provable leak alone becomes an
# error (rc 2); the other proofs stay warnings. `--refuse`: every proof is an
# error (rc 2). The gate moves severity and never text.
og_default=$("$BIN" tests/pfront/98_ownership_gate.pie -I stdlib -I . 2>&1); og_rc=$?
og_deny=$("$BIN" tests/pfront/98_ownership_gate.pie -I stdlib -I . --deny-leaks 2>&1); og_drc=$?
og_refuse=$("$BIN" tests/pfront/98_ownership_gate.pie -I stdlib -I . --refuse 2>&1); og_frc=$?
og_ok=1; og_why=""
ogreq() { echo "$1" | grep -q "$2" || { og_ok=0; og_why="$og_why missing[$3]"; }; }
ogdeny() { echo "$1" | grep -q "$2" && { og_ok=0; og_why="$og_why noise[$3]"; }; }
[ "$og_rc" = 1 ] || { og_ok=0; og_why="$og_why default-exit($og_rc)"; }
[ "$og_drc" = 2 ] || { og_ok=0; og_why="$og_why deny-exit($og_drc)"; }
[ "$og_frc" = 2 ] || { og_ok=0; og_why="$og_why refuse-exit($og_frc)"; }
ogreq "$og_default" 'theory-gate      : quiet (1 double free, 0 use-after-free, 0 leak, 0 overwrite, 1 div-zero, 0 assert-fail, 1 uninhabited; 3 advised' "default verdict"
ogreq "$og_deny"    'theory-gate      : reject (1 double free, 0 use-after-free, 1 leak, 0 overwrite, 1 div-zero, 0 assert-fail, 1 uninhabited; 3 advised' "deny-leaks verdict"
ogreq "$og_deny"    '\[deny-leaks\]' "the flag is named in the report"
ogreq "$og_refuse"  'theory-gate      : reject (1 double free, 0 use-after-free, 0 leak, 0 overwrite, 1 div-zero, 0 assert-fail, 1 uninhabited; 0 advised' "refuse verdict"
# Default: the proofs are warnings, so there is no error at all.
ogdeny "$og_default" 'error\[' "default build has an error"
ogreq "$og_default" '98_ownership_gate.pie:17:7: warning\[W4160\]' "default double free is a warning"
ogreq "$og_default" '98_ownership_gate.pie:23:12: warning\[W4162\]' "default leak is a warning"
# --deny-leaks: only the leak is promoted.
ogreq "$og_deny"    '98_ownership_gate.pie:23:12: error\[E4162\]'   "deny leak is an error"
ogreq "$og_deny"    '98_ownership_gate.pie:17:7: warning\[W4160\]'  "deny-leaks keeps the double free a warning"
ogdeny "$og_deny"   'error\[E4160\]' "deny-leaks promoted a double free"
# --refuse: every proof is an error.
ogreq "$og_refuse"  '98_ownership_gate.pie:17:7: error\[E4160\]'  "refuse double free is an error"
ogreq "$og_refuse"  '98_ownership_gate.pie:50:12: error\[E4055\]' "refuse symexe promoted"
ogreq "$og_refuse"  '98_ownership_gate.pie:56:1: error\[E4250\]'  "refuse mu-type promoted"
ogdeny "$og_refuse" 'error\[E4162\]' "refuse promoted the leak without --deny-leaks"
# A note is never promoted, in any mode: it is a possibility, not a proof.
ogreq "$og_default" 'note\[N4165\]' "default keeps the note"
ogreq "$og_deny"    'note\[N4165\]' "deny keeps the note"
ogreq "$og_refuse"  'note\[N4165\]' "refuse keeps the note"
# The summary must agree with the lines above it, in every mode.
ogreq "$og_default" 'errors    : 0' "default summary errors"
ogreq "$og_deny"    'errors    : 1' "deny summary errors"
ogreq "$og_refuse"  'errors    : 3' "refuse summary errors"
if [ $og_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (undefined rejects; leak needs --deny-leaks; notes never promote)\n' "ownership_gate"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "ownership_gate" "$og_why"
fi

# A final theory-gate rejection must happen BEFORE either AIR writer decides
# whether to publish. Check fresh and stale outputs for each profile, both
# profiles together, and --quiet. A withheld leak is the warning-only control:
# it still emits by default, while --deny-leaks removes/refuses the artifact.
pg_dir=$(mktemp -d /tmp/pf_air_publish.XXXXXX)
pg_src="$pg_dir/refusal.pie"
cp tests/pfront/144_air_refusal_not_published.pie "$pg_src"
# AIR 4 writes FILE.air by default; there is one artifact to withhold now.
pg_ok=1; pg_why=""
for freshness in fresh stale; do
  rm -f "$pg_dir/refusal.air"
  if [ "$freshness" = stale ]; then
    printf 'stale artifact\n' > "$pg_dir/refusal.air"
  fi
  "$BIN" "$pg_src" --plain --refuse > "$pg_dir/air-$freshness.log" 2>&1
  pg_rc=$?
  [ "$pg_rc" = 2 ] || { pg_ok=0; pg_why="$pg_why air-$freshness-exit($pg_rc)"; }
  grep -q 'E4160' "$pg_dir/air-$freshness.log" || { pg_ok=0; pg_why="$pg_why air-$freshness-missing-E4160"; }
  [ ! -e "$pg_dir/refusal.air" ] || { pg_ok=0; pg_why="$pg_why air-$freshness-kept-artifact"; }
done
# Quiet mode changes presentation, not the contract decision.
rm -f "$pg_dir/refusal.air"
"$BIN" "$pg_src" --quiet --refuse > "$pg_dir/quiet.log" 2>&1
pg_rc=$?
[ "$pg_rc" = 2 ] || { pg_ok=0; pg_why="$pg_why quiet-exit($pg_rc)"; }
[ ! -e "$pg_dir/refusal.air" ] || { pg_ok=0; pg_why="$pg_why quiet-published-artifact"; }

cat > "$pg_dir/leak.pie" <<'PIE'
fn main : () -> i64 ! [Alloc]
  | () ->
      let p : *u8 = alloc [u8; 8]
      0i64
PIE
"$BIN" "$pg_dir/leak.pie" --lint --plain > "$pg_dir/leak-warning.log" 2>&1
pg_warn_rc=$?
[ "$pg_warn_rc" = 1 ] || { pg_ok=0; pg_why="$pg_why withheld-leak-exit($pg_warn_rc)"; }
grep -q 'W4162' "$pg_dir/leak-warning.log" || { pg_ok=0; pg_why="$pg_why missing-warning-control"; }
[ -f "$pg_dir/leak.air" ] || { pg_ok=0; pg_why="$pg_why withheld-leak-did-not-emit"; }
printf 'stale artifact\n' > "$pg_dir/leak.air"
"$BIN" "$pg_dir/leak.pie" --lint --deny-leaks --plain > "$pg_dir/leak-denied.log" 2>&1
pg_deny_rc=$?
[ "$pg_deny_rc" = 2 ] || { pg_ok=0; pg_why="$pg_why deny-leaks-exit($pg_deny_rc)"; }
grep -q 'E4162' "$pg_dir/leak-denied.log" || { pg_ok=0; pg_why="$pg_why missing-promoted-leak"; }
[ ! -e "$pg_dir/leak.air" ] || { pg_ok=0; pg_why="$pg_why deny-leaks-kept-artifact"; }
rm -rf "$pg_dir"
if [ $pg_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (gate verdict precedes AIR publication; warning control stays allowed)\n' "air_publication_gate"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "air_publication_gate" "$pg_why"
fi

# Effect handlers: a perform not caught by an enclosing handle must be in
# the written row; calls carry their callee's row; resume is counted per
# path (tail-resumptive → NF_TAIL, multi-shot, stray, escaping); dead arms
# and arm arity. Unannotated functions are not nagged.
eh=$("$BIN" tests/pfront/88_handlers.pie -I stdlib -I . --lint 2>&1)
eh_ok=1; eh_why=""
hneed() { echo "$eh" | grep -q "$1" || { eh_ok=0; eh_why="$eh_why missing[$2]"; }; }
hdeny() { echo "$eh" | grep -q "$1" && { eh_ok=0; eh_why="$eh_why noise[$2]"; }; }
hneed '88_handlers.pie:23:7: warning\[W4180\]: `Ask.ask` is performed here.*row of `forgets` (`! \[IO\]`) does not list `Ask`' "undeclared perform"
hneed '88_handlers.pie:27:15: warning\[W4181\]: calling `asks` performs `Ask`'                              "call leaks effect"
hneed '88_handlers.pie:33:9: note\[N4187\]: arm for `ask` is tail-resumptive'                               "tail-resumptive"
hneed '88_handlers.pie:41:13: note\[N4182\]: the continuation of `ask` is resumed more than once'           "multi-shot sequential"
hneed '88_handlers.pie:42:9: note\[N4185\]: the handled computation can never perform `Tell.tell`'          "dead arm"
hneed '88_handlers.pie:46:11: note\[N4183\]: `resume` outside a handler arm'                               "stray resume (note: no handle in the fn)"
hneed '88_handlers.pie:53:[0-9]*: warning\[W4184\]: `resume` inside a closure'                             "escaping resume"
hneed '88_handlers.pie:70:9: warning\[W4186\]: this arm binds 2 values but `Tell.tell` carries 1'          "arm arity"
hneed '88_handlers.pie:80:27: note\[N4182\]: the continuation of `ask` is resumed inside a loop'            "multi-shot loop"
hdeny '88_handlers.pie:1[6-8]:[0-9]*: warning\[W418'                                                        "declared row reported"
hdeny '88_handlers.pie:3[0-3]:[0-9]*: warning\[W418'                                                        "lexically handled perform reported"
hdeny '88_handlers.pie:5[89]:[0-9]*: \(warning\|note\)\[[WN]418[27]'                                        "mixed abort/resume arm given a verdict"
hdeny 'W4072'                                                                                               "phantom op operation (parser)"
if [ $eh_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (undeclared/leaked effects; tail/multi-shot/stray/escaping resume; dead arm; arity)\n' "handlers"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "handlers" "$eh_why"
fi

# Closures: escape classification decides inlining (N4192, NF_NOESCAPE) and
# boxing (a written `let mut` captured by an escaping closure → W4190 and
# NF_ADDR_TAKEN on the binder); stale capture; lambda call arity; shadowing
# inner names are not captures.
cl=$("$BIN" tests/pfront/89_closures.pie -I stdlib -I . --lint 2>&1)
cl_ok=1; cl_why=""
cneed() { echo "$cl" | grep -q "$1" || { cl_ok=0; cl_why="$cl_why missing[$2]"; }; }
cdeny() { echo "$cl" | grep -q "$1" && { cl_ok=0; cl_why="$cl_why noise[$2]"; }; }
cneed '89_closures.pie:11:17: note\[N4192\]: the lambda bound to `add` does not escape and is called exactly once' "inline candidate"
cneed '89_closures.pie:18:18: warning\[W4190\]: this closure writes to the captured `let mut c` and is returned'   "boxed mutable capture"
cneed '89_closures.pie:26:9: note\[N4191\]: `x` is reassigned here after the closure `f` (created at 25:15)'       "stale capture"
cneed '89_closures.pie:39:8: warning\[W4193\]: `g` is a lambda of 2 parameters but is called here with 1 argument' "lambda arity"
cneed 'closure-escape   : 2 escape (1 returned, 1 as argument, 0 stored, 0 via another closure), 5 do not (1 immediate, 4 inline candidates' "escape census"
cneed 'closures         : 7 lambdas, 4 captures (2 mutable, 1 written; max 1 per closure), 1 binders marked address-taken' 'capture census (shadowed `n` not captured)'
cdeny '89_closures.pie:3[0-4]:[0-9]*: warning\[W419'                                                              "immutable capture passed to a call warned"
cdeny '89_closures.pie:4[6-9]:[0-9]*: \(warning\|note\)\[[WN]419[013]'                                             'shadowing inner `n` treated as a capture'
if [ $cl_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (escape/inline, boxed mutable capture, stale capture, lambda arity; shadowing quiet)\n' "closures"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "closures" "$cl_why"
fi

# CPS: the translation must produce the right shapes (loop continuations,
# contified local fn, inline continuation for a non-tail call) and the right
# verdicts (W4200 on a misplaced `tail`, N4201 on an unannotated self tail
# call, N4203 on a contified local fn); an escaping lambda stays a letf.
cp=$("$BIN" tests/pfront/90_cps.pie -I stdlib -I . --lint --emit-cps 2>&1)
cp_ok=1; cp_why=""
pneed() { echo "$cp" | grep -q "$1" || { cp_ok=0; cp_why="$cp_why missing[$2]"; }; }
pdeny() { echo "$cp" | grep -q "$1" && { cp_ok=0; cp_why="$cp_why noise[$2]"; }; }
pneed '90_cps.pie:12:58: warning\[W4200\]: `tail` here is not a tail call: its result flows into the enclosing expression' "tail misuse"
pneed '90_cps.pie:8:27: note\[N4201\]: this self-call to `count_down` is in tail position'                           "self tail call"
pneed '90_cps.pie:17:18: note\[N4203\]: `done` is called 3 times, always with the same continuation'                 "contified"
pneed 'count_down(t[0-9]*, t[0-9]*; k_ret)   ; self tail call → loop'                                                 "self tail call in the term"
pneed 'letj done_[0-9]*(r_[0-9]*; k[0-9]*) =   ; contified'                                                            "letj in the term"
pneed 'letf add_[0-9]*(x_[0-9]*; k[0-9]*) =$'                                                                         "escaping lambda stays letf"
pneed 'bad_tail(t[0-9]*; λt[0-9]*\.)'                                                                                 "inline continuation for non-tail call"
pneed 'let t[0-9]* = < i_[0-9]* limit_[0-9]*'                                                                          "while as loop continuation (param resolved)"
pneed 'cps-contract     : 0 η, 2 β (join inlined), 0 dead joins, 1 contified'                                          "contraction census"
if [ "$(echo "$cp" | grep -c 'warning\[W4200\]')" != "1" ]; then cp_ok=0; cp_why="$cp_why W4200-count"; fi
if [ $cp_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (self tail → loop, W4200 misuse, contified join, while as letk, non-tail inline continuation)\n' "cps"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "cps" "$cp_why"
fi

# Decision trees: shapes and the self-check. A complete enum switch has no
# default; the two-column function shares subtrees; the dense integer
# dispatch is flagged for a jump table; or-patterns expand rows; a guard is a
# leaf with a fallthrough; every sample the tree is run on agrees with naive
# first-match.
dt=$("$BIN" tests/pfront/91_matching.pie -I stdlib -I . --lint --emit-dtree 2>&1)
dt_ok=1; dt_why=""
dneed() { echo "$dt" | grep -q "$1" || { dt_ok=0; dt_why="$dt_why missing[$2]"; }; }
ddeny() { echo "$dt" | grep -q "$1" && { dt_ok=0; dt_why="$dt_why noise[$2]"; }; }
dneed '=== dtree: fn area @12:1 ===   \[3 rows, tree 4 → dag 4 nodes, worst 1 tests, 3/3 samples agree, complete\]' "complete enum switch"
dneed '=== dtree: fn classify @18:1 ===   \[6 rows, tree 16 → dag 13 nodes, worst 3 tests, 6/6 samples agree, complete\]' "two-column DAG sharing"
dneed '=== dtree: fn digit_name @27:1 ===   \[6 rows, tree 7 → dag 7 nodes, worst 1 tests, 7/7 samples agree, dense\]' "dense switch"
dneed '=== dtree: fn small @36:1 ===   \[4 rows (or-expanded)'                                                     "or-pattern rows"
dneed 'arm 0 if guard'                                                                                              "guard leaf"
dneed '91_matching.pie:27:1: note\[N4210\]: these clauses dispatch on 5 values in one dense switch'               "N4210"
dneed 'switch x.0.0'                                                                                                "nested payload occurrence"
ddeny 'matching-BUG'                                                                                                "tree disagrees with first-match"
if echo "$dt" | grep -q 'matching-verify  : [0-9]* samples run through the trees, [0-9]* agree with first-match, 0 disagree'; then :; else dt_ok=0; dt_why="$dt_why verify"; fi
if [ $dt_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (complete enum switch, shared DAG, dense jump table, or-rows, guard fallthrough, 0 disagreements)\n' "dtree"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "dtree" "$dt_why"
fi

# Dense scalar-match analysis is a lowering input, and a wildcard must certify
# an infinite integer/char domain as exhaustive rather than inventing a gap.
ms=$("$BIN" tests/exec/pear/p110_dense_switch.pie -I stdlib -I . --lint --emit-dtree 2>&1)
ms_rc=$?
ms_dense=$(echo "$ms" | grep -Ec 'dtree: (match|fn) .*dense]')
ms_false_gap=$(echo "$ms" | grep -c 'warning\[W4090\]')
if [ "$ms_rc" = "0" ] && [ "$ms_dense" = "3" ] && [ "$ms_false_gap" = "0" ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (dense int/char/clause flags; wildcard proves exhaustive)\n' "dense_match_certificate"
else
  fail=$((fail+1)); printf '  FAIL  %-26s rc=%s dense=%s false-gap=%s\n' \
    "dense_match_certificate" "$ms_rc" "$ms_dense" "$ms_false_gap"
fi

# Qualifiers: purity must be interprocedural (bump_twice impure only through
# bump; wasted stays pure), recursion must not break purity, pointer
# parameters that are only read are flagged, discarded pure results warn,
# and extern/bodiless declarations are never called pure.
ql=$("$BIN" tests/pfront/92_quals.pie -I stdlib -I . --lint --emit-ast 2>&1)
ql_ok=1; ql_why=""
qneed() { echo "$ql" | grep -q "$1" || { ql_ok=0; ql_why="$ql_why missing[$2]"; }; }
qdeny() { echo "$ql" | grep -q "$1" && { ql_ok=0; ql_why="$ql_why noise[$2]"; }; }
qneed '92_quals.pie:45:13: warning\[W4220\]: the result of `square` is discarded; analysis found no external writes in `square`'   "discarded pure result"
qneed '92_quals.pie:46:10: warning\[W4220\]: the result of `tri` is discarded.*termination is not established'      "discarded recursive pure result"
qneed '92_quals.pie:25:5: note\[N4223\]: pointer parameter `c` is not directly written or retained'                    "read-only pointer param"
qneed '92_quals.pie:11:1: note\[N4222\]: `tri` has no proven external writes; its result may depend on memory read through arguments (but it may not terminate)' "recursive fn pure"
qneed "^  fn 'square' pure"                                                                                          "NF_PURE_FN on square"
qneed "^  fn 'peek' pure"                                                                                            "NF_PURE_FN on peek"
qneed "pat-ident 'c' readonly"                                                                                       "NF_READONLY_PARAM"
qdeny "^  fn 'bump' pure"                                                                                            "bump (writes through param) marked pure"
qdeny "^  fn 'bump_twice' pure"                                                                                      "bump_twice (calls bump) marked pure"
qdeny "^  fn 'shout' pure"                                                                                           "shout (calls extern) marked pure"
qdeny "^  fn 'fresh' pure"                                                                                           "fresh (allocates) marked pure"
qdeny 'note\[N4222\]: `emit` has no proven external writes'                                                                                "extern marked pure"
qneed 'quals            : 10 fns in 2 rounds: 4 no-write, 0 globals-read, 1 allocating, 2 impure, 2 unknown (2 may diverge)'          "census"
if [ $ql_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (interprocedural purity, recursion stays pure, read-only params flagged, W4220 discarded results, externs impure)\n' "quals"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "quals" "$ql_why"
fi

# Commutativity: a sum+max loop is a reduction (flag + N4230), an LWW
# assignment among commuting updates is named (N4231), xor-then-multiply
# is NOT a monoid (mixed), an impure call or a heap write keeps the order,
# and independent adjacent lets are flagged.
cm=$("$BIN" tests/pfront/93_commute.pie -I stdlib -I . --lint --emit-ast 2>&1)
cm_ok=1; cm_why=""
cneed() { echo "$cm" | grep -q "$1" || { cm_ok=0; cm_why="$cm_why missing[$2]"; }; }
cdeny() { echo "$cm" | grep -q "$1" && { cm_ok=0; cm_why="$cm_why noise[$2]"; }; }
cneed '93_commute.pie:15:7: note\[N4230\]: loop is a commutative reduction: `s` is a counter (+/-), `m` is a max/min register, `i` steps by a constant (induction)' "sum+max reduction"
cneed '93_commute.pie:29:14: note\[N4231\]: `last` is overwritten here (last writer wins) while every other update in this loop commutes' "LWW pins order"
cneed "^        while reduction.*@15:7"                                                                    "NF_REDUCTION on the loop"
cneed "^        let 'b' indep"                                                                            "NF_INDEPENDENT on independent let"
cneed 'crdt-loops       : 6 loops: 1 commutative reductions, 1 counting, 4 ordered; accumulators .* 1 maxmin, 1 register, 1 mixed'  "census (fnv mixed, shouted ordered, count_up ordered)"
cdeny '93_commute.pie:4[0-9]:.*N4230'                                                                     "fnv called a reduction"
cdeny '93_commute.pie:5[0-9]:.*N4230'                                                                     "impure-call loop called a reduction"
cdeny '93_commute.pie:3[0-9]:.*N4230'                                                                     "prefix-sum (heap write) called a reduction"
c_n4230=$(echo "$cm" | grep -c 'N4230')
[ "$c_n4230" = "1" ] || { cm_ok=0; cm_why="$cm_why n4230=$c_n4230(want 1)"; }
if [ $cm_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (reduction flagged, LWW named, FNV mixed, impure/heap loops ordered, independent lets flagged)\n' "commute"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "commute" "$cm_why"
fi

# Schedule-window sinking: a pure local assign commutes with its
# conflict-free neighbours and bubbles down to its first read. The census
# swap count must be nonzero (the consumer fires), and the swapped program
# still checks clean.
sk=$("$BIN" tests/pfront/95_schedsink.pie -I stdlib -I . --lint 2>&1)
sk_ok=1; sk_why=""
skneed() { echo "$sk" | grep -q "$1" || { sk_ok=0; sk_why="$sk_why missing[$2]"; }; }
skneed 'crdt-schedule    : [1-9][0-9]* swap(s) of pure local assigns past conflict-free neighbours, [1-9][0-9]* live-range statement(s) saved' "sunk to first read"
skneed 'errors    : 0' "clean check"
if [ $sk_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (pure assign bubbled past conflict-free neighbours to its first read, live range shortened)\n' "schedsink"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "schedsink" "$sk_why"
fi

# String interpolation: `\{expr}` inside a literal parses to an interp node
# (string chunks + integer expressions), checks clean, and refuses in a
# pattern position.
it=$("$BIN" tests/pfront/96_interp.pie -I stdlib -I . --lint --emit-ast 2>&1)
it_ok=1; it_why=""
itneed() { echo "$it" | grep -q "$1" || { it_ok=0; it_why="$it_why missing[$2]"; }; }
itneed 'interp !\[IO\]  @10:15' "interp node in the AST"
itneed 'errors    : 0' "clean check"
ip=$("$BIN" tests/pfront/fuzz/interp_pattern.pie 2>&1)
echo "$ip" | grep -q 'E1024' || { it_ok=0; it_why="$it_why missing[pattern refusal E1024]"; }
if [ $it_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (interp node with chunks + exprs, clean check, pattern position refuses E1024)\n' "interp"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "interp" "$it_why"
fi

# Type strata: alias cycles rejected (also the fuzz case `type T = T`),
# recursive decls flagged for the backend, by-value recursion through a
# variant / negative occurrence / non-regular generic recursion each named.
sa=$("$BIN" tests/pfront/94_strata.pie -I stdlib -I . --lint --emit-ast --refuse 2>&1)
sa_ok=1; sa_why=""
sneed() { echo "$sa" | grep -q "$1" || { sa_ok=0; sa_why="$sa_why missing[$2]"; }; }
sdeny() { echo "$sa" | grep -q "$1" && { sa_ok=0; sa_why="$sa_why noise[$2]"; }; }
sneed '94_strata.pie:18:1: error\[E4240\]: type alias `Loop` is defined in terms of itself:'                 "self alias cycle"
sneed '94_strata.pie:21:1: error\[E4240\]: type alias `Ping` is defined in terms of itself (through `Pong`)' "mutual alias cycle"
sneed '94_strata.pie:30:15: note\[N4241\]: enum `List` embeds itself by value through a variant payload'      "variant by-value recursion"
sneed '94_strata.pie:34:17: note\[N4242\]: struct `Handler` occurs in negative position'                     "non-positive"
sneed '94_strata.pie:44:16: error\[E4243\]: non-regular recursive type: `Nest`'                            "non-regular"
sneed "^  struct 'Tree' recursive"                                                                          "NF_RECURSIVE_TY on Tree"
sneed "^  struct 'Link' recursive"                                                                          "NF_RECURSIVE_TY on Link"
sdeny "^  struct 'Box' recursive"                                                                           "Box marked recursive"
sdeny "TreeRef.*E4240"                                                                                      "alias of a recursive struct rejected"
sdeny "Link.*W4243"                                                                                         "regular recursion called non-regular"
# E4240 is not advice: an alias cycle has no expansion, so the compiler refuses
# the program (exit 2). This is the third theory module to reject, alongside
# theory_linearity and theory_symexe -- the gate does not see this one, because
# stratified emits its own Severity.SEV_ERROR directly. Two mechanisms, one
# contract: an error is an error.
printf '%s\n' "$sa" | grep -q 'error\[E4240\]' || { sa_ok=0; sa_why="$sa_why missing[E4240 severity]"; }
"$BIN" tests/pfront/94_strata.pie -I stdlib -I . --refuse >/dev/null 2>&1
[ $? -eq 2 ] || { sa_ok=0; sa_why="$sa_why strata did not exit 2"; }
sneed 'strata           : 13 type decls in 11 strata (depth 1): 11 recursive (7 guarded, 1 by value, 1 via variant), 3 alias cycles, 1 non-regular, 1 non-positive' "census"
fz=$("$BIN" tests/pfront/fuzz/recursive_type.pie --refuse 2>&1)
echo "$fz" | grep -q 'error\[E4240\]: type alias `T` is defined in terms of itself' || { sa_ok=0; sa_why="$sa_why missing[fuzz type T = T]"; }
if [ $sa_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (alias cycles E4240 incl. fuzz `type T = T`, recursive flags, variant/negative/non-regular named, regular generics quiet)\n' "strata"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "strata" "$sa_why"
fi

# The corpus must stay quiet: symexe and narrow may not shout at the stdlib.
# (Before this work narrow emitted ~750 false "contradicts" warnings there.)
noise=0
for f in $(find stdlib -name '*.pie' 2>/dev/null); do
  c=$("$BIN" "$f" -I stdlib -I . 2>&1 | grep -cE "^$f:.*\[(W4055|W4057|N4056|W4120|W4140|W4141|W4150|W4160|W4161|W4162|W4166|W4180|W4181|W4183|W4184|W4186|W4190|W4193|W4194|W4200|W4220|W4221|W4243)\]")
  noise=$((noise+c))
done
if [ "$noise" -eq 0 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (0 W4055/W4057/N4056/W4120/W4140/W4141/W4150/W416x/W418x/W419x/W4200/W422x across stdlib)\n' "flow_noise_floor"
else
  fail=$((fail+1)); printf '  FAIL  %-26s %s flow diagnostics in stdlib\n' "flow_noise_floor" "$noise"
fi

# Phase 2 item 1: row inference is driven by the type IR. The signature check
# and the call-site latent reads take the interned EffRow (the same storage
# the emitter will see), not a re-walk of the syntax; the syntax walk is the
# fallback for a declaration the inferencer never typed. 163 also pins the
# anonymous open tail: the parser marks bare `..` with the row's flag, so
# `row_of_node` must carry the flag or `! [Alloc, ..]` would check as closed.
row163=$("$BIN" tests/pfront/163_row_open_tail.pie -I stdlib -I . 2>&1)
row105=$("$BIN" tests/pfront/105_effect_row_undeclared.pie -I stdlib -I . 2>&1)
r163_ir=$(echo "$row163" | sed -n 's/.*row sources *: \([0-9]*\) reads from the type IR.*/\1/p')
r163_ast=$(echo "$row163" | sed -n 's/.*type IR, \([0-9]*\) from syntax.*/\1/p')
r105_ir=$(echo "$row105" | sed -n 's/.*row sources *: \([0-9]*\) reads from the type IR.*/\1/p')
rows_ok=1; rows_why=""
echo "$row163" | grep -q 'errors    : 0' || { rows_ok=0; rows_why="$rows_why open tail rejected"; }
[ -n "$r163_ir" ] && [ "$r163_ir" -ge 2 ] || { rows_ok=0; rows_why="$rows_why ir reads unreadable"; }
[ -n "$r163_ast" ] && [ "$r163_ast" = "0" ] || { rows_ok=0; rows_why="$rows_why syntax fallback fired"; }
[ -n "$r105_ir" ] && [ "$r105_ir" -ge 1 ] || { rows_ok=0; rows_why="$rows_why 105 not IR-driven"; }
if [ $rows_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (163: %s IR reads, 105: %s; syntax fallback idle)\n' "row_ir_seam" "$r163_ir" "$r105_ir"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "row_ir_seam" "$rows_why"
fi

# Phase 3a: diagnostics carry a second place (label) and a machine-applicable
# suggestion. 164 misses a field (E3104): the diagnostic labels the struct
# declaration, and because a declared name sits within edit distance 2 of the
# miss, the closest name is offered as a replace edit. The unused binding
# (W4001) carries the rename its hint describes. Both render without --lint
# and without --refuse, straight to stdout.
rich164=$("$BIN" tests/pfront/164_diag_labels.pie -I stdlib -I . 2>&1)
rich_ok=1; rich_why=""
echo "$rich164" | grep -q 'struct `Point` is declared here' || { rich_ok=0; rich_why="$rich_why label missing"; }
echo "$rich164" | grep -q 'fix (replace).*`x`  -- a field with a similar name is declared here' || { rich_ok=0; rich_why="$rich_why field fix missing"; }
echo "$rich164" | grep -q 'fix (replace).*`_unused_total`  -- rename the binding to mark it intentionally unused' || { rich_ok=0; rich_why="$rich_why binding fix missing"; }
echo "$rich164" | grep -q 'errors    : 0' || { rich_ok=0; rich_why="$rich_why default build rejects"; }
if [ $rich_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (E3104 label + closest-field fix; W4001 rename fix)\n' "diag_rich"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "diag_rich" "$rich_why"
fi

# Phase 3a slice 2: --fix applies the carried edits to the INPUT FILE in
# place (imports are never rewritten; overlapping edits are skipped). The
# fixture's two suggestions -- the closest-field rename for the E3104 miss
# and the underscore rename for W4001 -- must land, and the fixed file must
# recompile with nothing to say.
fw=$(mktemp -d)
fix_ok=1; fix_why=""
cp tests/pfront/164_diag_labels.pie "$fw/164.pie"
fixout=$("$BIN" "$fw/164.pie" -I stdlib -I . --fix 2>&1)
echo "$fixout" | grep -q 'fix: applied 2 edit(s)' || { fix_ok=0; fix_why="$fix_why summary missing"; }
echo "$fixout" | grep -q 'line 17:11 replace.*`_unused_total`' || { fix_ok=0; fix_why="$fix_why binding fix not recorded"; }
echo "$fixout" | grep -q 'line 12:9' || { fix_ok=0; fix_why="$fix_why field fix not recorded"; }
grep -q '_unused_total' "$fw/164.pie" || { fix_ok=0; fix_why="$fix_why rename not applied"; }
grep -qE 'p\.x[[:space:]]*$' "$fw/164.pie" || { fix_ok=0; fix_why="$fix_why field fix not applied"; }
grep -q 'p\.xs' "$fw/164.pie" && { fix_ok=0; fix_why="$fix_why old spelling survived"; }
fixref=$("$BIN" "$fw/164.pie" -I stdlib -I . 2>&1)
echo "$fixref" | grep -q 'errors    : 0' || { fix_ok=0; fix_why="$fix_why fixed file errors"; }
echo "$fixref" | grep -q 'warnings  : 0' || { fix_ok=0; fix_why="$fix_why fixed file still warns"; }
rm -rf "$fw"
if [ $fix_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (2 edits land; fixed file recompiles clean)\n' "fix_apply"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "fix_apply" "$fix_why"
fi

# Phase 3c: attributes are validated against the known set. Unknown names are
# lint advice (W4280); a known name that cannot be honoured is a default
# warning -- wrong declaration kind (W4281), wrong argument shape (W4282),
# duplicate on one declaration (W4283). The valid forms (#extern("sym"), #cc(c)
# on functions, #align(64) on a struct) are silent -- stdlib's own uses must
# stay clean, which the stdlib gate's unchanged floor pins.
attr165=$("$BIN" tests/pfront/165_attr_check.pie -I stdlib -I . --lint 2>&1)
attr_ok=1; attr_why=""
echo "$attr165" | grep -q 'unknown attribute `#frobnicate`' || { attr_ok=0; attr_why="$attr_why unknown not advised"; }
echo "$attr165" | grep -q 'W4281.*#packed.*does not apply' || { attr_ok=0; attr_why="$attr_why kind check missing"; }
echo "$attr165" | grep -q 'W4282.*#packed.*takes no argument' || { attr_ok=0; attr_why="$attr_why shape check missing"; }
echo "$attr165" | grep -q 'W4283.*duplicate attribute `#inline`' || { attr_ok=0; attr_why="$attr_why duplicate check missing"; }
echo "$attr165" | grep -Eq 'attributes +: 5 attached, 1 unknown \(lint\), 2 misuse, 1 duplicates' || { attr_ok=0; attr_why="$attr_why report wrong"; }
if [ $attr_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (unknown advised; kind/shape/dup warned; valid forms silent)\n' "attr_check"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "attr_check" "$attr_why"
fi

# Theory-layer finishes (no stubs). (1) Pruned SSA: phi placement is filtered
# by the liveness facts -- a variable written in both arms of a diamond and
# never read after the join gets NO phi (ssa-prune counts the suppression),
# while the variable that is read keeps its phi, and every SSA certificate
# stays at 0 errors. (2) CMTT meta-variables with no statically reducible
# definition stay UNSOLVED -- the report says so instead of the placeholder
# flow that marked every meta solved with a synthetic term.
ssa166=$("$BIN" tests/pfront/166_pruned_ssa.pie -I stdlib -I . 2>&1)
hered97=$("$BIN" tests/pfront/97_hered.pie -I stdlib -I . 2>&1)
fin_ok=1; fin_why=""
echo "$ssa166" | grep -q '1 IDF phis (complete)' || { fin_ok=0; fin_why="$fin_why live phi missing"; }
echo "$ssa166" | grep -q 'ssa-prune        : 1 phi placements suppressed' || { fin_ok=0; fin_why="$fin_why dead phi not suppressed"; }
echo "$ssa166" | grep -q 'phi-arg=0 SSA=0' || { fin_ok=0; fin_why="$fin_why ssa cert broken"; }
echo "$hered97" | grep -q 'cmtt-meta        : 2 meta-vars (0 solved, 2 unsolved)' || { fin_ok=0; fin_why="$fin_why cmtt metas not honest"; }
if [ $fin_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (dead phi suppressed, live phi placed, metas honest)\n' "theory_finishes"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "theory_finishes" "$fin_why"
fi

# Phase 3c slice 2: the attribute lowerings. The emitted artifact carries
# what each attribute promised: the extern symbol named from the attribute
# side table (the leading `#[extern("sym")]` form), the cc convention as the
# extern declaration's trailing comment, the alignment in the record's
# stride (a 9-byte packed record answers sizeof 64, alignof 64, and an
# element stride of 64), and #packed on an extern aggregate global is
# load-bearing -- without it the lowerer refuses to emit.
attr167=$("$BIN" tests/pfront/167_attr_lowerings.pie -I stdlib -I . 2>&1)
at_ok=1; at_why=""
echo "$attr167" | grep -q 'errors    : 0' || { at_ok=0; at_why="$at_why checker not clean"; }
tmpd=$(mktemp -d)
"$BIN" tests/pfront/167_attr_lowerings.pie -I stdlib -I . -o "$tmpd/167.air" >"$tmpd/167.out" 2>&1
grep -q 'extern def @strlen' "$tmpd/167.air" || { at_ok=0; at_why="$at_why extern symbol not from the attribute table"; }
grep -q 'extern def @strlen.*; // cc(c)' "$tmpd/167.air" || { at_ok=0; at_why="$at_why cc comment missing"; }
grep -q 'extern global @c_line' "$tmpd/167.air" || { at_ok=0; at_why="$at_why packed extern global missing"; }
grep -q 'mul(1:i64, 64:i64)' "$tmpd/167.air" || { at_ok=0; at_why="$at_why aligned element stride missing"; }
n64=$(grep -c '64:i64 | \^done' "$tmpd/167.air")
[ "$n64" = 2 ] || { at_ok=0; at_why="$at_why sizeof/alignof not 64 ($n64)"; }
grep -q 'attrs lowered: 1 extern sym(s) from the attribute table, 1 cc comment(s), 1 aligned layout(s), 1 packed promise(s)' "$tmpd/167.out" || { at_ok=0; at_why="$at_why attrs-lowered summary missing"; }
# ... and the promise has teeth: an extern aggregate global WITHOUT #packed
# is refused (rc 3: checker clean, lowering refused, no .air written).
cat > "$tmpd/refuse.pie" <<'PREFUSE'
#align(64)
struct Line { v : i8, w : i64 }
#extern("c_line")
static mut CL : Line
fn read_cl : () -> i64
  | () -> CL.w
PREFUSE
rf_out=$("$BIN" "$tmpd/refuse.pie" -I stdlib -I . 2>&1); rf_rc=$?
echo "$rf_out" | grep -q 'extern global of aggregate type needs #packed' || { at_ok=0; at_why="$at_why packed-promise refuse missing"; }
[ "$rf_rc" = 3 ] || { at_ok=0; at_why="$at_why refuse rc=$rf_rc (want 3)"; }
rm -rf "$tmpd"
if [ $at_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (attr lowerings: symbol, cc comment, stride 64, packed promise)\n' "attr_lowerings"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "attr_lowerings" "$at_why"
fi

# Phase 3d: parser error recovery. One bad construct must not hide the rest
# of the file: the unclosed paren/bracket is cut at the next declaration
# boundary (the lexer resumes layout emission at a column-1 line instead of
# suppressing every marker for the rest of the file), a first clause arm with
# a missing bar is parsed AS an arm, and a garbage record line is reported and
# skipped with the fields after it intact. The fixture pins five errors, one
# per broken construct, and -- the part that matters -- twelve declarations
# (six good functions plus the four broken ones and their pieces) reaching the
# checker, where the old parser delivered only the first error and a soup of
# consumed tokens.
rec168=$("$BIN" tests/pfront/168_parser_recovery.pie -I stdlib -I . 2>&1)
rc_ok=1; rc_why=""
echo "$rec168" | grep -q '22:1: error\[E1041\]: unclosed' || { rc_ok=0; rc_why="$rc_why paren cut missing"; }
echo "$rec168" | grep -q '28:1: error\[E1042\]' || { rc_ok=0; rc_why="$rc_why bracket cut missing"; }
echo "$rec168" | grep -q '32:3: error\[E1084\]: expected' || { rc_ok=0; rc_why="$rc_why missing-bar recovery missing"; }
echo "$rec168" | grep -q '39:3: error\[E1088\]' || { rc_ok=0; rc_why="$rc_why field-garbage recovery missing"; }
echo "$rec168" | grep -q '46:14: error\[E1050\]' || { rc_ok=0; rc_why="$rc_why operand error missing"; }
echo "$rec168" | grep -q 'errors    : 5' || { rc_ok=0; rc_why="$rc_why expected 5 errors"; }
echo "$rec168" | grep -q 'checker          : 12 decls' || { rc_ok=0; rc_why="$rc_why declarations lost to the soup"; }
if [ $rc_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (5 errors, one per construct, 12 decls survive)\n' "parser_recovery"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "parser_recovery" "$rc_why"
fi

# Set-algebra types are first-class in inference, not merely analyzed by the
# later theory checker: values flow into unions/complements, branches join to
# unions, and disjoint/empty assignments are counted as rejected.
set_sem=$("$BIN" tests/pfront/102_semantic_types.pie -I stdlib -I . --refuse 2>&1)
set_lint=$("$BIN" tests/pfront/102_semantic_types.pie -I stdlib -I . --strict-types --lint 2>&1)
set_ok=1; set_why=""
echo "$set_sem" | grep -q 'type mismatches  : 3 ' || { set_ok=0; set_why="$set_why mismatch boundary"; }
echo "$set_sem" | grep -q 'set algebra .*15 assignability checks (12 accepted, 3 rejected), 1 inferred union joins' || { set_ok=0; set_why="$set_why lattice inference"; }
echo "$set_lint" | grep -q 'set algebra .*15 assignability checks (12 accepted, 3 rejected), 1 inferred union joins' || { set_ok=0; set_why="$set_why strict lattice inference"; }
# Under --strict-types the same three sentences are E3100, not W3100. The count
# is the invariant; the severity is policy. A written intersection or
# negation the algebra refutes is E3111 (reject by default), so the count also
# takes that code. Counting only W3100 made this check
# silently depend on --strict-types being a no-op.
set_type_notes=$(echo "$set_lint" | grep -c '\[[EW]\(3100\|3111\)\]')
set_empty_notes=$(echo "$set_lint" | grep -c '\[W3291\]')
[ "$set_type_notes" = 3 ] || { set_ok=0; set_why="$set_why subtype advice"; }
[ "$set_empty_notes" = 1 ] || { set_ok=0; set_why="$set_why empty-type note"; }
echo "$set_sem" | grep -q 'errors    : 2' || { set_ok=0; set_why="$set_why frontend errors"; }
if [ $set_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (union/complement/top/bottom assignments, call checking, branch joins, advice)\n' "semantic_type_values"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "semantic_type_values" "$set_why"
fi

# `null` is a TYPE, not only a literal: the singleton holding the null pointer.
# Spec 13.1's `type NonNull<T> = T ∩ ¬null` silently became `T ∩ ¬?t` because
# the builtin name resolved but was never mapped to a type, so no disjointness
# could be proven and the canonical example was rejected. The mapping is
# ptr(never), which needs no new TyKind. The rejected case must STAY rejected:
# a pointer into an i32 is a value that could be null.
null_sem=$("$BIN" tests/pfront/109_null_singleton.pie -I stdlib -I . 2>&1)
null_ok=1; null_why=""
echo "$null_sem" | grep -q 'types mapped .*(0 unknown names)' || { null_ok=0; null_why="$null_why null is unresolved"; }
echo "$null_sem" | grep -q 'set algebra .*4 assignability checks (3 accepted, 1 rejected)' || { null_ok=0; null_why="$null_why null disjointness"; }
echo "$null_sem" | grep -q 'type mismatches  : 1 ' || { null_ok=0; null_why="$null_why rejection boundary"; }
echo "$null_sem" | grep -q 'errors    : 0' || { null_ok=0; null_why="$null_why frontend errors"; }
if [ $null_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (null is a type: T ∩ ¬null accepts T, rejects *T, 0 unknown names)\n' "null_singleton_type"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "null_singleton_type" "$null_why"
fi

# Every builtin TYPE name must map to a real type. A name that resolves but does
# not map becomes a fresh unification variable, which is a WILDCARD: it accepts
# an assignment of anything and no disjointness can be proven against it. That
# is how `null` (spec 13.1's T ∩ ¬null) and Rewrite/Rule/rune all became wild.
# `let r : Rewrite = 42` used to typecheck with ZERO mismatches.
cov_sem=$("$BIN" tests/pfront/110_builtin_type_coverage.pie -I stdlib -I . 2>&1)
cov_ok=1; cov_why=""
echo "$cov_sem" | grep -q 'types mapped .*(0 unknown names)' || { cov_ok=0; cov_why="$cov_why unmapped builtin type"; }
echo "$cov_sem" | grep -q 'type mismatches  : 2 ' || { cov_ok=0; cov_why="$cov_why wildcard still accepts anything"; }
echo "$cov_sem" | grep -q 'errors    : 0' || { cov_ok=0; cov_why="$cov_why frontend errors"; }
cov_dir=$(mktemp -d)
for t in null i128 u128 Rewrite Rule rune; do
  printf 'type X = %s\n' "$t" > "$cov_dir/cov_$t.pie"
  "$BIN" "$cov_dir/cov_$t.pie" -I stdlib -I . 2>&1 | grep -q 'types mapped .*(0 unknown names)' \
    || { cov_ok=0; cov_why="$cov_why $t unresolved"; }
done
rm -rf "$cov_dir"
# A counter is not a diagnostic: the report must NAME the name it could not map.
cov_dir2=$(mktemp -d)
printf 'type X = NotAType\n' > "$cov_dir2/unmapped.pie"
"$BIN" "$cov_dir2/unmapped.pie" -I stdlib -I . 2>&1 \
  | grep -q "unmapped type    : 'NotAType' has no representation" \
  || { cov_ok=0; cov_why="$cov_why unmapped name not reported by name"; }
rm -rf "$cov_dir2"
if [ $cov_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (every builtin type name maps; a wildcard rejects 42 and a string; an unmapped name is named)\n' "builtin_type_coverage"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "builtin_type_coverage" "$cov_why"
fi

# `--strict-types` PROMOTES a shape mismatch to an error; the default stays
# untyped. The flag was a no-op for as long as this repository has existed
# (`inf.strict` had one writer and no readers), and STRICT only ever covered
# 14_arity with an expected count of 0, so there was no test that could notice.
# This asserts the severity flip on ONE line: same position, same text, W->E.
strict_prom=$(mktemp -d)
cp tests/pfront/111_strict_types_promote.pie "$strict_prom/"
sp_lax=$("$BIN" "$strict_prom/111_strict_types_promote.pie" -I tests/pfront -I stdlib -I . --lint 2>&1)
sp_str=$("$BIN" "$strict_prom/111_strict_types_promote.pie" -I tests/pfront -I stdlib -I . --strict-types 2>&1)
rm -rf "$strict_prom"
sp_ok=1; sp_why=""
echo "$sp_lax" | grep -q 'warning\[W3100\]: call argument type does not match' || { sp_ok=0; sp_why="$sp_why default is not an advisory"; }
echo "$sp_lax" | grep -q 'errors    : 0' || { sp_ok=0; sp_why="$sp_why default is not untyped"; }
echo "$sp_str" | grep -q 'error\[E3100\]: call argument type does not match' || { sp_ok=0; sp_why="$sp_why --strict-types does not promote"; }
echo "$sp_str" | grep -q 'errors    : 1' || { sp_ok=0; sp_why="$sp_why promoted error not counted"; }
# Same TEXT under both severities: the message must not degrade when promoted.
# The sentence is now "call argument type does not match" (it used to be the
# generic "inferred shape differs from the annotation", because a literal
# argument had no construct to name -- see the check_type_in comment).
echo "$sp_lax" | grep -q 'call argument type does not match: i64 is not bool' || { sp_ok=0; sp_why="$sp_why default text"; }
echo "$sp_str" | grep -q 'call argument type does not match: i64 is not bool' || { sp_ok=0; sp_why="$sp_why text changed with severity"; }
if [ $sp_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (W3100 by default, E3100 under --strict-types, same text)\n' "strict_types_promote"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "strict_types_promote" "$sp_why"
fi

# A function VALUE's type is its closure record. `Low.hint` had no arm for a bare
# function identifier, so `~Bytes my_function` refused with "cannot determine the
# type of the quoted code" -- blaming the quotation for a missing identifier
# answer. examples/sigils.pie never emitted because of it.
fnv=$(mktemp -d)
cp tests/pfront/112_fn_value_hint.pie "$fnv/"
fnv_out=$("$BIN" "$fnv/112_fn_value_hint.pie" -I tests/pfront -I stdlib -I . 2>&1)
rm -rf "$fnv"
fnv_ok=1; fnv_why=""
echo "$fnv_out" | grep -q 'lowered ->' || { fnv_ok=0; fnv_why="$fnv_why function value not typed"; }
echo "$fnv_out" | grep -q 'errors    : 0' || { fnv_ok=0; fnv_why="$fnv_why frontend errors"; }
sig_out=$("$BIN" examples/sigils.pie -I stdlib -I . 2>&1)
echo "$sig_out" | grep -q 'lowered ->' || { fnv_ok=0; fnv_why="$fnv_why sigils.pie still refuses"; }
rm -f examples/sigils.air
if [ $fnv_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (a function name has a type; sigils.pie emits)\n' "fn_value_hint"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "fn_value_hint" "$fnv_why"
fi

# 128-bit integer literals must be typed and signed must discriminate from
# unsigned. PROPERTY test, not a regression test for one change: it passes both
# with and without the air_prim_ty i128/u128 rows, because the mapping that
# matters is the t_i128/t_u128 TY_INT mapping in pfront_types. Kept because the
# property is worth pinning even where the mechanism is not what I first thought.
w128=$("$BIN" tests/pfront/114_width128.pie -I stdlib -I . 2>&1)
w128_ok=1; w128_why=""
echo "$w128" | grep -q 'type mismatches  : 2 ' || { w128_ok=0; w128_why="$w128_why signedness does not discriminate"; }
echo "$w128" | grep -q 'errors    : 0' || { w128_ok=0; w128_why="$w128_why frontend errors"; }
w128_dir=$(mktemp -d)
for pair in "i128 u128" "u128 i128"; do
  set -- $pair
  printf 'fn f : () -> %s\n  | () -> 1%s\n' "$2" "$1" > "$w128_dir/p.pie"
  "$BIN" "$w128_dir/p.pie" -I stdlib -I . 2>&1 | grep -q 'type mismatches  : 1 ' \
    || { w128_ok=0; w128_why="$w128_why 1$1 into $2 accepted"; }
done
rm -rf "$w128_dir"
if [ $w128_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (i128/u128 literals typed; signedness discriminates)\n' "width128"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "width128" "$w128_why"
fi

# `never` is a SUBTYPE of everything; `unify` is symmetric. Treating `never` as
# an equivalence let `i64 <: never` succeed, so a function declared to return
# the empty type accepted an i64 body. The obligation solver tries unify BEFORE
# subtype, so its wrong yes overrode the set algebra's correct no and the
# mismatch was then suppressed: `type mismatches: 0 (1 suppressed)` against
# `set algebra: 1 check (0 accepted, 1 rejected)`.
# A generic type parameter is a SCHEMA, not a type. The mapper keyed its
# variable per annotation NODE, and cached the signature for the whole program:
# the first call bound `T = i64` and every later instantiation was compared
# against that binding. `id(1)` then `id("hi")` reported 2 mismatches while each
# was 0 alone. Valid calls at different types must all be accepted, and two
# genuinely wrong calls must still be reported.
# DiagBag.add stored raw char* pointers while the type checker hands it ONE pair
# of reusable buffers (composed_buf/found_buf), so every diagnostic rendered the
# LAST mismatch's text. The bag now owns its strings. Argument and result call
# mismatches also used to share one sentence; they are distinct roles.
# `type_of_decl` read only `d.type_slot`, but cache_type stores into
# `type_id` when type_slot is null (the normal case). Every read of a `let`
# binding therefore got a FRESH variable and two reads were unrelated.
lbc=$("$BIN" tests/pfront/118_let_binding_type_cached.pie -I stdlib -I . --lint 2>&1)
lbc_ok=1; lbc_why=""
echo "$lbc" | grep -q 'type mismatches  : 1 ' || { lbc_ok=0; lbc_why="$lbc_why binding read as fresh var"; }
echo "$lbc" | grep -q 'errors    : 0' || { lbc_ok=0; lbc_why="$lbc_why frontend errors"; }
# The ASSERTION IS THE ABSENCE OF A UNION WITH AN UNBOUND VAR at `pick`'s
# return: with the old check the `if` branch joined `i64` with a fresh `?t`
# and reported `expected i64, found (i64 ∪ ?tN)` at line 13. Counting
# mismatches alone missed it (the file always had one real one), which is why
# this asserts the TEXT.
echo "$lbc" | grep -q '∪ ?t' && { lbc_ok=0; lbc_why="$lbc_why union with unbound var"; }
echo "$lbc" | grep -q ':13:' && { lbc_ok=0; lbc_why="$lbc_why pick return rejected"; }
if [ $lbc_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (let binding type read from cache; 1 real mismatch kept)\n' "let_binding_type_cached"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "let_binding_type_cached" "$lbc_why"
fi

# Struct field values were never checked (0 diagnostics for `P { x: "nope" }`);
# the `[v; n]` repeat marker was never read (inferred as a 2-element array);
# `!` on an integer was typed bool (lowerer does AUN_BITNOT).
# The lambda arm returned a fresh variable: closures carried no type and their
# bodies were unchecked. A `() -> i64` closure returning `"s"` gave 0 warnings.
# A one-line clause body is the bare statement node, not a block. infer_inner
# had no statement arm, so `| () -> return "s"` fell to the default walker and
# the return value was never checked (0 mismatches).
# String interpolation (N_EXPR_INTERP) had no arm in infer_inner and fell to
# the default walker: its type was a fresh variable, so `"value \{x}"` in an
# i64-returning function was accepted (0 mismatches).
# `perform E.op()` had no arm in infer_inner (fresh var); `handle body | arms`
# likewise. Perform takes the op's declared result type; handle takes its body.
# `~Tree expr` (N_EXPR_QUOTE) had no arm in infer_inner (fresh var), so a
# quotation was unconstrained. Low.hint types it `fn () -> T`.
# N_EXPR_ASSUME (assume/freeze/invariant via p.aux) had no arm in infer_inner:
# the condition was never required to be bool, and the node's value was an
# unconstrained variable. assume/invariant unify cond with bool and yield bool;
# freeze passes its operand's type through.
# Five machine/effect ops (syscall, fence, atomic_*, volatile, asm) had no
# infer_inner arm (fresh var); and "anything may be discarded in statement
# position" was never applied by check_type_in.
# A destructuring `let (a, b) = g(x)` bound nothing: the let arm only cached
# N_PAT_IDENT, so components were fresh variables.
# A match arm's pattern was never bound: variant payload / struct-field
# binders were fresh variables.
# `for x in xs` never bound x to the iterable's element type.
# An unsuffixed float literal must adopt its expected float type (f32), like
# an unsuffixed int literal; an explicit 1.5f64 must still warn.
# N_EXPR_METHOD returned a fresh var regardless of what the method resolved to.
# Struct construction must validate unknown and missing fields (docs:502).
# An enum variant constructor is not a fn; its payload must still be checked.
# A struct pattern must name fields the struct declares.
# A fixed array's length is part of its type.
# A fixed array decays to a slice of the same element type.
# `a[lo..hi]` has slice type, not the element type.
# A call target with a known non-function type must be diagnosed.
# Indexing a known non-container must be diagnosed.
# `for` must reject values the lowerer cannot iterate.
# Unary arithmetic/bitwise operators must reject incompatible operands.
# `self` expressions must resolve to their pattern binder and inherit its type.
# `with` expressions bind resource values in the body and return the body's type.
# An enum variant constructor is not a fn, so its payload was never checked.
# A struct pattern naming a field the struct does not declare must say so.
# The fixed length is part of the array type: a truncated literal must warn.
# A fixed array decays to a slice of the same element type (CO_ARRAY_TO_SLICE).
a2s=$("$BIN" tests/pfront/136_array_to_slice.pie -I stdlib -I . --lint 2>&1)
a2s_ok=1; a2s_why=""
echo "$a2s" | grep -q 'type mismatches  : 1 ' || { a2s_ok=0; a2s_why="$a2s_why array-to-slice count wrong"; }
echo "$a2s" | grep -q 'is not i64' || { a2s_ok=0; a2s_why="$a2s_why element mismatch not reported"; }
! echo "$a2s" | grep -q 'is not \[i64\]' || { a2s_ok=0; a2s_why="$a2s_why valid array-to-slice rejected"; }
echo "$a2s" | grep -q 'errors    : 0' || { a2s_ok=0; a2s_why="$a2s_why frontend errors"; }
if [ $a2s_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (array decays to slice; literal elements checked)\n' "array_to_slice"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "array_to_slice" "$a2s_why"
fi

# A range-index is a slice, not the array's element type.
slice_ty=$("$BIN" tests/pfront/137_slice_type.pie -I stdlib -I . --lint 2>&1)
slice_ty_ok=1; slice_ty_why=""
echo "$slice_ty" | grep -q 'type mismatches  : 1 ' || { slice_ty_ok=0; slice_ty_why="$slice_ty_why range-index result type wrong"; }
echo "$slice_ty" | grep -q '\[i64\] is not \[str\]' || { slice_ty_ok=0; slice_ty_why="$slice_ty_why slice element mismatch not reported"; }
echo "$slice_ty" | grep -q 'errors    : 0' || { slice_ty_ok=0; slice_ty_why="$slice_ty_why frontend errors"; }
if [ $slice_ty_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (range-index expression has slice type)\n' "slice_index_type"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "slice_index_type" "$slice_ty_why"
fi

# Known non-function values must not fall through to a fresh call result.
nc=$("$BIN" tests/pfront/138_non_callable.pie -I stdlib -I . --lint 2>&1)
nc_ok=1; nc_why=""
echo "$nc" | grep -q 'type mismatches  : 8 ' || { nc_ok=0; nc_why="$nc_why non-callable count wrong"; }
nc_w=$(echo "$nc" | grep -c 'warning\[W3100\]: call target is not callable' || true)
[ "$nc_w" = 8 ] || { nc_ok=0; nc_why="$nc_why call targets not reported precisely"; }
! echo "$nc" | grep -q 'warning\[W4060\]' || { nc_ok=0; nc_why="$nc_why duplicate gradual warning"; }
echo "$nc" | grep -q 'errors    : 0' || { nc_ok=0; nc_why="$nc_why permissive call rejected"; }
nc_strict=$("$BIN" tests/pfront/138_non_callable.pie -I stdlib -I . --strict-types --lint 2>&1)
nc_e=$(echo "$nc_strict" | grep -c 'error\[E3100\]: call target is not callable' || true)
[ "$nc_e" = 8 ] || { nc_ok=0; nc_why="$nc_why strict-types promotion failed"; }
echo "$nc_strict" | grep -q 'errors    : 8' || { nc_ok=0; nc_why="$nc_why strict error count wrong"; }
if [ $nc_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (known non-callable targets diagnosed; function values stay clean)\n' "non_callable"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "non_callable" "$nc_why"
fi

# A known scalar/tuple/struct/function is not indexable; valid containers stay clean.
# A for-loop accepts ranges, arrays, slices and strings, not arbitrary values.
# Unary arithmetic / bitwise operators must reject known incompatible operands.
uo=$("$BIN" tests/pfront/141_unary_operands.pie -I stdlib -I . --lint 2>&1)
uo_ok=1; uo_why=""
echo "$uo" | grep -q 'type mismatches  : 9 ' || { uo_ok=0; uo_why="$uo_why unary operand mismatch count wrong"; }
uo_w=$(echo "$uo" | grep -c 'warning\[W3100\]: .*requires .* operand' || true)
[ "$uo_w" = 9 ] || { uo_ok=0; uo_why="$uo_why unary operand checks missing or a valid union was rejected"; }
echo "$uo" | grep -q 'errors    : 0' || { uo_ok=0; uo_why="$uo_why permissive unary operator rejected"; }
uo_strict=$("$BIN" tests/pfront/141_unary_operands.pie -I stdlib -I . --strict-types --lint 2>&1)
uo_e=$(echo "$uo_strict" | grep -c 'error\[E3100\]: .*requires .* operand' || true)
[ "$uo_e" = 9 ] || { uo_ok=0; uo_why="$uo_why strict-types promotion failed"; }
echo "$uo_strict" | grep -q 'errors    : 9' || { uo_ok=0; uo_why="$uo_why strict error count wrong"; }
if [ $uo_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (numeric/bitwise operand kinds checked)\n' "unary_operands"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "unary_operands" "$uo_why"
fi

# `self`'s keyword expression must resolve to the lexical self binder.
sb=$("$BIN" tests/pfront/142_self_binding_type.pie -I stdlib -I . --lint 2>&1)
sb_ok=1; sb_why=""
echo "$sb" | grep -q 'type mismatches  : 2 ' || { sb_ok=0; sb_why="$sb_why self binder type mismatch count wrong"; }
sb_w=$(echo "$sb" | grep -c 'warning\[W3100\]: inferred shape differs from the annotation' || true)
[ "$sb_w" = 2 ] || { sb_ok=0; sb_why="$sb_why self values not typed from their binders"; }
sb_u=$(echo "$sb" | grep -c 'error\[E3005\]: undefined name' || true)
[ "$sb_u" = 1 ] || { sb_ok=0; sb_why="$sb_why unbound self was accepted"; }
echo "$sb" | grep -q 'errors    : 1' || { sb_ok=0; sb_why="$sb_why permissive diagnostics count wrong"; }
! echo "$sb" | grep -q 'warning\[W4001\]' || { sb_ok=0; sb_why="$sb_why resolved self binding still marked unused"; }
sb_strict=$("$BIN" tests/pfront/142_self_binding_type.pie -I stdlib -I . --strict-types --lint 2>&1)
sb_e=$(echo "$sb_strict" | grep -c 'error\[E3100\]: inferred shape differs from the annotation' || true)
[ "$sb_e" = 2 ] || { sb_ok=0; sb_why="$sb_why strict-types promotion failed"; }
echo "$sb_strict" | grep -q 'errors    : 3' || { sb_ok=0; sb_why="$sb_why strict error count wrong"; }
if [ $sb_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (self references resolve to binder types)\n' "self_binding_type"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "self_binding_type" "$sb_why"
fi

# `with` checks its resource/binder/body types, scopes the binder to the body,
# and pushes an expected result type into the body's final expression.
wb=$("$BIN" tests/pfront/143_with_binding_type.pie -I stdlib -I . --lint 2>&1)
wb_ok=1; wb_why=""
echo "$wb" | grep -q 'type mismatches  : 3 ' || { wb_ok=0; wb_why="$wb_why with body type mismatch count wrong"; }
wb_w=$(echo "$wb" | grep -c 'warning\[W3100\]: inferred shape differs from the annotation' || true)
[ "$wb_w" = 3 ] || { wb_ok=0; wb_why="$wb_why with resource/binder/body type flow wrong"; }
wb_u=$(echo "$wb" | grep -c 'error\[E3005\]: undefined name' || true)
[ "$wb_u" = 1 ] || { wb_ok=0; wb_why="$wb_why with-binder escaped its body"; }
echo "$wb" | grep -q 'errors    : 1' || { wb_ok=0; wb_why="$wb_why permissive diagnostics count wrong"; }
! echo "$wb" | grep -q 'warning\[W4001\]' || { wb_ok=0; wb_why="$wb_why with binders or outer resource marked unused"; }
# The SSA theory pass is name-based and treats intentional same-name shadowing
# as a duplicate definition; disable theory for the strict type-severity check.
wb_strict=$("$BIN" tests/pfront/143_with_binding_type.pie -I stdlib -I . --strict-types --lint --no-theory 2>&1)
wb_e=$(echo "$wb_strict" | grep -c 'error\[E3100\]: inferred shape differs from the annotation' || true)
[ "$wb_e" = 3 ] || { wb_ok=0; wb_why="$wb_why strict-types promotion failed"; }
echo "$wb_strict" | grep -q 'errors    : 4' || { wb_ok=0; wb_why="$wb_why strict error count wrong"; }
if [ $wb_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (with resource scope and result types checked)\n' "with_binding_type"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "with_binding_type" "$wb_why"
fi

fit=$("$BIN" tests/pfront/140_for_iterable.pie -I stdlib -I . --lint 2>&1)
fit_ok=1; fit_why=""
echo "$fit" | grep -q 'type mismatches  : 5 ' || { fit_ok=0; fit_why="$fit_why non-iterable count wrong"; }
fit_w=$(echo "$fit" | grep -c 'warning\[W3100\]: for iterable is not iterable' || true)
[ "$fit_w" = 5 ] || { fit_ok=0; fit_why="$fit_why invalid iterables not reported"; }
echo "$fit" | grep -q 'errors    : 0' || { fit_ok=0; fit_why="$fit_why permissive loop rejected"; }
fit_strict=$("$BIN" tests/pfront/140_for_iterable.pie -I stdlib -I . --strict-types --lint 2>&1)
fit_e=$(echo "$fit_strict" | grep -c 'error\[E3100\]: for iterable is not iterable' || true)
[ "$fit_e" = 5 ] || { fit_ok=0; fit_why="$fit_why strict-types promotion failed"; }
echo "$fit_strict" | grep -q 'errors    : 5' || { fit_ok=0; fit_why="$fit_why strict error count wrong"; }
if [ $fit_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (only supported iterable shapes accepted)\n' "for_iterable"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "for_iterable" "$fit_why"
fi

ixb=$("$BIN" tests/pfront/139_index_base.pie -I stdlib -I . --lint 2>&1)
ixb_ok=1; ixb_why=""
echo "$ixb" | grep -q 'type mismatches  : 5 ' || { ixb_ok=0; ixb_why="$ixb_why index-base mismatch count wrong"; }
ixb_w=$(echo "$ixb" | grep -c 'warning\[W3100\]: index base is not indexable' || true)
[ "$ixb_w" = 5 ] || { ixb_ok=0; ixb_why="$ixb_why non-container bases not reported"; }
! echo "$ixb" | grep -q 'warning\[W4060\]' || { ixb_ok=0; ixb_why="$ixb_why duplicate gradual warning"; }
echo "$ixb" | grep -q 'errors    : 0' || { ixb_ok=0; ixb_why="$ixb_why permissive indexing rejected"; }
ixb_strict=$("$BIN" tests/pfront/139_index_base.pie -I stdlib -I . --strict-types --lint 2>&1)
ixb_e=$(echo "$ixb_strict" | grep -c 'error\[E3100\]: index base is not indexable' || true)
[ "$ixb_e" = 5 ] || { ixb_ok=0; ixb_why="$ixb_why strict-types promotion failed"; }
echo "$ixb_strict" | grep -q 'errors    : 5' || { ixb_ok=0; ixb_why="$ixb_why strict error count wrong"; }
if [ $ixb_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (only known non-containers flagged)\n' "index_base"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "index_base" "$ixb_why"
fi

alen=$("$BIN" tests/pfront/135_array_length.pie -I stdlib -I . --lint 2>&1)
alen_ok=1; alen_why=""
echo "$alen" | grep -q 'type mismatches  : 3 ' || { alen_ok=0; alen_why="$alen_why array length unchecked"; }
echo "$alen" | grep -q '\[i64; 2\] is not \[i64; 3\]' || { alen_ok=0; alen_why="$alen_why wrong length text"; }
echo "$alen" | grep -q 'errors    : 0' || { alen_ok=0; alen_why="$alen_why frontend errors"; }
if [ $alen_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (fixed array length checked against the annotation)\n' "array_length"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "array_length" "$alen_why"
fi

spf=$("$BIN" tests/pfront/134_struct_pattern_field.pie -I stdlib -I . --lint --refuse 2>&1)
spf_ok=1; spf_why=""
echo "$spf" | grep -q 'no such field on this struct: q' || { spf_ok=0; spf_why="$spf_why unknown pattern field not reported"; }
echo "$spf" | grep -q 'errors    : 1' || { spf_ok=0; spf_why="$spf_why unknown pattern field not an error"; }
if [ $spf_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (unknown struct-pattern field reported)\n' "struct_pattern_field"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "struct_pattern_field" "$spf_why"
fi

vp=$("$BIN" tests/pfront/133_variant_payload.pie -I stdlib -I . --lint 2>&1)
vp_ok=1; vp_why=""
echo "$vp" | grep -q 'type mismatches  : 1 ' || { vp_ok=0; vp_why="$vp_why variant payload unchecked"; }
echo "$vp" | grep -q 'is not i64' || { vp_ok=0; vp_why="$vp_why payload type wrong"; }
echo "$vp" | grep -q 'errors    : 0' || { vp_ok=0; vp_why="$vp_why frontend errors"; }
if [ $vp_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (enum variant payload checked against declaration)\n' "variant_payload"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "variant_payload" "$vp_why"
fi

slf=$("$BIN" tests/pfront/132_struct_lit_fields.pie -I stdlib -I . --lint --refuse 2>&1)
slf_ok=1; slf_why=""
echo "$slf" | grep -q 'no such field on this struct: z' || { slf_ok=0; slf_why="$slf_why unknown field not reported"; }
echo "$slf" | grep -q 'missing a declared field: y' || { slf_ok=0; slf_why="$slf_why missing field not reported"; }
echo "$slf" | grep -q 'errors    : 1' || { slf_ok=0; slf_why="$slf_why unknown literal field not an error"; }
if [ $slf_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (unknown and missing struct-literal fields reported)\n' "struct_lit_fields"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "struct_lit_fields" "$slf_why"
fi

mth=$("$BIN" tests/pfront/131_method_typed.pie -I stdlib -I . --lint 2>&1)
mth_ok=1; mth_why=""
echo "$mth" | grep -q 'type mismatches  : 1 ' || { mth_ok=0; mth_why="$mth_why method result untyped"; }
echo "$mth" | grep -q 'i64 is not str' || { mth_ok=0; mth_why="$mth_why method result type wrong"; }
echo "$mth" | grep -q 'errors    : 0' || { mth_ok=0; mth_why="$mth_why frontend errors"; }
if [ $mth_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (method / UFCS call takes the resolved fn result type)\n' "method_typed"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "method_typed" "$mth_why"
fi

flt=$("$BIN" tests/pfront/130_float_literal_adapts.pie -I stdlib -I . --lint 2>&1)
flt_ok=1; flt_why=""
echo "$flt" | grep -q 'type mismatches  : 1 ' || { flt_ok=0; flt_why="$flt_why float literal not adapting"; }
echo "$flt" | grep -q 'f64 is not f32' || { flt_ok=0; flt_why="$flt_why explicit f64 should warn"; }
echo "$flt" | grep -q 'errors    : 0' || { flt_ok=0; flt_why="$flt_why frontend errors"; }
if [ $flt_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (unsuffixed float literal adopts f32; explicit f64 warns)\n' "float_literal_adapts"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "float_literal_adapts" "$flt_why"
fi

fbt=$("$BIN" tests/pfront/129_for_binder_typed.pie -I stdlib -I . --lint 2>&1)
fbt_ok=1; fbt_why=""
echo "$fbt" | grep -q 'type mismatches  : 1 ' || { fbt_ok=0; fbt_why="$fbt_why for binder untyped"; }
echo "$fbt" | grep -q 'assigned value type does not match: str is not i64' || { fbt_ok=0; fbt_why="$fbt_why for binder element type wrong"; }
echo "$fbt" | grep -q 'errors    : 0' || { fbt_ok=0; fbt_why="$fbt_why frontend errors"; }
if [ $fbt_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (for binder is the iterable element type)\n' "for_binder_typed"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "for_binder_typed" "$fbt_why"
fi

mbt=$("$BIN" tests/pfront/128_match_binds_typed.pie -I stdlib -I . --lint 2>&1)
mbt_ok=1; mbt_why=""
echo "$mbt" | grep -q 'type mismatches  : 2 ' || { mbt_ok=0; mbt_why="$mbt_why match binders untyped"; }
echo "$mbt" | grep -q 'separates bool from str' || { mbt_ok=0; mbt_why="$mbt_why struct field type wrong"; }
echo "$mbt" | grep -q 'errors    : 0' || { mbt_ok=0; mbt_why="$mbt_why frontend errors"; }
if [ $mbt_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (match arm binds variant payload / struct fields)\n' "match_binds_typed"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "match_binds_typed" "$mbt_why"
fi

dst=$("$BIN" tests/pfront/127_destructure_typed.pie -I stdlib -I . --lint 2>&1)
dst_ok=1; dst_why=""
echo "$dst" | grep -q 'type mismatches  : 2 ' || { dst_ok=0; dst_why="$dst_why destructured binders untyped"; }
echo "$dst" | grep -q 'i64 is not str' || { dst_ok=0; dst_why="$dst_why first component type wrong"; }
echo "$dst" | grep -q 'errors    : 0' || { dst_ok=0; dst_why="$dst_why frontend errors"; }
if [ $dst_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (destructuring let binds component types)\n' "destructure_typed"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "destructure_typed" "$dst_why"
fi

mot=$("$BIN" tests/pfront/126_machine_ops_typed.pie -I stdlib -I . --lint 2>&1)
mot_ok=1; mot_why=""
echo "$mot" | grep -q 'type mismatches  : 3 ' || { mot_ok=0; mot_why="$mot_why machine op typed as wildcard"; }
echo "$mot" | grep -q 'syscall operand must be i64' || { mot_ok=0; mot_why="$mot_why syscall operand unchecked"; }
echo "$mot" | grep -q 'errors    : 0' || { mot_ok=0; mot_why="$mot_why frontend errors"; }
if [ $mot_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (syscall/fence/atomic/volatile/asm typed; unit discard)\n' "machine_ops_typed"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "machine_ops_typed" "$mot_why"
fi

aft=$("$BIN" tests/pfront/125_assume_freeze_typed.pie -I stdlib -I . --lint 2>&1)
aft_ok=1; aft_why=""
echo "$aft" | grep -q 'type mismatches  : 2 ' || { aft_ok=0; aft_why="$aft_why assume condition unconstrained"; }
echo "$aft" | grep -q 'bool is not i64' || { aft_ok=0; aft_why="$aft_why assume cond type wrong"; }
echo "$aft" | grep -q 'errors    : 0' || { aft_ok=0; aft_why="$aft_why frontend errors"; }
if [ $aft_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (assume/invariant cond bool; freeze passthrough)\n' "assume_freeze_typed"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "assume_freeze_typed" "$aft_why"
fi

qtt=$("$BIN" tests/pfront/124_quote_typed.pie -I stdlib -I . --lint 2>&1)
qtt_ok=1; qtt_why=""
echo "$qtt" | grep -q 'type mismatches  : 1 ' || { qtt_ok=0; qtt_why="$qtt_why quote typed as wildcard"; }
echo "$qtt" | grep -q '() -> i64 is not i64' || { qtt_ok=0; qtt_why="$qtt_why quote type wrong"; }
echo "$qtt" | grep -q 'errors    : 0' || { qtt_ok=0; qtt_why="$qtt_why frontend errors"; }
if [ $qtt_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (quotation is a delayed computation fn () -> T)\n' "quote_typed"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "quote_typed" "$qtt_why"
fi

pht=$("$BIN" tests/pfront/123_perform_handle_typed.pie -I stdlib -I . --lint 2>&1)
pht_ok=1; pht_why=""
echo "$pht" | grep -q 'type mismatches  : 2 ' || { pht_ok=0; pht_why="$pht_why perform/handle typed as wildcard"; }
echo "$pht" | grep -q 'errors    : 0' || { pht_ok=0; pht_why="$pht_why frontend errors"; }
if [ $pht_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (perform result type; handle body type)\n' "perform_handle_typed"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "perform_handle_typed" "$pht_why"
fi

itp=$("$BIN" tests/pfront/122_interp_typed.pie -I stdlib -I . --lint 2>&1)
itp_ok=1; itp_why=""
echo "$itp" | grep -q 'type mismatches  : 1 ' || { itp_ok=0; itp_why="$itp_why interpolation typed as wildcard"; }
echo "$itp" | grep -q 'errors    : 0' || { itp_ok=0; itp_why="$itp_why frontend errors"; }
if [ $itp_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (string interpolation has type str)\n' "interp_typed"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "interp_typed" "$itp_why"
fi

ooc=$("$BIN" tests/pfront/121_oneline_return_checked.pie -I stdlib -I . --lint 2>&1)
ooc_ok=1; ooc_why=""
echo "$ooc" | grep -q 'type mismatches  : 2 ' || { ooc_ok=0; ooc_why="$ooc_why one-line return not checked"; }
echo "$ooc" | grep -q ':11:.*str is not i64' || { ooc_ok=0; ooc_why="$ooc_why one-line form missed"; }
echo "$ooc" | grep -q 'errors    : 0' || { ooc_ok=0; ooc_why="$ooc_why frontend errors"; }
if [ $ooc_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (one-line clause return checked like a block)\n' "oneline_return_checked"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "oneline_return_checked" "$ooc_why"
fi

lmt=$("$BIN" tests/pfront/120_lambda_typed.pie -I stdlib -I . --lint 2>&1)
lmt_ok=1; lmt_why=""
echo "$lmt" | grep -q 'type mismatches  : 2 ' || { lmt_ok=0; lmt_why="$lmt_why closure check count"; }
echo "$lmt" | grep -q ':23:.*str is not i64' || { lmt_ok=0; lmt_why="$lmt_why bad closure result not reported"; }
echo "$lmt" | grep -q 'call argument type does not match' || { lmt_ok=0; lmt_why="$lmt_why lambda param type not checked"; }
echo "$lmt" | grep -q 'errors    : 0' || { lmt_ok=0; lmt_why="$lmt_why frontend errors"; }
if [ $lmt_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (lambdas typed from their declaration; body checked)\n' "lambda_typed"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "lambda_typed" "$lmt_why"
fi

fir=$("$BIN" tests/pfront/119_field_init_and_repeat.pie -I stdlib -I . --lint 2>&1)
fir_ok=1; fir_why=""
echo "$fir" | grep -q 'type mismatches  : 2 ' || { fir_ok=0; fir_why="$fir_why field-init check count"; }
echo "$fir" | grep -q 'a field initialiser does not match the field.s type: str is not i64' || { fir_ok=0; fir_why="$fir_why field-init message"; }
echo "$fir" | grep -q 'errors    : 0' || { fir_ok=0; fir_why="$fir_why frontend errors"; }
if [ $fir_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (struct fields checked; repeat form; ! on int)\n' "field_init_and_repeat"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "field_init_and_repeat" "$fir_why"
fi

dmd=$("$BIN" tests/pfront/117_diag_messages_distinct.pie -I stdlib -I . --lint 2>&1)
dmd_ok=1; dmd_why=""
echo "$dmd" | grep -q 'call argument type does not match: str is not i64' || { dmd_ok=0; dmd_why="$dmd_why arg message lost"; }
echo "$dmd" | grep -q 'call result type does not match: i64 is not bool' || { dmd_ok=0; dmd_why="$dmd_why result message lost"; }
echo "$dmd" | grep -q 'call result type does not match: bool is not i64' || { dmd_ok=0; dmd_why="$dmd_why later result message lost"; }
if [ $dmd_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (each diagnostic keeps its own text; arg vs result named)\n' "diag_messages_distinct"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "diag_messages_distinct" "$dmd_why"
fi

gen=$("$BIN" tests/pfront/116_generic_instantiation.pie -I stdlib -I . 2>&1)
gen_ok=1; gen_why=""
echo "$gen" | grep -q 'type mismatches  : 2 ' || { gen_ok=0; gen_why="$gen_why valid instantiations rejected or wrong calls missed"; }
echo "$gen" | grep -q 'errors    : 0' || { gen_ok=0; gen_why="$gen_why frontend errors"; }
gen_dir=$(mktemp -d)
printf 'fn id<T> : T -> T\n  | x -> x\nfn main : () -> i64\n  | () ->\n      let a : i64 = id(1)\n      let b : str = id("hi")\n      a\n' > "$gen_dir/p.pie"
"$BIN" "$gen_dir/p.pie" -I stdlib -I . 2>&1 | grep -q 'mismatches  : 0 ' \
  || { gen_ok=0; gen_why="$gen_why one generic, two instantiations rejected"; }
rm -rf "$gen_dir"
if [ $gen_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (T instantiated fresh per call; 2 bad calls still reported)\n' "generic_instantiation"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "generic_instantiation" "$gen_why"
fi

nvr=$("$BIN" tests/pfront/115_never_direction.pie -I stdlib -I . 2>&1)
nvr_ok=1; nvr_why=""
echo "$nvr" | grep -q 'type mismatches  : 4 ' || { nvr_ok=0; nvr_why="$nvr_why concrete types into never not rejected"; }
echo "$nvr" | grep -q 'errors    : 0' || { nvr_ok=0; nvr_why="$nvr_why frontend errors"; }
nvr_dir=$(mktemp -d)
printf 'fn f : () -> i64\n  | () -> panic("x")\n' > "$nvr_dir/p.pie"
"$BIN" "$nvr_dir/p.pie" -I stdlib -I . 2>&1 | grep -q 'mismatches  : 0 ' \
  || { nvr_ok=0; nvr_why="$nvr_why diverging body rejected"; }
rm -rf "$nvr_dir"
if [ $nvr_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (never <: T still holds; T <: never rejected)\n' "never_direction"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "never_direction" "$nvr_why"
fi

# Record row semantics: exercise typed width/depth rows, incompatible field
# intersections, Boolean row formulas, and dynamic storage beyond 64 labels.
rec_sem=$("$BIN" tests/pfront/100_records_semantics.pie -I stdlib -I . 2>&1)
rec_wide=$("$BIN" tests/pfront/101_records_wide.pie -I stdlib -I . 2>&1)
rec_ok=1; rec_why=""
echo "$rec_sem" | grep -Eq 'records +: [0-9]+ rows from 5 structs, 13 typed fields' || { rec_ok=0; rec_why="$rec_why typed rows"; }
echo "$rec_sem" | grep -q 'record-relations .*cert errors=0, skipped=0' || { rec_ok=0; rec_why="$rec_why relation certificates"; }
echo "$rec_sem" | grep -q 'record-formulas .*overflow=0, validation errors=0' || { rec_ok=0; rec_why="$rec_why formula budgets"; }
echo "$rec_sem" | grep -Eq 'record-semantic +: [3-9][0-9][0-9] Boolean checks, soundness errors=0' || { rec_ok=0; rec_why="$rec_why semantic law matrix"; }
echo "$rec_sem" | grep -q 'dnf laws .*38 checks, 0 failures' || { rec_ok=0; rec_why="$rec_why DNF normalization laws"; }
echo "$rec_sem" | grep -q 'subtype laws .*12 query checks' || { rec_ok=0; rec_why="$rec_why semantic subtype query laws"; }
echo "$rec_wide" | grep -Eq 'record-semantic +: [3-9][0-9][0-9] Boolean checks, soundness errors=0' || { rec_ok=0; rec_why="$rec_why wide semantic law matrix"; }
echo "$rec_wide" | grep -q 'dnf laws .*38 checks, 0 failures' || { rec_ok=0; rec_why="$rec_why wide DNF normalization laws"; }
echo "$rec_wide" | grep -q 'subtype laws .*12 query checks' || { rec_ok=0; rec_why="$rec_why wide semantic subtype query laws"; }
echo "$rec_wide" | grep -Eq '141 typed fields' || { rec_ok=0; rec_why="$rec_why wide field count"; }
echo "$rec_wide" | grep -q 'record-relations .*cert errors=0, skipped=0' || { rec_ok=0; rec_why="$rec_why wide row certificate"; }
echo "$rec_wide" | grep -q 'record-formulas .*overflow=0, validation errors=0' || { rec_ok=0; rec_why="$rec_why wide formula budgets"; }
if [ $rec_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (typed width/depth rows, empty intersections, formula laws, 70+ field storage)\n' "record_semantics"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "record_semantics" "$rec_why"
fi

# The decision procedure must be a live oracle, not dead code.
#
# This asserts the three things a silent regression could each break on its
# own: the procedure is actually consulted on a program with set-shaped
# annotations (queries > 0), its report names what it decided, and it still
# proves the one containment the flat walk cannot reach -- an empty
# intersection being a subtype of `never` (the proved-empty count).
br_probe=$("$BIN" tests/pfront/102_semantic_types.pie -I stdlib -I . 2>&1)
br_ok=1; br_why=""
echo "$br_probe" | grep -Eq 'type procedure +: [1-9][0-9]* queries' || { br_ok=0; br_why="$br_why procedure not consulted"; }
echo "$br_probe" | grep -Eq 'type procedure +: [1-9][0-9]* queries, [1-9][0-9]* proved empty, [1-9][0-9]* refuted' || { br_ok=0; br_why="$br_why procedure telemetry incomplete"; }
br_cnt=$(echo "$br_probe" | sed -n 's/.*type procedure *: \([0-9]*\) queries.*/\1/p')
br_def=$(echo "$br_probe" | sed -n 's/.*type procedure *: .* \([0-9]*\) proved empty.*/\1/p')
[ -n "$br_cnt" ] || { br_ok=0; br_why="$br_why asked unreadable"; }
if [ $br_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (%s queries consulted, %s proved empty, refutations recorded)\n' "subtype_procedure" "$br_cnt" "$br_def"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "subtype_procedure" "$br_why"
fi

# ── CMTT modal (MSP) vertical slice ──────────────────────────────────────────
# `quote e` / `box[Γ] e` produce a code value of type `□ τ`; `eval`/`run`/
# `unbox` eliminate the modal. These gates pin the typing and the box-closure
# check so a regression to the legacy `fn () -> T` shape or a dropped
# capture check is caught.

mct=$("$BIN" tests/pfront/264_msp_code_type.pie -I stdlib -I . --lint 2>&1)
mct_ok=1; mct_why=""
echo "$mct" | grep -q 'type mismatches  : 2 ' || { mct_ok=0; mct_why="$mct_why code type not pinned"; }
echo "$mct" | grep -q '□i64 is not i64'        || { mct_ok=0; mct_why="$mct_why □ not enforced"; }
echo "$mct" | grep -q 'i64 is not □i64'        || { mct_ok=0; mct_why="$mct_why eval not eliminating □"; }
echo "$mct" | grep -q 'errors    : 0'          || { mct_ok=0; mct_why="$mct_why frontend errors"; }
if [ $mct_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (quote types as □ τ; eval/run eliminate it)\n' "msp_code_type"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "msp_code_type" "$mct_why"
fi

mbr=$("$BIN" tests/pfront/265_msp_box_run.pie -I stdlib -I . --lint 2>&1)
mbr_ok=1; mbr_why=""
echo "$mbr" | grep -q 'type mismatches  : 1 ' || { mbr_ok=0; mbr_why="$mbr_why box/run not typed"; }
echo "$mbr" | grep -q 'errors    : 0'         || { mbr_ok=0; mbr_why="$mbr_why frontend errors"; }
# The CMTT judgment pass must RECORD the run/unbox eliminations, not skip
# them through the default walker. 265 has three modal eliminations.
echo "$mbr" | grep -q 'modal-elim'            || { mbr_ok=0; mbr_why="$mbr_why CMTT modal-elim not recorded"; }
echo "$mbr" | grep -q '3 modal-elim'          || { mbr_ok=0; mbr_why="$mbr_why CMTT modal-elim count wrong"; }
if [ $mbr_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (box[Γ] capture; run/unbox yield the payload)\n' "msp_box_run"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "msp_box_run" "$mbr_why"
fi

mbc=$("$BIN" tests/pfront/266_msp_box_closure.pie -I stdlib -I . 2>&1)
mbc_ok=1; mbc_why=""
echo "$mbc" | grep -q 'E3203'                || { mbc_ok=0; mbc_why="$mbc_why box closure check missing"; }
echo "$mbc" | grep -q 'errors    : 2'        || { mbc_ok=0; mbc_why="$mbc_why escape not reported"; }
if [ $mbc_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (uncaptured var in box[Γ] -> E3203)\n' "msp_box_closure"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "msp_box_closure" "$mbc_why"
fi

mcte=$("$BIN" tests/pfront/267_msp_ctfe_eval.pie -I tests/pfront -I stdlib -I . 2>&1)
mcte_ok=1; mcte_why=""
# Exactly ONE error: the dynamic `run q` body (E3280). The three static
# cases (eval/run/unbox of a closed quote) must fold cleanly -- if any of
# them failed to fold, each would add its own E3280 and the count would rise.
echo "$mcte" | grep -q 'errors    : 1'     || { mcte_ok=0; mcte_why="$mcte_why ctfe error count wrong"; }
echo "$mcte" | grep -q 'E3280'            || { mcte_ok=0; mcte_why="$mcte_why dynamic body not rejected"; }
if [ $mcte_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (eval/run/unbox fold at CTFE)\n' "msp_ctfe_eval"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "msp_ctfe_eval" "$mcte_why"
fi

# TRS builtin predicates: the new guard/rhs builtins (gcd, is_even/is_odd/
# is_zero/is_one) must FOLD in guard_eval, so the rewrite rules fire rather
# than being guard-blocked. A regression in guard_eval leaves the calls
# un-folded and the firing count drops.
mtr=$("$BIN" tests/pfront/268_msp_trs_builtins.pie -I tests/pfront -I stdlib -I . 2>&1)
mtr_ok=1; mtr_why=""
echo "$mtr" | grep -q '2 firings'           || { mtr_ok=0; mtr_why="$mtr_why builtins did not fold"; }
echo "$mtr" | grep -q '0 guard-blocked'     || { mtr_ok=0; mtr_why="$mtr_why guards blocked"; }
echo "$mtr" | grep -q 'errors    : 0'       || { mtr_ok=0; mtr_why="$mtr_why frontend errors"; }
if [ $mtr_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (TRS builtins fold in guards/rhs)\n' "msp_trs_builtins"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "msp_trs_builtins" "$mtr_why"
fi

# `runtime` is the dual of `eval`: it forces a value out of comptime and
# residualises the operator as a code fragment (a closure call in the AIR)
# rather than folding to a constant. The CMTT pass must record it as a
# modal elimination.
mrt=$("$BIN" tests/pfront/269_msp_runtime_eval.pie -I tests/pfront -I stdlib -I . 2>&1)
mrt_ok=1; mrt_why=""
echo "$mrt" | grep -q 'errors    : 0'    || { mrt_ok=0; mrt_why="$mrt_why frontend errors"; }
echo "$mrt" | grep -q 'modal-elim'       || { mrt_ok=0; mrt_why="$mrt_why CMTT modal-elim not recorded"; }
echo "$mrt" | grep -q '3 modal-elim'     || { mrt_ok=0; mrt_why="$mrt_why CMTT modal-elim count wrong"; }
if [ $mrt_ok = 1 ]; then
  pass=$((pass+1)); printf '  PASS  %-26s (runtime dual of eval; residualises, not folds)\n' "msp_runtime_eval"
else
  fail=$((fail+1)); printf '  FAIL  %-26s%s\n' "msp_runtime_eval" "$mrt_why"
fi

echo "---"
echo "pfront regression: pass=$pass fail=$fail"

# Stdlib sweep: the metric that actually tracks front-end capability.
sc=0; tot=0
for f in $(find stdlib -name '*.pie' 2>/dev/null); do
  tot=$((tot+1))
  own=$("$BIN" "$f" -I stdlib -I . 2>&1 | grep 'error' | grep -c "$f:")
  [ "$own" = "0" ] && sc=$((sc+1))
done
echo "stdlib self-clean: $sc / $tot   (baseline before rewrite: 4)"

# Known failures are recorded in tests/baselines.tsv, so this suite exits
# non-zero only on a REGRESSION (a suite that gets worse) — not on the failures
# the project already knows about. That is what makes `make test` usable as a
# pre-push gate: it used to exit 1 forever because of the 5 known cases, so a
# real regression looked exactly like the status quo.
base="tests/baselines.tsv"
[ -f "$base" ] || base="$(dirname "$0")/../baselines.tsv"
if [ -f "$base" ]; then
    exp_pass=$(awk -F'\t' '$1=="pfront"{print $2}' "$base")
    exp_fail=$(awk -F'\t' '$1=="pfront"{print $3}' "$base")
    if [ -n "${exp_pass:-}" ] && [ -n "${exp_fail:-}" ]; then
        if [ "$fail" -gt "$exp_fail" ] || [ "$pass" -lt "$exp_pass" ]; then
            echo "REGRESSION: pfront pass=$pass fail=$fail, baseline pass=$exp_pass fail=$exp_fail"
            exit 1
        fi
        if [ "$fail" -lt "$exp_fail" ] || [ "$pass" -gt "$exp_pass" ]; then
            echo "IMPROVED: pfront pass=$pass fail=$fail vs baseline pass=$exp_pass fail=$exp_fail"
            echo "  update tests/baselines.tsv (suite: pfront) to lock the improvement in"
        fi
        echo "pfront: at or above baseline (pass>=$exp_pass, fail<=$exp_fail) — OK"
        exit 0
    fi
fi
[ "$fail" -eq 0 ] || exit 1
