"""Black-box checks using an independent JSON decoder, not a second IR reader."""
import json
import subprocess
from pathlib import Path


def run(action, source, status=0):
    data = source.encode() if isinstance(source, str) else source
    p = subprocess.run(['build/air4', action, '-'], input=data, capture_output=True, timeout=5)
    assert p.returncode == status, (action, source[:160], p.stderr[:500])
    if status:
        assert p.stderr and not p.stdout
        return p.stderr
    assert not p.stderr
    if action in ('tokens', 'tree', 'diagnostics', 'recover'):
        return json.loads(p.stdout)
    return p.stdout


def tree(data):
    obj = run('tree', data)
    nodes, tokens = obj['nodes'], obj['tokens']
    assert nodes[0]['kind'] == 'file' and tokens[-1]['kind'] == 'eof'
    assert ''.join(t['text'] for t in tokens).encode() == data
    offset = 0
    for i, t in enumerate(tokens):
        assert t['range']['start']['byte'] == offset
        offset += len(t['text'].encode())
        assert t['range']['end']['byte'] == offset
        owner = nodes[t['owner']]
        assert owner['firstToken'] <= i < owner['endToken']
        if 'partner' in t:
            assert tokens[t['partner']]['partner'] == i
    for i, n in enumerate(nodes):
        assert n['range']['start'] == tokens[n['firstToken']]['range']['start']
        assert n['range']['end'] == tokens[n['endToken'] - 1]['range']['end']
        cursor = n['firstToken']
        for c in n['children']:
            child = nodes[c]
            assert child['parent'] == i and c > i and child['field']
            assert cursor <= child['firstToken'] < child['endToken'] <= n['endToken']
            cursor = child['endToken']
    return [(n['kind'], n.get('field'), n['children']) for n in nodes]


for path in [*Path('examples').glob('*.air'), *Path('../LAIR/examples').glob('*.lair')]:
    source = b'// \t"\\ \xf0\x9f\x8c\x8d\r\n' + path.read_bytes().replace(b'\n', b'\r') + b'// eof'
    assert tree(source) == tree(run('fmt', source))
    assert run('diagnostics', source) == []

sample = '// বাংলা\r\nair 4.0;\rmodule @a.b {def @if(%if:i8)->i8 as ^r{⟨%if|^r>}}'
tokens = run('tokens', sample)
assert tokens[2]['range']['start'] == {'byte': len('// বাংলা\r\n'.encode()), 'line': 2, 'column': 1}
assert next(t for t in tokens if t['text'] == 'module')['range']['start']['line'] == 3
assert next(t for t in tokens if t['text'] == '@a.b')['kind'] == 'global'
roles = [t['role'] for t in run('tree', sample)['tokens'] if t['text'] == '%if']
assert roles == ['parameter-name', 'value-use']
run('check', sample)
for seq in [b'\x80', b'\xc0\x80', b'\xed\xa0\x80', b'\xf4\x90\x80\x80', b'\xe2\x80', b'\0']:
    for prefix in [b'', b'air 4.0; module @a {} //']:
        run('tokens', prefix + seq, 1)
        assert run('diagnostics', prefix + seq)[0]['range']['start']['byte'] == len(prefix)
assert len(run('diagnostics', '?' * 10000)) == 33
assert b'\x1b' not in run('tree', '\x1b[31m', 1)

bad = '''air 4.0; module @A {
 def @f(%x i8,%y:i7,) -> i8 as ^k {
   let %n = adx(%x,%y);
   if 1:i1 { ret 0; } else { trpa; }
 }
 def @g() -> i7 as ^r { trap; }
}'''
errors = run('diagnostics', bad)
assert [e['code'] for e in errors] == ['P003','P015','P020','P033','P002','P052','P015']
assert errors[3]['fix']['text'] == 'add' and errors[5]['fix']['text'] == 'trap'
assert errors[4]['note']['range']['start']['byte'] == 0
for action in ('tree', 'fmt', 'check', 'lower'):
    run(action, bad, 1)

cfg = 'lair 4.0; module @m{fn @f()->i8{^entry:ret ; ^a():ret 1; ret 2; ^b():trap}}'
assert [e['code'] for e in run('diagnostics', cfg)] == ['P024','P046','P003']
air = 'air 4.0; module @m{def @f()->i8 as ^k{BODY}}'
for body in ['<%absent|^k>', '<256:i8|^k>', 'jump ^unknown();']:
    text = air.replace('BODY', body)
    run('tree', text)
    assert not run('diagnostics', text)
    run('check', text, 1)
for body in ['<3|^k>', 'let %y=add(1:i8,2:i8,3:i8);trap;', 'jump ^a(,);',
             'if 1:i1 {trap;}', 'trap;trap;', 'join ^a(){trap;} else {trap;}',
             'let %x=call @g(add(%x,%y));trap;', 'ret 0;', '<%x:i8|^r>']:
    run('tree', air.replace('BODY', body), 1)
for body in ['<1:i8|^k', '⟨2:i8|^k', 'trpa;', 'trap', '<01:i8|^k>', 'jump ^k;']:
    buf = air.replace('BODY', body).encode()
    fix = run('diagnostics', buf)[0]['fix']
    start, end = (fix['range'][side]['byte'] for side in ('start', 'end'))
    run('tree', buf[:start] + fix['text'].encode() + buf[end:])
print('Lossless JSON, locations, syntax/verification boundary and recovery: PASS')


def recover(data):
    if isinstance(data, str):
        data = data.encode()
    doc = run('recover', data)
    assert doc['diagnostics'] == run('diagnostics', data)
    assert doc['syntaxValid'] == (not doc['diagnostics'])
    owners = doc['diagnosticOwners']
    assert len(owners) == len(doc['diagnostics'])
    assert all(0 <= n < len(doc['nodes']) for n in owners)
    starts = [d['range']['start']['byte'] for d in doc['diagnostics']]
    assert starts == sorted(starts)
    result = bytearray()
    for t in doc['tokens']:
        assert len(result) == t['range']['start']['byte']
        if 'rawHex' in t:
            result.extend(bytes.fromhex(t['rawHex']))
        else:
            result.extend(t['text'].encode())
        assert len(result) == t['range']['end']['byte']
    assert result == data
    if doc['syntaxValid']:
        strict = run('tree', data)
        assert strict['nodes'] == doc['nodes'] and strict['tokens'] == doc['tokens']
    else:
        run('tree', data, 1)
    return doc


recover(sample)
recover(b'')
recover(b'// \xff\x00\xf0')
recover(b'air 4.0; module @a {} // \xef\xbf\xbd\xc1\x80\x00')
recover(b'air 4.0; module @a {def @f()->i8 as ^r { <\xff|^r> }}')
assert recover('air 3.1; module @wrong {}')['nodes'][-1]['kind'] == 'unparsed'
assert 'error' in [n['kind'] for n in recover(bad)['nodes']]
assert [n['kind'] for n in recover(cfg)['nodes']].count('lair.block') == 2
broken = 'air 4.0; module @M {def @f()->i8 as ^r {if 0:i1 {trap;} def @later()->i8 as ^r{trap;}}'
assert [n['kind'] for n in recover(broken)['nodes']].count('air.function') == 2
storm = recover(b'air 4.0; module @M {def @f()->i8 as ^r {traap;}}' + b'?\r\n'*100)
assert storm['diagnostics'][0]['code'] == 'P052'
assert len(storm['diagnostics']) == 33 and storm['diagnostics'][-1]['code'] == 'S099'
assert storm['tokens'][-1]['range']['start']['line'] == 101
print('Damaged-file trees, diagnostic order and exact byte recovery: PASS')
