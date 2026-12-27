import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/design/widgets/topology_hero.dart';
import 'package:cet_app/features/overview/mesh_topology_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Future<MockMeshRepository> boot(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1440, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final repo = MockMeshRepository(autoTick: false);
  addTearDown(repo.dispose);
  await tester.pumpWidget(
    CetApp(
      repo: repo,
      platformOverride: TargetPlatform.macOS,
      initialPath: '/',
    ),
  );
  await tester.pump(const Duration(milliseconds: 400));
  return repo;
}

Future<void> openFull(WidgetTester tester) async {
  await tester.ensureVisible(find.text('全屏'));
  await tester.pump();
  await tester.tap(find.text('全屏'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 450));
}

void main() {
  testWidgets('菜单里的全屏入口打开全屏网格并可返回', (tester) async {
    await boot(tester);
    await openFull(tester);

    expect(find.text('网格拓扑'), findsOneWidget);
    expect(find.byType(MeshTopologyHero), findsWidgets);
    expect(find.textContaining('在线'), findsWidgets);
    expect(find.byType(InteractiveViewer), findsOneWidget);
    await tester.tap(find.byTooltip('放大'));
    await tester.pump();
    expect(find.text('130%'), findsOneWidget);
    await tester.tap(find.byTooltip('适应窗口'));
    await tester.pump();

    await tester.tap(find.byIcon(Icons.arrow_back_rounded));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('网格拓扑'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('全屏页点节点会关闭全屏并进入设备', (tester) async {
    final repo = await boot(tester);
    await openFull(tester);

    final node = repo.nodes.firstWhere((n) => !n.isSelf);
    final target = find.descendant(
      of: find.byType(MeshTopologyPage),
      matching: find.byKey(ValueKey('topo-node-${node.id}')),
    );
    expect(target, findsOneWidget);
    await tester.tap(target);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('网格拓扑'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('首页头部的网格全景入口打开全屏网格', (tester) async {
    await boot(tester);
    expect(find.text('网格全景'), findsOneWidget);
    await tester.tap(find.text('网格全景'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    expect(find.text('网格拓扑'), findsOneWidget);
    expect(find.byType(MeshTopologyPage), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('全屏网格无设备时显示空态', (tester) async {
    final repo = await boot(tester);
    repo.nodes.clear();
    repo.tick();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.text('网格全景'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    expect(find.text('暂无设备'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
