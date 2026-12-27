"""Public clients: syntax fragments, completion, explanations and repair."""
import json
from pathlib import Path
import subprocess


def query(action, source, *args, status=0):
    payload = source if isinstance(source, bytes) else source.encode()
    p = subprocess.run(['build/air4', action, '-', *map(str, args)], input=payload,
                       capture_output=True, timeout=5)
    assert p.returncode == status, (action, source[:100], args, p.stderr)
    if status:
        assert not p.stdout and p.stderr
        return
    return json.loads(p.stdout)


fragments = {
    'air.function': 'pub def @f(%x:i8)->i8 as ^r {<%x|^r>}',
    'air.body': '{if 1:i1 {trap;} else {jump ^k();}}',
    'air.cut': '⟨0:i8|^r>',
    'air.type': 'i64',
    'air.value': '3:i16',
    'air.arguments': '(1:i8,%p)',
    'air.parameters': '(%a:i32)',
    'air.binding': 'let %v = add(%a,1:i8);',
    'air.operation': 'call @g(%a)',
    'lair.function': 'fn @f()->i8 {^entry: ret 7;}',
    'lair.cfg': '{^entry: trap;}',
    'lair.entry': '^entry: trap;',
    'lair.block': '^a(%x:i8): ret %x;',
    'lair.edge': '^a(0)',
    'lair.type': 'i1',
    'lair.arg': '0',
    'lair.arguments': '(1,2)',
    'lair.parameters': '(%x:i1,%v:i64)',
    'lair.instr': 'ult %a, 1 : i32',
    'lair.binding': '%x = call @g() : i32;',
    'lair.term': 'br %x, ^a(1), ^a(2);',
}
for production, fragment in fragments.items():
    text = '// kept\r\n' + fragment + ' // trailing'
    doc = query('fragment', text, production)
    assert doc['syntaxValid'] and doc['nodes'][0]['kind'] == 'fragment', (production, doc)
    assert ''.join(t['text'] for t in doc['tokens']) == text
    assert not query('fragment', fragment + ' ? extra', production)['syntaxValid']
    assert not query('fragment', fragment + ' extra', production)['syntaxValid']
    assert not query('fragment', '', production)['syntaxValid']
for name, text in [('air.value','7'), ('lair.arg','7:i8'), ('air.binding','%v=call @g();'),
                   ('lair.entry','^b: trap;'), ('air.operation','mul 1,2 : i8')]:
    assert not query('fragment', text, name)['syntaxValid']
query('fragment','', 'not-a-production',status=1)


def request(source):
    left, sep, right = source.partition('~')
    assert sep
    return query('complete', left+right, len(left.encode()))


def words(source):
    return [item['text'] for item in request(source)['items']]


assert set(words('~')) == {'air', 'lair'}
assert request('air~')['items'][0]['insert'] == ' 4.0'
assert request('air 4.0; module @m{}~')['canEnd']
valid_prefix_with_bad_suffix = b'air 4.0; module @m{} \xff'
assert query('complete', valid_prefix_with_bad_suffix,
             valid_prefix_with_bad_suffix.index(b'\xff'))['canEnd']
bad_comment = b'air 4.0; module @m{} //\xff'
comment_completion = query('complete', bad_comment, len(bad_comment))
assert comment_completion['comment'] and not comment_completion['canEnd']
assert not words('air 4.0; // no keywords~')
assert 'blockedAt' in request('air 4.00; module @m {~')
assert words('lair 4.0; module @m {fn @f()->i8 {~') == ['^entry']
head = 'air 4.0; module @m {def @f(%arg:i8)->i8 as ^r {'
assert words(head+'let %x = ad~') == ['add', 'addr']
assert words(head+'let %x = add(%a~') == ['%arg']
assert set(words(head+'<~|^r>} }')) == {'%arg','0','1','1.5'}
assert request(head+'<~|^r>} }')['items'][0]['suffix'] == 'complete'
assert request(head+'<~|^r>} }')['items'][1]['suffix'] == 'conflict'
assert words(head+'jump ~') == []
assert words(head+'<%arg|~') == ['^r']
assert words(head+'join ^k(%a:i8,%b:i8){trap;} in {<%arg|~}}}') == ['^r']
assert words(head+'join ^k(%a:i8){trap;} in {jump ~}}}') == ['^k']
assert '%a' not in words(head+'join ^k(%a:i8){trap;} in {<~|^r>}}}')
assert '%a' in words(head+'join ^k(%a:i8){<~|^r>} in {trap;}}}')
assert '%v' not in words(head+'if 0:i1 {let %v=call @f();trap;} else {<~|^r>}}}')
assert '%v' not in words(head+'let %v=add(~,1:i8);trap;}}')
call = head+'let %v=call @g(1:i8,~);trap;}def @g(%p:i8,%q:i16)->i32 as ^r {trap;}}'
sig = request(call)['signature']
assert sig['arity'] == 2 and sig['result']=='i32' and sig['parameters'][1]['active']
assert sig['parameters'][1]['type']=='i16'
incomplete_signature = (
    'air 4.0;module @m{def @target(%p)->i8 as ^r{<0:i8|^r>}'
    'def @caller()->i8 as ^r{let %v=call @target(~);<%v|^r>}}')
assert request(incomplete_signature)['signature'] is None
lhead = 'lair 4.0; module @m {fn @f(%a:i1)->i8 {^entry: '
assert words(lhead+'jump ~; ^target():trap;}}') == ['^target']
sig = request(lhead+'br %a,^k(0),^k(~);^k(%x:i8):ret %x;}}')['signature']
assert sig['name']=='^k' and sig['parameters'][0]['type']=='i8'
assert request(head+'let %x = call @absent(~')['signature'] is None
query('lookup','',1,status=1)
query('complete','',-1,status=2)

for path in [*Path('examples').glob('*.air'), *Path('../LAIR/examples').glob('*.lair')]:
    text = path.read_bytes()
    outline = query('outline',text)
    assert outline['syntaxValid'] and not outline['names']['unresolved']
    assert outline['folds']
    tokens = query('tree',text)['tokens']
    for decl in outline['names']['declarations']:
        for use in decl['uses']:
            offset = tokens[use]['range']['start']['byte']
            result = query('lookup', text, offset)
            assert result['binding']['definition'] == decl['range']
            assert result['path'][-1]['kind'] == 'file'
    for i,t in enumerate(tokens):
        if t['kind'] in ['space','comment','newline']:
            continue
        result = query('explain',text,t['range']['start']['byte'])
        assert result['found']['index'] == i and not result['stoppedEarly']
        assert sum(c['selected'] for c in result['choices']) == 1
assert query('explain',head+'jump ^k(1:i8; more')['stoppedEarly']
assert query('outline','// a\n// b\nair 4.0;module @m{}')['folds'][0]['kind']=='comments'
assert query('outline',head+'let %arg=call @f();<%arg|^r>}}')['names']['unresolved']


def repairs(source):
    result = query('repair', source)
    assert result['attempts'] <= 48 and len(result['plans'])<=6
    for plan in result['plans']:
        data = source.encode()
        for edit in reversed(plan['edits']):
            r = edit['range']
            data = data[:r['start']] + edit['text'].encode() + data[r['end']:]
        assert not query('diagnostics',data), (source, plan)
    return [p['origin'] for p in result['plans']]


assert not repairs('')
assert not repairs('air 4.00; module @m {}')
assert not repairs('air 4.0; module @m {}')
assert repairs(head+'trpa;}}') == ['diagnostic']
assert 'close-prefix' in repairs(head+'trap')
assert 'batch' in repairs(head+'let %x=add(01:i8,1:i8);trpa;}}')
assert 'replace' in repairs(head+'let %x=mul(%arg;1:i8);trap;}}')
assert 'punctuation-search' in repairs(head+'let %x=add(%arg;1:i8);let %y=mul(%arg;1:i8);trap;}}')
assert not repairs(head+'if')
assert query('repair',head+'?'*80)['limited']
for bad, reason in [(b'\xc2a','continuation'), (b'\xf0\x80\x80\x80','overlong'),
                    (b'\xed\xa0\x80','surrogate'), (b'\xf5','U+10FFFF'),(b'\xe0','truncated')]:
    assert reason in query('diagnostics',bad)[0]['message']
assert 'U+202E' in query('diagnostics','\u202e')[0]['message']
assert 'transpose' in repairs(head+'let %v = call @f(%arg;)trap;}}')
assert 'transpose' in repairs(head+'let %v=call @f(%arg; // swapped across trivia\n)trap;}}')
assert 'close-prefix' in repairs(head+'<%arg | ^r // close before comment')
assert 'remove' in repairs('air 4.0;module @m {} ;')
assert 'insert' in repairs('air 4.0;module @m }')
repair_multi = ('air 4.0;\nmodule @Series {\n  pub def @sum(%n: i32) -> i32 as ^done {\n'
                '    join ^loop(%i: i32, %acc|: i32) {\n      let %stop = eq(%i, 0:i32);\n'
                '      if %stop {\n        ⟨%acc | ^done⟩\n      } else {\n'
                '        let %next = sub(%i, 1:i32;\n        let %total = add(%acc, %i);\n'
                '        jump ^loop(%next, %total);\n      }\n    } in {\n'
                '      jump ^loop(%n, 0:i32);\n    }\n:  \n')
assert len(repairs(repair_multi)) > 1
assert not repairs('not an AIR file')
assert not repairs(head+'let %z=add(01:i8,02:i8);let %a=mul(03:i8,04:i8);if')
assert words(head+'let %v = call ~') == ['@f']
right_edge_source = ('air 4.0;module @m{def @f(%foobar:i8)->i8 as ^r{'
                     'let %v=add(%foo,1:i8);<%v|^r>}}')
right_edge = request(right_edge_source.replace('%foo,', '%foo~,', 1))
assert right_edge['prefix'] == '%foo'
assert right_edge['replace'] == {'start': right_edge_source.index('%foo,'),
                                 'end': right_edge_source.index('%foo,') + len('%foo')}
assert [item['text'] for item in right_edge['items']] == ['%foobar']
binder_source = 'air 4.0;module @m{def @f(%arg:i8)->i8 as ^r{<%arg|^r>}}'
binder = request(binder_source.replace('%arg:', '%arg~:', 1))
colon = binder_source.index(':')
assert binder['prefix'] == '' and binder['replace'] == {'start': colon, 'end': colon}
assert all(item['text'] != '%arg' for item in binder['items'])
malformed_binding = ('air 4.0;module @m{def @f(%a:i8)->i8 as ^r{'
                     'let %y %x=add(%a,1:i8);<%y|^r>}}')
partial_binding = request(malformed_binding.replace('%x=', '%x~=', 1))
assert partial_binding['prefix'] == '%x'
assert partial_binding['replace'] == {'start': malformed_binding.index('%x='),
                                      'end': malformed_binding.index('%x=') + len('%x')}
assert not partial_binding['items'] and 'blockedAt' not in partial_binding
assert '<' in words(head+'~') and '>' in words(head+'<0:i8|^r~')
assert set(words(head+'<0:~')) == {'i1','i8','i16','i32','i64','ptr','f32','f64'}
assert words(head+'let %v = add(%a~rg,1:i8);trap;}}') == ['%arg']
assert not words('air 4.0; // text~ after')
params = ','.join(f'%v{i}:i1' for i in range(100))
assert request(f'air 4.0;module @m{{def @f({params})->i8 as ^r{{<~')['limited']
assert request('air 4.0;module @m {~' + 'def @f()->i8 as ^r{trap;}'*8 + '}')['items']
assert any(i['insert']=='pub ' for i in request('air 4.0; module @m {~def @f()->i8 as ^k{trap;}}')['items'])
assert request(head+'jump ^missing(~')['signature'] is None
assert request(head+'join ^k(%a:i8){trap;} in {jump ^k(~);}}}')['signature']['arity']==1
assert request(head+'let %v = add(%arg,~')['signature'] is None
assert query('lookup',head+'trap;}}',len(head)-1)['token']['match']
assert query('lookup',head+'<%missing|^r>}}',len(head)+1)['binding'] is None
assert query('explain','  air 4.0;module @m{}',0)['found']['index']==1
assert query('diagnostics','\ufeffair 4.0;module @m{}')[0]['code']=='L008'
for point in (0x61c,0x2000,0x200b,0x200c,0x200d,0x200e,0x200f,0x2028,0x2029,0x202f,0x2060,0x2066,0xfeff,0xfe00,0x1f310):
    assert f'U+{point:04X}' in query('diagnostics',' '+chr(point))[0]['message']
print('Fragments, prefix prediction, names, explanations and checked repairs: PASS')
