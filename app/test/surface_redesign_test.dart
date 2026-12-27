import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/shell/nav.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Future<MockMeshRepository> _boot(
  WidgetTester tester, {
  required double width,
  required double height,
}) async {
  tester.view.physicalSize = Size(width, height);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final repo = MockMeshRepository(autoTick: false);
  final settings = AppSettings()..setReduceMotion(true);
  addTearDown(settings.dispose);
  addTearDown(repo.dispose);
  await tester.pumpWidget(
    CetApp(
      repo: repo,
      settings: settings,
      platformOverride: width < 600
          ? TargetPlatform.android
          : TargetPlatform.macOS,
      initialPath: '/nodes',
    ),
  );
  await tester.pump(const Duration(milliseconds: 450));
  return repo;
}

Future<void> _openList(WidgetTester tester) async {
  final list = find.byTooltip('列表视图');
  if (list.evaluate().isNotEmpty) {
    await tester.tap(list);
    await tester.pump(const Duration(milliseconds: 450));
  }
}

void main() {
  testWidgets('宽屏元数据只显示一次，hover 不移动指标列', (tester) async {
    await _boot(tester, width: 1440, height: 840);
    await _openList(tester);

    final desk = find.byKey(const ValueKey('vault-node-desk'));
    final mini = find.byKey(const ValueKey('vault-node-mini'));
    expect(
      find.descendant(of: desk, matching: find.text('IPv6 直连')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: desk, matching: find.text('Windows 11')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: mini, matching: find.text('上次在线 3 小时前')),
      findsOneWidget,
    );

    final metric = find.descendant(of: desk, matching: find.text('CPU 52%'));
    final before = tester.getRect(metric);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(desk));
    await mouse.moveTo(tester.getCenter(desk));
    await tester.pump(const Duration(milliseconds: 120));
    final hovered = tester.getRect(metric);
    await mouse.moveTo(const Offset(2, 2));
    await tester.pump(const Duration(milliseconds: 120));
    final after = tester.getRect(metric);
    expect(hovered.left, before.left);
    expect(hovered.top, before.top);
    expect(after.left, before.left);
    expect(after.top, before.top);
  });

  testWidgets('中间宽度也显示连接路径和离线时间', (tester) async {
    await _boot(tester, width: 840, height: 840);
    await _openList(tester);
    final desk = find.byKey(const ValueKey('vault-node-desk'));
    final mini = find.byKey(const ValueKey('vault-node-mini'));
    expect(
      find.descendant(of: desk, matching: find.text('IPv6 直连')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: mini, matching: find.text('上次在线 3 小时前')),
      findsOneWidget,
    );
  });

  testWidgets('宽屏行可键盘聚焦，Tab 进入固定操作列', (tester) async {
    await _boot(tester, width: 1440, height: 840);
    await _openList(tester);
    final desk = find.byKey(const ValueKey('vault-node-desk'));
    final terminal = find
        .descendant(of: desk, matching: find.byTooltip('打开终端'))
        .first;
    final terminalTarget = find
        .descendant(of: terminal, matching: find.byType(AnimatedScale))
        .first;
    final terminalFocus = Focus.of(tester.element(terminalTarget));
    final rowTarget = find
        .descendant(of: desk, matching: find.byType(AnimatedScale))
        .first;
    final rowFocus = Focus.of(tester.element(rowTarget));
    rowFocus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(terminalFocus.hasFocus, isTrue);
  });

  testWidgets('窄屏整卡点击仍进入设备详情', (tester) async {
    await _boot(tester, width: 390, height: 844);
    final desk = find.byKey(const ValueKey('vault-node-desk'));
    await tester.tap(desk);
    await tester.pump(const Duration(milliseconds: 450));
    expect(
      NavScope.of(tester.element(find.byKey(const ValueKey('shell-home'))))
          .path,
      '/nodes/desk',
    );
  });
}
