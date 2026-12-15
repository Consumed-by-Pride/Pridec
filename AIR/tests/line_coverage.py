"""Merge GCC gcov line counts by source location, not by template instantiation."""
from collections import Counter
import gzip
import json
from pathlib import Path
import subprocess

sources = sorted(Path('src/syntax').glob('*.cpp'))
subprocess.run(['gcov', '--json-format', '-o', 'build/syntax', *sources],
               stdout=subprocess.DEVNULL, check=True)
source_reports = Path('source-reports')
source_reports.mkdir(exist_ok=True)
for unit in sources:
    generated = Path(unit.stem + '.gcov.json.gz')
    generated.replace(source_reports / generated.name)
# Header-only syntax helpers are also instantiated in the C++ tests, not just
# in src/syntax/*.cpp. Merge those counters by source location too.
test_units = [
    ('tests/syntax.cpp', 'build/syntax-test-syntax'),
    ('tests/incremental.cpp', 'build/incremental-incremental'),
    ('tests/stream.cpp', 'build/stream-stream'),
    ('tests/behavior.cpp', 'build/behavior-behavior'),
    ('tests/optimize.cpp', 'build/optimize-optimize'),
    ('tests/facts.cpp', 'build/facts-facts'),
]
test_reports = Path('test-reports')
test_reports.mkdir(exist_ok=True)
for source, obj in test_units:
    subprocess.run(['gcov', '--json-format', '-o', obj, source],
                   stdout=subprocess.DEVNULL, check=True)
    generated = Path(Path(source).stem + '.gcov.json.gz')
    generated.replace(test_reports / f'{Path(obj).name}.gcov.json.gz')
counts = Counter()
reports = [*source_reports.glob('*.gcov.json.gz'), *test_reports.glob('*.gcov.json.gz')]
for report in reports:
    with gzip.open(report) as stream:
        for file in json.load(stream)['files']:
            path = Path(file['file'])
            if path.parent != Path('src/syntax'):
                continue
            for line in file['lines']:
                counts[path, line['line_number']] += line['count']
for path in sources:
    hits = [n for (file, _), n in counts.items() if file == path]
    if not any(hits):
        raise SystemExit(f'No lines exercised in {path}')
    print(f'{path.name:22} {sum(n > 0 for n in hits):4}/{len(hits)}')
hits = sum(n > 0 for n in counts.values())
print(f'src/syntax including headers: {hits}/{len(counts)} executable lines ({hits/len(counts):.2%})')
