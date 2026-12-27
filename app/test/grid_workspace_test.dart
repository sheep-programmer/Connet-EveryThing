import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/design/widgets/mesh_orbit.dart';
import 'package:cet_app/design/widgets/link_line.dart';
import 'package:cet_app/design/widgets/term.dart';
import 'package:cet_app/features/devices/device_detail.dart';
import 'package:cet_app/features/overview/mesh_topology_page.dart';
import 'package:cet_app/shell/nav.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Finder key(String id) => find.byKey(ValueKey(id));

Future<MockMeshRepository> boot(
  WidgetTester tester, {
  double width = 1360,
  double height = 840,
  double scale = 1,
  String path = '/',
}) async {
  tester.view.physicalSize = Size(width, height);
  tester.view.devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  addTearDown(tester.view.reset);
  final repo = MockMeshRepository(autoTick: false);
  final settings = AppSettings()..setReduceMotion(true);
  addTearDown(settings.dispose);
  addTearDown(repo.dispose);
  await tester.pumpWidget(
    CetApp(
      repo: repo,
      platformOverride: width < 600
          ? TargetPlatform.android
          : TargetPlatform.macOS,
      settings: settings,
      initialPath: path,
    ),
  );
  await tester.pump(const Duration(milliseconds: 400));
  return repo;
}

Future<void> tap(WidgetTester tester, Finder target) async {
  await tester.tap(target);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 450));
}

void main() {
  testWidgets('悬浮导航在设备区下方，精简模式保留可用入口', (tester) async {
    await boot(tester);
    final menu = tester.getRect(key('explorer'));
    expect(menu.center.dx, closeTo(680, 1));
    expect(
      menu.top,
      greaterThan(tester.getRect(key('vault-node-mini')).bottom),
    );
    await tap(tester, key('toggle-explorer'));
    expect(tester.getSize(key('explorer')).width, lessThan(menu.width));
    await tap(tester, key('menu-cluster'));
    expect(
      NavScope.of(tester.element(key('shell-home'))).path,
      '/shares/cluster',
    );
  });

  testWidgets('轨道只展示在线设备，选中后跟随节点状态刷新', (tester) async {
    final repo = await boot(tester);
    expect(find.byType(MeshOrbit), findsOneWidget);
    expect(key('orbit-node-mini'), findsNothing);
    await tap(tester, key('orbit-node-desk'));
    expect(
      tester.widget<DeviceActions>(find.byType(DeviceActions)).node.id,
      'desk',
    );
    expect(find.text('远程桌面'), findsOneWidget);
    repo.nodeById('desk')!.online = false;
    repo.tick();
    await tester.pump();
    expect(key('orbit-node-desk'), findsNothing);
    expect(key('vault-node-desk'), findsOneWidget);
    expect(find.byType(DeviceActions), findsNothing);
    expect(find.text('远程桌面'), findsNothing);
  });

  testWidgets('搜索输入的短码带入配对窗口，等待用户确认', (tester) async {
    await boot(tester);
    await tester.enterText(key('vault-search'), 'ABCD-EFGH');
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final field = tester.widget<TextField>(key('join-code'));
    expect(field.controller!.text, 'ABCD-EFGH');
    expect(key('join-result'), findsNothing);
  });

  testWidgets('窄屏点击球面能进入全屏拓扑并退出', (tester) async {
    await boot(tester, width: 390);
    await tap(tester, find.byType(MeshOrbit));
    expect(find.byType(MeshTopologyPage), findsOneWidget);
    await tap(tester, find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(find.byType(MeshTopologyPage), findsNothing);
  });

  testWidgets('搜索与网格筛选可清空，离线设备能进入详情', (tester) async {
    await boot(tester, width: 390);
    await tester.enterText(key('vault-search'), 'mini');
    await tester.pump();
    expect(key('vault-node-mini'), findsOneWidget);
    expect(key('vault-node-desk'), findsNothing);
    await tap(tester, find.byTooltip('清除搜索'));
    expect(key('vault-node-desk'), findsOneWidget);
    await tap(
      tester,
      find.byWidgetPredicate((w) => w is TermChip && w.label == '离线'),
    );
    await tap(tester, key('vault-node-mini'));
    expect(NavScope.of(tester.element(key('shell-home'))).path, '/nodes/mini');
  });

  testWidgets('设备清单、网格和拓扑沿用同一个查询和筛选条件', (tester) async {
    await boot(tester, path: '/nodes');
    await tester.enterText(key('vault-search'), 'desk');
    await tester.pump();
    await tap(tester, find.text('拓扑'));
    expect(
      tester.widget<MeshTopology>(find.byType(MeshTopology)).nodes.single.id,
      'desk',
    );
    await tap(tester, find.text('网格'));
    expect(key('vault-node-desk'), findsOneWidget);
    expect(key('vault-node-air'), findsNothing);
    await tap(tester, find.text('列表'));
    expect(key('vault-node-desk'), findsOneWidget);
    expect(key('vault-node-air'), findsNothing);
  });

  testWidgets('大仓分享舱入口直接打开临时 Pod 表单', (tester) async {
    await boot(tester);
    await tap(tester, key('vault-open-capsule'));
    expect(find.text('新建一次性分享舱'), findsOneWidget);
  });

  for (final width in [320.0, 600.0, 900.0, 1080.0, 1440.0]) {
    testWidgets('宽度 $width 以较大字号使用搜索、列表和多选', (tester) async {
      await boot(tester, width: width, scale: width == 320 ? 2 : 1.4);
      await tester.enterText(key('vault-search'), 'desk');
      await tester.pump();
      await tap(tester, find.byTooltip('列表视图'));
      await tap(tester, key('vault-multi-toggle'));
      await tester.ensureVisible(key('vault-node-desk'));
      await tester.pump();
      await tap(tester, key('vault-node-desk'));
      expect(find.text('已选择 1 个设备节点'), findsOneWidget);
    });
  }
}
