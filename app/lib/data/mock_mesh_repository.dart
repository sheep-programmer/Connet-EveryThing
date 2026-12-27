import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../core/app_operations.dart';
import '../core/cluster_operations.dart';
import '../core/protocol.dart' show CoreInfo;
import 'app_models.dart';
import 'cluster_models.dart';
import 'demo_app_operations.dart';
import 'location_check.dart';
import 'mesh_repository.dart';
import 'models.dart';

/// 带模拟数据的仓库：每秒推进一次指标，便于在没有 Rust 核心时开发界面。
class MockMeshRepository extends ChangeNotifier
    implements MeshRepository, ClusterOperations, AppOperations {
  static const _demoApps = DemoAppOperations();

  @override
  Future<AppInventory> apps(String nodeId) => _demoApps.apps(nodeId);

  @override
  Future<UiTree> uiTree(String nodeId, String bundleId) =>
      _demoApps.uiTree(nodeId, bundleId);

  @override
  Future<AppLaunchResult> launch(String nodeId, String bundleId) =>
      _demoApps.launch(nodeId, bundleId);
  @override
  Future<AppFront> front(String nodeId) => _demoApps.front(nodeId);

  @override
  Future<AppLogs> logs(
    String nodeId,
    String bundleId, {
    int minutes = 15,
    int limit = 100,
    String? contains,
  }) => _demoApps.logs(
    nodeId,
    bundleId,
    minutes: minutes,
    limit: limit,
    contains: contains,
  );

  @override
  Future<AppActResult> act(
    String nodeId,
    String bundleId, {
    String? element,
    String? expectRole,
    String? expectName,
    AppUiFind? find,
    String? expectWindow,
    required AppUiActKind kind,
    String? text,
  }) => _demoApps.act(
    nodeId,
    bundleId,
    element: element,
    expectRole: expectRole,
    expectName: expectName,
    find: find,
    expectWindow: expectWindow,
    kind: kind,
    text: text,
  );

  /// [fallbackReason]：本来想用 Rust 核心但没加载成功时，说明原因（显示在「关于」里）。
  MockMeshRepository({bool autoTick = true, this.fallbackReason}) {
    _seed();
    if (autoTick) {
      _timer = Timer.periodic(const Duration(seconds: 1), (_) => tick());
    }
  }

  final String? fallbackReason;
  final _rng = Random(7);
  Timer? _timer;
  bool _sharing = true;

  @override
  final List<MeshNode> nodes = [];
  @override
  final List<Job> jobs = [];
  @override
  final List<ApprovalRequest> approvals = [];
  @override
  final List<ActivityEvent> events = [];
  @override
  final List<InferenceEndpoint> endpoints = [];

  @override
  bool get sharingEnabled => _sharing;

  @override
  late final CoreInfo coreInfo = CoreInfo.mock(reason: fallbackReason);

  final _errors = StreamController<String>.broadcast();
  @override
  Stream<String> get errors => _errors.stream;

  static const _clusterModels = [
    ClusterModelSummary(
      id: 'qwen3-4b',
      name: 'Qwen3 4B',
      layers: 28,
      quant: 'q4_k_m',
      bytes: 2_600_000_000,
    ),
    ClusterModelSummary(
      id: 'llama-3.2-1b',
      name: 'Llama 3.2 1B',
      layers: 16,
      quant: 'q8_0',
      bytes: 1_320_000_000,
    ),
  ];
  int _planSeq = 0;
  int _runSeq = 0;
  int _approvalSeq = 0;
  String? _pendingModel;
  String? _pendingPlan;
  ClusterPreview? _pendingPreview;
  String? _runId;
  String _runState = 'stopped';
  ClusterPreview? _runPreview;

  @override
  MeshNode get self => nodes.firstWhere((n) => n.isSelf);

  @override
  MeshNode? nodeById(String id) {
    for (final n in nodes) {
      if (n.id == id) return n;
    }
    return null;
  }

  @override
  List<Pod> get allPods => [for (final n in nodes) ...n.pods];

  @override
  Pod? podById(String id) {
    for (final p in allPods) {
      if (p.id == id) return p;
    }
    return null;
  }

  // ---------------------------------------------------------------- 种子数据

  void _seed() {
    final now = DateTime.now();

    nodes.addAll([
      MeshNode(
        id: 'air',
        name: '笔记本 air',
        os: OsKind.macos,
        osVersion: 'macOS 26',
        kind: DeviceKind.laptop,
        online: true,
        isSelf: true,
        path: PathInfo(kind: PathKind.lan, rttMs: 1),
        hardware: 'MacBook Air · M4 · 24 GB',
        cpuModel: 'Apple M4 (10 核)',
        memTotalGb: 24,
        cpu: 9,
        mem: 44,
        charging: true,
        battery: 0.82,
        tempC: 41,
        netDownMbps: 1.2,
        netUpMbps: 0.3,
        pods: [
          Pod(
            id: 'air/agent-box',
            nodeId: 'air',
            name: 'agent-box',
            tier: IsolationTier.t3,
            state: PodState.busy,
            usedGb: 12.4,
            quotaGb: 80,
            cpuCores: 4,
            memQuotaGb: 8,
            cpuPct: 180,
            memGb: 3.2,
            measured: true,
            net: NetPolicy.allowlist,
            snapshots: 3,
            fileCount: 20418,
            template: 'agent-box',
            tenants: const [
              Tenant('Claude Code', '算力租户', lastActive: Duration(seconds: 12)),
            ],
            biggest: const [
              (path: 'repos/connet-everything', gb: 4.8),
              (path: '.cache/uv', gb: 3.1),
            ],
          ),
        ],
      ),
      MeshNode(
        id: 'desk',
        name: '工作站 desk',
        os: OsKind.windows,
        osVersion: 'Windows 11',
        kind: DeviceKind.desktop,
        online: true,
        path: PathInfo(
          kind: PathKind.ipv6,
          rttMs: 18,
          lossPct: 0.2,
          bandwidthMbps: 412,
          standby: const [
            StandbyPath(PathKind.peerRelay, 31, via: 'nas'),
            StandbyPath(PathKind.relay, 46, via: 'relay-sh'),
          ],
          natSelf: 'EIM / APDF',
          natPeer: 'EDM-顺序 / APDF',
          switchesLastHour: 2,
        ),
        hardware: 'RTX 4090 · 24 GB 显存 · 64 GB 内存',
        cpuModel: 'AMD Ryzen 9 7950X (16 核)',
        memTotalGb: 64,
        cpu: 52,
        mem: 71,
        gpu: 88,
        gpuMemUsedGb: 13.0,
        gpuMemTotalGb: 24,
        tempC: 67,
        charging: true,
        netDownMbps: 18,
        netUpMbps: 4.1,
        governor: null,
        pods: [
          Pod(
            id: 'desk/ml',
            nodeId: 'desk',
            name: 'ml',
            tier: IsolationTier.t2,
            state: PodState.busy,
            usedGb: 41.2,
            quotaGb: 200,
            cpuCores: 8,
            memQuotaGb: 24,
            gpuMemQuotaGb: 16,
            cpuPct: 612,
            memGb: 14.1,
            gpuMemGb: 13.0,
            measured: true,
            net: NetPolicy.allowlist,
            snapshots: 5,
            fileCount: 183204,
            template: 'python-ml',
            tenants: const [
              Tenant(
                '笔记本 air',
                '算力租户',
                expires: Duration(days: 68),
                lastActive: Duration(minutes: 1),
              ),
            ],
            biggest: const [
              (path: 'models/qwen3-32b.gguf', gb: 19.8),
              (path: 'data/train.jsonl', gb: 8.4),
              (path: '.cache/hf', gb: 6.7),
            ],
          ),
          Pod(
            id: 'desk/friend-tmp',
            nodeId: 'desk',
            name: 'friend-tmp',
            tier: IsolationTier.t3,
            state: PodState.ready,
            usedGb: 6.4,
            quotaGb: 50,
            cpuCores: 4,
            memQuotaGb: 8,
            net: NetPolicy.none,
            snapshots: 1,
            fileCount: 2210,
            template: 'ephemeral',
            tenants: const [
              Tenant(
                '朋友 Lin',
                '一次性分享',
                expires: Duration(hours: 1, minutes: 42),
                lastActive: Duration(minutes: 9),
              ),
            ],
            degraded: const [],
          ),
        ],
      ),
      MeshNode(
        id: 'nas',
        name: '存储 nas',
        os: OsKind.linux,
        osVersion: 'Debian 13',
        kind: DeviceKind.nas,
        online: true,
        path: PathInfo(
          kind: PathKind.relay,
          rttMs: 46,
          lossPct: 0.6,
          bandwidthMbps: 38,
          via: 'relay-sh',
          standby: const [],
          natSelf: 'EDM-随机 / ADF',
          natPeer: 'EDM-随机 / APDF',
          switchesLastHour: 0,
          whyNotDirect:
              '双方都在对称 NAT（地址相关映射）后面，打洞成功率接近 0。'
              '检查两端路由器是否开启了 IPv6，或者在这台 NAS 上开启 UPnP / 端口映射，通常就能升级为直连。',
        ),
        hardware: 'Intel N100 · 16 GB · 4 × 8 TB',
        cpuModel: 'Intel N100 (4 核)',
        memTotalGb: 16,
        cpu: 8,
        mem: 32,
        tempC: 48,
        charging: true,
        netDownMbps: 2.2,
        netUpMbps: 11.6,
        pods: [
          Pod(
            id: 'nas/backup',
            nodeId: 'nas',
            name: 'backup',
            tier: IsolationTier.t0,
            state: PodState.busy,
            usedGb: 364,
            quotaGb: 400,
            cpuCores: 1,
            memQuotaGb: 1,
            cpuPct: 14,
            memGb: 0.3,
            measured: true,
            net: NetPolicy.none,
            snapshots: 14,
            fileCount: 912330,
            template: 'static-storage',
            volumeMode: 'dir',
            tenants: const [
              Tenant('台式机 desk', '算力租户', lastActive: Duration(minutes: 31)),
              Tenant('手机 phone', '算力租户', lastActive: Duration(hours: 5)),
            ],
            biggest: const [
              (path: 'photos/2025', gb: 118.0),
              (path: 'timemachine/air.sparsebundle', gb: 96.5),
            ],
          ),
        ],
      ),
      MeshNode(
        id: 'phone',
        name: '手机 phone',
        os: OsKind.android,
        osVersion: 'Android 16',
        kind: DeviceKind.phone,
        online: true,
        path: PathInfo(
          kind: PathKind.direct,
          rttMs: 38,
          lossPct: 1.1,
          bandwidthMbps: 92,
          natSelf: 'EDM-顺序',
          natPeer: 'EIM',
        ),
        hardware: 'Pixel 10 Pro · 16 GB',
        cpuModel: 'Tensor G5',
        memTotalGb: 16,
        cpu: 14,
        mem: 58,
        tempC: 36,
        charging: false,
        battery: 0.64,
        netDownMbps: 0.8,
        netUpMbps: 0.2,
      ),
      MeshNode(
        id: 'pad',
        name: '平板 pad',
        os: OsKind.ipados,
        osVersion: 'iPadOS 27',
        kind: DeviceKind.tablet,
        online: true,
        canBeControlled: false,
        path: PathInfo(kind: PathKind.lan, rttMs: 3),
        hardware: 'iPad Pro 13″ · M5',
        cpuModel: 'Apple M5',
        memTotalGb: 16,
        cpu: 6,
        mem: 39,
        charging: false,
        battery: 0.41,
        tempC: 33,
      ),
      MeshNode(
        id: 'mini',
        name: 'Mac mini',
        os: OsKind.macos,
        osVersion: 'macOS 26',
        kind: DeviceKind.desktop,
        online: false,
        path: PathInfo(kind: PathKind.offline),
        hardware: 'Mac mini · M4 Pro · 48 GB',
        lastSeen: const Duration(hours: 3),
      ),
    ]);

    jobs.addAll([
      Job(
        id: 'job-123',
        name: 'finetune-lora',
        podId: 'desk/ml',
        state: JobState.running,
        progress: 0.62,
        elapsed: const Duration(minutes: 41, seconds: 10),
        eta: const Duration(minutes: 25),
        requester: '笔记本 air',
        command: 'python train.py --epochs 3',
      ),
      Job(
        id: 'job-124',
        name: 'embed-index',
        podId: 'desk/ml',
        state: JobState.queued,
        requester: 'Claude Code',
        command: 'python embed.py --src docs/',
      ),
      Job(
        id: 'job-120',
        name: 'nightly-backup',
        podId: 'nas/backup',
        state: JobState.running,
        progress: 0.4,
        elapsed: const Duration(minutes: 12),
        eta: const Duration(minutes: 18),
        requester: '本机调度',
      ),
      Job(
        id: 'job-125',
        name: 'fix-failing-tests',
        podId: 'air/agent-box',
        state: JobState.running,
        elapsed: const Duration(minutes: 6, seconds: 40),
        requester: 'Claude Code',
        command: 'claude -p "修复失败的测试"',
      ),
      Job(
        id: 'job-118',
        name: 'ffmpeg-transcode',
        podId: 'desk/ml',
        state: JobState.succeeded,
        progress: 1,
        elapsed: const Duration(minutes: 9, seconds: 2),
        requester: '手机 phone',
      ),
      Job(
        id: 'job-117',
        name: 'bench-llama-rpc',
        podId: 'desk/ml',
        state: JobState.failed,
        elapsed: const Duration(minutes: 1, seconds: 12),
        requester: '笔记本 air',
      ),
    ]);

    approvals.addAll([
      ApprovalRequest(
        id: 'req-77c1',
        risk: Risk.l3,
        who: 'Claude Code',
        fromNode: '笔记本 air',
        targetNode: '工作站 desk',
        action: '点击按钮「删除」',
        target: '系统设置 · 窗口「备份」',
        reason: '清理过期备份',
        impact: '可能不可逆',
        expiresAt: now.add(const Duration(minutes: 4, seconds: 52)),
        tool: 'ui_act',
        params: const {'element': 'e12', 'action': 'press'},
      ),
      ApprovalRequest(
        id: 'req-77c2',
        risk: Risk.l3,
        who: 'Claude Code',
        fromNode: '笔记本 air',
        targetNode: '存储 nas',
        action: '把 Pod「backup」的配额从 400 GB 扩大到 600 GB',
        target: 'nas · Pod backup',
        reason: '空间已用 91%，夜间备份可能写满',
        impact: '占用 nas 额外 200 GB',
        expiresAt: now.add(const Duration(minutes: 9, seconds: 10)),
        tool: 'pod_resize',
        params: const {'pod': 'backup', 'quota_gb': '600'},
      ),
    ]);

    DateTime ago(int minutes) => now.subtract(Duration(minutes: minutes));
    events.addAll([
      ActivityEvent(
        time: ago(1),
        kind: EventKind.alert,
        title: 'nas · Pod backup 空间已用 91%',
        subtitle: '建议扩容或清理，接近 95% 将拒绝新任务',
        severity: Severity.warning,
        nodeId: 'nas',
      ),
      ActivityEvent(
        time: ago(3),
        kind: EventKind.approval,
        title: 'Claude Code 请求在 desk 上点击「删除」',
        subtitle: '等待批准',
        severity: Severity.info,
        risk: Risk.l3,
        nodeId: 'desk',
      ),
      ActivityEvent(
        time: ago(18),
        kind: EventKind.job,
        title: 'desk · 任务 finetune-lora 开始',
        subtitle: '请求方 笔记本 air',
        severity: Severity.info,
        risk: Risk.l1,
        nodeId: 'desk',
      ),
      ActivityEvent(
        time: ago(36),
        kind: EventKind.connection,
        title: 'phone 路径由中继升级为直连',
        subtitle: '5G · 38 ms',
        severity: Severity.good,
        nodeId: 'phone',
      ),
      ActivityEvent(
        time: ago(52),
        kind: EventKind.pod,
        title: 'desk · 创建一次性分享舱 friend-tmp',
        subtitle: '给 朋友 Lin · 2 小时 · 50 GB · 断网',
        severity: Severity.info,
        risk: Risk.l3,
        nodeId: 'desk',
      ),
      ActivityEvent(
        time: ago(95),
        kind: EventKind.job,
        title: 'desk · 任务 ffmpeg-transcode 完成',
        subtitle: '用时 9 分 2 秒',
        severity: Severity.good,
        nodeId: 'desk',
      ),
      ActivityEvent(
        time: ago(121),
        kind: EventKind.job,
        title: 'desk · 任务 bench-llama-rpc 失败',
        subtitle: '退出码 137（内存超限，仅影响 Pod 内）',
        severity: Severity.critical,
        nodeId: 'desk',
      ),
      ActivityEvent(
        time: ago(180),
        kind: EventKind.connection,
        title: 'Mac mini 离线',
        subtitle: '最后在线 3 小时前',
        severity: Severity.warning,
        nodeId: 'mini',
      ),
      ActivityEvent(
        time: ago(245),
        kind: EventKind.security,
        title: '拦截了一次对高危目录的访问',
        subtitle: 'Pod ml 内的进程尝试读取 ~/.ssh，已拒绝并记录',
        severity: Severity.serious,
        risk: Risk.l3,
        nodeId: 'desk',
      ),
      ActivityEvent(
        time: ago(60 * 20),
        kind: EventKind.connection,
        title: '新设备「平板 pad」加入网格',
        subtitle: '通过扫码配对 · SAS 已确认',
        severity: Severity.good,
        nodeId: 'pad',
      ),
    ]);

    endpoints.addAll(const [
      InferenceEndpoint(
        model: 'qwen3-32b',
        nodeId: 'desk',
        url: 'http://qwen3-32b.ml.desk.cet:8080/v1',
        loadPct: 64,
        latencyMs: 210,
        tokensPerSec: 38.5,
        quant: 'Q4_K_M',
      ),
      InferenceEndpoint(
        model: 'qwen3-8b',
        nodeId: 'air',
        url: 'http://qwen3-8b.agent-box.air.cet:8080/v1',
        loadPct: 12,
        latencyMs: 90,
        tokensPerSec: 54.2,
        quant: 'MLX 4bit',
      ),
      InferenceEndpoint(
        model: 'bge-m3',
        nodeId: 'nas',
        url: 'http://bge-m3.backup.nas.cet:8081/v1',
        loadPct: 3,
        latencyMs: 140,
        tokensPerSec: 0,
        quant: 'FP16 · 嵌入',
      ),
    ]);

    // 预填 60 秒历史，让曲线一打开就有内容
    for (final n in nodes) {
      if (!n.online) continue;
      final c = <double>[], m = <double>[], g = <double>[], t = <double>[];
      for (var i = 0; i < 60; i++) {
        c.add(_jitter(n.cpu, 6));
        m.add(_jitter(n.mem, 2));
        if (n.gpu != null) g.add(_jitter(n.gpu!, 5));
        t.add(max(0, n.netDownMbps + n.netUpMbps + _rng.nextDouble() * 2));
      }
      n.cpuHistory.value = c;
      n.memHistory.value = m;
      n.gpuHistory.value = g;
      n.netHistory.value = t;
    }
  }

  double _jitter(double base, double amp) =>
      (base + (_rng.nextDouble() - 0.5) * 2 * amp).clamp(0, 100).toDouble();

  // ---------------------------------------------------------------- 每秒推进

  @visibleForTesting
  void tick() {
    for (final n in nodes) {
      if (!n.online) continue;
      n.cpu = _walk(n.cpu, 2.5, 3, 97);
      n.mem = _walk(n.mem, 0.4, 10, 92);
      if (n.gpu != null) {
        n.gpu = _walk(n.gpu!, 3, 20, 99);
        n.gpuMemUsedGb = (n.gpuMemUsedGb! + (_rng.nextDouble() - 0.5) * 0.1)
            .clamp(1, n.gpuMemTotalGb! - 1)
            .toDouble();
      }
      if (n.tempC != null) n.tempC = _walk(n.tempC!, 0.4, 30, 90);
      n.netDownMbps = max(0, n.netDownMbps + (_rng.nextDouble() - 0.5) * 2);
      n.netUpMbps = max(0, n.netUpMbps + (_rng.nextDouble() - 0.5));
      if (n.path.rttMs != null &&
          n.path.kind != PathKind.offline &&
          !n.isSelf) {
        final base = n.path.kind == PathKind.relay ? 46 : n.path.rttMs!;
        n.path.rttMs = max(1, base + _rng.nextInt(5) - 2);
      }

      _push(n.cpuHistory, n.cpu);
      _push(n.memHistory, n.mem);
      if (n.gpu != null) _push(n.gpuHistory, n.gpu!);
      _push(n.netHistory, n.netDownMbps + n.netUpMbps);

      for (final p in n.pods) {
        if (p.state == PodState.busy) {
          p.cpuPct = max(0, p.cpuPct + (_rng.nextDouble() - 0.5) * 30);
          p.memGb = (p.memGb + (_rng.nextDouble() - 0.5) * 0.2)
              .clamp(0.1, p.memQuotaGb)
              .toDouble();
          if (p.hasGpu) {
            p.gpuMemGb = (p.gpuMemGb + (_rng.nextDouble() - 0.5) * 0.1)
                .clamp(0.5, p.gpuMemQuotaGb!)
                .toDouble();
          }
        }
      }
    }
    for (final j in jobs) {
      if (j.state == JobState.running) {
        j.elapsed += const Duration(seconds: 1);
        if (j.progress != null && j.progress! < 0.99) {
          j.progress = j.progress! + 0.0004;
        }
      }
    }
    notifyListeners();
  }

  double _walk(double v, double step, double lo, double hi) =>
      (v + (_rng.nextDouble() - 0.5) * 2 * step).clamp(lo, hi).toDouble();

  void _push(ValueNotifier<List<double>> n, double v) {
    final l = [...n.value, v];
    if (l.length > 60) l.removeAt(0);
    n.value = l;
  }

  // ---------------------------------------------------------------- 动作

  void _log(ActivityEvent e) => events.insert(0, e);

  @override
  Future<String?> approve(String requestId) async {
    final i = approvals.indexWhere((a) => a.id == requestId);
    if (i < 0) return '找不到这条审批请求';
    final a = approvals.removeAt(i);
    if (a.tool == 'cluster_start' && _runId != null) {
      _runState = 'serving';
    }
    _log(
      ActivityEvent(
        time: DateTime.now(),
        kind: EventKind.approval,
        title: '已批准：${a.who} 在 ${a.targetNode} 上${a.action}',
        subtitle: '一次性授权 · ${a.tool}',
        severity: Severity.good,
        risk: a.risk,
      ),
    );
    notifyListeners();
    return null;
  }

  @override
  Future<String?> reject(String requestId) async {
    final i = approvals.indexWhere((a) => a.id == requestId);
    if (i < 0) return '找不到这条审批请求';
    final a = approvals.removeAt(i);
    _log(
      ActivityEvent(
        time: DateTime.now(),
        kind: EventKind.approval,
        title: '已拒绝：${a.who} 在 ${a.targetNode} 上${a.action}',
        subtitle: '已通知调用方，AI 会改用其他方式',
        severity: Severity.warning,
        risk: a.risk,
      ),
    );
    notifyListeners();
    return null;
  }

  @override
  Future<String?> recallAll() async {
    _sharing = false;
    for (final p in allPods) {
      if (p.state == PodState.busy || p.state == PodState.ready) {
        p.state = PodState.paused;
      }
    }
    for (final j in jobs) {
      if (j.state == JobState.running) j.state = JobState.throttled;
    }
    _log(
      ActivityEvent(
        time: DateTime.now(),
        kind: EventKind.security,
        title: '已收回全部算力',
        subtitle: '所有 Pod 已冻结，任务已暂停，可随时恢复',
        severity: Severity.warning,
        risk: Risk.l2,
      ),
    );
    notifyListeners();
    return null;
  }

  @override
  Future<String?> resumeSharing() async {
    _sharing = true;
    for (final p in allPods) {
      if (p.state == PodState.paused) {
        p.state = jobs.any((j) => j.podId == p.id && j.state.isActive)
            ? PodState.busy
            : PodState.ready;
      }
    }
    for (final j in jobs) {
      if (j.state == JobState.throttled) j.state = JobState.running;
    }
    _log(
      ActivityEvent(
        time: DateTime.now(),
        kind: EventKind.security,
        title: '已恢复共享算力',
        severity: Severity.good,
      ),
    );
    notifyListeners();
    return null;
  }

  @override
  Future<String?> cancelJob(String jobId) async {
    final j = jobs.where((j) => j.id == jobId).firstOrNull;
    if (j == null) return '找不到任务 $jobId';
    if (!j.state.isActive) return '任务 ${j.name} 已经结束，不能取消';
    j.state = JobState.cancelled;
    _log(
      ActivityEvent(
        time: DateTime.now(),
        kind: EventKind.job,
        title: '已取消任务 ${j.name}',
        subtitle: '${j.podId} · 请求方 ${j.requester}',
        severity: Severity.warning,
        risk: Risk.l1,
      ),
    );
    _refreshPodStates();
    notifyListeners();
    return null;
  }

  void _refreshPodStates() {
    if (!_sharing) return;
    for (final p in allPods) {
      if (p.state == PodState.busy || p.state == PodState.ready) {
        p.state = jobs.any((j) => j.podId == p.id && j.state.isActive)
            ? PodState.busy
            : PodState.ready;
      }
    }
  }

  @override
  Future<String?> revokeTenant(String podId, String tenantName) async {
    final p = podById(podId);
    if (p == null) return '找不到 Pod $podId';
    p.tenants = [
      for (final t in p.tenants)
        if (t.name != tenantName) t,
    ];
    _log(
      ActivityEvent(
        time: DateTime.now(),
        kind: EventKind.security,
        title: '已撤销 $tenantName 对 ${p.id} 的授权',
        subtitle: '令牌已加入撤销列表，已断开该租户的会话',
        severity: Severity.warning,
        risk: Risk.l3,
      ),
    );
    notifyListeners();
    return null;
  }

  @override
  Future<String?> extendTenant(
    String podId,
    String tenantName,
    Duration by,
  ) async {
    final p = podById(podId);
    if (p == null) return '找不到 Pod $podId';
    p.tenants = [
      for (final t in p.tenants)
        if (t.name == tenantName && t.expires != null)
          t.copyWith(expires: t.expires! + by)
        else
          t,
    ];
    notifyListeners();
    return null;
  }

  @override
  Future<String?> resizePod(String podId, double quotaGb) async {
    final p = podById(podId);
    if (p == null) return '找不到 Pod $podId';
    if (quotaGb < p.usedGb) {
      return '配额不能小于已用的 ${p.usedGb.toStringAsFixed(1)} GB';
    }
    p.quotaGb = quotaGb.clamp(p.usedGb, 4000).toDouble();
    _log(
      ActivityEvent(
        time: DateTime.now(),
        kind: EventKind.pod,
        title: '${p.id} 配额调整为 ${p.quotaGb.toStringAsFixed(0)} GB',
        severity: Severity.info,
        risk: Risk.l3,
      ),
    );
    notifyListeners();
    return null;
  }

  @override
  Future<String?> snapshotPod(String podId) async {
    final p = podById(podId);
    if (p == null) return '找不到 Pod $podId';
    p.snapshots += 1;
    _log(
      ActivityEvent(
        time: DateTime.now(),
        kind: EventKind.pod,
        title: '${p.id} 已创建快照 #${p.snapshots}',
        severity: Severity.good,
        risk: Risk.l1,
      ),
    );
    notifyListeners();
    return null;
  }

  @override
  Future<String?> destroyPod(String podId) async {
    final p = podById(podId);
    if (p == null) return '找不到 Pod $podId';
    final n = nodeById(p.nodeId);
    n?.pods = [
      for (final x in n.pods)
        if (x.id != podId) x,
    ];
    jobs.removeWhere((j) => j.podId == podId);
    _log(
      ActivityEvent(
        time: DateTime.now(),
        kind: EventKind.pod,
        title: '已销毁 Pod $podId',
        subtitle: '${p.usedGb.toStringAsFixed(1)} GB 数据已清除',
        severity: Severity.serious,
        risk: Risk.l4,
      ),
    );
    notifyListeners();
    return null;
  }

  @override
  Future<String?> setPodPaused(String podId, bool paused) async {
    final p = podById(podId);
    if (p == null) return '找不到 Pod $podId';
    p.state = paused ? PodState.paused : PodState.ready;
    notifyListeners();
    return null;
  }

  @override
  Future<String?> createPod({
    required String nodeId,
    required String name,
    required String location,
    required IsolationTier tier,
    required double quotaGb,
    required NetPolicy net,
  }) async {
    final n = nodeById(nodeId);
    if (n == null) return '找不到设备 $nodeId';
    if (!n.online) return '${n.name} 当前离线，不能在上面创建 Pod';
    if (n.pods.any((p) => p.name == name)) {
      return '${n.name} 上已经有名为 $name 的 Pod';
    }
    if (!n.isolationTiers.contains(tier)) {
      return '${n.name} 不支持隔离级别 ${tier.code}';
    }
    final check = checkPodLocation(location);
    if (!check.ok) {
      return '这个位置不能用来创建 Pod：${check.items.where((i) => !i.ok).map((i) => i.hint ?? i.label).join('；')}';
    }
    n.pods = [
      ...n.pods,
      Pod(
        id: '$nodeId/$name',
        nodeId: nodeId,
        name: name,
        tier: tier,
        state: PodState.ready,
        usedGb: 0,
        quotaGb: quotaGb,
        cpuCores: 2,
        memQuotaGb: 4,
        net: net,
      ),
    ];
    _log(
      ActivityEvent(
        time: DateTime.now(),
        kind: EventKind.pod,
        title: '${n.name} · 创建 Pod $name',
        subtitle:
            '${tier.code} ${tier.label} · ${quotaGb.toStringAsFixed(0)} GB · ${net.label}',
        severity: Severity.info,
        risk: Risk.l3,
        nodeId: nodeId,
      ),
    );
    notifyListeners();
    return null;
  }

  // ---------------------------------------------------------------- 集群

  @override
  Future<ClusterDevices> devices() async {
    final devices = <ClusterDevice>[];
    final links = <ClusterLink>[];
    final nodesOut = <ClusterNode>[];
    final unavailable = <ClusterUnavailable>[];
    final online = nodes.where((node) => node.online).toList();
    for (final node in nodes) {
      nodesOut.add(
        ClusterNode(
          id: node.id,
          name: node.name,
          online: node.online,
          rttMs: node.path.rttMs?.toDouble(),
          bandwidthMbps: node.path.bandwidthMbps,
        ),
      );
      if (!node.online) {
        unavailable.add(ClusterUnavailable(host: node.id, reason: '节点离线'));
        continue;
      }
      final memoryGb = node.memTotalGb ?? 8;
      devices.add(
        ClusterDevice(
          id: '${node.id}:cpu',
          host: node.id,
          kind: 'cpu',
          budgetBytes: (memoryGb * 0.25 * 1000 * 1000 * 1000).round(),
          readGbps: 8,
          trust: node.isSelf ? 'own' : 'trusted',
        ),
      );
      final gpuGb = node.gpuMemTotalGb;
      if (gpuGb != null && gpuGb > 0) {
        devices.add(
          ClusterDevice(
            id: '${node.id}:gpu',
            host: node.id,
            kind: 'gpu',
            budgetBytes: (gpuGb * 0.6 * 1000 * 1000 * 1000).round(),
            readGbps: 400,
            trust: node.isSelf ? 'own' : 'trusted',
          ),
        );
      }
    }
    for (var left = 0; left < online.length; left++) {
      for (var right = left + 1; right < online.length; right++) {
        final a = online[left];
        final b = online[right];
        links.add(
          ClusterLink(
            a: a.id,
            b: b.id,
            rttMs: ((a.path.rttMs ?? 5) + (b.path.rttMs ?? 5)) / 2,
            gbps: 0.4,
            relayed: a.path.kind.isRelayed || b.path.kind.isRelayed,
          ),
        );
      }
    }
    return ClusterDevices(
      generation: 'demo-${devices.length}-${links.length}',
      devices: devices,
      links: links,
      nodes: nodesOut,
      unavailable: unavailable,
    );
  }

  @override
  Future<List<ClusterModelSummary>> models() async => _clusterModels;

  @override
  Future<ModelImportResult> importModel({
    required List<int> manifest,
    required String objectRoot,
  }) async => throw const ClusterError('演示模式不能导入真实模型；请连接真实 Rust 核心');

  @override
  Future<ModelRemoveResult> removeModel(String modelId) async =>
      throw const ClusterError('演示模式不能移除真实模型；请连接真实 Rust 核心');

  @override
  Future<ClusterPreview> preview({
    required String modelId,
    required List<String> devices,
    List<int>? cuts,
    required String sensitivity,
  }) async {
    final all = (await this.devices()).devices;
    final selected = devices.isEmpty
        ? all
        : [
            for (final id in devices)
              all.firstWhere(
                (device) => device.id == id,
                orElse: () => throw const ClusterError('所选设备不在集群拓扑中'),
              ),
          ];
    if (selected.isEmpty) {
      throw const ClusterError('没有可用于集群的设备');
    }
    final layers = _clusterModels
        .firstWhere(
          (model) => model.id == modelId,
          orElse: () => throw const ClusterError('模型不存在'),
        )
        .layers;
    if (cuts != null && cuts.length != selected.length + 1) {
      throw const ClusterError('分段边界与设备数量不匹配');
    }
    final boundaries = cuts ?? _evenCuts(layers, selected.length);
    final stages = <ClusterStage>[];
    for (var index = 0; index < selected.length; index++) {
      final device = selected[index];
      final lo = boundaries[index];
      final hi = boundaries[index + 1];
      final required = (device.budgetBytes * 0.6).round();
      final perLayerMs = device.kind == 'gpu' ? 1.2 : 6.0;
      stages.add(
        ClusterStage(
          device: device.id,
          layerLo: lo,
          layerHi: hi,
          holdsEmbed: index == 0,
          holdsHead: index == selected.length - 1,
          weightBytes: required,
          kvBytes: 0,
          requiredBytes: required,
          budgetBytes: device.budgetBytes,
          fits: required <= device.budgetBytes,
          msPerToken: (hi - lo) * perLayerMs,
        ),
      );
    }
    final totalMs = stages.fold<double>(
      0,
      (total, stage) => total + (stage.msPerToken ?? 0),
    );
    final single = totalMs == 0 ? 0.0 : 1000 / totalMs;
    final fits = stages.every((stage) => stage.fits);
    final bottleneck = stages.isEmpty
        ? ''
        : stages
              .reduce(
                (a, b) => (a.msPerToken ?? 0) >= (b.msPerToken ?? 0) ? a : b,
              )
              .device;
    final baselineStages = [
      ClusterPlanStage(
        device: selected.first.id,
        layerLo: 0,
        layerHi: layers,
        holdsEmbed: true,
        holdsHead: true,
        weightBytes: selected.first.budgetBytes,
        kvBytes: 0,
        msPerToken: layers * (selected.first.kind == 'gpu' ? 1.2 : 6.0),
      ),
    ];
    final baselineMs = baselineStages.single.msPerToken;
    return ClusterPreview(
      stages: stages,
      fits: fits,
      ttftMs: 120 + selected.length * 10,
      singleTokS: single,
      aggregateTokS: single,
      bottleneck: bottleneck,
      warnings: [
        for (final stage in stages)
          if (!stage.fits)
            ClusterWarning(
              kind: 'tight_memory',
              text: '${stage.device} 预算不足，需要更多内存',
              device: stage.device,
            ),
      ],
      missingBytes: fits
          ? 0
          : stages
                .where((stage) => !stage.fits)
                .fold<int>(
                  0,
                  (total, stage) =>
                      total + stage.requiredBytes - stage.budgetBytes,
                ),
      confidence: 'medium',
      baseline: ClusterPlan(
        mode: 'single',
        stages: baselineStages,
        predicted: ClusterPrediction(
          fits: true,
          ttftMs: 90,
          singleTokS: 1000 / baselineMs,
          aggregateTokS: 1000 / baselineMs,
          bottleneck: selected.first.id,
        ),
        warnings: const [],
      ),
    );
  }

  List<int> _evenCuts(int layers, int segments) => [
    for (var index = 0; index <= segments; index++)
      (layers * index / segments).round(),
  ];

  @override
  Future<String?> plan({
    required String modelId,
    required String sensitivity,
    List<String> devices = const [],
    List<int>? cuts,
  }) async {
    _pendingPreview = await preview(
      modelId: modelId,
      devices: devices,
      cuts: cuts,
      sensitivity: sensitivity,
    );
    _pendingModel = modelId;
    _pendingPlan = 'demo-plan-${++_planSeq}';
    return _pendingPlan;
  }

  @override
  Future<ClusterStartResult> start(String planId) async {
    if (_pendingPlan == null || _pendingPlan != planId) {
      throw const ClusterError('集群方案不存在或已过期，请重新规划');
    }
    final runId = 'demo-run-${++_runSeq}';
    _runId = runId;
    _runState = 'approving';
    _runPreview = _pendingPreview;
    _pendingPlan = null;
    final approvalId = 'demo-approval-${++_approvalSeq}';
    approvals.add(
      ApprovalRequest(
        id: approvalId,
        risk: Risk.l4,
        who: 'owner',
        fromNode: self.id,
        targetNode: self.id,
        action: '启动集群运行',
        target: runId,
        reason: '启动分布式推理需要本机所有者确认',
        impact: '占用所选设备的算力与内存，直到停止或排空',
        expiresAt: DateTime.now().add(const Duration(minutes: 5)),
        tool: 'cluster_start',
        params: {'run_id': runId},
      ),
    );
    notifyListeners();
    return ClusterStartResult.pending(approvalId, runId: runId);
  }

  @override
  Future<String?> stop(String runId, {int drainSeconds = 10}) async {
    if (_runId == null || _runId != runId) {
      throw const ClusterError('集群运行不存在');
    }
    _runState = 'stopped';
    notifyListeners();
    return runId;
  }

  @override
  Future<ClusterRun?> run(String? runId) async {
    final current = _runId;
    if (current == null || (runId != null && runId != current)) return null;
    final preview = _runPreview;
    final stages = preview?.stages ?? const <ClusterStage>[];
    return ClusterRun(
      runId: current,
      modelId: _pendingModel ?? '',
      state: _runState,
      generation: 1,
      replans: 0,
      plan: preview == null
          ? null
          : ClusterPlan(
              mode: 'split',
              stages: [
                for (final stage in stages)
                  ClusterPlanStage(
                    device: stage.device,
                    layerLo: stage.layerLo,
                    layerHi: stage.layerHi,
                    holdsEmbed: stage.holdsEmbed,
                    holdsHead: stage.holdsHead,
                    weightBytes: stage.weightBytes,
                    kvBytes: stage.kvBytes,
                    msPerToken: stage.msPerToken ?? 0,
                  ),
              ],
              predicted: ClusterPrediction(
                fits: preview.fits,
                ttftMs: preview.ttftMs,
                singleTokS: preview.singleTokS,
                aggregateTokS: preview.aggregateTokS,
                bottleneck: preview.bottleneck,
              ),
              warnings: preview.warnings,
            ),
    );
  }

  @override
  Future<ClusterRunMetrics?> metrics(String runId) async {
    if (_runId == null || _runId != runId) {
      throw const ClusterError('集群运行不存在');
    }
    final stages = _runPreview?.stages ?? const <ClusterStage>[];
    return ClusterRunMetrics(
      runId: runId,
      state: _runState,
      endpoint: _runState == 'serving'
          ? 'http://127.0.0.1:4788/v1/chat/completions'
          : null,
      queued: _runState == 'serving' ? 1 : 0,
      active: _runState == 'serving' ? 1 : 0,
      tokensPerSecond: _runState == 'serving' ? 22.5 : 0,
      completedTokens: _runState == 'serving' ? 128 : 0,
      stageMs: [for (final stage in stages) stage.msPerToken ?? 0],
      hopMs: [for (var index = 1; index < stages.length; index++) 2.0],
      predicted: _runPreview == null
          ? null
          : ClusterPrediction(
              fits: _runPreview!.fits,
              ttftMs: _runPreview!.ttftMs,
              singleTokS: _runPreview!.singleTokS,
              aggregateTokS: _runPreview!.aggregateTokS,
              bottleneck: _runPreview!.bottleneck,
            ),
    );
  }

  @override
  Future<ClusterStageStatus> stageStatus(String runId, int stage) async {
    if (_runId == null || _runId != runId) {
      throw const ClusterError('集群运行不存在');
    }
    final stages = _runPreview?.stages ?? const <ClusterStage>[];
    if (stage < 0 || stage >= stages.length) {
      throw const ClusterError('阶段不存在');
    }
    final entry = stages[stage];
    final serving = _runState == 'serving';
    return ClusterStageStatus(
      runId: runId,
      stage: stage,
      device: entry.device,
      layerLo: entry.layerLo,
      layerHi: entry.layerHi,
      state: _runState,
      loadedBytes: serving ? entry.requiredBytes : 0,
      kvBytes: entry.kvBytes,
      sequences: serving ? 1 : 0,
      lastHeartbeatMs: 10,
      forwards: serving ? 4 : 0,
      tokens: serving ? 32 : 0,
      lastForwardMs: entry.msPerToken ?? 0,
    );
  }

  @override
  void dispose() {
    _timer?.cancel();
    _errors.close();
    for (final n in nodes) {
      n.cpuHistory.dispose();
      n.memHistory.dispose();
      n.gpuHistory.dispose();
      n.netHistory.dispose();
    }
    super.dispose();
  }
}
