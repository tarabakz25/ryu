//! `ryu train`: error-driven corrections to the counted pair table.
//!
//! Every homophone in corpus text is a question with a known answer: the
//! spelling the writer used, against the other spellings of the same reading
//! group and, with `kana`, the reading written in kana (事 vs こと). One slot
//! is scored as at run time: dictionary prior + λ Σ m[k]·T over up to 16
//! words on each side. When a wrong spelling wins, or the right one wins by
//! less than `gamma`, the pairs that tie the context to the right spelling go
//! up by `rate·m[k]` and those tying it to the winner go down (an averaged
//! perceptron). The averaged corrections are added to the table, so the
//! result is a table of the same form and the runtime does not change.
//!
//! The evaluation cases never enter: the corpus was filtered against them
//! when it was fetched, and part of the sampled text is held out to measure
//! the corrections on text they were not learned from.

use crate::count::{NONE, pack, unpack};
use anyhow::{Context as _, Result, bail};
use rayon::prelude::*;
use rustc_hash::{FxHashMap, FxHashSet, FxHasher};
use ryu_core::bucket::{MAX_DISTANCE, bucket};
use ryu_core::normalize::normalize;
use ryu_core::resolve::Params;
use ryu_core::table::TableWriter;
use ryu_core::tokenizer::Scratch;
use ryu_core::{PairTable, Tokenizer};
use serde::Serialize;
use std::fs::{self, File};
use std::hash::Hasher;
use std::io::{BufRead, BufReader, Read};
use std::path::{Path, PathBuf};
use std::time::Instant;

pub struct TrainOptions {
    /// Correction per update, in table units, before the bucket multiplier.
    pub rate: f32,
    /// Utility lead the right spelling must have before updates stop.
    pub gamma: f32,
    pub epochs: usize,
    /// Fraction of corpus lines used for training.
    pub sample: f64,
    /// Fraction of corpus lines held out for measurement (disjoint from training).
    pub holdout: f64,
    /// Lines scored against one snapshot of the weights before their updates apply.
    pub batch_lines: usize,
    /// Add the kana reading to every group as one more spelling.
    pub kana: bool,
    /// Smallest correction kept for a pair the counted table does not have.
    pub min_new: f32,
}

/// Reading groups: vocabulary ids of the spellings, lowest cost first.
struct Groups {
    members: Vec<Vec<u32>>,
    of: FxHashMap<u32, Vec<u32>>,
}

fn load_groups(table: &PairTable, path: &Path, kana: bool) -> Result<Groups> {
    let vocab = table.vocab();
    let mut by_key: FxHashMap<String, (String, Vec<u32>)> = FxHashMap::default();
    for line in fs::read_to_string(path)
        .with_context(|| format!("read {}", path.display()))?
        .lines()
    {
        let mut fields = line.split('\t');
        let (Some(surface), Some(reading), Some(group)) =
            (fields.next(), fields.next(), fields.next())
        else {
            continue;
        };
        let Some(id) = vocab.get(&normalize(surface)) else {
            continue;
        };
        let entry = by_key
            .entry(group.to_string())
            .or_insert_with(|| (normalize(reading), Vec::new()));
        if !entry.1.contains(&id) {
            entry.1.push(id);
        }
    }
    let mut keyed: Vec<(String, (String, Vec<u32>))> = by_key.into_iter().collect();
    keyed.sort_by(|a, b| a.0.cmp(&b.0));
    let mut members = Vec::new();
    let mut of: FxHashMap<u32, Vec<u32>> = FxHashMap::default();
    for (_, (reading, mut ids)) in keyed {
        if kana
            && let Some(id) = vocab.get(&reading)
            && !ids.contains(&id)
        {
            ids.push(id);
        }
        if ids.len() < 2 {
            continue;
        }
        ids.sort_by(|&a, &b| vocab.cost(a).total_cmp(&vocab.cost(b)).then(a.cmp(&b)));
        let index = members.len() as u32;
        for &id in &ids {
            of.entry(id).or_default().push(index);
        }
        members.push(ids);
    }
    Ok(Groups { members, of })
}

fn mix(mut x: u64) -> u64 {
    x = (x ^ (x >> 30)).wrapping_mul(0xbf58476d1ce4e5b9);
    x = (x ^ (x >> 27)).wrapping_mul(0x94d049bb133111eb);
    x ^ (x >> 31)
}

/// Sampled lines, split into training and held-out by a hash of the text.
fn sample_lines(inputs: &[PathBuf], options: &TrainOptions) -> Result<(Vec<String>, Vec<String>)> {
    let train_cut = (options.sample * 1e6) as u64;
    let holdout_cut = (options.holdout * 1e6) as u64;
    let parts: Vec<Result<(Vec<String>, Vec<String>)>> = inputs
        .par_iter()
        .map(|path| {
            let reader: Box<dyn Read> = if path.extension().is_some_and(|e| e == "zst") {
                Box::new(zstd::Decoder::new(File::open(path)?)?)
            } else {
                Box::new(File::open(path)?)
            };
            let (mut train, mut held) = (Vec::new(), Vec::new());
            for line in BufReader::with_capacity(1 << 20, reader).lines() {
                let line = line.with_context(|| format!("read {}", path.display()))?;
                if line.is_empty() {
                    continue;
                }
                let mut hasher = FxHasher::default();
                hasher.write(line.as_bytes());
                let h = mix(hasher.finish());
                let bucket = h % 1_000_000;
                if bucket < holdout_cut {
                    held.push(line);
                } else if bucket < holdout_cut + train_cut {
                    train.push(line);
                }
            }
            Ok((train, held))
        })
        .collect();
    let (mut train, mut held) = (Vec::new(), Vec::new());
    for part in parts {
        let (t, h) = part?;
        train.extend(t);
        held.extend(h);
    }
    Ok((train, held))
}

fn tokenize(table: &PairTable, lines: Vec<String>) -> Vec<Vec<u32>> {
    let vocab = table.vocab();
    lines
        .into_par_iter()
        .map_init(
            || (Tokenizer::new(vocab), Scratch::default(), Vec::new()),
            |(tokenizer, scratch, tokens), line| {
                tokenizer.tokens_normalized(&line, scratch, tokens);
                tokens.iter().map(|t| t.id.unwrap_or(NONE)).collect()
            },
        )
        .filter(|ids: &Vec<u32>| ids.len() > 1)
        .collect()
}

struct Model<'t> {
    table: &'t PairTable,
    params: Params,
    groups: Groups,
}

#[derive(Default, Clone, Copy, Serialize)]
pub struct Score {
    pub questions: u64,
    /// Correct with the dictionary prior alone (its first spelling).
    pub prior: u64,
    /// Correct with prior and table (and corrections, when given).
    pub model: u64,
}

impl Score {
    fn add(mut self, other: Score) -> Score {
        self.questions += other.questions;
        self.prior += other.prior;
        self.model += other.model;
        self
    }
}

impl Model<'_> {
    /// Utilities of every spelling of `members` for the word at `i`.
    fn utilities(
        &self,
        ids: &[u32],
        i: usize,
        members: &[u32],
        extra: &dyn Fn(u64) -> f32,
        out: &mut Vec<f32>,
    ) {
        let vocab = self.table.vocab();
        let first = vocab.cost(members[0]);
        out.clear();
        let left = i.saturating_sub(MAX_DISTANCE)..i;
        let right = i + 1..(i + 1 + MAX_DISTANCE).min(ids.len());
        for &x in members {
            let mut found = 0.0;
            for j in left.clone() {
                let c = ids[j];
                if c == NONE {
                    continue;
                }
                let k = bucket(i - j).unwrap();
                let m = self.params.multipliers[k as usize];
                if m != 0.0 {
                    found += m * (self.table.get(c, x, k) + extra(pack(c, x, k)));
                }
            }
            for j in right.clone() {
                let c = ids[j];
                if c == NONE {
                    continue;
                }
                let k = bucket(j - i).unwrap();
                let m = self.params.multipliers[k as usize];
                if m != 0.0 {
                    found += m * (self.table.get(x, c, k) + extra(pack(x, c, k)));
                }
            }
            out.push(
                -(vocab.cost(x) - first).max(0.0) / self.params.scale + self.params.lambda * found,
            );
        }
    }

    /// The runtime rule: the dictionary's first spelling stands unless
    /// another one leads it by more than the margin.
    fn decide(&self, values: &[f32]) -> usize {
        let mut best = 0;
        for (index, &value) in values.iter().enumerate() {
            if value > values[best] {
                best = index;
            }
        }
        if best != 0 && values[best] - values[0] > self.params.margin {
            best
        } else {
            0
        }
    }

    /// Score one line; with `updates`, collect the corrections it calls for.
    fn line(
        &self,
        ids: &[u32],
        extra: &dyn Fn(u64) -> f32,
        gamma: f32,
        rate: f32,
        values: &mut Vec<f32>,
        mut updates: Option<&mut Vec<(u64, f32)>>,
    ) -> Score {
        let mut score = Score::default();
        for (i, &gold) in ids.iter().enumerate() {
            if gold == NONE {
                continue;
            }
            let Some(groups) = self.groups.of.get(&gold) else {
                continue;
            };
            for &group in groups {
                let members = &self.groups.members[group as usize];
                let answer = members.iter().position(|&m| m == gold).unwrap();
                self.utilities(ids, i, members, extra, values);
                let chosen = self.decide(values);
                score.questions += 1;
                score.prior += (answer == 0) as u64;
                score.model += (chosen == answer) as u64;
                let Some(updates) = updates.as_deref_mut() else {
                    continue;
                };
                let rival = if chosen != answer {
                    chosen
                } else if gamma > 0.0 {
                    let rival = (0..members.len())
                        .filter(|&r| r != answer)
                        .max_by(|&a, &b| values[a].total_cmp(&values[b]))
                        .unwrap();
                    if values[answer] - values[rival] >= gamma {
                        continue;
                    }
                    rival
                } else {
                    continue;
                };
                let (good, bad) = (members[answer], members[rival]);
                let start = i.saturating_sub(MAX_DISTANCE);
                let stop = (i + 1 + MAX_DISTANCE).min(ids.len());
                for (j, &c) in ids[..stop].iter().enumerate().skip(start) {
                    if j == i || c == NONE {
                        continue;
                    }
                    let k = bucket(i.abs_diff(j)).unwrap();
                    let step = rate * self.params.multipliers[k as usize];
                    if step == 0.0 {
                        continue;
                    }
                    if j < i {
                        updates.push((pack(c, good, k), step));
                        updates.push((pack(c, bad, k), -step));
                    } else {
                        updates.push((pack(good, c, k), step));
                        updates.push((pack(bad, c, k), -step));
                    }
                }
            }
        }
        score
    }

    fn measure(&self, lines: &[Vec<u32>], extra: &(dyn Fn(u64) -> f32 + Sync)) -> Score {
        lines
            .par_iter()
            .map_init(Vec::new, |values, ids| {
                self.line(ids, extra, 0.0, 0.0, values, None)
            })
            .reduce(Score::default, Score::add)
    }
}

#[derive(Serialize)]
struct Report {
    groups: usize,
    train_lines: usize,
    holdout_lines: usize,
    epochs: Vec<Score>,
    holdout_before: Score,
    holdout_after: Score,
    corrections: usize,
    changed: usize,
    added: usize,
    removed: usize,
    entries: usize,
    bytes: usize,
}

pub fn train(
    table: &PairTable,
    params: Params,
    homophones: &Path,
    inputs: &[PathBuf],
    options: &TrainOptions,
    output: &Path,
) -> Result<()> {
    let started = Instant::now();
    let groups = load_groups(table, homophones, options.kana)?;
    eprintln!("{} reading groups", groups.members.len());
    let (train_text, held_text) = sample_lines(inputs, options)?;
    if train_text.is_empty() {
        bail!("no training lines sampled");
    }
    eprintln!(
        "sampled {} training / {} held-out lines ({:.2} GB) in {:.0}s",
        train_text.len(),
        held_text.len(),
        train_text.iter().map(|l| l.len() as f64).sum::<f64>() / 1e9,
        started.elapsed().as_secs_f64()
    );
    let mut train_lines = tokenize(table, train_text);
    let held_lines = tokenize(table, held_text);
    eprintln!("tokenized in {:.0}s", started.elapsed().as_secs_f64());
    let model = Model {
        table,
        params,
        groups,
    };

    let none = |_: u64| 0.0f32;
    let holdout_before = model.measure(&held_lines, &none);
    eprintln!("held-out before: {}", show(holdout_before));

    // weight, Σ step·update (for averaging)
    let mut delta: FxHashMap<u64, (f32, f32)> = FxHashMap::default();
    let mut step = 1.0f32;
    let mut epochs = Vec::new();
    for epoch in 0..options.epochs {
        // Same shuffle for the same epoch: order by a hash of index and epoch.
        let mut order: Vec<usize> = (0..train_lines.len()).collect();
        order.sort_by_key(|&i| mix(i as u64 ^ ((epoch as u64 + 1) << 40)));
        train_lines = order
            .into_iter()
            .map(|i| std::mem::take(&mut train_lines[i]))
            .collect();
        let mut total = Score::default();
        for batch in train_lines.chunks(options.batch_lines) {
            let current = |key: u64| delta.get(&key).map_or(0.0, |d| d.0);
            let (score, updates) = batch
                .par_iter()
                .map_init(Vec::new, |values, ids| {
                    let mut updates = Vec::new();
                    let score = model.line(
                        ids,
                        &current,
                        options.gamma,
                        options.rate,
                        values,
                        Some(&mut updates),
                    );
                    (score, updates)
                })
                .reduce(
                    || (Score::default(), Vec::new()),
                    |mut a, b| {
                        a.1.extend(b.1);
                        (a.0.add(b.0), a.1)
                    },
                );
            total = total.add(score);
            for (key, value) in updates {
                let entry = delta.entry(key).or_insert((0.0, 0.0));
                entry.0 += value;
                entry.1 += step * value;
            }
            step += 1.0;
        }
        eprintln!(
            "epoch {}: {} (while learning), {} corrections, {:.0}s",
            epoch + 1,
            show(total),
            delta.len(),
            started.elapsed().as_secs_f64()
        );
        epochs.push(total);
    }

    let averaged: FxHashMap<u64, f32> = delta
        .into_iter()
        .map(|(key, (w, u))| (key, w - u / step))
        .filter(|&(_, v)| v.abs() >= table.scale() / 2.0)
        .collect();
    let lookup = |key: u64| averaged.get(&key).copied().unwrap_or(0.0);
    let holdout_after = model.measure(&held_lines, &lookup);
    eprintln!("held-out after:  {}", show(holdout_after));

    let (writer, changed, added, removed) = merge(table, &averaged, options.min_new);
    let entries = writer.len();
    let bytes = writer.finish();
    fs::write(output, &bytes)?;
    let report = Report {
        groups: model.groups.members.len(),
        train_lines: train_lines.len(),
        holdout_lines: held_lines.len(),
        epochs,
        holdout_before,
        holdout_after,
        corrections: averaged.len(),
        changed,
        added,
        removed,
        entries,
        bytes: bytes.len(),
    };
    println!("{}", serde_json::to_string_pretty(&report)?);
    eprintln!(
        "wrote {} ({:.1} MB, {} entries: {changed} changed, {added} added, {removed} removed) in {:.0}s",
        output.display(),
        bytes.len() as f64 / 1e6,
        entries,
        started.elapsed().as_secs_f64()
    );
    Ok(())
}

fn show(score: Score) -> String {
    let q = score.questions.max(1) as f64;
    format!(
        "{} questions, prior {:.1}%, model {:.1}%",
        score.questions,
        score.prior as f64 * 100.0 / q,
        score.model as f64 * 100.0 / q
    )
}

/// Counted table plus corrections, in the same format. New pairs need a
/// correction of at least `min_new`.
pub fn merge(
    table: &PairTable,
    corrections: &FxHashMap<u64, f32>,
    min_new: f32,
) -> (TableWriter, usize, usize, usize) {
    let mut sorted: Vec<(u64, f32)> = corrections.iter().map(|(&k, &v)| (k, v)).collect();
    sorted.sort_unstable_by_key(|e| e.0);
    let mut writer = TableWriter::new(table.vocab(), table.scale());
    let (mut changed, mut added, mut removed) = (0, 0, 0);
    let mut cursor = 0;
    for a in 0..table.vocab().len() as u32 {
        let begin = cursor;
        while cursor < sorted.len() && unpack(sorted[cursor].0).0 == a {
            cursor += 1;
        }
        let fixes = &sorted[begin..cursor];
        let mut row = table.row(a).peekable();
        let mut f = 0;
        loop {
            let counted = row.peek().map(|&(b, k, _)| ((b << 3) | k as u32, b, k));
            let fix = fixes.get(f).map(|&(key, _)| {
                let (_, b, k) = unpack(key);
                ((b << 3) | k as u32, b, k)
            });
            match (counted, fix) {
                (None, None) => break,
                (Some((ck, b, k)), fx) if fx.is_none_or(|(fk, _, _)| ck <= fk) => {
                    let (_, _, value) = row.next().unwrap();
                    let mut weight = value;
                    if fx.is_some_and(|(fk, _, _)| fk == ck) {
                        weight += fixes[f].1;
                        f += 1;
                        changed += 1;
                        if writer.quantize(weight) == 0 {
                            removed += 1;
                        }
                    }
                    writer.push(a, b, k, weight);
                }
                (_, Some((_, b, k))) => {
                    let weight = fixes[f].1;
                    f += 1;
                    if weight.abs() >= min_new && writer.quantize(weight) != 0 {
                        writer.push(a, b, k, weight);
                        added += 1;
                    }
                }
                (Some(_), None) => unreachable!(),
            }
        }
    }
    (writer, changed, added, removed)
}

/// `ryu fit`: corrections learned on recorded cases themselves. Each case is
/// converted as at run time; when the first candidate is wrong and the right
/// one is in the pool, the pairs behind the right candidate's evidence go up
/// by `rate·m[k]` and those behind the chosen one go down (shared pairs
/// cancel). Weights are re-read once per epoch and the epochs are averaged.
/// Measure on a set that was not fitted (validation), never on the fitted one.
pub fn fit(
    table: &PairTable,
    params: Params,
    cases: &[crate::eval::Prepared],
    epochs: usize,
    rate: f32,
    min_support: usize,
    output: &Path,
) -> Result<()> {
    use ryu_core::Scorer;
    let mut corrections: FxHashMap<u64, f32> = FxHashMap::default();
    let mut sum: FxHashMap<u64, f32> = FxHashMap::default();
    // Distinct cases that updated each pair. A pair only one sentence asks for
    // memorises that sentence; --min-support keeps those out of the table.
    let mut support: FxHashMap<u64, FxHashSet<u32>> = FxHashMap::default();
    let supported = |corrections: &FxHashMap<u64, f32>,
                     support: &FxHashMap<u64, FxHashSet<u32>>| {
        corrections
            .iter()
            .filter(|(key, _)| {
                support
                    .get(key)
                    .is_some_and(|cases| cases.len() >= min_support)
            })
            .map(|(&k, &v)| (k, v))
            .collect::<FxHashMap<u64, f32>>()
    };
    for epoch in 0..epochs {
        let (writer, ..) = merge(table, &supported(&corrections, &support), 0.0);
        let current = PairTable::from_bytes(&writer.finish())?;
        let scorer = Scorer::new(&current, params);
        let (mut right, mut wrong, mut fixable) = (0, 0, 0);
        let mut updates: Vec<(u64, f32)> = Vec::new();
        for (index, prepared) in cases.iter().enumerate() {
            let case = &prepared.case;
            if case.layout.is_some()
                || prepared.spans.len() != 1
                || prepared.spans[0].pool.is_empty()
            {
                continue;
            }
            let span = &prepared.spans[0];
            let context = scorer.context(&case.spans[0].left, &case.spans[0].right);
            let (pool, order, _) = scorer.convert_pool(&span.pool, &span.slots, &context);
            let chosen = &pool[order[0]];
            if case.expected.contains(&chosen.text) {
                right += 1;
                continue;
            }
            wrong += 1;
            let Some(gold) = pool.iter().find(|c| case.expected.contains(&c.text)) else {
                continue;
            };
            fixable += 1;
            for (sign, candidate) in [(1.0, gold), (-1.0, chosen)] {
                for (a, b, k) in scorer.candidate_pairs(candidate, &context) {
                    let step = rate * params.multipliers[k as usize];
                    if step != 0.0 {
                        let key = pack(a, b, k);
                        updates.push((key, sign * step));
                        support.entry(key).or_default().insert(index as u32);
                    }
                }
            }
        }
        for (key, value) in updates {
            *corrections.entry(key).or_insert(0.0) += value;
        }
        corrections.retain(|_, v| v.abs() > 1e-6);
        for (&key, &value) in &corrections {
            *sum.entry(key).or_insert(0.0) += value;
        }
        eprintln!(
            "epoch {}: {right}/{} right ({:.1}%), {wrong} wrong of which {fixable} in the pool; {} corrections",
            epoch + 1,
            right + wrong,
            right as f64 * 100.0 / (right + wrong).max(1) as f64,
            corrections.len()
        );
    }
    let averaged: FxHashMap<u64, f32> = sum
        .into_iter()
        .map(|(k, v)| (k, v / epochs as f32))
        .collect();
    let averaged = supported(&averaged, &support);
    let (writer, changed, added, removed) = merge(table, &averaged, 0.0);
    let entries = writer.len();
    let bytes = writer.finish();
    fs::write(output, &bytes)?;
    eprintln!(
        "wrote {} ({:.1} MB, {entries} entries: {changed} changed, {added} added, {removed} removed)",
        output.display(),
        bytes.len() as f64 / 1e6
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use ryu_core::vocab::{Vocab, VocabEntry};

    #[test]
    fn merge_adds_and_changes_in_order() {
        let vocab = Vocab::build(
            ["a", "b", "c", "d"]
                .iter()
                .map(|s| VocabEntry {
                    surface: s.to_string(),
                    cost: 1.0,
                    flags: 1,
                })
                .collect(),
        )
        .unwrap();
        let mut writer = TableWriter::new(&vocab, 1.0 / 16.0);
        writer.push(0, 1, 0, 1.0);
        writer.push(0, 3, 2, -1.0);
        writer.push(2, 1, 1, 0.5);
        let table = PairTable::from_bytes(&writer.finish()).unwrap();
        let mut fixes = FxHashMap::default();
        fixes.insert(pack(0, 1, 0), 0.5); // change
        fixes.insert(pack(0, 2, 0), 1.0); // add
        fixes.insert(pack(0, 3, 2), 1.0); // cancel to zero
        fixes.insert(pack(1, 0, 3), 0.1); // too small to add
        let (writer, changed, added, removed) = merge(&table, &fixes, 0.25);
        assert_eq!((changed, added, removed), (2, 1, 1));
        let merged = PairTable::from_bytes(&writer.finish()).unwrap();
        assert_eq!(merged.get(0, 1, 0), 1.5);
        assert_eq!(merged.get(0, 2, 0), 1.0);
        assert_eq!(merged.get(0, 3, 2), 0.0);
        assert_eq!(merged.get(1, 0, 3), 0.0);
        assert_eq!(merged.get(2, 1, 1), 0.5);
    }
}
