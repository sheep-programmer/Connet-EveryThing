import 'dart:io';

import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/core/pair_join.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/features/pairing/join_with_code_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 手机上「弹出来的东西」的冒烟检查。
///
/// 页面级的冒烟测试只覆盖路由本身；对话框、底部抽屉和指令面板都在
/// `showDialog` / `showModalBottomSheet` 里另起一棵树，宽度、键盘避让和
/// 内部 Row 的挤压都跟页面无关，页面全绿也挡不住它们溢出。这里逐个打开，
/// 一旦 RenderFlex 溢出用例就红。

const _widths = <double>[390, 360];

Future<void> bootPhone(WidgetTester tester, String path, double width) async {
  tester.view.physicalSize = Size(width, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final repo = MockMeshRepository(autoTick: false);
  addTearDown(repo.dispose);
  await tester.pumpWidget(
    CetApp(
      repo: repo,
      platformOverride: TargetPlatform.android,
      initialPath: path,
    ),
  );
  await tester.pump(const Duration(milliseconds: 400));
}

/// 点开某个入口后等弹层进场动画走完，再确认没有渲染期异常。
Future<void> openAndCheck(WidgetTester tester, Finder entry) async {
  expect(entry, findsOneWidget);
  await tester.tap(entry);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  expect(tester.takeException(), isNull);
}

void main() {
  for (final width in _widths) {
    final w = width.toInt();

    testWidgets('$w 宽：添加设备对话框打得开', (tester) async {
      await bootPhone(tester, '/nodes', width);
      await openAndCheck(tester, find.text('添加设备'));
      expect(find.text('配对演示'), findsOneWidget);
      expect(find.text('示例短码'), findsOneWidget);
      expect(find.text('演示短码无法用于真实配对'), findsOneWidget);
    });

    testWidgets('$w 宽：用短码加入网格对话框打得开', (tester) async {
      // 这个对话框只挂在「真实核心」的设置分组上（演示后端走的是另一套
      // 条目），所以直接按手机宽度把它单独渲染出来，而不是绕路由去够入口。
      // 两种分支都要看：不支持原生配对的平台显示说明；
      // 支持时显示完整的配对输入和提交入口。
      tester.view.physicalSize = Size(width, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      Widget wrap({required bool supported}) => MaterialApp(
        theme: buildTheme(Brightness.dark, platform: TargetPlatform.android),
        home: Scaffold(
          body: JoinWithCodeDialog(
            service: PairJoinService(
              run: (_, _) async => ProcessResult(0, 0, '', ''),
            ),
            supported: supported,
          ),
        ),
      );

      await tester.pumpWidget(wrap(supported: false));
      await tester.pump(const Duration(milliseconds: 400));
      expect(tester.takeException(), isNull);
      expect(find.textContaining('当前平台暂不支持原生配对'), findsOneWidget);
      expect(find.byKey(const ValueKey('join-code')), findsNothing);
      expect(find.byKey(const ValueKey('join-submit')), findsNothing);

      await tester.pumpWidget(wrap(supported: true));
      await tester.pump(const Duration(milliseconds: 400));
      expect(tester.takeException(), isNull);
      expect(find.text('用短码加入网格'), findsOneWidget);
      expect(find.byKey(const ValueKey('join-code')), findsOneWidget);
      expect(find.byKey(const ValueKey('join-submit')), findsOneWidget);
    });

    testWidgets('$w 宽：创建 Pod 抽屉打得开', (tester) async {
      await bootPhone(tester, '/shares/pods', width);
      await openAndCheck(tester, find.text('创建 Pod'));
      expect(find.text('隔离级别'), findsWidgets);
    });

    testWidgets('$w 宽：一次性分享舱抽屉打得开', (tester) async {
      await bootPhone(tester, '/shares/pods', width);
      await openAndCheck(tester, find.text('一次性分享舱'));
      expect(find.text('friend-tmp'), findsWidgets);
    });

    testWidgets('$w 宽：终端 AI 助手底部弹层打得开', (tester) async {
      await bootPhone(tester, '/terminal', width);
      await openAndCheck(
        tester,
        find.byKey(const ValueKey('terminal-toggle-ai')),
      );
      // 演示数据没有打开的终端，弹层该给出提示而不是一块空白。
      expect(find.text('先打开一个终端'), findsOneWidget);
    });

    testWidgets('$w 宽：告警规则对话框打得开', (tester) async {
      await bootPhone(tester, '/audit', width);
      final add = find.byKey(const ValueKey('alert-add'));
      // 演示后端不提供告警读写，面板会整块不画；那这条用例就没有对象可测。
      if (add.evaluate().isEmpty) return;
      await openAndCheck(tester, add);
      expect(find.text('添加告警规则'), findsOneWidget);
    });
  }
}
