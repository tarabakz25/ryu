//! Counting pass: c(a, b, k) for ordered pairs within one paragraph where
//! either word is a homophone, plus the marginals PMI needs.
//!
//! Workers keep a hash map each and spill sorted runs, range-partitioned by
//! the left word, when it fills. `merge` then sums each partition in memory,
//! so concatenating partitions gives the (a, b, k) order the table needs.

use anyhow::{Context as _, Result, bail};
use rustc_hash::FxHashMap;
use ryu_core::bucket::{BUCKETS, MAX_DISTANCE, bucket};
use ryu_core::tokenizer::{Scratch, Token};
use ryu_core::{Tokenizer, Vocab};
use std::fs::{self, File};
use std::io::{BufRead, BufReader, BufWriter, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::time::Instant;

pub const NONE: u32 = u32::MAX;

#[inline]
pub fn pack(a: u32, b: u32, k: u8) -> u64 {
    ((a as u64) << 24) | ((b as u64) << 3) | k as u64
}

#[inline]
pub fn unpack(key: u64) -> (u32, u32, u8) {
    (
        (key >> 24) as u32,
        ((key >> 3) & 0x1F_FFFF) as u32,
        (key & 7) as u8,
    )
}

pub fn partition_of(a: u32, vocab_len: usize, partitions: usize) -> usize {
    (a as usize * partitions) / vocab_len
}

fn put_varint(out: &mut Vec<u8>, mut value: u64) {
    while value >= 0x80 {
        out.push((value as u8) | 0x80);
        value >>= 7;
    }
    out.push(value as u8);
}

fn get_varint(input: &mut impl Read) -> Result<Option<u64>> {
    let mut value = 0u64;
    let mut shift = 0;
    let mut byte = [0u8];
    loop {
        if input.read(&mut byte)? == 0 {
            if shift == 0 {
                return Ok(None);
            }
            bail!("truncated varint");
        }
        value |= ((byte[0] & 0x7F) as u64) << shift;
        if byte[0] < 0x80 {
            return Ok(Some(value));
        }
        shift += 7;
        if shift > 63 {
            bail!("varint overflow");
        }
    }
}

/// Sorted (key, count) pairs, delta-coded varints in a zstd stream.
pub fn write_pairs(path: &Path, pairs: &[(u64, u32)]) -> Result<()> {
    let mut encoder = zstd::Encoder::new(BufWriter::new(File::create(path)?), 3)?;
    let mut buffer = Vec::with_capacity(1 << 20);
    let mut previous = 0u64;
    for &(key, count) in pairs {
        put_varint(&mut buffer, key - previous);
        put_varint(&mut buffer, count as u64);
        previous = key;
        if buffer.len() >= 1 << 20 {
            encoder.write_all(&buffer)?;
            buffer.clear();
        }
    }
    encoder.write_all(&buffer)?;
    encoder.finish()?.flush()?;
    Ok(())
}

pub fn read_pairs(path: &Path, mut visit: impl FnMut(u64, u32)) -> Result<()> {
    let mut decoder = BufReader::with_capacity(1 << 20, zstd::Decoder::new(File::open(path)?)?);
    let mut key = 0u64;
    while let Some(delta) = get_varint(&mut decoder)? {
        key += delta;
        let count = get_varint(&mut decoder)?.context("pair without count")?;
        visit(key, count as u32);
    }
    Ok(())
}

/// Marginals over every counted pair (both words usable), not only homophone pairs.
pub struct Marginals {
    pub left: Vec<u64>,
    pub right: Vec<u64>,
    pub total: [u64; BUCKETS],
    pub unigram: Vec<u64>,
    pub tokens: u64,
    pub unknown: u64,
}

impl Marginals {
    pub fn new(vocab_len: usize) -> Self {
        Self {
            left: vec![0; vocab_len * BUCKETS],
            right: vec![0; vocab_len * BUCKETS],
            total: [0; BUCKETS],
            unigram: vec![0; vocab_len],
            tokens: 0,
            unknown: 0,
        }
    }

    fn add(&mut self, other: &Marginals) {
        for (a, b) in self.left.iter_mut().zip(&other.left) {
            *a += b;
        }
        for (a, b) in self.right.iter_mut().zip(&other.right) {
            *a += b;
        }
        for (a, b) in self.unigram.iter_mut().zip(&other.unigram) {
            *a += b;
        }
        for k in 0..BUCKETS {
            self.total[k] += other.total[k];
        }
        self.tokens += other.tokens;
        self.unknown += other.unknown;
    }

    pub fn save(&self, path: &Path) -> Result<()> {
        let mut out = BufWriter::new(File::create(path)?);
        out.write_all(b"RYUMARG1")?;
        out.write_all(&(self.unigram.len() as u64).to_le_bytes())?;
        out.write_all(&self.tokens.to_le_bytes())?;
        out.write_all(&self.unknown.to_le_bytes())?;
        for value in self
            .total
            .iter()
            .chain(&self.left)
            .chain(&self.right)
            .chain(&self.unigram)
        {
            out.write_all(&value.to_le_bytes())?;
        }
        out.flush()?;
        Ok(())
    }

    pub fn load(path: &Path) -> Result<Self> {
        let data = fs::read(path)?;
        if data.len() < 32 || &data[..8] != b"RYUMARG1" {
            bail!("{} is not a marginals file", path.display());
        }
        let word = |i: usize| u64::from_le_bytes(data[8 + 8 * i..16 + 8 * i].try_into().unwrap());
        let n = word(0) as usize;
        if data.len() != 8 + 8 * (3 + BUCKETS + 2 * n * BUCKETS + n) {
            bail!("marginals file size does not match its header");
        }
        let mut cursor = 3;
        let mut take = |count: usize| {
            let values: Vec<u64> = (cursor..cursor + count).map(word).collect();
            cursor += count;
            values
        };
        let total = take(BUCKETS).try_into().unwrap();
        let left = take(n * BUCKETS);
        let right = take(n * BUCKETS);
        let unigram = take(n);
        Ok(Self {
            left,
            right,
            total,
            unigram,
            tokens: word(1),
            unknown: word(2),
        })
    }
}

pub struct CountOptions {
    pub output: PathBuf,
    pub partitions: usize,
    pub flush_entries: usize,
    pub threads: usize,
    /// Non-homophone words beyond this frequency rank never pair.
    pub context_top: usize,
    /// Function words never pair (they still occupy positions).
    pub skip_function: bool,
    pub max_bytes: Option<u64>,
}

struct Worker<'v> {
    id: usize,
    tokenizer: Tokenizer<'v>,
    usable: &'v [bool],
    homophone: &'v [bool],
    scratch: Scratch,
    tokens: Vec<Token>,
    ids: Vec<u32>,
    map: FxHashMap<u64, u32>,
    marginals: Marginals,
    runs: usize,
    options: &'v CountOptions,
    vocab_len: usize,
}

impl Worker<'_> {
    fn line(&mut self, line: &str) {
        self.tokenizer
            .tokens_normalized(line, &mut self.scratch, &mut self.tokens);
        self.ids.clear();
        for token in &self.tokens {
            self.marginals.tokens += 1;
            match token.id {
                Some(id) => {
                    self.marginals.unigram[id as usize] += 1;
                    self.ids
                        .push(if self.usable[id as usize] { id } else { NONE });
                }
                None => {
                    self.marginals.unknown += 1;
                    self.ids.push(NONE);
                }
            }
        }
        for i in 1..self.ids.len() {
            let b = self.ids[i];
            if b == NONE {
                continue;
            }
            let b_homophone = self.homophone[b as usize];
            for j in i.saturating_sub(MAX_DISTANCE)..i {
                let a = self.ids[j];
                if a == NONE {
                    continue;
                }
                let k = bucket(i - j).unwrap();
                self.marginals.left[a as usize * BUCKETS + k as usize] += 1;
                self.marginals.right[b as usize * BUCKETS + k as usize] += 1;
                self.marginals.total[k as usize] += 1;
                if b_homophone || self.homophone[a as usize] {
                    *self.map.entry(pack(a, b, k)).or_insert(0) += 1;
                }
            }
        }
        if self.map.len() >= self.options.flush_entries {
            self.flush().expect("spill counts");
        }
    }

    fn flush(&mut self) -> Result<()> {
        if self.map.is_empty() {
            return Ok(());
        }
        let mut pairs: Vec<(u64, u32)> = self.map.drain().collect();
        pairs.sort_unstable_by_key(|&(key, _)| key);
        let partitions = self.options.partitions;
        let mut start = 0;
        while start < pairs.len() {
            let part = partition_of(unpack(pairs[start].0).0, self.vocab_len, partitions);
            let mut end = start;
            while end < pairs.len()
                && partition_of(unpack(pairs[end].0).0, self.vocab_len, partitions) == part
            {
                end += 1;
            }
            let directory = self.options.output.join("runs").join(format!("p{part:03}"));
            fs::create_dir_all(&directory)?;
            write_pairs(
                &directory.join(format!("w{:02}-{:05}.zst", self.id, self.runs)),
                &pairs[start..end],
            )?;
            start = end;
        }
        self.runs += 1;
        self.map.shrink_to(self.options.flush_entries / 2);
        Ok(())
    }
}

pub fn count(vocab: &Vocab, inputs: &[PathBuf], options: &CountOptions) -> Result<()> {
    if options.output.join("runs").exists() {
        bail!(
            "{} already has runs; remove it first",
            options.output.display()
        );
    }
    fs::create_dir_all(&options.output)?;
    let n = vocab.len();
    let homophone: Vec<bool> = (0..n as u32).map(|id| vocab.is_homophone(id)).collect();
    // Frequency rank by segmentation cost (lower cost = more frequent).
    let mut order: Vec<u32> = (0..n as u32).collect();
    order.sort_by(|&a, &b| vocab.cost(a).total_cmp(&vocab.cost(b)));
    let mut usable = homophone.clone();
    for &id in order.iter().take(options.context_top) {
        usable[id as usize] = true;
    }
    if options.skip_function {
        for id in 0..n as u32 {
            if vocab.is_function(id) && !vocab.is_homophone(id) {
                usable[id as usize] = false;
            }
        }
    }
    eprintln!(
        "vocab {n}, homophones {}, usable {}",
        homophone.iter().filter(|&&h| h).count(),
        usable.iter().filter(|&&u| u).count()
    );

    let (sender, receiver) = mpsc::sync_channel::<Vec<String>>(options.threads * 2);
    let receiver = Arc::new(Mutex::new(receiver));
    let bytes_read = Arc::new(AtomicU64::new(0));
    let started = Instant::now();
    let total = std::thread::scope(|scope| -> Result<Marginals> {
        let mut handles = Vec::new();
        for id in 0..options.threads {
            let receiver = Arc::clone(&receiver);
            let (usable, homophone) = (&usable, &homophone);
            handles.push(scope.spawn(move || -> Result<Marginals> {
                let mut worker = Worker {
                    id,
                    tokenizer: Tokenizer::new(vocab),
                    usable,
                    homophone,
                    scratch: Scratch::default(),
                    tokens: Vec::new(),
                    ids: Vec::new(),
                    map: FxHashMap::default(),
                    marginals: Marginals::new(n),
                    runs: 0,
                    options,
                    vocab_len: n,
                };
                loop {
                    let batch = match receiver.lock().unwrap().recv() {
                        Ok(batch) => batch,
                        Err(_) => break,
                    };
                    for line in &batch {
                        worker.line(line);
                    }
                }
                worker.flush()?;
                Ok(worker.marginals)
            }));
        }
        let mut batch = Vec::with_capacity(4096);
        let mut batch_bytes = 0usize;
        let mut last_report = Instant::now();
        'files: for path in inputs {
            let reader: Box<dyn Read> = if path.extension().is_some_and(|e| e == "zst") {
                Box::new(zstd::Decoder::new(File::open(path)?)?)
            } else {
                Box::new(File::open(path)?)
            };
            for line in BufReader::with_capacity(1 << 20, reader).lines() {
                let line = line.with_context(|| format!("read {}", path.display()))?;
                if line.is_empty() {
                    continue;
                }
                let read = bytes_read.fetch_add(line.len() as u64 + 1, Ordering::Relaxed)
                    + line.len() as u64
                    + 1;
                batch_bytes += line.len();
                batch.push(line);
                if batch_bytes >= 1 << 21 {
                    sender.send(std::mem::replace(&mut batch, Vec::with_capacity(4096)))?;
                    batch_bytes = 0;
                }
                if last_report.elapsed().as_secs() >= 30 {
                    let seconds = started.elapsed().as_secs_f64();
                    eprintln!(
                        "{:.2} GB in {:.0}s ({:.1} MB/s)",
                        read as f64 / 1e9,
                        seconds,
                        read as f64 / 1e6 / seconds
                    );
                    last_report = Instant::now();
                }
                if options.max_bytes.is_some_and(|max| read >= max) {
                    break 'files;
                }
            }
        }
        sender.send(batch)?;
        drop(sender);
        let mut total = Marginals::new(n);
        for handle in handles {
            total.add(&handle.join().expect("worker panicked")?);
        }
        Ok(total)
    })?;
    total.save(&options.output.join("marginals.bin"))?;
    let seconds = started.elapsed().as_secs_f64();
    let read = bytes_read.load(Ordering::Relaxed);
    eprintln!(
        "counted {:.2} GB, {} tokens ({:.2}% unknown) in {:.0}s",
        read as f64 / 1e9,
        total.tokens,
        100.0 * total.unknown as f64 / total.tokens.max(1) as f64,
        seconds
    );
    let meta = serde_json::json!({
        "bytes": read, "tokens": total.tokens, "unknown": total.unknown, "seconds": seconds,
        "partitions": options.partitions, "context_top": options.context_top, "skip_function": options.skip_function,
        "inputs": inputs.iter().map(|p| p.display().to_string()).collect::<Vec<_>>(),
    });
    fs::write(
        options.output.join("count.json"),
        serde_json::to_string_pretty(&meta)?,
    )?;
    Ok(())
}

/// Sum each partition's runs, keep counts ≥ `min_count`, write `merged/pNNN.zst`.
pub fn merge(directory: &Path, min_count: u32, parallel: usize, keep_runs: bool) -> Result<()> {
    let runs = directory.join("runs");
    let merged = directory.join("merged");
    fs::create_dir_all(&merged)?;
    let mut parts: Vec<PathBuf> = fs::read_dir(&runs)?
        .map(|e| e.map(|e| e.path()))
        .collect::<Result<_, _>>()?;
    parts.sort();
    let kept = AtomicU64::new(0);
    let seen = AtomicU64::new(0);
    let pool = rayon::ThreadPoolBuilder::new()
        .num_threads(parallel)
        .build()?;
    pool.install(|| {
        use rayon::prelude::*;
        parts.par_iter().try_for_each(|part| -> Result<()> {
            let mut map: FxHashMap<u64, u32> = FxHashMap::default();
            let mut files: Vec<PathBuf> = fs::read_dir(part)?
                .map(|e| e.map(|e| e.path()))
                .collect::<Result<_, _>>()?;
            files.sort();
            for file in &files {
                read_pairs(file, |key, count| {
                    let slot = map.entry(key).or_insert(0);
                    *slot = slot.saturating_add(count);
                })?;
            }
            seen.fetch_add(map.len() as u64, Ordering::Relaxed);
            let mut pairs: Vec<(u64, u32)> =
                map.into_iter().filter(|&(_, c)| c >= min_count).collect();
            pairs.sort_unstable_by_key(|&(key, _)| key);
            kept.fetch_add(pairs.len() as u64, Ordering::Relaxed);
            let name = part.file_name().unwrap().to_string_lossy().to_string();
            write_pairs(&merged.join(format!("{name}.zst")), &pairs)?;
            if !keep_runs {
                fs::remove_dir_all(part)?;
            }
            Ok(())
        })
    })?;
    eprintln!(
        "merged {} distinct pairs, kept {} with count >= {min_count}",
        seen.load(Ordering::Relaxed),
        kept.load(Ordering::Relaxed)
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keys_and_varints_round_trip() {
        let key = pack(1_500_000, 2_000_000, 5);
        assert_eq!(unpack(key), (1_500_000, 2_000_000, 5));
        assert!(pack(1, 0, 0) > pack(0, 2_000_000, 7));
        let directory = std::env::temp_dir().join(format!("ryu-pairs-{}", std::process::id()));
        fs::create_dir_all(&directory).unwrap();
        let path = directory.join("p.zst");
        let pairs = vec![(3u64, 1u32), (300, 70000), (u64::from(u32::MAX) * 4, 2)];
        write_pairs(&path, &pairs).unwrap();
        let mut back = Vec::new();
        read_pairs(&path, |k, c| back.push((k, c))).unwrap();
        assert_eq!(back, pairs);
        fs::remove_dir_all(directory).unwrap();
    }
}
