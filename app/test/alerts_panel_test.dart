import 'dart:async';

import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/core_repository.dart';
import 'package:cet_app/core/protocol.dart';
import 'package:cet_app/data/models.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/design/widgets/term.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _AlertCore implements JsonCore {
  String role = 'owner';
  final commands = <Map<String, Object?>>[];
  final queries = <Map<String, Object?>>[];
  Map<String, Object?> alertView = {
    'rules': [
      {
        'id': 'host-memory',
        'name': '内存吃紧',
        'metric': 'node_mem_pct',
        'threshold': 90,
        'for_s': 300,
        'cooldown_s': 600,
        'enabled': true,
      },
    ],
    'fired': [
      {
        'seq': 7,
        'at_ms': DateTime.utc(2026, 11, 2, 3, 4).millisecondsSinceEpoch,
        'rule_id': 'host-memory',
        'name': '内存吃紧',
        'metric': 'node_mem_pct',
        'target': 'host-a',
        'value': 93.5,
        'threshold': 90,
      },
    ],
  };
  CmdResult? queryFailure;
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
  CoreAccess accessFor(String nodeId) => CoreAccess(role);
  @override
  List<CoreConnection> get connections => [];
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
        isSelf: true,
      ),
    ],
    jobs: [],
    approvals: [],
    events: [],
    endpoints: [],
  );
  @override
  Future<CmdResult> query(Map<String, Object?> query) async {
    // 启动时仓库会预取历史曲线；告警测试不关心它。
    if (query['type'] == 'metrics') {
      return const CmdResult(ok: true, data: []);
    }
    queries.add(Map.of(query));
    if (queryFailure case final failure?) return failure;
    if (query['type'] == 'alert_list') {
      return CmdResult(ok: true, data: alertView);
    }
    return const CmdResult(ok: true, data: {});
  }

  @override
  Future<CmdResult> dispatch(Command command) => dispatchJson(command.toJson());
  @override
  Future<CmdResult> dispatchJson(Map<String, Object?> command) async {
    commands.add(Map.of(command));
    if (command['type'] == 'alert_remove') {
      alertView = {
        ...alertView,
        'rules': [
          for (final rule in (alertView['rules'] as List))
            if ((rule as Map)['id'] != command['id']) rule,
        ],
      };
    }
    if (command['type'] == 'alert_set') {
      final rule = Map<String, Object?>.from(command['rule'] as Map);
      final rules = [
        for (final existing in (alertView['rules'] as List))
          if ((existing as Map)['id'] != rule['id']) existing,
        rule,
      ];
      alertView = {...alertView, 'rules': rules};
    }
    return CmdResult.success;
  }

  @override
  void pump() {}
  @override
  Future<void> dispose() => controller.close();
}

Future<CoreRepository> _repo(_AlertCore core) async {
  final repo = await CoreRepository.open(core);
  addTearDown(repo.dispose);
  return repo;
}

Finder _action(String label) => find.byWidgetPredicate(
  (widget) => widget is TermAction && widget.label == label,
);

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pump(const Duration(milliseconds: 200));
  await tester.pump(const Duration(milliseconds: 200));
}

Future<void> _page(WidgetTester tester, CoreRepository repo) async {
  await tester.pumpWidget(
    CetApp(
      repo: repo,
      initialPath: '/audit',
      platformOverride: TargetPlatform.macOS,
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('activity page shows rules and recent firings for the owner', (
    tester,
  ) async {
    final core = _AlertCore();
    await _page(tester, await _repo(core));
    expect(find.text('告警规则'), findsOneWidget);
    expect(find.text('内存吃紧'), findsOneWidget);
    expect(find.textContaining('节点内存 > 90%'), findsOneWidget);
    expect(find.textContaining('93.5% > 90%'), findsOneWidget);
    expect(find.text('添加规则'), findsOneWidget);
    expect(_action('编辑'), findsOneWidget);
    expect(_action('删除'), findsOneWidget);
    expect(core.queries.where((q) => q['type'] == 'alert_list'), isNotEmpty);
  });

  testWidgets('viewer sees rules but no editing actions', (tester) async {
    final core = _AlertCore()..role = 'viewer';
    await _page(tester, await _repo(core));
    expect(find.text('内存吃紧'), findsOneWidget);
    expect(find.text('添加规则'), findsNothing);
    expect(_action('编辑'), findsNothing);
    expect(_action('删除'), findsNothing);
  });

  testWidgets('demo repository shows no alert panel at all', (tester) async {
    final repo = MockMeshRepository(autoTick: false);
    addTearDown(repo.dispose);
    await tester.pumpWidget(
      CetApp(
        repo: repo,
        platformOverride: TargetPlatform.macOS,
        initialPath: '/audit',
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('告警规则'), findsNothing);
    expect(find.text('内存吃紧'), findsNothing);
  });

  testWidgets('removing a rule confirms and sends alert_remove', (
    tester,
  ) async {
    final core = _AlertCore();
    final repo = await _repo(core);
    await _page(tester, repo);
    await _tap(tester, _action('删除'));
    expect(find.text('删除告警规则？'), findsOneWidget);
    await _tap(tester, find.widgetWithText(TextButton, '删除').last);
    expect(core.commands.where((c) => c['type'] == 'alert_remove'), isNotEmpty);
    expect(find.text('内存吃紧'), findsNothing);
  });

  testWidgets('the dialog validates id, name and threshold', (tester) async {
    final core = _AlertCore();
    final repo = await _repo(core);
    await _page(tester, repo);
    await _tap(tester, find.text('添加规则'));

    Future<void> save() async {
      await _tap(tester, find.byKey(const ValueKey('alert-save')));
    }

    await save();
    expect(find.textContaining('ID 只能包含'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('alert-id')), 'mem-high');
    await save();
    expect(find.textContaining('名称不能为空'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('alert-name')), '内存告警');
    await tester.enterText(
      find.byKey(const ValueKey('alert-threshold')),
      'abc',
    );
    await save();
    expect(find.textContaining('阈值必须是'), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('alert-threshold')), '85');
    await save();
    expect(core.commands.where((c) => c['type'] == 'alert_set'), isNotEmpty);
    final sent =
        core.commands.firstWhere((c) => c['type'] == 'alert_set')['rule']
            as Map;
    expect(sent['id'], 'mem-high');
    expect(sent['name'], '内存告警');
    expect(sent['metric'], 'node_mem_pct');
    expect(sent['threshold'], 85);
    // 保存后面板重新读取，新规则出现在列表里。
    expect(find.text('内存告警'), findsOneWidget);
  });

  testWidgets('dialog can switch metric to pod memory in GB', (tester) async {
    final core = _AlertCore();
    final repo = await _repo(core);
    await _page(tester, repo);
    await tester.tap(find.text('添加规则'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('alert-metric-pod_mem_gb')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('alert-id')), 'pod-mem');
    await tester.enterText(find.byKey(const ValueKey('alert-name')), 'Pod 内存');
    await tester.enterText(
      find.byKey(const ValueKey('alert-threshold')),
      '3.5',
    );
    await tester.tap(find.byKey(const ValueKey('alert-save')));
    await tester.pumpAndSettle();
    final sent =
        core.commands.firstWhere((c) => c['type'] == 'alert_set')['rule']
            as Map;
    expect(sent['metric'], 'pod_mem_gb');
    expect(sent['threshold'], 3.5);
  });

  testWidgets('query failure shows an inline error, not a crash', (
    tester,
  ) async {
    final core = _AlertCore()
      ..queryFailure = const CmdResult(
        ok: false,
        errorCode: 'forbidden',
        errorMessage: '无权读取',
      );
    await _page(tester, await _repo(core));
    expect(find.textContaining('无权读取'), findsOneWidget);
    expect(find.text('内存吃紧'), findsNothing);
  });

  testWidgets(
    'unsupported backend hides the panel instead of showing an error',
    (tester) async {
      // Rust 演示核心没有 alert_list，回的是 unsupported。那是一句后端诊断，
      // 不该出现在页面上；这种情况和演示仓库一样，整块不画。
      final core = _AlertCore()
        ..queryFailure = const CmdResult(
          ok: false,
          errorCode: 'unsupported',
          errorMessage: '此核心不支持后端查询',
        );
      await _page(tester, await _repo(core));
      expect(find.text('告警规则'), findsNothing);
      expect(find.textContaining('此核心不支持后端查询'), findsNothing);
    },
  );

  testWidgets('a fired alert event surfaces in the overview attention panel', (
    tester,
  ) async {
    final core = _AlertCore();
    final repo = await _repo(core);
    core.controller.add(
      SnapshotEvent(
        MeshSnapshot(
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
              isSelf: true,
            ),
          ],
          jobs: [],
          approvals: [],
          events: [
            ActivityEvent(
              time: DateTime.now().subtract(const Duration(minutes: 2)),
              kind: EventKind.alert,
              title: '内存吃紧',
              subtitle: 'host-a 93.5% > 90%',
              severity: Severity.warning,
            ),
          ],
          endpoints: [],
        ),
      ),
    );
    tester.view.physicalSize = const Size(1440, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      CetApp(
        repo: repo,
        initialPath: '/overview',
        platformOverride: TargetPlatform.macOS,
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('有 1 件事需要处理'), findsOneWidget);
    expect(find.textContaining('host-a 93.5% > 90%'), findsOneWidget);
  });
}
