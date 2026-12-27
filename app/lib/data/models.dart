import 'package:flutter/foundation.dart';

/// 领域模型（界面层视角）。
/// 将来由 flutter_rust_bridge 生成的类型替换，字段命名与 docs/05、07、08 保持一致。

enum OsKind { windows, macos, linux, android, ios, ipados }

enum DeviceKind { desktop, laptop, server, nas, phone, tablet }

/// 连接路径类型（docs/03 路径阶梯）
enum PathKind { lan, ipv6, direct, peerRelay, relay, pending, offline, quic }

extension PathKindX on PathKind {
  bool get isDirect =>
      this == PathKind.lan || this == PathKind.ipv6 || this == PathKind.direct;
  bool get isRelayed => this == PathKind.peerRelay || this == PathKind.relay;

  String get label => switch (this) {
    PathKind.lan => '局域网直连',
    PathKind.ipv6 => 'IPv6 直连',
    PathKind.direct => '直连',
    PathKind.peerRelay => '同伴中继',
    PathKind.relay => '中继',
    PathKind.pending => '未测量',
    PathKind.offline => '离线',
    PathKind.quic => 'QUIC',
  };
}

/// 操作风险等级（docs/04 第 5 节）
enum Risk { l0, l1, l2, l3, l4 }

extension RiskX on Risk {
  int get level => index;
  String get code => 'L$index';
  String get label => switch (this) {
    Risk.l0 => '只读',
    Risk.l1 => '沙箱内修改',
    Risk.l2 => '沙箱内高影响',
    Risk.l3 => '影响本机',
    Risk.l4 => '不可逆 / 安全相关',
  };
}

enum IsolationTier { t0, t1, t2, t3 }

extension IsolationTierX on IsolationTier {
  String get code => 'T$index';
  String get label => switch (this) {
    IsolationTier.t0 => '存储舱',
    IsolationTier.t1 => 'WASM 舱',
    IsolationTier.t2 => '原生进程舱',
    IsolationTier.t3 => '微虚拟机舱',
  };
}

enum PodState { ready, busy, throttled, paused, draining }

extension PodStateX on PodState {
  String get label => switch (this) {
    PodState.ready => '就绪',
    PodState.busy => '运行中',
    PodState.throttled => '礼让中',
    PodState.paused => '已暂停',
    PodState.draining => '收回中',
  };
}

enum NetPolicy { none, meshOnly, allowlist, full }

extension NetPolicyX on NetPolicy {
  String get label => switch (this) {
    NetPolicy.none => '断网',
    NetPolicy.meshOnly => '仅网格内',
    NetPolicy.allowlist => '域名白名单',
    NetPolicy.full => '完全出网',
  };
}

enum JobState {
  queued,
  staging,
  running,
  throttled,
  uploading,
  succeeded,
  failed,
  cancelled,
}

extension JobStateX on JobState {
  String get label => switch (this) {
    JobState.queued => '排队中',
    JobState.staging => '准备输入',
    JobState.running => '运行中',
    JobState.throttled => '礼让中',
    JobState.uploading => '回传产物',
    JobState.succeeded => '成功',
    JobState.failed => '失败',
    JobState.cancelled => '已取消',
  };
  bool get isActive =>
      this == JobState.queued ||
      this == JobState.staging ||
      this == JobState.running ||
      this == JobState.throttled ||
      this == JobState.uploading;
}

class PathInfo {
  PathInfo({
    required this.kind,
    this.rttMs,
    this.lossPct = 0,
    this.bandwidthMbps,
    this.via,
    this.standby = const [],
    this.natSelf = 'EIM',
    this.natPeer = 'EIM',
    this.switchesLastHour = 0,
    this.whyNotDirect,
  });

  PathKind kind;
  int? rttMs;
  double lossPct;
  double? bandwidthMbps;
  String? via;
  List<StandbyPath> standby;
  String natSelf;
  String natPeer;
  int switchesLastHour;

  /// 当没有走直连时给用户的解释（docs/12 8.3「为什么没有直连」）
  String? whyNotDirect;
}

class StandbyPath {
  const StandbyPath(this.kind, this.rttMs, {this.via});
  final PathKind kind;
  final int rttMs;
  final String? via;
}

class Tenant {
  const Tenant(
    this.name,
    this.role, {
    this.expires,
    this.lastActive,
    this.tokenFingerprint,
    this.permissions,
    this.capsule = false,
  });
  final String name;
  final String role;
  final Duration? expires;

  /// 距离上次使用多久；null 表示从未使用
  final Duration? lastActive;
  final String? tokenFingerprint;
  final Map<String, bool>? permissions;
  final bool capsule;

  Tenant copyWith({Duration? expires}) => Tenant(
    name,
    role,
    expires: expires ?? this.expires,
    lastActive: lastActive,
    tokenFingerprint: tokenFingerprint,
    permissions: permissions,
    capsule: capsule,
  );
}

/// 一条授权记录：谁可以使用哪个 Pod（由各 Pod 的租户展开得到）。
class Grant {
  const Grant({required this.pod, required this.node, required this.tenant});
  final Pod pod;
  final MeshNode node;
  final Tenant tenant;
  String get id => '${pod.id}#${tenant.tokenFingerprint ?? tenant.name}';
}

class Job {
  Job({
    required this.id,
    required this.name,
    required this.podId,
    required this.state,
    this.progress,
    this.elapsed = Duration.zero,
    this.eta,
    this.requester = '本机',
    this.command,
  });

  final String id;
  final String name;
  final String podId;
  JobState state;
  double? progress;
  Duration elapsed;
  Duration? eta;
  final String requester;
  final String? command;
}

class Pod {
  Pod({
    required this.id,
    required this.nodeId,
    required this.name,
    required this.tier,
    required this.state,
    required this.usedGb,
    required this.quotaGb,
    required this.cpuCores,
    required this.memQuotaGb,
    this.gpuMemQuotaGb,
    this.cpuPct = 0,
    this.memGb = 0,
    this.gpuMemGb = 0,
    this.measured = false,
    this.net = NetPolicy.none,
    this.tenants = const [],
    this.throttleReason,
    this.snapshots = 0,
    this.fileCount = 0,
    this.degraded = const [],
    this.template,
    this.biggest = const [],
    this.volumeMode = 'image',
    this.expiresAt,
  });

  final String id;
  final String nodeId;
  String name;
  IsolationTier tier;
  PodState state;
  double usedGb;
  double quotaGb;
  final int cpuCores;
  final double memQuotaGb;
  final double? gpuMemQuotaGb;
  double cpuPct;
  double memGb;
  double gpuMemGb;

  /// 是否收到过该 Pod 的实测读数。没有读数时界面显示「—」，不把未知当成 0。
  bool measured;
  NetPolicy net;
  List<Tenant> tenants;
  String? throttleReason;
  int snapshots;
  int fileCount;
  List<String> degraded;
  String? template;
  List<({String path, double gb})> biggest;
  String volumeMode;

  /// Set for a share capsule: when the Pod and everything in it is destroyed.
  DateTime? expiresAt;

  double get usedFraction => quotaGb == 0 ? 0 : usedGb / quotaGb;
  bool get hasGpu => gpuMemQuotaGb != null;
}

class MeshNode {
  MeshNode({
    required this.id,
    required this.name,
    required this.os,
    required this.osVersion,
    required this.kind,
    required this.online,
    required this.path,
    required this.hardware,
    this.cpu = 0,
    this.mem = 0,
    this.gpu,
    this.gpuMemUsedGb,
    this.gpuMemTotalGb,
    this.tempC,
    this.charging,
    this.battery,
    this.netDownMbps = 0,
    this.netUpMbps = 0,
    this.pods = const [],
    this.lastSeen,
    this.isSelf = false,
    this.canBeControlled = true,
    this.governor,
    this.cpuModel,
    this.memTotalGb,
    this.isolationTiers = IsolationTier.values,
  });

  final String id;
  String name;
  final OsKind os;
  final String osVersion;
  final DeviceKind kind;
  bool online;
  PathInfo path;
  final String hardware;
  final String? cpuModel;
  final double? memTotalGb;

  double cpu;
  double mem;
  double? gpu;
  double? gpuMemUsedGb;
  double? gpuMemTotalGb;
  double? tempC;
  bool? charging;
  double? battery;
  double netDownMbps;
  double netUpMbps;
  List<Pod> pods;
  Duration? lastSeen;

  /// 远端连接合并快照时会按连接重新标记；节点数据本身来自核心。
  bool isSelf;

  /// iOS 不能被远程控制（docs/06），界面据此隐藏相关入口。
  final bool canBeControlled;

  /// 宿主优先调度器当前状态文案，null 表示没有礼让。
  String? governor;

  /// 这台设备支持的隔离级别，由各平台的沙箱后端探测得出（docs/05 3.1）。
  /// 界面据此禁用不支持的选项，而不是在界面里写死平台判断。
  final List<IsolationTier> isolationTiers;

  final ValueNotifier<List<double>> cpuHistory = ValueNotifier(const []);
  final ValueNotifier<List<double>> memHistory = ValueNotifier(const []);
  final ValueNotifier<List<double>> gpuHistory = ValueNotifier(const []);
  final ValueNotifier<List<double>> netHistory = ValueNotifier(const []);

  bool get hasGpu => gpu != null;
  int? get rttMs => path.rttMs;
}

class ApprovalRequest {
  ApprovalRequest({
    required this.id,
    required this.risk,
    required this.who,
    required this.fromNode,
    required this.targetNode,
    required this.action,
    required this.target,
    required this.reason,
    required this.impact,
    required this.expiresAt,
    required this.tool,
    this.params = const {},
  });

  final String id;
  final Risk risk;
  final String who;
  final String fromNode;
  final String targetNode;
  final String action;
  final String target;
  final String reason;
  final String impact;
  final DateTime expiresAt;
  final String tool;
  final Map<String, String> params;
}

enum EventKind { connection, job, alert, approval, security, pod }

enum Severity { info, good, warning, serious, critical }

class ActivityEvent {
  ActivityEvent({
    required this.time,
    required this.kind,
    required this.title,
    this.subtitle,
    this.severity = Severity.info,
    this.risk,
    this.nodeId,
  });

  final DateTime time;
  final EventKind kind;
  final String title;
  final String? subtitle;
  final Severity severity;
  final Risk? risk;
  final String? nodeId;
}

class InferenceEndpoint {
  const InferenceEndpoint({
    required this.model,
    required this.nodeId,
    required this.url,
    required this.loadPct,
    required this.latencyMs,
    required this.tokensPerSec,
    required this.quant,
  });
  final String model;
  final String nodeId;
  final String url;
  final double loadPct;
  final int latencyMs;
  final double tokensPerSec;
  final String quant;
}
