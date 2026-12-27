import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/design/widgets/term.dart';
import 'package:cet_app/shell/nav.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> boot(
  WidgetTester tester, {
  String path = '/',
  bool settle = true,
}) async {
  tester.view.physicalSize = const Size(1440, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final repo = MockMeshRepository(autoTick: false);
  addTearDown(repo.dispose);
  await tester.pumpWidget(
    CetApp(
      repo: repo,
      platformOverride: TargetPlatform.macOS,
      initialPath: path,
    ),
  );
  if (settle) await tester.pump(const Duration(milliseconds: 400));
}

String pathOf(WidgetTester tester) =>
    (tester.element(find.byType(NavScope)).widget as NavScope).notifier!.path;

Future<void> tapTile(WidgetTester tester, String key) async {
  await tester.tap(find.byKey(ValueKey(key)));
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  testWidgets(
    'the app opens on the vault with workspace tabs and the navigation dock',
    (tester) async {
      await boot(tester);
      expect(pathOf(tester), '/');
      expect(find.byKey(const ValueKey('menu-terminal')), findsOneWidget);
      expect(find.byKey(const ValueKey('shell-toolbar')), findsOneWidget);
      expect(find.byKey(const ValueKey('topbar-vault')), findsOneWidget);
      expect(find.byKey(const ValueKey('vault-search')), findsOneWidget);
    },
  );

  testWidgets('a menu tile opens its page with the app chrome', (tester) async {
    await boot(tester);
    await tapTile(tester, 'menu-compute');
    expect(pathOf(tester), '/shares/pods');
    expect(find.byKey(const ValueKey('shell-toolbar')), findsOneWidget);
  });

  testWidgets(
    'the terminal opens full screen: no status bar, but the top bar stays to switch tabs',
    (tester) async {
      await boot(tester);
      await tapTile(tester, 'menu-terminal');
      expect(pathOf(tester), '/terminal');
      expect(find.byKey(const ValueKey('shell-toolbar')), findsOneWidget);
      expect(find.byKey(const ValueKey('shell-statusbar')), findsNothing);
      expect(find.byKey(const ValueKey('terminal-back-menu')), findsOneWidget);
    },
  );

  testWidgets('the terminal can go back to the main menu', (tester) async {
    await boot(tester);
    await tapTile(tester, 'menu-terminal');
    await tester.tap(find.byKey(const ValueKey('terminal-back-menu')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(pathOf(tester), '/');
    expect(find.byKey(const ValueKey('shell-toolbar')), findsOneWidget);
  });

  testWidgets('the overview is reached from the menu, not by default', (
    tester,
  ) async {
    await boot(tester);
    expect(pathOf(tester), '/');
    await tapTile(tester, 'menu-overview');
    expect(pathOf(tester), '/overview');
  });

  testWidgets('the menu fits a phone-sized screen without overflowing', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final repo = MockMeshRepository(autoTick: false);
    addTearDown(repo.dispose);
    await tester.pumpWidget(
      CetApp(
        repo: repo,
        platformOverride: TargetPlatform.android,
        initialPath: '/',
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.takeException(), isNull);
    // On a phone the bottom bar carries devices and settings; the dashboard lists the rest.
    for (final key in ['menu-terminal', 'menu-overview']) {
      final box = tester.getRect(find.byKey(ValueKey(key)));
      expect(box.left, greaterThanOrEqualTo(0), reason: key);
      expect(box.right, lessThanOrEqualTo(390), reason: key);
    }
  });

  testWidgets('from any sub-page the labelled 主菜单 button goes straight home', (
    tester,
  ) async {
    await boot(tester, path: '/shares/pods/desk/ml');
    expect(pathOf(tester), '/shares/pods/desk/ml');
    await tester.tap(find.byKey(const ValueKey('shell-home')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(pathOf(tester), '/');
    expect(find.byKey(const ValueKey('menu-terminal')), findsOneWidget);
  });

  testWidgets('on a phone the top bar also has 主菜单 to go home', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final repo = MockMeshRepository(autoTick: false);
    addTearDown(repo.dispose);
    await tester.pumpWidget(
      CetApp(
        repo: repo,
        platformOverride: TargetPlatform.android,
        initialPath: '/overview',
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const ValueKey('shell-home')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(pathOf(tester), '/');
  });

  testWidgets('the menu tiles carry no terminal prompt decoration', (
    tester,
  ) async {
    await boot(tester);
    expect(find.text(r'$ _'), findsNothing);
  });

  testWidgets('the navigation dock enters once and remains visible', (
    tester,
  ) async {
    await boot(tester, settle: false);
    FadeTransition fade() => tester.widget<FadeTransition>(
      find
          .ancestor(
            of: find.byKey(const ValueKey('menu-devices')),
            matching: find.byType(FadeTransition),
          )
          .first,
    );
    expect(fade().opacity.value, lessThan(1));
    // Wait for the entry transition.
    await tester.pump(const Duration(milliseconds: 400));
    expect(fade().opacity.value, 1);
  });

  testWidgets('shortcut cards keep the same background on hover', (
    tester,
  ) async {
    FocusManager.instance.highlightStrategy =
        FocusHighlightStrategy.alwaysTraditional;
    addTearDown(
      () => FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.automatic,
    );
    await boot(tester);
    final tile = find.byKey(const ValueKey('menu-devices'));
    final container = find.descendant(
      of: tile,
      matching: find.byType(AnimatedContainer),
    );
    BoxDecoration decoration() => tester
        .widgetList<AnimatedContainer>(container)
        .map((widget) => widget.decoration as BoxDecoration)
        .firstWhere((decoration) => decoration.border != null);
    final background = decoration().color!;
    final border = decoration().border!.top.color;

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(1, 1));
    await mouse.moveTo(tester.getCenter(tile));
    await tester.pump(const Duration(milliseconds: 200));
    expect(decoration().color, background);
    expect(decoration().border!.top.color, isNot(border));
    await mouse.moveTo(const Offset(1, 1));
  });

  testWidgets('the top bar has no browser-style back and forward arrows', (
    tester,
  ) async {
    await boot(tester);
    await tapTile(tester, 'menu-devices');
    expect(find.byTooltip('后退'), findsNothing);
    expect(find.byTooltip('前进'), findsNothing);
  });

  testWidgets(
    'vault shows approval badge when pending and navigates to audit page',
    (tester) async {
      await boot(tester);
      final badge = find.textContaining('项待审批');
      expect(badge, findsOneWidget);
      await tester.tap(badge);
      await tester.pump(const Duration(milliseconds: 400));
      expect(pathOf(tester), '/audit');
    },
  );

  testWidgets(
    'vault multi-select toggles batch action bar cleanly',
    (tester) async {
      await boot(tester);
      expect(find.byKey(const ValueKey('vault-batch-bar')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('vault-multi-toggle')));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byKey(const ValueKey('vault-batch-bar')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('vault-node-desk')));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('已选择 1 个设备节点'), findsOneWidget);
    },
  );

  testWidgets(
    'on a phone the vault search bar and add device button fit cleanly above the filter row',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final repo = MockMeshRepository(autoTick: false);
      addTearDown(repo.dispose);
      await tester.pumpWidget(
        CetApp(repo: repo, platformOverride: TargetPlatform.iOS),
      );
      await tester.pump(const Duration(milliseconds: 400));
      final add = tester.getRect(find.byKey(const ValueKey('vault-add-device')));
      final count = tester.getRect(find.byKey(const ValueKey('hero-count')));
      expect(add.bottom, lessThanOrEqualTo(count.top));
    },
  );

  testWidgets(
    'a sub-page has a back button at its top left that goes up one level',
    (tester) async {
      await boot(tester, path: '/nodes/desk');
      await tester.tap(find.byKey(const ValueKey('page-back')));
      await tester.pump(const Duration(milliseconds: 400));
      expect(pathOf(tester), '/nodes');
    },
  );

  testWidgets('a top-level page goes back to the main menu', (tester) async {
    await boot(tester, path: '/settings');
    await tester.tap(find.byKey(const ValueKey('page-back')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(pathOf(tester), '/');
  });

  testWidgets('手机端不显示返回键：底边栏已经能切换目的地', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final repo = MockMeshRepository(autoTick: false);
    addTearDown(repo.dispose);
    await tester.pumpWidget(
      CetApp(
        repo: repo,
        initialPath: '/settings',
        platformOverride: TargetPlatform.android,
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(
      find.byKey(const ValueKey('page-back')),
      findsNothing,
      reason: '手机端有底边栏，标题旁的返回键是重复的导航入口',
    );
    expect(find.byKey(const ValueKey('bottom-nav')), findsOneWidget);
  });

  testWidgets('手机端不显示悬浮新建按钮：页面顶部已有同名动作', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final repo = MockMeshRepository(autoTick: false);
    addTearDown(repo.dispose);
    await tester.pumpWidget(
      CetApp(
        repo: repo,
        initialPath: '/shares/pods',
        platformOverride: TargetPlatform.android,
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(
      find.byType(FloatingActionButton),
      findsNothing,
      reason: '悬浮按钮会压住筛选芯片，且与页面顶部的「创建 Pod」重复',
    );
  });

  testWidgets('the main menu has no back button', (tester) async {
    await boot(tester);
    expect(find.byKey(const ValueKey('page-back')), findsNothing);
  });

  testWidgets('a pod detail page has no separate back-to-compute button', (
    tester,
  ) async {
    await boot(tester, path: '/shares/pods/desk/ml');
    expect(find.textContaining('共享算力'), findsWidgets);
    expect(find.text('‹ 共享算力'), findsNothing);
  });

  testWidgets('page actions sit at the top right, not in the middle', (
    tester,
  ) async {
    await boot(tester, path: '/overview');
    final open = tester.getRect(find.widgetWithText(TermAction, '打开终端'));
    expect(open.center.dx, greaterThan(900));
  });
}
