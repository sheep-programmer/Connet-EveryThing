import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/shell/nav.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('只有本机、空数据时各页面不报错', (tester) async {
    tester.view.physicalSize = const Size(1440, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final repo = MockMeshRepository(autoTick: false);
    addTearDown(repo.dispose);
    repo.nodes.removeWhere((n) => !n.isSelf);
    for (final n in repo.nodes) {
      n.pods.clear();
    }
    repo.jobs.clear();
    repo.approvals.clear();
    repo.events.clear();
    repo.endpoints.clear();

    await tester.pumpWidget(
      CetApp(
        repo: repo,
        platformOverride: TargetPlatform.macOS,
        initialPath: '/',
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));

    final nav = NavScope.of(tester.element(find.byType(Scaffold).first));
    for (final dest in Dest.values) {
      nav.go(dest);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        tester.takeException(),
        isNull,
        reason: '页面 ${dest.name} 在最小数据下报错',
      );
    }

    // 本机设备详情也应能在空数据下打开。
    nav.go(Dest.devices);
    await tester.pump(const Duration(milliseconds: 400));
    nav.selectNode(repo.nodes.first.id);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.takeException(), isNull, reason: '设备详情在最小数据下报错');
  });
}
