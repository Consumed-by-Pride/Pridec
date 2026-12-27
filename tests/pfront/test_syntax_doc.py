"""`docs/pride/SYNTAX.md` against the tables it claims to describe.

The syntax book is the "documented like a language" artifact, and until this
gate the only thing behind it was somebody reading the emitter carefully. This
test makes the source the authority in a way that is checkable on a bare
checkout: it reads the operator and keyword tables out of the front end, reads
the doc's own tables and lists, and fails on any disagreement.

The sources held together:

* `infix_prec` (`pfront/pfront_parse.c3`) — how tightly the parser binds each
  operator; §6 claims to reproduce this table,
* `sp_prec` (`pfront/pfront_dump.c3`) — where the printer parenthesizes; if it
  drifts from the parser, printed source re-parses as a different tree,
* `token_type_name` (`pfront/pfront_lex.c3`) — the spelling of each token, so
  the comparison is in surface syntax and not in enum names,
* `keyword_type` (`pfront/pfront_lex.c3`) — which words are keywordised,
* `parse_unary` (`pfront/pfront_parse.c3`) — the prefix operator set.

Nothing here needs the compiler, so the gate runs without `pfrontc`.
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PARSE = ROOT / "pfront" / "pfront_parse.c3"
DUMP = ROOT / "pfront" / "pfront_dump.c3"
LEX = ROOT / "pfront" / "pfront_lex.c3"
EMIT = ROOT / "pfront" / "pear_ir" / "air4_emit.c3"
DOC = ROOT / "docs" / "pride" / "SYNTAX.md"


def block(text: str, signature: str) -> str:
    start = text.index(signature)
    brace = text.index("{", start)
    depth = 0
    for i in range(brace, len(text)):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return text[brace:i]
    raise AssertionError(f"unbalanced braces after {signature!r}")


def unescape(text: str) -> str:
    return re.sub(r"\\u([0-9a-fA-F]{4})", lambda m: chr(int(m.group(1), 16)), text)


def precedence(body: str) -> dict:
    """{token name: level} from a switch of `case TOKEN_X:` runs ending in `return N;`."""
    table, pending = {}, []
    for line in body.splitlines():
        line = line.strip()
        while True:
            found = re.match(r"case (TOKEN_[A-Z0-9_]+):\s*", line)
            if not found:
                break
            pending.append(found.group(1))
            line = line[found.end():]
        given = re.search(r"return (\d+);", line)
        if given:
            for token in pending:
                table[token] = int(given.group(1))
            pending = []
    return table


def spellings(dump_text: str) -> dict:
    """{token name: surface spelling} from the printer's `op_text`.

    The printer is the right authority for spellings: it must emit source that
    lexes back to the same token, so its table is surface syntax by
    construction. The lexer's `token_type_name` is a diagnostic naming table and
    deliberately differs on the unicode spellings (`≠` is named `!=` there).
    """
    body = block(dump_text, "fn char* op_text")
    return {t: unescape(txt) for t, txt in
            re.findall(r'case (TOKEN_[A-Z0-9_]+):\s*return "([^"]*)";', body)}


def unicode_operators(lex_text: str) -> dict:
    """{token name: the character `unicode_operator_at` lexes} from its table."""
    body = lex_text[lex_text.index("Recognised sequences:"):]
    body = body[:body.index("*>")]
    return dict(re.findall(r"\u2192 (TOKEN_[A-Z0-9_]+)\s+\((\S+)\s+U\+[0-9A-F]{4}", body))


def escape_heads(lex_text: str) -> set:
    """The characters `valid_escape_head` accepts after a backslash."""
    body = block(lex_text, "fn bool valid_escape_head")
    found = re.findall(r"if \(c == '((?:[^'\\]|\\.)*)'\)", body)
    return {c.replace("\\'", "'").replace("\\\\", "\\") for c in found}


def primitive_types(emit_text: str) -> tuple:
    """(names, aliases) from `ty_from_node`'s primitive table.

    A name in this table is one the front end resolves to a primitive; the
    second element is the AIR type each one lowers to, so the doc can be held
    to the mapping and not just the list.
    """
    body = block(emit_text, "fn int ty_from_node")
    pairs = dict(re.findall(r'if \(same\(nm, "([a-z0-9_]+)"\)\) \{ \*out = ty_make\(\(char\*\"([a-z0-9]+)\"',
                            body))
    if not pairs:
        pairs = {n: "" for n in re.findall(r'if \(same\(nm, "([a-z0-9_]+)"\)\)', body)}
    return set(re.findall(r'if \(same\(nm, "([a-z0-9_]+)"\)\)', body)), pairs


def keyword_entries(lex_text: str) -> dict:
    """{word: token name} for every `span_eq` comparison in `keyword_type`."""
    body = block(lex_text, "fn TokenType keyword_type")
    return dict(re.findall(
        r'span_eq\(p, len, "([a-z_0-9]+)", \d+\)\)\s*\{?\s*return TokenType\.(TOKEN_[A-Z0-9_]+);', body))


def section(text: str, heading: str, stop: str) -> str:
    start = text.index(heading)
    return text[start:text.index(stop, start)]


class SyntaxDoc(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        parse_text = PARSE.read_text()
        cls.lex_text = LEX.read_text()
        dump_text = DUMP.read_text()
        cls.infix = precedence(block(parse_text, "fn int infix_prec"))
        cls.printed = precedence(block(dump_text, "fn int sp_prec"))
        cls.spelling = spellings(dump_text)
        cls.entries = keyword_entries(cls.lex_text)
        cls.doc = DOC.read_text()

    # ── the two precedence tables ──────────────────────────────────────────
    def test_tables_are_not_empty(self) -> None:
        self.assertGreater(len(self.infix), 25)
        self.assertGreater(len(self.printed), 25)
        self.assertGreater(len(self.spelling), 50, "op_text lost its table")
        self.assertGreater(len(self.entries), 100, "keyword_type lost its table")

    def test_parser_and_printer_agree_on_precedence(self) -> None:
        disagree = {t: p for t, p in self.infix.items() if self.printed.get(t) != p}
        self.assertEqual(disagree, {}, "printer parenthesizes at a different level: " + ", ".join(
            f"{t} parse={p} print={self.printed.get(t)}" for t, p in sorted(disagree.items())))

    def test_every_operator_has_a_spelling(self) -> None:
        missing = sorted(set(self.infix) - set(self.spelling))
        self.assertEqual(missing, [], "no spelling in `op_text`: " + ", ".join(missing))

    def test_unicode_tokens_are_named_by_the_character_that_lexes(self) -> None:
        table = unicode_operators(self.lex_text)
        self.assertGreaterEqual(len(table), 14, "the unicode operator table changed shape")
        body = block(self.lex_text, "fn char* token_type_name")
        named = {t: unescape(txt) for t, txt in
                 re.findall(r'case (TOKEN_[A-Z0-9_]+):\s*return "([^"]*)";', body)}
        wrong = [f"{t}: lexes as {ch!r}, named {named.get(t)!r}"
                 for t, ch in sorted(table.items()) if named.get(t) != ch]
        self.assertEqual(wrong, [], "diagnostics name these operators wrongly: " + "; ".join(wrong))

    def test_no_spelling_is_the_unknown_fallback(self) -> None:
        unknown = sorted(t for t, txt in self.spelling.items() if txt == "?")
        self.assertEqual(unknown, [], "these tokens print as '?': " + ", ".join(unknown))

    # ── §6 precedence table ───────────────────────────────────────────────
    def source_levels(self) -> dict:
        levels = {}
        for token, level in self.infix.items():
            levels.setdefault(level, set()).add(self.spelling[token])
        return levels

    def documented_levels(self) -> dict:
        found = section(self.doc, "## 6. Operators and precedence", "## 7. Patterns")
        levels = {}
        for cell_level, cell_ops in re.findall(r"^\| (\d+) \| (.+?) \|", found, re.MULTILINE):
            # `&&` / `and` is one level with two spellings; the bare `/` between
            # the backticked spans is prose, so the spans are the spellings.
            levels[int(cell_level)] = {s.replace("\\|", "|").replace("\\*", "*").replace("\\", "")
                                       for s in re.findall(r"`([^`]+)`", cell_ops)}
        return levels

    def test_doc_precedence_table_matches_the_parser(self) -> None:
        documented, source = self.documented_levels(), self.source_levels()
        self.assertTrue(documented, "no table rows in §6 — did the heading move?")
        self.assertEqual(sorted(documented), sorted(source),
                         "the doc and `infix_prec` disagree about which levels exist")
        problems = []
        for level in sorted(source):
            missing = sorted(source[level] - documented[level])
            extra = sorted(documented[level] - source[level])
            if missing:
                problems.append(f"level {level}: documented row is missing {' '.join(missing)}")
            if extra:
                problems.append(f"level {level}: the doc spells {' '.join(extra)}, `infix_prec` has no such operator")
        self.assertEqual(problems, [], "\n" + "\n".join(problems))

    # ── prefix operators ──────────────────────────────────────────────────
    def test_doc_prefix_list_matches_parse_unary(self) -> None:
        body = block(PARSE.read_text(), "fn Node* Parser.parse_unary")
        tokens = set(re.findall(r"case (TOKEN_[A-Z0-9_]+):", body))
        self.assertGreater(len(tokens), 4, "parse_unary changed shape")
        spellings = {self.spelling[t] for t in tokens if t in self.spelling}
        found = section(self.doc, "Prefix (unary) operators", "Suffix operations")
        documented = {s.replace("\\*", "*").replace("\\", "") for s in re.findall(r"`([^`]+)`", found)}
        missing = sorted(spellings - documented)
        self.assertEqual(missing, [], "prefix operators the doc never mentions: " + " ".join(missing))
        if "TOKEN_KW_MUT" in tokens:
            self.assertIn("mut", found, "`parse_unary` accepts `&mut`, the doc does not say so")

    # ── §1.6 escapes and §2.1 primitive types ─────────────────────────────
    def test_doc_escape_list_matches_the_lexer(self) -> None:
        source = escape_heads(self.lex_text)
        self.assertGreaterEqual(len(source), 6, "valid_escape_head changed shape")
        found = section(self.doc, "### 1.6 String literals", "### 1.7 Character literals")
        documented = set(re.findall(r"\\(.)", found))
        missing = sorted(source - documented)
        extra = sorted(documented - source)
        self.assertEqual((missing, extra), ([], []),
                         f"the lexer accepts {sorted(source)}; the doc lists {sorted(documented)}")

    def test_doc_primitive_types_match_the_lowering(self) -> None:
        names, lowered = primitive_types(EMIT.read_text())
        self.assertGreaterEqual(len(names), 12, "the primitive table in `ty_from_node` changed shape")
        found = section(self.doc, "### 2.1 Primitive types", "### 2.2 Compound types")
        # Type names are lowercase; the same table mentions `TOKEN_LIT_CHAR`, and
        # a scan that took every backticked word would call that a type.
        documented = set(re.findall(r"`([a-z0-9_]+)`", found))
        if "`()`" in found:
            documented.add("unit")
        missing = sorted(names - documented)
        extra = sorted(documented - names)
        self.assertEqual(missing, [], "the front end resolves these primitive names and §2.1 "
                         "does not list them: " + " ".join(missing))
        self.assertEqual(extra, [], "§2.1 lists these as primitive types and the front end "
                         "does not resolve them: " + " ".join(extra))
        # `char` is the one row the book contradicted: it said there is no char type.
        if "char" in lowered:
            self.assertNotIn("there is no separate `char` type", found,
                             "§2.1 still denies `char` while `ty_from_node` resolves it")

    # ── §12 keyword list ──────────────────────────────────────────────────
    def test_doc_keyword_count_matches_the_lexer(self) -> None:
        claim = re.search(r"recognises (\d+) words: (\d+) keyword tokens", self.doc)
        self.assertIsNotNone(claim, "§12 no longer states `recognises N words: M keyword tokens`")
        total, keyword = int(claim.group(1)), int(claim.group(2))
        self.assertEqual(total, len(self.entries),
                         f"the doc says {total} words in the table, the lexer has {len(self.entries)}")
        real = sum(1 for token in self.entries.values() if token.startswith("TOKEN_KW_"))
        self.assertEqual(keyword, real,
                         f"the doc says {keyword} keyword tokens, the lexer has {real}")

    def test_documented_keywords_are_real_keywords(self) -> None:
        found = section(self.doc, "## 12. Keyword list", "## See also")
        table = re.search(r"```\n(.*?)```", found, re.DOTALL)
        self.assertIsNotNone(table, "§12 lost its keyword block")
        listed, wildcards = set(), []
        for word in table.group(1).split():
            if word.endswith("*"):
                wildcards.append(word[:-1])
                self.assertTrue(any(w.startswith(word[:-1]) for w in self.entries),
                                f"the doc's wildcard {word!r} matches no keywordised word")
                continue
            listed.add(word)
        unknown = sorted(listed - set(self.entries))
        self.assertEqual(unknown, [], "the doc lists words the lexer does not keywordise: " + " ".join(unknown))
        self.assertTrue(wildcards, "the `atomic*` wildcard disappeared from §12")

    def test_documented_out_of_subset_keywords_are_real(self) -> None:
        found = section(self.doc, "## 12. Keyword list", "## See also")
        para = found[found.index("Most of these are keywords"):]
        para = para[:para.index("\n\n")]
        listed = set(re.findall(r"`([a-z_0-9]+)`", para))
        self.assertGreater(len(listed), 20, "§12's out-of-subset list shrank unexpectedly")
        unknown = sorted(listed - set(self.entries))
        self.assertEqual(unknown, [], "§12 calls these keywords and the lexer does not: " + " ".join(unknown))
        table = re.search(r"```\n(.*?)```", found, re.DOTALL)
        matters = set(table.group(1).split()) if table else set()
        self.assertEqual(listed & matters, set(),
                         "§12 lists these words as outside the subset and in it at once: "
                         + " ".join(sorted(listed & matters)))

    def test_literal_words_are_documented_as_literals(self) -> None:
        literals = {w for w, t in self.entries.items() if not t.startswith("TOKEN_KW_")}
        self.assertEqual(literals, {"true", "false", "null"},
                         "the non-keyword words in the table changed: " + " ".join(sorted(literals)))
        found = section(self.doc, "### 1.8 Booleans and null", "---")
        missing = sorted(w for w in literals if w not in found)
        self.assertEqual(missing, [], "§1.8 does not mention every literal word: " + " ".join(missing))


if __name__ == "__main__":
    unittest.main(verbosity=2)
