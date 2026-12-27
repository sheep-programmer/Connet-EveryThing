import '../data/models.dart';

/// 前端与核心之间的协议（对应 `crates/cet-api`）。
///
/// - JSON 字段与枚举值一律 snake_case；
/// - 时长用秒（`*_s`），时间点用 Unix 毫秒（`*_ms`）；
/// - 协议版本不一致时前端拒绝连接。

const kProtocolVersion = 1;
const kAbiVersion = 1;

// ---------------------------------------------------------------- 枚举 ⇄ 字符串

String _snake(String camel) =>
    camel.replaceAllMapped(RegExp('[A-Z]'), (m) => '_${m[0]!.toLowerCase()}');

/// Dart 枚举名（camelCase）转成协议里的 snake_case。
String enumWire(Enum e) => _snake(e.name);

T _enum<T extends Enum>(List<T> values, Object? wire, T fallback) {
  if (wire is! String) return fallback;
  for (final v in values) {
    if (_snake(v.name) == wire) return v;
  }
  return fallback;
}

// ---------------------------------------------------------------- JSON 取值小工具

typedef Json = Map<String, dynamic>;

double _d(Json j, String k, [double fallback = 0]) =>
    (j[k] as num?)?.toDouble() ?? fallback;
double? _dn(Json j, String k) => (j[k] as num?)?.toDouble();
int _i(Json j, String k, [int fallback = 0]) =>
    (j[k] as num?)?.toInt() ?? fallback;
int? _in(Json j, String k) => (j[k] as num?)?.toInt();
String _s(Json j, String k, [String fallback = '']) =>
    (j[k] as String?) ?? fallback;
String? _sn(Json j, String k) => j[k] as String?;
Duration? _secs(Json j, String k) {
  final v = _in(j, k);
  return v == null ? null : Duration(seconds: v);
}

List<Json> _list(Object? v) => [
  for (final e in (v as List? ?? const [])) (e as Map).cast<String, dynamic>(),
];

List<IsolationTier> _reportedTiers(Json j) => [
  for (final tier in IsolationTier.values)
    if ((j['isolation_tiers'] as List? ?? const []).contains(enumWire(tier)))
      tier,
];

// ---------------------------------------------------------------- 核心信息

class Capabilities {
  const Capabilities({
    required this.screenCapture,
    required this.inputInjection,
    required this.isolationTiers,
    required this.gpu,
    this.pty = false,
    this.clipboard = false,
    this.remoteDesktop = false,
    this.semanticControl = false,
    this.backgroundHost = false,
    this.audioCapture = false,
  });

  final bool screenCapture;
  final bool inputInjection;
  final List<IsolationTier> isolationTiers;
  final bool gpu;
  final bool pty;
  final bool clipboard;
  final bool remoteDesktop;
  final bool semanticControl;
  final bool backgroundHost;
  final bool audioCapture;

  factory Capabilities.fromJson(Json j) => Capabilities(
    screenCapture: j['screen_capture'] as bool? ?? false,
    inputInjection: j['input_injection'] as bool? ?? false,
    isolationTiers: _reportedTiers(j),
    gpu: j['gpu'] as bool? ?? false,
    pty: j['pty'] as bool? ?? false,
    clipboard: j['clipboard'] as bool? ?? false,
    remoteDesktop: j['remote_desktop'] as bool? ?? false,
    semanticControl: j['semantic_control'] as bool? ?? false,
    backgroundHost: j['background_host'] as bool? ?? false,
    audioCapture: j['audio_capture'] as bool? ?? false,
  );

  static const none = Capabilities(
    screenCapture: false,
    inputInjection: false,
    isolationTiers: [],
    gpu: false,
  );

  static const all = Capabilities(
    screenCapture: true,
    inputInjection: true,
    isolationTiers: IsolationTier.values,
    gpu: true,
    pty: true,
    clipboard: true,
    remoteDesktop: true,
    semanticControl: true,
    backgroundHost: true,
    audioCapture: true,
  );
}

class CoreInfo {
  const CoreInfo({
    this.mode = 'demo',
    required this.name,
    required this.version,
    required this.protocolVersion,
    required this.abiVersion,
    required this.backend,
    required this.platform,
    required this.capabilities,
    this.note,
    this.isFallback = false,
  });

  final String mode;
  bool get isLive => mode == 'local';
  final String name;
  final String version;
  final int protocolVersion;
  final int abiVersion;

  /// `rust` 或 `mock`
  final String backend;
  final String platform;
  final Capabilities capabilities;
  final String? note;
  final bool isFallback;

  bool get isRust => backend == 'rust';

  /// 状态栏里的一小段：`rust 0.1.0` / `mock`
  String get badge => isRust
      ? '${isLive ? 'LIVE' : 'DEMO'} · rust $version'
      : 'DEMO · $backend';

  factory CoreInfo.fromJson(Json j) => CoreInfo(
    mode: _s(j, 'mode', 'demo'),
    name: _s(j, 'name'),
    version: _s(j, 'version'),
    protocolVersion: _i(j, 'protocol_version'),
    abiVersion: _i(j, 'abi_version'),
    backend: _s(j, 'backend'),
    platform: _s(j, 'platform'),
    capabilities: Capabilities.fromJson(
      (j['capabilities'] as Map? ?? const {}).cast<String, dynamic>(),
    ),
    note: _sn(j, 'note'),
  );

  factory CoreInfo.mock({String? reason}) => CoreInfo(
    name: 'cet-mock',
    version: '0.2.0',
    protocolVersion: kProtocolVersion,
    abiVersion: kAbiVersion,
    backend: 'mock',
    platform: 'dart',
    capabilities: Capabilities.all,
    note: reason ?? '纯 Dart 模拟数据，没有连接 Rust 核心',
    isFallback: reason != null,
  );
}

// ---------------------------------------------------------------- 快照

class MeshSnapshot {
  const MeshSnapshot({
    required this.sharingEnabled,
    required this.nodes,
    required this.jobs,
    required this.approvals,
    required this.events,
    required this.endpoints,
  });

  final bool sharingEnabled;
  final List<MeshNode> nodes;
  final List<Job> jobs;
  final List<ApprovalRequest> approvals;
  final List<ActivityEvent> events;
  final List<InferenceEndpoint> endpoints;

  factory MeshSnapshot.fromJson(Json j) {
    final v = _i(j, 'protocol_version');
    if (v != kProtocolVersion) {
      throw FormatException('协议版本不匹配：核心是 v$v，界面是 v$kProtocolVersion');
    }
    return MeshSnapshot(
      sharingEnabled: j['sharing_enabled'] as bool? ?? true,
      nodes: _list(j['nodes']).map(decodeNode).toList(),
      jobs: _list(j['jobs']).map(decodeJob).toList(),
      approvals: _list(j['approvals']).map(decodeApproval).toList(),
      events: _list(j['events']).map(decodeEvent).toList(),
      endpoints: _list(j['endpoints']).map(decodeEndpoint).toList(),
    );
  }
}

// ---------------------------------------------------------------- 模型解码

PathInfo decodePath(Json j) => PathInfo(
  kind: _enum(PathKind.values, j['kind'], PathKind.offline),
  rttMs: _in(j, 'rtt_ms'),
  lossPct: _d(j, 'loss_pct'),
  bandwidthMbps: _dn(j, 'bandwidth_mbps'),
  via: _sn(j, 'via'),
  standby: [
    for (final s in _list(j['standby']))
      StandbyPath(
        _enum(PathKind.values, s['kind'], PathKind.relay),
        _i(s, 'rtt_ms'),
        via: _sn(s, 'via'),
      ),
  ],
  natSelf: _s(j, 'nat_self', 'EIM'),
  natPeer: _s(j, 'nat_peer', 'EIM'),
  switchesLastHour: _i(j, 'switches_last_hour'),
  whyNotDirect: _sn(j, 'why_not_direct'),
);

Tenant decodeTenant(Json j) => Tenant(
  _s(j, 'name'),
  _s(j, 'role'),
  expires: _secs(j, 'expires_s'),
  lastActive: _secs(j, 'last_active_s'),
  tokenFingerprint: _sn(j, 'token_fingerprint'),
  permissions: (j['permissions'] as Map?)?.cast<String, bool>(),
  capsule: j['capsule'] == true,
);

Pod decodePod(Json j) => Pod(
  id: _s(j, 'id'),
  nodeId: _s(j, 'node_id'),
  name: _s(j, 'name'),
  tier: _enum(IsolationTier.values, j['tier'], IsolationTier.t0),
  state: _enum(PodState.values, j['state'], PodState.paused),
  usedGb: _d(j, 'used_gb'),
  quotaGb: _d(j, 'quota_gb'),
  cpuCores: _i(j, 'cpu_cores'),
  memQuotaGb: _d(j, 'mem_quota_gb'),
  gpuMemQuotaGb: _dn(j, 'gpu_mem_quota_gb'),
  measured: j['measured'] == true,
  cpuPct: _d(j, 'cpu_pct'),
  memGb: _d(j, 'mem_gb'),
  gpuMemGb: _d(j, 'gpu_mem_gb'),
  net: _enum(NetPolicy.values, j['net'], NetPolicy.none),
  tenants: _list(j['tenants']).map(decodeTenant).toList(),
  throttleReason: _sn(j, 'throttle_reason'),
  snapshots: _i(j, 'snapshots'),
  fileCount: _i(j, 'file_count'),
  degraded: [for (final d in (j['degraded'] as List? ?? const [])) '$d'],
  template: _sn(j, 'template'),
  biggest: [
    for (final b in _list(j['biggest'])) (path: _s(b, 'path'), gb: _d(b, 'gb')),
  ],
  volumeMode: _s(j, 'volume_mode', 'image'),
  expiresAt: j['expires_at_ms'] is num
      ? DateTime.fromMillisecondsSinceEpoch(
          (j['expires_at_ms'] as num).toInt(),
          isUtc: true,
        )
      : null,
);

MeshNode decodeNode(Json j) {
  final tiers = _reportedTiers(j);
  final os = _enum(OsKind.values, j['os'], OsKind.linux);
  final kind = _enum(DeviceKind.values, j['kind'], DeviceKind.desktop);
  return MeshNode(
    id: _s(j, 'id'),
    name: _s(j, 'name'),
    os: os,
    osVersion: _s(j, 'os_version'),
    kind: os == OsKind.android && kind == DeviceKind.desktop
        ? DeviceKind.phone
        : kind,
    online: j['online'] as bool? ?? false,
    path: decodePath((j['path'] as Map? ?? const {}).cast<String, dynamic>()),
    hardware: _s(j, 'hardware'),
    cpuModel: _sn(j, 'cpu_model'),
    memTotalGb: _dn(j, 'mem_total_gb'),
    cpu: _d(j, 'cpu'),
    mem: _d(j, 'mem'),
    gpu: _dn(j, 'gpu'),
    gpuMemUsedGb: _dn(j, 'gpu_mem_used_gb'),
    gpuMemTotalGb: _dn(j, 'gpu_mem_total_gb'),
    tempC: _dn(j, 'temp_c'),
    charging: j['charging'] as bool?,
    battery: _dn(j, 'battery'),
    netDownMbps: _d(j, 'net_down_mbps'),
    netUpMbps: _d(j, 'net_up_mbps'),
    pods: _list(j['pods']).map(decodePod).toList(),
    lastSeen: _secs(j, 'last_seen_s'),
    isSelf: j['is_self'] as bool? ?? false,
    canBeControlled: j['can_be_controlled'] as bool? ?? false,
    governor: _sn(j, 'governor'),
    isolationTiers: tiers,
  );
}

Job decodeJob(Json j) => Job(
  id: _s(j, 'id'),
  name: _s(j, 'name'),
  podId: _s(j, 'pod_id'),
  state: _enum(JobState.values, j['state'], JobState.queued),
  progress: _dn(j, 'progress'),
  elapsed: Duration(seconds: _i(j, 'elapsed_s')),
  eta: _secs(j, 'eta_s'),
  requester: _s(j, 'requester'),
  command: _sn(j, 'command'),
);

ApprovalRequest decodeApproval(Json j) => ApprovalRequest(
  id: _s(j, 'id'),
  risk: _enum(Risk.values, j['risk'], Risk.l4),
  who: _s(j, 'who'),
  fromNode: _s(j, 'from_node'),
  targetNode: _s(j, 'target_node'),
  action: _s(j, 'action'),
  target: _s(j, 'target'),
  reason: _s(j, 'reason'),
  impact: _s(j, 'impact'),
  expiresAt: DateTime.fromMillisecondsSinceEpoch(_i(j, 'expires_at_ms')),
  tool: _s(j, 'tool'),
  params: {
    for (final e in ((j['params'] as Map?) ?? const {}).entries)
      '${e.key}': '${e.value}',
  },
);

ActivityEvent decodeEvent(Json j) => ActivityEvent(
  time: DateTime.fromMillisecondsSinceEpoch(_i(j, 'time_ms')),
  kind: _enum(EventKind.values, j['kind'], EventKind.alert),
  title: _s(j, 'title'),
  subtitle: _sn(j, 'subtitle'),
  severity: _enum(Severity.values, j['severity'], Severity.info),
  risk: j['risk'] == null ? null : _enum(Risk.values, j['risk'], Risk.l0),
  nodeId: _sn(j, 'node_id'),
);

InferenceEndpoint decodeEndpoint(Json j) => InferenceEndpoint(
  model: _s(j, 'model'),
  nodeId: _s(j, 'node_id'),
  url: _s(j, 'url'),
  loadPct: _d(j, 'load_pct'),
  latencyMs: _i(j, 'latency_ms'),
  tokensPerSec: _d(j, 'tokens_per_sec'),
  quant: _s(j, 'quant'),
);

// ---------------------------------------------------------------- 告警

/// 告警规则衡量的量（对应 `cet_api::AlertMetric`）。单位随指标变化。
enum AlertMetric { nodeCpuPct, nodeMemPct, podCpuPct, podMemGb }

extension AlertMetricX on AlertMetric {
  String get wire => enumWire(this);
  static AlertMetric fromWire(String wire) => AlertMetric.values.firstWhere(
    (m) => enumWire(m) == wire,
    orElse: () => AlertMetric.nodeCpuPct,
  );

  String get label => switch (this) {
    AlertMetric.nodeCpuPct => '节点 CPU',
    AlertMetric.nodeMemPct => '节点内存',
    AlertMetric.podCpuPct => 'Pod CPU',
    AlertMetric.podMemGb => 'Pod 内存',
  };

  String get unit => this == AlertMetric.podMemGb ? 'GB' : '%';

  /// 阈值输入框的提示：CPU 类是占比，Pod 内存是绝对量。
  String hint(String? target) => switch (this) {
    AlertMetric.nodeCpuPct => '节点 CPU 使用率超过此值时告警',
    AlertMetric.nodeMemPct => '节点内存占比超过此值时告警',
    AlertMetric.podCpuPct => 'Pod CPU（单核 100%）超过此值时告警',
    AlertMetric.podMemGb => 'Pod 进程内存超过此值时告警',
  };
}

/// 一条在本机求值的告警规则（对应 `cet_api::AlertRule`）。
class AlertRule {
  const AlertRule({
    required this.id,
    required this.name,
    required this.metric,
    this.target,
    required this.threshold,
    this.forS = 0,
    this.cooldownS = 300,
    this.enabled = true,
  });

  final String id;
  final String name;
  final AlertMetric metric;

  /// 节点或 Pod id；null 表示所有同类目标。
  final String? target;
  final double threshold;
  final int forS;
  final int cooldownS;
  final bool enabled;

  factory AlertRule.fromJson(Json j) => AlertRule(
    id: _s(j, 'id'),
    name: _s(j, 'name'),
    metric: AlertMetricX.fromWire(_s(j, 'metric')),
    target: _sn(j, 'target'),
    threshold: _d(j, 'threshold'),
    forS: _i(j, 'for_s'),
    cooldownS: _i(j, 'cooldown_s', 300),
    enabled: j['enabled'] as bool? ?? true,
  );

  Json toJson() => {
    'id': id,
    'name': name,
    'metric': metric.wire,
    if (target != null) 'target': target,
    'threshold': threshold,
    'for_s': forS,
    'cooldown_s': cooldownS,
    'enabled': enabled,
  };

  /// 一句话描述判定条件，给列表与详情用。
  String describe(String? targetLabel) =>
      '${targetLabel ?? '所有${metric == AlertMetric.podCpuPct || metric == AlertMetric.podMemGb ? 'Pod' : '节点'}'} '
      '${metric.label} > ${threshold.toStringAsFixed(threshold % 1 == 0 ? 0 : 1)}${metric.unit}'
      '${forS > 0 ? ' 持续 ${fmtShortDurationS(forS)}' : ''}';
}

/// 一条告警触发记录（审计 `alert.<id>` 的摘要，无哈希链字段）。
class AlertFired {
  const AlertFired({
    required this.seq,
    required this.at,
    required this.ruleId,
    required this.name,
    required this.metric,
    this.target,
    required this.value,
    required this.threshold,
  });

  final int seq;
  final DateTime at;
  final String ruleId;
  final String name;
  final AlertMetric metric;
  final String? target;
  final double value;
  final double threshold;

  factory AlertFired.fromJson(Json j) => AlertFired(
    seq: _i(j, 'seq'),
    at: DateTime.fromMillisecondsSinceEpoch(_i(j, 'at_ms'), isUtc: true),
    ruleId: _s(j, 'rule_id'),
    name: _s(j, 'name'),
    metric: AlertMetricX.fromWire(_s(j, 'metric')),
    target: _sn(j, 'target'),
    value: _d(j, 'value'),
    threshold: _d(j, 'threshold'),
  );
}

/// `alert_list` 查询的返回。
class AlertView {
  const AlertView({required this.rules, required this.fired});

  final List<AlertRule> rules;
  final List<AlertFired> fired;

  factory AlertView.fromJson(Json j) => AlertView(
    rules: _list(j['rules']).map(AlertRule.fromJson).toList(),
    fired: _list(j['fired']).map(AlertFired.fromJson).toList(),
  );
}

/// 秒数的紧凑中文时长（`90` → `1m30s` 风格），仅用于规则描述。
String fmtShortDurationS(int seconds) {
  if (seconds >= 3600) {
    final h = seconds ~/ 3600;
    final m = seconds.remainder(3600) ~/ 60;
    return m > 0 ? '$h 小时 $m 分' : '$h 小时';
  }
  if (seconds >= 60) {
    final m = seconds ~/ 60;
    final s = seconds.remainder(60);
    return s > 0 ? '$m 分 $s 秒' : '$m 分钟';
  }
  return '$seconds 秒';
}

// ---------------------------------------------------------------- 命令

/// 前端发给核心的全部操作（对应 `cet_api::Command`）。
sealed class Command {
  const Command();
  Json toJson();
}

class Approve extends Command {
  const Approve(this.id);
  final String id;
  @override
  Json toJson() => {'type': 'approve', 'id': id};
}

class Reject extends Command {
  const Reject(this.id);
  final String id;
  @override
  Json toJson() => {'type': 'reject', 'id': id};
}

class RecallAll extends Command {
  const RecallAll();
  @override
  Json toJson() => {'type': 'recall_all'};
}

class ResumeSharing extends Command {
  const ResumeSharing();
  @override
  Json toJson() => {'type': 'resume_sharing'};
}

class SetPodPaused extends Command {
  const SetPodPaused(this.podId, this.paused);
  final String podId;
  final bool paused;
  @override
  Json toJson() => {
    'type': 'set_pod_paused',
    'pod_id': podId,
    'paused': paused,
  };
}

class CreatePod extends Command {
  const CreatePod({
    required this.nodeId,
    required this.name,
    required this.location,
    required this.tier,
    required this.quotaGb,
    required this.net,
  });
  final String nodeId;
  final String name;
  final String location;
  final IsolationTier tier;
  final double quotaGb;
  final NetPolicy net;
  @override
  Json toJson() => {
    'type': 'create_pod',
    'node_id': nodeId,
    'name': name,
    'location': location,
    'tier': enumWire(tier),
    'quota_gb': quotaGb,
    'net': enumWire(net),
  };
}

class CancelJob extends Command {
  const CancelJob(this.jobId);
  final String jobId;
  @override
  Json toJson() => {'type': 'cancel_job', 'job_id': jobId};
}

class RevokeTenant extends Command {
  const RevokeTenant(this.podId, this.tenant);
  final String podId;
  final String tenant;
  @override
  Json toJson() => {'type': 'revoke_tenant', 'pod_id': podId, 'tenant': tenant};
}

class ExtendTenant extends Command {
  const ExtendTenant(this.podId, this.tenant, this.by);
  final String podId;
  final String tenant;
  final Duration by;
  @override
  Json toJson() => {
    'type': 'extend_tenant',
    'pod_id': podId,
    'tenant': tenant,
    'by_s': by.inSeconds,
  };
}

class ResizePod extends Command {
  const ResizePod(this.podId, this.quotaGb);
  final String podId;
  final double quotaGb;
  @override
  Json toJson() => {'type': 'resize_pod', 'pod_id': podId, 'quota_gb': quotaGb};
}

class SnapshotPod extends Command {
  const SnapshotPod(this.podId);
  final String podId;
  @override
  Json toJson() => {'type': 'snapshot_pod', 'pod_id': podId};
}

class DestroyPod extends Command {
  const DestroyPod(this.podId);
  final String podId;
  @override
  Json toJson() => {'type': 'destroy_pod', 'pod_id': podId};
}

class AlertSet extends Command {
  const AlertSet(this.rule);
  final AlertRule rule;
  @override
  Json toJson() => {'type': 'alert_set', 'rule': rule.toJson()};
}

class AlertRemove extends Command {
  const AlertRemove(this.id);
  final String id;
  @override
  Json toJson() => {'type': 'alert_remove', 'id': id};
}

class CheckLocation extends Command {
  const CheckLocation(this.path);
  final String path;
  @override
  Json toJson() => {'type': 'check_location', 'path': path};
}

class CmdResult {
  const CmdResult({
    required this.ok,
    this.errorCode,
    this.errorMessage,
    this.data,
  });

  final bool ok;
  final String? errorCode;
  final String? errorMessage;
  final Object? data;

  static const success = CmdResult(ok: true);

  factory CmdResult.error(String code, String message) =>
      CmdResult(ok: false, errorCode: code, errorMessage: message);

  factory CmdResult.fromJson(Json j) {
    final err = (j['error'] as Map?)?.cast<String, dynamic>();
    return CmdResult(
      ok: j['ok'] as bool? ?? false,
      errorCode: err == null ? null : _s(err, 'code'),
      errorMessage: err == null ? null : _s(err, 'message'),
      data: j['data'],
    );
  }
}

// ---------------------------------------------------------------- 事件

class NodeMetrics {
  const NodeMetrics({
    required this.id,
    required this.cpu,
    required this.mem,
    this.gpu,
    this.gpuMemUsedGb,
    this.tempC,
    required this.netDownMbps,
    required this.netUpMbps,
    this.rttMs,
  });
  final String id;
  final double cpu;
  final double mem;
  final double? gpu;
  final double? gpuMemUsedGb;
  final double? tempC;
  final double netDownMbps;
  final double netUpMbps;
  final int? rttMs;

  factory NodeMetrics.fromJson(Json j) => NodeMetrics(
    id: _s(j, 'id'),
    cpu: _d(j, 'cpu'),
    mem: _d(j, 'mem'),
    gpu: _dn(j, 'gpu'),
    gpuMemUsedGb: _dn(j, 'gpu_mem_used_gb'),
    tempC: _dn(j, 'temp_c'),
    netDownMbps: _d(j, 'net_down_mbps'),
    netUpMbps: _d(j, 'net_up_mbps'),
    rttMs: _in(j, 'rtt_ms'),
  );
}

class PodMetrics {
  const PodMetrics({
    required this.id,
    required this.cpuPct,
    required this.memGb,
    required this.gpuMemGb,
  });
  final String id;
  final double cpuPct;
  final double memGb;
  final double gpuMemGb;

  factory PodMetrics.fromJson(Json j) => PodMetrics(
    id: _s(j, 'id'),
    cpuPct: _d(j, 'cpu_pct'),
    memGb: _d(j, 'mem_gb'),
    gpuMemGb: _d(j, 'gpu_mem_gb'),
  );
}

class JobProgress {
  const JobProgress({required this.id, required this.elapsed, this.progress});
  final String id;
  final Duration elapsed;
  final double? progress;

  factory JobProgress.fromJson(Json j) => JobProgress(
    id: _s(j, 'id'),
    elapsed: Duration(seconds: _i(j, 'elapsed_s')),
    progress: _dn(j, 'progress'),
  );
}

/// 核心推给前端的事件（对应 `cet_api::CoreEvent`）。
sealed class CoreEvent {
  const CoreEvent();

  static CoreEvent? fromJson(Json j) {
    switch (j['type']) {
      case 'snapshot':
        return SnapshotEvent(
          MeshSnapshot.fromJson((j['snapshot'] as Map).cast<String, dynamic>()),
        );
      case 'metrics':
        return MetricsEvent(
          at: DateTime.fromMillisecondsSinceEpoch(_i(j, 'at_ms')),
          nodes: _list(j['nodes']).map(NodeMetrics.fromJson).toList(),
          pods: _list(j['pods']).map(PodMetrics.fromJson).toList(),
          jobs: _list(j['jobs']).map(JobProgress.fromJson).toList(),
        );
      case 'error':
        return CoreErrorEvent(_s(j, 'code'), _s(j, 'message'));
    }
    return null; // 未知事件类型：向前兼容，直接忽略
  }
}

class SnapshotEvent extends CoreEvent {
  const SnapshotEvent(this.snapshot);
  final MeshSnapshot snapshot;
}

class MetricsEvent extends CoreEvent {
  const MetricsEvent({
    required this.at,
    required this.nodes,
    required this.pods,
    required this.jobs,
  });
  final DateTime at;
  final List<NodeMetrics> nodes;
  final List<PodMetrics> pods;
  final List<JobProgress> jobs;
}

class CoreErrorEvent extends CoreEvent {
  const CoreErrorEvent(this.code, this.message);
  final String code;
  final String message;
}
