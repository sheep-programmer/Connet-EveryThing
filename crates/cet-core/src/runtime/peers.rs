use anyhow::{Context, Result, ensure};
use cet_auth::ClusterSensitivity;
use cet_net::EndpointAddr;
use serde::Deserialize;
use std::{
    collections::{BTreeMap, BTreeSet},
    fmt,
    fs::File,
    io::Read,
    path::Path,
};

const MAX_PEER_CONFIG_BYTES: u64 = 1024 * 1024;

#[derive(Clone)]
pub struct PeerRoute {
    address: EndpointAddr,
    scoped_token: String,
}
impl PeerRoute {
    pub fn address(&self) -> &EndpointAddr {
        &self.address
    }
    pub fn scoped_token(&self) -> &str {
        &self.scoped_token
    }
}
impl fmt::Debug for PeerRoute {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("PeerRoute")
            .field("address", &self.address)
            .field("scoped_token", &"[已隐藏]")
            .finish()
    }
}

#[derive(Clone)]
pub struct PeerCatalog {
    routes: BTreeMap<String, PeerRoute>,
}
impl PeerCatalog {
    pub fn node_ids(&self) -> Vec<String> {
        self.routes.keys().cloned().collect()
    }

    pub fn load(path: &Path) -> Result<Self> {
        let mut bytes = Vec::new();
        File::open(path)
            .with_context(|| "无法打开 peer 配置")?
            .take(MAX_PEER_CONFIG_BYTES + 1)
            .read_to_end(&mut bytes)
            .with_context(|| "无法读取 peer 配置")?;
        ensure!(
            bytes.len() as u64 <= MAX_PEER_CONFIG_BYTES,
            "peer 配置超过 1 MiB"
        );
        let file: PeerFile = serde_json::from_slice(&bytes).with_context(|| "peer 配置格式无效")?;
        let mut routes = BTreeMap::new();
        let mut nodes = BTreeSet::new();
        for entry in file.peers {
            ensure!(
                !entry.node_id.is_empty()
                    && entry.node_id.len() <= 128
                    && nodes.insert(entry.node_id.clone()),
                "peer 节点 ID 为空、过长或重复"
            );
            let PeerCredential::Scoped { token } = entry.credential;
            ensure!(
                token.len() == 64 && token.bytes().all(|byte| byte.is_ascii_hexdigit()),
                "peer 必须使用有效的 scoped credential"
            );
            routes.insert(
                entry.node_id,
                PeerRoute {
                    address: entry.address,
                    scoped_token: token,
                },
            );
        }
        Ok(Self { routes })
    }

    pub fn addresses(&self) -> std::collections::HashMap<String, cet_net::EndpointAddr> {
        self.routes
            .iter()
            .map(|(node, route)| (node.clone(), route.address().clone()))
            .collect()
    }

    pub fn resolve(&self, node_id: &str) -> Result<PeerRoute> {
        self.routes
            .get(node_id)
            .cloned()
            .with_context(|| "找不到指定的 peer 节点")
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PeerFile {
    peers: Vec<PeerEntry>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PeerEntry {
    node_id: String,
    address: EndpointAddr,
    credential: PeerCredential,
}
#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
enum PeerCredential {
    Scoped { token: String },
}

pub fn planner_sensitivity(sensitivity: ClusterSensitivity) -> cet_plan::Sensitivity {
    match sensitivity {
        ClusterSensitivity::Public => cet_plan::Sensitivity::Public,
        ClusterSensitivity::Private => cet_plan::Sensitivity::Private,
        ClusterSensitivity::Confidential => cet_plan::Sensitivity::Confidential,
    }
}
