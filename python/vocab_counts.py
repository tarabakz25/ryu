#!/usr/bin/env python3
"""Surface frequencies from a sample of the corpus, segmented by MeCab/UniDic.

Only the vocabulary and its unigram costs come from here; ryu's own segmenter
(`ryu count`) re-segments the corpus with that vocabulary, so build-time and
runtime segmentation agree. Reads every shard round-robin until --sample-gb.
Output: surface<TAB>count<TAB>function, most frequent first; function is 1
when most occurrences are particles, auxiliaries, symbols or dependent verbs
(する, いる, ある: UniDic 非自立可能) — grammar the lattice's connection cost
already models.
"""
import argparse
import collections
import io
import multiprocessing
import pathlib
import sys

import fugashi
import zstandard

ROOT = pathlib.Path(__file__).resolve().parents[1]

_tagger = None
FUNCTION_POS1 = {'助詞', '助動詞', '補助記号', '記号', '空白'}


def count_chunk(lines):
    global _tagger
    if _tagger is None:
        _tagger = fugashi.Tagger()
    counts = collections.Counter()
    function = collections.Counter()
    for line in lines:
        for word in _tagger(line):
            surface = word.surface
            if surface and not surface.isspace():
                counts[surface] += 1
                feature = word.feature
                if feature.pos1 in FUNCTION_POS1 or feature.pos2 == '非自立可能':
                    function[surface] += 1
    return counts, function


def chunks(paths, budget, size=4000):
    readers = []
    for path in paths:
        stream = zstandard.ZstdDecompressor().stream_reader(path.open('rb'))
        readers.append(io.TextIOWrapper(stream, encoding='utf-8'))
    used = 0
    while readers and used < budget:
        for reader in list(readers):
            lines = []
            for _ in range(size):
                line = reader.readline()
                if not line:
                    readers.remove(reader)
                    break
                line = line.rstrip('\n')
                if line:
                    lines.append(line)
                    used += len(line.encode())
            if lines:
                yield lines
            if used >= budget:
                return


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('corpora', nargs='+', type=pathlib.Path, help='directories of *.txt.zst shards')
    parser.add_argument('--sample-gb', type=float, default=1.0)
    parser.add_argument('--jobs', type=int, default=multiprocessing.cpu_count())
    parser.add_argument('--out', type=pathlib.Path, default=ROOT / 'data/surface-counts.tsv')
    args = parser.parse_args()
    paths = sorted(p for d in args.corpora for p in d.glob('*.txt.zst'))
    if not paths:
        sys.exit('no shards found')
    total = collections.Counter()
    function = collections.Counter()
    with multiprocessing.Pool(args.jobs) as pool:
        for index, (counts, functional) in enumerate(
                pool.imap_unordered(count_chunk, chunks(paths, args.sample_gb * 1e9))):
            total.update(counts)
            function.update(functional)
            if index % 200 == 0:
                print(f'{index} chunks, {len(total)} surfaces', file=sys.stderr, flush=True)
    with args.out.open('w') as stream:
        for surface, count in total.most_common():
            stream.write(f'{surface}\t{count}\t{int(2 * function[surface] > count)}\n')
    print(f'{len(total)} surfaces, {sum(total.values())} tokens -> {args.out}', file=sys.stderr)


if __name__ == '__main__':
    main()
