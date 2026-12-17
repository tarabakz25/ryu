//! A Mozc-style kana-kanji converter, standing in for my-ime's Swift helper
//! (AzooKey) when cases are recorded without macOS.
//!
//! Dictionary: Mozc OSS `dictionary00..09.txt` (reading, left id, right id,
//! cost, surface) and `connection_single_column.txt` (size, then size×size
//! costs; row = right id of the earlier word, column = left id of the later).
//! Conversion is a lattice over the reading, Viterbi forward costs, then exact
//! N-best by backward A* (the forward costs are the heuristic).
//!
//! Values handed to the ranker are `-cost / COST_PER_NAT`, a log-probability
//! scale like AzooKey's, but not the same numbers: tune the ranker's
//! parameters on cases recorded with this converter.

use rustc_hash::FxHashMap;
use std::cmp::Ordering;
use std::collections::BinaryHeap;
use std::fs;
use std::io;
use std::path::Path;

/// Mozc costs are about 500 × −ln p.
pub const COST_PER_NAT: f32 = 500.0;
/// Readings longer than this are never looked up as one word.
const MAX_WORD_CHARS: usize = 24;
/// Cost of a single kana nobody listed, so every reading has a path.
const UNKNOWN_COST: i32 = 12000;

#[derive(Clone, Debug)]
pub struct Entry {
    pub surface: Box<str>,
    pub lid: u16,
    pub rid: u16,
    pub cost: i16,
}

pub struct Dictionary {
    words: FxHashMap<Box<str>, Vec<Entry>>,
    matrix: Vec<i16>,
    size: usize,
    /// First field of id.def per id (名詞, 動詞, …).
    pos: Vec<Box<str>>,
    /// Second field (一般, 非自立, 接尾, …).
    pos2: Vec<Box<str>>,
    unknown_id: u16,
}

/// One word of a converted path.
#[derive(Clone, Debug, PartialEq)]
pub struct Node {
    pub surface: String,
    pub reading: String,
    pub lid: u16,
    pub rid: u16,
    pub cost: i32,
}

/// A whole-reading conversion and its total cost (words + connections).
#[derive(Clone, Debug)]
pub struct Conversion {
    pub nodes: Vec<Node>,
    pub cost: i32,
}

impl Conversion {
    pub fn text(&self) -> String {
        self.nodes.iter().map(|n| n.surface.as_str()).collect()
    }
}

fn invalid(message: String) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

impl Dictionary {
    /// Load a Mozc `dictionary_oss` directory.
    pub fn load(dir: &Path) -> io::Result<Self> {
        let mut words: FxHashMap<Box<str>, Vec<Entry>> = FxHashMap::default();
        for index in 0..10 {
            let text = fs::read_to_string(dir.join(format!("dictionary{index:02}.txt")))?;
            for line in text.lines() {
                let mut fields = line.split('\t');
                let (Some(reading), Some(lid), Some(rid), Some(cost), Some(surface)) = (
                    fields.next(),
                    fields.next(),
                    fields.next(),
                    fields.next(),
                    fields.next(),
                ) else {
                    continue;
                };
                let parse = |v: &str| {
                    v.parse::<i32>()
                        .map_err(|e| invalid(format!("{line}: {e}")))
                };
                let entry = Entry {
                    surface: surface.into(),
                    lid: parse(lid)? as u16,
                    rid: parse(rid)? as u16,
                    cost: parse(cost)?.clamp(i16::MIN as i32, i16::MAX as i32) as i16,
                };
                words.entry(reading.into()).or_default().push(entry);
            }
        }
        for entries in words.values_mut() {
            entries.sort_by_key(|e| e.cost);
        }
        let text = fs::read_to_string(dir.join("connection_single_column.txt"))?;
        let mut lines = text.lines();
        let size: usize = lines
            .next()
            .ok_or_else(|| invalid("empty connection file".into()))?
            .trim()
            .parse()
            .map_err(|e| invalid(format!("connection size: {e}")))?;
        let matrix: Vec<i16> = lines
            .map(|l| {
                l.trim()
                    .parse::<i32>()
                    .map(|v| v.clamp(i16::MIN as i32, i16::MAX as i32) as i16)
            })
            .collect::<Result<_, _>>()
            .map_err(|e| invalid(format!("connection: {e}")))?;
        if matrix.len() != size * size {
            return Err(invalid(format!(
                "connection has {} costs, expected {}",
                matrix.len(),
                size * size
            )));
        }
        let (mut pos, mut pos2) = (
            vec![Box::<str>::from(""); size],
            vec![Box::<str>::from(""); size],
        );
        for line in fs::read_to_string(dir.join("id.def"))?.lines() {
            let Some((id, features)) = line.split_once(' ') else {
                continue;
            };
            let Ok(id) = id.parse::<usize>() else {
                continue;
            };
            if id < size {
                let mut parts = features.split(',');
                pos[id] = parts.next().unwrap_or("").into();
                pos2[id] = parts.next().unwrap_or("").into();
            }
        }
        let unknown_id = (0..size)
            .find(|&i| &*pos[i] == "名詞" && &*pos2[i] == "一般")
            .ok_or_else(|| invalid("id.def has no 名詞,一般".into()))?
            as u16;
        Ok(Self {
            words,
            matrix,
            size,
            pos,
            pos2,
            unknown_id,
        })
    }

    pub fn len(&self) -> usize {
        self.words.values().map(Vec::len).sum()
    }

    pub fn is_empty(&self) -> bool {
        self.words.is_empty()
    }

    #[inline]
    pub fn connection(&self, rid: u16, lid: u16) -> i32 {
        self.matrix[rid as usize * self.size + lid as usize] as i32
    }

    pub fn pos(&self, id: u16) -> (&str, &str) {
        (&self.pos[id as usize], &self.pos2[id as usize])
    }

    /// Entries with this reading, cheapest first.
    pub fn lookup(&self, reading: &str) -> &[Entry] {
        self.words.get(reading).map(Vec::as_slice).unwrap_or(&[])
    }

    /// Up to `limit` distinct whole-reading conversions, cheapest first.
    pub fn convert(&self, reading: &str, limit: usize) -> Vec<Conversion> {
        let chars: Vec<char> = reading.chars().collect();
        let n = chars.len();
        if n == 0 {
            return Vec::new();
        }
        // Lattice: nodes[k] = (start, end, node); ends[pos] = node ids ending at pos.
        let mut nodes: Vec<(usize, usize, Node)> = Vec::new();
        let mut ends: Vec<Vec<usize>> = vec![Vec::new(); n + 1];
        for start in 0..n {
            let mut key = String::new();
            let mut found = false;
            for end in start + 1..=n.min(start + MAX_WORD_CHARS) {
                key.push(chars[end - 1]);
                for entry in self.lookup(&key) {
                    found = true;
                    ends[end].push(nodes.len());
                    nodes.push((
                        start,
                        end,
                        Node {
                            surface: entry.surface.to_string(),
                            reading: key.clone(),
                            lid: entry.lid,
                            rid: entry.rid,
                            cost: entry.cost as i32,
                        },
                    ));
                }
            }
            if !found {
                let surface = chars[start].to_string();
                ends[start + 1].push(nodes.len());
                nodes.push((
                    start,
                    start + 1,
                    Node {
                        surface: surface.clone(),
                        reading: surface,
                        lid: self.unknown_id,
                        rid: self.unknown_id,
                        cost: UNKNOWN_COST,
                    },
                ));
            }
        }
        // Forward: best cost from BOS through each node (inclusive).
        let mut order: Vec<usize> = (0..nodes.len()).collect();
        order.sort_by_key(|&i| nodes[i].0);
        let mut forward = vec![i32::MAX; nodes.len()];
        for &i in &order {
            let (start, _, node) = &nodes[i];
            let best = if *start == 0 {
                self.connection(0, node.lid)
            } else {
                ends[*start]
                    .iter()
                    .filter(|&&p| forward[p] != i32::MAX)
                    .map(|&p| forward[p] + self.connection(nodes[p].2.rid, node.lid))
                    .min()
                    .unwrap_or(i32::MAX)
            };
            if best != i32::MAX {
                forward[i] = best + node.cost;
            }
        }
        // Backward A*. A state is a node plus the suffix after it.
        struct State {
            f: i32,
            g: i32,
            node: usize,
            next: Option<usize>,
            complete: bool,
        }
        #[derive(PartialEq, Eq)]
        struct Item(i32, usize);
        impl Ord for Item {
            fn cmp(&self, other: &Self) -> Ordering {
                other.0.cmp(&self.0).then_with(|| other.1.cmp(&self.1))
            }
        }
        impl PartialOrd for Item {
            fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
                Some(self.cmp(other))
            }
        }
        let mut states: Vec<State> = Vec::new();
        let mut heap = BinaryHeap::new();
        for &i in &ends[n] {
            if forward[i] == i32::MAX {
                continue;
            }
            let g = self.connection(nodes[i].2.rid, 0) + nodes[i].2.cost;
            let f = forward[i] + g - nodes[i].2.cost;
            heap.push(Item(f, states.len()));
            states.push(State {
                f,
                g,
                node: i,
                next: None,
                complete: false,
            });
        }
        let mut out: Vec<Conversion> = Vec::new();
        let mut seen: Vec<String> = Vec::new();
        let mut pops = 0;
        while let Some(Item(_, s)) = heap.pop() {
            pops += 1;
            if pops > 50_000 || out.len() >= limit {
                break;
            }
            let (node, g) = (states[s].node, states[s].g);
            if states[s].complete {
                let mut path = Vec::new();
                let mut cursor = Some(s);
                while let Some(c) = cursor {
                    path.push(nodes[states[c].node].2.clone());
                    cursor = states[c].next;
                }
                let candidate = Conversion {
                    nodes: path,
                    cost: states[s].f,
                };
                let text = candidate.text();
                if !seen.contains(&text) {
                    seen.push(text);
                    out.push(candidate);
                }
                continue;
            }
            let (start, _, current) = &nodes[node];
            if *start == 0 {
                let total = g + self.connection(0, current.lid);
                heap.push(Item(total, states.len()));
                states.push(State {
                    f: total,
                    g: total,
                    node,
                    next: states[s].next,
                    complete: true,
                });
                continue;
            }
            for &p in &ends[*start] {
                if forward[p] == i32::MAX {
                    continue;
                }
                let previous = &nodes[p].2;
                let g2 = g + self.connection(previous.rid, current.lid) + previous.cost;
                let f = forward[p] + g2 - previous.cost;
                heap.push(Item(f, states.len()));
                states.push(State {
                    f,
                    g: g2,
                    node: p,
                    next: Some(s),
                    complete: false,
                });
            }
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Two words, two readings, a 3×3 matrix (id 0 = BOS/EOS).
    fn tiny() -> Dictionary {
        let mut words: FxHashMap<Box<str>, Vec<Entry>> = FxHashMap::default();
        let e = |s: &str, id: u16, cost: i16| Entry {
            surface: s.into(),
            lid: id,
            rid: id,
            cost,
        };
        words.insert("き".into(), vec![e("木", 1, 100), e("気", 1, 200)]);
        words.insert("の".into(), vec![e("の", 2, 10)]);
        words.insert("きの".into(), vec![e("昨日", 1, 500)]);
        Dictionary {
            words,
            matrix: vec![0, 0, 0, 0, 0, 50, 0, 50, 0],
            size: 3,
            pos: vec!["".into(), "名詞".into(), "助詞".into()],
            pos2: vec!["".into(), "一般".into(), "".into()],
            unknown_id: 1,
        }
    }

    #[test]
    fn nbest_is_exact_and_ordered() {
        let paths = tiny().convert("きの", 10);
        let got: Vec<(String, i32)> = paths.iter().map(|p| (p.text(), p.cost)).collect();
        // 木の: 100+50+10 = 160; 気の: 260; 昨日: 500.
        assert_eq!(
            got,
            vec![
                ("木の".into(), 160),
                ("気の".into(), 260),
                ("昨日".into(), 500)
            ]
        );
    }

    #[test]
    fn unknown_kana_still_converts() {
        let paths = tiny().convert("きぬ", 3);
        assert_eq!(paths[0].text(), "木ぬ");
        assert_eq!(paths[0].cost, 100 + UNKNOWN_COST);
    }
}
