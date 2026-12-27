import 'dart:async';

import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/core_repository.dart';
import 'package:cet_app/core/protocol.dart';
import 'package:cet_app/core/remote_core.dart';
import 'package:cet_app/data/models.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/design/widgets/connection_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Live core that reports one offline peer and can retry on demand.
class _RetryCore implements JsonCore, ConnectionRetrier {
  _RetryCore({this.retryable = true});
  final bool retryable;
  int retries = 0;
  List<String> offline = ['Peer'];
  final controller = StreamController<CoreEvent>.broadcast(sync: true);

  @override
  bool get canRetryConnections => retryable;

  @override
  Future<List<String>> retryConnections() async {
    retries++;
    return offline;
  }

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
  List<CoreConnection> get connections => [
    CoreConnection(
      nodeId: 'peer',
      label: 'Peer',
      transport: 'quic',
      role: 'owner',
      online: false,
      error: '连接失败',
      latency: const Duration(milliseconds: 42),
      failures: 2,
      nextRetry: const Duration(seconds: 9),
    ),
  ];
  @override
  Stream<CoreEvent> get events => controller.stream;
  @override
  Future<MeshSnapshot> snapshot() async => MeshSnapshot(
    sharingEnabled: true,
    nodes: [
      MeshNode(
        id: 'host-a',
        name: 'Owner host',
        os: OsKind.linux,
        osVersion: 'Linux',
        kind: DeviceKind.server,
        online: true,
        path: PathInfo(kind: PathKind.direct),
        hardware: 'test host',
        cpu: 0,
        mem: 0,
        isSelf: true,
      ),
    ],
    jobs: [],
    approvals: [],
    events: [],
    endpoints: [],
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

Future<CoreRepository> _open(_RetryCore core) async {
  final repo = await CoreRepository.open(core);
  addTearDown(repo.dispose);
  return repo;
}

Widget _wrap(CoreRepository repo) => CetScope(
  repo: repo,
  settings: AppSettings(),
  child: MaterialApp(
    theme: buildTheme(Brightness.dark),
    home: Scaffold(body: ConnectionPanel(repo: repo)),
  ),
);

void main() {
  testWidgets('连接面板可以立即重连并报告仍离线的节点', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final core = _RetryCore();
    final repo = await _open(core);
    await tester.pumpWidget(_wrap(repo));
    await tester.pumpAndSettle();

    expect(find.text('OFFLINE'), findsOneWidget);
    await tester.tap(find.text('重连'));
    await tester.pumpAndSettle();

    expect(core.retries, 1);
    expect(find.text('仍有 1 个节点离线：Peer'), findsOneWidget);
    expect(find.text('上次往返 42 ms'), findsOneWidget);
    expect(find.text('连续失败 2 次'), findsOneWidget);
    expect(find.textContaining('后自动重试'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('OFFLINE'), findsOneWidget);
  });

  testWidgets('后端不支持按需重连时不显示按钮', (tester) async {
    final core = _RetryCore(retryable: false);
    final repo = await _open(core);
    await tester.pumpWidget(_wrap(repo));
    await tester.pumpAndSettle();

    expect(find.text('OFFLINE'), findsOneWidget);
    expect(find.text('重连'), findsNothing);
  });

  testWidgets('手机宽度下连接面板不横向溢出', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final core = _RetryCore();
    final repo = await _open(core);
    await tester.pumpWidget(_wrap(repo));
    await tester.pumpAndSettle();

    expect(find.text('OFFLINE'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
