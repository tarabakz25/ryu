#!/usr/bin/env python3
"""Record my-ime's candidate pools for the evaluation sets.

Runs my-ime's converter with ORIGINAL_IME_DUMP and joins each dumped reading
with its expected answer. Sets:
  dev, validation  public-article homophones split by author
                   (my-ime scripts/evaluate-mood-dev.py items(); tune on dev only)
  homophones64     tests/benchmark/beam-score-cases.jsonl (measure once, at the end),
                   through the Rust engine (examples/beam_candidates) as my-ime measures
                   it: mixed romaji/English input is split into Japanese spans there.
  --source FILE    cases from python/make_cases.py (corpus paragraphs), recorded
                   by --jobs converters in parallel; written to data/cases/<FILE stem
                   without -source>.jsonl.
Each case holds its spans (one per converter reading) and, for split input, the
layout that joins span texts with literal English.
Output: data/cases/<set>.jsonl, the format `ryu eval` reads.
"""
import argparse
import importlib.util
import json
import os
import pathlib
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

ROOT = pathlib.Path(__file__).resolve().parents[1]
MY_IME = pathlib.Path(os.environ.get('MY_IME', ROOT.parent / 'my-ime'))


def article_items(split, limit):
    spec = importlib.util.spec_from_file_location('evaluate_mood_dev', MY_IME / 'scripts/evaluate-mood-dev.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    for index, (kind, reading, expected, left, right) in enumerate(module.items(split, limit)):
        yield {'id': f'{split}-{index:05d}', 'set': split, 'kind': kind, 'reading': reading,
               'expected': [expected], 'left': left, 'right': right}


def homophone_items():
    for line in (MY_IME / 'tests/benchmark/beam-score-cases.jsonl').open():
        case = json.loads(line)
        yield {'id': case['id'], 'set': 'homophones64', 'kind': case['category'], 'reading': case['input'],
               'expected': case['expected'], 'left': case['left'], 'right': case['right']}


SPAN_FIELDS = ('ordinary', 'pool', 'slots', 'mood', 'final')


def span(row):
    return {'id': row['id'], 'reading': row['reading'], 'left': row['left'], 'right': row['right'],
            **{k: row[k] for k in SPAN_FIELDS}}


def compose(layout, spans, field):
    """Whole text from each span's first candidate in `field`."""
    if not layout:
        return spans[0][field][0] if spans and spans[0][field] else None
    by_id = {s['id']: s for s in spans}
    parts = []
    for item in layout['items']:
        if 'id' in item:
            values = by_id.get(item['id'], {}).get(field) or []
            if not values:
                return None
            parts.append(values[0])
        else:
            parts.append(item['text'])
    return ''.join(parts)


def record_engine(cases, root):
    """One beam_candidates run; session id = 1 + line index."""
    binary = MY_IME / 'target/release/examples/beam_candidates'
    with tempfile.TemporaryDirectory(prefix='ryu-dump-') as directory:
        dump = pathlib.Path(directory) / 'dump.jsonl'
        environment = dict(os.environ, ORIGINAL_IME_DUMP=str(dump), ORIGINAL_IME_DATA_DIR=directory,
                           ORIGINAL_IME_CONVERTER=str(MY_IME / 'converter/.build/release/original-ime-converter'))
        source = MY_IME / 'tests/benchmark/beam-score-cases.jsonl'
        result = subprocess.run([str(binary)], input=source.read_text(), env=environment, text=True,
                                capture_output=True, cwd=MY_IME)
        if result.returncode != 0:
            raise SystemExit(result.stderr[-2000:])
        engine = {json.loads(line)['id']: json.loads(line) for line in result.stdout.splitlines()}
        sessions = {}
        for line in dump.open():
            row = json.loads(line)
            sessions.setdefault(row['session_id'], []).append(row)
    out = []
    for index, case in enumerate(cases):
        rows = sessions.get(index + 1, [])
        if not rows:
            raise SystemExit(f"no dump for {case['id']}")
        # Only the final request of the session (one per case in beam_candidates).
        last = max(r['revision'] for r in rows)
        rows = [r for r in rows if r['revision'] == last]
        out.append({**case, 'engine': engine[case['id']]['baseline'], 'layout': rows[0].get('layout'),
                    'spans': [span(r) for r in rows]})
    return out


def record(converter, cases):
    with tempfile.TemporaryDirectory(prefix='ryu-dump-') as directory:
        dump = pathlib.Path(directory) / 'dump.jsonl'
        environment = dict(os.environ, ORIGINAL_IME_DUMP=str(dump))
        with subprocess.Popen([str(converter)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, text=True, env=environment) as helper:
            for index, case in enumerate(cases):
                payload = {'session_id': 1, 'revision': index, 'context_enabled': True, 'readings': [
                    {'id': 'x', 'reading': case['reading'], 'context': {'left': case['left'], 'right': case['right']}}]}
                helper.stdin.write(json.dumps(payload, ensure_ascii=False) + '\n')
                helper.stdin.flush()
                response = json.loads(helper.stdout.readline())
                if response.get('error'):
                    raise SystemExit(f"converter error on {case['id']}: {response['error']}")
            helper.stdin.close()
        dumped = {}
        for line in dump.open():
            row = json.loads(line)
            dumped[row['revision']] = row
    out = []
    for index, case in enumerate(cases):
        row = dumped.get(index)
        if row is None:
            raise SystemExit(f"no dump for {case['id']}")
        assert row['request_reading'] == case['reading'], (row['request_reading'], case['reading'])
        out.append({**case, 'layout': None, 'spans': [span(row)]})
    return out


def record_parallel(converter, cases, jobs):
    """record() on `jobs` converter processes; output keeps the input order."""
    size = -(-len(cases) // jobs)
    chunks = [cases[i:i + size] for i in range(0, len(cases), size)]
    with ThreadPoolExecutor(len(chunks)) as pool:
        return [row for rows in pool.map(lambda chunk: record(converter, chunk), chunks) for row in rows]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--converter', type=pathlib.Path,
                        default=MY_IME / 'converter/.build/release/original-ime-converter')
    parser.add_argument('--limit', type=int, default=2000)
    parser.add_argument('--sets', nargs='+', default=['dev', 'validation', 'homophones64'])
    parser.add_argument('--out', type=pathlib.Path, default=ROOT / 'data/cases')
    parser.add_argument('--source', type=pathlib.Path, help='cases from make_cases.py instead of --sets')
    parser.add_argument('--jobs', type=int, default=max(1, (os.cpu_count() or 2) // 2))
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    if args.source:
        args.sets = [args.source.stem.removesuffix('-source')]
    for name in args.sets:
        if args.source:
            rows = record_parallel(args.converter, [json.loads(line) for line in args.source.open()], args.jobs)
        elif name == 'homophones64':
            rows = record_engine(list(homophone_items()), args.out)
        else:
            rows = record(args.converter, list(article_items(name, args.limit)))
        path = args.out / f'{name}.jsonl'
        with path.open('w') as stream:
            for row in rows:
                stream.write(json.dumps(row, ensure_ascii=False) + '\n')
        score = {field: sum(compose(r['layout'], r['spans'], field) in r['expected'] for r in rows)
                 for field in ('ordinary', 'mood', 'final')}
        engine = sum(r.get('engine') in r['expected'] for r in rows if 'engine' in r)
        agree = sum(compose(r['layout'], r['spans'], 'final') == r['engine'] for r in rows if 'engine' in r)
        print(f'{name}: {len(rows)} cases; {score}; engine {engine} (final composition agrees on {agree}) '
              f'-> {path}', file=sys.stderr)


if __name__ == '__main__':
    main()
