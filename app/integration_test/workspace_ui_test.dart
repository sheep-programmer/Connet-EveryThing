import 'dart:io';

import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/shell/nav.dart';
import 'package:cet_app/shell/pane_area.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// 通过两端的原生 Runner 验收相同的工作区，设备与终端采用可重复的演示数据。
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('从工作台进入设备、审计、设置及终端，再返回已有页面', (tester) async {
    final repo = MockMeshRepository(autoTick: false);
    addTearDown(repo.dispose);
    final settings = AppSettings()
      ..setAiEndpoint('http://127.0.0.1:9/v1')
      ..setAiModel('界面验收');
    addTearDown(settings.dispose);
    await tester.pumpWidget(CetApp(repo: repo, settings: settings));
    Future<void> paint() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
    }

    await paint();
    final phone = Platform.isAndroid;
    Finder key(String k) => find.byKey(ValueKey(k));
    for (final entry in {
      'devices': '设备',
      'compute': '共享算力',
      'activity': '审计',
      'settings': '设置',
    }.entries) {
      if (phone) {
        await tester.tap(
          find
              .descendant(
                of: key('bottom-nav'),
                matching: find.text(entry.value),
              )
              .first,
        );
      } else {
        final home = key('shell-home');
        final tile = key(
          'menu-${entry.key == 'activity' ? 'audit' : entry.key}',
        );
        if (tile.evaluate().isEmpty) {
          await tester.tap(home);
          await paint();
        }
        await tester.ensureVisible(tile);
        await tester.tap(tile);
      }
      await paint();
      expect(key(entry.key), findsOneWidget);
    }
    if (phone) {
      await tester.tap(
        find.descendant(of: key('bottom-nav'), matching: find.text('大仓')).first,
      );
    } else {
      await tester.tap(key('shell-home'));
    }
    await paint();
    await tester.ensureVisible(key('menu-terminal'));
    await tester.tap(key('menu-terminal'));
    await paint();
    final device = key('terminal-card-air');
    await tester.ensureVisible(device);
    await tester.tap(device);
    await paint();
    expect(key('terminal-status'), findsOneWidget);
    await tester.tap(key('terminal-toggle-ai'));
    await paint();
    await tester.tap(find.byTooltip('修改 API 设置'));
    await paint();
    final protocol = find.text('Anthropic');
    await tester.ensureVisible(protocol);
    await tester.tap(protocol);
    await paint();
    await tester.ensureVisible(key('api-save'));
    await tester.tap(key('api-save'));
    await paint();
    expect(key('ai-input'), findsOneWidget);
    expect(settings.aiProtocol.name, 'anthropicMessages');
    expect(key('terminal-status'), findsOneWidget);
    if (phone) {
      await tester.binding.handlePopRoute();
    } else {
      await tester.tap(key('terminal-toggle-ai'));
    }
    await paint();
    expect(key('ai-input'), findsNothing);
    if (!phone) {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await paint();
      expect(key('terminal-search-field'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await paint();
      expect(key('terminal-search-field'), findsNothing);
      await tester.tap(key('tab-3'));
      await paint();
      expect(key('settings'), findsOneWidget);
      final nav = NavScope.of(tester.element(key('settings')));
      final area = tester.getRect(find.byType(PaneArea));
      final tab = await tester.startGesture(
        tester.getCenter(key('tab-0')),
        kind: PointerDeviceKind.mouse,
      );
      await tab.moveBy(const Offset(14, 14));
      await tester.pump();
      await tab.moveTo(Offset(area.right - 24, area.center.dy));
      await tester.pump();
      await tab.up();
      await paint();
      expect(nav.panes, isA<ShellPaneSplit>());
      final divider = key('page-divider');
      expect(divider, findsOneWidget);
      final resize = await tester.startGesture(
        tester.getCenter(divider),
        kind: PointerDeviceKind.mouse,
      );
      await resize.moveBy(const Offset(20, 0));
      await tester.pump();
      await resize.moveBy(const Offset(65, 0));
      await resize.up();
      await paint();
      expect((nav.panes as ShellPaneSplit).ratio, greaterThan(0.5));
      final menu = await tester.startGesture(
        tester.getCenter(key('tab-0')),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await menu.up();
      await paint();
      await tester.tap(key('context-menu-rename'));
      await paint();
      final input = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextFormField),
      );
      await tester.enterText(input, 'Mac 工作区');
      await tester.tap(find.text('确定'));
      await paint();
      expect(nav.tabs.first.title, 'Mac 工作区');
      expect(tester.takeException(), isNull);
    } else {
      await tester.binding.handlePopRoute();
      await paint();
      expect(key('bottom-nav'), findsOneWidget);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
