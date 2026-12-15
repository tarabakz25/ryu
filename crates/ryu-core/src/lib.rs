//! ryu: distance-bucketed co-occurrence weights (PMI) that rank homophones
//! next to a conventional lattice converter, without any neural model.

pub mod binio;
pub mod bucket;
pub mod lattice;
pub mod normalize;
pub mod resolve;
pub mod table;
pub mod tokenizer;
pub mod vocab;

pub use bucket::{BUCKETS, MAX_DISTANCE, bucket};
pub use resolve::{Candidate, Decision, Params, Scorer, Slot, Word};
pub use table::{PairTable, TableWriter};
pub use tokenizer::{Token, Tokenizer};
pub use vocab::{Vocab, VocabEntry};
