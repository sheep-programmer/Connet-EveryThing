use crate::model::{PlanDevice, Sensitivity, Trust};
use crate::plan::{Warning, WarningKind};

impl Trust {
    pub fn allows(self, sensitivity: Sensitivity) -> bool {
        match sensitivity {
            Sensitivity::Public => true,
            Sensitivity::Private => matches!(self, Self::Own | Self::Trusted),
            Sensitivity::Confidential => self == Self::Own,
        }
    }

    fn label(self) -> &'static str {
        match self {
            Self::Own => "自有",
            Self::Trusted => "受信任",
            Self::Tenant => "租户",
        }
    }
}

pub fn filter_by_trust(
    devices: &[PlanDevice],
    sensitivity: Sensitivity,
) -> (Vec<PlanDevice>, Vec<Warning>) {
    let mut kept = Vec::new();
    let mut warnings = Vec::new();
    for device in devices {
        if device.trust.allows(sensitivity) {
            kept.push(device.clone());
        } else {
            warnings.push(Warning {
                kind: WarningKind::Excluded,
                device: Some(device.id.clone()),
                text: format!(
                    "{} 被排除：该请求的敏感级别不允许使用{}设备",
                    device.id,
                    device.trust.label()
                ),
            });
        }
    }
    (kept, warnings)
}

#[cfg(test)]
mod tests {
    use super::filter_by_trust;
    use crate::model::{DeviceKind, PlanDevice, Sensitivity, Trust};
    use crate::plan::WarningKind;

    fn device(id: &str, trust: Trust) -> PlanDevice {
        PlanDevice {
            id: id.into(),
            host: id.into(),
            kind: DeviceKind::Gpu,
            budget_bytes: 1,
            read_gbps: Some(1.0),
            trust,
        }
    }

    #[test]
    fn allows_covers_all_nine_combinations() {
        let cases = [
            (Trust::Own, Sensitivity::Public, true),
            (Trust::Own, Sensitivity::Private, true),
            (Trust::Own, Sensitivity::Confidential, true),
            (Trust::Trusted, Sensitivity::Public, true),
            (Trust::Trusted, Sensitivity::Private, true),
            (Trust::Trusted, Sensitivity::Confidential, false),
            (Trust::Tenant, Sensitivity::Public, true),
            (Trust::Tenant, Sensitivity::Private, false),
            (Trust::Tenant, Sensitivity::Confidential, false),
        ];
        for (trust, sensitivity, expected) in cases {
            assert_eq!(
                trust.allows(sensitivity),
                expected,
                "{trust:?} {sensitivity:?}"
            );
        }
    }

    #[test]
    fn confidential_excludes_trusted_and_tenant_devices_and_says_why() {
        let devices = vec![
            device("own", Trust::Own),
            device("trusted", Trust::Trusted),
            device("tenant", Trust::Tenant),
        ];
        let (kept, warnings) = filter_by_trust(&devices, Sensitivity::Confidential);
        assert_eq!(kept, vec![device("own", Trust::Own)]);
        assert_eq!(warnings.len(), 2);
        assert!(
            warnings
                .iter()
                .all(|warning| warning.kind == WarningKind::Excluded)
        );
        assert_eq!(warnings[0].device.as_deref(), Some("trusted"));
        assert_eq!(
            warnings[0].text,
            "trusted 被排除：该请求的敏感级别不允许使用受信任设备"
        );
        assert_eq!(
            warnings[1].text,
            "tenant 被排除：该请求的敏感级别不允许使用租户设备"
        );
    }

    #[test]
    fn private_keeps_trusted_but_excludes_tenants() {
        let devices = vec![
            device("own", Trust::Own),
            device("trusted", Trust::Trusted),
            device("tenant", Trust::Tenant),
        ];
        let (kept, warnings) = filter_by_trust(&devices, Sensitivity::Private);
        assert_eq!(kept.len(), 2);
        assert_eq!(warnings.len(), 1);
        assert_eq!(warnings[0].device.as_deref(), Some("tenant"));
    }

    #[test]
    fn public_keeps_everyone() {
        let devices = vec![
            device("own", Trust::Own),
            device("trusted", Trust::Trusted),
            device("tenant", Trust::Tenant),
        ];
        let (kept, warnings) = filter_by_trust(&devices, Sensitivity::Public);
        assert_eq!(kept, devices);
        assert!(warnings.is_empty());
    }
}
