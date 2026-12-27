//! Opaque capability credentials: server-side scope, expiry and revocation.
//! These are local/mesh bearer credentials, not Biscuit delegation tokens.
use anyhow::{Result, ensure};
use cet_api::{Command, Query, Risk};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ClusterSensitivity {
    Public,
    Private,
    Confidential,
}
impl ClusterSensitivity {
    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "public" => Some(Self::Public),
            "private" => Some(Self::Private),
            "confidential" => Some(Self::Confidential),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ClusterScope {
    pub models: Vec<String>,
    pub max_requests_per_minute: u32,
    pub max_sensitivity: ClusterSensitivity,
    pub may_host: bool,
    pub may_generate: bool,
}
impl ClusterScope {
    fn valid(&self) -> bool {
        !self.models.is_empty()
            && self.models.iter().all(|model| !model.is_empty())
            && self.max_requests_per_minute > 0
    }
    fn allows_model(&self, model: &str) -> bool {
        self.models.iter().any(|allowed| allowed == model)
    }
    fn allows_sensitivity(&self, sensitivity: &str) -> bool {
        ClusterSensitivity::parse(sensitivity)
            .is_some_and(|requested| requested <= self.max_sensitivity)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Grant {
    pub id: String,
    pub name: String,
    pub digest: String,
    pub pod_id: Option<String>,
    pub expires_at_ms: i64,
    pub revoked: bool,
    /// When present, remote use must match the authenticated transport key.
    #[serde(default)]
    pub peer_id: Option<String>,
    #[serde(default)]
    pub cluster: Option<ClusterScope>,
}
#[derive(Debug, Clone)]
pub enum Caller {
    Owner,
    Viewer(String),
    Tenant {
        id: String,
        pod_id: String,
    },
    Cluster {
        id: String,
        pod_id: Option<String>,
        scope: ClusterScope,
    },
}
impl Caller {
    pub fn id(&self) -> &str {
        match self {
            Self::Owner => "owner",
            Self::Viewer(id) | Self::Tenant { id, .. } | Self::Cluster { id, .. } => id,
        }
    }
    pub fn cluster_scope(&self) -> Option<&ClusterScope> {
        match self {
            Self::Cluster { scope, .. } => Some(scope),
            _ => None,
        }
    }
    pub fn is_owner(&self) -> bool {
        matches!(self, Self::Owner)
    }
    pub fn allows_command(&self, command: &Command) -> bool {
        if self.is_owner() {
            return true;
        }
        match (self, command) {
            (
                Self::Tenant { pod_id: scope, .. },
                Command::CreateDirectory { pod_id, .. }
                | Command::WriteFile { pod_id, .. }
                | Command::DeleteFile { pod_id, .. }
                | Command::RenameFile { pod_id, .. }
                | Command::BeginUpload { pod_id, .. }
                | Command::WriteUploadChunk { pod_id, .. }
                | Command::WriteUploadChunks { pod_id, .. }
                | Command::CompleteUpload { pod_id, .. }
                | Command::AbortUpload { pod_id, .. }
                | Command::SubmitJob { pod_id, .. }
                | Command::SubmitNativeJob { pod_id, .. },
            ) => scope == pod_id,
            (
                Self::Tenant { .. },
                Command::TerminalOpen { .. }
                | Command::TerminalWrite { .. }
                | Command::TerminalResize { .. }
                | Command::TerminalClose { .. }
                | Command::RemoteViewOpen
                | Command::RemoteViewClose { .. }
                | Command::RemoteInputEnable { .. }
                | Command::RemoteInput { .. }
                // Remote app launch and UI actions: the caller may ask, but each one is
                // an L3 approval the host owner decides, every time (no standing grant).
                | Command::AppLaunch { .. }
                | Command::AppUiAct { .. },
            ) => true,
            (
                Self::Cluster {
                    pod_id: Some(_),
                    scope,
                    ..
                },
                Command::ClusterPlan {
                    model_id,
                    sensitivity,
                    ..
                },
            ) => {
                scope.may_generate
                    && scope.allows_model(model_id)
                    && scope.allows_sensitivity(sensitivity)
            }
            (
                Self::Cluster {
                    pod_id: Some(_),
                    scope,
                    ..
                },
                Command::ClusterStart { .. } | Command::ClusterStop { .. },
            ) => scope.may_generate,
            (
                Self::Cluster {
                    pod_id: Some(_),
                    scope,
                    ..
                },
                Command::JoinCluster {
                    model_id,
                    sensitivity,
                    ttl_seconds,
                    ..
                },
            ) => {
                scope.may_host
                    && scope.allows_model(model_id)
                    && scope.allows_sensitivity(sensitivity)
                    && (1..=28_800).contains(ttl_seconds)
            }
            (
                Self::Cluster {
                    pod_id: Some(_),
                    scope,
                    ..
                },
                Command::StagePrepare { .. }
                | Command::StageLoad { .. }
                | Command::StageWarm { .. }
                | Command::StageStop { .. },
            ) => scope.may_host,
            _ => false,
        }
    }
    pub fn allows_query(&self, query: &Query, job_pod: Option<&str>) -> bool {
        if matches!(query, Query::Workspace) {
            return true; // LocalRuntime constructs a separately filtered view.
        }
        if self.is_owner() {
            return true;
        }
        match (self, query) {
            (
                Self::Viewer(_),
                Query::Info
                | Query::Snapshot
                | Query::Metrics { .. }
                | Query::Events { .. }
                | Query::AlertList,
            ) => true,
            (
                Self::Tenant { pod_id: scope, .. },
                Query::Files { pod_id, .. }
                | Query::ReadFile { pod_id, .. }
                | Query::FileInfo { pod_id, .. }
                | Query::ReadFileChunk { pod_id, .. }
                | Query::ReadFileChunks { pod_id, .. }
                | Query::Transfers { pod_id }
                | Query::Transfer { pod_id, .. },
            ) => scope == pod_id,
            (Self::Tenant { pod_id: scope, .. }, Query::JobOutput { .. }) => job_pod == Some(scope),
            (
                Self::Tenant { .. },
                Query::TerminalList
                | Query::TerminalRead { .. }
                | Query::TerminalStatus { .. }
                | Query::RemoteViewList
                | Query::RemoteViewFrame { .. }
                | Query::RemoteViewAudio { .. },
            ) => true,
            (Self::Cluster { scope, .. }, Query::ModelManifest { model_id }) => {
                scope.allows_model(model_id)
            }
            (Self::Cluster { .. }, Query::ModelList | Query::ClusterStatus { .. }) => true,
            (
                Self::Cluster {
                    pod_id: Some(_),
                    scope,
                    ..
                },
                Query::ClusterDeviceProfile,
            ) => scope.may_host,
            (
                Self::Cluster {
                    pod_id: Some(_),
                    scope,
                    ..
                },
                Query::ClusterPreview { .. },
            ) => scope.may_generate,
            (
                Self::Cluster {
                    pod_id: Some(_),
                    scope,
                    ..
                },
                Query::ClusterPlanRecord { .. } | Query::ClusterMetrics { .. },
            ) => scope.may_generate,
            (
                Self::Cluster {
                    pod_id: Some(_),
                    scope,
                    ..
                },
                Query::ModelShard { model_id, .. },
            ) => scope.may_host && scope.allows_model(model_id),
            (
                Self::Cluster {
                    pod_id: Some(_),
                    scope,
                    ..
                },
                Query::StageStatus { .. } | Query::StagePrefix { .. },
            ) => scope.may_host,
            (
                Self::Cluster {
                    pod_id: Some(_),
                    scope,
                    ..
                },
                Query::UsageReceipt { .. },
            ) => scope.may_generate,
            _ => false,
        }
    }
}
pub fn secret() -> Result<String> {
    let mut bytes = [0u8; 32];
    getrandom::fill(&mut bytes).map_err(|e| anyhow::anyhow!("OS randomness: {e}"))?;
    Ok(bytes.iter().map(|b| format!("{b:02x}")).collect())
}
pub fn digest(token: &str) -> String {
    blake3::hash(token.as_bytes()).to_hex().to_string()
}
pub fn issue(name: String, pod_id: Option<String>, ttl: u64, now: i64) -> Result<(Grant, String)> {
    ensure!(
        !name.trim().is_empty() && name.len() <= 80,
        "invalid token name"
    );
    ensure!(
        (1..=604800).contains(&ttl),
        "token lifetime must be 1..604800 seconds"
    );
    let token = secret()?;
    let hash = digest(&token);
    Ok((
        Grant {
            id: hash[..16].into(),
            name,
            digest: hash,
            pod_id,
            expires_at_ms: now + (ttl as i64) * 1000,
            revoked: false,
            peer_id: None,
            cluster: None,
        },
        token,
    ))
}
pub fn authenticate(token: &str, owner_digest: &str, grants: &[Grant], now: i64) -> Option<Caller> {
    if token.len() != 64 {
        return None;
    }
    let hash = digest(token);
    // Hash values have fixed length; comparison does not expose token prefixes.
    if hash == owner_digest {
        return Some(Caller::Owner);
    }
    grants
        .iter()
        .find(|g| {
            !g.revoked
                && g.expires_at_ms > now
                && g.digest == hash
                && g.cluster.as_ref().is_none_or(ClusterScope::valid)
        })
        .map(|g| {
            if let Some(scope) = &g.cluster {
                Caller::Cluster {
                    id: g.id.clone(),
                    pod_id: g.pod_id.clone(),
                    scope: scope.clone(),
                }
            } else {
                match &g.pod_id {
                    Some(pod_id) => Caller::Tenant {
                        id: g.id.clone(),
                        pod_id: pod_id.clone(),
                    },
                    None => Caller::Viewer(g.id.clone()),
                }
            }
        })
}
pub fn risk(command: &Command) -> Risk {
    match command {
        Command::CheckLocation { .. } => Risk::L0,
        Command::SetPodPaused { .. }
        | Command::CancelJob { .. }
        | Command::SnapshotPod { .. }
        | Command::CreateDirectory { .. }
        | Command::WriteFile { .. }
        | Command::DeleteFile { .. }
        | Command::RenameFile { .. }
        | Command::BeginUpload { .. }
        | Command::WriteUploadChunk { .. }
        | Command::WriteUploadChunks { .. }
        | Command::CompleteUpload { .. }
        | Command::AbortUpload { .. }
        | Command::SubmitJob { .. }
        | Command::TerminalWrite { .. }
        | Command::TerminalResize { .. }
        | Command::TerminalClose { .. }
        | Command::RemoteViewClose { .. }
        | Command::RemoteInput { .. } => Risk::L1,
        Command::RecallAll
        | Command::ResumeSharing
        | Command::SetTenantPermissions { .. }
        | Command::AlertSet { .. }
        | Command::AlertRemove { .. } => Risk::L2,
        Command::CreatePod { .. }
        | Command::ResizePod { .. }
        | Command::ExtendTenant { .. }
        | Command::SubmitNativeJob { .. }
        | Command::TerminalOpen { .. }
        | Command::AppLaunch { .. }
        | Command::AppUiAct { .. }
        | Command::JoinCluster { .. } => Risk::L3,
        Command::ClusterPlan { .. }
        | Command::StagePrepare { .. }
        | Command::StageLoad { .. }
        | Command::StageWarm { .. } => Risk::L1,
        Command::ClusterStop { .. } | Command::StageStop { .. } => Risk::L2,
        Command::ModelImport { .. }
        | Command::ModelRemove { .. }
        | Command::ClusterStart { .. } => Risk::L4,
        _ => Risk::L4,
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use cet_api::{AppUiActRequest, AppUiAction};
    #[test]
    fn cluster_scope_limits_models_rate_and_sensitivity() {
        let scope = ClusterScope {
            models: vec!["model-a".into()],
            max_requests_per_minute: 30,
            max_sensitivity: ClusterSensitivity::Private,
            may_host: true,
            may_generate: true,
        };
        let token = "11".repeat(32);
        let grant = Grant {
            id: "cluster".into(),
            name: "cluster scoped".into(),
            digest: digest(&token),
            pod_id: Some("node/pod".into()),
            expires_at_ms: 1000,
            revoked: false,
            peer_id: None,
            cluster: Some(scope.clone()),
        };
        let caller = authenticate(&token, "owner", &[grant], 1).unwrap();
        assert_eq!(caller.cluster_scope(), Some(&scope));
        let plan = |model: &str, sensitivity: &str| Command::ClusterPlan {
            model_id: model.into(),
            sensitivity: sensitivity.into(),
            devices: Vec::new(),
            cuts: None,
        };
        assert!(caller.allows_command(&plan("model-a", "private")));
        assert!(caller.allows_command(&plan("model-a", "public")));
        assert!(!caller.allows_command(&plan("model-b", "private")));
        assert!(!caller.allows_command(&plan("model-a", "confidential")));
        assert!(caller.allows_command(&Command::JoinCluster {
            run_id: "run".into(),
            model_id: "model-a".into(),
            stage: cet_api::StageDto {
                index: 0,
                layer_lo: 0,
                layer_hi: 1,
                holds_embed: true,
                holds_head: false,
                memory_bytes: 1024,
            },
            coordinator: "coordinator".into(),
            source: "source".into(),
            sensitivity: "private".into(),
            ttl_seconds: 60,
        }));
        assert_eq!(
            risk(&Command::ClusterStop {
                run_id: "run".into(),
                drain_seconds: 1,
            }),
            Risk::L2
        );

        let viewer = authenticate(
            &token,
            "owner",
            &[Grant {
                pod_id: None,
                ..grant_for_viewer(&token, scope)
            }],
            1,
        )
        .unwrap();
        assert!(!viewer.allows_command(&plan("model-a", "public")));
        assert!(!viewer.allows_command(&Command::ClusterStart {
            plan_id: "plan".into(),
            alternative: None,
        }));
    }

    #[test]
    fn app_access_is_approval_gated_for_remote_callers() {
        let launch = Command::AppLaunch {
            bundle_id: "com.apple.TextEdit".into(),
        };
        let act = Command::AppUiAct {
            request: AppUiActRequest {
                bundle_id: "com.apple.TextEdit".into(),
                element: "0.0".into(),
                expect_role: "AXButton".into(),
                expect_name: Some("存储".into()),
                find: None,
                expect_window: None,
                action: AppUiAction::Press,
            },
        };
        assert_eq!(risk(&launch), Risk::L3);
        assert_eq!(risk(&act), Risk::L3);
        assert!(Caller::Owner.allows_command(&launch));
        assert!(Caller::Owner.allows_command(&act));
        let tenant = Caller::Tenant {
            id: "agent".into(),
            pod_id: "pod".into(),
        };
        // A remote caller may ask to launch or act; the host owner decides each time.
        assert!(tenant.allows_command(&launch));
        assert!(tenant.allows_command(&act));
        assert!(!Caller::Viewer("viewer".into()).allows_command(&launch));
        // Reading what is installed or what is on screen stays with the local owner.
        assert!(!tenant.allows_query(&Query::AppList, None));
        assert!(!tenant.allows_query(&Query::AppFront, None));
        assert!(Caller::Owner.allows_query(&Query::AppFront, None));
        assert!(!tenant.allows_query(
            &Query::AppUiTree {
                bundle_id: "com.apple.TextEdit".into()
            },
            None
        ));
        assert!(!tenant.allows_query(
            &Query::AppLogs {
                bundle_id: "com.apple.TextEdit".into(),
                minutes: 15,
                limit: 100,
                contains: None,
            },
            None
        ));
    }

    fn grant_for_viewer(token: &str, scope: ClusterScope) -> Grant {
        Grant {
            id: "viewer".into(),
            name: "viewer".into(),
            digest: digest(token),
            pod_id: None,
            expires_at_ms: 1000,
            revoked: false,
            peer_id: None,
            cluster: Some(scope),
        }
    }

    #[test]
    fn expiry_revocation_and_scope() {
        let (mut grant, token) = issue("agent".into(), Some("node/pod".into()), 60, 0).unwrap();
        let caller = authenticate(&token, "owner", &[grant.clone()], 1).unwrap();
        assert!(!caller.allows_command(&Command::RecallAll));
        assert!(!caller.allows_query(&Query::Snapshot, None));
        assert!(caller.allows_query(
            &Query::Files {
                pod_id: "node/pod".into(),
                path: String::new()
            },
            None
        ));
        assert!(authenticate(&token, "owner", &[grant.clone()], 60000).is_none());
        grant.revoked = true;
        assert!(authenticate(&token, "owner", &[grant], 1).is_none());
    }

    #[test]
    fn tenant_and_viewer_cannot_read_the_hardware_profile() {
        let query: Query =
            serde_json::from_value(serde_json::json!({"type":"hw_profile"})).unwrap();
        assert!(Caller::Owner.allows_query(&query, None));
        assert!(!Caller::Viewer("v".into()).allows_query(&query, None));
        assert!(
            !Caller::Tenant {
                id: "t".into(),
                pod_id: "p".into(),
            }
            .allows_query(&query, None)
        );
    }
}
