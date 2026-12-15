// A deliberately small, opt-in Pfront -> AIR 4.0 vertical slice.
// Pride is untyped by design. This opt-in slice accepts only a small,
// explicitly annotated 32-bit integer fragment: wrapping arithmetic and
// comparisons, bounded if-expressions, and direct same-module calls. This is not a
// replacement for the AIR 3.0/3.1 paths; support grows behind this boundary.
module air4_emit;
import pfront_core;
import pfront_lex;

extern fn void* fopen(char* path, char* mode);
extern fn int fputs(char* text, void* stream);
extern fn int fclose(void* stream);
extern fn int remove(char* path);
extern fn int rename(char* old_path, char* new_path);
extern fn int snprintf(char* buf, usz cap, char* fmt, ...);
extern fn int printf(char* fmt, ...);

alias Node = pfront_core::PNode;
alias Nk = pfront_core::NodeKind;
alias Tk = pfront_lex::TokenType;

struct Writer { void* out; int errors; }
fn void Writer.s(Writer* w, char* text)
{
    if (fputs(text, w.out) < 0) { w.errors++; }
}

fn bool same(char* a, char* b)
{
    if (a == null || b == null) { return false; }
    usz i = 0;
    while (a[i] != 0 && b[i] != 0)
    {
        if (a[i] != b[i]) { return false; }
        i++;
    }
    return a[i] == b[i];
}

fn bool global_name(char* name)
{
    if (name == null || name[0] == 0) { return false; }
    for (usz i = 0; name[i] != 0; i++)
    {
        char c = name[i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
              (c >= '0' && c <= '9') || c == '_')) { return false; }
    }
    return true;
}

fn char* mapped_type(Node* type, pfront_core::Interner* names)
{
    if (type == null || type.kind != Nk.N_TY_NAME) { return null; }
    char* source = names.text(type.name_id);
    // AIR 4's iN is a width-tagged bitvector. Source signedness is tracked
    // separately for comparisons; both 32-bit source integer families share i32.
    if (same(source, "u32") || same(source, "i32")) { return (char*)"i32"; }
    if (same(source, "bool")) { return (char*)"i1"; }
    return null;
}

fn char* air_operation(Node* body)
{
    if (body == null || body.kind != Nk.N_EXPR_BINARY) { return null; }
    switch ((Tk)body.p.op)
    {
        case Tk.TOKEN_PLUS_PERCENT: return (char*)"add";
        case Tk.TOKEN_MINUS_PERCENT: return (char*)"sub";
        case Tk.TOKEN_STAR_PERCENT: return (char*)"mul";
        case Tk.TOKEN_EQEQ: return (char*)"eq";
        case Tk.TOKEN_LT: return (char*)"ult";
        default: return null;
    }
}

fn bool comparison(int op)
{
    return op == (int)Tk.TOKEN_EQEQ || op == (int)Tk.TOKEN_LT;
}

fn bool value_ok(Node* value, Node* parameter)
{
    if (value == null) { return false; }
    if (value.kind == Nk.N_EXPR_IDENT)
    {
        return parameter != null && value.resolved == parameter;
    }
    if (value.kind == Nk.N_EXPR_INT)
    {
        return value.p.width == 32;
    }
    return false;
}

fn void temporary_name(char* out, usz capacity, char* prefix,
                       Node* parameter, char* other,
                       pfront_core::Interner* names)
{
    char* parameter_name = names.text(parameter.name_id);
    for (ulong n = 0; n < 1024; n++)
    {
        (void)snprintf(&out[0], capacity, "%s%llu", prefix, n);
        if (!same(&out[0], parameter_name) && !same(&out[0], other)) { return; }
    }
    out[0] = 0;
}

fn void write_value(Writer* w, Node* value, Node* parameter,
                    pfront_core::Interner* names)
{
    if (value.kind == Nk.N_EXPR_IDENT)
    {
        char* name = names.text(parameter.name_id);
        w.s("%"); w.s(name);
        return;
    }
    char[64] literal;
    (void)snprintf(&literal[0], 64, "%llu", value.p.ival);
    w.s(&literal[0]);
    w.s(":i32");
}

// Signed order over a bitvector can be represented by flipping the sign bias:
// x <signed y iff (x + 2^(N-1)) <unsigned (y + 2^(N-1)) modulo 2^N.
// AIR4 core add is explicitly modulo 2^N, so this needs no extra opcode.
fn void emit_signed_lt(Writer* w, Node* left, Node* right, Node* parameter,
                       pfront_core::Interner* names, char* result_name)
{
    char[64] lhs_name; char[64] rhs_name;
    temporary_name(&lhs_name[0], 64, "air4_lhs_bias_", parameter,
                   result_name, names);
    temporary_name(&rhs_name[0], 64, "air4_rhs_bias_", parameter,
                   &lhs_name[0], names);
    w.s("    let %"); w.s(&lhs_name[0]); w.s(" = add(");
    write_value(w, left, parameter, names);
    w.s(", 2147483648:i32);\n    let %"); w.s(&rhs_name[0]); w.s(" = add(");
    write_value(w, right, parameter, names);
    w.s(", 2147483648:i32);\n    let %"); w.s(result_name);
    w.s(" = ult(%"); w.s(&lhs_name[0]); w.s(", %");
    w.s(&rhs_name[0]); w.s(");\n");
}

struct FnPlan
{
    Node* function;
    Node* clause;
    Node* parameter;
    Node* body;
    Node* callee;
    char* input_ty;
    char* result_ty;
    char* operation;
    bool signed_input;
}
const usz MAX_AIR4_FUNCTIONS = 256;

fn usz find_plan(FnPlan* plans, usz count, Node* declaration)
{
    for (usz i = 0; i < count; i++)
        { if (plans[i].function == declaration) { return i; } }
    return count;
}

fn bool supports(Node* root, FnPlan* plans, usz* count_out,
                 pfront_core::Interner* names)
{
    if (root == null || root.kind != Nk.N_PROGRAM) { return false; }
    usz count = 0;
    for (usz i = 0; i < root.child_count; i++)
    {
        Node* child = root.children[i];
        if (child.kind == Nk.N_USE || child.kind == Nk.N_DOC) { continue; }
        if (child.kind != Nk.N_DECL_FN || count == MAX_AIR4_FUNCTIONS ||
            !global_name(names.text(child.name_id)) || child.type_ann == null ||
            child.type_ann.kind != Nk.N_TY_FN || child.type_ann.child_count != 2 ||
            child.child_count != 1) { return false; }
        Node* input_ty = child.type_ann.children[0];
        Node* result_constraint = child.type_ann.children[1];
        if (result_constraint.kind != Nk.N_TY_CONSTRAINT ||
            result_constraint.child_count != 1) { return false; }
        char* in_ty = mapped_type(input_ty, names);
        char* out_ty = mapped_type(result_constraint.children[0], names);
        if (in_ty == null || out_ty == null || !same(in_ty, "i32")) { return false; }
        Node* clause = child.children[0];
        if (clause.kind != Nk.N_CLAUSE || clause.child_count != 2) { return false; }
        Node* parameter = clause.children[0];
        if (parameter.kind != Nk.N_PAT_IDENT || parameter.name_id == 0 ||
            !global_name(names.text(parameter.name_id))) { return false; }
        plans[count].function = child;
        plans[count].clause = clause;
        plans[count].parameter = parameter;
        plans[count].body = clause.children[1];
        plans[count].callee = null;
        plans[count].input_ty = in_ty;
        plans[count].result_ty = out_ty;
        plans[count].operation = null;
        plans[count].signed_input = same(names.text(input_ty.name_id), "i32");
        count++;
    }
    if (count == 0) { return false; }

    // All signatures are collected before checking bodies, so forward and
    // recursive direct calls are handled without source-order assumptions.
    for (usz i = 0; i < count; i++)
    {
        FnPlan* plan = &plans[i];
        Node* body = plan.body;
        char* operation = air_operation(body);
        if (operation != null && body.child_count == 2)
        {
            if (comparison(body.p.op))
            {
                if (!same(plan.result_ty, "i1")) { return false; }
            }
            else if (!same(plan.result_ty, plan.input_ty)) { return false; }
            if (!value_ok(body.children[0], plan.parameter) ||
                !value_ok(body.children[1], plan.parameter)) { return false; }
            if (plan.signed_input && body.p.op == (int)Tk.TOKEN_LT)
                { plan.operation = (char*)"slt"; }
            else { plan.operation = operation; }
            continue;
        }
        if (body.kind == Nk.N_EXPR_IF && body.child_count == 3 &&
            body.children[1].kind == Nk.N_BLOCK &&
            body.children[2].kind == Nk.N_BLOCK &&
            body.children[1].child_count == 1 && body.children[2].child_count == 1)
        {
            Node* condition = body.children[0];
            char* cond_op = air_operation(condition);
            if (cond_op == null || !comparison(condition.p.op) ||
                condition.child_count != 2 || !same(plan.result_ty, "i32") ||
                !value_ok(condition.children[0], plan.parameter) ||
                !value_ok(condition.children[1], plan.parameter) ||
                !value_ok(body.children[1].children[0], plan.parameter) ||
                !value_ok(body.children[2].children[0], plan.parameter))
                { return false; }
            plan.operation = (char*)"if";
            continue;
        }
        if (body.kind != Nk.N_EXPR_CALL || body.child_count != 2 ||
            body.children[0].kind != Nk.N_EXPR_IDENT ||
            body.children[0].resolved == null ||
            body.children[0].resolved.kind != Nk.N_DECL_FN ||
            !value_ok(body.children[1], plan.parameter)) { return false; }
        usz callee = find_plan(plans, count, body.children[0].resolved);
        if (callee == count || !same(plan.result_ty, plans[callee].result_ty))
            { return false; }
        plan.callee = plans[callee].function;
        plan.operation = (char*)"call";
    }
    *count_out = count;
    return true;
}

fn Node* refusal_location(Node* root)
{
    if (root == null) { return null; }
    for (usz i = 0; i < root.child_count; i++)
    {
        Node* function = root.children[i];
        if (function.kind != Nk.N_DECL_FN) { continue; }
        if (function.child_count == 0) { return function; }
        Node* clause = function.children[0];
        if (clause.kind == Nk.N_CLAUSE && clause.child_count > 1)
            { return clause.children[clause.child_count - 1]; }
        return function;
    }
    return root;
}

fn int emit(Node* root, pfront_core::Interner* names,
            char* source_path, char* output_path)
{
    FnPlan[MAX_AIR4_FUNCTIONS] plans;
    usz count = 0;
    if (!supports(root, &plans[0], &count, names))
    {
        if (output_path != null) { (void)remove(output_path); }
        Node* at = refusal_location(root);
        if (at != null)
            { printf("air4: %s:%d:%d: Pride is untyped; this opt-in slice only accepts explicit 32-bit integer signatures with supported arithmetic/comparison, bounded if, or direct calls; no AIR 4 file written\n", source_path, at.line, at.col); }
        else
            { printf("air4: %s: unsupported source; no AIR 4 file written\n", source_path); }
        return 1;
    }
    if (output_path == null)
    {
        printf("air4: output path is required\n");
        return 1;
    }
    char[4096] temp_path;
    int temp_len = snprintf(&temp_path[0], 4096, "%s.tmp", output_path);
    if (temp_len < 0 || temp_len >= 4096)
    {
        (void)remove(output_path);
        printf("air4: cannot form temporary output path\n");
        return 1;
    }
    (void)remove(&temp_path[0]);
    void* file = fopen(&temp_path[0], "w");
    if (file == null)
    {
        (void)remove(output_path);
        printf("air4: cannot open temporary output file\n");
        return 1;
    }
    Writer w; w.out = file; w.errors = 0;
    w.s("air 4.0;\nmodule @Pfront {\n");
    for (usz i = 0; i < count; i++)
    {
        FnPlan* plan = &plans[i];
        Node* function = plan.function;
        Node* parameter = plan.parameter;
        Node* body = plan.body;
        char[64] temp_name;
        temporary_name(&temp_name[0], 64, "air4_tmp_", parameter, null, names);
        w.s("  ");
        if ((function.flags & pfront_core::NF_PUB) != 0) { w.s("pub "); }
        w.s("def @"); w.s(names.text(function.name_id)); w.s("(%");
        w.s(names.text(parameter.name_id)); w.s(": "); w.s(plan.input_ty);
        w.s(") -> "); w.s(plan.result_ty); w.s(" as ^done {\n");
        if (body.kind == Nk.N_EXPR_IF)
        {
            char[64] condition_name;
            temporary_name(&condition_name[0], 64, "air4_cond_", parameter,
                           &temp_name[0], names);
            Node* yes_block = body.children[1];
            Node* no_block = body.children[2];
            Node* yes_value = yes_block.children[0];
            Node* no_value = no_block.children[0];
            Node* condition = body.children[0];
            if (plan.signed_input && condition.p.op == (int)Tk.TOKEN_LT)
            {
                emit_signed_lt(&w, condition.children[0], condition.children[1],
                               parameter, names, &condition_name[0]);
            }
            else
            {
                w.s("    let %"); w.s(&condition_name[0]); w.s(" = ");
                w.s(air_operation(condition)); w.s("(");
                write_value(&w, condition.children[0], parameter, names);
                w.s(", "); write_value(&w, condition.children[1], parameter, names);
                w.s(");\n");
            }
            w.s("    if %"); w.s(&condition_name[0]); w.s(" {\n      ⟨");
            write_value(&w, yes_value, parameter, names);
            w.s(" | ^done⟩\n    } else {\n      ⟨");
            write_value(&w, no_value, parameter, names);
            w.s(" | ^done⟩\n    }\n  }\n");
            continue;
        }
        if (same(plan.operation, "slt"))
        {
            emit_signed_lt(&w, body.children[0], body.children[1], parameter,
                           names, &temp_name[0]);
        }
        else
        {
            w.s("    let %"); w.s(&temp_name[0]); w.s(" = ");
            if (plan.callee != null)
            {
                w.s("call @"); w.s(names.text(plan.callee.name_id)); w.s("(");
                // Direct AIR calls accept values, not nested producer expressions.
                write_value(&w, body.children[1], parameter, names);
                w.s(")");
            }
            else
            {
                w.s(plan.operation); w.s("(");
                write_value(&w, body.children[0], parameter, names);
                w.s(", "); write_value(&w, body.children[1], parameter, names);
                w.s(")");
            }
            w.s(";\n");
        }
        w.s("    ⟨%"); w.s(&temp_name[0]); w.s(" | ^done⟩\n  }\n");
    }
    w.s("}\n");
    int close_error = fclose(file);
    if (w.errors != 0 || close_error != 0 || rename(&temp_path[0], output_path) != 0)
    {
        (void)remove(&temp_path[0]); (void)remove(output_path);
        printf("air4: failed to write complete output; no AIR 4 file published\n");
        return 1;
    }
    printf("air4: %d function(s) lowered -> %s\n", (int)count, output_path);
    return 0;
}
