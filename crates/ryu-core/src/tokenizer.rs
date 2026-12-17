//! Unigram Viterbi segmentation over the vocabulary itself, following
//! MoodTokenizer's rules. The counting pass and runtime both use this one
//! segmenter, so table keys always match the words looked up at runtime.

use crate::normalize::{is_katakana, is_latin, normalize};
use crate::vocab::Vocab;

const MAX_LENGTH: usize = 12;
const UNKNOWN_COST: f32 = 18.0;
const LATIN_EXTENSION: &str = "+#.'&-";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Token {
    /// Char offsets into the normalised text.
    pub start: u32,
    pub end: u32,
    pub id: Option<u32>,
}

pub struct Tokenizer<'v> {
    vocab: &'v Vocab,
}

#[derive(Default)]
pub struct Scratch {
    chars: Vec<char>,
    best: Vec<f32>,
    from: Vec<u32>,
    ids: Vec<Option<u32>>,
}

impl<'v> Tokenizer<'v> {
    pub fn new(vocab: &'v Vocab) -> Self {
        Self { vocab }
    }

    pub fn vocab(&self) -> &'v Vocab {
        self.vocab
    }

    /// Normalise, then segment. Whitespace separates tokens and is dropped.
    pub fn tokens(&self, text: &str) -> Vec<Token> {
        let mut scratch = Scratch::default();
        let mut out = Vec::new();
        self.tokens_normalized(&normalize(text), &mut scratch, &mut out);
        out
    }

    /// Ids only (None for unknown spans), in reading order.
    pub fn ids(&self, text: &str) -> Vec<Option<u32>> {
        self.tokens(text).into_iter().map(|t| t.id).collect()
    }

    /// Segment text that is already normalised, reusing buffers.
    pub fn tokens_normalized(&self, text: &str, scratch: &mut Scratch, out: &mut Vec<Token>) {
        out.clear();
        let chars = &mut scratch.chars;
        chars.clear();
        chars.extend(text.chars());
        let n = chars.len();
        if n == 0 {
            return;
        }
        let best = &mut scratch.best;
        let from = &mut scratch.from;
        let ids = &mut scratch.ids;
        best.clear();
        best.resize(n + 1, f32::INFINITY);
        from.clear();
        from.resize(n + 1, 0);
        ids.clear();
        ids.resize(n + 1, None);
        best[0] = 0.0;
        let trie = self.vocab.trie();
        let mut key = String::new();

        let mut relax =
            |best: &mut Vec<f32>, start: usize, end: usize, cost: f32, id: Option<u32>| {
                let total = best[start] + cost;
                if total < best[end] {
                    best[end] = total;
                    from[end] = start as u32;
                    ids[end] = id;
                }
            };

        for start in 0..n {
            if !best[start].is_finite() {
                continue;
            }
            let first = chars[start];
            if first.is_whitespace() {
                // Free separator; marked so the backtrace can drop it.
                relax(best, start, start + 1, 0.0, Some(u32::MAX));
                continue;
            }
            if is_latin(first) {
                // Never split inside an English word: "react" is not "re" + "act".
                let mut end = start + 1;
                while end < n && is_latin(chars[end]) {
                    end += 1;
                }
                key.clear();
                key.extend(&chars[start..end]);
                let mut id = self.vocab.get(&key);
                // c++, c#, node.js and similar spellings are single entries.
                let mut extended = end;
                while extended < n
                    && extended - start < 24
                    && (is_latin(chars[extended]) || LATIN_EXTENSION.contains(chars[extended]))
                {
                    key.push(chars[extended]);
                    extended += 1;
                    if let Some(longer) = self.vocab.get(&key) {
                        id = Some(longer);
                        end = extended;
                    }
                }
                let cost = id.map_or(UNKNOWN_COST, |id| self.vocab.cost(id));
                relax(best, start, end, cost, id);
                continue;
            }
            // Dictionary words may not run into Latin text or whitespace.
            let mut limit = start;
            while limit < n
                && limit - start < MAX_LENGTH
                && !is_latin(chars[limit])
                && !chars[limit].is_whitespace()
            {
                limit += 1;
            }
            for (id, length) in trie.common_prefix_search(chars[start..limit].iter().copied()) {
                relax(best, start, start + length, self.vocab.cost(id), Some(id));
            }
            // Unknown katakana stays whole; other unknown text advances by one.
            let mut end = start + 1;
            if is_katakana(first) {
                while end < n && is_katakana(chars[end]) {
                    end += 1;
                }
            }
            relax(best, start, end, UNKNOWN_COST + (end - start) as f32, None);
        }

        let mut end = n;
        while end > 0 {
            let begin = from[end] as usize;
            if ids[end] != Some(u32::MAX) {
                out.push(Token {
                    start: begin as u32,
                    end: end as u32,
                    id: ids[end],
                });
            }
            end = begin;
        }
        out.reverse();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::vocab::VocabEntry;

    fn vocab() -> Vocab {
        let words = [
            ("洗濯", 8.0),
            ("選択", 8.0),
            ("洗濯機", 9.0),
            ("を", 2.0),
            ("に", 2.0),
            ("入れる", 7.0),
            ("react", 10.0),
            ("c++", 10.0),
            ("node.js", 10.0),
            ("node", 10.0),
            ("で", 2.0),
        ];
        Vocab::build(
            words
                .iter()
                .map(|&(s, c)| VocabEntry {
                    surface: s.into(),
                    cost: c,
                    flags: 0,
                })
                .collect(),
        )
        .unwrap()
    }

    fn surfaces(tokenizer: &Tokenizer, text: &str) -> Vec<String> {
        let normalized = normalize(text);
        let chars: Vec<char> = normalized.chars().collect();
        tokenizer
            .tokens(text)
            .iter()
            .map(|t| chars[t.start as usize..t.end as usize].iter().collect())
            .collect()
    }

    #[test]
    fn prefers_dictionary_words() {
        let vocab = vocab();
        let tokenizer = Tokenizer::new(&vocab);
        assert_eq!(
            surfaces(&tokenizer, "洗濯機に入れる"),
            ["洗濯機", "に", "入れる"]
        );
        assert_eq!(surfaces(&tokenizer, "洗濯を"), ["洗濯", "を"]);
    }

    #[test]
    fn latin_words_stay_whole_and_extend() {
        let vocab = vocab();
        let tokenizer = Tokenizer::new(&vocab);
        assert_eq!(surfaces(&tokenizer, "Reactで"), ["react", "で"]);
        assert_eq!(surfaces(&tokenizer, "C++で"), ["c++", "で"]);
        assert_eq!(surfaces(&tokenizer, "node.jsで"), ["node.js", "で"]);
        assert_eq!(surfaces(&tokenizer, "nodeで"), ["node", "で"]);
        // An unknown word is one unknown token, never split.
        let tokens = tokenizer.tokens("reactor");
        assert_eq!(tokens.len(), 1);
        assert_eq!(tokens[0].id, None);
    }

    #[test]
    fn unknown_katakana_is_grouped_and_spaces_dropped() {
        let vocab = vocab();
        let tokenizer = Tokenizer::new(&vocab);
        assert_eq!(
            surfaces(&tokenizer, "ワイドスクリーン を"),
            ["ワイドスクリーン", "を"]
        );
        assert_eq!(surfaces(&tokenizer, "  "), Vec::<String>::new());
    }
}
