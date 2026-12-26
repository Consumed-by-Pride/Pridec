"""Every infix operator the parser knows, the printer can spell.

The printer's `op_text` answers "?" for any token it has no case for, which is
a silent trap: the printed source then re-parses `?` as a name and the file
fails somewhere that looks like a typo in the user's code. That is how
`¬ p and ¬ q` became `¬p ? ¬q` and how `~(al - 1i64)` became `?(al - 1i64)`.

This test holds the two lists together: every token with a precedence in
`sp_prec` must have a case in `op_text`. It reads the printer's own source, so
it stays true as operators are added.
"""
import re
import unittest
from pathlib import Path

DUMP = Path(__file__).resolve().parents[2] / "pfront" / "pfront_dump.c3"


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


class PrinterOperators(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        text = DUMP.read_text()
        cls.precedence = set(re.findall(r"case (TOKEN_[A-Z0-9_]+)", block(text, "fn int sp_prec")))
        cls.spelling = set(re.findall(r"case (TOKEN_[A-Z0-9_]+)", block(text, "fn char* op_text")))

    def test_prec_table_is_not_empty(self) -> None:
        self.assertGreater(len(self.precedence), 30)

    def test_every_infix_operator_has_a_spelling(self) -> None:
        missing = sorted(self.precedence - self.spelling)
        self.assertEqual(missing, [], "these operators print as '?': " + ", ".join(missing))


if __name__ == "__main__":
    unittest.main()
