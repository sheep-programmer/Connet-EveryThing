import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 手机宽度下每条路由的冒烟检查。
///
/// 这个文件不断言具体排版，只保证「画得出来」：widget 测试里一旦出现
/// RenderFlex 溢出、布局无限约束或渲染期异常，用例本身就会失败。所以
/// 每加一个页面，只要把路由补进这张表，窄屏压坏就会立刻变成红灯，而不是
/// 等有人拿手机翻到那一页才发现。

const _routes = <String>[
  '/', // 仪表盘（MenuPage）
  '/overview',
  '/nodes',
  '/nodes/air',
  '/nodes/desk',
  '/nodes/nas', // 走中继的节点
  '/nodes/phone',
  '/terminal',
  '/shares',
  '/shares/pods',
  '/shares/pods/air/agent-box',
  '/shares/jobs',
  '/shares/inference',
  '/shares/cluster',
  '/shares/grants',
  '/audit',
  '/settings',
];

/// 两种手机宽度：390 是 iPhone 的逻辑宽，360 是常见安卓机的；360 更窄，
/// 挤在同一行里的文字最容易在这里露出来。
const _widths = <double>[390, 360];

void main() {
  for (final width in _widths) {
    for (final path in _routes) {
      testWidgets('$path 在 ${width.toInt()} 宽下画得出来', (tester) async {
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
        // 一次有界的 pump：让首帧、异步数据与进场动画都走完，但不等真的
        // 计时器——自动刷新会让 pumpAndSettle 永远等下去。
        await tester.pump(const Duration(milliseconds: 400));
        expect(tester.takeException(), isNull);
        // 页面真的画出来了，断言才不是空洞地通过。
        expect(find.byType(MaterialApp), findsOneWidget);
      });
    }
  }
}
