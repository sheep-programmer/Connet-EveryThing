use crate::{Confidence, GpuBackend, GpuProfile, GpuVendor, Sourced};

pub fn parse_apple_displays(json: &str, total_memory_bytes: u64) -> Vec<GpuProfile> {
    let Ok(root) = serde_json::from_str::<serde_json::Value>(json) else {
        return vec![];
    };
    let Some(displays) = root.get("SPDisplaysDataType").and_then(|v| v.as_array()) else {
        return vec![];
    };
    let memory_limit = total_memory_bytes / 3 * 2 + (total_memory_bytes % 3) * 2 / 3;
    displays
        .iter()
        .filter_map(|display| display.get("sppci_model")?.as_str())
        .filter(|name| !name.trim().is_empty())
        .filter(|name| name.trim_start().starts_with("Apple "))
        .map(|name| {
            let sourced = |value| Sourced {
                value,
                source: "unified-memory-estimate".into(),
                confidence: Confidence::Estimated,
            };
            GpuProfile {
                vendor: GpuVendor::Apple,
                name: name.into(),
                memory_total_bytes: Some(sourced(memory_limit)),
                memory_available_bytes: Some(sourced(memory_limit)),
                read_gbps: None,
                unified_memory: true,
                driver: None,
                backends: vec![GpuBackend::Metal],
            }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Confidence;

    #[test]
    fn apple_estimates_two_thirds_of_unified_memory() {
        let json = r#"{"SPDisplaysDataType":[{"sppci_model":"Apple M4 Pro"}]}"#;
        let cards = parse_apple_displays(json, 48 * (1u64 << 30));
        assert_eq!(cards.len(), 1);
        assert_eq!(cards[0].name, "Apple M4 Pro");
        assert_eq!(
            cards[0].memory_total_bytes.as_ref().unwrap().value,
            32 * (1u64 << 30)
        );
        assert_eq!(
            cards[0].memory_total_bytes.as_ref().unwrap().confidence,
            Confidence::Estimated
        );
        assert!(cards[0].unified_memory);
    }

    #[test]
    fn non_apple_adapters_are_not_fabricated_as_unified_memory_gpus() {
        let json = r#"{"SPDisplaysDataType":[{"sppci_model":"AMD Radeon Pro 580"},{"sppci_model":"NVIDIA GeForce GTX 680"}]}"#;
        assert!(parse_apple_displays(json, 32 * (1u64 << 30)).is_empty());
    }

    #[test]
    fn apple_garbage_yields_nothing() {
        for input in ["", "not json", "{}", r#"{"SPDisplaysDataType":[{}]}"#] {
            assert!(parse_apple_displays(input, 1024).is_empty());
        }
    }
}
