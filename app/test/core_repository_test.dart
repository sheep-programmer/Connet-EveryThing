import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/core_repository.dart';
import 'package:cet_app/core/protocol.dart';
import 'package:cet_app/data/models.dart';

/// 测试替身：记录收到的命令，按需返回结果，手动推事件。
class FakeCore implements CetCore {
  FakeCore(this.snap);

  MeshSnapshot snap;
  final sent = <Command>[];
  CmdResult next = CmdResult.success;
  int pumps = 0;
  final controller = StreamController<CoreEvent>.broadcast(sync: true);

  @override
  CoreInfo get info => CoreInfo.mock();
  @override
  Future<MeshSnapshot> snapshot() async => snap;
  @override
  Stream<CoreEvent> get events => controller.stream;
  @override
  Future<CmdResult> dispatch(Command command) async {
    sent.add(command);
    return next;
  }

  @override
  void pump() => pumps++;
  @override
  Future<void> dispose() async => controller.close();
}

/// 真实核心替身：能回答历史指标查询，用于验证首屏曲线预填。
class FakeLiveCore extends FakeCore implements JsonCore {
  FakeLiveCore(super.snap);
  final metrics = <Map<String, Object?>>[];
  Map<String, Object?>? lastQuery;

  @override
  CoreAccess accessFor(String nodeId) => const CoreAccess('owner');
  @override
  List<CoreConnection> get connections => const [];
  @override
  Future<CmdResult> query(Map<String, Object?> query) async {
    lastQuery = query;
    return CmdResult(ok: true, data: metrics);
  }

  @override
  Future<CmdResult> dispatchJson(Map<String, Object?> command) async =>
      CmdResult.success;
}

MeshNode node(
  String id, {
  double cpu = 10,
  bool online = true,
  bool self = false,
}) => MeshNode(
  id: id,
  name: id,
  os: OsKind.linux,
  osVersion: 'x',
  kind: DeviceKind.server,
  online: online,
  path: PathInfo(kind: PathKind.direct, rttMs: 10),
  hardware: 'hw',
  cpu: cpu,
  mem: 20,
  gpu: 50,
  isSelf: self,
  pods: [
    Pod(
      id: '$id/p',
      nodeId: id,
      name: 'p',
      tier: IsolationTier.t1,
      state: PodState.busy,
      usedGb: 1,
      quotaGb: 10,
      cpuCores: 2,
      memQuotaGb: 4,
    ),
  ],
);

MeshSnapshot snapshotOf(List<MeshNode> nodes, {bool sharing = true}) =>
    MeshSnapshot(
      sharingEnabled: sharing,
      nodes: nodes,
      jobs: [
        Job(
          id: 'j1',
          name: 'job',
          podId: 'a/p',
          state: JobState.running,
          progress: 0.1,
        ),
      ],
      approvals: const [],
      events: const [],
      endpoints: const [],
    );

MetricsEvent metrics(double cpu, {String node = 'a'}) => MetricsEvent(
  at: DateTime(2026),
  nodes: [
    NodeMetrics(
      id: node,
      cpu: cpu,
      mem: 30,
      gpu: 60,
      netDownMbps: 1,
      netUpMbps: 2,
      rttMs: 12,
    ),
  ],
  pods: const [PodMetrics(id: 'a/p', cpuPct: 150, memGb: 2, gpuMemGb: 0)],
  jobs: const [
    JobProgress(id: 'j1', elapsed: Duration(seconds: 5), progress: 0.5),
  ],
);

void main() {
  group('CoreRepository', () {
    test('打开时应用首份快照', () async {
      final core = FakeCore(snapshotOf([node('a', self: true), node('b')]));
      final repo = await CoreRepository.open(core);
      expect(repo.nodes.map((n) => n.id), ['a', 'b']);
      expect(repo.self.id, 'a');
      expect(repo.allPods.length, 2);
      expect(repo.podById('b/p')!.nodeId, 'b');
      expect(repo.coreInfo.backend, 'mock');
      repo.dispose();
    });

    test('打开时用核心已有的真实采样预填曲线', () async {
      final core = FakeLiveCore(snapshotOf([node('a', self: true)]));
      core.metrics.addAll([
        // 核心按最新在前返回。
        {
          'cpu_ready': true,
          'cpu_pct': 30,
          'memory_used_bytes': 2e9,
          'memory_total_bytes': 8e9,
          'down_mbps': 1,
          'up_mbps': 0.5,
        },
        {
          'cpu_ready': true,
          'cpu_pct': 20,
          'memory_used_bytes': 1e9,
          'memory_total_bytes': 8e9,
          'down_mbps': 1,
          'up_mbps': 0.5,
        },
        // 未就绪的采样（sysinfo 第一帧）不能画成真实读数。
        {
          'cpu_ready': false,
          'cpu_pct': 99,
          'memory_used_bytes': 1e9,
          'memory_total_bytes': 8e9,
          'down_mbps': 9,
          'up_mbps': 9,
        },
      ]);
      final repo = await CoreRepository.open(core);
      final n = repo.nodeById('a')!;
      // 历史按时间正序，末尾再补上快照自身的当前值。
      expect(n.cpuHistory.value, [20, 30, 10]);
      expect(n.memHistory.value, [12.5, 25, 20]);
      expect(n.netHistory.value, [1.5, 1.5, 0]);
      expect(core.lastQuery, containsPair('type', 'metrics'));
      repo.dispose();
    });

    test('指标帧更新数值、Pod 与任务，并推进曲线', () async {
      final core = FakeCore(snapshotOf([node('a')]));
      final repo = await CoreRepository.open(core);
      var notified = 0;
      repo.addListener(() => notified++);

      core.controller.add(metrics(77));
      final n = repo.nodeById('a')!;
      expect(n.cpu, 77);
      expect(n.path.rttMs, 12);
      expect(n.cpuHistory.value.last, 77);
      expect(repo.podById('a/p')!.cpuPct, 150);
      expect(repo.podById('a/p')!.measured, isTrue);
      expect(repo.jobs.single.progress, 0.5);
      expect(repo.jobs.single.elapsed, const Duration(seconds: 5));
      expect(notified, 1);
      // A new snapshot is structural truth: old readings must not linger.
      core.controller.add(SnapshotEvent(snapshotOf([node('a')])));
      expect(repo.podById('a/p')!.measured, isFalse);
      repo.dispose();
    });

    test('曲线最多保留 60 个点', () async {
      final core = FakeCore(snapshotOf([node('a')]));
      final repo = await CoreRepository.open(core);
      for (var i = 0; i < 100; i++) {
        core.controller.add(metrics(i.toDouble()));
      }
      final h = repo.nodeById('a')!.cpuHistory.value;
      expect(h.length, CoreRepository.historyLength);
      expect(h.last, 99);
      repo.dispose();
    });

    test('新快照替换结构，但按设备 id 保留旧曲线', () async {
      final core = FakeCore(snapshotOf([node('a')]));
      final repo = await CoreRepository.open(core);
      for (var i = 0; i < 5; i++) {
        core.controller.add(metrics(i.toDouble()));
      }
      final before = repo.nodeById('a')!.cpuHistory.value.length;

      core.controller.add(
        SnapshotEvent(
          snapshotOf([node('a', cpu: 33), node('c')], sharing: false),
        ),
      );
      expect(repo.sharingEnabled, isFalse);
      expect(repo.nodes.map((n) => n.id), ['a', 'c']);
      expect(repo.nodeById('a')!.cpu, 33);
      expect(
        repo.nodeById('a')!.cpuHistory.value.length,
        before,
        reason: '旧设备保留曲线',
      );
      expect(
        repo.nodeById('c')!.cpuHistory.value.length,
        1,
        reason: '新设备从当前值开始',
      );
      repo.dispose();
    });

    test('离线设备的指标帧被忽略', () async {
      final core = FakeCore(snapshotOf([node('a', online: false)]));
      final repo = await CoreRepository.open(core);
      core.controller.add(metrics(99));
      expect(repo.nodeById('a')!.cpu, 10);
      repo.dispose();
    });

    test('命令按协议转发，成功返回 null，并立刻 pump', () async {
      final core = FakeCore(snapshotOf([node('a')]));
      final repo = await CoreRepository.open(core);

      expect(await repo.approve('req-1'), isNull);
      expect(await repo.setPodPaused('a/p', true), isNull);
      expect(
        await repo.extendTenant('a/p', 'x', const Duration(hours: 1)),
        isNull,
      );
      expect(await repo.recallAll(), isNull);

      expect(core.sent.map((c) => c.toJson()), [
        {'type': 'approve', 'id': 'req-1'},
        {'type': 'set_pod_paused', 'pod_id': 'a/p', 'paused': true},
        {'type': 'extend_tenant', 'pod_id': 'a/p', 'tenant': 'x', 'by_s': 3600},
        {'type': 'recall_all'},
      ]);
      expect(core.pumps, 4);
      repo.dispose();
    });

    test('命令失败：返回说明，并发到 errors 流', () async {
      final core = FakeCore(snapshotOf([node('a')]))
        ..next = CmdResult.error('not_found', '找不到审批请求：x');
      final repo = await CoreRepository.open(core);
      final seen = <String>[];
      repo.errors.listen(seen.add);

      expect(await repo.approve('x'), '找不到审批请求：x');
      await Future<void>.delayed(Duration.zero);
      expect(seen, ['找不到审批请求：x']);
      repo.dispose();
    });

    test('createPod 自己处理错误，不重复发到 errors 流；位置和隔离级别按协议编码', () async {
      final core = FakeCore(snapshotOf([node('a')]))
        ..next = CmdResult.error('unsafe_location', '位置不安全');
      final repo = await CoreRepository.open(core);
      final seen = <String>[];
      repo.errors.listen(seen.add);

      final err = await repo.createPod(
        nodeId: 'a',
        name: 'x',
        location: '/etc',
        tier: IsolationTier.t2,
        quotaGb: 50,
        net: NetPolicy.meshOnly,
      );
      await Future<void>.delayed(Duration.zero);
      expect(err, '位置不安全');
      expect(seen, isEmpty);
      expect(core.sent.single.toJson(), {
        'type': 'create_pod',
        'node_id': 'a',
        'name': 'x',
        'location': '/etc',
        'tier': 't2',
        'quota_gb': 50.0,
        'net': 'mesh_only',
      });
      repo.dispose();
    });

    test('核心抛异常时不会让界面崩溃', () async {
      final core = _ThrowingCore(snapshotOf([node('a')]));
      final repo = await CoreRepository.open(core);
      final msg = await repo.approve('x');
      expect(msg, contains('核心调用失败'));
      repo.dispose();
    });

    test('核心推来的错误事件进入 errors 流', () async {
      final core = FakeCore(snapshotOf([node('a')]));
      final repo = await CoreRepository.open(core);
      final seen = <String>[];
      repo.errors.listen(seen.add);
      core.controller.add(const CoreErrorEvent('internal', '磁盘镜像损坏'));
      await Future<void>.delayed(Duration.zero);
      expect(seen, ['磁盘镜像损坏']);
      repo.dispose();
    });
  });

  group('协议编解码', () {
    test('安卓节点使用手机图标，保留平板和 Mac 的设备类型', () {
      expect(
        decodeNode({'os': 'android', 'kind': 'desktop'}).kind,
        DeviceKind.phone,
      );
      expect(decodeNode({'os': 'android'}).kind, DeviceKind.phone);
      expect(
        decodeNode({'os': 'android', 'kind': 'tablet'}).kind,
        DeviceKind.tablet,
      );
      expect(
        decodeNode({'os': 'macos', 'kind': 'desktop'}).kind,
        DeviceKind.desktop,
      );
    });

    test('枚举在 camelCase 与 snake_case 之间互转', () {
      expect(enumWire(NetPolicy.meshOnly), 'mesh_only');
      expect(enumWire(PathKind.peerRelay), 'peer_relay');
      expect(enumWire(Risk.l3), 'l3');
      expect(enumWire(IsolationTier.t0), 't0');
    });

    test('缺少可选字段、出现未知枚举值时用安全的默认值，而不是崩溃', () {
      final n = decodeNode({
        'id': 'x',
        'name': 'x',
        'os': 'plan9', // 未知系统
        'os_version': '1',
        'kind': 'desktop',
        'online': true,
        'path': {'kind': 'warp_drive'}, // 未知路径
        'hardware': 'h',
      });
      expect(n.os, OsKind.linux);
      expect(n.path.kind, PathKind.offline);
      expect(n.canBeControlled, isFalse);
      expect(n.isolationTiers, isEmpty, reason: '核心未报告能力时不能开放隔离层级');
      expect(n.pods, isEmpty);
    });

    test('未知隔离能力不能转成 T0，只有明确报告的能力才开放', () {
      const fields = {
        'isolation_tiers': ['t1', 'future_vm', 't1'],
      };
      expect(decodeNode(fields).isolationTiers, [IsolationTier.t1]);
      expect(Capabilities.fromJson(fields).isolationTiers, [IsolationTier.t1]);
    });

    test('整数和小数都能当数字读（Rust 的 f64 可能序列化成 3.0 或 3）', () {
      final p = decodePod({
        'id': 'a/b',
        'node_id': 'a',
        'name': 'b',
        'tier': 't1',
        'state': 'busy',
        'used_gb': 3, // int
        'quota_gb': 10.5,
        'cpu_cores': 2,
        'mem_quota_gb': 4,
        'net': 'allowlist',
      });
      expect(p.usedGb, 3.0);
      expect(p.quotaGb, 10.5);
      expect(p.net, NetPolicy.allowlist);
      // 没有实测标记时不能把缺省的 0 当成读数。
      expect(p.measured, isFalse);
      final live = decodePod({
        'id': 'a/b',
        'node_id': 'a',
        'name': 'b',
        'tier': 't1',
        'state': 'busy',
        'used_gb': 1,
        'quota_gb': 10,
        'cpu_cores': 2,
        'mem_quota_gb': 4,
        'net': 'none',
        'measured': true,
        'cpu_pct': 42.5,
        'mem_gb': 1.5,
      });
      expect(live.measured, isTrue);
      expect(live.cpuPct, 42.5);
      expect(live.memGb, 1.5);
    });

    test('协议版本不一致时拒绝快照', () {
      expect(
        () => MeshSnapshot.fromJson({'protocol_version': 99, 'nodes': []}),
        throwsA(isA<FormatException>()),
      );
    });

    test('未知事件类型被忽略（向前兼容）', () {
      expect(CoreEvent.fromJson({'type': 'from_the_future'}), isNull);
    });

    test('命令结果解码', () {
      final r = CmdResult.fromJson({
        'ok': false,
        'error': {'code': 'unsafe_location', 'message': 'no'},
        'data': {'ok': false},
      });
      expect(r.ok, isFalse);
      expect(r.errorCode, 'unsafe_location');
      expect(r.data, {'ok': false});
    });
  });
}

class _ThrowingCore extends FakeCore {
  _ThrowingCore(super.snap);
  @override
  Future<CmdResult> dispatch(Command command) =>
      Future.error(StateError('boom'));
}
