//! Record cases with ryu-core's Mozc-style converter instead of my-ime's
//! Swift helper, in the same JSONL format `ryu eval` and `ryu fit` read.
//!
//! The pool follows Converter.swift generate(): up to eight whole-reading
//! conversions, then for the best one at most four content words (2–8 kana)
//! get their same-reading, same-POS (left/right id) homophones as a slot, and
//! each single substitution joins the pool. There is no SimHash here, so
//! `mood` and `final` stay empty.

use anyhow::{Context as _, Result};
use rayon::prelude::*;
use ryu_core::lattice::{COST_PER_NAT, Conversion, Dictionary, Node};
use serde::Deserialize;
use serde_json::{Value, json};
use std::fs;
use std::io::{BufWriter, Write};
use std::path::Path;

const CANDIDATES: usize = 8;
const SLOT_LOOKUPS: usize = 4;
const ALTERNATIVES: usize = 8;

#[derive(Deserialize)]
struct Source {
    id: String,
    set: String,
    #[serde(default)]
    kind: String,
    reading: String,
    expected: Vec<String>,
    #[serde(default)]
    left: String,
    #[serde(default)]
    right: String,
    /// Cases recorded through my-ime's engine split mixed input; skipped.
    #[serde(default)]
    layout: Option<Value>,
}

fn value(cost: i32) -> f32 {
    -(cost as f32) / COST_PER_NAT
}

fn word(node: &Node) -> Value {
    json!({"surface": node.surface, "reading": node.reading, "value": value(node.cost)})
}

fn has_kanji(text: &str) -> bool {
    text.chars()
        .any(|c| ('\u{4e00}'..='\u{9fff}').contains(&c) || c == '々')
}

/// Stand-in for MoodConversion.isTopical: a self-standing content word in kanji.
fn topical(dictionary: &Dictionary, node: &Node) -> bool {
    let (pos, pos2) = dictionary.pos(node.lid);
    let content = match pos {
        "名詞" => !matches!(pos2, "非自立" | "代名詞" | "数" | "接尾"),
        "動詞" | "形容詞" => pos2 == "自立",
        _ => false,
    };
    content && has_kanji(&node.surface)
}

pub fn span(dictionary: &Dictionary, reading: &str, left: &str, right: &str) -> Value {
    let paths: Vec<Conversion> = dictionary.convert(reading, CANDIDATES);
    let ordinary: Vec<String> = paths.iter().map(Conversion::text).collect();
    let mut pool: Vec<Value> = paths
        .iter()
        .map(|p| json!({"text": p.text(), "value": value(p.cost), "words": p.nodes.iter().map(word).collect::<Vec<_>>()}))
        .collect();
    let mut slots: Vec<Vec<Node>> = Vec::new();
    if let Some(best) = paths.first().filter(|p| p.nodes.len() <= 24) {
        let mut lookups = 0;
        for node in &best.nodes {
            let mut alternatives = vec![node.clone()];
            let length = node.reading.chars().count();
            if lookups < SLOT_LOOKUPS && (2..=8).contains(&length) && topical(dictionary, node) {
                lookups += 1;
                for entry in dictionary.lookup(&node.reading) {
                    if alternatives.len() >= ALTERNATIVES {
                        break;
                    }
                    if entry.lid == node.lid
                        && entry.rid == node.rid
                        && !alternatives.iter().any(|a| *a.surface == *entry.surface)
                    {
                        alternatives.push(Node {
                            surface: entry.surface.to_string(),
                            reading: node.reading.clone(),
                            lid: entry.lid,
                            rid: entry.rid,
                            cost: entry.cost as i32,
                        });
                    }
                }
            }
            slots.push(alternatives);
        }
        if slots.iter().all(|s| s.len() < 2) {
            slots.clear();
        }
        let head = value(best.cost);
        let mut seen: Vec<String> = ordinary.clone();
        for (position, slot) in slots.iter().enumerate() {
            for alternative in slot.iter().skip(1) {
                let mut words: Vec<&Node> = slots.iter().map(|s| &s[0]).collect();
                words[position] = alternative;
                let text: String = words.iter().map(|w| w.surface.as_str()).collect();
                if seen.contains(&text) {
                    continue;
                }
                seen.push(text.clone());
                pool.push(json!({
                    "text": text,
                    "value": head + value(alternative.cost) - value(slot[0].cost),
                    "words": words.iter().map(|w| word(w)).collect::<Vec<_>>(),
                }));
            }
        }
    }
    let slots: Vec<Vec<Value>> = slots.iter().map(|s| s.iter().map(word).collect()).collect();
    json!({
        "id": "x", "reading": reading, "left": left, "right": right,
        "ordinary": ordinary, "pool": pool, "slots": slots, "mood": [], "final": [],
    })
}

pub fn record(dictionary: &Dictionary, sources: &[impl AsRef<Path>], output: &Path) -> Result<()> {
    let mut cases: Vec<Source> = Vec::new();
    for path in sources {
        let path = path.as_ref();
        for (number, line) in fs::read_to_string(path)?.lines().enumerate() {
            if line.trim().is_empty() {
                continue;
            }
            let case: Source = serde_json::from_str(line)
                .with_context(|| format!("{}:{}", path.display(), number + 1))?;
            if case.layout.as_ref().is_none_or(Value::is_null) {
                cases.push(case);
            }
        }
    }
    let lines: Vec<String> = cases
        .par_iter()
        .map(|c| {
            json!({
                "id": c.id, "set": c.set, "kind": c.kind, "reading": c.reading, "expected": c.expected,
                "left": c.left, "right": c.right, "layout": null,
                "spans": [span(dictionary, &c.reading, &c.left, &c.right)],
            })
            .to_string()
        })
        .collect();
    let mut out = BufWriter::new(fs::File::create(output)?);
    for line in &lines {
        writeln!(out, "{line}")?;
    }
    out.flush()?;
    let dictionary_top1 = cases
        .iter()
        .zip(&lines)
        .filter(|(c, l)| {
            let v: Value = serde_json::from_str(l).unwrap();
            v["spans"][0]["ordinary"][0]
                .as_str()
                .is_some_and(|t| c.expected.iter().any(|e| e == t))
        })
        .count();
    eprintln!(
        "recorded {} cases ({} dictionary top-1) -> {}",
        cases.len(),
        dictionary_top1,
        output.display()
    );
    Ok(())
}
