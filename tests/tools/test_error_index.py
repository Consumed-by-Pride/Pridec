#!/usr/bin/env python3
"""The index generator's extractor, tested on text it did not come from.

`tools/error_index.py` used to read the first string literal within 600
characters of a code, so any diagnostic whose message is composed at run time
was documented with the next statement's literal — 13 of 183 sites were wrong,
and eleven generic `add(...)` sites printed `add` as their severity. Those
defects were invisible in the rendered table: a wrong message reads exactly like
a right one.

Each test here feeds the generator a small synthetic source and asserts what it
reads out, so the next change to the extractor fails here instead of quietly
rewriting 151 rows of `docs/reference/ERRORS.md`.
"""
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools"))
import error_index  # noqa: E402


def read(text: str) -> list:
    """Every diagnostic site in `text`, as (code, severity, message, help, carried)."""
    out = []
    for match in error_index.SITE.finditer(text):
        # Tolerant of an extractor that answers less: the assertions below are
        # about what it read, and an unpacking error would hide which cell it
        # got wrong.
        got = error_index.site_texts(text, match)
        message, help_note = got[0], got[1]
        carried = got[2] if len(got) > 2 else ""
        arguments = got[3] if len(got) > 3 else []
        out.append((int(match.group("code")),
                    error_index.severity_of(match.group("method"), arguments),
                    message, help_note, carried))
    return out


class Extractor(unittest.TestCase):
    def test_plain_message_and_severity(self) -> None:
        text = 'r.diags.error(Phase.PH_PARSE, 1001, line, col, "expression nests too deeply");'
        self.assertEqual(read(text), [(1001, "error", "expression nests too deeply", "", "")])

    def test_help_note_is_the_second_literal(self) -> None:
        text = ('r.diags.error_hint(Phase.PH_RESOLVE, 3005, line, col,\n'
                '                   "undefined name",\n'
                '                   "check spelling, or import the module that defines it");')
        self.assertEqual(read(text)[0][2:4], ("undefined name",
                                              "check spelling, or import the module that defines it"))

    def test_a_composed_message_never_borrows_the_next_literal(self) -> None:
        text = ('d.add(Severity.SEV_ERROR, Phase.PH_INFER, 3100, node.line, node.col,\n'
                '      &inf.composed_buf[0], null, file);\n'
                '        }\n'
                '        if (cand != null) { diags.add(Severity.SEV_NOTE, Phase.PH_RESOLVE, 3005,\n'
                '            node.line, node.col, "a similarly named declaration exists", cand, file); }\n')
        first = read(text)[0]
        self.assertEqual(first[2], "", "a literal from the next statement became the message")
        self.assertEqual(first[4], "&inf.composed_buf[0]", "the carrying expression was not kept")

    def test_generic_add_takes_its_severity_from_the_argument(self) -> None:
        text = 'd.add(Severity.SEV_WARNING, Phase.PH_CHECK, 3330, l, c, "assignment to a binding not declared `mut`", null, f);'
        code, severity, message, _, _ = read(text)[0]
        self.assertEqual((code, severity), (3330, "warning"))
        self.assertEqual(message, "assignment to a binding not declared `mut`")

    def test_named_advisory_helpers(self) -> None:
        text = ('d.advisory(Phase.PH_CHECK, 3331, l, c, "assignment to a `const` binding");\n'
                'd.advisory_hint(Phase.PH_CHECK, 3332, l, c, "a", "b");\n'
                'd.note(Phase.PH_RESOLVE, 3005, l, c, "m");')
        self.assertEqual([s for _, s, _, _, _ in read(text)], ["advisory", "advisory", "note"])

    def test_a_message_with_nested_parentheses_and_commas(self) -> None:
        text = ('r.diags.error(Phase.PH_TYPE, 3300, l, c,\n'
                '                   "call takes (i64, i64), got one argument");\n'
                'r.diags.error(Phase.PH_TYPE, 3301, l, c, "second");')
        self.assertEqual([m for _, _, m, _, _ in read(text)], [
            "call takes (i64, i64), got one argument", "second"])


class Rendering(unittest.TestCase):
    def setUp(self) -> None:
        self.codes = {
            3100: {"code": 3100, "phase": "infer", "severity": "error",
                   "message": "", "carried": "&inf.composed_buf[0]", "help": [], "sites": ["a:1"]},
            3005: {"code": 3005, "phase": "resolve", "severity": "note",
                   "message": "a | b", "carried": "", "help": ["check spelling"], "sites": ["b:2"]},
            4050: {"code": 4050, "phase": "lint", "severity": "warning",
                   "message": "stats: %d exprs", "carried": "", "help": [], "sites": ["c:3"]},
        }
        self.text = error_index.render(self.codes)

    def test_runtime_message_names_its_buffer(self) -> None:
        self.assertIn("_(built at run time: `&inf.composed_buf[0]`)_", self.text)

    def test_pipes_are_escaped_so_the_table_survives(self) -> None:
        self.assertIn("a \\| b", self.text)
        for line in self.text.splitlines():
            if line.startswith("| 3005 "):
                self.assertEqual(line.count("|") - line.count("\\|"), 7,
                                 "a cell broke the table row: " + line)

    def test_templates_are_shown_in_backticks(self) -> None:
        self.assertIn("| `stats: %d exprs` |", self.text)

    def test_counts_are_derived_not_claimed(self) -> None:
        self.assertIn("**3 distinct codes**: 2 pass the message literally,", self.text)
        self.assertIn("1 compose it at run time, 1 attach a help note", self.text)


if __name__ == "__main__":
    unittest.main(verbosity=2)
