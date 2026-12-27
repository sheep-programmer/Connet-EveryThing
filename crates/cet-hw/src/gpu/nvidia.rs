use crate::{Confidence, GpuBackend, GpuProfile, GpuVendor, Sourced};

pub fn parse_nvidia_smi(csv: &str) -> Vec<GpuProfile> {
    csv.lines()
        .filter_map(|line| {
            let fields: Vec<_> = line.split(',').map(str::trim).collect();
            if fields.len() != 4 || fields[0].is_empty() {
                return None;
            }
            let total = fields[1].parse::<u64>().ok()?.checked_mul(1048576)?;
            let available = fields[2].parse::<u64>().ok()?.checked_mul(1048576)?;
            let sourced = |value| Sourced {
                value,
                source: "nvidia-smi".into(),
                confidence: Confidence::Reported,
            };
            Some(GpuProfile {
                vendor: GpuVendor::Nvidia,
                name: fields[0].into(),
                memory_total_bytes: Some(sourced(total)),
                memory_available_bytes: Some(sourced(available)),
                read_gbps: None,
                unified_memory: false,
                driver: (!fields[3].is_empty()).then(|| fields[3].into()),
                backends: vec![GpuBackend::Cuda],
            })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Confidence, GpuBackend};

    const TWO_CARDS: &str = "NVIDIA GeForce RTX 4090, 24564, 23800, 560.35\nNVIDIA GeForce RTX 3060, 12288, 12000, 560.35\n";

    #[test]
    fn nvidia_two_cards() {
        let cards = parse_nvidia_smi(TWO_CARDS);
        assert_eq!(cards.len(), 2);
        assert_eq!(
            cards[0].memory_total_bytes.as_ref().unwrap().value,
            24564 * 1048576
        );
        assert_eq!(
            cards[0].memory_available_bytes.as_ref().unwrap().value,
            23800 * 1048576
        );
        assert_eq!(cards[0].driver.as_deref(), Some("560.35"));
        assert_eq!(cards[0].backends, vec![GpuBackend::Cuda]);
        assert_eq!(
            cards[0].memory_total_bytes.as_ref().unwrap().confidence,
            Confidence::Reported
        );
    }

    #[test]
    fn nvidia_garbage_yields_nothing() {
        for input in ["", "not,csv", "a,b,c,d", "\u{0}\u{0}"] {
            assert!(parse_nvidia_smi(input).is_empty(), "input: {input:?}");
        }
    }

    #[test]
    fn nvidia_skips_only_the_bad_line() {
        let input = format!("bad,line\n{TWO_CARDS}");
        assert_eq!(parse_nvidia_smi(&input).len(), 2);
    }
}
