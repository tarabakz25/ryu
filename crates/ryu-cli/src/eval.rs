//! Offline evaluation over cases recorded from my-ime's converter
//! (python/dump_cases.py). Each case holds one or more converter readings
//! (spans) and, for split mixed input, the layout that joins them.

use anyhow::{Context as _, Result};
use ryu_core::bucket::BUCKETS;
use ryu_core::resolve::{Candidate, Params, Scorer, Slot, Word};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs;
use std::path::Path;
use std::time::Instant;

#[derive(Deserialize, Clone)]
pub struct DumpWord {
    pub surface: String,
    #[serde(default)]
    pub reading: String,
    pub value: f32,
}

#[derive(Deserialize, Clone)]
pub struct DumpCandidate {
    pub text: String,
    pub value: f32,
    #[serde(default)]
    pub words: Vec<DumpWord>,
}

/// One converter reading: its pool, slots and the recorded orders.
#[derive(Deserialize, Clone)]
pub struct DumpSpan {
    pub id: String,
    #[serde(default)]
    pub left: String,
    #[serde(default)]
    pub right: String,
    #[serde(default)]
    pub ordinary: Vec<String>,
    #[serde(default)]
    pub pool: Vec<DumpCandidate>,
    #[serde(default)]
    pub slots: Vec<Vec<DumpWord>>,
    /// SimHash mood order before Swift's orthography post-processing.
    #[serde(default)]
    pub mood: Vec<String>,
    /// Final response candidates.
    #[serde(default, rename = "final")]
    pub final_: Vec<String>,
}

#[derive(Deserialize, Clone)]
pub struct LayoutItem {
    pub id: Option<String>,
    pub text: Option<String>,
}

/// Japanese spans and literal text in order.
#[derive(Deserialize, Clone)]
pub struct Layout {
    #[serde(default)]
    pub left: String,
    #[serde(default)]
    pub right: String,
    pub items: Vec<LayoutItem>,
}

#[derive(Deserialize, Clone)]
pub struct Case {
    pub id: String,
    pub set: String,
    #[serde(default)]
    pub kind: String,
    pub reading: String,
    #[serde(default)]
    pub left: String,
    #[serde(default)]
    pub right: String,
    pub expected: Vec<String>,
    /// The Rust engine's first candidate, when recorded through it.
    #[serde(default)]
    pub engine: Option<String>,
    #[serde(default)]
    pub layout: Option<Layout>,
    pub spans: Vec<DumpSpan>,
}

fn word(w: &DumpWord) -> Word {
    Word {
        surface: w.surface.clone(),
        reading: w.reading.clone(),
        value: w.value,
    }
}

pub struct PreparedSpan {
    pub pool: Vec<Candidate>,
    pub slots: Vec<Slot>,
}

pub struct Prepared {
    pub case: Case,
    pub spans: Vec<PreparedSpan>,
    /// Layout item index → span index.
    positions: Vec<Option<usize>>,
}

pub fn load(paths: &[impl AsRef<Path>]) -> Result<Vec<Prepared>> {
    let mut out = Vec::new();
    for path in paths {
        let path = path.as_ref();
        for (number, line) in fs::read_to_string(path)?.lines().enumerate() {
            if line.trim().is_empty() {
                continue;
            }
            let case: Case = serde_json::from_str(line)
                .with_context(|| format!("{}:{}", path.display(), number + 1))?;
            let spans = case
                .spans
                .iter()
                .map(|span| PreparedSpan {
                    pool: span
                        .pool
                        .iter()
                        .map(|c| Candidate {
                            text: c.text.clone(),
                            words: c.words.iter().map(word).collect(),
                            value: c.value,
                        })
                        .collect(),
                    slots: span
                        .slots
                        .iter()
                        .map(|s| Slot {
                            alternatives: s.iter().map(word).collect(),
                        })
                        .collect(),
                })
                .collect();
            let positions = case.layout.as_ref().map_or_else(Vec::new, |layout| {
                layout
                    .items
                    .iter()
                    .map(|item| {
                        item.id
                            .as_ref()
                            .and_then(|id| case.spans.iter().position(|s| &s.id == id))
                    })
                    .collect()
            });
            out.push(Prepared {
                case,
                spans,
                positions,
            });
        }
    }
    Ok(out)
}

/// Join span choices with the literal text of the layout.
fn compose(prepared: &Prepared, choices: &[Option<String>]) -> Option<String> {
    let Some(layout) = &prepared.case.layout else {
        return choices.first().cloned().flatten();
    };
    let mut text = String::new();
    for (item, position) in layout.items.iter().zip(&prepared.positions) {
        match position {
            Some(span) => text.push_str(choices[*span].as_deref()?),
            None if item.id.is_some() => return None,
            None => text.push_str(item.text.as_deref().unwrap_or("")),
        }
    }
    Some(text)
}

/// A recorded order's first entry per span, falling back to the dictionary's.
fn recorded(prepared: &Prepared, field: impl Fn(&DumpSpan) -> &Vec<String>) -> Option<String> {
    let choices: Vec<Option<String>> = prepared
        .case
        .spans
        .iter()
        .map(|s| field(s).first().or(s.ordinary.first()).cloned())
        .collect();
    compose(prepared, &choices)
}

fn span_choice(
    scorer: &Scorer,
    prepared: &Prepared,
    span: usize,
    left: &str,
    right: &str,
) -> Option<String> {
    let data = &prepared.spans[span];
    if data.pool.is_empty() {
        return prepared.case.spans[span].ordinary.first().cloned();
    }
    let context = scorer.context(left, right);
    scorer
        .convert(&data.pool, &data.slots, &context)
        .0
        .into_iter()
        .next()
}

/// The table method for a whole case: each span with its own context, then,
/// as in MoodConversion.rank, spans separated by literal text sweep forwards
/// and backwards using each other's current best.
pub fn table_choice(scorer: &Scorer, prepared: &Prepared) -> Option<String> {
    let case = &prepared.case;
    let mut choices: Vec<Option<String>> = (0..prepared.spans.len())
        .map(|i| {
            span_choice(
                scorer,
                prepared,
                i,
                &case.spans[i].left,
                &case.spans[i].right,
            )
        })
        .collect();
    if let Some(layout) = &case.layout
        && prepared.positions.iter().flatten().count() > 1
    {
        let text = |choices: &[Option<String>], position: usize| -> String {
            match prepared.positions[position] {
                Some(span) => choices[span].clone().unwrap_or_default(),
                None => layout.items[position].text.clone().unwrap_or_default(),
            }
        };
        let count = prepared.positions.len();
        let forward: Vec<usize> = (0..count).collect();
        for sweep in [forward.clone(), forward.into_iter().rev().collect()] {
            for position in sweep {
                let Some(span) = prepared.positions[position] else {
                    continue;
                };
                let mut left = layout.left.clone();
                for p in 0..position {
                    left.push_str(&text(&choices, p));
                }
                let mut right = String::new();
                for p in position + 1..count {
                    right.push_str(&text(&choices, p));
                }
                right.push_str(&layout.right);
                choices[span] = span_choice(scorer, prepared, span, &left, &right);
            }
        }
    }
    compose(prepared, &choices)
}

#[derive(Serialize, Deserialize, Clone, Copy, Debug)]
pub struct ParamsFile {
    pub lambda: f32,
    pub multipliers: [f32; BUCKETS],
    pub scale: f32,
    pub decisive: f32,
    pub margin: f32,
    pub rounds: usize,
    #[serde(default)]
    pub slot_only_rank: bool,
    #[serde(default)]
    pub kana_neutral: bool,
}

impl From<ParamsFile> for Params {
    fn from(p: ParamsFile) -> Self {
        Params {
            lambda: p.lambda,
            multipliers: p.multipliers,
            scale: p.scale,
            decisive: p.decisive,
            margin: p.margin,
            rounds: p.rounds,
            slot_only_rank: p.slot_only_rank,
            kana_neutral: p.kana_neutral,
        }
    }
}

impl From<Params> for ParamsFile {
    fn from(p: Params) -> Self {
        ParamsFile {
            lambda: p.lambda,
            multipliers: p.multipliers,
            scale: p.scale,
            decisive: p.decisive,
            margin: p.margin,
            rounds: p.rounds,
            slot_only_rank: p.slot_only_rank,
            kana_neutral: p.kana_neutral,
        }
    }
}

pub fn load_params(path: Option<&Path>) -> Result<Params> {
    match path {
        Some(path) => Ok(serde_json::from_str::<ParamsFile>(&fs::read_to_string(path)?)?.into()),
        None => Ok(Params::default()),
    }
}

#[derive(Default, Serialize, Clone)]
pub struct Tally {
    pub cases: usize,
    pub dictionary: usize,
    pub simhash: usize,
    pub simhash_final: usize,
    /// Cases with a recorded SimHash order (none for `ryu record` cases).
    pub with_mood: usize,
    pub engine: usize,
    pub table: usize,
    /// Expected answer appears in a single span's pool or recorded results.
    pub reachable: usize,
}

fn hit(answer: Option<&String>, expected: &[String]) -> bool {
    answer.is_some_and(|a| expected.contains(a))
}

pub fn score_table(scorer: &Scorer, cases: &[Prepared]) -> usize {
    cases
        .iter()
        .filter(|p| hit(table_choice(scorer, p).as_ref(), &p.case.expected))
        .count()
}

/// Where two answers part: the differing middle once the shared prefix and
/// suffix are removed.
fn middle<'a>(a: &'a str, b: &'a str) -> (&'a str, &'a str) {
    let prefix: usize = a
        .chars()
        .zip(b.chars())
        .take_while(|(x, y)| x == y)
        .map(|(x, _)| x.len_utf8())
        .sum();
    let (a, b) = (&a[prefix..], &b[prefix..]);
    let suffix: usize = a
        .chars()
        .rev()
        .zip(b.chars().rev())
        .take_while(|(x, y)| x == y)
        .map(|(x, _)| x.len_utf8())
        .sum();
    (&a[..a.len() - suffix], &b[..b.len() - suffix])
}

/// Kind of a wrong answer: `unreachable` (the answer is not among the
/// candidates), `kana` (one side of the difference is all kana: こと vs 事),
/// `kanji` (a different kanji spelling: 選択 vs 洗濯), or `none` (no answer).
pub fn error_kind(answer: Option<&str>, expected: &[String], reachable: bool) -> &'static str {
    let Some(answer) = answer else { return "none" };
    if !reachable {
        return "unreachable";
    }
    let kana = |s: &str| {
        !s.is_empty()
            && s.chars()
                .all(|c| matches!(c, '\u{3041}'..='\u{3096}' | '\u{30A1}'..='\u{30FC}'))
    };
    let (mine, theirs) = middle(answer, &expected[0]);
    if kana(mine) || kana(theirs) {
        "kana"
    } else {
        "kanji"
    }
}

fn percent(part: usize, whole: usize) -> f64 {
    (part as f64 * 1000.0 / whole.max(1) as f64).round() / 10.0
}

/// Accuracy table for people: one row per set, percentages of all cases.
pub fn summary(report: &serde_json::Value) -> String {
    let mut out = format!(
        "{:<22}{:>7}{:>10}{:>10}{:>10}{:>10}\n",
        "set", "cases", "dict", "simhash", "table", "reach"
    );
    for section in ["sets", "kinds"] {
        let Some(map) = report[section].as_object() else {
            continue;
        };
        for (name, tally) in map {
            let cases = tally["cases"].as_u64().unwrap_or(0) as usize;
            let cell = |field: &str| {
                format!(
                    "{:.1}%",
                    percent(tally[field].as_u64().unwrap_or(0) as usize, cases)
                )
            };
            let simhash = if tally["with_mood"].as_u64().unwrap_or(0) == 0 {
                "-".to_string()
            } else {
                cell("simhash")
            };
            out.push_str(&format!(
                "{:<22}{:>7}{:>10}{:>10}{:>10}{:>10}\n",
                name,
                cases,
                cell("dictionary"),
                simhash,
                cell("table"),
                cell("reachable")
            ));
        }
    }
    out
}

pub fn evaluate(
    scorer: &Scorer,
    cases: &[Prepared],
    differences: Option<&Path>,
    errors: Option<&Path>,
    predictions: Option<&Path>,
) -> Result<serde_json::Value> {
    let mut by_set: BTreeMap<String, Tally> = BTreeMap::new();
    let mut by_kind: BTreeMap<String, Tally> = BTreeMap::new();
    let mut times = Vec::with_capacity(cases.len());
    let (mut alternatives, mut covered) = (0usize, 0usize);
    let mut diffs = Vec::new();
    let mut wrong = Vec::new();
    let mut predicted = Vec::new();
    let mut error_kinds: BTreeMap<String, BTreeMap<&str, usize>> = BTreeMap::new();
    for prepared in cases {
        let case = &prepared.case;
        for slot in prepared
            .spans
            .iter()
            .flat_map(|s| &s.slots)
            .filter(|s| s.alternatives.len() > 1)
        {
            for alternative in &slot.alternatives {
                alternatives += 1;
                covered += scorer.word_id(&alternative.surface).is_some() as usize;
            }
        }
        let started = Instant::now();
        let choice = table_choice(scorer, prepared);
        times.push(started.elapsed().as_secs_f64() * 1e6);
        if predictions.is_some() {
            predicted.push(serde_json::json!({"id": case.id, "table": choice}).to_string());
        }
        let simhash = recorded(prepared, |s| &s.mood);
        let reachable = hit(choice.as_ref(), &case.expected)
            || (case.layout.is_none()
                && case.spans.iter().any(|s| {
                    s.pool.iter().any(|c| case.expected.contains(&c.text))
                        || s.final_.iter().any(|t| case.expected.contains(t))
                }));
        let outcome = [
            hit(recorded(prepared, |s| &s.ordinary).as_ref(), &case.expected),
            hit(simhash.as_ref(), &case.expected),
            hit(recorded(prepared, |s| &s.final_).as_ref(), &case.expected),
            hit(case.engine.as_ref(), &case.expected),
            hit(choice.as_ref(), &case.expected),
        ];
        for key in [case.set.clone(), format!("{}/{}", case.set, case.kind)] {
            let tally = if key.contains('/') {
                by_kind.entry(key)
            } else {
                by_set.entry(key)
            }
            .or_default();
            tally.cases += 1;
            tally.dictionary += outcome[0] as usize;
            tally.simhash += outcome[1] as usize;
            tally.simhash_final += outcome[2] as usize;
            tally.with_mood += case.spans.iter().any(|s| !s.mood.is_empty()) as usize;
            tally.engine += outcome[3] as usize;
            tally.table += outcome[4] as usize;
            tally.reachable += reachable as usize;
        }
        if !outcome[4] {
            let kind = error_kind(choice.as_deref(), &case.expected, reachable);
            *error_kinds
                .entry(case.set.clone())
                .or_default()
                .entry(kind)
                .or_default() += 1;
            wrong.push(serde_json::json!({
                "id": case.id, "set": case.set, "kind": case.kind, "error": kind,
                "left": case.left, "reading": case.reading, "right": case.right,
                "expected": case.expected, "table": choice, "simhash": simhash,
                "simhash_correct": outcome[1],
            }));
        }
        if outcome[1] != outcome[4] {
            diffs.push(serde_json::json!({
                "id": case.id, "set": case.set, "left": case.left, "reading": case.reading, "right": case.right,
                "expected": case.expected, "simhash": simhash, "table": choice,
                "change": if outcome[4] { "table_fixed" } else { "table_broke" },
            }));
        }
    }
    if let Some(path) = differences {
        let lines: Vec<String> = diffs.iter().map(|d| d.to_string()).collect();
        fs::write(path, lines.join("\n") + "\n")?;
    }
    if let Some(path) = predictions {
        fs::write(path, predicted.join("\n") + "\n")?;
    }
    if let Some(path) = errors {
        let lines: Vec<String> = wrong.iter().map(|d| d.to_string()).collect();
        fs::write(path, lines.join("\n") + "\n")?;
    }
    let rates: BTreeMap<&String, serde_json::Value> = by_set
        .iter()
        .map(|(name, t)| {
            (name, serde_json::json!({
                "dictionary": percent(t.dictionary, t.cases), "simhash": percent(t.simhash, t.cases),
                "table": percent(t.table, t.cases), "reachable": percent(t.reachable, t.cases),
            }))
        })
        .collect();
    times.sort_by(f64::total_cmp);
    let percentile = |f: f64| {
        times
            .get(((times.len() as f64 * f).ceil() as usize).saturating_sub(1))
            .copied()
    };
    Ok(serde_json::json!({
        "sets": by_set,
        "kinds": by_kind,
        "percent": rates,
        "errors": error_kinds,
        "coverage": { "alternatives": alternatives, "in_table_vocab": covered,
                      "rate": covered as f64 / alternatives.max(1) as f64 },
        "table_us": { "p50": percentile(0.5), "p95": percentile(0.95), "max": times.last() },
        "params": ParamsFile::from(scorer.params),
    }))
}

/// Coordinate search on λ, the bucket multipliers, margin and decisive. Only
/// the cases given (the dev split) are used.
pub fn tune(scorer: &mut Scorer, cases: &[Prepared], sweeps: usize) -> usize {
    let mut best = score_table(scorer, cases);
    eprintln!("start: {best}/{} with {:?}", cases.len(), scorer.params);
    let lambdas = [0.05, 0.1, 0.2, 0.3, 0.5, 0.75, 1.0, 1.5, 2.0, 3.0];
    let multipliers = [0.0, 0.25, 0.5, 0.75, 1.0, 1.5, 2.0];
    let margins = [0.0, 0.05, 0.1, 0.2, 0.4];
    let decisives = [0.5, 1.0, 1.5, 2.0, 3.0];
    for sweep in 0..sweeps {
        let before = best;
        let mut try_values =
            |scorer: &mut Scorer, set: &dyn Fn(&mut Params, f32), values: &[f32]| {
                let original = scorer.params;
                let mut chosen = original;
                for &value in values {
                    set(&mut scorer.params, value);
                    let score = score_table(scorer, cases);
                    if score > best {
                        best = score;
                        chosen = scorer.params;
                    }
                    scorer.params = original;
                }
                scorer.params = chosen;
            };
        try_values(scorer, &|p, v| p.lambda = v, &lambdas);
        for k in 0..BUCKETS {
            try_values(
                scorer,
                &move |p: &mut Params, v| p.multipliers[k] = v,
                &multipliers,
            );
        }
        try_values(scorer, &|p, v| p.margin = v, &margins);
        try_values(scorer, &|p, v| p.decisive = v, &decisives);
        eprintln!(
            "sweep {}: {best}/{} with {:?}",
            sweep + 1,
            cases.len(),
            scorer.params
        );
        if best == before {
            break;
        }
    }
    best
}
