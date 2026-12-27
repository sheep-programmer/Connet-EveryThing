use serde::{Deserialize, Serialize};
use std::collections::{HashMap, VecDeque};

const ALPHA: f64 = 0.3;
const MIN_SCALE: f64 = 0.2;
const MAX_SCALE: f64 = 5.0;
const ERROR_HISTORY: usize = 20;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Confidence {
    High,
    Medium,
    Low,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Default)]
pub struct Calibration {
    read_scales: HashMap<String, f64>,
    rtt_scales: HashMap<String, f64>,
    errors: VecDeque<f64>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Observation {
    pub predicted_ms: f64,
    pub observed_ms: f64,
}

impl Calibration {
    pub fn observe_stage(&mut self, device: &str, observation: Observation) {
        if !self.record_error(observation) {
            return;
        }
        let target = observation.predicted_ms / observation.observed_ms;
        update_scale(self.read_scales.entry(device.into()).or_insert(1.0), target);
    }

    pub fn observe_hop(&mut self, a_host: &str, b_host: &str, observation: Observation) {
        if !self.record_error(observation) {
            return;
        }
        let target = observation.observed_ms / observation.predicted_ms;
        update_scale(
            self.rtt_scales
                .entry(link_key(a_host, b_host))
                .or_insert(1.0),
            target,
        );
    }

    pub fn read_scale(&self, device: &str) -> f64 {
        self.read_scales.get(device).copied().unwrap_or(1.0)
    }

    pub fn rtt_scale(&self, a_host: &str, b_host: &str) -> f64 {
        self.rtt_scales
            .get(&link_key(a_host, b_host))
            .copied()
            .unwrap_or(1.0)
    }

    pub fn confidence(&self) -> Confidence {
        if self.errors.len() < 5 {
            return Confidence::Low;
        }
        let mean = self.errors.iter().sum::<f64>() / self.errors.len() as f64;
        if mean < 0.15 {
            Confidence::High
        } else if mean < 0.35 {
            Confidence::Medium
        } else {
            Confidence::Low
        }
    }

    fn record_error(&mut self, observation: Observation) -> bool {
        if !observation.predicted_ms.is_finite()
            || observation.predicted_ms <= 0.0
            || !observation.observed_ms.is_finite()
            || observation.observed_ms <= 0.0
        {
            return false;
        }
        if self.errors.len() == ERROR_HISTORY {
            self.errors.pop_front();
        }
        self.errors.push_back(
            (observation.observed_ms - observation.predicted_ms).abs() / observation.observed_ms,
        );
        true
    }
}

fn update_scale(current: &mut f64, target: f64) {
    let target = target.clamp(MIN_SCALE, MAX_SCALE);
    *current = (*current + ALPHA * (target - *current)).clamp(MIN_SCALE, MAX_SCALE);
}

fn link_key(a_host: &str, b_host: &str) -> String {
    let (first, second) = if a_host <= b_host {
        (a_host, b_host)
    } else {
        (b_host, a_host)
    };
    format!("{}:{first}{second}", first.len())
}

#[cfg(test)]
mod tests {
    use super::{Calibration, Confidence, Observation};

    fn observation(predicted_ms: f64, observed_ms: f64) -> Observation {
        Observation {
            predicted_ms,
            observed_ms,
        }
    }

    #[test]
    fn scale_converges_to_the_true_ratio() {
        let mut calibration = Calibration::default();
        for _ in 0..20 {
            calibration.observe_stage("gpu", observation(10.0, 20.0));
            calibration.observe_hop("a", "b", observation(10.0, 20.0));
        }
        assert!((0.45..=0.55).contains(&calibration.read_scale("gpu")));
        assert!((1.9..=2.1).contains(&calibration.rtt_scale("a", "b")));
    }

    #[test]
    fn scale_is_clamped() {
        let mut calibration = Calibration::default();
        for _ in 0..30 {
            calibration.observe_stage("slow", observation(1.0, 100.0));
            calibration.observe_hop("slow-a", "slow-b", observation(1.0, 100.0));
            calibration.observe_stage("fast", observation(100.0, 1.0));
            calibration.observe_hop("fast-a", "fast-b", observation(100.0, 1.0));
        }
        assert!((calibration.read_scale("slow") - 0.2).abs() < 0.001);
        assert!((calibration.rtt_scale("slow-a", "slow-b") - 5.0).abs() < 0.001);
        assert!((calibration.read_scale("fast") - 5.0).abs() < 0.001);
        assert!((calibration.rtt_scale("fast-a", "fast-b") - 0.2).abs() < 0.001);
        assert_eq!(calibration.read_scale("unknown"), 1.0);
        assert_eq!(calibration.rtt_scale("unknown-a", "unknown-b"), 1.0);
    }

    #[test]
    fn garbage_observations_are_ignored() {
        let mut calibration = Calibration::default();
        for observed in [0.0, -1.0, f64::NAN, f64::INFINITY] {
            calibration.observe_stage("gpu", observation(10.0, observed));
            calibration.observe_hop("a", "b", observation(10.0, observed));
        }
        calibration.observe_stage("gpu", observation(0.0, 10.0));
        calibration.observe_stage("gpu", observation(f64::NAN, 10.0));
        assert_eq!(calibration.read_scale("gpu"), 1.0);
        assert_eq!(calibration.rtt_scale("a", "b"), 1.0);
        assert!(calibration.errors.is_empty());
    }

    #[test]
    fn confidence_needs_at_least_five_samples() {
        let mut calibration = Calibration::default();
        for _ in 0..4 {
            calibration.observe_stage("gpu", observation(10.0, 10.0));
            assert_eq!(calibration.confidence(), Confidence::Low);
        }
        calibration.observe_stage("gpu", observation(10.0, 10.0));
        assert_eq!(calibration.confidence(), Confidence::High);
    }

    #[test]
    fn accurate_predictions_give_high_confidence_and_wild_ones_give_low() {
        let mut calibration = Calibration::default();
        for _ in 0..5 {
            calibration.observe_stage("gpu", observation(10.0, 10.0));
        }
        assert_eq!(calibration.confidence(), Confidence::High);
        for _ in 0..20 {
            calibration.observe_stage("gpu", observation(10.0, 40.0));
        }
        assert_eq!(calibration.confidence(), Confidence::Low);
    }

    #[test]
    fn calibration_serializes_and_round_trips() {
        let mut calibration = Calibration::default();
        calibration.observe_stage("gpu", observation(10.0, 20.0));
        calibration.observe_hop("a", "b", observation(10.0, 20.0));
        let json = serde_json::to_string(&calibration).unwrap();
        let restored: Calibration = serde_json::from_str(&json).unwrap();
        assert_eq!(restored, calibration);
        assert_eq!(restored.read_scale("gpu"), calibration.read_scale("gpu"));
        assert_eq!(
            restored.rtt_scale("a", "b"),
            calibration.rtt_scale("a", "b")
        );
    }
}
