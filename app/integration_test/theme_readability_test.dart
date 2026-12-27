import 'dart:io';
import 'dart:ui' as ui;

import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/design/tokens.dart';
import 'package:cet_app/shell/nav.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('切换日间主题时保留工作区并同步绘制设备卡片', (tester) async {
    const output = String.fromEnvironment('CET_TEST_CAPTURES');
    final repo = MockMeshRepository(autoTick: false);
    final settings = AppSettings()..setThemeMode(ThemeMode.dark);
    final key = GlobalKey();
    addTearDown(settings.dispose);
    addTearDown(repo.dispose);
    await tester.pumpWidget(
      RepaintBoundary(
        key: key,
        child: CetApp(repo: repo, settings: settings),
      ),
    );
    Future<void> settle() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 550));
      await tester.pump();
    }

    Future<void> capture(String name) async {
      if (output.isEmpty) return;
      final surface =
          key.currentContext!.findRenderObject() as RenderRepaintBoundary;
      final image = await surface.toImage(pixelRatio: 1.4);
      try {
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        await File('$output/$name.png')
            .writeAsBytes(bytes!.buffer.asUint8List());
      } finally {
        image.dispose();
      }
    }

    await settle();
    final nav =
        (tester.element(find.byType(NavScope)).widget as NavScope).notifier!;
    final card = find.byKey(const ValueKey('vault-node-desk'));
    final previous = tester.element(card);
    void checkCard(Color expected) {
      expect(tester.element(card), same(previous));
      final fills = tester
          .widgetList<DecoratedBox>(
            find.descendant(of: card, matching: find.byType(DecoratedBox)),
          )
          .map((box) => box.decoration)
          .whereType<BoxDecoration>()
          .where(
            (d) =>
                d.border != null && d.color != null && d.borderRadius != null,
          );
      expect(fills.first.color!.toARGB32(), expected.toARGB32());
    }

    checkCard(CetPalette.dark.surfaceRaised);
    settings.setThemeMode(ThemeMode.light);
    await tester.pump();
    checkCard(CetPalette.light.surfaceRaised);
    await capture('first-light');
    await settle();
    checkCard(CetPalette.light.surfaceRaised);
    await capture('mac-day');
    settings.setThemeMode(ThemeMode.dark);
    await tester.pump();
    checkCard(CetPalette.dark.surfaceRaised);
    await settle();
    await capture('night');
    nav.push('/nodes');
    await settle();
    await capture('device-list');
    final search = find.byKey(const ValueKey('vault-search'));
    await tester.enterText(search, 'desk');
    await settle();
    expect(find.byKey(const ValueKey('vault-node-air')), findsNothing);
    final result = tester.element(card);
    settings.setThemeMode(ThemeMode.light);
    await tester.pump();
    expect(tester.element(card), same(result));
    expect(find.byKey(const ValueKey('vault-node-air')), findsNothing);
    await tester.enterText(search, '');
    await settle();
    for (final (name, path) in [
      ('compute', '/shares/pods'),
      ('grants', '/shares/grants'),
      ('audit', '/audit'),
      ('settings', '/settings'),
      ('connections', '/terminal'),
    ]) {
      nav.push(path);
      await settle();
      await capture(name);
      expect(tester.takeException(), isNull);
    }
    await tester.tap(find.byKey(const ValueKey('terminal-card-desk')));
    await settle();
    final tab = find.byKey(const ValueKey('terminal-tab-0'));
    final openTab = tester.element(tab);
    await capture('terminal');
    settings.setThemeMode(ThemeMode.dark);
    await settle();
    expect(tester.element(tab), same(openTab));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !Platform.isMacOS);
}
