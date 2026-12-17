// Independent C3 consumer; does not import Pfront or its type tables.
module air4_smoke;
extern fn int air4_process(int action, char* source, usz len, char** output);
extern fn void air4_free(char* text);
extern fn usz strlen(char* text);
extern fn int puts(char* text);

extern fn int air4_doc_open(char* source, usz len, void** doc);
extern fn void air4_doc_close(void* doc);
extern fn int air4_doc_query(void* doc, int action, usz offset, char** output);
struct Span { usz start; usz end; }
struct Bytes { char* data; usz length; }
struct Change { Span range; Bytes text; }
extern fn int air4_doc_edit(void* doc, ulong revision, Change* changes, usz count);

fn int main()
{
    char* src = (char*)"air 4.0; module @C3 { pub def @answer() -> i8 as ^r { <42:i8 | ^r> } }";
    char* output = null;
    int rc = air4_process(2, src, strlen(src), &output);
    if (output == null) { return 1; }
    puts(output);
    char* diagnostic = null;
    if (rc == 0) { rc = air4_process(0, output, strlen(output), &diagnostic); }
    air4_free(diagnostic);
    air4_free(output);
    if (rc != 0) { return rc; }
    char* tree = null;
    rc = air4_process(4, src, strlen(src), &tree);
    if (tree == null) { return 1; }
    if (tree[0] != 123) { rc = 1; } // JSON object
    air4_free(tree);
    if (rc != 0) { return rc; }
    char* recovered = null;
    rc = air4_process(6, src, strlen(src) - 1, &recovered);
    if (recovered == null) { return 1; }
    if (recovered[0] != 123) { rc = 1; }
    air4_free(recovered);
    if (rc != 0) { return rc; }
    void* doc = null;
    usz end = strlen(src) - 1;
    rc = air4_doc_open(src, end, &doc);
    if (rc != 0) { return rc; }
    defer air4_doc_close(doc);
    Change edit = {{end, end}, {(char*)"}", 1}};
    rc = air4_doc_edit(doc, 0, &edit, 1);
    if (rc != 0) { return rc; }
    char* errors = null;
    rc = air4_doc_query(doc, 2, 0, &errors);
    if (errors == null) { return 1; }
    defer air4_free(errors);
    if (errors[0] != 91 || errors[1] != 93) { return 1; }
    return rc;
}
