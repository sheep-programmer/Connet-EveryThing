import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/design/widgets/resizable_split.dart';
import 'package:cet_app/shell/nav.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Future<NavController> boot(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1000, 760);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final repo = MockMeshRepository(autoTick: false);
  addTearDown(repo.dispose);
  await tester.pumpWidget(
    CetApp(repo: repo, platformOverride: TargetPlatform.macOS),
  );
  await tester.pump(const Duration(milliseconds: 400));
  return NavScope.of(tester.element(find.byKey(const ValueKey('shell-home'))));
}

Future<void> rightClick(WidgetTester tester, Finder target) async {
  final gesture = await tester.startGesture(
    tester.getCenter(target),
    kind: PointerDeviceKind.mouse,
    buttons: kSecondaryMouseButton,
  );
  await gesture.up();
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  test('关闭分屏中的活动页后聚焦仍可见的另一页', () {
    final nav = NavController();
    addTearDown(nav.dispose);
    nav.go(Dest.devices);
    nav.go(Dest.settings);
    nav.go(Dest.activity);
    nav.dropTab(nav.tabs[0].id, nav.tabs[2].id, DropEdge.left);
    nav.closeTab(0);
    expect(nav.panes, isNull);
    expect(nav.path, '/audit');
  });

  test('复制较早的标签时保留分屏另一页及缩放比例', () {
    final nav = NavController();
    addTearDown(nav.dispose);
    nav.go(Dest.devices);
    nav.go(Dest.settings);
    nav.go(Dest.activity);
    final settings = nav.tabs[1].id;
    nav.dropTab(nav.tabs[2].id, settings, DropEdge.right);
    nav.resizeSplit(nav.panes! as ShellPaneSplit, 0.65);
    nav.duplicateTab(0);
    expect(nav.panes!.tabIds, [settings, nav.activeNavTab!.id]);
    expect((nav.panes as ShellPaneSplit).ratio, 0.65);
  });

  testWidgets('桌面底部导航、快捷键与返回都有可执行动作', (tester) async {
    final semantics = tester.ensureSemantics();
    final nav = await boot(tester);
    tester.semantics.tap(find.semantics.byLabel('设置'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(nav.path, '/settings');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('执行'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 400));
    nav.go(Dest.devices, nodeId: 'desk');
    await tester.pump(const Duration(milliseconds: 400));
    tester.semantics.tap(find.semantics.byLabel('返回上一层'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(nav.path, '/nodes');
    semantics.dispose();
  });

  testWidgets('桌面标签与关闭按钮独立可操作', (tester) async {
    final semantics = tester.ensureSemantics();
    final nav = await boot(tester);
    nav.go(Dest.devices);
    nav.renameTab(0, '机房');
    nav.go(Dest.settings);
    await tester.pump(const Duration(milliseconds: 400));
    tester.semantics.tap(find.semantics.byLabel('机房'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(nav.path, '/nodes');
    tester.semantics.tap(find.semantics.byLabel('关闭标签 机房'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(nav.tabPaths, ['/settings']);
    semantics.dispose();
  });

  testWidgets('新活动标签及关闭按钮自动滚入可视范围', (tester) async {
    final nav = await boot(tester);
    for (var i = 0; i < 12; i++) {
      nav.go(Dest.devices, nodeId: 'node-$i');
      nav.renameTab(i, '设备 $i');
    }
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    final strip = tester.getRect(find.byKey(const ValueKey('tab-strip')));
    final current = tester.getRect(find.byKey(const ValueKey('tab-11')));
    expect(current.left, greaterThanOrEqualTo(strip.left));
    expect(current.right, lessThanOrEqualTo(strip.right));
    nav.activateTab(0);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(
      tester.getRect(find.byKey(const ValueKey('tab-close-0'))).right,
      lessThanOrEqualTo(strip.right),
    );
  });

  testWidgets('菜单等待期间关闭左侧标签仍操作原来的标签', (tester) async {
    final nav = await boot(tester);
    nav.go(Dest.devices);
    nav.go(Dest.settings);
    nav.go(Dest.activity);
    await tester.pump(const Duration(milliseconds: 400));
    await rightClick(tester, find.byKey(const ValueKey('tab-1')));
    nav.closeTab(0);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const ValueKey('context-menu-close')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(nav.tabPaths, ['/audit']);
  });

  testWidgets('长标签收窄且关闭操作仍然可达', (tester) async {
    final nav = await boot(tester);
    nav.go(Dest.settings);
    nav.renameTab(0, List.filled(80, '服务器').join());
    await tester.pump(const Duration(milliseconds: 400));
    expect(
      tester.getSize(find.byKey(const ValueKey('tab-0'))).width,
      lessThanOrEqualTo(224), // 220 内容宽，4 像素标签间距。
    );
    await tester.tap(find.byKey(const ValueKey('tab-close-0')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(nav.isMenu, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('左右和上下分屏按各自宽度排版，调整后仍可操作', (tester) async {
    final nav = await boot(tester);
    nav.go(Dest.devices);
    nav.go(Dest.settings);
    nav.go(Dest.activity);
    final devices = nav.tabs[0].id;
    final settings = nav.tabs[1].id;
    nav.dropTab(devices, settings, DropEdge.left);
    nav.dropTab(nav.tabs[2].id, settings, DropEdge.bottom);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey('devices')), findsOneWidget);
    expect(find.byKey(const ValueKey('settings')), findsOneWidget);
    expect(find.byKey(const ValueKey('activity')), findsOneWidget);
    expect(find.byKey(const ValueKey('page-divider')), findsNWidgets(2));
    expect(tester.takeException(), isNull);
    tester.view.physicalSize = const Size(680, 480);
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.takeException(), isNull);
    nav.closeTab(1);
    await tester.pump(const Duration(milliseconds: 400));
    expect(nav.panes!.tabIds, [devices, nav.activeNavTab!.id]);
    expect(tester.takeException(), isNull);
  });

  for (final axis in Axis.values) {
    testWidgets('${axis.name} 分屏支持拖动、双击复位与键盘调整', (tester) async {
      var ratio = 0.5;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark, platform: TargetPlatform.macOS),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 600,
                height: 400,
                child: StatefulBuilder(
                  builder: (context, setState) => ResizableSplit(
                    axis: axis,
                    ratio: ratio,
                    gripKey: const ValueKey('grip'),
                    onRatio: (v) => setState(() => ratio = v),
                    first: const ColoredBox(color: Colors.red),
                    second: const ColoredBox(color: Colors.blue),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      final grip = find.byKey(const ValueKey('grip'));
      final gripSize = tester.getSize(grip);
      expect(
        axis == Axis.horizontal ? gripSize.width : gripSize.height,
        greaterThanOrEqualTo(12),
      );
      final gesture = await tester.startGesture(tester.getCenter(grip));
      await gesture.moveBy(
        axis == Axis.horizontal ? const Offset(20, 0) : const Offset(0, 20),
      );
      await tester.pump();
      await gesture.moveBy(
        axis == Axis.horizontal ? const Offset(90, 0) : const Offset(0, 90),
      );
      await gesture.up();
      await tester.pump();
      expect(ratio, greaterThan(0.6));
      await tester.tap(grip);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(grip);
      await tester.pump();
      expect(ratio, 0.5);
      final focus = Focus.of(tester.element(grip));
      focus.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(
        axis == Axis.horizontal
            ? LogicalKeyboardKey.arrowRight
            : LogicalKeyboardKey.arrowDown,
      );
      await tester.pump();
      expect(ratio, 0.55);
      await tester.pump(const Duration(milliseconds: 100));
    });
  }
}
