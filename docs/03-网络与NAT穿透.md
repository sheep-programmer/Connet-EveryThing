# 03 · 网络连接与 NAT 穿透

> 本文描述目标网络架构。当前实现为 iroh QUIC、手动公钥准入或 CLI 邀请配对、可选外部 iroh Relay；业务 ALPN 是 `cet/control/1`，配对 ALPN 是 `cet/pair/1`。邀请传递公共地址并生成连接配置，尚无 mDNS、Beacon、二维码或自动地址更新。已验证本机真实 QUIC，公网 NAT、跨运营商直连率和 Relay 部署仍未实测；操作与限制见 [16 · 后端实现与运行指南](16-后端实现与运行指南.md)。

## 1. 选型：站在 iroh 1.x 上

| 方案 | 优点 | 缺点 | 结论 |
|------|------|------|------|
| **iroh 1.x** | 已经稳定（2026-06）；用公钥拨号；QNT 打洞复用 QUIC 的加密、丢包恢复和拥塞控制；**Multipath 可以在同一连接内热切换路径**；中继无状态、可自建；支持自定义 transport；有多语言绑定 | 生态比 libp2p 小；浏览器端目前只能走中继 | **选用** |
| libp2p | 模块齐全，DCUtR 有大规模测量数据 | 栈很重，端到端直连率偏低（约 70% 乘以前置条件成功率），多路径不成熟 | 不选，但借鉴它的测量方法 |
| 自研（WireGuard / boringtun + 自研打洞） | 完全可控 | 工程量巨大，还要重复造 iroh 已经做好的东西 | 不选 |
| WebRTC | 浏览器原生 | 原生端栈很重，SDP 和信令繁琐 | 只作为浏览器直连的后续补充 transport |

**封装原则**：业务代码只依赖 CET 自己的 `cet-net` trait（`dial(NodeId, Alpn)`、`accept()`、`path_info()`），不直接调用 iroh API。这样 iroh 将来出现破坏性变更、或者需要接入 WebRTC transport 时，只需要改适配层。

## 2. 节点发现（Discovery）

按优先级并发进行，第一个可用结果立即用于拨号：

1. **本地缓存**：上次成功的直连地址和中继，0 RTT 尝试。
2. **局域网 mDNS**（`_cet._udp.local`）：同一局域网内毫秒级发现，完全不经过外网。
3. **Beacon（自建协调服务）**：节点上线时发布已签名的地址记录 `{NodeId, home_relay, direct_addrs[], nat_profile, ts, sig}`。Beacon 只提供记录查询，不能伪造记录，因为记录由节点私钥签名。
4. **pkarr / DNS**：iroh 原生支持，记录发布到 DNS 服务器或 **Mainline DHT**。这样**没有任何 CET 服务器时，两台设备也能互相找到**（纯 P2P 模式）。
5. **对端转告**：Mesh 内已经连通的第三个节点可以转告目标节点的最新地址（gossip，基于 iroh-gossip）。

## 3. 连接建立：路径阶梯 + 并发竞速

```
时间 →
t=0      ┬─ 直接拨号：缓存地址 / mDNS / IPv6 全局地址 / 映射端口  ──┐
         ├─ 经 home relay 建立加密连接（保证立刻可用）            ──┤→ 先通先用
t≈RTT    ├─ QNT 打洞（双方经已建连接交换候选地址，同步打洞）       ──┤   Multipath 中
t≈2s     ├─ （可选）生日悖论增强：仅 EIM↔EDM 组合                 ──┤   保留多条路径
         └─ 同伴中继路径（若直连失败）                              ──┘   持续择优
```

完整阶梯（优先级从高到低）：

| 级别 | 路径 | 说明 |
|------|------|------|
| P0 | 同一局域网直连 | mDNS 或候选地址中有同网段地址 |
| P1 | **IPv6 直连** | 国内移动网络和家宽的 IPv6 普及率已经很高，IPv6 没有 NAT，只需穿过防火墙。这一级对国内场景收益巨大，**默认开启，并在 UI 中提示用户打开光猫和路由器的 IPv6** |
| P2 | 端口映射直连 | UPnP-IGD / NAT-PMP / **PCP** 自动映射（iroh 自带 portmapper），映射成功后相当于拥有公网端口 |
| P3 | **QNT 打洞** | 在 QUIC 连接内交换候选地址并同步打洞（draft-seemann-quic-nat-traversal），打洞包同样加密 |
| P4 | 对称 NAT 增强（可选） | 端口预测（顺序递增型 NAT）加生日悖论（EIM↔EDM 组合，256×256 约 64% 成功率）。**双 EDM 时不尝试**（成功率趋近于 0），直接走中继 |
| P5 | **同伴中继（Peer Relay）** | Mesh 内有公网 IP 或已做端口映射的节点（如家里有公网 IPv4 的 NAS、一台小 VPS）充当 UDP 中继。延迟和带宽通常远好于公共中继 |
| P6 | 自建中继 | 部署在用户自己 VPS 上的 `cet-relay`（基于 iroh-relay）。UDP 不通时走 **HTTPS/443 WebSocket**，可以穿过只放行 Web 的企业网络 |
| P7 | 公共中继 | 官方或社区维护，限速限量，只用于兜底 |

**Multipath 的作用**：中继路径不会因为直连成功而关闭，它作为冷备路径继续以低频心跳保活。直连因为网络切换（Wi-Fi ↔ 4G/5G）中断时，**连接本身不断**，流量瞬间回落到中继，等新的直连打通后再切回。上层的远程桌面和任务流全程无感。

## 4. NAT 画像（NAT Profile）

节点启动和网络变化时探测本机 NAT 类型，并作为地址记录的一部分发布，用来决定打洞策略：

| 字段 | 探测方式 |
|------|---------|
| `mapping`: EIM / EDM-sequential / EDM-random | 向两个不同的中继或 Beacon 地址（QUIC Address Discovery，QAD）发包，比较映射端口：相同为 EIM；不同但相差很小为顺序型；相差很大为随机型 |
| `filtering`: EIF / ADF / APDF | 请求服务端从另一个 IP 或端口回包 |
| `hairpin` | 向自己的公网映射地址发包 |
| `binding_timeout` | 自适应探测 NAT 映射的存活时间，决定保活间隔（常见 30 s 到 120 s，移动网络更短） |
| `cgnat` | 映射到的公网地址不等于路由器 WAN 地址，或者落在 100.64.0.0/10 |
| `udp_blocked` | UDP 完全不通，直接使用 443 中继 |
| `ipv6_global` | 是否有全局可达的 IPv6 地址 |

策略矩阵（A 侧映射 × B 侧映射）：

| | EIM | EDM-顺序 | EDM-随机 |
|--|-----|---------|---------|
| **EIM** | QNT 直接打洞 | QNT 加端口预测 | QNT 加生日悖论（可选） |
| **EDM-顺序** | 同左 | 双向预测（成功率低，限时 3 s） | 同伴中继 |
| **EDM-随机** | 同上 | 同伴中继 | **直接走同伴中继或中继** |

## 5. 同伴中继（Peer Relay）设计

借鉴 Tailscale Peer Relays（2026-02 GA），并结合 iroh 的自定义 transport 实现：

- **资格**：节点满足“有公网可达的 UDP 端口（公网 IP、端口映射或静态端点）+ 用户开启 `relay.serve`”。
- **授权**：只为同一个 Mesh、且持有 `relay.use` 授权的节点转发，**绝不做开放代理**。
- **实现**：在 iroh Multipath 中作为一种自定义路径，中继只看到 QUIC 密文包，按连接 ID 转发，无状态。
- **配额**：每个中继可以设置总带宽上限、每对节点带宽上限、月流量上限、只在接入电源时服务。
- **选择**：网关按“RTT(A→R) + RTT(R→B)”从候选中继中选最优，并持续测量、动态切换。
- **展示**：拓扑图上会显示“台式机 ↔（经 NAS 中继）↔ 手机”。

## 6. 自建中继与 Beacon 部署

```
cet-server（单二进制，Docker 镜像 ~20MB）
├── beacon   : HTTPS API（发现记录、推送唤醒、Mesh ACL 分发、中继目录）
├── relay    : iroh-relay（UDP QAD + HTTPS/WebSocket 中继）
└── stun-ish : QUIC Address Discovery 探测端点（可开 2 个 IP 以测 EDM）
```

- 最低配置：1 核 / 512 MB / 公网 IPv4，需要开放 `443/tcp`、`443/udp` 或自定义 UDP 端口。
- **多地区**：Mesh 配置中可以列出多个中继，节点选择延迟最低的一个作为 home relay。国内用户建议在国内云上部署一个，跨境走香港或新加坡。
- **鉴权**：中继要求客户端出示 Mesh 成员证书，可以按设备、按 Mesh 限流，防止被滥用。
- **无状态与可替换**：中继随时可以更换，客户端自动迁移，不影响身份和会话。
- **Beacon 不是必需的**：只用 pkarr/DHT 加公共中继也能工作，但会失去推送唤醒和集中 ACL。

## 7. 移动端与弱网

| 问题 | 方案 |
|------|------|
| Android 后台被杀 | 有活跃会话或任务时使用前台服务加常驻通知；空闲时退出，靠 FCM 高优先级推送唤醒（可选 UnifiedPush，适配没有 GMS 的国产 ROM），引导用户把应用加入电池优化白名单 |
| iOS 后台限制 | 不常驻。依靠 APNs 推送唤醒，几秒内重新建连（缓存路径加 0-RTT）。查看端和监控端只在前台连接。Widget 通过 Beacon 拉取快照 |
| 网络切换 | QUIC 连接迁移加 Multipath，连接不断 |
| NAT 映射超时 | 按探测到的 `binding_timeout × 0.8` 发保活；空闲时降频，必要时只保留中继路径 |
| 高丢包或高延迟 | 视频走 datagram 加 FEC 加 ABR；大文件走 stream，可以选 BBR 拥塞控制 |
| UDP 被运营商 QoS 限速 | 检测到 UDP 吞吐异常时，提示并允许切换到 443/TCP 中继路径 |
| 流量敏感（蜂窝网络） | 自动进入“省流模式”：视频降档、禁止大文件后台同步、指标降为 5 s 一次 |

## 8. 网络安全要点

- QUIC TLS 1.3 加原始公钥（RFC 7250 语义），**连接即认证**：拨号时指定 NodeId，对端证明自己持有私钥，不存在中间人。
- 节点只接受 **Mesh 成员证书有效且未被撤销**的对端建连（ALPN `cet/ctrl` 握手第一步）。陌生节点只能使用配对 ALPN `cet/pair/1`，并且受严格限流。
- 抗扫描：不在公网暴露任何业务端口。UDP 端口对未认证的包不回任何应用层响应（QUIC 的无状态重置和 Retry token 机制）。
- 中继和 Beacon 都看不到内容，只能看到元数据（哪个 NodeId 与哪个 NodeId 通信、流量大小）。对元数据敏感的用户可以只用自建设施。

## 9. 可观测的连接质量

每条连接实时暴露以下信息（GUI 和 MCP `net_path_info` 都可以查看）：

```json
{
  "peer": "desk",
  "active_path": {"kind": "direct_ipv6", "rtt_ms": 18, "loss": 0.002, "bw_mbps": 412},
  "standby_paths": [{"kind": "peer_relay", "via": "nas", "rtt_ms": 31}, {"kind": "relay", "via": "relay-sh", "rtt_ms": 46}],
  "nat": {"self": "EIM/APDF", "peer": "EDM-seq/APDF"},
  "switches_last_hour": 2
}
```

统计数据匿名汇总（用户可以选择关闭），用来评估“直连率”这一核心指标，统计方式参考 libp2p punchr：**按端到端统计，前置步骤失败也计入失败**。
