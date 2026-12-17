//! Word list shared by the counting pass and runtime lookups. Ids are the
//! position of the surface in byte order, so the trie value is the id itself.

use crate::binio::{self, FormatError, Reader};
use crawdad::Trie;

pub const FLAG_HOMOPHONE: u8 = 1;
/// Particles, auxiliaries, symbols and dependent verbs (grammar, not topic).
pub const FLAG_FUNCTION: u8 = 2;

#[derive(Clone, Debug, PartialEq)]
pub struct VocabEntry {
    pub surface: String,
    /// Unigram cost (negative log probability) used only for segmentation.
    pub cost: f32,
    pub flags: u8,
}

pub struct Vocab {
    offsets: Vec<u32>,
    strings: Vec<u8>,
    costs: Vec<f32>,
    flags: Vec<u8>,
    trie: Trie,
}

const MAGIC: &[u8; 8] = b"RYUVOCB1";

impl Vocab {
    /// Entries may come in any order; duplicates keep the lowest cost and
    /// merge flags. Empty surfaces are dropped.
    pub fn build(mut entries: Vec<VocabEntry>) -> Result<Self, FormatError> {
        entries.retain(|e| !e.surface.is_empty());
        entries.sort_by(|a, b| a.surface.cmp(&b.surface));
        let mut merged: Vec<VocabEntry> = Vec::with_capacity(entries.len());
        for entry in entries {
            match merged.last_mut() {
                Some(last) if last.surface == entry.surface => {
                    last.cost = last.cost.min(entry.cost);
                    last.flags |= entry.flags;
                }
                _ => merged.push(entry),
            }
        }
        if merged.is_empty() || merged.len() >= (1 << 21) {
            return Err(FormatError::Invalid("vocabulary must have 1..2^21 entries"));
        }
        let mut offsets = Vec::with_capacity(merged.len() + 1);
        let mut strings = Vec::new();
        offsets.push(0);
        for entry in &merged {
            strings.extend_from_slice(entry.surface.as_bytes());
            offsets.push(strings.len() as u32);
        }
        let trie = Trie::from_keys(merged.iter().map(|e| e.surface.as_str()))
            .map_err(|_| FormatError::Invalid("trie construction failed"))?;
        Ok(Self {
            offsets,
            strings,
            costs: merged.iter().map(|e| e.cost).collect(),
            flags: merged.iter().map(|e| e.flags).collect(),
            trie,
        })
    }

    pub fn len(&self) -> usize {
        self.costs.len()
    }

    pub fn is_empty(&self) -> bool {
        self.costs.is_empty()
    }

    pub fn surface(&self, id: u32) -> &str {
        let (start, end) = (
            self.offsets[id as usize] as usize,
            self.offsets[id as usize + 1] as usize,
        );
        // Built from &str and checked on load.
        unsafe { std::str::from_utf8_unchecked(&self.strings[start..end]) }
    }

    pub fn cost(&self, id: u32) -> f32 {
        self.costs[id as usize]
    }

    pub fn flags(&self, id: u32) -> u8 {
        self.flags[id as usize]
    }

    pub fn is_homophone(&self, id: u32) -> bool {
        self.flags[id as usize] & FLAG_HOMOPHONE != 0
    }

    pub fn is_function(&self, id: u32) -> bool {
        self.flags[id as usize] & FLAG_FUNCTION != 0
    }

    /// Exact lookup of an already normalised surface.
    pub fn get(&self, surface: &str) -> Option<u32> {
        if surface.is_empty() {
            return None;
        }
        self.trie.exact_match(surface.chars())
    }

    pub fn trie(&self) -> &Trie {
        &self.trie
    }

    pub fn entries(&self) -> impl Iterator<Item = VocabEntry> + '_ {
        (0..self.len() as u32).map(|id| VocabEntry {
            surface: self.surface(id).to_owned(),
            cost: self.cost(id),
            flags: self.flags(id),
        })
    }

    /// Serialise as a section (no checksum) so other files can embed it.
    pub fn write_section(&self, buffer: &mut Vec<u8>) {
        buffer.extend_from_slice(MAGIC);
        binio::put_u32(buffer, 1);
        binio::put_u32(buffer, self.len() as u32);
        binio::put_u32(buffer, self.strings.len() as u32);
        for &offset in &self.offsets {
            binio::put_u32(buffer, offset);
        }
        for &cost in &self.costs {
            binio::put_f32(buffer, cost);
        }
        buffer.extend_from_slice(&self.flags);
        binio::pad4(buffer);
        buffer.extend_from_slice(&self.strings);
        binio::pad4(buffer);
        let trie = self.trie.serialize_to_vec();
        binio::put_u32(buffer, trie.len() as u32);
        buffer.extend_from_slice(&trie);
        binio::pad4(buffer);
    }

    pub fn read_section(reader: &mut Reader) -> Result<Self, FormatError> {
        if reader.bytes(8)? != MAGIC {
            return Err(FormatError::Magic("RYUVOCB1"));
        }
        if reader.u32()? != 1 {
            return Err(FormatError::Invalid("vocabulary version"));
        }
        let count = reader.u32()? as usize;
        let string_bytes = reader.u32()? as usize;
        if count == 0 || count >= (1 << 21) {
            return Err(FormatError::Invalid("vocabulary size"));
        }
        let offsets = reader.u32s(count + 1)?;
        let costs = reader.f32s(count)?;
        let flags = reader.bytes(count)?.to_vec();
        reader.align4();
        let strings = reader.bytes(string_bytes)?.to_vec();
        reader.align4();
        let trie_bytes = reader.u32()? as usize;
        let (trie, _) = Trie::deserialize_from_slice(reader.bytes(trie_bytes)?);
        reader.align4();
        let valid = offsets[0] == 0
            && offsets[count] as usize == string_bytes
            && offsets.windows(2).all(|w| w[0] < w[1])
            && costs.iter().all(|c| c.is_finite())
            && std::str::from_utf8(&strings).is_ok()
            && offsets
                .iter()
                .all(|&o| strings.len() == o as usize || (strings[o as usize] & 0xC0) != 0x80);
        if !valid {
            return Err(FormatError::Invalid("vocabulary contents"));
        }
        Ok(Self {
            offsets,
            strings,
            costs,
            flags,
            trie,
        })
    }

    pub fn save(&self, path: &std::path::Path) -> Result<(), FormatError> {
        let mut buffer = Vec::new();
        self.write_section(&mut buffer);
        binio::seal(&mut buffer);
        std::fs::write(path, buffer)?;
        Ok(())
    }

    pub fn load(path: &std::path::Path) -> Result<Self, FormatError> {
        let data = std::fs::read(path)?;
        let body = binio::unseal(&data)?;
        Self::read_section(&mut Reader::new(body))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    pub fn sample() -> Vocab {
        let words = [
            ("洗濯", 8.0, 1),
            ("選択", 8.0, 1),
            ("を", 2.0, 0),
            ("洗濯機", 9.0, 0),
            ("node", 10.0, 1),
        ];
        Vocab::build(
            words
                .iter()
                .map(|&(s, c, f)| VocabEntry {
                    surface: s.into(),
                    cost: c,
                    flags: f,
                })
                .collect(),
        )
        .unwrap()
    }

    #[test]
    fn ids_follow_byte_order_and_round_trip() {
        let vocab = sample();
        let id = vocab.get("洗濯").unwrap();
        assert_eq!(vocab.surface(id), "洗濯");
        assert!(vocab.is_homophone(id));
        assert_eq!(vocab.get("洗"), None);
        let mut sorted: Vec<_> = (0..vocab.len() as u32)
            .map(|i| vocab.surface(i).to_owned())
            .collect();
        let copy = sorted.clone();
        sorted.sort();
        assert_eq!(sorted, copy);

        let mut buffer = Vec::new();
        vocab.write_section(&mut buffer);
        binio::seal(&mut buffer);
        let again = Vocab::read_section(&mut Reader::new(binio::unseal(&buffer).unwrap())).unwrap();
        assert_eq!(
            again.entries().collect::<Vec<_>>(),
            vocab.entries().collect::<Vec<_>>()
        );
        assert_eq!(again.get("洗濯機"), vocab.get("洗濯機"));

        buffer[20] ^= 1;
        assert!(matches!(binio::unseal(&buffer), Err(FormatError::Checksum)));
    }

    #[test]
    fn duplicates_merge() {
        let vocab = Vocab::build(vec![
            VocabEntry {
                surface: "a".into(),
                cost: 5.0,
                flags: 0,
            },
            VocabEntry {
                surface: "a".into(),
                cost: 3.0,
                flags: 1,
            },
        ])
        .unwrap();
        assert_eq!(vocab.len(), 1);
        assert_eq!(vocab.cost(0), 3.0);
        assert_eq!(vocab.flags(0), 1);
    }
}
