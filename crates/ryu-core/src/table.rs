//! The pair table: T[a, b, k] for word a followed by word b at distance bucket k.
//!
//! Layout (`RYUPAIR1`): vocabulary section, then a CSR over left words. Each
//! row holds `b << 3 | k` keys (24-bit little-endian on disk) in ascending
//! order, then i8 weights in units of `scale`. A SHA-256 of the whole body
//! closes the file.

use crate::binio::{self, FormatError, Reader};
use crate::bucket::BUCKETS;
use crate::vocab::Vocab;

const MAGIC: &[u8; 8] = b"RYUPAIR1";
/// Default quantisation step: weights are stored as round(T / scale).
pub const DEFAULT_SCALE: f32 = 1.0 / 16.0;

pub struct PairTable {
    vocab: Vocab,
    rows: Vec<u32>,
    keys: Vec<u32>,
    values: Vec<i8>,
    scale: f32,
}

#[inline]
fn key(b: u32, k: u8) -> u32 {
    (b << 3) | k as u32
}

impl PairTable {
    pub fn vocab(&self) -> &Vocab {
        &self.vocab
    }

    pub fn len(&self) -> usize {
        self.keys.len()
    }

    pub fn is_empty(&self) -> bool {
        self.keys.is_empty()
    }

    pub fn scale(&self) -> f32 {
        self.scale
    }

    /// T[a, b, k]; zero when the pair was never kept.
    #[inline]
    pub fn get(&self, a: u32, b: u32, k: u8) -> f32 {
        let (start, end) = (
            self.rows[a as usize] as usize,
            self.rows[a as usize + 1] as usize,
        );
        let row = &self.keys[start..end];
        match row.binary_search(&key(b, k)) {
            Ok(index) => self.values[start + index] as f32 * self.scale,
            Err(_) => 0.0,
        }
    }

    /// All buckets of one pair at once (one binary search).
    pub fn get_all(&self, a: u32, b: u32) -> [f32; BUCKETS] {
        let (start, end) = (
            self.rows[a as usize] as usize,
            self.rows[a as usize + 1] as usize,
        );
        let row = &self.keys[start..end];
        let mut out = [0.0; BUCKETS];
        let mut index = row.partition_point(|&k| k < key(b, 0));
        while index < row.len() && row[index] >> 3 == b {
            out[(row[index] & 7) as usize] = self.values[start + index] as f32 * self.scale;
            index += 1;
        }
        out
    }

    /// Entries of one left word: (b, k, weight).
    pub fn row(&self, a: u32) -> impl Iterator<Item = (u32, u8, f32)> + '_ {
        let (start, end) = (
            self.rows[a as usize] as usize,
            self.rows[a as usize + 1] as usize,
        );
        (start..end).map(move |i| {
            (
                self.keys[i] >> 3,
                (self.keys[i] & 7) as u8,
                self.values[i] as f32 * self.scale,
            )
        })
    }

    pub fn load(path: &std::path::Path) -> Result<Self, FormatError> {
        Self::from_bytes(&std::fs::read(path)?)
    }

    pub fn from_bytes(data: &[u8]) -> Result<Self, FormatError> {
        let body = binio::unseal(data)?;
        let mut reader = Reader::new(body);
        if reader.bytes(8)? != MAGIC {
            return Err(FormatError::Magic("RYUPAIR1"));
        }
        if reader.u32()? != 1 {
            return Err(FormatError::Invalid("table version"));
        }
        let scale = f32::from_bits(reader.u32()?);
        let count = reader.u32()? as usize;
        let vocab = Vocab::read_section(&mut reader)?;
        let rows = reader.u32s(vocab.len() + 1)?;
        let keys: Vec<u32> = reader
            .bytes(count.checked_mul(3).ok_or(FormatError::Invalid("count"))?)?
            .as_chunks::<3>()
            .0
            .iter()
            .map(|&[a, b, c]| u32::from_le_bytes([a, b, c, 0]))
            .collect();
        let values = reader.bytes(count)?.iter().map(|&b| b as i8).collect();
        let n = vocab.len() as u32;
        let valid = scale.is_finite()
            && scale > 0.0
            && rows[0] == 0
            && rows[vocab.len()] as usize == count
            && rows.windows(2).all(|w| {
                w[0] <= w[1]
                    && keys[w[0] as usize..w[1] as usize]
                        .windows(2)
                        .all(|p| p[0] < p[1])
                    && keys[w[0] as usize..w[1] as usize]
                        .iter()
                        .all(|&k| k >> 3 < n && (k & 7) < BUCKETS as u32)
            });
        if !valid {
            return Err(FormatError::Invalid("table contents"));
        }
        Ok(Self {
            vocab,
            rows,
            keys,
            values,
            scale,
        })
    }
}

/// Streams sorted entries into a table file.
pub struct TableWriter {
    vocab_section: Vec<u8>,
    vocab_len: usize,
    rows: Vec<u32>,
    keys: Vec<u32>,
    values: Vec<i8>,
    scale: f32,
    last: Option<(u32, u32)>,
}

impl TableWriter {
    pub fn new(vocab: &Vocab, scale: f32) -> Self {
        let mut vocab_section = Vec::new();
        vocab.write_section(&mut vocab_section);
        Self {
            vocab_section,
            vocab_len: vocab.len(),
            rows: vec![0],
            keys: Vec::new(),
            values: Vec::new(),
            scale,
            last: None,
        }
    }

    pub fn quantize(&self, weight: f32) -> i8 {
        (weight / self.scale).round().clamp(-127.0, 127.0) as i8
    }

    /// Entries must arrive sorted by (a, b, k). Weights that quantise to zero are skipped.
    pub fn push(&mut self, a: u32, b: u32, k: u8, weight: f32) {
        let q = self.quantize(weight);
        if q == 0 {
            return;
        }
        let entry = (a, key(b, k));
        assert!(
            self.last.is_none_or(|last| last < entry),
            "table entries out of order"
        );
        assert!(
            (a as usize) < self.vocab_len
                && (b as usize) < self.vocab_len
                && (k as usize) < BUCKETS
        );
        assert!(b < 1 << 21, "24-bit keys hold at most 2^21 words");
        self.last = Some(entry);
        while self.rows.len() <= a as usize {
            self.rows.push(self.keys.len() as u32);
        }
        self.keys.push(entry.1);
        self.values.push(q);
    }

    pub fn len(&self) -> usize {
        self.keys.len()
    }

    pub fn is_empty(&self) -> bool {
        self.keys.is_empty()
    }

    pub fn finish(mut self) -> Vec<u8> {
        while self.rows.len() <= self.vocab_len {
            self.rows.push(self.keys.len() as u32);
        }
        let mut buffer = Vec::with_capacity(
            self.vocab_section.len() + self.keys.len() * 5 + self.rows.len() * 4 + 64,
        );
        buffer.extend_from_slice(MAGIC);
        binio::put_u32(&mut buffer, 1);
        binio::put_u32(&mut buffer, self.scale.to_bits());
        binio::put_u32(&mut buffer, self.keys.len() as u32);
        buffer.extend_from_slice(&self.vocab_section);
        for &row in &self.rows {
            binio::put_u32(&mut buffer, row);
        }
        for &k in &self.keys {
            buffer.extend_from_slice(&k.to_le_bytes()[..3]);
        }
        buffer.extend(self.values.iter().map(|&v| v as u8));
        binio::seal(&mut buffer);
        buffer
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::vocab::VocabEntry;

    #[test]
    fn write_read_lookup() {
        let vocab = Vocab::build(
            ["a", "b", "c"]
                .iter()
                .map(|s| VocabEntry {
                    surface: (*s).into(),
                    cost: 1.0,
                    flags: 0,
                })
                .collect(),
        )
        .unwrap();
        let mut writer = TableWriter::new(&vocab, DEFAULT_SCALE);
        writer.push(0, 1, 0, 1.5);
        writer.push(0, 1, 5, -0.5);
        writer.push(0, 2, 2, 0.01); // quantises to zero: dropped
        writer.push(2, 0, 3, 7.9);
        assert_eq!(writer.len(), 3);
        let bytes = writer.finish();
        let table = PairTable::from_bytes(&bytes).unwrap();
        assert_eq!(table.get(0, 1, 0), 1.5);
        assert_eq!(table.get(0, 1, 5), -0.5);
        assert_eq!(table.get(0, 2, 2), 0.0);
        assert_eq!(table.get(1, 0, 0), 0.0);
        assert_eq!(table.get(2, 0, 3), 7.875);
        assert_eq!(table.get_all(0, 1), [1.5, 0.0, 0.0, 0.0, 0.0, -0.5]);
        assert_eq!(table.vocab().surface(2), "c");

        let mut broken = bytes.clone();
        let middle = broken.len() / 2;
        broken[middle] ^= 0x40;
        assert!(PairTable::from_bytes(&broken).is_err());
    }

    #[test]
    #[should_panic(expected = "out of order")]
    fn rejects_unsorted_entries() {
        let vocab = Vocab::build(
            ["a", "b"]
                .iter()
                .map(|s| VocabEntry {
                    surface: (*s).into(),
                    cost: 1.0,
                    flags: 0,
                })
                .collect(),
        )
        .unwrap();
        let mut writer = TableWriter::new(&vocab, DEFAULT_SCALE);
        writer.push(1, 0, 0, 1.0);
        writer.push(0, 0, 0, 1.0);
    }
}
