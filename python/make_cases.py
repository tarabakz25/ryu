#!/usr/bin/env python3
"""Training cases for `ryu fit` from corpus paragraphs, shaped like the dev set.

The dev / validation cases come from my-ime scripts/evaluate-mood-dev.py
items(): fugashi + unidic-lite readings, a content word (word: ±60/40 chars of
context) or four tokens (phrase: left context only), the author's spelling as
the only answer. This script makes the same cases from corpus paragraphs
(data/corpus/<source>/*.txt.zst, one paragraph a line), so `ryu fit` can learn
from many more errors than dev holds. The corpus shards are already filtered
against every benchmark text (fetch_corpus.py), and the table was counted from
other sources (wiki, fw2), so these cases are held out from the counts.

Corpus text is NFKC + lowercase folded; answers with Latin letters therefore
rarely match the converter's spelling and drop out as unreachable.

Each paragraph gives at most --per-paragraph cases; a hash of the case puts
--check of them in set <name>-check, which fit never sees.
Output: JSONL in the input format of dump_cases.py --source.
"""
import argparse
import hashlib
import json
import multiprocessing
import pathlib
import re
import sys
import unicodedata

import zstandard

ROOT = pathlib.Path(__file__).resolve().parents[1]
HAN = re.compile('[一-鿿]')
KATAKANA = re.compile('[ァ-ヶ]')
KANA = re.compile('[ぁ-ゖー]+\\Z')

_tagger = None


def hiragana(value):
    return ''.join(chr(ord(char) - 0x60) if 'ァ' <= char <= 'ヶ' else char for char in value)


def bounded(text):
    """Match TextContext::bounded: newlines become spaces, other controls vanish."""
    return ''.join(' ' if ch in '\n\r\t' else ch for ch in text if ch in '\n\r\t' or unicodedata.category(ch) != 'Cc')


def tokens_of(text):
    """my-ime prepare-article-benchmark.py fetch(): lexical kana, unknown names are barriers."""
    global _tagger
    if _tagger is None:
        from fugashi import Tagger
        _tagger = Tagger()
    tokens = []
    for word in _tagger(text):
        if word.white_space:
            space = word.white_space
            tokens.append({'surface': space, 'reading': space if set(space) == {' '} else None, 'pos': '空白'})
        surface = word.surface
        kana = word.feature.kana
        reading = hiragana(kana) if kana and (HAN.search(surface) or KATAKANA.search(surface)) else surface
        if HAN.search(reading):
            reading = None
        tokens.append({'surface': surface, 'reading': reading, 'pos': word.feature.pos1})
    return tokens


def items(tokens):
    """evaluate-mood-dev.py items(), for one paragraph."""
    surfaces = [token['surface'] for token in tokens]
    for index, token in enumerate(tokens):
        if token['pos'] not in ('名詞', '動詞', '形容詞') or not HAN.search(token['surface']):
            continue
        for kind, size in (('word', 1), ('phrase', 4)):
            span = tokens[index:index + size]
            reading = ''.join(item.get('reading') or '' for item in span)
            text = ''.join(item['surface'] for item in span)
            if len(span) < size or not KANA.match(reading) or not 2 <= len(reading) <= 24:
                continue
            right = ''.join(surfaces[index + size:])[:40] if kind == 'word' else ''
            yield kind, reading, text, bounded(''.join(surfaces[:index])[-60:]), bounded(right)


def digest(*parts):
    return int.from_bytes(hashlib.blake2b('\x1f'.join(parts).encode(), digest_size=8).digest(), 'little')


def shard(job):
    path, rate, per_paragraph, check, name, seed = job
    out = []
    paragraphs = 0
    with path.open('rb') as raw:
        reader = zstandard.ZstdDecompressor().stream_reader(raw)
        buffer = b''
        while True:
            chunk = reader.read(1 << 22)
            if not chunk:
                break
            buffer += chunk
            *lines, buffer = buffer.split(b'\n')
            for line in lines:
                text = line.decode('utf-8', 'replace').strip()
                if not 20 <= len(text) <= 600 or not HAN.search(text):
                    continue
                if digest(seed, text) % 1_000_000 >= rate * 1_000_000:
                    continue
                tokens = tokens_of(text)
                if ''.join(t['surface'] for t in tokens) != text:
                    continue
                paragraphs += 1
                found = sorted(items(tokens), key=lambda item: digest(seed, *item))
                for kind, reading, expected, left, right in found[:per_paragraph]:
                    held = digest(seed, 'check', left, expected) % 1000 < check * 1000
                    out.append({'set': f'{name}-check' if held else name, 'kind': kind, 'reading': reading,
                                'expected': [expected], 'left': left, 'right': right})
    return path.name, paragraphs, out


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', default='fw2edu', help='data/corpus/<source>')
    parser.add_argument('--name', default='edu', help='set name of the cases')
    parser.add_argument('--files', type=int, default=0, help='first N shards (0 = all)')
    parser.add_argument('--rate', type=float, default=0.01, help='share of paragraphs used')
    parser.add_argument('--per-paragraph', type=int, default=2)
    parser.add_argument('--check', type=float, default=0.05, help='share kept out of fitting')
    parser.add_argument('--limit', type=int, default=50000, help='most cases (evenly thinned)')
    parser.add_argument('--seed', default='ryu-cases-1')
    parser.add_argument('--jobs', type=int, default=multiprocessing.cpu_count())
    parser.add_argument('--out', type=pathlib.Path, default=ROOT / 'data/cases/edu-source.jsonl')
    args = parser.parse_args()
    files = sorted((ROOT / 'data/corpus' / args.source).glob('*.txt.zst'))
    if args.files:
        files = files[:args.files]
    if not files:
        raise SystemExit(f'no shards in data/corpus/{args.source}')
    jobs = [(path, args.rate, args.per_paragraph, args.check, args.name, args.seed) for path in files]
    rows, paragraphs = [], 0
    with multiprocessing.Pool(args.jobs) as pool:
        for name, count, out in pool.imap(shard, jobs):
            paragraphs += count
            rows.extend(out)
            print(f'{name}: {count} paragraphs, {len(out)} cases', file=sys.stderr, flush=True)
    seen, unique = set(), []
    for row in rows:
        key = (row['left'], row['reading'], row['right'])
        if key not in seen:
            seen.add(key)
            unique.append(row)
    step = max(1, len(unique) // args.limit)
    chosen = unique[::step][:args.limit]
    args.out.parent.mkdir(parents=True, exist_ok=True)
    with args.out.open('w') as stream:
        for index, row in enumerate(chosen):
            stream.write(json.dumps({'id': f"{row['set']}-{index:06d}", **row}, ensure_ascii=False) + '\n')
    sets = {}
    for row in chosen:
        sets[row['set']] = sets.get(row['set'], 0) + 1
    print(f'{paragraphs} paragraphs -> {len(unique)} unique cases -> {len(chosen)} written {sets} -> {args.out}',
          file=sys.stderr)


if __name__ == '__main__':
    main()
