//! `ryu vocab` and `ryu table`.

use crate::count::{Marginals, read_pairs, unpack};
use anyhow::{Context as _, Result, bail};
use rustc_hash::FxHashMap;
use ryu_core::bucket::{BUCKETS, WIDTHS};
use ryu_core::normalize::normalize;
use ryu_core::table::{DEFAULT_SCALE, TableWriter};
use ryu_core::vocab::{FLAG_FUNCTION, FLAG_HOMOPHONE, Vocab, VocabEntry};
use std::fs;
use std::path::{Path, PathBuf};

/// Vocabulary from surface counts (`surface\tcount\tfunction`) and the homophone list
/// (`surface\treading\tgroup`). Unseen homophones get the cost of half a count.
pub fn vocab(
    counts: &Path,
    homophones: &Path,
    top: usize,
    extra: &[PathBuf],
    output: &Path,
) -> Result<()> {
    let mut frequency: FxHashMap<String, u64> = FxHashMap::default();
    let mut function: FxHashMap<String, bool> = FxHashMap::default();
    for line in fs::read_to_string(counts)
        .with_context(|| format!("read {}", counts.display()))?
        .lines()
    {
        let mut fields = line.split('\t');
        let (Some(surface), Some(count)) = (fields.next(), fields.next()) else {
            continue;
        };
        let functional = fields.next().is_some_and(|f| f.trim() == "1");
        let surface = normalize(surface);
        if surface.is_empty() || surface.chars().any(char::is_whitespace) {
            continue;
        }
        // Folded spellings share one entry; the first (most frequent) decides.
        function.entry(surface.clone()).or_insert(functional);
        *frequency.entry(surface).or_insert(0) += count.trim().parse::<u64>().unwrap_or(0);
    }
    let total: u64 = frequency.values().sum();
    if total == 0 {
        bail!("no counts in {}", counts.display());
    }
    let mut ranked: Vec<(String, u64)> = frequency.into_iter().collect();
    ranked.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    let cost = |count: f64| -((count / total as f64).ln()) as f32;
    let mut entries: Vec<VocabEntry> = ranked
        .iter()
        .take(top)
        .map(|(s, c)| VocabEntry {
            surface: s.clone(),
            cost: cost(*c as f64),
            flags: if function.get(s).copied().unwrap_or(false) {
                FLAG_FUNCTION
            } else {
                0
            },
        })
        .collect();
    let known: FxHashMap<&str, u64> = ranked.iter().map(|(s, c)| (s.as_str(), *c)).collect();
    let mut homophone_count = 0;
    for line in fs::read_to_string(homophones)?.lines() {
        let Some(surface) = line.split('\t').next() else {
            continue;
        };
        let surface = normalize(surface);
        if surface.is_empty() || surface.chars().any(char::is_whitespace) {
            continue;
        }
        let count = known.get(surface.as_str()).copied().unwrap_or(0) as f64;
        entries.push(VocabEntry {
            cost: cost(count.max(0.5)),
            surface,
            flags: FLAG_HOMOPHONE,
        });
        homophone_count += 1;
    }
    for path in extra {
        for line in fs::read_to_string(path)?.lines() {
            let Some(surface) = line.split('\t').next() else {
                continue;
            };
            let surface = normalize(surface);
            if surface.is_empty() || surface.chars().any(char::is_whitespace) {
                continue;
            }
            let count = known.get(surface.as_str()).copied().unwrap_or(0) as f64;
            entries.push(VocabEntry {
                cost: cost(count.max(0.5)),
                surface,
                flags: 0,
            });
        }
    }
    let vocab = Vocab::build(entries)?;
    vocab.save(output)?;
    let flagged = (0..vocab.len() as u32)
        .filter(|&id| vocab.is_homophone(id))
        .count();
    let functional = (0..vocab.len() as u32)
        .filter(|&id| vocab.is_function(id) && !vocab.is_homophone(id))
        .count();
    eprintln!(
        "vocab {} entries ({} homophone lines, {} flagged, {} function words) -> {}",
        vocab.len(),
        homophone_count,
        flagged,
        functional,
        output.display()
    );
    Ok(())
}

pub struct TableOptions {
    pub min_count: u32,
    /// Shrinkage n/(n+k0).
    pub k0: f64,
    /// Smallest |T| kept.
    pub epsilon: f64,
    pub scale: f32,
}

impl Default for TableOptions {
    fn default() -> Self {
        Self {
            min_count: 5,
            k0: 10.0,
            epsilon: 0.5,
            scale: DEFAULT_SCALE,
        }
    }
}

/// PMI with shrinkage: log(c(a,b,k)·c(·,·,k) / (c(a,·,k)·c(·,b,k))) · n/(n+k0).
pub fn weight(count: u64, left: u64, right: u64, total: u64, k0: f64) -> f64 {
    let pmi = ((count as f64) * (total as f64) / ((left as f64) * (right as f64))).ln();
    pmi * count as f64 / (count as f64 + k0)
}

pub fn table(
    vocab_path: &Path,
    counts: &Path,
    options: &TableOptions,
    output: &Path,
) -> Result<()> {
    let vocab = Vocab::load(vocab_path)?;
    let marginals = Marginals::load(&counts.join("marginals.bin"))?;
    if marginals.unigram.len() != vocab.len() {
        bail!("marginals were counted with a different vocabulary");
    }
    let mut parts: Vec<PathBuf> = fs::read_dir(counts.join("merged"))?
        .map(|e| e.map(|e| e.path()))
        .collect::<Result<_, _>>()?;
    parts.sort();
    if parts.is_empty() {
        bail!("no merged partitions; run `ryu merge` first");
    }
    let mut writer = TableWriter::new(&vocab, options.scale);
    let mut seen = 0u64;
    let mut kept_by_bucket = [0u64; BUCKETS];
    let mut positive = 0u64;
    for part in &parts {
        read_pairs(part, |key, count| {
            seen += 1;
            if count < options.min_count {
                return;
            }
            let (a, b, k) = unpack(key);
            let left = marginals.left[a as usize * BUCKETS + k as usize];
            let right = marginals.right[b as usize * BUCKETS + k as usize];
            let value = weight(
                count as u64,
                left,
                right,
                marginals.total[k as usize],
                options.k0,
            );
            if value.abs() < options.epsilon {
                return;
            }
            let before = writer.len();
            writer.push(a, b, k, value as f32);
            if writer.len() > before {
                kept_by_bucket[k as usize] += 1;
                positive += (value > 0.0) as u64;
            }
        })?;
    }
    let kept = writer.len();
    let bytes = writer.finish();
    fs::write(output, &bytes)?;
    eprintln!(
        "{} pairs read, {} kept ({} positive), by bucket {:?} (widths {:?}); {:.1} MB -> {}",
        seen,
        kept,
        positive,
        kept_by_bucket,
        WIDTHS,
        bytes.len() as f64 / 1e6,
        output.display()
    );
    Ok(())
}

/// Drop entries that cannot change a choice: an entry about homophone x is
/// kept only if some rival of x (another spelling in one of its groups)
/// scores the same context differently by at least `delta`. Rivals absent
/// from the table score 0. Entries about words without rivals are dropped,
/// except English words (their rival is a Japanese reading outside H).
pub fn prune(input: &Path, homophones: &Path, delta: f32, output: &Path) -> Result<()> {
    use rayon::prelude::*;
    let table = ryu_core::PairTable::load(input)?;
    let vocab = table.vocab();
    let n = vocab.len();
    let mut groups: FxHashMap<String, Vec<u32>> = FxHashMap::default();
    let mut english = vec![false; n];
    for line in fs::read_to_string(homophones)?.lines() {
        let fields: Vec<&str> = line.split('\t').collect();
        let (Some(surface), Some(group)) = (fields.first(), fields.get(2)) else {
            continue;
        };
        let Some(id) = vocab.get(&normalize(surface)) else {
            continue;
        };
        if group.starts_with("en:") {
            english[id as usize] = true;
        } else {
            groups.entry((*group).to_string()).or_default().push(id);
        }
    }
    let mut rivals: Vec<Vec<u32>> = vec![Vec::new(); n];
    for members in groups.values() {
        for &x in members {
            rivals[x as usize].extend(members.iter().copied().filter(|&r| r != x));
        }
    }
    for list in &mut rivals {
        list.sort_unstable();
        list.dedup();
    }
    let rows: Vec<Vec<(u32, u8, f32)>> = (0..n as u32)
        .into_par_iter()
        .map(|a| {
            table
                .row(a)
                .filter(|&(b, k, v)| {
                    let differs_b = rivals[b as usize]
                        .iter()
                        .any(|&r| (v - table.get(a, r, k)).abs() >= delta);
                    let differs_a = rivals[a as usize]
                        .iter()
                        .any(|&r| (v - table.get(r, b, k)).abs() >= delta);
                    differs_a || differs_b || english[a as usize] || english[b as usize]
                })
                .collect()
        })
        .collect();
    let mut writer = TableWriter::new(vocab, table.scale());
    for (a, row) in rows.iter().enumerate() {
        for &(b, k, v) in row {
            writer.push(a as u32, b, k, v);
        }
    }
    let kept = writer.len();
    let bytes = writer.finish();
    fs::write(output, &bytes)?;
    eprintln!(
        "{} -> {} entries; {:.1} MB -> {}",
        table.len(),
        kept,
        bytes.len() as f64 / 1e6,
        output.display()
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pmi_and_shrinkage() {
        // Independent: count = left·right/total gives zero.
        assert!(weight(10, 100, 1000, 10_000, 0.0).abs() < 1e-12);
        // Twice as often as chance: ln 2, shrunk by n/(n+k0).
        let w = weight(20, 100, 1000, 10_000, 10.0);
        assert!((w - 2f64.ln() * 20.0 / 30.0).abs() < 1e-12);
        assert!(weight(5, 100, 1000, 10_000, 0.0) < 0.0);
    }
}
