import 'dart:async';

import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/core_repository.dart';
import 'package:cet_app/core/protocol.dart';
import 'package:cet_app/data/models.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/features/devices/device_detail.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Live core whose nodes carry an unmeasured (self) and a direct peer path.
class _PathCore implements JsonCore {
  _PathCore({
    required this.selfPath,
    required this.peerPath,
    this.liveConnections = const [],
  });
  final Map<String, Object?> selfPath;
  final Map<String, Object?> peerPath;
  final List<CoreConnection> liveConnections;
  final controller = StreamController<CoreEvent>.broadcast(sync: true);

  @override
  CoreInfo get info => CoreInfo.fromJson({
    'mode': 'local',
    'name': 'test',
    'backend': 'rust',
    'protocol_version': 1,
    'abi_version': 1,
  });

  @override
  CoreAccess accessFor(String nodeId) => const CoreAccess('owner');

  @override
  @override
  List<CoreConnection> get connections => liveConnections;

  @override
  Stream<CoreEvent> get events => controller.stream;

  Map<String, Object?> _node(
    String id,
    String name,
    bool self,
    Map<String, Object?> path,
  ) => {
    'id': id,
    'name': name,
    'os': 'linux',
    'os_version': 'Linux',
    'kind': 'desktop',
    'online': true,
    'is_self': self,
    'path': path,
    'hardware': 'test host',
    'cpu': 0,
    'mem': 0,
    'can_be_controlled': false,
    'pods': const [],
  };

  @override
  Future<MeshSnapshot> snapshot() async => MeshSnapshot(
    sharingEnabled: true,
    nodes: [
      decodeNode(_node('self', '本机', true, selfPath)),
      decodeNode(_node('peer', 'Peer', false, peerPath)),
    ],
    jobs: const [],
    approvals: const [],
    events: const [],
    endpoints: const [],
  );

  @override
  Future<CmdResult> query(Map<String, Object?> query) async =>
      CmdResult.success;

  @override
  Future<CmdResult> dispatch(Command command) async => CmdResult.success;

  @override
  Future<CmdResult> dispatchJson(Map<String, Object?> command) async =>
      CmdResult.success;

  @override
  void pump() {}

  @override
  Future<void> dispose() => controller.close();
}

Future<(CoreRepository, MeshSnapshot)> _open(_PathCore core) async {
  final repo = await CoreRepository.open(core);
  addTearDown(repo.dispose);
  return (repo, await core.snapshot());
}

Widget _wrap(CoreRepository repo, MeshNode node) => CetScope(
  repo: repo,
  settings: AppSettings(),
  child: MaterialApp(
    theme: buildTheme(Brightness.dark),
    home: Scaffold(
      body: SingleChildScrollView(child: DeviceDetailView(node: node)),
    ),
  ),
);

void main() {
  testWidgets('本机节点没有对端链路时显示「未测量」而不是直连与 0% 丢包', (tester) async {
    tester.view.physicalSize = const Size(1200, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final core = _PathCore(
      selfPath: const {
        'kind': 'pending',
        'nat_self': 'unknown',
        'nat_peer': 'unknown',
        'why_not_direct': '本机节点没有可测量的对端链路',
      },
      peerPath: const {'kind': 'direct', 'rtt_ms': 12, 'loss_pct': 0.4},
    );
    final (repo, snap) = await _open(core);
    await tester.pumpWidget(_wrap(repo, snap.nodes.first));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));

    expect(find.text('未测量'), findsWidgets);
    expect(find.textContaining('0.0%'), findsNothing);
    expect(find.text('局域网直连'), findsNothing);
    expect(find.text('最佳路径'), findsNothing);
    expect(find.text('经中继'), findsNothing);
    expect(find.textContaining('本机节点没有可测量的对端链路'), findsWidgets);
  });

  testWidgets('真实直连链路仍然显示延迟与丢包读数', (tester) async {
    tester.view.physicalSize = const Size(1200, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final core = _PathCore(
      selfPath: const {'kind': 'pending'},
      peerPath: const {'kind': 'direct', 'rtt_ms': 12, 'loss_pct': 0.4},
    );
    final (repo, snap) = await _open(core);
    await tester.pumpWidget(_wrap(repo, snap.nodes.last));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));

    expect(find.text('12 ms'), findsOneWidget);
    expect(find.text('0.4%'), findsOneWidget);
    expect(find.text('最佳路径'), findsOneWidget);
  });

  testWidgets('设备详情显示该节点真实的客户端通道往返与恢复状态', (tester) async {
    tester.view.physicalSize = const Size(1200, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final core = _PathCore(
      selfPath: const {'kind': 'pending'},
      peerPath: const {'kind': 'direct', 'rtt_ms': 12, 'loss_pct': 0.4},
      liveConnections: const [
        CoreConnection(
          nodeId: 'peer',
          label: 'Peer',
          transport: 'quic',
          role: 'owner',
          online: true,
          latency: Duration(milliseconds: 37),
        ),
      ],
    );
    final (repo, snap) = await _open(core);
    await tester.pumpWidget(_wrap(repo, snap.nodes.last));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));

    expect(find.text('客户端通道在线 · 加密 QUIC'), findsOneWidget);
    expect(find.text('快照 37 ms'), findsOneWidget);
  });

  testWidgets('离线设备详情展示失败次数和自动重试时间', (tester) async {
    tester.view.physicalSize = const Size(1200, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final core = _PathCore(
      selfPath: const {'kind': 'pending'},
      peerPath: const {'kind': 'direct', 'rtt_ms': 12, 'loss_pct': 0.4},
      liveConnections: const [
        CoreConnection(
          nodeId: 'peer',
          label: 'Peer',
          transport: 'quic',
          role: 'owner',
          online: false,
          latency: Duration(milliseconds: 42),
          failures: 2,
          nextRetry: Duration(seconds: 9),
          error: '连接失败',
        ),
      ],
    );
    final (repo, snap) = await _open(core);
    await tester.pumpWidget(_wrap(repo, snap.nodes.last));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));

    expect(find.text('客户端通道离线 · 加密 QUIC'), findsOneWidget);
    expect(find.text('上次快照 42 ms'), findsOneWidget);
    expect(find.text('失败 2 次'), findsOneWidget);
    expect(find.text('9s 后重试'), findsOneWidget);
  });
}
