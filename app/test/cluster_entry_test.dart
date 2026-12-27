import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/core/cluster_operations.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/features/command_palette.dart';
import 'package:cet_app/shell/nav.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Future<(MockMeshRepository, NavController)> _app(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final repo = MockMeshRepository(autoTick: false);
  addTearDown(repo.dispose);
  await tester.pumpWidget(
    CetApp(
      repo: repo,
      settings: AppSettings()..setThemeMode(ThemeMode.dark),
      platformOverride: TargetPlatform.macOS,
    ),
  );
  await tester.pump(const Duration(milliseconds: 400));
  final nav =
      (tester.element(find.byType(NavScope)).widget as NavScope).notifier!;
  return (repo, nav);
}

void main() {
  testWidgets('device_detail_links_into_cluster_with_the_device_preselected', (
    tester,
  ) async {
    final (_, nav) = await _app(tester);

    nav.push('/nodes/desk');
    await tester.pump(const Duration(milliseconds: 400));

    final join = find.text('加入集群');
    expect(join, findsOneWidget);
    await tester.ensureVisible(join);
    await tester.tap(join);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 300));

    expect(nav.dest, Dest.compute);
    expect(nav.sharesTab, SharesTab.cluster);
    expect(nav.query['device'], 'desk');
    expect(find.textContaining('已选 2 台设备'), findsOneWidget);
  });

  testWidgets('overview_shows_a_cluster_card_only_when_serving', (
    tester,
  ) async {
    final (repo, nav) = await _app(tester);

    nav.go(Dest.devices);
    await tester.pump(const Duration(milliseconds: 300));
    nav.go(Dest.overview);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('集群运行'), findsNothing);

    final cluster = repo.cluster;
    final models = await cluster.models();
    final planId = await cluster.plan(
      modelId: models.first.id,
      sensitivity: 'private',
    );
    final started = await cluster.start(planId!);
    await repo.approve(started.approvalId!);

    nav.go(Dest.devices);
    await tester.pump(const Duration(milliseconds: 300));
    nav.go(Dest.overview);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('集群运行'), findsOneWidget);
    expect(find.textContaining(models.first.id), findsWidgets);
    expect(find.textContaining('22.5 token/s'), findsOneWidget);
    expect(find.text('停止'), findsOneWidget);
  });

  testWidgets('cluster_routes_are_in_the_command_palette', (tester) async {
    final (_, nav) = await _app(tester);

    showCommandPalette(tester.element(find.byType(NavScope)), nav);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField), '集群');
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.text('共享算力 · 集群'), findsOneWidget);
    expect(find.textContaining('/shares/cluster'), findsWidgets);
  });
}
