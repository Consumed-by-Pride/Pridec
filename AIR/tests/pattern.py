"""Structural matching and checked source rewrites."""
import json
from pathlib import Path
import subprocess


def call(*args, source=None, status=0):
    p = subprocess.run(['build/air4', *map(str, args)], input=source,
                       capture_output=True, timeout=5)
    assert p.returncode == status, (args, p.stderr)
    if status:
        assert not p.stdout and p.stderr
        return p.stderr.decode()
    return p.stdout


def match(path, production, pattern):
    return json.loads(call('match', path, production, pattern))


def rewritten(path, production, pattern, replacement):
    return call('rewrite', path, production, pattern, replacement).decode()


tick = Path('examples/tick.air')
text = tick.read_text()
found = match(tick, 'air.operation', '$op[op]($x,$n[number]:$t[type])')
assert not found['limited'] and found['matches']
for m in found['matches']:
    assert set(m['captures']) == {'op', 'x', 'n', 't'}
    for cap in m['captures'].values():
        r = cap['range']
        assert 0 <= r['start'] < r['end'] <= len(text.encode())
        assert cap['kind'] in {'op', 'value', 'number', 'type'}
    op = text.encode()[m['captures']['op']['range']['start']:]
    assert op.startswith(b'eq') or op.startswith(b'add')
assert {m['captures']['op']['range']['start'] for m in found['matches']} == {84, 169}

# A repeated capture compares tokens, not scope: either spelling match.
again = match(tick, 'air.binding', 'let $x[local] = add($x, $n[number]:i8);')
assert not again['matches']  # tick's operand is %x, not the %next it binds
pair = b'air 4.0; module @m {def @f(%a:i8)->i8 as ^r {let %x = add(%x, 1:i8); let %y = mul(%y, 2:i8); trap;}}'
pair_result = json.loads(call('match', '-', 'air.binding', 'let $x[local] = $op[op]($x, $n[number]:i8);', source=pair))
assert len(pair_result['matches']) == 2
assert pair_result['matches'][0]['range']['start'] == pair.index(b'let %x')
assert pair_result['matches'][1]['range']['start'] == pair.index(b'let %y')
only_add = json.loads(call('match', '-', 'air.binding', 'let $x[local] = add($x, $n[number]:i8);', source=pair))
assert [m['range']['start'] for m in only_add['matches']] == [pair.index(b'let %x')]
operation_captures = json.loads(call(
    'match', '-', 'air.binding', 'let $result[local] = $tree[operation];', source=pair))
assert len(operation_captures['matches']) == 2
# Search is bounded by an explicit match cap, even on a repetitive but valid
# document; truncation is reported rather than silently returned as complete.
many = ('air 4.0;module @m{def @f(%x:i8)->i8 as ^r{' +
        ''.join(f'let %v{i}=add(%x,1:i8);' for i in range(4100)) + '<%x|^r>}}').encode()
capped = json.loads(call('match', '-', 'air.binding', 'let $r[local]=add(%x,1:i8);', source=many))
assert capped['limited'] and len(capped['matches']) == 4096
# A substitution at the same location as an existing comment and an
# overlapping match both require failing before editing.
assert call('rewrite', '-', 'air.binding', 'let $x[local] = add($x, $n[number]:i8);', 'let $x = add($x, 2:i8);',
            source=pair).count(b'add(%x, 2:i8)') == 1

# A whole-body pattern matches the body production itself. Parameters
# cannot stand in for a complete condition value.
ifbody = b'air 4.0; module @m {def @f(%cond:i1)->i8 as ^r {if %cond {<7:i8|^r>} else {trap;}}}'
outer = json.loads(call('match', '-', 'air.body', '{if $c $yes[body] else $no[body]}', source=ifbody))
assert len(outer['matches']) == 1
caps = outer['matches'][0]['captures']
assert ifbody[caps['yes']['range']['start']:].startswith(b'{<7:i8|^r>}')
assert ifbody[caps['no']['range']['start']:].startswith(b'{trap;}')
assert call('match', '-', 'air.body', '{if $a[body] $yes[body] else $no[body]}', source=ifbody, status=1)

# Captures retain trivia inside their range. A whole-body capture can be
# duplicated verbatim into a selected rewrite location.
comment = b'air 4.0; module @m {def @f()->i8 as ^r {if 1:i1 { // inside\n <7:i8 | ^r > } else { trap; }}}'
body = json.loads(call('match', '-', 'air.body', '{if $c $a[body] else $b[body]}', source=comment))['matches'][0]
a = comment[body['captures']['a']['range']['start']:body['captures']['a']['range']['end']]
assert a == b'{ // inside\n <7:i8 | ^r > }'
swapped = call('rewrite', '-', 'air.body', '{if $c $a[body] else $b[body]}',
                        '{if $c $b else $a}', source=comment)
assert b'// inside' in swapped and swapped.count(b'<7:i8 | ^r >') == 1

jump = match('examples/sum.air', 'air.cut', '< $v[value] | $k[dest] >')
if not jump['matches']:
    jump = match('examples/sum.air', 'air.cut', '⟨$v[value]|$k[dest]⟩')
assert jump['matches']
assert rewritten(tick, 'air.operation', 'add($x,1:i8)', 'mul($x,1:i8)').count('mul(') == 1
# Comment form is ignored lexically; the matched operation includes %x.
comment_form = json.loads(call('match', tick, 'air.operation', 'add($x,$n[number]:$t[type]) // c'))
assert [m['range'] for m in comment_form['matches']] == [m['range'] for m in found['matches'] if tick.read_text().encode()[m['captures']['op']['range']['start']:].startswith(b'add')]

lair = Path('../LAIR/examples/sum.lair')
latext = lair.read_text()
instructions = match(lair, 'lair.instr', '$op[op] $x,$y : $t[type]')
assert instructions['matches'], latext
for m in instructions['matches']:
    r = m['range']
    assert latext.encode()[r['start']:r['start']+3] in {b'add', b'eq ', b'sub'}
binding = match(lair, 'lair.binding', '$r[local] = $op[op] $x,$y : $t[type];')
assert len(binding['matches']) == 3

param = json.loads(call('match', '-', 'air.function',
                        'def $f[global] $p[params] -> $t[type] as $k[dest] $b[body]', source=comment))
assert param['matches'] and param['matches'][0]['captures']['p']['range']
edge_source = b'lair 4.0;module @m{fn @f(%x:i1)->i8{^entry: br %x, ^k(1), ^k(0); ^k(%v:i8): ret %v;}}'
edges = json.loads(call('match', '-', 'lair.edge', '$k[dest]$a[args]', source=edge_source))
assert len(edges['matches']) == 2
whole_edges = json.loads(call('match', '-', 'lair.edge', '$whole[edge]', source=edge_source))
assert len(whole_edges['matches']) == 2
assert all(item['captures']['whole']['kind'] == 'edge' for item in whole_edges['matches'])
sig = json.loads(call('match', '-', 'air.arguments', '$a[args]', source=b'air 4.0;module @m{def @f(%x:i8)->i8 as ^r{let %v=call @f(1:i8);trap;}}'))
assert len(sig['matches']) == 1 and sig['matches'][0]['captures']['a']['range'] == sig['matches'][0]['range']
empty = json.loads(call('match', '-', 'air.operation', 'add($x,0:i8)', source=b'air 4.0;module @m{}'))
assert empty == {'limited': False, 'matches': []}
assert call('rewrite', '-', 'air.operation', 'add($x,0:i8)', 'sub($x,0:i8)',
            source=b'air 4.0;module @m{}', status=1)

# Invalid templates and incomplete documents are request errors, not matches.
def bad(source, prod, pat, repl=None):
    args = ['rewrite', '-', prod, pat, repl] if repl is not None else ['match', '-', prod, pat]
    message = call(*args, source=source, status=1)
    assert message

bad(b'air 4.0;module @m{', 'air.operation', 'add($x,$x)')
bad(comment, 'air.nothing', '$x')
bad(comment, 'air.body', '{trap;}?')
bad(comment, 'air.binding', 'let $x[local] = add($x[global], 0:i8);')
bad(comment, 'air.binding', 'let $x[local]tail = add(0:i8, 0:i8);')
bad(Path('../LAIR/examples/guard.lair').read_bytes(), 'lair.cfg', '{$b[body]}')
too_many_captures = '(' + ','.join(f'$v{i}' for i in range(129)) + ')'
bad(comment, 'air.arguments', too_many_captures)
bad(comment, 'air.operation', 'add($x,0:i8)', 'call @g()')  # wrong language for def
assert call('match', tick, 'lair.instr', '$op[op] $x,$y : $t[type]', status=1)
bad(comment, 'air.operation', 'add($x,0:i8)', '$x')
bad(comment, 'air.operation', 'add($x,0:i8)', 'add($x)')
bad(comment, 'air.operation', 'add($x,0:i8)', 'add($y,0:i8)')
bad(comment, 'air.operation', 'add($x,0:i8)', 'add(0:i8,0:i8)')
bad(comment, 'air.operation', 'add($x,0:i8)', 'add($x,$x[i8])')
bad(comment, 'air.body', 'if $c $a[body] else $b', 'trap;')
bad(comment, 'air.operation', 'add($x,$x)', 'add($x, 0:i8) // added')
bad(comment, 'air.body', '{if $c $a[body] else $b[body]}', '{trap;}')  # drops a comment
bad(comment, 'air.operation', '$')
bad(comment, 'air.operation', '$x[local')
bad(comment, 'air.operation', '$x[unknown]')
bad(comment, 'air.operation', 'x' * 65537)
lit = b'air 4.0;module @m{def @f()->i8 as ^r{if 1:i1 {trap;} else {trap;}}}'
assert call('rewrite', '-', 'air.body', '{trap;}', '{ trap; }', source=lit).count(b'{ trap; }') == 2
bad(comment, 'air.body', '{$x[body]}', 'trap;}} extra')
bad(comment, 'air.body', '{$x[body]}', 'trap;')
assert match(lair, 'lair.instr', 'add $x,$y : i32')['matches']
assert call('match', tick, 'air.operation', 'ret $x: $t[type]', status=1)
cut = b'air 4.0;module @m{def @f()->i8 as ^r{< 1:i8 | ^r >}}'
assert b'<1:i8|^r >' in call('rewrite', '-', 'air.cut', '⟨$v[value]|$k[dest]⟩', '<$v|$k >', source=cut)
bad(cut, 'air.cut', '⟨$v[value]|$k[dest]⟩', '< $v | $k')
bad(cut, 'air.cut', '$v[value]', '$v')
# Matching a fragment pattern works too. Nested roots overlap and cannot be
# rewritten as two independent edits.
nested = b'air 4.0;module @m{def @f()->i8 as ^r {if 1:i1 {trap;} else {trap;}}}'
bodies = json.loads(call('match', '-', 'air.body', '$x[body]', source=nested))
assert [m['range']['start'] for m in bodies['matches']] == sorted(m['range']['start'] for m in bodies['matches'])
assert len(bodies['matches']) == 3  # outer plus both children
bad(nested, 'air.body', '{$x[body]}', '{trap;}')
nested_replacement = call('rewrite', '-', 'air.cut', '⟨$v[value]|$k[dest]⟩', '< $v | $k >',
                          source=b'air 4.0;module @m{def @f()->i8 as ^r {< 7:i8 | ^r >}}')
assert b'< 7:i8 | ^r >' in nested_replacement
# Checks reject a configuration where the replacement comment would swallow
# the following delimiter, even though the isolated increment parses.
no_comment = b'air 4.0;module @m{def @f()->i8 as ^r {let %x = add(1:i8,1:i8); trap;}}'
assert call('rewrite', '-', 'air.operation', 'add($x,$y)', '$x // prefix', source=no_comment, status=1)
assert call('rewrite', '-', 'air.operation', 'add($x,$y)', '$x\n', source=no_comment, status=1)
assert call('rewrite', '-', 'air.operation', 'add($x,$y)', '$y', source=comment, status=1)
print('Structural matching and checked rewrites: PASS')
