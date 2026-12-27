import 'dart:ui' show CheckedState, SemanticsAction;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/data/location_check.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/data/models.dart';
import 'package:cet_app/design/widgets/term.dart';
import 'package:cet_app/features/session/remote_session_page.dart';
import 'package:cet_app/shell/nav.dart';

Finder action(String label) => find.byWidgetPredicate(
  (w) => w is TermAction && w.label == label,
  description: 'TermAction($label)',
);

Finder actionStartingWith(String prefix) => find.byWidgetPredicate(
  (w) => w is TermAction && w.label.startsWith(prefix),
  description: 'TermAction($prefix…)',
);

NavController navOf(WidgetTester tester) =>
    (tester.element(find.byType(NavScope)).widget as NavScope).notifier!;

Future<MockMeshRepository> boot(
  WidgetTester tester, {
  Size size = const Size(1440, 1000),
  String path = '/overview',
}) async {
  tester.view.physicalSize = size;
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
  await tester.pump(const Duration(milliseconds: 400));
  return repo;
}

Future<void> settle(WidgetTester tester, [int ms = 300]) async {
  await tester.pump();
  await tester.pump(Duration(milliseconds: ms));
}

void main() {
  group('高危目录判定', () {
    test('拦截根目录、主目录、系统目录、凭据目录、云同步目录', () {
      for (final bad in [
        '/',
        'C:\\',
        '~',
        '/etc',
        '/usr/local',
        '~/.ssh',
        '/Users/a/Library/x',
        'D:\\OneDrive\\pods',
        '~/Library/Mobile Documents/x',
        '../x',
      ]) {
        expect(checkPodLocation(bad).ok, isFalse, reason: bad);
      }
    });
    test('放行专用目录', () {
      for (final good in [
        '~/CET-Pods',
        '/Volumes/Data',
        'D:\\CET-Pods',
        '/mnt/data/pods',
      ]) {
        expect(checkPodLocation(good).ok, isTrue, reason: good);
      }
    });
  });

  testWidgets('默认是深色主题', (tester) async {
    await boot(tester);
    final ctx = tester.element(find.byType(NavScope));
    expect(Theme.of(ctx).brightness, Brightness.dark);
  });

  testWidgets('批准审批：需要生物识别，通过后请求消失并写入审计', (tester) async {
    final repo = await boot(tester);
    expect(repo.approvals.length, 2);

    await tester.tap(actionStartingWith('批准').first);
    await settle(tester);
    expect(find.text('验证身份'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.fingerprint_rounded));
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump(const Duration(milliseconds: 300));

    expect(repo.approvals.length, 1);
    expect(repo.events.first.title, contains('已批准'));
  });

  testWidgets('取消生物识别不会批准', (tester) async {
    final repo = await boot(tester);
    await tester.tap(actionStartingWith('批准').first);
    await settle(tester);
    await tester.tap(find.text('取消').last);
    await settle(tester);
    expect(repo.approvals.length, 2);
  });

  testWidgets('拒绝审批', (tester) async {
    final repo = await boot(tester);
    await tester.tap(action('拒绝').first);
    await settle(tester);
    expect(repo.approvals.length, 1);
    expect(repo.events.first.title, contains('已拒绝'));
  });

  testWidgets('数字键 1-6 跳转（设置在最后），[ ] 在历史里后退前进', (tester) async {
    await boot(tester);
    final nav = navOf(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.digit4);
    await tester.pump(const Duration(milliseconds: 300));
    expect(nav.dest, Dest.compute);

    await tester.sendKeyEvent(LogicalKeyboardKey.digit3);
    await tester.pump(const Duration(milliseconds: 300));
    expect(nav.dest, Dest.terminal);

    await tester.sendKeyEvent(LogicalKeyboardKey.digit6);
    await tester.pump(const Duration(milliseconds: 300));
    expect(nav.dest, Dest.settings);

    await tester.sendKeyEvent(LogicalKeyboardKey.digit2);
    await tester.pump(const Duration(milliseconds: 300));
    expect(nav.dest, Dest.devices);

    await tester.sendKeyEvent(LogicalKeyboardKey.bracketLeft);
    await tester.pump(const Duration(milliseconds: 300));
    expect(nav.dest, Dest.settings);

    await tester.sendKeyEvent(LogicalKeyboardKey.bracketRight);
    await tester.pump(const Duration(milliseconds: 300));
    expect(nav.dest, Dest.devices);
  });

  testWidgets('主菜单里设置排在最后，快捷键 6 也是设置', (tester) async {
    await boot(tester, path: '/');
    expect(Dest.values.last, Dest.settings);
    expect(Dest.values.indexOf(Dest.settings) + 1, 6);
    // Every tile is a menu entry; settings is the last one in reading order (row by row).
    final settings = tester.getTopLeft(
      find.byKey(const ValueKey('menu-settings')),
    );
    for (final key in [
      'menu-overview',
      'menu-devices',
      'menu-terminal',
      'menu-compute',
      'menu-audit',
    ]) {
      final at = tester.getTopLeft(find.byKey(ValueKey(key)));
      final before =
          at.dy < settings.dy || (at.dy == settings.dy && at.dx < settings.dx);
      expect(before, isTrue, reason: key);
    }
  });

  testWidgets('在文本框里输入数字不会触发跳转', (tester) async {
    await boot(tester, path: '/shares/pods');
    final nav = navOf(tester);
    await tester.tap(find.byType(TextField).first);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.digit5);
    await tester.pump(const Duration(milliseconds: 200));
    expect(nav.dest, Dest.compute);
  });

  testWidgets('⌘K 打开指令面板并跳转到设备', (tester) async {
    await boot(tester);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await settle(tester);
    expect(find.text('执行'), findsOneWidget);

    await tester.enterText(find.byType(TextField).last, 'desk');
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.text('工作站 desk').last);
    await settle(tester, 500);

    final nav = navOf(tester);
    expect(nav.dest, Dest.devices);
    expect(nav.selectedNodeId, 'desk');
  });

  testWidgets('指令面板里直接输入路径可以跳转', (tester) async {
    await boot(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.slash);
    await settle(tester);
    await tester.enterText(find.byType(TextField).last, '/shares/grants');
    await tester.pump(const Duration(milliseconds: 200));
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester, 500);
    expect(navOf(tester).path, '/shares/grants');
  });

  testWidgets('添加设备：SAS 不一致会中止配对', (tester) async {
    await boot(tester);
    await tester.tap(action('添加设备').first);
    await settle(tester);
    await tester.tap(action('模拟：对方已扫码'));
    await settle(tester, 400);
    expect(find.text('确认两台设备上的图案一致'), findsOneWidget);
    await tester.tap(action('不一致'));
    await settle(tester, 400);
    expect(find.text('配对已中止'), findsOneWidget);
  });

  testWidgets('创建 Pod：选到 /etc 时按钮被禁用，改回安全位置后可创建', (tester) async {
    final repo = await boot(tester, path: '/shares/pods');
    await tester.tap(action('创建 Pod').first);
    await settle(tester, 500);

    TermAction sheetCreate() => tester.widget<TermAction>(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.byWidgetPredicate(
          (w) => w is TermAction && w.label == '创建 Pod',
        ),
      ),
    );

    await tester.ensureVisible(find.text('/etc'));
    await tester.tap(find.text('/etc'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(sheetCreate().onTap, isNull);

    await tester.ensureVisible(find.text('~/CET-Pods'));
    await tester.tap(find.text('~/CET-Pods'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(sheetCreate().onTap, isNotNull);

    final before = repo.allPods.length;
    await tester.tap(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.byWidgetPredicate(
          (w) => w is TermAction && w.label == '创建 Pod',
        ),
      ),
    );
    await settle(tester, 400);
    await tester.tap(find.byIcon(Icons.fingerprint_rounded));
    await tester.pump(const Duration(milliseconds: 800));
    await tester.pump(const Duration(milliseconds: 400));
    expect(repo.allPods.length, before + 1);
  });

  testWidgets('顶栏开关收回全部算力后出现横幅，可恢复', (tester) async {
    // The sharing switch lives on the main menu.
    final repo = await boot(tester, path: '/');
    await tester.tap(find.byKey(const ValueKey('sharing-switch')));
    await settle(tester);
    expect(repo.sharingEnabled, isFalse);
    expect(find.textContaining('算力共享已暂停'), findsOneWidget);
    await tester.tap(action('恢复共享'));
    await settle(tester);
    expect(repo.sharingEnabled, isTrue);
  });

  group('共享算力管理', () {
    testWidgets('五个标签对应五条路由', (tester) async {
      await boot(tester, path: '/shares');
      final nav = navOf(tester);
      for (final t in SharesTab.values) {
        await tester.tap(find.byKey(ValueKey('shares-tab-${t.index}')));
        await settle(tester);
        expect(nav.path, '/shares/${t.segment}');
      }
    });

    testWidgets('过滤框按名称过滤 Pod', (tester) async {
      await boot(tester, path: '/shares/pods');
      final table = find.byType(TermTable<Pod>);
      Finder inTable(String t) =>
          find.descendant(of: table, matching: find.text(t));
      expect(inTable('friend-tmp'), findsOneWidget);
      await tester.enterText(find.byType(TextField).first, 'backup');
      await tester.pump(const Duration(milliseconds: 200));
      expect(inTable('friend-tmp'), findsNothing);
      expect(inTable('backup'), findsOneWidget);
    });

    testWidgets('批量选择后一次暂停多个 Pod', (tester) async {
      final repo = await boot(tester, path: '/shares/pods');
      expect(repo.allPods.where((p) => p.state == PodState.paused), isEmpty);

      // 表头复选框：全选
      final checkboxes = find.descendant(
        of: find.byType(TermTable<Pod>),
        matching: find.byWidgetPredicate(
          (w) => w is Container && w.constraints?.maxWidth == 16,
        ),
      );
      await tester.tap(checkboxes.first);
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.textContaining('已选 4 个'), findsOneWidget);

      await tester.tap(action('暂停').first);
      await tester.pump(const Duration(milliseconds: 300));
      expect(repo.allPods.every((p) => p.state == PodState.paused), isTrue);

      await tester.tap(action('继续').first);
      await tester.pump(const Duration(milliseconds: 300));
      expect(repo.allPods.any((p) => p.state == PodState.paused), isFalse);
    });

    testWidgets('桌面 Pod 复选框有独立名称和状态，并可通过无障碍勾选', (tester) async {
      final semantics = tester.ensureSemantics();
      await boot(tester, path: '/shares/pods');
      final checkbox = find.semantics.byLabel('选择 agent-box');
      expect(checkbox, findsOneWidget);
      var data = checkbox.evaluate().single.getSemanticsData();
      expect(data.flagsCollection.isChecked, CheckedState.isFalse);
      expect(data.hasAction(SemanticsAction.tap), isTrue);

      tester.semantics.tap(checkbox);
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.textContaining('已选 1 个'), findsOneWidget);
      data = checkbox.evaluate().single.getSemanticsData();
      expect(data.flagsCollection.isChecked, CheckedState.isTrue);
      semantics.dispose();
    });

    testWidgets('取消任务', (tester) async {
      final repo = await boot(tester, path: '/shares/jobs');
      final job = repo.jobs.firstWhere((j) => j.name == 'finetune-lora');
      expect(job.state, JobState.running);
      await tester.tap(action('取消').first);
      await tester.pump(const Duration(milliseconds: 300));
      expect(job.state, JobState.cancelled);
      expect(repo.events.first.title, contains('已取消任务'));
    });

    testWidgets('撤销授权需要确认，确认后租户消失', (tester) async {
      final repo = await boot(tester, path: '/shares/grants');
      final before = allTenants(repo);
      await tester.tap(action('撤销').first);
      await settle(tester);
      expect(find.textContaining('撤销授权'), findsWidgets);
      await tester.tap(action('撤销授权'));
      await settle(tester);
      expect(allTenants(repo), before - 1);
    });

    testWidgets('Pod 详情：暂停、快照，不存在的 Pod 给出提示', (tester) async {
      final repo = await boot(tester, path: '/shares/pods/desk/ml');
      expect(find.textContaining('工作站 desk / ml'), findsWidgets);
      final pod = repo.podById('desk/ml')!;
      final snaps = pod.snapshots;

      await tester.tap(action('快照').first);
      await tester.pump(const Duration(milliseconds: 300));
      expect(pod.snapshots, snaps + 1);

      await tester.tap(action('暂停').first);
      await tester.pump(const Duration(milliseconds: 300));
      expect(pod.state, PodState.paused);

      navOf(tester).push('/shares/pods/ghost/pod');
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.textContaining('找不到这个 Pod'), findsOneWidget);
    });

    testWidgets('销毁 Pod 必须输入名称确认', (tester) async {
      final repo = await boot(tester, path: '/shares/pods/desk/friend-tmp');
      await tester.tap(action('销毁…').first);
      await settle(tester);
      TermAction destroy() => tester.widget<TermAction>(action('销毁'));
      expect(destroy().onTap, isNull);
      await tester.enterText(find.byType(TextField).last, 'friend-tmp');
      await tester.pump(const Duration(milliseconds: 200));
      expect(destroy().onTap, isNotNull);
      await tester.tap(action('销毁'));
      await settle(tester, 400);
      // L4：长按确认
      final gesture = await tester.startGesture(
        tester.getCenter(find.byIcon(Icons.fingerprint_rounded)),
      );
      for (var i = 0; i < 14; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 800));
      expect(repo.podById('desk/friend-tmp'), isNull);
    });
  });

  testWidgets('设备页：表格行进入详情路由', (tester) async {
    await boot(tester, size: const Size(900, 900), path: '/nodes');
    await tester.tap(find.text('存储 nas').first);
    await settle(tester);
    expect(navOf(tester).path, '/nodes/nas');
    expect(find.textContaining('连接路径', findRichText: true), findsWidgets);
    await tester.tap(action('‹ 设备列表'));
    await settle(tester);
    expect(navOf(tester).path, '/nodes');
  });

  testWidgets('远程会话：连接 → 工具条 → 断开', (tester) async {
    await boot(tester, path: '/nodes/desk');
    await tester.ensureVisible(action('远程桌面').first);
    await tester.tap(action('远程桌面').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.textContaining('等待对方设备上的用户确认'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 2000));
    expect(find.text('AI 视图'), findsOneWidget);
    expect(find.text('断开'), findsOneWidget);
    await tester.tap(find.text('断开'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(RemoteSessionPage), findsNothing);
  });

  testWidgets('iPad 不提供远程控制入口，只能查看', (tester) async {
    await boot(tester, path: '/nodes/pad');
    expect(action('查看屏幕'), findsOneWidget);
    expect(action('远程桌面'), findsNothing);
    expect(find.textContaining('不能被远程控制'), findsOneWidget);
  });
}

int allTenants(MockMeshRepository repo) =>
    repo.allPods.fold<int>(0, (a, p) => a + p.tenants.length);
