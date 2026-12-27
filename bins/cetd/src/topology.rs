//! Merged cluster topology: local device profile plus each admitted peer's profile.
use crate::LocalRuntime;
use anyhow::{Context, Result, bail};
use cet_api::{ApiAction, ApiRequest, Core, Query};
use cet_core::{ClusterTopology, ClusterTopologyProvider, PeerCatalog, PeerRoute};
use cet_fabric::probe::{PROBE_ALPN, ProbeConfig, run_probe};
use cet_net::{Endpoint, EndpointAddr, EndpointId, MeshClient};
use cet_plan::{PlanDevice, PlanLink};
use std::{
    collections::BTreeMap,
    sync::{Arc, RwLock},
    time::Duration,
};

const PEER_PROFILE_TIMEOUT: Duration = Duration::from_secs(2);

pub struct MeshTopology {
    // `None` only after `Drop`: a runtime cannot be dropped from async context.
    runtime: Option<tokio::runtime::Runtime>,
    client: MeshClient,
    peers: PeerCatalog,
    local: Arc<LocalRuntime>,
    local_id: EndpointId,
    links: RwLock<Vec<PlanLink>>,
}

impl MeshTopology {
    pub fn new(endpoint: Endpoint, peers: PeerCatalog, local: Arc<LocalRuntime>) -> Result<Self> {
        let local_id = endpoint.id();
        Ok(Self {
            runtime: Some(tokio::runtime::Runtime::new()?),
            client: MeshClient::new(endpoint),
            peers,
            local,
            local_id,
            links: RwLock::new(Vec::new()),
        })
    }

    /// Measured links from the probe refresher; `topology()` only reads this cache.
    pub fn refresh_links(&self, links: Vec<PlanLink>) {
        if let Ok(mut current) = self.links.write() {
            *current = links;
        }
    }

    pub fn links(&self) -> Vec<PlanLink> {
        self.links
            .read()
            .map(|links| links.clone())
            .unwrap_or_default()
    }

    /// Local runtime identity, used as the near end of every measured link.
    pub fn node_id(&self) -> String {
        self.local
            .snapshot()
            .nodes
            .first()
            .map_or_else(|| self.local_id.to_string(), |node| node.id.clone())
    }

    fn peer_profile(&self, node: &str, route: &PeerRoute) -> Result<Vec<PlanDevice>> {
        let runtime = self.runtime.as_ref().context("拓扑已关闭")?;
        let response = runtime
            .block_on(async {
                tokio::time::timeout(
                    PEER_PROFILE_TIMEOUT,
                    self.client.call(
                        route.address().clone(),
                        &ApiRequest {
                            id: format!("device-profile:{node}"),
                            token: route.scoped_token().into(),
                            action: ApiAction::Query {
                                query: Query::ClusterDeviceProfile,
                            },
                        },
                    ),
                )
                .await
            })?
            .context("peer 设备画像超时")?;
        if !response.result.ok {
            bail!(
                "{}",
                response
                    .result
                    .error
                    .map_or_else(|| "未知错误".into(), |error| error.message)
            );
        }
        let data = response.result.data.context("peer 设备画像缺少结果")?;
        serde_json::from_value(data["devices"].clone()).context("peer 设备画像格式无效")
    }
}

impl Drop for MeshTopology {
    fn drop(&mut self) {
        if let Some(runtime) = self.runtime.take() {
            // The daemon may be torn down from an async context; never block there.
            runtime.shutdown_background();
        }
    }
}

impl ClusterTopologyProvider for MeshTopology {
    fn topology(&self) -> Result<ClusterTopology> {
        let local = self
            .local
            .cluster_device_profile()
            .context("本地设备画像不可用")?;
        let mut devices = BTreeMap::<String, PlanDevice>::new();
        for device in serde_json::from_value::<Vec<PlanDevice>>(local["devices"].clone())
            .context("本地设备画像格式无效")?
        {
            devices.insert(device.id.clone(), device);
        }
        for node in self.peers.node_ids() {
            let Ok(route) = self.peers.resolve(&node) else {
                continue;
            };
            if route.address().id == self.local_id {
                continue;
            }
            match self.peer_profile(&node, &route) {
                Ok(peer_devices) => {
                    for device in peer_devices {
                        devices.insert(device.id.clone(), device);
                    }
                }
                Err(error) => eprintln!("跳过 peer {node} 的设备画像：{error:#}"),
            }
        }
        let devices = devices.into_values().collect::<Vec<_>>();
        let links = self
            .links
            .read()
            .map(|links| links.clone())
            .unwrap_or_default();
        let generation = blake3::hash(&serde_json::to_vec(
            &serde_json::json!({"devices":devices,"links":links}),
        )?)
        .to_hex()
        .to_string();
        Ok(ClusterTopology {
            generation,
            devices,
            links,
            unavailable: vec![],
        })
    }
}

/// How often every configured peer is re-measured, and the hard limit for one peer.
pub const DEFAULT_LINK_INTERVAL: Duration = Duration::from_secs(60);
pub const DEFAULT_LINK_TIMEOUT: Duration = Duration::from_secs(5);

/// Measures each paired peer with the bounded probe and publishes the result.
/// A peer that fails (or times out) keeps its previous link; it is never replaced
/// with zeros, so the UI can keep showing 「未测量」.
pub struct LinkRefresher {
    endpoint: Endpoint,
    peers: PeerCatalog,
    topology: Arc<MeshTopology>,
    interval: Duration,
    timeout: Duration,
    config: ProbeConfig,
}

impl LinkRefresher {
    pub fn new(
        endpoint: Endpoint,
        peers: PeerCatalog,
        topology: Arc<MeshTopology>,
        interval: Duration,
        timeout: Duration,
    ) -> Self {
        Self {
            endpoint,
            peers,
            topology,
            interval,
            timeout,
            config: ProbeConfig {
                pings: 5,
                burst_bytes: 512 * 1024,
            },
        }
    }

    pub fn spawn(
        endpoint: Endpoint,
        peers: PeerCatalog,
        topology: Arc<MeshTopology>,
        interval: Duration,
        timeout: Duration,
    ) -> tokio::task::JoinHandle<()> {
        let refresher = Self::new(endpoint, peers, topology, interval, timeout);
        tokio::spawn(async move {
            loop {
                refresher.refresh().await;
                tokio::time::sleep(refresher.interval).await;
            }
        })
    }

    /// One pass over every configured peer; failures never erase earlier results.
    pub async fn refresh(&self) {
        let mut measured = Vec::new();
        for node in self.peers.node_ids() {
            let Ok(route) = self.peers.resolve(&node) else {
                continue;
            };
            if route.address().id == self.endpoint.id() {
                continue;
            }
            match self.measure(&node, route.address().clone()).await {
                Some(link) => measured.push(link),
                None => eprintln!("链路探测失败：{node}"),
            }
        }
        if measured.is_empty() {
            return;
        }
        let mut merged = self.topology.links();
        for link in measured {
            merged.retain(|existing| existing.b != link.b);
            merged.push(link);
        }
        self.topology.refresh_links(merged);
    }

    async fn measure(&self, node: &str, address: EndpointAddr) -> Option<PlanLink> {
        let measured = tokio::time::timeout(self.timeout, async {
            let connection = self.endpoint.connect(address, PROBE_ALPN).await.ok()?;
            let (send, recv) = connection.open_bi().await.ok()?;
            let relayed = connection
                .paths()
                .iter()
                .any(|path| path.is_selected() && path.is_relay());
            let mut io = tokio::io::join(recv, send);
            let probe = run_probe(&mut io, &self.config).await.ok()?;
            connection.close(0u32.into(), b"probe finished");
            Some((probe, relayed))
        })
        .await;
        let (probe, relayed) = measured.ok()??;
        Some(PlanLink {
            a: self.topology.node_id(),
            b: node.into(),
            rtt_ms: probe.rtt_p50_ms,
            gbps: probe.up_mbps.min(probe.down_mbps) / 1000.0,
            relayed,
        })
    }
}
