#!/usr/bin/env python3
"""Homophone set H from the Mozc OSS dictionary, plus English words that a
romaji reading would turn into Japanese (node -> ので).

A group is one (reading, coarse part of speech): the same reading and grammar
with two or more spellings, as my-ime builds its slots (same ruby and POS). Mozc
lexicalises many POS ids (変換 1845, 返還 1841), so only the first two POS
fields (名詞,サ変接続) are compared.
Readings of 2–8 kana, as in my-ime's slot lookup. Pure-hiragana spellings are a
spelling choice rather than topical evidence and person names cannot be told
apart by context, so neither enters H.

Output: surface<TAB>reading<TAB>group, one line per (surface, group).
"""
import argparse
import collections
import os
import pathlib
import re
import unicodedata

ROOT = pathlib.Path(__file__).resolve().parents[1]
PROJECTS = ROOT.parent
MOZC = PROJECTS / 'ai-ime/vendor/mozc/src/data/dictionary_oss'
HIRAGANA = re.compile('[ぁ-ゖー]+\\Z')
KANA_READING = re.compile('[ぁ-ゖー]{2,8}\\Z')

# Romaji to hiragana, longest match first (Hepburn and common IME spellings).
ROMAJI = {}
for row, kana in {
    '': 'あいうえお', 'k': 'かきくけこ', 's': 'さしすせそ', 't': 'たちつてと', 'n': 'なにぬねの',
    'h': 'はひふへほ', 'm': 'まみむめも', 'y': 'や\0ゆ\0よ', 'r': 'らりるれろ', 'w': 'わ\0\0\0を',
    'g': 'がぎぐげご', 'z': 'ざじずぜぞ', 'd': 'だぢづでど', 'b': 'ばびぶべぼ', 'p': 'ぱぴぷぺぽ',
}.items():
    for vowel, char in zip('aiueo', kana):
        if char != '\0':
            ROMAJI[row + vowel] = char
ROMAJI.update({'shi': 'し', 'chi': 'ち', 'tsu': 'つ', 'fu': 'ふ', 'ji': 'じ', 'nn': 'ん'})
for head, base in {'ky': 'き', 'sh': 'し', 'ch': 'ち', 'ny': 'に', 'hy': 'ひ', 'my': 'み', 'ry': 'り',
                   'gy': 'ぎ', 'j': 'じ', 'by': 'び', 'py': 'ぴ', 'sy': 'し', 'ty': 'ち', 'zy': 'じ', 'dy': 'ぢ'}.items():
    for vowel, small in zip('auo', 'ゃゅょ'):
        ROMAJI.setdefault(head + vowel, base + small)
ROMAJI.update({'je': 'じぇ', 'she': 'しぇ', 'che': 'ちぇ', 'fa': 'ふぁ', 'fi': 'ふぃ', 'fe': 'ふぇ', 'fo': 'ふぉ'})


def romaji_to_kana(word):
    """Whole-word conversion or None when any letters are left over."""
    out, i = [], 0
    while i < len(word):
        if i + 1 < len(word) and word[i] == word[i + 1] and word[i] not in 'aiueon':
            out.append('っ')
            i += 1
            continue
        for size in (3, 2, 1):
            piece = word[i:i + size]
            if piece in ROMAJI:
                out.append(ROMAJI[piece])
                i += size
                break
        else:
            if word[i] == 'n' and (i + 1 == len(word) or word[i + 1] not in 'aiueoy'):
                out.append('ん')
                i += 1
            else:
                return None
    return ''.join(out)


def load_pos(directory):
    names = {}
    for line in (directory / 'id.def').open():
        number, name = line.rstrip('\n').split(' ', 1)
        names[int(number)] = name
    return names


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--mozc', type=pathlib.Path, default=MOZC)
    parser.add_argument('--english', type=pathlib.Path,
                        default=PROJECTS / 'my-ime/resources/english-frequency.tsv')
    parser.add_argument('--english-min-length', type=int, default=3)
    parser.add_argument('--out', type=pathlib.Path, default=ROOT / 'data/homophones.tsv')
    args = parser.parse_args()

    pos = load_pos(args.mozc)
    groups = collections.defaultdict(set)
    readings = collections.defaultdict(set)
    for path in sorted(args.mozc.glob('dictionary0*.txt')):
        for line in path.open():
            fields = line.rstrip('\n').split('\t')
            if len(fields) < 5:
                continue
            reading, left, right, _cost, surface = fields[:5]
            readings[reading].add(surface)
            name = pos.get(int(left), '')
            if not KANA_READING.match(reading) or '人名' in name:
                continue
            surface = unicodedata.normalize('NFKC', surface).lower()
            groups[(reading, ','.join(name.split(',')[:2]))].add(surface)

    rows = []
    members = set()
    for (reading, coarse), surfaces in sorted(groups.items()):
        topical = sorted(s for s in surfaces if not HIRAGANA.match(s))
        if len(surfaces) < 2 or not topical:
            continue
        # A lone kanji spelling still competes with its hiragana form only; keep
        # it when a different reading-mate exists (two non-hiragana spellings).
        if len(topical) < 2:
            continue
        group = f'{reading}/{coarse}'
        for surface in topical:
            rows.append((surface, reading, group))
            members.add(surface)

    english = 0
    if args.english.exists():
        for line in args.english.open():
            word = line.split('\t', 1)[0].strip().lower()
            if len(word) < args.english_min_length or not word.isascii() or not word.isalpha():
                continue
            kana = romaji_to_kana(word)
            if kana and kana in readings:
                rows.append((word, kana, f'en:{kana}'))
                english += 1

    args.out.parent.mkdir(parents=True, exist_ok=True)
    with args.out.open('w') as stream:
        for row in rows:
            stream.write('\t'.join(row) + '\n')
    print(f'{len(rows)} rows, {len(members)} Japanese surfaces in '
          f'{len({r[2] for r in rows if not r[2].startswith("en:")})} groups, {english} English words -> {args.out}')


if __name__ == '__main__':
    main()
