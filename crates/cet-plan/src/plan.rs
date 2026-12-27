use crate::calibrate::Confidence;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Mode {
    Single,
    Replicas { n: u32 },
    Pipeline,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Stage {
    pub device: String,
    pub layer_lo: u32,
    pub layer_hi: u32,
    pub holds_embed: bool,
    pub holds_head: bool,
    pub weight_bytes: u64,
    pub kv_bytes: u64,
    pub ms_per_token: f64,
}

/// Coarse estimates; Plan 2 replaces them once compute-throughput profiles are available.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Predicted {
    pub fits: bool,
    pub ttft_ms: f64,
    pub decode_tok_s_single: f64,
    pub decode_tok_s_aggregate: f64,
    pub bottleneck: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WarningKind {
    RelayedLink,
    SlowLink,
    TightMemory,
    UnknownSpeed,
    Excluded,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Warning {
    pub kind: WarningKind,
    pub device: Option<String>,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Plan {
    pub mode: Mode,
    pub replicas: Vec<Vec<Stage>>,
    pub predicted: Predicted,
    pub warnings: Vec<Warning>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PlanSet {
    pub baseline: Option<Plan>,
    pub alternatives: Vec<Plan>,
    pub verdict: Verdict,
    pub excluded: Vec<Warning>,
    pub confidence: Confidence,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Suggestion {
    AddDevice,
    SmallerQuant,
    ShorterContext,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Verdict {
    Worth,
    NotWorth {
        reason: String,
    },
    DoesNotFit {
        missing_bytes: u64,
        suggestions: Vec<Suggestion>,
    },
}
