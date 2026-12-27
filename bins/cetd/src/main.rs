//! CET daemon. All entry points converge on LocalRuntime::handle.
use anyhow::Result;
use cet_core::LocalRuntime;
use cetd::{FusionHandles, validate_daemon_config};
use clap::Parser;
use std::{
    collections::{HashMap, HashSet},
    fs::{self, OpenOptions},
    io::Write,
    net::SocketAddr,
    path::{Path, PathBuf},
    sync::Arc,
};

#[derive(Parser)]
#[command(version, about = "CET local/mesh backend daemon")]
struct Args {
    #[arg(long, default_value = ".cet-state")]
    data_dir: PathBuf,
    #[arg(long)]
    pod_root: Option<PathBuf>,
    #[arg(long, default_value = "127.0.0.1:4777")]
    listen: SocketAddr,
    #[arg(long, default_value = "127.0.0.1:4788")]
    gateway_listen: SocketAddr,
    #[arg(long, default_value_t = 1000)]
    tick_ms: u64,
    /// Enable encrypted P2P; no public relay is used unless --relay is set.
    #[arg(long)]
    mesh: bool,
    /// Explicit iroh relay URL. Use the same relay on both peers.
    #[arg(long, requires = "mesh")]
    relay: Option<String>,
    /// Authenticated endpoint public keys allowed to connect (repeatable).
    #[arg(long, requires = "mesh")]
    allow_peer: Vec<String>,
    /// Independent peer routes and scoped credentials; never written to daemon.json.
    #[arg(long, requires = "mesh")]
    peer_config: Option<PathBuf>,
    /// Announce this node on the local network (mDNS) so clients can find it by
    /// public key alone. Reveals presence to everyone on the LAN; off by default.
    #[arg(long, requires = "mesh")]
    lan: bool,
    /// Lend this much memory per paired device, in MiB, as encrypted blocks the device
    /// cannot read (0 = lend nothing). Only paired peers (--allow-peer) can use it.
    #[arg(long, requires = "mesh", default_value_t = 0)]
    memx_lend_mb: u64,
    /// Keep lent blocks in this directory so they survive a restart (default: memory only).
    #[arg(long, requires = "memx_lend_mb")]
    memx_lend_dir: Option<PathBuf>,
    /// Paired devices (EndpointAddr JSON, repeatable) that hold KV spilled from a stage that is
    /// over its KV budget. Without this, an over-budget batch is refused, as before.
    #[arg(long, requires = "mesh")]
    kv_spill_peer: Vec<PathBuf>,
    /// Copies of each spilled KV layer, on distinct --kv-spill-peer devices. With 2 or more, losing
    /// one device (for example a restart of a memory-only lender) costs nothing.
    #[arg(long, requires = "kv_spill_peer", default_value_t = 1)]
    kv_spill_replicas: usize,
    /// Run model stages in a separate provider process (path to `cet-provider`)
    /// instead of in-process. The provider is verified by the same conformance
    /// suite; its ABI must match this build.
    #[arg(long)]
    engine_provider: Option<PathBuf>,
    /// Launch the provider inside the `T2-Engine` sandbox (bubblewrap on Linux,
    /// Seatbelt on macOS). Requires --engine-provider.
    #[arg(long, requires = "engine_provider")]
    engine_sandbox: bool,
}

/// Publish daemon discovery metadata through a private, atomic replacement.
/// The final rename never follows an existing symlink, and readers never see a
/// partially written JSON document.
fn write_private_json(root: &Path, name: &str, value: &serde_json::Value) -> Result<()> {
    let final_path = root.join(name);
    let temp_path = root.join(format!(".{name}.{}.tmp", std::process::id()));
    let bytes = serde_json::to_vec_pretty(value)?;
    let result = (|| -> Result<()> {
        let mut options = OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options.open(&temp_path)?;
        file.write_all(&bytes)?;
        file.sync_all()?;
        fs::rename(&temp_path, &final_path)?;
        #[cfg(unix)]
        fs::File::open(root)?.sync_all()?;
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temp_path);
    }
    result
}

struct PendingPipeline;

impl cet_gateway::GenerationPipeline for PendingPipeline {
    fn forward(
        &self,
        _batch: cet_gateway::PipelineBatch,
    ) -> cet_gateway::Result<cet_gateway::PipelineOutput> {
        Err(cet_gateway::GatewayError::Retryable(
            "模型尚未进入 Serving 状态".into(),
        ))
    }

    fn prefix_available(&self, _tenant_id: &str, _hash: &str) -> cet_gateway::Result<bool> {
        Ok(false)
    }

    fn release(&self, _sequence: u64) -> cet_gateway::Result<()> {
        Ok(())
    }

    fn close(&self) {}
}

#[tokio::main]
async fn main() -> Result<()> {
    let args = Args::parse();
    #[cfg(not(unix))]
    if args.engine_provider.is_some() || args.engine_sandbox {
        anyhow::bail!("external engine providers require a Unix host");
    }
    validate_daemon_config(args.listen, std::env::consts::OS)?;
    let root = std::path::absolute(args.data_dir)?;
    let runtime = Arc::new(LocalRuntime::open(
        &root,
        args.pod_root.as_deref(),
        args.tick_ms,
    )?);
    let listener = tokio::net::TcpListener::bind(args.listen).await?;
    let gateway_config = cet_gateway::GatewayConfig {
        bind: args.gateway_listen,
        ..cet_gateway::GatewayConfig::default()
    };
    let gateway = cet_gateway::HttpGateway::new(
        gateway_config.clone(),
        Box::new(PendingPipeline),
        runtime.clone(),
    )?;
    let gateway_listener = gateway.bind().await?;
    runtime.set_cluster_drainer(gateway.clone());
    let gateway_address = gateway_listener.local_addr()?;
    // `--mesh` 只表示「开启加密 P2P 远程访问」，被控端（Android）需要它；
    // 融合宿主（跑模型阶段、参与集群）是另一件事，由显式请求触发：
    // `--kv-spill-peer` / `--memx-lend-mb` 或集群命令都会走各自的授权检查。
    // 把两者绑在一起会让 Android 连「被远程查看」都做不到。
    let fusion = FusionHandles::new(runtime.clone());
    fusion
        .stages()
        .set_kv_budget_bytes(gateway_config.kv_budget_bytes)?;
    // 进程外引擎提供者：把阶段执行整体切到一个独立进程（可选沙箱）。
    // 句柄活到进程结束，Drop 时杀掉提供者。
    #[cfg(unix)]
    let _engine_provider = if let Some(binary) = &args.engine_provider {
        let store = runtime.model_store();
        // 沙箱只有 Linux（bubblewrap）与 macOS（Seatbelt）有实现；其它平台
        // 明确拒绝，不静默退回无沙箱启动。
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        let mut supervisor = if args.engine_sandbox {
            cet_engine::ProviderSupervisor::spawn_sandboxed(binary, store.root(), false)?
        } else {
            cet_engine::ProviderSupervisor::spawn(binary, store.root())?
        };
        #[cfg(not(any(target_os = "linux", target_os = "macos")))]
        let mut supervisor = {
            anyhow::ensure!(
                !args.engine_sandbox,
                "本平台没有 T2-Engine 沙箱实现；去掉 --engine-sandbox 或改用 Linux/macOS"
            );
            cet_engine::ProviderSupervisor::spawn(binary, store.root())?
        };
        let client = supervisor.connect()?;
        let engine = cet_engine::ProviderEngine::new(client)?;
        fusion
            .stages()
            .set_engine(Box::new(engine), cet_engine::PROVIDER_ENGINE_ABI)?;
        eprintln!(
            "引擎提供者已启用：{}（沙箱：{}）",
            binary.display(),
            if args.engine_sandbox {
                "T2-Engine"
            } else {
                "无"
            }
        );
        Some(supervisor)
    } else {
        None
    };
    write_private_json(
        &root,
        "daemon.json",
        &serde_json::json!({"listen":listener.local_addr()?.to_string(),"gateway_listen":gateway_listener.local_addr()?.to_string(),"pid":std::process::id(),"protocol":1}),
    )?;
    eprintln!(
        "CET RPC listening on {}; owner credential: {}",
        listener.local_addr()?,
        root.join("owner.token").display()
    );
    let secret: cet_net::SecretKey = LocalRuntime::credential(&root, "mesh.key")?.parse()?;
    let coordinator = secret.public();
    let endpoint = if args.mesh {
        let lan = if args.lan {
            cet_net::LanDiscovery::Advertise
        } else {
            cet_net::LanDiscovery::Off
        };
        let endpoint = cet_net::bind_mesh_with(secret, args.relay.as_deref(), lan).await?;
        if args.relay.is_some() {
            tokio::time::timeout(std::time::Duration::from_secs(20), endpoint.online()).await?;
        }
        write_private_json(
            &root,
            "mesh-address.json",
            &serde_json::to_value(endpoint.addr())?,
        )?;
        eprintln!(
            "CET endpoint {}; share mesh-address.json (public address only)",
            endpoint.id()
        );
        Some(endpoint)
    } else {
        None
    };
    if !args.kv_spill_peer.is_empty() {
        let endpoint = endpoint
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("--kv-spill-peer requires --mesh"))?;
        let mut peers = Vec::new();
        for path in &args.kv_spill_peer {
            let address: cet_net::EndpointAddr =
                serde_json::from_str(&std::fs::read_to_string(path)?)?;
            peers.push(cet_memx::Peer::Mesh {
                endpoint: endpoint.clone(),
                address,
            });
        }
        let key = cet_memx::Key::load_or_create(&root.join("kv-spill.key"))?;
        anyhow::ensure!(
            (1..=args.kv_spill_peer.len()).contains(&args.kv_spill_replicas),
            "--kv-spill-replicas must be between 1 and the number of --kv-spill-peer devices ({})",
            args.kv_spill_peer.len()
        );
        let pool = cet_memx::RemotePool::new(key, peers, args.kv_spill_replicas)?;
        fusion
            .stages()
            .set_kv_spill(Box::new(cet_memx::RemoteKvSpill::new(
                tokio::runtime::Handle::current(),
                Arc::new(pool),
                cet_memx::DEFAULT_CHUNK_BYTES,
            )))?;
        eprintln!(
            "KV 外存已开启：超出预算的序列放到 {} 台已配对设备，每份保存 {} 个副本（只存密文）",
            args.kv_spill_peer.len(),
            args.kv_spill_replicas
        );
    }
    let mut services = tokio::task::JoinSet::new();
    let mut mesh_topology: Option<Arc<cetd::topology::MeshTopology>> = None;
    let mut peer_catalog: Option<cet_core::PeerCatalog> = None;
    let gateway_service = gateway.clone();
    services.spawn(async move {
        gateway_service.serve(gateway_listener).await?;
        Ok(())
    });
    let addresses = if let Some(path) = &args.peer_config {
        let endpoint = endpoint
            .as_ref()
            .expect("peer_config requires the mesh endpoint");
        let peers = cet_core::PeerCatalog::load(path)?;
        let addresses = peers.addresses();
        let topology = Arc::new(cetd::topology::MeshTopology::new(
            endpoint.clone(),
            peers.clone(),
            runtime.clone(),
        )?);
        runtime.set_cluster_topology_provider(topology.clone());
        runtime.set_peer_adapter(Arc::new(
            cet_core::MeshPeerAdapter::new(endpoint.clone(), peers.clone(), coordinator)?
                .with_local(&runtime),
        ));
        mesh_topology = Some(topology);
        peer_catalog = Some(peers);
        addresses
    } else {
        runtime.set_peer_adapter(Arc::new(cet_core::LocalPeerAdapter::new(
            &runtime,
            LocalRuntime::credential(&root, "owner.token")?,
            coordinator,
        )));
        HashMap::new()
    };
    services.spawn(
        cetd::ServingWatcher {
            runtime: runtime.clone(),
            gateway: gateway.clone(),
            endpoint: if args.peer_config.is_some() {
                endpoint.clone()
            } else {
                None
            },
            addresses,
            coordinator,
            gateway_address,
        }
        .run(),
    );
    let local = runtime.clone();
    services.spawn(cet_net::serve_local(
        listener,
        Arc::new(move |r| local.handle(r, false)),
    ));
    if let Some(endpoint) = &endpoint {
        let allowed = args
            .allow_peer
            .iter()
            .map(|id| id.parse::<cet_net::EndpointId>())
            .collect::<std::result::Result<HashSet<_>, _>>()?;
        let shared = runtime.clone();
        let admitted = runtime.clone();
        let pairing = runtime.clone();
        let mut mesh_services = fusion.stage_fabric_services();
        if args.memx_lend_mb > 0 {
            let quota = args.memx_lend_mb.saturating_mul(1024 * 1024);
            let lender = Arc::new(match &args.memx_lend_dir {
                Some(dir) => cet_memx::Lender::open(dir, quota)?,
                None => cet_memx::Lender::new(quota),
            });
            mesh_services.insert(cet_memx::MEMX_ALPN, cet_memx::lender_service(lender));
            eprintln!(
                "内存借出已开启：每台已配对设备最多 {} MiB（只存密文，{}）",
                args.memx_lend_mb,
                if args.memx_lend_dir.is_some() {
                    "保存到磁盘，重启后保留"
                } else {
                    "只在内存中，重启即丢失"
                }
            );
        }
        if mesh_topology.is_some() {
            mesh_services.insert(
                cet_fabric::probe::PROBE_ALPN,
                cet_fabric::probe::probe_service(),
            );
            if let (Some(topology), Some(peers)) = (mesh_topology.clone(), peer_catalog.clone()) {
                cetd::topology::LinkRefresher::spawn(
                    endpoint.clone(),
                    peers,
                    topology,
                    cetd::topology::DEFAULT_LINK_INTERVAL,
                    cetd::topology::DEFAULT_LINK_TIMEOUT,
                );
            }
        }
        services.spawn(cet_net::serve_mesh_with_services(
            endpoint.clone(),
            Arc::new(move |id| allowed.contains(&id) || admitted.admits_peer(&id.to_string())),
            Arc::new(move |id, r| shared.handle_from_peer(r, &id.to_string())),
            Some(Arc::new(move |id, request| {
                pairing.redeem_pairing(&id.to_string(), request)
            })),
            Arc::new(cet_net::PairRateLimiter::default_limits()),
            mesh_services,
        ));
    }
    let result = tokio::select! {signal=tokio::signal::ctrl_c()=>signal.map_err(anyhow::Error::from),completed=services.join_next()=>match completed{Some(r)=>r?,None=>Ok(())}};
    fusion.shutdown();
    if let Some(endpoint) = endpoint {
        endpoint.close().await;
    }
    services.abort_all();
    while services.join_next().await.is_some() {}
    drop(runtime);
    result
}
