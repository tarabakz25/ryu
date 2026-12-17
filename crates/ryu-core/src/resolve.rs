//! Homophone slots resolved by the pair table, ported from MoodRanker.swift.
//! Only the evidence changes: SimHash similarity becomes
//! `λ Σ m[bucket(d)] · T[left, right, bucket(d)]` over words within 16 positions.

use crate::bucket::{BUCKETS, MAX_DISTANCE, bucket};
use crate::normalize::normalize;
use crate::table::PairTable;
use crate::tokenizer::Tokenizer;

#[derive(Clone, Debug, PartialEq)]
pub struct Word {
    pub surface: String,
    pub reading: String,
    /// Dictionary log score; larger is more likely.
    pub value: f32,
}

/// One reading span and its interchangeable spellings, dictionary order first.
#[derive(Clone, Debug, PartialEq)]
pub struct Slot {
    pub alternatives: Vec<Word>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Candidate {
    pub text: String,
    pub words: Vec<Word>,
    pub value: f32,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Params {
    /// Weight of table evidence against the dictionary prior.
    pub lambda: f32,
    /// Per-bucket multipliers m[k].
    pub multipliers: [f32; BUCKETS],
    /// Dictionary cost difference equal to one utility unit.
    pub scale: f32,
    /// Utility gap that makes one side decisive on its own.
    pub decisive: f32,
    /// Gain required before the dictionary's first candidate is displaced.
    pub margin: f32,
    /// Forward/backward rounds of mutual estimation.
    pub rounds: usize,
    /// When ranking whole candidates, only homophone-slot words carry table
    /// evidence. The table holds pairs with a homophone only, so a kanji
    /// spelling (事) has entries where its kana form (こと) has none; without
    /// this, orthography would drift towards kanji.
    pub slot_only_rank: bool,
    /// When ranking whole candidates, a word whose reading also appears as a
    /// literal-kana word elsewhere in the pool (事 vs こと) carries no evidence:
    /// kanji versus kana is orthography, which the dictionary decides.
    pub kana_neutral: bool,
}

impl Default for Params {
    fn default() -> Self {
        Self {
            lambda: 0.5,
            multipliers: [1.0; BUCKETS],
            scale: 5.0,
            decisive: 1.0,
            margin: 0.1,
            rounds: 4,
            slot_only_rank: false,
            kana_neutral: false,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Decision {
    Fixed,
    Left,
    Right,
    Both,
    Mutual,
    Undecided,
}

/// Tokenised surroundings: at most 16 ids on each side, nearest last/first.
#[derive(Clone, Debug, Default)]
pub struct Context {
    pub left: Vec<Option<u32>>,
    pub right: Vec<Option<u32>>,
}

#[derive(Clone, Copy)]
enum Cell {
    Word(Option<u32>),
    Slot(usize),
}

pub struct Scorer<'t> {
    table: &'t PairTable,
    tokenizer: Tokenizer<'t>,
    pub params: Params,
}

fn leader(values: &[f32]) -> (usize, f32) {
    let mut order: Vec<usize> = (0..values.len()).collect();
    order.sort_by(|&a, &b| values[b].total_cmp(&values[a]).then(a.cmp(&b)));
    let gap = if order.len() > 1 {
        values[order[0]] - values[order[1]]
    } else {
        f32::INFINITY
    };
    (order[0], gap)
}

fn softmax(values: &[f32]) -> Vec<f32> {
    let peak = values.iter().copied().fold(f32::NEG_INFINITY, f32::max);
    let powers: Vec<f32> = values.iter().map(|v| (v - peak).exp()).collect();
    let sum: f32 = powers.iter().sum();
    powers.iter().map(|p| p / sum).collect()
}

impl<'t> Scorer<'t> {
    pub fn new(table: &'t PairTable, params: Params) -> Self {
        Self {
            table,
            tokenizer: Tokenizer::new(table.vocab()),
            params,
        }
    }

    pub fn table(&self) -> &'t PairTable {
        self.table
    }

    pub fn tokenizer(&self) -> &Tokenizer<'t> {
        &self.tokenizer
    }

    pub fn context(&self, left: &str, right: &str) -> Context {
        let mut left = self.tokenizer.ids(left);
        if left.len() > MAX_DISTANCE {
            left.drain(..left.len() - MAX_DISTANCE);
        }
        let mut right = self.tokenizer.ids(right);
        right.truncate(MAX_DISTANCE);
        Context { left, right }
    }

    /// A whole dictionary word as one table id, if the vocabulary has it.
    pub fn word_id(&self, surface: &str) -> Option<u32> {
        let normalized = normalize(surface);
        self.table.vocab().get(&normalized).or_else(|| {
            match self.tokenizer.tokens(surface).as_slice() {
                [single] => single.id,
                _ => None,
            }
        })
    }

    /// Positions a fixed word occupies: itself if known, else its segments.
    fn word_ids(&self, surface: &str) -> Vec<Option<u32>> {
        match self.table.vocab().get(&normalize(surface)) {
            Some(id) => vec![Some(id)],
            None => self.tokenizer.ids(surface),
        }
    }

    #[inline]
    fn pair(&self, a: u32, b: u32, distance: usize) -> f32 {
        match bucket(distance) {
            Some(k) => self.params.multipliers[k as usize] * self.table.get(a, b, k),
            None => 0.0,
        }
    }

    /// Choose one alternative per slot. Slots settled by one side alone are
    /// fixed first; the rest estimate each other forwards then backwards.
    pub fn resolve(&self, slots: &[Slot], context: &Context) -> Vec<(usize, Decision)> {
        let mut cells: Vec<Cell> = context.left.iter().map(|&id| Cell::Word(id)).collect();
        let mut position = vec![usize::MAX; slots.len()];
        let mut ids: Vec<Vec<Option<u32>>> = vec![Vec::new(); slots.len()];
        let mut result: Vec<(usize, Decision)> = Vec::with_capacity(slots.len());
        for (index, slot) in slots.iter().enumerate() {
            if slot.alternatives.len() < 2 {
                if let Some(word) = slot.alternatives.first() {
                    cells.extend(self.word_ids(&word.surface).into_iter().map(Cell::Word));
                }
                result.push((0, Decision::Fixed));
            } else {
                position[index] = cells.len();
                cells.push(Cell::Slot(index));
                ids[index] = slot
                    .alternatives
                    .iter()
                    .map(|w| self.word_id(&w.surface))
                    .collect();
                result.push((0, Decision::Undecided));
            }
        }
        cells.extend(context.right.iter().map(|&id| Cell::Word(id)));
        let mut beliefs: Vec<Vec<f32>> = slots
            .iter()
            .map(|slot| {
                if slot.alternatives.len() < 2 {
                    vec![1.0]
                } else {
                    vec![0.0; slot.alternatives.len()]
                }
            })
            .collect();

        // Evidence for alternative `x` of the slot at `p` from one side.
        let evidence = |beliefs: &[Vec<f32>], p: usize, x: u32, left: bool| -> f32 {
            let range: Box<dyn Iterator<Item = usize>> = if left {
                Box::new(p.saturating_sub(MAX_DISTANCE)..p)
            } else {
                Box::new(p + 1..(p + 1 + MAX_DISTANCE).min(cells.len()))
            };
            let mut total = 0.0;
            for q in range {
                let distance = p.abs_diff(q);
                let score = |y: u32| {
                    if left {
                        self.pair(y, x, distance)
                    } else {
                        self.pair(x, y, distance)
                    }
                };
                match cells[q] {
                    Cell::Word(Some(y)) => total += score(y),
                    Cell::Word(None) => {}
                    Cell::Slot(t) => {
                        for (alternative, &belief) in beliefs[t].iter().enumerate() {
                            if belief > 0.01
                                && let Some(y) = ids[t][alternative]
                            {
                                total += belief * score(y);
                            }
                        }
                    }
                }
            }
            total
        };
        // Utilities of every alternative; the flag says whether any evidence existed.
        let utilities =
            |beliefs: &[Vec<f32>], slot: usize, left: bool, right: bool| -> (Vec<f32>, bool) {
                let alternatives = &slots[slot].alternatives;
                let best = alternatives
                    .iter()
                    .map(|w| w.value)
                    .fold(f32::NEG_INFINITY, f32::max);
                let mut present = false;
                let values = alternatives
                    .iter()
                    .enumerate()
                    .map(|(index, word)| {
                        let mut utility = -(best - word.value).max(0.0) / self.params.scale;
                        if let Some(x) = ids[slot][index] {
                            let mut found = 0.0;
                            if left {
                                found += evidence(beliefs, position[slot], x, true);
                            }
                            if right {
                                found += evidence(beliefs, position[slot], x, false);
                            }
                            present |= found != 0.0;
                            utility += self.params.lambda * found;
                        }
                        utility
                    })
                    .collect();
                (values, present)
            };

        for slot in 0..slots.len() {
            if result[slot].1 != Decision::Undecided {
                continue;
            }
            let (from_left, left_present) = utilities(&beliefs, slot, true, false);
            let (from_right, right_present) = utilities(&beliefs, slot, false, true);
            let (left_index, left_gap) = leader(&from_left);
            let (right_index, right_gap) = leader(&from_right);
            let left_decides = left_present && left_gap >= self.params.decisive;
            let right_decides = right_present && right_gap >= self.params.decisive;
            result[slot] = match (left_decides, right_decides) {
                (true, true) if left_index == right_index => (left_index, Decision::Both),
                (true, false) => (left_index, Decision::Left),
                (false, true) => (right_index, Decision::Right),
                _ => continue,
            };
            beliefs[slot][result[slot].0] = 1.0;
        }
        let unresolved: Vec<usize> = (0..slots.len())
            .filter(|&s| result[s].1 == Decision::Undecided)
            .collect();
        if unresolved.is_empty() {
            return result;
        }
        for &slot in &unresolved {
            beliefs[slot] = softmax(&utilities(&beliefs, slot, false, false).0);
        }
        for _ in 0..self.params.rounds {
            let previous = beliefs.clone();
            for forward in [true, false] {
                let order: Vec<usize> = if forward {
                    unresolved.clone()
                } else {
                    unresolved.iter().rev().copied().collect()
                };
                for slot in order {
                    beliefs[slot] = softmax(&utilities(&beliefs, slot, true, true).0);
                }
            }
            let change = unresolved
                .iter()
                .flat_map(|&s| {
                    beliefs[s]
                        .iter()
                        .zip(&previous[s])
                        .map(|(a, b)| (a - b).abs())
                })
                .fold(0.0f32, f32::max);
            if change < 0.01 {
                break;
            }
        }
        for &slot in &unresolved {
            let (values, _) = utilities(&beliefs, slot, true, true);
            let (best, gap) = leader(&values);
            // Without a clear winner the dictionary's own order stands.
            let clear = if best == 0 {
                gap > self.params.margin
            } else {
                values[best] - values[0] > self.params.margin
            };
            if clear {
                result[slot] = (best, Decision::Mutual);
            }
        }
        result
    }

    /// Table score of one whole candidate: every pair within 16 positions that
    /// involves at least one of its words, plus the dictionary prior.
    pub fn candidate_scores(&self, candidates: &[Candidate], context: &Context) -> Vec<f32> {
        self.candidate_scores_focused(candidates, context, None)
    }

    /// As `candidate_scores`; with `focus`, a pair counts only when one of its
    /// candidate-side words is in the set.
    pub fn candidate_scores_focused(
        &self,
        candidates: &[Candidate],
        context: &Context,
        focus: Option<&[u32]>,
    ) -> Vec<f32> {
        let focused =
            |id: u32, inside: bool| inside && focus.is_none_or(|f| f.binary_search(&id).is_ok());
        let is_kana = |s: &str| {
            !s.is_empty()
                && s.chars()
                    .all(|c| ('\u{3041}'..='\u{3096}').contains(&c) || c == 'ー')
        };
        let mut kana_readings: Vec<&str> = Vec::new();
        if self.params.kana_neutral {
            kana_readings = candidates
                .iter()
                .flat_map(|c| &c.words)
                .filter(|w| is_kana(&w.surface) && w.surface == w.reading)
                .map(|w| w.reading.as_str())
                .collect();
            kana_readings.sort_unstable();
            kana_readings.dedup();
        }
        let best = candidates
            .iter()
            .map(|c| c.value)
            .fold(f32::NEG_INFINITY, f32::max);
        candidates
            .iter()
            .map(|candidate| {
                let mut cells: Vec<Option<u32>> = context.left.clone();
                let begin = cells.len();
                for word in &candidate.words {
                    let neutral = !kana_readings.is_empty()
                        && !is_kana(&word.surface)
                        && kana_readings.binary_search(&word.reading.as_str()).is_ok();
                    let ids = self.word_ids(&word.surface);
                    // A neutral word keeps its positions but never pairs.
                    if neutral {
                        cells.extend(ids.iter().map(|_| None));
                    } else {
                        cells.extend(ids);
                    }
                }
                if candidate.words.is_empty() {
                    cells.extend(self.tokenizer.ids(&candidate.text));
                }
                let end = cells.len();
                cells.extend(context.right.iter().copied());
                let mut evidence = 0.0;
                for r in begin..cells.len() {
                    let Some(b) = cells[r] else { continue };
                    let start = r.saturating_sub(MAX_DISTANCE);
                    for (q, &a) in cells[..r].iter().enumerate().skip(start) {
                        // Pairs entirely inside the context are the same for every candidate.
                        if q < begin && r >= end {
                            continue;
                        }
                        if let Some(a) = a
                            && (focused(a, q >= begin && q < end) || focused(b, r < end))
                        {
                            evidence += self.pair(a, b, r - q);
                        }
                    }
                }
                -(best - candidate.value).max(0.0) / self.params.scale
                    + self.params.lambda * evidence
            })
            .collect()
    }

    /// Stable order of whole candidates; the dictionary's first stays first
    /// unless another beats it by more than `margin`.
    pub fn rank(&self, candidates: &[Candidate], context: &Context) -> Vec<usize> {
        self.rank_focused(candidates, context, None)
    }

    fn rank_focused(
        &self,
        candidates: &[Candidate],
        context: &Context,
        focus: Option<&[u32]>,
    ) -> Vec<usize> {
        if candidates.len() < 2 {
            return (0..candidates.len()).collect();
        }
        let scores = self.candidate_scores_focused(candidates, context, focus);
        let mut order: Vec<usize> = (0..candidates.len()).collect();
        order.sort_by(|&a, &b| scores[b].total_cmp(&scores[a]).then(a.cmp(&b)));
        if order[0] != 0 && scores[order[0]] - scores[0] <= self.params.margin {
            order.retain(|&i| i != 0);
            order.insert(0, 0);
        }
        order
    }

    /// The pairs `(a, b, bucket)` whose weights make up a candidate's table
    /// evidence in `candidate_scores` (without focus or kana neutrality),
    /// once per occurrence.
    pub fn candidate_pairs(&self, candidate: &Candidate, context: &Context) -> Vec<(u32, u32, u8)> {
        let mut cells: Vec<Option<u32>> = context.left.clone();
        let begin = cells.len();
        for word in &candidate.words {
            cells.extend(self.word_ids(&word.surface));
        }
        if candidate.words.is_empty() {
            cells.extend(self.tokenizer.ids(&candidate.text));
        }
        let end = cells.len();
        cells.extend(context.right.iter().copied());
        let mut pairs = Vec::new();
        for r in begin..cells.len() {
            let Some(b) = cells[r] else { continue };
            let start = r.saturating_sub(MAX_DISTANCE);
            for (q, &a) in cells[..r].iter().enumerate().skip(start) {
                if q < begin && r >= end {
                    continue;
                }
                if let Some(a) = a
                    && let Some(k) = bucket(r - q)
                {
                    pairs.push((a, b, k));
                }
            }
        }
        pairs
    }

    /// MoodConversion.rank for one span: resolve the slots, add the jointly
    /// chosen sentence to the pool if new, then order the pool.
    pub fn convert(
        &self,
        pool: &[Candidate],
        slots: &[Slot],
        context: &Context,
    ) -> (Vec<String>, Vec<(usize, Decision)>) {
        let (pool, order, decisions) = self.convert_pool(pool, slots, context);
        (
            order.into_iter().map(|i| pool[i].text.clone()).collect(),
            decisions,
        )
    }

    /// As `convert`, returning the pool (with the joint choice added) and its order.
    pub fn convert_pool(
        &self,
        pool: &[Candidate],
        slots: &[Slot],
        context: &Context,
    ) -> (Vec<Candidate>, Vec<usize>, Vec<(usize, Decision)>) {
        let mut pool = pool.to_vec();
        let mut decisions = Vec::new();
        if !slots.is_empty() {
            decisions = self.resolve(slots, context);
            let words: Vec<Word> = slots
                .iter()
                .zip(&decisions)
                .map(|(slot, &(index, _))| slot.alternatives[index].clone())
                .collect();
            let text: String = words.iter().map(|w| w.surface.as_str()).collect();
            if !pool.iter().any(|c| c.text == text)
                && let Some(best) = pool.first()
            {
                let change: f32 = slots
                    .iter()
                    .zip(&words)
                    .map(|(slot, word)| word.value - slot.alternatives[0].value)
                    .sum();
                let value = best.value + change;
                pool.push(Candidate { text, words, value });
            }
        }
        let focus: Option<Vec<u32>> = self.params.slot_only_rank.then(|| {
            let mut ids: Vec<u32> = slots
                .iter()
                .filter(|s| s.alternatives.len() > 1)
                .flat_map(|s| {
                    s.alternatives
                        .iter()
                        .filter_map(|w| self.word_id(&w.surface))
                })
                .collect();
            ids.sort_unstable();
            ids.dedup();
            ids
        });
        let order = self.rank_focused(&pool, context, focus.as_deref());
        (pool, order, decisions)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::table::{DEFAULT_SCALE, TableWriter};
    use crate::vocab::{Vocab, VocabEntry};

    /// 洗濯機 … 洗濯 (strongly), 会社 … 選択 (strongly); 返還/変換 by 華氏.
    fn table() -> PairTable {
        let words = [
            "を",
            "洗濯",
            "選択",
            "洗濯機",
            "会社",
            "する",
            "華氏",
            "変換",
            "返還",
            "に",
            "物",
        ];
        let vocab = Vocab::build(
            words
                .iter()
                .map(|s| VocabEntry {
                    surface: (*s).into(),
                    cost: 5.0,
                    flags: 0,
                })
                .collect(),
        )
        .unwrap();
        let id = |s: &str| vocab.get(s).unwrap();
        let mut entries = vec![
            (id("洗濯機"), id("洗濯"), 1u8, 3.0f32),
            (id("洗濯機"), id("選択"), 1, -1.0),
            (id("会社"), id("選択"), 1, 2.0),
            (id("華氏"), id("変換"), 2, 3.0),
            (id("洗濯"), id("物"), 0, 2.0),
            (id("選択"), id("物"), 0, -2.0),
            // Mutual: 変換 and 洗濯 like each other, 返還 and 選択 like each other.
            (id("洗濯"), id("変換"), 1, 2.5),
            (id("選択"), id("返還"), 1, 2.5),
        ];
        entries.sort_by_key(|&(a, b, k, _)| (a, b, k));
        let mut writer = TableWriter::new(&vocab, DEFAULT_SCALE);
        for (a, b, k, w) in entries {
            writer.push(a, b, k, w);
        }
        PairTable::from_bytes(&writer.finish()).unwrap()
    }

    fn word(surface: &str, value: f32) -> Word {
        Word {
            surface: surface.into(),
            reading: String::new(),
            value,
        }
    }

    fn slot(words: &[(&str, f32)]) -> Slot {
        Slot {
            alternatives: words.iter().map(|&(s, v)| word(s, v)).collect(),
        }
    }

    #[test]
    fn left_context_decides() {
        let table = table();
        let scorer = Scorer::new(
            &table,
            Params {
                lambda: 1.0,
                ..Params::default()
            },
        );
        // 洗濯機 is two positions left of the slot (洗濯機 を [slot]).
        let context = scorer.context("洗濯機を", "");
        let slots = [slot(&[("選択", -10.0), ("洗濯", -11.0)])];
        assert_eq!(scorer.resolve(&slots, &context), vec![(1, Decision::Left)]);
    }

    #[test]
    fn right_context_decides() {
        let table = table();
        let scorer = Scorer::new(
            &table,
            Params {
                lambda: 1.0,
                ..Params::default()
            },
        );
        let context = scorer.context("", "物");
        let slots = [slot(&[("選択", -10.0), ("洗濯", -10.5)])];
        assert_eq!(scorer.resolve(&slots, &context), vec![(1, Decision::Right)]);
    }

    #[test]
    fn no_evidence_keeps_dictionary_order() {
        let table = table();
        let scorer = Scorer::new(
            &table,
            Params {
                lambda: 1.0,
                ..Params::default()
            },
        );
        let context = scorer.context("今日は", "");
        let slots = [slot(&[("選択", -10.0), ("洗濯", -10.0)])];
        assert_eq!(
            scorer.resolve(&slots, &context),
            vec![(0, Decision::Undecided)]
        );
    }

    #[test]
    fn mutual_estimation_links_two_slots() {
        let table = table();
        let scorer = Scorer::new(
            &table,
            Params {
                lambda: 1.0,
                decisive: 10.0,
                ..Params::default()
            },
        );
        // [洗濯|選択] を [変換|返還]: dictionary prefers 選択 … 返還 only slightly,
        // but 洗濯 + 変換 support each other more than 選択 + 返還 when 華氏 is left.
        let context = scorer.context("華氏", "");
        let slots = [
            slot(&[("選択", -10.0), ("洗濯", -10.2)]),
            slot(&[("を", -1.0)]),
            slot(&[("返還", -10.0), ("変換", -10.2)]),
        ];
        let result = scorer.resolve(&slots, &context);
        assert_eq!(result[1], (0, Decision::Fixed));
        assert_eq!(result[0].0, 1, "{result:?}");
        assert_eq!(result[2].0, 1, "{result:?}");
    }

    #[test]
    fn convert_adds_joint_choice_and_ranks() {
        let table = table();
        let scorer = Scorer::new(
            &table,
            Params {
                lambda: 1.0,
                ..Params::default()
            },
        );
        let context = scorer.context("洗濯機を", "");
        let pool = vec![Candidate {
            text: "選択する".into(),
            words: vec![word("選択", -10.0), word("する", -2.0)],
            value: -12.0,
        }];
        let slots = [
            slot(&[("選択", -10.0), ("洗濯", -11.0)]),
            slot(&[("する", -2.0)]),
        ];
        let (texts, decisions) = scorer.convert(&pool, &slots, &context);
        assert_eq!(decisions[0], (1, Decision::Left));
        assert_eq!(texts, ["洗濯する", "選択する"]);
    }

    #[test]
    fn margin_protects_dictionary_first() {
        let table = table();
        let scorer = Scorer::new(
            &table,
            Params {
                lambda: 0.0,
                ..Params::default()
            },
        );
        let pool = vec![
            Candidate {
                text: "a".into(),
                words: vec![],
                value: -10.0,
            },
            Candidate {
                text: "b".into(),
                words: vec![],
                value: -9.8,
            },
        ];
        // b is ahead by 0.04 < margin.
        assert_eq!(scorer.rank(&pool, &Context::default()), vec![0, 1]);
    }
}
