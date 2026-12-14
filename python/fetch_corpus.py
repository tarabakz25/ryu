#!/usr/bin/env python3
"""Download Japanese Wikipedia / FineWeb2 and write normalised paragraph shards.

Each output line is one paragraph after NFKC + lowercase (the same folding as
MoodTokenizer and ryu-core); documents are separated by an empty line. Output:
data/corpus/<source>/<shard>.txt.zst. One parquet file is downloaded at a time
and deleted after conversion, so disk use stays near the compressed output.

Evaluation text must not leak into the counts: FineWeb2 documents from the
benchmark's sites are dropped, and any document sharing a 25+ character passage
with my-ime's benchmark texts is dropped (13-gram hits, document stride 13).
"""
import argparse
import json
import multiprocessing
import os
import pathlib
import re
import shutil
import sys
import unicodedata
from urllib.parse import urlparse

import pyarrow.parquet as pq
import zstandard
from huggingface_hub import HfApi, hf_hub_download

ROOT = pathlib.Path(__file__).resolve().parents[1]
MY_IME = pathlib.Path(os.environ.get('MY_IME', ROOT.parent / 'my-ime'))
SOURCES = {
    'wiki': ('wikimedia/wikipedia', '20231101.ja/'),
    'fw2': ('HuggingFaceFW/fineweb-2', 'data/jpn_Jpan/train/'),
    # FineWeb2 Edu Japanese, short documents with web noise removed (ODC-By).
    'fw2edu': ('hotchpotch/fineweb-2-edu-japanese', 'small_tokens_cleaned/train-'),
}
# The dataset card: rows 0-9999 and 10000-19999 of small_tokens(_cleaned) are
# the same documents, so the first 10,000 are skipped.
SKIP_ROWS = {'small_tokens_cleaned/train-00000-': 10000}
BLOCKED_HOSTS = ('note.com', 'note.mu', 'qiita.com', 'zenn.dev')
N = 13
SPACE = re.compile(r'[ \t　]+')

_benchmark = None


def normalize(text):
    return unicodedata.normalize('NFKC', text).lower()


def benchmark_texts():
    """Every text the evaluation scores against, folded like the corpus."""
    bench = MY_IME / 'tests/benchmark'
    texts = []
    for line in (bench / 'articles.jsonl').open():
        article = json.loads(line)
        texts.extend(p['text'] for p in article['paragraphs'])
    for line in (bench / 'beam-score-cases.jsonl').open():
        case = json.loads(line)
        for expected in case['expected']:
            texts.append(case['left'] + expected + case['right'])
    for line in (bench / 'cases.jsonl').open():
        case = json.loads(line)
        committed = case.get('expected', {}).get('committed')
        if committed and len(committed) >= N:
            texts.append(committed)
    return texts


def build_ngrams():
    grams = set()
    for text in benchmark_texts():
        text = SPACE.sub(' ', normalize(text))
        for i in range(len(text) - N + 1):
            grams.add(text[i:i + N])
    return grams


def init_worker(grams):
    global _benchmark
    _benchmark = grams


def contaminated(text):
    for i in range(0, len(text) - N + 1, N):
        if text[i:i + N] in _benchmark:
            return True
    return False


def paragraphs(text):
    for line in text.split('\n'):
        line = SPACE.sub(' ', normalize(line)).strip()
        if len(line) >= 8:
            yield line


def convert(job):
    """Convert one parquet file into one zstd shard; returns statistics."""
    source, repo, remote, output, cache, budget = job
    stats = {'file': remote, 'documents': 0, 'kept': 0, 'blocked_host': 0, 'contaminated': 0, 'bytes': 0}
    if output.exists():
        stats['skipped'] = True
        return stats
    local = hf_hub_download(repo, remote, repo_type='dataset', cache_dir=cache)
    partial = output.with_suffix('.partial')
    with partial.open('wb') as raw, zstandard.ZstdCompressor(level=3, threads=0).stream_writer(raw) as out:
        parquet = pq.ParquetFile(local)
        columns = ['text', 'url'] if 'url' in parquet.schema_arrow.names else ['text']
        skip = next((n for prefix, n in SKIP_ROWS.items() if remote.startswith(prefix)), 0)
        for batch in parquet.iter_batches(batch_size=2048, columns=columns):
            if skip >= batch.num_rows:
                skip -= batch.num_rows
                continue
            if skip:
                batch = batch.slice(skip)
                skip = 0
            if budget is not None and stats['bytes'] >= budget:
                stats['truncated'] = True
                break
            rows = batch.to_pydict()
            for index, text in enumerate(rows['text']):
                stats['documents'] += 1
                if 'url' in rows:
                    host = (urlparse(rows['url'][index] or '').hostname or '').lower()
                    if any(host == b or host.endswith('.' + b) for b in BLOCKED_HOSTS):
                        stats['blocked_host'] += 1
                        continue
                lines = list(paragraphs(text or ''))
                if not lines:
                    continue
                if any(contaminated(line) for line in lines):
                    stats['contaminated'] += 1
                    continue
                data = ('\n'.join(lines) + '\n\n').encode()
                out.write(data)
                stats['kept'] += 1
                stats['bytes'] += len(data)
    partial.rename(output)
    # The blob behind the symlink is the large file; remove both.
    real = pathlib.Path(local).resolve()
    pathlib.Path(local).unlink(missing_ok=True)
    real.unlink(missing_ok=True)
    return stats


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', choices=sorted(SOURCES))
    parser.add_argument('--out', type=pathlib.Path, default=ROOT / 'data/corpus')
    parser.add_argument('--max-gb', type=float, default=None, help='stop after this much kept text (uncompressed)')
    parser.add_argument('--limit-files', type=int, default=None)
    parser.add_argument('--jobs', type=int, default=4)
    args = parser.parse_args()

    repo, prefix = SOURCES[args.source]
    files = sorted(f for f in HfApi().list_repo_files(repo, repo_type='dataset')
                   if f.startswith(prefix) and f.endswith('.parquet'))
    if args.limit_files:
        files = files[:args.limit_files]
    target = args.out / args.source
    target.mkdir(parents=True, exist_ok=True)
    cache = ROOT / 'data/hf-cache'
    log = target / 'stats.jsonl'
    grams = build_ngrams()
    print(f'{len(files)} files; {len(grams)} benchmark {N}-grams', file=sys.stderr)

    kept = sum(json.loads(line).get('bytes', 0) for line in log.open()) if log.exists() else 0

    def report(stats):
        nonlocal_kept[0] += stats['bytes'] if not stats.get('skipped') else 0
        if not stats.get('skipped'):
            with log.open('a') as stream:
                stream.write(json.dumps(stats) + '\n')
        print(f"{stats['file']}: kept {stats['kept']}/{stats['documents']} "
              f"(host {stats['blocked_host']}, contaminated {stats['contaminated']}); "
              f'total {nonlocal_kept[0] / 1e9:.2f} GB', file=sys.stderr, flush=True)

    nonlocal_kept = [kept]
    jobs = [(args.source, repo, f, target / (pathlib.Path(f).stem + '.txt.zst'), str(cache)) for f in files]
    if args.max_gb:
        # Shards hold 10+ GB of text: convert one at a time and stop inside the
        # shard that reaches the budget.
        init_worker(grams)
        for job in jobs:
            remaining = args.max_gb * 1e9 - nonlocal_kept[0]
            if remaining <= 0:
                break
            report(convert((*job, remaining)))
    else:
        with multiprocessing.Pool(args.jobs, initializer=init_worker, initargs=(grams,)) as pool:
            for stats in pool.imap(convert, [(*job, None) for job in jobs]):
                report(stats)
    for partial in target.glob('*.partial'):
        partial.unlink()
    shutil.rmtree(cache, ignore_errors=True)


if __name__ == '__main__':
    main()
