import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/shell/nav.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('tabs in the navigation model', () {
    test('opening a section opens a tab for it and makes it active', () {
      final nav = NavController();
      nav.go(Dest.devices);
      nav.go(Dest.settings);
      expect(nav.tabPaths, ['/nodes', '/settings']);
      expect(nav.activeTab, 1);
      expect(nav.path, '/settings');
    });

    test('opening the same page again focuses its tab, while another page of the same section opens a new tab', () {
      final nav = NavController();
      nav.go(Dest.devices, nodeId: 'desk');
      nav.go(Dest.settings);
      nav.go(Dest.devices, nodeId: 'desk');
      expect(nav.tabPaths, ['/nodes/desk', '/settings']);
      expect(nav.activeTab, 0);
      nav.go(Dest.devices, nodeId: 'nas');
      expect(nav.tabPaths, ['/nodes/desk', '/settings', '/nodes/nas']);
      expect(nav.path, '/nodes/nas');
    });

    test('going to the main menu keeps every tab open', () {
      final nav = NavController();
      nav.go(Dest.devices);
      nav.go(Dest.settings);
      nav.push('/');
      expect(nav.isMenu, isTrue);
      expect(nav.tabPaths.length, 2);
      expect(nav.activeTab, -1);
    });

    test('switching tabs shows that tab page', () {
      final nav = NavController();
      nav.go(Dest.devices);
      nav.go(Dest.settings);
      nav.activateTab(0);
      expect(nav.path, '/nodes');
      expect(nav.activeTab, 0);
    });

    test('closing the active tab shows its neighbour', () {
      final nav = NavController();
      nav.go(Dest.devices);
      nav.go(Dest.settings);
      nav.go(Dest.activity);
      nav.activateTab(1);
      nav.closeTab(1);
      expect(nav.tabPaths, ['/nodes', '/audit']);
      expect(nav.path, '/audit');
      expect(nav.activeTab, 1);
    });

    test('closing every tab returns to the main screen with nothing open', () {
      final nav = NavController();
      nav.go(Dest.devices);
      nav.go(Dest.settings);
      nav.closeTab(1);
      nav.closeTab(0);
      expect(nav.hasTabs, isFalse);
      expect(nav.isMenu, isTrue);
      expect(nav.activeTab, -1);
    });

    test('a page opened from the main menu starts with a tab for it', () {
      final nav = NavController(initial: '/nodes/desk');
      expect(nav.tabPaths, ['/nodes/desk']);
      expect(nav.activeTab, 0);
    });
  });

  group('tab actions and splits', () {
    test(
      'duplicating a tab opens a copy right after it and switches to it',
      () {
        final nav = NavController();
        nav.go(Dest.devices, nodeId: 'desk');
        nav.go(Dest.settings);
        nav.renameTab(0, '工作站');
        nav.duplicateTab(0);
        expect(nav.tabPaths, ['/nodes/desk', '/nodes/desk', '/settings']);
        expect(nav.tabs[1].title, '工作站');
        expect(nav.activeTab, 1);
      },
    );

    test('renaming a tab changes its label, and an empty name restores the default', () {
      final nav = NavController();
      nav.go(Dest.devices);
      nav.renameTab(0, '  我的设备  ');
      expect(nav.tabTitle(nav.tabs[0]), '我的设备');
      nav.renameTab(0, '   ');
      expect(nav.tabTitle(nav.tabs[0]), '设备');
    });

    test('closing the other tabs keeps only the chosen one', () {
      final nav = NavController();
      nav.go(Dest.devices);
      nav.go(Dest.settings);
      nav.go(Dest.activity);
      nav.closeOtherTabs(1);
      expect(nav.tabPaths, ['/settings']);
      expect(nav.path, '/settings');
    });

    test('dropping a tab on the right of the shown page splits the view into two panes', () {
      final nav = NavController();
      nav.go(Dest.devices);
      nav.go(Dest.settings);
      final devices = nav.tabs[0].id;
      final settings = nav.tabs[1].id;
      nav.dropTab(devices, settings, DropEdge.right);
      final split = nav.panes! as ShellPaneSplit;
      expect(split.axis, Axis.horizontal);
      expect((split.first as ShellPaneLeaf).tabId, settings);
      expect((split.second as ShellPaneLeaf).tabId, devices);
      expect(nav.activeNavTab!.id, devices);
    });

    test('dropping on the bottom edge splits vertically, and dropping on the left edge puts the tab first', () {
      final nav = NavController();
      nav.go(Dest.devices);
      nav.go(Dest.settings);
      nav.go(Dest.activity);
      final devices = nav.tabs[0].id;
      final settings = nav.tabs[1].id;
      final audit = nav.tabs[2].id;
      nav.dropTab(audit, settings, DropEdge.bottom);
      nav.dropTab(devices, settings, DropEdge.left);
      // audit sits below settings; devices goes left of settings, inside the top half.
      final outer = nav.panes! as ShellPaneSplit;
      expect(outer.axis, Axis.vertical);
      expect(outer.second.tabIds, [audit]);
      final top = outer.first as ShellPaneSplit;
      expect(top.axis, Axis.horizontal);
      expect(top.tabIds, [devices, settings]);
    });

    test('closing a pane collapses the split back to a single view', () {
      final nav = NavController();
      nav.go(Dest.devices);
      nav.go(Dest.settings);
      nav.dropTab(nav.tabs[0].id, nav.tabs[1].id, DropEdge.right);
      nav.closeTab(0);
      expect(nav.panes, isNull);
      expect(nav.tabPaths, ['/settings']);
    });

    test('dropping in the middle replaces the content of that pane', () {
      final nav = NavController();
      nav.go(Dest.devices);
      nav.go(Dest.settings);
      nav.go(Dest.activity);
      nav.dropTab(nav.tabs[0].id, nav.tabs[1].id, DropEdge.right);
      nav.dropTab(nav.tabs[2].id, nav.tabs[1].id, DropEdge.center);
      // The audit tab takes settings' place on the right; devices keeps the left.
      expect(nav.panes!.tabIds, [nav.tabs[2].id, nav.tabs[0].id]);
      expect(nav.tabs.length, 3);
    });

    test(
      'a page opened from inside a pane still opens a tab on the workspace',
      () {
        final ws = NavController();
        ws.go(Dest.devices);
        final pane = NavController(initial: '/settings', workspace: ws);
        pane.go(Dest.activity);
        expect(ws.tabPaths, ['/nodes', '/audit']);
        expect(pane.path, '/settings');
      },
    );

    test('a pane writes its page changes back to its tab', () {
      final ws = NavController();
      ws.go(Dest.devices);
      final tab = ws.tabs[0];
      ws.updateTabPath(tab.id, '/nodes/desk');
      expect(ws.tabPaths, ['/nodes/desk']);
    });
  });

  testWidgets('the tab strip lists open pages and closes them one by one', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final repo = MockMeshRepository(autoTick: false);
    addTearDown(repo.dispose);
    await tester.pumpWidget(
      CetApp(repo: repo, platformOverride: TargetPlatform.macOS),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey('tab-strip')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('menu-devices')));
    await tester.pump(const Duration(milliseconds: 400));
    // Back to the main menu (the tab stays open), then open settings from it.
    await tester.tap(find.byKey(const ValueKey('shell-home')));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const ValueKey('menu-settings')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey('tab-strip')), findsOneWidget);
    expect(find.byKey(const ValueKey('tab-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('tab-1')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('tab-close-1')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey('tab-1')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('tab-close-0')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey('tab-strip')), findsNothing);
    expect(find.byKey(const ValueKey('menu-devices')), findsOneWidget);
  });

  testWidgets('手机端只保留底边栏，不再重复显示顶部标签条', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final repo = MockMeshRepository(autoTick: false);
    addTearDown(repo.dispose);
    await tester.pumpWidget(
      CetApp(repo: repo, platformOverride: TargetPlatform.android),
    );
    await tester.pump(const Duration(milliseconds: 400));

    // 从底边栏进入两个页面：底边栏本身就是导航，顶部不该再出现标签条。
    expect(find.byKey(const ValueKey('bottom-nav')), findsOneWidget);
    // 底边栏第二格是「设备」，第三格是「共享算力」。
    await tester.tap(find.text('设备').last);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('共享算力').last);
    await tester.pump(const Duration(milliseconds: 400));

    expect(
      find.byKey(const ValueKey('tab-strip')),
      findsNothing,
      reason: '手机端有底边栏表达当前位置，顶部不该再出现标签条',
    );
    expect(find.byKey(const ValueKey('bottom-nav')), findsOneWidget);
  });

  Future<void> rightClick(WidgetTester tester, Finder target) async {
    final at = tester.getCenter(target);
    final gesture = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await gesture.addPointer(location: at);
    await gesture.down(at);
    await gesture.up();
    await tester.pump();
  }

  Future<NavController> bootDesktop(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1440, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final repo = MockMeshRepository(autoTick: false);
    addTearDown(repo.dispose);
    await tester.pumpWidget(
      CetApp(repo: repo, platformOverride: TargetPlatform.macOS),
    );
    await tester.pump(const Duration(milliseconds: 400));
    return (tester.element(find.byType(NavScope)).widget as NavScope).notifier!;
  }

  testWidgets('right-clicking a tab offers duplicate, rename and close', (
    tester,
  ) async {
    final nav = await bootDesktop(tester);
    await tester.tap(find.byKey(const ValueKey('menu-devices')));
    await tester.pump(const Duration(milliseconds: 400));
    final tab = find.byKey(const ValueKey('tab-0'));
    await rightClick(tester, tab);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('复制标签'), findsOneWidget);
    expect(find.text('重命名标签'), findsOneWidget);
    expect(find.text('关闭标签'), findsOneWidget);
    await tester.tap(find.text('复制标签'), warnIfMissed: false);
    await tester.pump(const Duration(milliseconds: 400));
    expect(nav.tabs.length, 2);
    expect(nav.tabPaths, ['/nodes', '/nodes']);
  });

  testWidgets('renaming a tab from its menu changes the label on the tab', (
    tester,
  ) async {
    final nav = await bootDesktop(tester);
    await tester.tap(find.byKey(const ValueKey('menu-devices')));
    await tester.pump(const Duration(milliseconds: 400));
    await rightClick(tester, find.byKey(const ValueKey('tab-0')));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('重命名标签'), warnIfMissed: false);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      '机房',
    );
    await tester.tap(find.text('确定'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(nav.tabs[0].title, '机房');
    expect(find.text('机房'), findsOneWidget);
  });

  testWidgets(
    'dragging a tab onto the right of the page splits the view into two panes',
    (tester) async {
      final nav = await bootDesktop(tester);
      await tester.tap(find.byKey(const ValueKey('menu-devices')));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byKey(const ValueKey('shell-home')));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byKey(const ValueKey('menu-settings')));
      await tester.pump(const Duration(milliseconds: 400));
      expect(nav.panes, isNull);

      final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(const ValueKey('tab-0'))),
      );
      await gesture.moveBy(const Offset(12, 12));
      await tester.pump();
      await gesture.moveTo(const Offset(1330, 520));
      await tester.pump();
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(nav.panes, isA<ShellPaneSplit>());
      expect(nav.panes!.tabIds.toSet(), {nav.tabs[0].id, nav.tabs[1].id});
    },
  );

  testWidgets('the top vault tab lines up with the dynamic tab labels', (
    tester,
  ) async {
    await bootDesktop(tester);
    await tester.tap(find.byKey(const ValueKey('menu-devices')));
    await tester.pump(const Duration(milliseconds: 400));
    final vault = tester.getCenter(find.byKey(const ValueKey('topbar-vault')));
    final tab = tester.getCenter(
      find.descendant(
        of: find.byKey(const ValueKey('tab-strip')),
        matching: find.text('设备'),
      ),
    );
    expect((vault.dy - tab.dy).abs(), lessThan(4.0));
  });
}
