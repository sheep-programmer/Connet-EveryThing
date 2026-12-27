import 'dart:async';

import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/core_repository.dart';
import 'package:cet_app/core/protocol.dart';
import 'package:cet_app/data/cluster_models.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/data/models.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/design/widgets/term.dart';
import 'package:cet_app/features/cluster/model_picker.dart';
import 'package:cet_app/features/compute/compute_page.dart';
import 'package:cet_app/shell/nav.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 演示核心那种「什么都答 unsupported」的后端：集群接口一问三不知。
class _NoClusterCore implements JsonCore {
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
  List<CoreConnection> get connections => const [];
  @override
  Stream<CoreEvent> get events => controller.stream;
  @override
  Future<MeshSnapshot> snapshot() async => MeshSnapshot(
    sharingEnabled: true,
    nodes: [
      MeshNode(
        id: 'a',
        name: 'a',
        os: OsKind.linux,
        osVersion: 'x',
        kind: DeviceKind.server,
        online: true,
        isSelf: true,
        path: PathInfo(kind: PathKind.direct),
        hardware: 'hw',
      ),
    ],
    jobs: const [],
    approvals: const [],
    events: const [],
    endpoints: const [],
  );
  @override
  Future<CmdResult> query(Map<String, Object?> query) async {
    if (query['type'] == 'metrics') return const CmdResult(ok: true, data: []);
    return const CmdResult(
      ok: false,
      errorCode: 'unsupported',
      errorMessage: '此核心不支持后端查询',
    );
  }

  @override
  Future<CmdResult> dispatch(Command command) => dispatchJson(command.toJson());
  @override
  Future<CmdResult> dispatchJson(Map<String, Object?> command) async =>
      const CmdResult(
        ok: false,
        errorCode: 'unsupported',
        errorMessage: '此核心不支持真实操作',
      );
  @override
  void pump() {}
  @override
  Future<void> dispose() async => controller.close();
}

Widget _wrap(Widget child, {NavController? nav}) => CetScope(
  repo: MockMeshRepository(autoTick: false),
  settings: AppSettings(),
  child: NavScope(
    controller: nav ?? NavController(),
    child: MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(body: child),
    ),
  ),
);

Future<void> _pumpShares(
  WidgetTester tester, {
  String path = '/shares/cluster',
}) async {
  tester.view.physicalSize = const Size(1400, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final repo = MockMeshRepository(autoTick: false);
  addTearDown(repo.dispose);
  final nav = NavController(initial: path);
  await tester.pumpWidget(
    CetScope(
      repo: repo,
      settings: AppSettings(),
      child: NavScope(
        controller: nav,
        child: MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: const ComputePage(),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  test('cluster_tab_appears_between_inference_and_grants', () {
    expect(SharesTab.values.map((tab) => tab.segment).toList(), [
      'pods',
      'jobs',
      'inference',
      'cluster',
      'grants',
    ]);
    expect(SharesTab.values.map((tab) => tab.label).toList(), [
      'Pod',
      '任务',
      '推理',
      '集群',
      '授权',
    ]);
    final nav = NavController(initial: '/shares/cluster');
    expect(nav.dest, Dest.compute);
    expect(nav.sharesTab, SharesTab.cluster);
    expect(nav.path, '/shares/cluster');
  });

  testWidgets('cluster_page_lists_devices_with_reasons', (tester) async {
    await _pumpShares(tester);

    expect(find.text('集群'), findsWidgets);
    expect(find.text('自动推荐'), findsOneWidget);
    expect(find.textContaining('Mac mini'), findsOneWidget);
    expect(find.text('节点离线'), findsOneWidget);
    expect(find.textContaining('可借出'), findsWidgets);
    expect(find.textContaining('直连'), findsWidgets);
    expect(find.text('演示'), findsOneWidget);
  });

  testWidgets('auto_recommend_clears_manual_selection', (tester) async {
    await _pumpShares(tester);

    expect(find.textContaining('自动选择'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('cluster-device-air:cpu')));
    await tester.pumpAndSettle();
    expect(find.textContaining('已选 1'), findsOneWidget);
    expect(find.textContaining('自动选择'), findsNothing);

    await tester.tap(find.text('自动推荐'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已选'), findsNothing);
    expect(find.textContaining('自动选择'), findsOneWidget);
  });

  testWidgets('model_picker_lists_local_models_and_empty_state', (
    tester,
  ) async {
    var changed = <String>[];
    await tester.pumpWidget(
      _wrap(
        ModelPicker(models: const [], selectedId: null, onChanged: changed.add),
      ),
    );
    expect(find.text('还没有可用模型'), findsOneWidget);
    expect(find.text('导入模型'), findsOneWidget);

    const models = [
      ClusterModelSummary(
        id: 'qwen3-4b',
        name: 'Qwen3 4B',
        layers: 28,
        quant: 'q4_k_m',
        bytes: 2600000000,
      ),
      ClusterModelSummary(
        id: 'llama-3.2-1b',
        name: 'Llama 3.2 1B',
        layers: 16,
        bytes: 1320000000,
      ),
    ];
    await tester.pumpWidget(
      _wrap(
        ModelPicker(
          models: models,
          selectedId: 'qwen3-4b',
          onChanged: changed.add,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Qwen3 4B'), findsOneWidget);
    expect(find.textContaining('q4_k_m'), findsOneWidget);
    expect(find.textContaining('28 层'), findsOneWidget);
    expect(find.textContaining('2.6 GB'), findsOneWidget);
    expect(find.text('Llama 3.2 1B'), findsOneWidget);

    await tester.tap(find.text('Llama 3.2 1B'));
    await tester.pumpAndSettle();
    expect(changed, ['llama-3.2-1b']);
  });

  testWidgets('unsupported core says so instead of showing a backend error', (
    tester,
  ) async {
    // 演示核心没有 cluster_devices，回的是 unsupported。那句话是后端诊断，
    // 不是用户操作失败：页面该说「此核心不支持集群」，也不该给一个点了
    // 还是同样结果的「重试」按钮。
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final core = _NoClusterCore();
    final repo = await CoreRepository.open(core);
    addTearDown(repo.dispose);
    await tester.pumpWidget(
      CetApp(
        repo: repo,
        initialPath: '/shares/cluster',
        platformOverride: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('此核心不支持集群'), findsOneWidget);
    expect(find.textContaining('此核心不支持后端查询'), findsNothing);
    expect(find.text('读取集群失败'), findsNothing);
    expect(
      find.byWidgetPredicate((w) => w is TermAction && w.label == '重试'),
      findsNothing,
    );
  });

  testWidgets(
    'device detail drops the join action when the core has no cluster',
    (tester) async {
      // 设备详情里的「加入集群」也是同一件事：核心没有集群接口，这个入口
      // 点进去只会得到「不支持」，不如收掉，只留一句说明。
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final core = _NoClusterCore();
      final repo = await CoreRepository.open(core);
      addTearDown(repo.dispose);
      await tester.pumpWidget(
        CetApp(
          repo: repo,
          initialPath: '/nodes/a',
          platformOverride: TargetPlatform.macOS,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('此核心不支持后端查询'), findsNothing);
      expect(find.text('当前核心不支持集群，无法借出这台设备的算力。'), findsOneWidget);
      expect(
        find.byWidgetPredicate((w) => w is TermAction && w.label == '加入集群'),
        findsNothing,
      );
    },
  );
}
