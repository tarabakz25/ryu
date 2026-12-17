mod build;
mod count;
mod eval;
mod record;
mod train;

use anyhow::{Result, bail};
use clap::{Parser, Subcommand};
use ryu_core::bucket::{BUCKETS, MAX_DISTANCE, bucket};
use ryu_core::{PairTable, Scorer, Vocab};
use std::path::PathBuf;

#[derive(Parser)]
#[command(
    name = "ryu",
    about = "Distance-bucketed PMI tables for homophone choice"
)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Build the vocabulary from surface counts and the homophone list.
    Vocab {
        #[arg(long)]
        counts: PathBuf,
        #[arg(long)]
        homophones: PathBuf,
        #[arg(long, default_value_t = 300_000)]
        top: usize,
        /// Extra word lists (first column), e.g. English words.
        #[arg(long)]
        extra: Vec<PathBuf>,
        #[arg(long)]
        out: PathBuf,
    },
    /// Count homophone pairs by distance bucket over corpus files (.txt or .txt.zst).
    Count {
        #[arg(long)]
        vocab: PathBuf,
        #[arg(long)]
        out: PathBuf,
        #[arg(long, default_value_t = 64)]
        partitions: usize,
        /// Distinct pairs a worker holds before spilling a run.
        #[arg(long, default_value_t = 30_000_000)]
        flush_entries: usize,
        #[arg(long, default_value_t = std::thread::available_parallelism().map_or(8, |n| n.get()))]
        threads: usize,
        /// Non-homophone words pair only within this frequency rank.
        #[arg(long, default_value_t = 100_000)]
        context_top: usize,
        /// Particles, auxiliaries, symbols and dependent verbs never pair.
        #[arg(long)]
        skip_function: bool,
        /// Stop after reading this many bytes.
        #[arg(long)]
        max_bytes: Option<u64>,
        inputs: Vec<PathBuf>,
    },
    /// Sum spilled runs per partition and drop rare pairs.
    Merge {
        dir: PathBuf,
        #[arg(long, default_value_t = 2)]
        min_count: u32,
        #[arg(long, default_value_t = 4)]
        parallel: usize,
        #[arg(long)]
        keep_runs: bool,
    },
    /// Compute shrunk PMI and write the table.
    Table {
        #[arg(long)]
        vocab: PathBuf,
        #[arg(long)]
        counts: PathBuf,
        #[arg(long, default_value_t = 5)]
        min_count: u32,
        #[arg(long, default_value_t = 10.0)]
        k0: f64,
        #[arg(long, default_value_t = 0.5)]
        epsilon: f64,
        #[arg(long)]
        out: PathBuf,
    },
    /// Keep only entries that can change a homophone choice.
    Prune {
        table: PathBuf,
        #[arg(long)]
        homophones: PathBuf,
        #[arg(long, default_value_t = 0.5)]
        delta: f32,
        #[arg(long)]
        out: PathBuf,
    },
    /// Table size, value distribution and a word's strongest partners.
    Inspect {
        table: PathBuf,
        #[arg(long)]
        word: Option<String>,
        #[arg(long, default_value_t = 20)]
        top: usize,
    },
    /// Show how context words score each candidate.
    Query {
        #[arg(long)]
        table: PathBuf,
        #[arg(long, default_value = "")]
        left: String,
        #[arg(long, default_value = "")]
        right: String,
        /// Comma-separated candidates for one slot between left and right.
        #[arg(long)]
        cands: String,
        #[arg(long)]
        params: Option<PathBuf>,
    },
    /// Score recorded cases: dictionary, SimHash and table.
    Eval {
        #[arg(long)]
        table: PathBuf,
        #[arg(long)]
        params: Option<PathBuf>,
        /// Only cases whose set is one of these.
        #[arg(long)]
        set: Vec<String>,
        /// Write cases where SimHash and the table disagree.
        #[arg(long)]
        differences: Option<PathBuf>,
        /// Write every case the table gets wrong, with the kind of error.
        #[arg(long)]
        errors: Option<PathBuf>,
        /// Write the table's first candidate for every case (id, table).
        #[arg(long)]
        predictions: Option<PathBuf>,
        /// Print the full JSON report instead of the percentage table.
        #[arg(long)]
        json: bool,
        cases: Vec<PathBuf>,
    },
    /// Error-driven corrections from corpus text (averaged perceptron), written
    /// as a new table of the same format.
    Train {
        #[arg(long)]
        table: PathBuf,
        #[arg(long)]
        params: Option<PathBuf>,
        #[arg(long, default_value = "data/homophones.tsv")]
        homophones: PathBuf,
        #[arg(long)]
        out: PathBuf,
        #[arg(long, default_value_t = 0.25)]
        rate: f32,
        #[arg(long, default_value_t = 0.0)]
        gamma: f32,
        #[arg(long, default_value_t = 1)]
        epochs: usize,
        /// Fraction of corpus lines to train on.
        #[arg(long, default_value_t = 0.05)]
        sample: f64,
        /// Fraction of corpus lines held out for measurement.
        #[arg(long, default_value_t = 0.002)]
        holdout: f64,
        #[arg(long, default_value_t = 2048)]
        batch: usize,
        /// Also compete against the reading written in kana (事 vs こと).
        #[arg(long)]
        kana: bool,
        #[arg(long, default_value_t = 0.25)]
        min_new: f32,
        corpus: Vec<PathBuf>,
    },
    /// Record cases with the Rust (Mozc dictionary) converter instead of my-ime's Swift helper.
    Record {
        /// Mozc dictionary_oss directory (dictionary00..09.txt, connection_single_column.txt, id.def).
        #[arg(long, default_value = "data/mozc")]
        dict: PathBuf,
        #[arg(long)]
        out: PathBuf,
        /// Case sources (make_cases.py output or recorded cases; their spans are ignored).
        sources: Vec<PathBuf>,
    },
    /// Convert one reading with the Rust converter and print the N-best and slots.
    Convert {
        #[arg(long, default_value = "data/mozc")]
        dict: PathBuf,
        #[arg(long, default_value_t = 8)]
        n: usize,
        reading: String,
    },
    /// Corrections learned on one set of recorded cases (dev); check them on
    /// another (validation).
    Fit {
        #[arg(long)]
        table: PathBuf,
        #[arg(long)]
        params: Option<PathBuf>,
        #[arg(long, default_value = "dev")]
        set: String,
        #[arg(long, default_value_t = 5)]
        epochs: usize,
        #[arg(long, default_value_t = 0.25)]
        rate: f32,
        /// Keep a correction only if at least this many cases asked for it.
        #[arg(long, default_value_t = 1)]
        min_support: usize,
        #[arg(long)]
        out: PathBuf,
        cases: Vec<PathBuf>,
    },
    /// Coordinate search of λ, bucket multipliers, margin and decisive on one set.
    Tune {
        #[arg(long)]
        table: PathBuf,
        #[arg(long)]
        params: Option<PathBuf>,
        #[arg(long, default_value = "dev")]
        set: String,
        #[arg(long, default_value_t = 3)]
        sweeps: usize,
        #[arg(long)]
        out: PathBuf,
        cases: Vec<PathBuf>,
    },
}

fn main() -> Result<()> {
    match Cli::parse().command {
        Command::Vocab {
            counts,
            homophones,
            top,
            extra,
            out,
        } => build::vocab(&counts, &homophones, top, &extra, &out),
        Command::Count {
            vocab,
            out,
            partitions,
            flush_entries,
            threads,
            context_top,
            skip_function,
            max_bytes,
            inputs,
        } => {
            if inputs.is_empty() {
                bail!("no corpus files given");
            }
            let vocab = Vocab::load(&vocab)?;
            count::count(
                &vocab,
                &inputs,
                &count::CountOptions {
                    output: out,
                    partitions,
                    flush_entries,
                    threads,
                    context_top,
                    skip_function,
                    max_bytes,
                },
            )
        }
        Command::Merge {
            dir,
            min_count,
            parallel,
            keep_runs,
        } => count::merge(&dir, min_count, parallel, keep_runs),
        Command::Table {
            vocab,
            counts,
            min_count,
            k0,
            epsilon,
            out,
        } => build::table(
            &vocab,
            &counts,
            &build::TableOptions {
                min_count,
                k0,
                epsilon,
                ..Default::default()
            },
            &out,
        ),
        Command::Prune {
            table,
            homophones,
            delta,
            out,
        } => build::prune(&table, &homophones, delta, &out),
        Command::Inspect { table, word, top } => inspect(&table, word.as_deref(), top),
        Command::Query {
            table,
            left,
            right,
            cands,
            params,
        } => {
            let table = PairTable::load(&table)?;
            let scorer = Scorer::new(&table, eval::load_params(params.as_deref())?);
            query(&scorer, &left, &right, &cands)
        }
        Command::Eval {
            table,
            params,
            set,
            differences,
            errors,
            predictions,
            json,
            cases,
        } => {
            let table = PairTable::load(&table)?;
            let scorer = Scorer::new(&table, eval::load_params(params.as_deref())?);
            let mut cases = eval::load(&cases)?;
            if !set.is_empty() {
                cases.retain(|c| set.contains(&c.case.set));
            }
            let report = eval::evaluate(
                &scorer,
                &cases,
                differences.as_deref(),
                errors.as_deref(),
                predictions.as_deref(),
            )?;
            if json {
                println!("{}", serde_json::to_string_pretty(&report)?);
            } else {
                print!("{}", eval::summary(&report));
                println!("errors (table): {}", report["errors"]);
                println!(
                    "table p50/p95: {:.0}/{:.0} µs",
                    report["table_us"]["p50"].as_f64().unwrap_or(0.0),
                    report["table_us"]["p95"].as_f64().unwrap_or(0.0)
                );
            }
            Ok(())
        }
        Command::Train {
            table,
            params,
            homophones,
            out,
            rate,
            gamma,
            epochs,
            sample,
            holdout,
            batch,
            kana,
            min_new,
            corpus,
        } => {
            let table = PairTable::load(&table)?;
            let params = eval::load_params(params.as_deref())?;
            let options = train::TrainOptions {
                rate,
                gamma,
                epochs,
                sample,
                holdout,
                batch_lines: batch,
                kana,
                min_new,
            };
            train::train(&table, params, &homophones, &corpus, &options, &out)
        }
        Command::Record { dict, out, sources } => {
            let started = std::time::Instant::now();
            let dictionary = ryu_core::lattice::Dictionary::load(&dict)?;
            eprintln!(
                "dictionary: {} entries in {:.1}s",
                dictionary.len(),
                started.elapsed().as_secs_f64()
            );
            record::record(&dictionary, &sources, &out)
        }
        Command::Convert { dict, n, reading } => {
            let dictionary = ryu_core::lattice::Dictionary::load(&dict)?;
            for path in dictionary.convert(&reading, n) {
                let words: Vec<String> = path
                    .nodes
                    .iter()
                    .map(|w| format!("{}/{}", w.surface, w.cost))
                    .collect();
                println!("{:>6}  {}  [{}]", path.cost, path.text(), words.join(" "));
            }
            println!("{}", record::span(&dictionary, &reading, "", "")["slots"]);
            Ok(())
        }
        Command::Fit {
            table,
            params,
            set,
            epochs,
            rate,
            min_support,
            out,
            cases,
        } => {
            let table = PairTable::load(&table)?;
            let params = eval::load_params(params.as_deref())?;
            let mut cases = eval::load(&cases)?;
            cases.retain(|c| c.case.set == set);
            if cases.is_empty() {
                bail!("no cases in set {set}");
            }
            train::fit(&table, params, &cases, epochs, rate, min_support, &out)
        }
        Command::Tune {
            table,
            params,
            set,
            sweeps,
            out,
            cases,
        } => {
            let table = PairTable::load(&table)?;
            let mut scorer = Scorer::new(&table, eval::load_params(params.as_deref())?);
            let mut cases = eval::load(&cases)?;
            cases.retain(|c| c.case.set == set);
            if cases.is_empty() {
                bail!("no cases in set {set}");
            }
            eval::tune(&mut scorer, &cases, sweeps);
            std::fs::write(
                &out,
                serde_json::to_string_pretty(&eval::ParamsFile::from(scorer.params))? + "\n",
            )?;
            eprintln!("wrote {}", out.display());
            Ok(())
        }
    }
}

fn inspect(path: &PathBuf, word: Option<&str>, top: usize) -> Result<()> {
    let table = PairTable::load(path)?;
    let vocab = table.vocab();
    let size = std::fs::metadata(path)?.len();
    let homophones = (0..vocab.len() as u32)
        .filter(|&id| vocab.is_homophone(id))
        .count();
    println!(
        "{}: {:.1} MB, vocab {} ({} homophones), {} entries",
        path.display(),
        size as f64 / 1e6,
        vocab.len(),
        homophones,
        table.len()
    );
    let mut histogram = [[0u64; 8]; BUCKETS];
    for a in 0..vocab.len() as u32 {
        for (_, k, value) in table.row(a) {
            let bin = ((value + 4.0).clamp(0.0, 7.99)) as usize;
            histogram[k as usize][bin] += 1;
        }
    }
    println!("value histogram per bucket (bins -4..4 step 1):");
    for (k, row) in histogram.iter().enumerate() {
        println!("  k={k}: {row:?}");
    }
    if let Some(word) = word {
        let normalized = ryu_core::normalize::normalize(word);
        let Some(id) = vocab.get(&normalized) else {
            bail!("{word} is not in the vocabulary")
        };
        let mut after: Vec<(f32, String)> = table
            .row(id)
            .map(|(b, k, v)| (v, format!("{word} …{k}… {}", vocab.surface(b))))
            .collect();
        let mut before: Vec<(f32, String)> = Vec::new();
        for a in 0..vocab.len() as u32 {
            for k in 0..BUCKETS as u8 {
                let value = table.get(a, id, k);
                if value != 0.0 {
                    before.push((value, format!("{} …{k}… {word}", vocab.surface(a))));
                }
            }
        }
        for (name, mut list) in [("after", std::mem::take(&mut after)), ("before", before)] {
            list.sort_by(|a, b| b.0.total_cmp(&a.0));
            println!("{name} {word}: {} entries; strongest:", list.len());
            for (value, text) in list.iter().take(top) {
                println!("  {value:+.2}  {text}");
            }
            println!("  weakest:");
            for (value, text) in list.iter().rev().take(top / 2) {
                println!("  {value:+.2}  {text}");
            }
        }
    }
    Ok(())
}

fn query(scorer: &Scorer, left: &str, right: &str, cands: &str) -> Result<()> {
    let table = scorer.table();
    let vocab = table.vocab();
    let context = scorer.context(left, right);
    let show = |id: Option<u32>| id.map_or("?".to_string(), |id| vocab.surface(id).to_string());
    println!(
        "left:  {:?}",
        context.left.iter().map(|&i| show(i)).collect::<Vec<_>>()
    );
    println!(
        "right: {:?}",
        context.right.iter().map(|&i| show(i)).collect::<Vec<_>>()
    );
    for candidate in cands.split(',') {
        let Some(x) = scorer.word_id(candidate) else {
            println!("{candidate}: not in vocabulary");
            continue;
        };
        let mut total = 0.0;
        let mut parts = Vec::new();
        for (offset, &id) in context.left.iter().rev().enumerate() {
            let distance = offset + 1;
            if let (Some(a), Some(k)) = (id, bucket(distance)) {
                let value = scorer.params.multipliers[k as usize] * table.get(a, x, k);
                if value != 0.0 {
                    parts.push(format!("{}(-{distance}) {value:+.2}", vocab.surface(a)));
                    total += value;
                }
            }
        }
        for (offset, &id) in context.right.iter().enumerate().take(MAX_DISTANCE) {
            let distance = offset + 1;
            if let (Some(b), Some(k)) = (id, bucket(distance)) {
                let value = scorer.params.multipliers[k as usize] * table.get(x, b, k);
                if value != 0.0 {
                    parts.push(format!("{}(+{distance}) {value:+.2}", vocab.surface(b)));
                    total += value;
                }
            }
        }
        println!(
            "{candidate} [{}]: evidence {total:+.2} (λ·={:+.2})  {}",
            if vocab.is_homophone(x) { "H" } else { "-" },
            scorer.params.lambda * total,
            parts.join(", ")
        );
    }
    Ok(())
}
