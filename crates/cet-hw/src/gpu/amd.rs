use crate::{Confidence, GpuProfile, GpuVendor, Sourced};

#[derive(Debug, Clone, PartialEq)]
pub struct AmdCard {
    pub name: Option<String>,
    pub vram_total: Option<u64>,
    pub vram_used: Option<u64>,
}

pub fn parse_amd_cards(cards: &[AmdCard]) -> Vec<GpuProfile> {
    cards
        .iter()
        .map(|card| {
            let sourced = |value| Sourced {
                value,
                source: "sysfs".into(),
                confidence: Confidence::Reported,
            };
            let available = match (card.vram_total, card.vram_used) {
                (Some(total), Some(used)) if used <= total => Some(sourced(total - used)),
                _ => None,
            };
            GpuProfile {
                vendor: GpuVendor::Amd,
                name: card.name.clone().unwrap_or_else(|| "AMD GPU".into()),
                memory_total_bytes: card.vram_total.map(sourced),
                memory_available_bytes: available,
                read_gbps: None,
                unified_memory: false,
                driver: None,
                backends: vec![],
            }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn amd_unknown_memory_stays_none() {
        let cards = parse_amd_cards(&[AmdCard {
            name: Some("Radeon".into()),
            vram_total: None,
            vram_used: None,
        }]);
        assert_eq!(cards.len(), 1);
        assert_eq!(cards[0].memory_total_bytes, None);
        assert_eq!(cards[0].memory_available_bytes, None);
    }

    #[test]
    fn amd_available_is_total_minus_used() {
        let cards = parse_amd_cards(&[AmdCard {
            name: Some("Radeon".into()),
            vram_total: Some(100),
            vram_used: Some(25),
        }]);
        assert_eq!(cards[0].memory_available_bytes.as_ref().unwrap().value, 75);

        let cards = parse_amd_cards(&[AmdCard {
            name: Some("Radeon".into()),
            vram_total: Some(100),
            vram_used: Some(101),
        }]);
        assert_eq!(cards[0].memory_available_bytes, None);
    }
}
