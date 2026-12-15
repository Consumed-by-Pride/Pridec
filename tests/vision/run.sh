#!/usr/bin/env bash
# tests/vision/run.sh — the goal sentence must survive.
#
# Why this is a test at all: the owner's definition of the project exists in
# exactly one place (their own words), and this repository's history is a long
# demonstration that unmeasured text drifts and then lies. A quote that gets
# paraphrased in one file and "tidied" in another stops being the goal and
# becomes folklore. So the sentence is checked mechanically, in every file a new
# agent is told to read.
#
# The check is on CONTIGUOUS TEXT, not on a line: the sentence is wrapped across
# lines in markdown, and a line-based grep silently passes on a file that split
# it. (That mistake was made while writing this gate and is why it joins lines.)
#
# It also refuses the inverse error: punctuation the owner did not say. An earlier
# revision had `use it."` inside the quotation marks, which is a misquote even
# though every word was right.
set -u
cd "$(dirname "$0")/../.."

SENTENCE="The genuinely most complex language of all time which works better than any other language if you could use it"

python3 - "$SENTENCE" <<'PY'
import re, sys
sentence = sys.argv[1]
files = ["VISION.md", "README.md", "AGENTS.md", "docs/ROADMAP.md"]
bad = []
for f in files:
    try:
        text = open(f).read()
    except FileNotFoundError:
        bad.append(f"{f}: missing"); continue
    # Join markdown-wrapped blockquote lines, then collapse whitespace.
    flat = re.sub(r"\s*\n\s*>?\s*", " ", text)
    flat = re.sub(r"\s+", " ", flat)
    if sentence not in flat:
        bad.append(f"{f}: does not carry the sentence verbatim"); continue
    # The misquote guard: the sentence must not be followed by punctuation that
    # sits INSIDE the quotes. `use it."` is wrong, `use it"` is right.
    if re.search(re.escape(sentence) + r'\s*[.,;]"', flat):
        bad.append(f'{f}: punctuation inside the closing quote (misquote)')
for b in bad:
    print(f"FAIL  {b}")
print(f"vision: {len(files) - len(bad)}/{len(files)} files carry the goal verbatim")
sys.exit(1 if bad else 0)
PY
