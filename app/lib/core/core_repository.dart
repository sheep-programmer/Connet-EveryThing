import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../data/cluster_models.dart'
    show
        ClusterDevices,
        ClusterModelSummary,
        ClusterPreview,
        ClusterRun,
        ClusterRunMetrics,
        ClusterStageStatus,
        decodeClusterModels;
import '../data/mesh_repository.dart';
import '../data/models.dart';
import 'audit_operations.dart';
import 'cet_core.dart';
import 'cluster_operations.dart';
import 'protocol.dart';
import 'live_operations.dart';
import 'pairing.dart';
import 'remote_core.dart';

/// 告警查询失败时带可读说明；规则增删走 [CmdResult] 文案，不抛这个。
class AlertError implements Exception {
  const AlertError(this.message, {this.code});

  final String message;

  /// 核心给的错误码。`unsupported` 表示这个后端根本没有告警接口，
  /// 界面据此整块隐藏面板，而不是把一句后端诊断摆在页面上。
  final String? code;

  @override
  String toString() => message;
}

/// 把任意 [CetCore]（Rust 核心、测试替身）适配成界面用的 [MeshRepository]：
/// 快照整体替换结构，指标帧增量更新数值并推进曲线，命令转发给核心。
class CoreRepository extends ChangeNotifier
    implements
        MeshRepository,
        LiveOperations,
        ConnectionJoiner,
        ConnectionRetrier,
        ClusterOperations,
        AuditOperations,
        AlertOperations {
  CoreRepository._(this._core, MeshSnapshot first) {
    _applySnapshot(first);
    _sub = _core.events.listen(_onEvent);
  }

  static Future<CoreRepository> open(CetCore core) async {
    final snap = await core.snapshot();
    await _seedHistories(core, snap.nodes);
    return CoreRepository._(core, snap);
  }

  /// 核心已保留最近 300 个采样。首屏先接上这段历史，曲线不必从空白开始；
  /// 读不到（旧后端、无权限、远程路由失败）时静默跳过，实时帧照常绘制。
  static Future<void> _seedHistories(CetCore core, List<MeshNode> nodes) async {
    if (core is! JsonCore) return;
    final live = core;
    // 远程节点的单次查询有自己的传输超时，但首屏不能为了一段可选的历史
    // 等待数秒；到点先放行，迟到结果仍会补进各自的节点对象。
    await Future.wait([
      for (final node in nodes)
        if (node.online) _seedHistory(live, node),
    ]).timeout(const Duration(seconds: 1), onTimeout: () => const []);
  }

  static Future<void> _seedHistory(JsonCore core, MeshNode node) async {
    try {
      final result = await core.query({
        'type': 'metrics',
        'limit': historyLength,
        // RemoteMeshCore routes by node; the local core ignores no key at all,
        // and Query rejects unknown fields, so only send it when routing exists.
        if (core is RemoteMeshCore) '_node_id': node.id,
      });
      if (!result.ok) return;
      final data = result.data;
      if (data is! List) return;
      final points = <({double cpu, double mem, double net})>[];
      for (final sample in data) {
        if (sample is! Map || sample['cpu_ready'] != true) continue;
        final cpu = sample['cpu_pct'];
        final used = sample['memory_used_bytes'];
        final total = sample['memory_total_bytes'];
        final down = sample['down_mbps'];
        final up = sample['up_mbps'];
        if (cpu is! num || used is! num || total is! num) continue;
        if (down is! num || up is! num) continue;
        points.add((
          cpu: cpu.toDouble(),
          mem: total > 0 ? used / total * 100 : 0,
          net: down.toDouble() + up.toDouble(),
        ));
      }
      if (points.isEmpty) return;
      // 核心按最新在前返回，曲线按时间正序。
      final ordered = points.reversed.toList();
      node.cpuHistory.value = [for (final p in ordered) p.cpu];
      node.memHistory.value = [for (final p in ordered) p.mem];
      node.netHistory.value = [for (final p in ordered) p.net];
    } catch (_) {
      // 历史只是锦上添花，失败不能阻止界面启动。
    }
  }

  final CetCore _core;
  late final StreamSubscription<CoreEvent> _sub;
  final _errors = StreamController<String>.broadcast();

  /// 曲线最多保留多少个点（每秒一个）
  static const historyLength = 60;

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
  CoreInfo get coreInfo => _core.info;
  @override
  CoreAccess accessFor(String nodeId) =>
      _core is JsonCore ? (_core).accessFor(nodeId) : const CoreAccess('owner');
  @override
  List<CoreConnection> get connections =>
      _core is JsonCore ? (_core).connections : const [];
  @override
  Future<CmdResult> query(Map<String, Object?> query) {
    final core = _core;
    if (core is! JsonCore) {
      return Future.value(CmdResult.error('unsupported', '当前后端不支持真实查询'));
    }
    return core.query(query);
  }

  @override
  Future<AuditCheck> verifyAudit() async {
    final result = await query({'type': 'audit', 'after': 0, 'limit': 1});
    if (!result.ok) {
      throw AuditFailure(result.errorMessage ?? '读取审计记录失败');
    }
    final data = result.data;
    if (data is! Map) throw const AuditFailure('核心没有返回审计结果');
    final head = data['head'];
    return AuditCheck(
      verified: data['verified'] == true,
      head: head is String && head.isNotEmpty ? head : null,
    );
  }

  @override
  Future<AuditExport> exportAudit() async {
    final lines = <String>[];
    var after = 0;
    // 核心每次最多返回 1000 条；按游标翻页，直到没有新记录。
    while (lines.length < 100000) {
      final result = await query({
        'type': 'audit',
        'after': after,
        'limit': 1000,
      });
      if (!result.ok) {
        throw AuditFailure(result.errorMessage ?? '导出审计记录失败');
      }
      final data = result.data;
      if (data is! Map) throw const AuditFailure('核心没有返回审计记录');
      final records = data['records'];
      if (records is! List || records.isEmpty) break;
      var progressed = false;
      for (final record in records) {
        if (record is! Map) continue;
        lines.add(jsonEncode(record));
        final seq = record['seq'];
        if (seq is num) {
          after = seq.toInt() + 1;
          progressed = true;
        }
      }
      if (!progressed) break;
    }
    return AuditExport(jsonl: lines.join('\n'), count: lines.length);
  }

  @override
  bool get canJoinConnections => _core is ConnectionAdder;

  @override
  Future<void> joinConnections(String configFile, {String? label}) {
    final core = _core;
    if (core is! ConnectionAdder) {
      throw UnsupportedError('当前后端不支持运行中添加连接');
    }
    return (core as ConnectionAdder).addConnections(configFile, label: label);
  }

  ConnectionRetrier? get _retrier {
    final core = _core;
    return core is ConnectionRetrier ? core as ConnectionRetrier : null;
  }

  @override
  bool get canRetryConnections => _retrier?.canRetryConnections ?? false;

  Future<void> refreshAfterResume() async {
    final core = _core;
    if (core is RemoteMeshCore) await core.refreshAfterResume();
  }

  @override
  Future<List<String>> retryConnections() {
    final retrier = _retrier;
    if (retrier == null || !retrier.canRetryConnections) {
      throw UnsupportedError('当前后端不支持手动重连');
    }
    return retrier.retryConnections();
  }

  @override
  Capabilities capabilitiesFor(String nodeId) {
    final core = _core;
    return core is RemoteMeshCore
        ? core.capabilitiesFor(nodeId)
        : core.info.capabilities;
  }

  @override
  Future<CmdResult> execute(Map<String, Object?> command) async {
    final core = _core;
    if (core is! JsonCore) {
      return CmdResult.error('unsupported', '当前后端不支持真实操作');
    }
    final result = await core.dispatchJson(command);
    core.pump();
    return result;
  }

  @override
  Stream<String> get errors => _errors.stream;

  @override
  MeshNode get self =>
      nodes.firstWhere((n) => n.isSelf, orElse: () => nodes.first);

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

  // ---------------------------------------------------------------- 事件

  void _onEvent(CoreEvent e) {
    switch (e) {
      case SnapshotEvent(:final snapshot):
        _applySnapshot(snapshot);
      case MetricsEvent():
        _applyMetrics(e);
      case CoreErrorEvent(:final message):
        _errors.add(message);
    }
    notifyListeners();
  }

  void _applySnapshot(MeshSnapshot s) {
    // 曲线属于「界面侧的积累」，核心不负责；快照替换结构时把旧曲线按设备 id 接过来
    final old = {for (final n in nodes) n.id: n};
    for (final n in s.nodes) {
      final prev = old[n.id];
      if (prev != null) {
        n.cpuHistory.value = prev.cpuHistory.value;
        n.memHistory.value = prev.memHistory.value;
        n.gpuHistory.value = prev.gpuHistory.value;
        n.netHistory.value = prev.netHistory.value;
      } else if (n.online) {
        _push(n.cpuHistory, n.cpu);
        _push(n.memHistory, n.mem);
        if (n.gpu != null) _push(n.gpuHistory, n.gpu!);
        _push(n.netHistory, n.netDownMbps + n.netUpMbps);
      }
    }
    _sharing = s.sharingEnabled;
    nodes
      ..clear()
      ..addAll(s.nodes);
    jobs
      ..clear()
      ..addAll(s.jobs);
    approvals
      ..clear()
      ..addAll(s.approvals);
    events
      ..clear()
      ..addAll(s.events);
    endpoints
      ..clear()
      ..addAll(s.endpoints);
  }

  void _applyMetrics(MetricsEvent m) {
    for (final nm in m.nodes) {
      final n = nodeById(nm.id);
      if (n == null || !n.online) continue;
      n.cpu = nm.cpu;
      n.mem = nm.mem;
      n.gpu = nm.gpu ?? n.gpu;
      n.gpuMemUsedGb = nm.gpuMemUsedGb ?? n.gpuMemUsedGb;
      n.tempC = nm.tempC ?? n.tempC;
      n.netDownMbps = nm.netDownMbps;
      n.netUpMbps = nm.netUpMbps;
      if (nm.rttMs != null) n.path.rttMs = nm.rttMs;
      _push(n.cpuHistory, nm.cpu);
      _push(n.memHistory, nm.mem);
      if (nm.gpu != null) _push(n.gpuHistory, nm.gpu!);
      _push(n.netHistory, nm.netDownMbps + nm.netUpMbps);
    }
    for (final pm in m.pods) {
      final p = podById(pm.id);
      if (p == null) continue;
      p.cpuPct = pm.cpuPct;
      p.memGb = pm.memGb;
      p.gpuMemGb = pm.gpuMemGb;
      p.measured = true;
    }
    for (final jp in m.jobs) {
      for (final j in jobs) {
        if (j.id == jp.id) {
          j.elapsed = jp.elapsed;
          if (jp.progress != null) j.progress = jp.progress;
        }
      }
    }
  }

  void _push(ValueNotifier<List<double>> n, double v) {
    final l = [...n.value, v];
    if (l.length > historyLength) l.removeRange(0, l.length - historyLength);
    n.value = l;
  }

  // ---------------------------------------------------------------- 命令

  Future<String?> _send(Command c, {bool report = true}) async {
    final CmdResult r;
    try {
      r = await _core.dispatch(c);
    } catch (e) {
      final msg = '核心调用失败：$e';
      if (report) _errors.add(msg);
      return msg;
    }
    // 让快照事件立刻生效，界面不用等下一次轮询
    _core.pump();
    if (r.ok) return null;
    final msg = r.errorMessage ?? '操作失败';
    if (report) _errors.add(msg);
    return msg;
  }

  @override
  Future<String?> approve(String id) {
    final secret = coreInfo.isLive
        ? approvals.where(
            (request) => request.id == id && isSecretDeliveryApproval(request),
          )
        : const <ApprovalRequest>[];
    if (secret.isNotEmpty) {
      final notice = isCapsuleApproval(secret.first)
          ? capsuleApprovalNotice
          : pairInviteApprovalNotice;
      _errors.add(notice);
      return Future.value(notice);
    }
    return _send(Approve(id));
  }

  @override
  Future<String?> reject(String id) => _send(Reject(id));
  @override
  Future<String?> recallAll() => _send(const RecallAll());
  @override
  Future<String?> resumeSharing() => _send(const ResumeSharing());
  @override
  Future<String?> setPodPaused(String podId, bool paused) =>
      _send(SetPodPaused(podId, paused));
  @override
  Future<String?> cancelJob(String jobId) => _send(CancelJob(jobId));
  @override
  Future<String?> revokeTenant(String podId, String tenantName) =>
      _send(RevokeTenant(podId, tenantName));
  @override
  Future<String?> extendTenant(String podId, String tenantName, Duration by) =>
      _send(ExtendTenant(podId, tenantName, by));
  @override
  Future<String?> resizePod(String podId, double quotaGb) =>
      _send(ResizePod(podId, quotaGb));
  @override
  Future<String?> snapshotPod(String podId) => _send(SnapshotPod(podId));
  @override
  Future<String?> destroyPod(String podId) => _send(DestroyPod(podId));

  // ---------------------------------------------------------------- 告警

  /// 读取告警规则与最近触发记录；owner 与 viewer 都可以查。
  @override
  Future<AlertView> alerts() async {
    final result = await query(const <String, Object?>{'type': 'alert_list'});
    if (!result.ok) {
      throw AlertError(
        result.errorMessage ?? '读取告警规则失败',
        code: result.errorCode,
      );
    }
    final data = result.data;
    if (data is! Map) throw const AlertError('核心没有返回告警数据', code: 'protocol');
    return AlertView.fromJson(Map<String, dynamic>.from(data));
  }

  /// 增改一条规则（按 id 替换）；只有 owner 可以写。
  @override
  Future<String?> setAlert(AlertRule rule) => _send(AlertSet(rule));

  /// 删除一条规则；不存在时核心返回错误文案。
  @override
  Future<String?> removeAlert(String id) => _send(AlertRemove(id));

  @override
  Future<String?> createPod({
    required String nodeId,
    required String name,
    required String location,
    required IsolationTier tier,
    required double quotaGb,
    required NetPolicy net,
  }) =>
      // 创建表单自己展示错误，不再重复弹提示
      _send(
        CreatePod(
          nodeId: nodeId,
          name: name,
          location: location,
          tier: tier,
          quotaGb: quotaGb,
          net: net,
        ),
        report: false,
      );

  // ---------------------------------------------------------------- 集群

  Future<Json> _clusterCall(
    Map<String, Object?> request, {
    bool write = false,
  }) async {
    final result = write ? await execute(request) : await query(request);
    if (!result.ok) {
      throw ClusterError(
        result.errorMessage ?? '集群操作失败',
        code: result.errorCode,
      );
    }
    final data = result.data;
    if (data is Map) return Map<String, dynamic>.from(data);
    throw const ClusterError('核心返回的集群数据格式无效');
  }

  @override
  Future<ClusterDevices> devices() async =>
      ClusterDevices.fromJson(await _clusterCall({'type': 'cluster_devices'}));

  @override
  Future<List<ClusterModelSummary>> models() async =>
      decodeClusterModels(await _clusterCall({'type': 'model_list'}));

  @override
  Future<ModelImportResult> importModel({
    required List<int> manifest,
    required String objectRoot,
  }) async {
    final data = await _clusterCall({
      'type': 'model_import',
      'manifest': manifest,
      'object_root': objectRoot,
    }, write: true);
    if (data['status'] == 'pending_approval') {
      final approvalId = data['approval_id'];
      if (approvalId is String && approvalId.isNotEmpty) {
        return ModelImportResult.pending(approvalId);
      }
      throw const ClusterError('核心未返回模型审批编号');
    }
    final id = data['model_id'];
    if (id is! String || id.isEmpty) {
      throw const ClusterError('核心没有返回模型 ID');
    }
    return ModelImportResult.imported(id);
  }

  @override
  Future<ModelRemoveResult> removeModel(String modelId) async {
    final data = await _clusterCall({
      'type': 'model_remove',
      'model_id': modelId,
    }, write: true);
    if (data['status'] == 'pending_approval') {
      final approvalId = data['approval_id'];
      if (approvalId is String && approvalId.isNotEmpty) {
        return ModelRemoveResult.pending(approvalId);
      }
      throw const ClusterError('核心未返回模型审批编号');
    }
    return const ModelRemoveResult.removed();
  }

  @override
  Future<ClusterPreview> preview({
    required String modelId,
    required List<String> devices,
    List<int>? cuts,
    required String sensitivity,
  }) async => ClusterPreview.fromJson(
    await _clusterCall({
      'type': 'cluster_preview',
      'model_id': modelId,
      'devices': devices,
      'cuts': ?cuts,
      'sensitivity': sensitivity,
    }),
  );

  @override
  Future<ClusterRun?> run(String? runId) async {
    final data = await _clusterCall({
      'type': 'cluster_status',
      'run_id': ?runId,
    });
    final runs = data['runs'];
    if (runs is! List || runs.isEmpty) return null;
    final records = [
      for (final record in runs)
        if (record is Map) Map<String, dynamic>.from(record),
    ];
    if (records.isEmpty) return null;
    return ClusterRun.fromJson(records.last);
  }

  @override
  Future<ClusterRunMetrics?> metrics(String runId) async =>
      ClusterRunMetrics.fromJson(
        await _clusterCall({'type': 'cluster_metrics', 'run_id': runId}),
      );

  @override
  Future<ClusterStageStatus> stageStatus(String runId, int stage) async =>
      ClusterStageStatus.fromJson(
        await _clusterCall({
          'type': 'stage_status',
          'run_id': runId,
          'stage': stage,
        }),
      );

  @override
  Future<String?> plan({
    required String modelId,
    required String sensitivity,
    List<String> devices = const [],
    List<int>? cuts,
  }) async {
    final data = await _clusterCall({
      'type': 'cluster_plan',
      'model_id': modelId,
      'sensitivity': sensitivity,
      'devices': devices,
      'cuts': ?cuts,
    }, write: true);
    final planId = data['plan_id'];
    if (planId is! String || planId.isEmpty) {
      throw const ClusterError('核心未返回集群方案编号');
    }
    return planId;
  }

  @override
  Future<ClusterStartResult> start(String planId) async {
    final data = await _clusterCall({
      'type': 'cluster_start',
      'plan_id': planId,
    }, write: true);
    if (data['status'] == 'pending_approval') {
      final approvalId = data['approval_id'];
      if (approvalId is String && approvalId.isNotEmpty) {
        return ClusterStartResult.pending(approvalId);
      }
      throw const ClusterError('核心未返回集群审批编号');
    }
    final runId = data['run_id'];
    if (runId is! String || runId.isEmpty) {
      throw const ClusterError('核心未返回集群运行编号');
    }
    return ClusterStartResult.started(runId);
  }

  @override
  Future<String?> stop(String runId, {int drainSeconds = 10}) async {
    final data = await _clusterCall({
      'type': 'cluster_stop',
      'run_id': runId,
      'drain_seconds': drainSeconds,
    }, write: true);
    final stopped = data['run_id'];
    return stopped is String && stopped.isNotEmpty ? stopped : runId;
  }

  @override
  void dispose() {
    _sub.cancel();
    _errors.close();
    unawaited(_core.dispose());
    super.dispose();
  }
}
