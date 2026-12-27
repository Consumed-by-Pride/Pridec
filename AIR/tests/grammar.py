"""Test-only executable reading of the Markdown EBNF, independent of C++.

Compare acceptance, not verifier success. The runtime has no Python dependency.
The grammar reader intentionally fails on unfamiliar EBNF rather than skipping it.
"""
import ctypes as c
from bisect import bisect_right
from functools import lru_cache
from pathlib import Path
import json
import random
import re
import sys

# The nesting-budget case encodes a 4096-deep body; json's decoder
# counts that depth against the interpreter recursion limit.
sys.setrecursionlimit(50000)


class Ebnf:
    """Compile the specification's syntactic subset to immutable expressions."""

    def __init__(self, spec):
        self.rules = {}
        common = self.block('specs/text.md')
        # The lexical prefix (letter through natural) is handled independently
        # by scan(). Keep type and the parameter grammar from the actual spec.
        start = re.search(r'^type\s*=', common, re.M).start()
        self.words = iter(re.findall(r'"[^"\n]*"|[A-Za-z]+|\S', common[start:] + self.block(spec)))
        self.advance()
        while self.current:
            name = self.advance()
            assert name not in self.rules, name
            self.require('=')
            self.rules[name] = self.expression()
            self.require(';')
        self.coverage = set()

    @staticmethod
    def block(path):
        return Path(path).read_text(encoding='utf8').split('```ebnf\n', 1)[1].split('```', 1)[0]

    def advance(self):
        prev = getattr(self, 'current', None)
        self.current = next(self.words, '')
        return prev

    def require(self, word):
        assert self.current == word, (self.current, word)
        self.advance()

    def expression(self):
        choices = [self.sequence()]
        while self.current == '|':
            self.advance()
            choices.append(self.sequence())
        return ('choice', tuple(choices)) if len(choices) > 1 else choices[0]

    def sequence(self):
        parts = [self.atom()]
        while self.current == ',':
            self.advance()
            parts.append(self.atom())
        return ('seq', tuple(parts)) if len(parts) > 1 else parts[0]

    def atom(self):
        token = self.advance()
        if token.startswith('"'):
            return ('literal', token[1:-1])
        if token in ('[', '{', '('):
            expr = self.expression()
            self.require({'[': ']', '{': '}', '(': ')'}[token])
            if token == '(':
                return expr
            return ('optional' if token == '[' else 'repeat', expr)
        assert token.isalpha(), token
        return ('ref', token)

    def accepts(self, tokens):
        if tokens is None:
            return False

        # Unlike the production parser this computes all possible end positions,
        # so it needs neither hand-coded lookahead nor recovery heuristics.
        @lru_cache(None)
        def ends(expr, pos):
            op, arg = expr
            if op == 'ref' and arg in self.rules:
                return ends(self.rules[arg], pos)
            if op in ('ref', 'literal'):
                if op == 'ref':
                    assert arg in SAMPLES, arg
                if pos < len(tokens) and tokens[pos][op == 'ref'] == arg:
                    return {pos + 1}
                return set()
            if op == 'choice':
                return set().union(*(ends(branch, pos) for branch in arg))
            if op == 'seq':
                frontier = {pos}
                for child in arg:
                    frontier = {end for i in frontier for end in ends(child, i)}
                    if not frontier:
                        break
                return frontier
            if op == 'optional':
                return {pos} | ends(arg, pos)
            assert op == 'repeat'
            seen = {pos}
            work = [pos]
            while work:
                extra = ends(arg, work.pop()) - seen
                seen.update(extra)
                work.extend(extra)
            return seen

        result = len(tokens) in ends(self.rules['file'], 0)
        ends.cache_clear()
        return result

    def generate(self, rng):
        # Bound recursive AIR bodies independently from the repetition count.
        def emit(expr, depth):
            op, arg = expr
            if op == 'literal':
                if arg in ('⟨', '⟩') and rng.randrange(2):
                    arg = {'⟨': '<', '⟩': '>'}[arg]
                yield arg
            elif op == 'ref':
                if arg in SAMPLES:
                    yield rng.choice(SAMPLES[arg])
                else:
                    self.coverage.add(arg)
                    yield from emit(self.rules[arg], depth + (arg == 'body'))
            elif op == 'seq':
                for child in arg:
                    yield from emit(child, depth)
            elif op == 'choice':
                choices = arg
                if depth >= 3:
                    choices = [e for e in choices if not mentions(e, 'body')]
                branch = rng.choice(choices)
                self.coverage.add((expr, branch))
                yield from emit(branch, depth)
            else:
                count = rng.randrange(2 if op == 'optional' else 3)
                for _ in range(count):
                    yield from emit(arg, depth)

        return list(emit(('ref', 'file'), 0))

    def check_coverage(self):
        def walk(expr):
            op, arg = expr
            if op in ('optional', 'repeat'):
                walk(arg)
            if op in ('choice', 'seq'):
                for child in arg:
                    if op == 'choice':
                        assert (expr, child) in self.coverage, child
                    walk(child)
        for name, expr in self.rules.items():
            assert name in self.coverage, name
            walk(expr)


def mentions(expr, name):
    op, arg = expr
    if op == 'ref':
        return arg == name
    if op in ('optional', 'repeat'):
        return mentions(arg, name)
    return op in ('choice', 'seq') and any(mentions(e, name) for e in arg)


SAMPLES = {
    'local': ['%x', '%if', '%_', '%X.1', '%let', '%x..'],
    'global': ['@f', '@module', '@A.B', '@_0'],
    'dest': ['^k', '^entry', '^if', '^A.0'],
    'natural': ['0', '1', '10', '255', '18446744073709551616', '9' * 80],
    'decimal': ['0.0', '1.5', '3.14159', '0.30000000000000004', '12345.6789'],
    'string': ['"nop"', '"=r : r"', '"a\\tb"', '"{rax},{rdx},r"'],
}
SCANNER = re.compile(r'(?P<space>[ \r\n\t]+|//[^\r\n]*)|'
                     r'(?P<string>"(?:[^"\\\r\n]|\\.)*")|'
                     r'(?P<name>[@%^][a-zA-Z_][a-zA-Z_0-9.]*)|'
                     r'(?P<word>[a-zA-Z_][a-zA-Z_0-9]*)|'
                     r'(?P<number>[0-9]+(?:\.[0-9]+)?)(?![a-zA-Z_0-9.])|'
                     r'(?P<symbol>->|[{}()⟨⟩<>|,:;=]|\.\.\.)')


def scan(text):
    if '\0' in text:
        return None
    tokens = []
    pos = 0
    while pos < len(text):
        m = SCANNER.match(text, pos)
        if not m:
            return None
        pos = m.end()
        if m.lastgroup == 'space':
            continue
        word = m.group()
        kind = None
        if m.lastgroup == 'name':
            kind = {'@': 'global', '%': 'local', '^': 'dest'}[word[0]]
        elif m.lastgroup == 'string':
            kind = 'string'
        elif m.lastgroup == 'number' and re.fullmatch('0|[1-9][0-9]*', word):
            kind = 'natural'
        elif m.lastgroup == 'number' and '.' in word:
            kind = 'decimal'
        tokens.append(({'<': '⟨', '>': '⟩'}.get(word, word), kind))
    return tokens


lib = c.CDLL('./build/libair4.so')
lib.air4_process.argtypes = [c.c_int, c.c_char_p, c.c_size_t, c.POINTER(c.c_void_p)]
lib.air4_free.argtypes = [c.c_void_p]
lib.air4_free.restype = None


lib.air4_doc_pattern.argtypes = [c.c_void_p,c.c_char_p,c.c_char_p,c.c_char_p,c.POINTER(c.c_void_p)]
lib.air4_doc_query.argtypes = [c.c_void_p,c.c_int,c.c_size_t,c.POINTER(c.c_void_p)]
lib.air4_doc_rename.argtypes = [c.c_void_p,c.c_size_t,c.c_char_p,c.POINTER(c.c_void_p)]
lib.air4_doc_reindent.argtypes = [c.c_void_p,c.c_size_t,c.POINTER(c.c_void_p)]
lib.air4_doc_space.argtypes = [c.c_void_p,c.POINTER(c.c_void_p)]
lib.air4_diff.argtypes = [c.c_char_p,c.c_size_t,c.c_char_p,c.c_size_t,c.POINTER(c.c_void_p)]
lib.air4_merge.argtypes = [c.c_char_p,c.c_size_t]*3 + [c.POINTER(c.c_void_p)]

def diff_query(before, after):
    out = c.c_void_p()
    rc = lib.air4_diff(before, len(before), after, len(after), c.byref(out))
    text = c.string_at(out) if out else b''
    lib.air4_free(out)
    return rc, json.loads(text) if rc == 0 else text.decode()

def merge_query(base, ours, theirs):
    out = c.c_void_p()
    args = []
    for part in (base, ours, theirs):
        args += [part, len(part)]
    rc = lib.air4_merge(*args, c.byref(out))
    text = c.string_at(out) if out else b''
    lib.air4_free(out)
    return rc, json.loads(text) if rc == 0 else text.decode()

def apply_edits(source, edits):
    result, cursor = b'', 0
    for edit in edits:
        start, end = edit['before']['start'], edit['before']['end']
        assert start >= cursor
        result += source[cursor:start] + edit['inserted'].encode()
        cursor = end
    return result + source[cursor:]

def reindent_query(source, width=2):
    source = source if isinstance(source, bytes) else source.encode()
    doc, out = c.c_void_p(), c.c_void_p()
    assert not lib.air4_doc_open(source,len(source),c.byref(doc))
    try:
        rc = lib.air4_doc_reindent(doc,width,c.byref(out))
        if rc:
            return None, c.string_at(out).decode()
        return c.string_at(out), None
    finally:
        lib.air4_free(out)
        lib.air4_doc_close(doc)

def rename_query(source, byte, name):
    source = source.encode()
    doc, out = c.c_void_p(), c.c_void_p()
    assert not lib.air4_doc_open(source,len(source),c.byref(doc))
    try:
        rc = lib.air4_doc_rename(doc,byte,name.encode(),c.byref(out))
        if rc:
            return None, c.string_at(out).decode()
        return json.loads(c.string_at(out)), None
    finally:
        lib.air4_free(out)
        lib.air4_doc_close(doc)

def pattern_query(source, production, pattern, replacement=None):
    source = source.encode()
    doc, out = c.c_void_p(), c.c_void_p()
    assert not lib.air4_doc_open(source,len(source),c.byref(doc))
    try:
        rc = lib.air4_doc_pattern(doc,production.encode(),pattern.encode(),
                                  replacement.encode() if replacement is not None else None,c.byref(out))
        if rc:
            return None, c.string_at(out).decode()
        return c.string_at(out).decode(), None
    finally:
        lib.air4_free(out)
        lib.air4_doc_close(doc)

def document_query(source, query, offset=0):
    source = source.encode() if isinstance(source, str) else source
    doc, out = c.c_void_p(), c.c_void_p()
    assert not lib.air4_doc_open(source,len(source),c.byref(doc))
    try:
        assert not lib.air4_doc_query(doc,query,offset,c.byref(out))
        return json.loads(c.string_at(out))
    finally:
        lib.air4_free(out)
        lib.air4_doc_close(doc)


def completion_roundtrip_property():
    # A "complete" suffix score is a user-facing promise: applying that
    # candidate at the returned range must preserve syntactic acceptance.
    rng = random.Random(731002)
    grammar = Ebnf('specs/air.md')
    proposals = 0
    for sample in range(120):
        source = ' '.join(grammar.generate(rng))
        raw = source.encode()
        doc = c.c_void_p()
        assert not lib.air4_doc_open(raw, len(raw), c.byref(doc))
        try:
            offsets = []
            byte = 0
            for character in source:
                offsets.append(byte)
                byte += len(character.encode())
            offsets.append(len(raw))
            for offset in offsets:
                out = c.c_void_p()
                assert not lib.air4_doc_query(doc, 3, offset, c.byref(out))
                completion = json.loads(c.string_at(out))
                lib.air4_free(out)
                replace = completion['replace']
                for item in completion['items']:
                    if item['suffix'] != 'complete':
                        continue
                    edited = (raw[:replace['start']] + item['insert'].encode() +
                              raw[replace['end']:])
                    assert not document_query(edited, 2), (sample, offset, source, item)
                    proposals += 1
        finally:
            lib.air4_doc_close(doc)
    assert proposals >= 2500, proposals
    print(f'AIR completion full-suffix property: {proposals} proposals across 120 modules and every UTF-8 caret boundary: PASS')


completion_roundtrip_property()

lib.air4_stream_open.argtypes = [c.c_size_t,c.POINTER(c.c_void_p)]
lib.air4_stream_feed.argtypes = [c.c_void_p,c.c_char_p,c.c_size_t]
lib.air4_stream_finish.argtypes = [c.c_void_p]
lib.air4_stream_report.argtypes = [c.c_void_p,c.POINTER(c.c_void_p)]
lib.air4_stream_close.argtypes = [c.c_void_p]
lib.air4_stream_close.restype = None

def streaming(text):
    data = text.encode()
    stream, output = c.c_void_p(), c.c_void_p()
    assert not lib.air4_stream_open(0,c.byref(stream))
    try:
        assert not lib.air4_stream_feed(stream,data,len(data))
        assert not lib.air4_stream_finish(stream)
        assert not lib.air4_stream_report(stream,c.byref(output))
        return json.loads(c.string_at(output))['status']=='accepted'
    finally:
        lib.air4_free(output)
        lib.air4_stream_close(stream)


def request(text, action):
    data = text.encode('utf8')
    result = c.c_void_p()
    try:
        rc = lib.air4_process(action, data, len(data), c.byref(result))
        assert rc == 0 and result.value, (rc, text)
        return c.string_at(result)
    finally:
        lib.air4_free(result)


def check_diagnostic_coordinates(source, diagnostics):
    starts = [0]
    starts.extend(match.end() for match in re.finditer(rb'\r\n|\r|\n', source))

    def location(offset):
        row = bisect_right(starts, offset)
        return {'byte': offset, 'line': row, 'column': offset - starts[row - 1] + 1}

    for diagnostic in diagnostics:
        for span in (diagnostic.get('range'), diagnostic.get('fix', {}).get('range'),
                     diagnostic.get('note', {}).get('range')):
            if span:
                assert span['start'] == location(span['start']['byte']), (source, diagnostic)
                assert span['end'] == location(span['end']['byte']), (source, diagnostic)


def main():
    rng = random.Random(401)
    totals = [0, 0]
    for path, dialect in [('specs/air.md', 'air'), ('../LAIR/README.md', 'lair')]:
        grammar = Ebnf(path)
        other = 'lair' if dialect == 'air' else 'air'
        def compare(text, generated=False):
            expected = grammar.accepts(scan(text))
            assert not generated or expected, text
            # Diagnostics is parse-only: generated uses can be out of scope
            # and magnitudes can overflow, both syntactically valid.
            assert (request(text, 5).strip() == b'[]') == expected, (path, expected, repr(text))
            assert streaming(text)==expected, repr(text)
            totals[expected] += 1

        # Keep header selection fixed even when deleting or splicing tokens.
        # The LAIR loop needs enough draws that a ten-way choice (the
        # conversion list) hits every branch: at ~9 visits per 240 modules
        # a specific branch is missed with probability (9/10)^9 ≈ 0.39, so
        # 4000 modules push that below 1e-6 while the seed stays fixed.
        # `select` (C13) and the scaled `addr` (C4) widened `instr` and
        # `operation`, so the per-module chance of any one of those branches
        # fell again. Both languages now draw the same 4000 modules: coverage
        # of the operator list is what sets the count, and it is the same list
        # in both.
        for _ in range(4000):
            parts = grammar.generate(rng)
            compare(' '.join(parts), True)
            compare(''.join(w + rng.choice([' ', '\t', '\r', '//π\r\n']) for w in parts), True)
            compare(''.join(parts))
            for i in rng.sample(range(1, len(parts)), min(6, len(parts)-1)):
                compare(' '.join(parts[:i] + parts[i+1:]))
                compare(' '.join(parts[:i] + [parts[i]] + parts[i:]))
                wrong = rng.choice(['01', '%1', '⟩', 'else', 'i7', '4.00', '->', other, '(', ';', ',', '^x', 'ret', 'let'])
                compare(' '.join(parts[:i] + [wrong] + parts[i+1:]))
        grammar.check_coverage()
    print(f'Markdown EBNF differential: {totals[1]} accepted, {totals[0]} rejected: PASS')


def multi_edit():
    # Multiple failures can unwind several AIR frames or cross block boundaries.
    # Require diagnostic agreement and byte coverage even when recognition stops.
    rng = random.Random(17845)
    pieces = ['', '@k', '^entry', '%x', '(', '{', '}', ')', '^k', ':', ',', 'let', 'pub',
              'ret', 'trap', 'if', 'in', 'else', 'def', '\x00', '\u00a0', '\r', '//abc\r', 'jump', 'bad']
    count = 0
    for path in ('specs/air.md', '../LAIR/README.md'):
        grammar = Ebnf(path)
        cases = 25000 if path == 'specs/air.md' else 5000
        for _ in range(cases):
            parts = grammar.generate(rng)
            for _ in range(5):
                i = rng.randrange(1, len(parts))
                parts[i:i+rng.randrange(2)] = [rng.choice(pieces)]
            text = ' '.join(parts)
            recovered = json.loads(request(text, 6))
            assert recovered['diagnostics'] == json.loads(request(text, 5)), repr(text)
            if path == 'specs/air.md':
                check_diagnostic_coordinates(text.encode(), recovered['diagnostics'])
            assert recovered['syntaxValid'] == grammar.accepts(scan(text)), repr(text)
            assert ''.join(t['text'] for t in recovered['tokens']) == text
            assert streaming(text)==recovered['syntaxValid'], repr(text)
            count += 1
    print(f'{count} multi-edit recovery and EBNF checks: PASS')


if __name__ == '__main__':
    main()
    multi_edit()

# The C boundary and the document query agree on the same pattern. The
# replacement path validates against the exact document, not a copied parse.
sample = 'air 4.0;module @m{def @f(%x:i8)->i8 as ^r{let %v=add(%x,1:i8);< %v | ^r >}}'
result, error = pattern_query(sample, 'air.operation', 'add($a,$b)')
assert error is None and json.loads(result)['matches'][0]['captures']['a']['range'] == {'start': 53, 'end': 55}
result, error = pattern_query(sample, 'air.operation', 'add($a,$b)', 'sub($a,$b)')
assert error is None and 'sub(%x,1:i8)' in result
result, error = pattern_query(sample, 'air.operation', 'add($a,$b)', 'add($b,$a)')
assert error is None and 'add(1:i8,%x)' in result
result, error = pattern_query(sample, 'air.operation', 'add($a,$b)', 'add($a,$b) // trailing')
assert error is not None and 'comment' in error
result, error = pattern_query(sample, 'air.operation', 'add($a,$b)', 'add($a)')
assert error is not None
result, error = pattern_query(sample, 'air.operation', 'add($a,$b)', None)
assert json.loads(result)['matches'][0]['range'] == {'start': 49, 'end': 61}
# Summary is a valid JSON projection and does not require a valid type check.
summaries = document_query(sample, 8)
assert summaries['syntaxValid'] and summaries['language'] == 'air'
assert summaries['functions'][0]['name'] == '@f' and summaries['functions'][0]['result'] == 'i8'
assert summaries['functions'][0]['body']['statements'][0]['kind'] == 'primitive'
# Exercise every summary terminator family and the nested parameter/argument
# projections in both grammars, not just the simplest AIR cut.
summary_air = ('air 4.0;module @m{def @callee(%x:i8)->i8 as ^r{<%x|^r>}'
               'def @f(%x:i8,%c:i1)->i8 as ^r{let %v=call @callee(%x);'
               'join ^k(%p:i8){if %c{<%p|^r>} else {<%v|^r>}} in {jump ^k(%v);}}}')
air_projection = document_query(summary_air, 8)
assert air_projection['syntaxValid'] and len(air_projection['functions']) == 2
assert air_projection['functions'][1]['body']['statements'][0]['kind'] == 'call'
lair_projection = document_query(Path('../LAIR/examples/guard.lair').read_text(), 8)
assert lair_projection['syntaxValid'] and len(lair_projection['functions']) == 2
assert len(lair_projection['functions'][0]['body']['blocks']) == 4
empty_projection = document_query('air 4.0;module @m{}', 8)
assert empty_projection['syntaxValid'] and empty_projection['functions'] == []
partial_projection = document_query(
    'air 4.0;module @m{def @zero()->i8 as ^r{let %a=;<1:i8|^r>}}', 8)
assert not partial_projection['syntaxValid'] and partial_projection['functions']
broken = document_query('air 4.0;module @m{def @f()->i8 as ^r{let %x=add(1:i8;}}', 8)
assert not broken['syntaxValid']
assert broken['functions'][0]['body']['statements']
# Summary and metrics are separate non-mutating views of the same recovered tree.
metrics = document_query(sample, 9)
assert metrics['syntaxValid'] and metrics['declarations'] == 1 and metrics['bindings'] == 1
assert metrics['calls'] == 0 and metrics['primitives'] == 1 and metrics['blocks'] == 0
assert metrics['significantTokens'] + metrics['comments'] + metrics['newlines'] < metrics['tokens']
# Advisory lint findings are non-fatal and stable on recovered syntax.
empty_lint = document_query('air 4.0;module @m{}', 13)
assert [f['code'] for f in empty_lint['findings']] == ['LINT_EMPTY_MODULE']
assert empty_lint['count'] == len(empty_lint['findings'])
join_lint = document_query('air 4.0;module @m{def @f()->i8 as ^r{join ^k(%x:i8){⟨%x|^r⟩} in {⟨1:i8|^r⟩}}}', 13)
assert 'LINT_UNUSED_JOIN' in [f['code'] for f in join_lint['findings']]
unreachable_lint = document_query('air 4.0;module @m{def @f()->i8 as ^r{join ^k(){jump ^k();} in {⟨1:i8|^r⟩}}}', 13)
assert 'LINT_UNREACHABLE_JOIN_CONTINUATION' in [f['code'] for f in unreachable_lint['findings']]
constant_lint = document_query('air 4.0;module @m{def @f()->i8 as ^r{if 0:i1{⟨1:i8|^r⟩} else {⟨2:i8|^r⟩}}}', 13)
assert 'LINT_CONSTANT_CONDITION' in [f['code'] for f in constant_lint['findings']]
comparison_lint = document_query('air 4.0;module @m{def @f()->i8 as ^r{let %always=ult(1:i8,2:i8);if %always{⟨1:i8|^r⟩} else {⟨0:i8|^r⟩}}}', 13)
assert 'LINT_CONSTANT_COMPARISON' in [f['code'] for f in comparison_lint['findings']]
unused_lint = document_query('air 4.0;module @m{def @f(%unused:i8)->i8 as ^r{let %dead=add(1:i8,2:i8);<0:i8|^r>}}', 13)
assert {'LINT_UNUSED_PARAMETER', 'LINT_UNUSED_RESULT'} <= {f['code'] for f in unused_lint['findings']}
nonconstant_lint = document_query(
    'air 4.0;module @m{def @f(%c:i1)->i8 as ^r{'
    'if %c{<1:i8|^r>}else{if 2:i1{<2:i8|^r>}else{<0:i8|^r>}}}}', 13)
assert 'LINT_CONSTANT_CONDITION' not in [f['code'] for f in nonconstant_lint['findings']]
dynamic_comparison_lint = document_query(
    'air 4.0;module @m{def @f(%x:i8)->i8 as ^r{'
    'let %dynamic=eq(%x,0:i8);let %sum=add(1:i8,2:i8);<%dynamic|^r>}}', 13)
assert 'LINT_CONSTANT_COMPARISON' not in [f['code'] for f in dynamic_comparison_lint['findings']]
more_lint = document_query(
    'air 4.0;module @m{'
    'def @eq()->i8 as ^r{let %c=eq(0:i8,1:i8);if %c{<1:i8|^r>}else{<0:i8|^r>}}'
    'def @ult()->i8 as ^r{let %c=ult(2:i8,1:i8);if %c{<1:i8|^r>}else{<0:i8|^r>}}'
    'def @equal()->i8 as ^r{let %c=eq(2:i8,2:i8);if %c{<1:i8|^r>}else{<0:i8|^r>}}'
    'def @wide()->i8 as ^r{let %c=ult(100:i8,2:i8);if %c{<1:i8|^r>}else{<0:i8|^r>}}'
    'def @constant()->i8 as ^r{if 1:i1{<1:i8|^r>}else{<0:i8|^r>}}'
    'def @loop()->i8 as ^r{join ^k(){<1:i8|^r>} in {jump ^k();}}}', 13)
more_codes = {f['code'] for f in more_lint['findings']}
assert {'LINT_CONSTANT_COMPARISON', 'LINT_CONSTANT_CONDITION', 'LINT_JOIN_NO_CUT'} <= more_codes
# Deep nesting yields a single warning at each path's threshold crossing.
deep = 'air 4.0;module @m{def @f(%c:i1)->i8 as ^r{' + 'if %c{' * 10 + '<1:i8|^r>' + '}else{<0:i8|^r>}' * 10 + '}}'
deep_lint = document_query(deep, 13)
assert 'LINT_DEEP_NESTING' in [f['code'] for f in deep_lint['findings']]
# Reader nesting is an explicit resource boundary: accept exactly the
# documented maximum, then recover with a diagnostic one body beyond it.
for nesting, valid in ((4095, True), (4096, False)):
    nested = ('air 4.0;module @m{def @f(%c:i1)->i8 as ^r{' + 'if %c{' * nesting +
              '<1:i8|^r>' + '}else{<0:i8|^r>}' * nesting +
              '}def @survivor()->i8 as ^r{<0:i8|^r>}}')
    assert document_query(nested, 8)['syntaxValid'] is valid
    join_prefix = 'air 4.0;module @m{def @f()->i8 as ^r{'
    join_heads = [f'join ^k{i}(){{trap;}} in {{' for i in range(nesting)]
    join_nested = (join_prefix + ''.join(join_heads) + '<0:i8|^r>' +
                   '}' * (nesting + 1) + 'def @survivor()->i8 as ^r{<0:i8|^r>}}')
    assert document_query(join_nested, 8)['syntaxValid'] is valid
    if not valid:
        for source in (nested, join_nested):
            names_after_limit = document_query(source, 5)['names']['declarations']
            assert '@survivor' in {d['name'] for d in names_after_limit}
        overflow = document_query(nested, 2)
        assert [d['code'] for d in overflow] == ['P053']
        opening = len('air 4.0;module @m{def @f(%c:i1)->i8 as ^r{') + 4095 * len('if %c{') + len('if %c')
        point = {'byte': opening, 'line': 1, 'column': opening + 1}
        assert overflow[0]['range'] == {'start': point, 'end': {**point, 'byte': opening + 1, 'column': opening + 2}}
        join_overflow = document_query(join_nested, 2)
        assert [d['code'] for d in join_overflow] == ['P053']
        join_opening = len(join_prefix) + sum(map(len, join_heads[:4095])) + len('join ^k4095()')
        join_point = {'byte': join_opening, 'line': 1, 'column': join_opening + 1}
        assert join_overflow[0]['range'] == {
            'start': join_point,
            'end': {**join_point, 'byte': join_opening + 1, 'column': join_opening + 2}}
recovered_lint = document_query('air 4.0;module @m{def @f(->i8 as ^r{', 13)
assert not recovered_lint['syntaxValid'] and isinstance(recovered_lint['findings'], list)
# Diagnostic suppression is bounded and retains an explicit terminal marker.
suppressed = document_query('air 4.0;module @m{' + '? ' * 100 + '}', 2)
assert len(suppressed) == 33 and suppressed[-1]['code'] == 'S099'
wrong_lair_return = document_query(
    'lair 4.0;module @m{fn @f()->i8 as ^r{^entry: ret 0;}}', 2)
assert any('ret inside the block' in d['message'] for d in wrong_lair_return)
trailing_lists = document_query(
    'air 4.0;module @m{def @f(%x:i8,)->i8 as ^r{<%x|^r>}'
    'def @g()->i8 as ^r{let %v=call @f(1:i8,);<%v|^r>}}', 2)
assert [d['code'] for d in trailing_lists].count('P020') == 2
recovered_lists = document_query(
    'air 4.0;module @m{'
    'def @f(%x:i8,,%y:i8)->i8 as ^r{<%x|^r>}'
    'def @h()->i8 as ^r{let %a=call @f(1:i8,,2:i8);'
    'let %v=call @f(1:i8;2:i8);<%v|^r>}'
    'def @g->i8 as ^r{let %v=call @g;<%v|^r>}}', 2)
list_codes = [d['code'] for d in recovered_lists]
assert list_codes.count('P027') == 2 and 'P028' in list_codes and list_codes.count('P026') == 2
stray_cut_comma = document_query(
    'air 4.0;module @m{def @f()->i8 as ^r{<0:i8|^r,>}}', 2)
assert [d['code'] for d in stray_cut_comma] == ['P062']
extra_closer = document_query('air 4.0;module @m{def @f()->i8 as ^r{trap;)}}', 2)
mismatched_cut = document_query('air 4.0;module @m{def @f()->i8 as ^r{<0:i8|^r)}}', 2)
assert [d['code'] for d in extra_closer] == ['P060']
assert [d['code'] for d in mismatched_cut] == ['P061']
missing_else_source = 'air 4.0;module @m{def @f()->i8 as ^r{if 1:i1{<1:i8|^r>}{<0:i8|^r>}}}'
missing_join_source = 'air 4.0;module @m{def @f()->i8 as ^r{join ^k(){<1:i8|^r>}{jump ^k();}}}'
missing_brace_source = 'air 4.0;module @m{def @f()->i8 as ^r{if 1:i1{<1:i8|^r>else{<0:i8|^r>}}}'
missing_else = document_query(missing_else_source, 2)
missing_join_in = document_query(missing_join_source, 2)
missing_sibling_brace = document_query(missing_brace_source, 2)
assert missing_else[0]['message'] == "expected 'else' before second body"
assert missing_join_in[0]['message'] == "expected 'in' before second body"
assert missing_sibling_brace[0]['message'] == "expected '}' before sibling body"
for diagnostic, source, offset, fix in (
        (missing_else[0], missing_else_source, missing_else_source.index('}{') + 1, 'else'),
        (missing_join_in[0], missing_join_source, missing_join_source.index('}{') + 1, 'in'),
        (missing_sibling_brace[0], missing_brace_source, missing_brace_source.index('else'), '}')):
    point = {'byte': offset, 'line': 1, 'column': offset + 1}
    expected_range = {'start': point, 'end': point}
    assert diagnostic['range'] == expected_range
    assert diagnostic['fix'] == {'text': fix, 'range': expected_range}
# Pin distinct AIR diagnostics for malformed producers, operands and control
# flow so recovery remains specific and doesn't collapse into generic errors.
air_recovery_cases = {
    'P050': 'air 4.0;module @m{def @f(%x:i8)->i8 as ^r{<0:i8|^r(1:i8)>}}',
    'P051': 'air 4.0;module @m{def @f(%x:i8)->i8 as ^r{<0:i8|^r>;}}',
    'P054': 'air 4.0;module @m{def @f(%x:i8)->i8 as ^r{if 1:i1 {<1:i8|^r>} <0:i8|^r>}}',
    'P055': 'air 4.0;module @m{def @f(%x:i8)->i8 as ^r{trap;trap;}}',
    'P030': 'air 4.0;module @m{def @f()->i8 as ^r{%x=add(1:i8,2:i8);<0:i8|^r>}}',
    'P031': 'air 4.0;module @m{def @f()->i8 as ^r{let %x=@g();<0:i8|^r>}}',
    'P032': 'air 4.0;module @m{def @f()->i8 as ^r{let %x=1:i8;<0:i8|^r>}}',
    'P021': 'air 4.0;module @m{def @f(%x:i8)->i8 as ^r{let %y=add(%x:i8,1:i8);<%y|^r>}}',
    'P022': 'air 4.0;module @m{def @f()->i8 as ^r{let %y=add(add(1:i8,2:i8),3:i8);<%y|^r>}}',
    'P024': 'air 4.0;module @m{def @f()->i8 as ^r{let %y=add(true,1:i8);<%y|^r>}}',
    'P025': 'air 4.0;module @m{def @f()->i8 as ^r{jump ^k;<0:i8|^r>}}',
}
for expected, malformed in air_recovery_cases.items():
    assert [d['code'] for d in document_query(malformed, 2)] == [expected]
# A damaged AIR arm must skip balanced nested bodies without swallowing its
# sibling arm or the following function declaration.
damaged_arm = (
    'air 4.0;module @m{'
    'def @broken()->i8 as ^r{if 1:i1{let %bad=;'
    'if 0:i1{trap;}else{trap;}}'
    'else{let %sibling=add(0:i8,1:i8);<%sibling|^r>}}'
    'def @survivor()->i8 as ^r{<0:i8|^r>}}')
assert [d['code'] for d in document_query(damaged_arm, 2)] == ['P033']
recovered_outline = document_query(damaged_arm, 5)
assert not recovered_outline['syntaxValid']
recovered_declarations = [d['name'] for d in recovered_outline['names']['declarations']]
assert '%bad' not in recovered_declarations
assert {'%sibling', '@survivor'} <= set(recovered_declarations)
damaged_join = (
    'air 4.0;module @m{'
    'def @broken()->i8 as ^r{join ^k(){let %bad=;'
    'if 1:i1{trap;}else{trap;}} in {'
    'let %sibling=add(0:i8,1:i8);<%sibling|^r>}}'
    'def @survivor()->i8 as ^r{<0:i8|^r>}}')
assert [d['code'] for d in document_query(damaged_join, 2)] == ['P033']
recovered_join_declarations = [d['name'] for d in
                               document_query(damaged_join, 5)['names']['declarations']]
assert '%bad' not in recovered_join_declarations
assert {'%sibling', '@survivor'} <= set(recovered_join_declarations)
# The call graph keeps the source caller and resolved declaration node; an
# unknown callee remains visible instead of disappearing from the graph.
call_source = ('air 4.0;module @m{def @f()->i8 as ^r{let %x=call @g();<%x|^r>}'
               'def @g()->i8 as ^r{<1:i8|^r>}}')
call_graph = document_query(call_source, 12)
assert [f['name'] for f in call_graph['functions']] == ['@f', '@g']
assert call_graph['functionCount'] == 2 and call_graph['edgeCount'] == 1
assert len(call_graph['edges']) == 1 and call_graph['edges'][0]['targetName'] == '@g'
assert call_graph['edges'][0]['caller'] == call_graph['functions'][0]['node']
assert call_graph['functions'][0]['callees'] == [call_graph['functions'][1]['node']]
assert call_graph['functions'][1]['callers'] == [call_graph['functions'][0]['node']]
recursive_graph = document_query('air 4.0;module @m{def @loop()->i8 as ^r{let %x=call @loop();<%x|^r>}}', 12)
assert recursive_graph['functions'][0]['selfRecursive']
mutual_graph = document_query('air 4.0;module @m{def @a()->i8 as ^r{let %x=call @b();<%x|^r>}def @b()->i8 as ^r{let %y=call @a();<%y|^r>}}', 12)
assert all(f['recursive'] and not f['selfRecursive'] for f in mutual_graph['functions'])
fan_graph = document_query(
    'air 4.0;module @m{'
    'def @a()->i8 as ^r{<0:i8|^r>}'
    'def @b()->i8 as ^r{let %x=call @a();<%x|^r>}'
    'def @c()->i8 as ^r{let %x=call @a();<%x|^r>}'
    'def @d()->i8 as ^r{let %x=call @b();let %y=call @c();<%y|^r>}}', 12)
assert len(fan_graph['functions'][0]['callers']) == 2
assert len(fan_graph['functions'][3]['callees']) == 2
unknown_calls = document_query(call_source.replace('call @g()', 'call @missing()'), 12)
assert unknown_calls['edges'][0]['unresolved']
unresolved = document_query(call_source.replace('call @g()', 'call @missing()'), 15)
assert len(unresolved['names']) == 1 and unresolved['names'][0]['name'] == '@missing'
assert unresolved['count'] == 1
assert unresolved['names'][0]['reason'] == 'unresolved-or-ambiguous'
multiple_unresolved = document_query(
    'air 4.0;module @m{def @f()->i8 as ^r{'
    'let %x=call @missing();let %y=call @absent();<0:i8|^r>}}', 15)
assert multiple_unresolved['count'] == 2 and len(multiple_unresolved['names']) == 2
# Editor projections are byte-ranged and derived from the same indexed parse.
semantic = document_query(sample, 10)
assert semantic['tokens'] and semantic['legend'][0] == 'function'
assert semantic['tokenCount'] == len(semantic['tokens']) and semantic['encoding'] == 'utf16-delta'
function_token = next(t for t in semantic['tokens'] if t.get('role') == 'function-name')
assert function_token['kind'] == 'function' and function_token['modifiers'] == ['declaration']
assert semantic['legend'][function_token['kindIndex']] == function_token['kind']
assert function_token['modifierBits'] == 1
value_token = next(t for t in semantic['tokens'] if t.get('role') == 'value-use')
assert value_token['kind'] == 'variable'
assert value_token['binding']['declaration'] is False
assert value_token['binding']['references'] == 1
references = document_query(sample, 14, sample.index('%x'))
assert references['symbol'] and references['name'] == '%x'
assert references['declaration']['range']['start'] == sample.index('%x')
assert len(references['uses']) == 1
non_symbol_reference = document_query(sample, 14, sample.index('module'))
assert non_symbol_reference['symbol'] is False
unresolved_ref = document_query(call_source.replace('call @g()', 'call @missing()'), 14,
                                call_source.index('@g()'))
assert unresolved_ref['unresolved'] and unresolved_ref['name'] == '@missing'
lair_edges = ('lair 4.0;module @m{fn @f(%x:i1)->i8{'
              '^entry: br %x,^target(0),^target(1); ^target(%v:i8): ret %v;}}')
edge_reference = document_query(lair_edges, 14, lair_edges.index('^target(0)'))
assert edge_reference['symbol'] and edge_reference['declaration']['arity'] == 1
assert len(edge_reference['uses']) == 2
lair_entry_refs = ('lair 4.0;module @m{fn @f(%c:i1)->i8{'
                   '^entry: br %c, ^other(), ^exit(); '
                   '^other(): br %c, ^entry(), ^exit(); ^exit(): ret 0;}}')
entry_reference = document_query(lair_entry_refs, 14, lair_entry_refs.index('^entry()'))
assert entry_reference['declaration']['role'] == 'block-name'
assert len(entry_reference['uses']) == 1
assert len(semantic['data']) == len(semantic['tokens']) * 5
# LSP-compatible deltas use UTF-16 units; the astral globe occupies two.
unicode_tokens = document_query('//🌍\nair 4.0;module @m{}', 10)
assert unicode_tokens['data'][:5] == [0, 0, 4, 6, 0]
assert unicode_tokens['data'][5] == 1 and unicode_tokens['data'][6] == 0
selection = document_query(sample, 11, 54)
assert selection['byte'] == 54 and selection['chain'][0]['kind'] == 'reference'
assert selection['token']['role'] == 'value-use'
assert selection['token']['owner'] == selection['chain'][0]['node']
assert selection['chain'][-1]['kind'] == 'file'
assert [n['parentSteps'] for n in selection['chain']] == list(range(len(selection['chain'])))
assert all(selection['chain'][i+1]['range']['start'] <= selection['chain'][i]['range']['start']
           and selection['chain'][i]['range']['end'] <= selection['chain'][i+1]['range']['end']
           for i in range(len(selection['chain'])-1))
assert document_query('air 4.0;module @m{}', 9)['errorNodes'] == 0
# Rename spans the declaration and all bound uses, and rejects a rename that
# would capture another binding or change the tree shape.
renamed, error = rename_query(sample, 25, '%count')
assert error is None and renamed['name'] == '%x' and renamed['replacement'] == '%count'
assert 'let %v=add(%count,1:i8);< %v | ^r >' in renamed['text']
assert renamed['edits'] == [{'range': {'start': 25, 'end': 27}, 'text': '%count'},
                           {'range': {'start': 53, 'end': 55}, 'text': '%count'}]
_, error = rename_query(sample, 25, '%v')
assert error is not None and 'ambiguous' in error
_, error = rename_query(sample, 25, '%v')
assert error is not None and 'ambiguous' in error
_, error = rename_query(sample, 25, 'count')
assert error is not None
_, error = rename_query(sample, 25, '%count %x')
assert error is not None
for invalid_name in ('', 'count', '@count', '^count', '%1bad', '%a %b', '%same' + 'x' * 1024):
    _, error = rename_query(sample, 25, invalid_name)
    assert error is not None, invalid_name
_, error = rename_query(sample, 25, '%x')
assert error is not None and 'identical' in error
_, error = rename_query(sample, sample.index('add'), '%renamed')
assert error is not None and 'not a declaration' in error
_, error = rename_query(sample, 0, '%count')
assert error is not None
_, error = rename_query('air 4.0;module @m{def @f(->i8 as ^r{', 25, '%new')
assert error is not None and 'valid syntax' in error
ambiguous = 'air 4.0;module @m{def @f(%x:i8)->i8 as ^r{let %x=add(%x,1:i8);<%x|^r>}}'
_, error = rename_query(ambiguous, ambiguous.index('%x'), '%new')
assert error is not None and 'ambiguous' in error
rename_air = ('air 4.0;module @m{def @f(%x:i8)->i8 as ^r{let %v=add(%x,1:i8);'
              'join ^k(%p:i8){<%p|^r>} in {jump ^k(%v);}}}')
for old_name, new_name in (('@f', '@g'), ('%x', '%arg'), ('%v', '%sum'),
                           ('^r', '^ret'), ('^k', '^loop'), ('%p', '%item')):
    renamed, error = rename_query(rename_air, rename_air.index(old_name), new_name)
    assert error is None and renamed['replacement'] == new_name and new_name in renamed['text']
rename_lair = ('lair 4.0;module @m{fn @f(%x:i8)->i8{^entry:jump ^exit(%x);'
               '^exit(%y:i8):ret %y;}}')
for old_name, new_name in (('@f', '@g'), ('^exit', '^done'), ('%x', '%arg'), ('%y', '%result')):
    renamed, error = rename_query(rename_lair, rename_lair.index(old_name), new_name)
    assert error is None and new_name in renamed['text']
_, error = rename_query(rename_lair, rename_lair.index('^entry'), '^start')
assert error is not None and 'no longer parses' in error
broken_rename, error = rename_query('air 4.0;module @m{def @f(->i8 as ^r{trap;}}', 20, '@g')
assert error is not None
# Reindent changes only leading whitespace and must keep every significant
# token and comment intact; a clean file is already a fixed point.
for path in Path('examples').glob('*.air'):
    data = path.read_bytes()
    out, error = reindent_query(data)
    assert error is None and out == data, path
for path in Path('../LAIR/examples').glob('*.lair'):
    data = path.read_bytes()
    out, error = reindent_query(data)
    assert error is None and out == data, path
messy = 'air 4.0;\r\nmodule @M {\r\n\tdef @f(%x: i8) -> i8 as ^r {\r\nlet %v = add(%x, 1:i8); // keep\r\n< %v | ^r >\r\n}\r\n}\r\n'
out, error = reindent_query(messy)
assert error is None
assert out == b'air 4.0;\r\nmodule @M {\r\n  def @f(%x: i8) -> i8 as ^r {\r\n    let %v = add(%x, 1:i8); // keep\r\n    < %v | ^r >\r\n  }\r\n}\r\n'
wide, error = reindent_query(messy, 4)
assert error is None and b'\r\n    def @f' in wide and b'\r\n        let %v' in wide
cont = 'air 4.0; module @m { def @f(%a: i8,\n%b: i8) -> i8 as ^r { < %a | ^r > } }'
out, error = reindent_query(cont)
assert error is None and b'def @f(%a: i8,\n    %b: i8)' in out
_, error = reindent_query('air 4.0; module @m {')
assert error is not None
_, error = reindent_query(messy, 99)
assert error is not None
# Token-level diff reconstructs the target exactly (including trivia and
# comments), is stable in both directions, and the three-way merge combines
# disjoint edits while reporting conflicting ones.
sum_bytes = Path('examples/sum.air').read_bytes()
rc, diff = diff_query(sum_bytes, sum_bytes)
assert rc == 0 and diff == {'limited': False, 'distance': 0, 'edits': []}
rng = random.Random(11)
for trial in range(400):
    edited = bytearray(sum_bytes)
    for _ in range(rng.randint(1, 5)):
        pos = rng.randint(0, len(edited))
        while pos < len(edited) and (edited[pos] & 0xC0) == 0x80:
            pos += 1
        choice = rng.random()
        if choice < 0.4:
            edited[pos:pos] = rng.choice([b' ', b'\n', b'// note\n', b'%tmp', b'1:i32'])
        elif choice < 0.7:
            end = min(len(edited), pos + rng.randint(1, 9))
            while end < len(edited) and (edited[end] & 0xC0) == 0x80:
                end += 1
            del edited[pos:end]
        else:
            end = min(len(edited), pos + rng.randint(0, 5))
            while end < len(edited) and (edited[end] & 0xC0) == 0x80:
                end += 1
            edited[pos:end] = b'  '
    target = bytes(edited)
    try:
        target.decode()
    except UnicodeDecodeError:
        continue
    rc, diff = diff_query(sum_bytes, target)
    assert rc == 0 and apply_edits(sum_bytes, diff['edits']) == target
    rc, back = diff_query(target, sum_bytes)
    assert rc == 0 and apply_edits(target, back['edits']) == sum_bytes
ours = sum_bytes.replace(b'1:i32', b'1:i32 ', 1)
theirs = sum_bytes.replace(b'0:i32);\n      if', b'0:i32); // k\n      if')
rc, merged = merge_query(sum_bytes, ours, theirs)
assert rc == 0 and merged['clean'] and b'1:i32 ' in merged['text'].encode()
assert b'// k' in merged['text'].encode()
conflict_a = sum_bytes.replace(b'0:i32', b'7:i32')
conflict_b = sum_bytes.replace(b'0:i32', b'8:i32')
rc, merged = merge_query(sum_bytes, conflict_a, conflict_b)
assert rc == 0 and not merged['clean'] and len(merged['conflicts']) == 2
rc, merged = merge_query(sum_bytes, ours, ours)
assert rc == 0 and merged['clean'] and merged['text'].encode() == ours
rc, error = diff_query(b'\xff', b'x')
assert rc != 0 and 'invalid UTF-8' in error
rc, error = merge_query(b'ok', b'\xff', b'ok')
assert rc != 0 and 'invalid UTF-8' in error
# Spacing normalization rewrites only spaces between tokens on the same line:
# comments, newlines, indentation and CRLF survive, and the result is a
# fixed point that still parses to the same significant tokens.
def space_query(source):
    data = source.encode()
    doc, out = c.c_void_p(), c.c_void_p()
    assert not lib.air4_doc_open(data, len(data), c.byref(doc))
    try:
        rc = lib.air4_doc_space(doc, c.byref(out))
        text = c.string_at(out) if out else b''
        return rc, (json.loads(text) if rc == 0 else text.decode())
    finally:
        lib.air4_free(out)
        lib.air4_doc_close(doc)

messy_source = 'air 4.0;module @m{def @f(%x:i8)->i8 as ^r{let %v   =   add( %x , 1:i8 ); // keep  two  spaces\r\n< %v|^r>   }}'
rc, spaced = space_query(messy_source)
assert rc == 0 and spaced['changed'] > 0
assert spaced['text'] == ('air 4.0; module @m { def @f(%x: i8) -> i8 as ^r { let %v = add(%x, 1:i8); '
                          '// keep  two  spaces\r\n<%v | ^r> }}'), repr(spaced['text'])
rc, again = space_query(spaced['text'])
assert rc == 0 and again['changed'] == 0 and again['text'] == spaced['text']
# A comment or newline between tokens leaves that gap alone.
rc, kept = space_query('air 4.0; module @m  // gap\n{ }')
assert rc == 0 and kept['text'] == 'air 4.0; module @m  // gap\n{}'
rc, invalid = space_query('air 4.0; module @m {')
assert rc != 0
for path in [*Path('examples').glob('*.air'), *Path('../LAIR/examples').glob('*.lair')]:
    data = path.read_text()
    rc, result = space_query(data)
    assert rc == 0 and result['changed'] == 0 and result['text'] == data, path.name
print('Pattern, summary, metrics, rename, reindent, space, semantic tokens, selection ranges, call graph, lint, diff and merge at the C boundary: PASS')
