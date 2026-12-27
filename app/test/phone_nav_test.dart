import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/shell/nav.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Future<MockMeshRepository> bootPhone(
  WidgetTester tester, {
  String path = '/',
}) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final repo = MockMeshRepository(autoTick: false);
  addTearDown(repo.dispose);
  await tester.pumpWidget(
    CetApp(repo: repo, platformOverride: TargetPlatform.iOS, initialPath: path),
  );
  await tester.pump(const Duration(milliseconds: 400));
  return repo;
}

String pathOf(WidgetTester tester) =>
    (tester.element(find.byType(NavScope)).widget as NavScope).notifier!.path;

void main() {
  testWidgets(
    'on a phone a bottom bar holds the main pages, with settings last',
    (tester) async {
      await bootPhone(tester);
      final bar = tester.widget<NavigationBar>(find.byType(NavigationBar));
      final labels = [
        for (final d in bar.destinations) (d as NavigationDestination).label,
      ];
      expect(labels, ['大仓', '设备', '共享算力', '审计', '设置']);
    },
  );

  testWidgets('tapping a tab in the bottom bar opens its page', (tester) async {
    await bootPhone(tester);
    await tester.tap(
      find.descendant(
        of: find.byType(NavigationBar),
        matching: find.text('设备'),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(pathOf(tester), '/nodes');
    expect(find.byType(NavigationBar), findsOneWidget);
  });

  testWidgets('the full-screen terminal on a phone has no bottom bar', (
    tester,
  ) async {
    await bootPhone(tester, path: '/terminal');
    expect(find.byType(NavigationBar), findsNothing);
  });

  testWidgets('the phone dashboard lists only the entries the bar leaves out', (
    tester,
  ) async {
    await bootPhone(tester);
    expect(find.byKey(const ValueKey('menu-terminal')), findsOneWidget);
    expect(find.byKey(const ValueKey('menu-overview')), findsOneWidget);
    expect(find.byKey(const ValueKey('menu-devices')), findsNothing);
  });

  testWidgets('phone quick entries expose and perform their tap actions', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await bootPhone(tester);

    expect(
      tester.getSemantics(find.byKey(const ValueKey('menu-terminal'))),
      matchesSemantics(
        label: '终端，进入设备的 shell',
        isButton: true,
        hasTapAction: true,
      ),
    );
    tester.semantics.tap(find.semantics.byLabel('终端，进入设备的 shell'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(pathOf(tester), '/terminal');
    semantics.dispose();
  });

  testWidgets('phone system back returns from a quick entry to the dashboard', (
    tester,
  ) async {
    await bootPhone(tester);
    await tester.tap(find.byKey(const ValueKey('menu-terminal')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(pathOf(tester), '/terminal');

    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(milliseconds: 400));

    expect(pathOf(tester), '/');
    expect(find.byKey(const ValueKey('menu-terminal')), findsOneWidget);
  });

  testWidgets('phone header controls expose their tap actions', (tester) async {
    final semantics = tester.ensureSemantics();
    await bootPhone(tester, path: '/overview');

    for (final label in ['返回主菜单', '2 项待审批']) {
      final option = find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.label == label,
      );
      expect(option, findsOneWidget);
      expect(
        tester.getSemantics(option),
        matchesSemantics(
          label: label,
          isButton: true,
          hasEnabledState: label == '返回主菜单',
          isEnabled: label == '返回主菜单',
          hasTapAction: true,
        ),
      );
    }
    semantics.dispose();
  });
}
