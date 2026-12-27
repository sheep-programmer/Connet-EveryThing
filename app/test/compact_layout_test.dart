import 'dart:ui' show CheckedState, SemanticsAction, Tristate;

import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/core/live_operations.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/data/models.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/design/widgets/approval_card.dart';
import 'package:cet_app/design/widgets/event_tile.dart';
import 'package:cet_app/design/widgets/link_line.dart';
import 'package:cet_app/design/widgets/press_feedback.dart';
import 'package:cet_app/design/widgets/segmented.dart';
import 'package:cet_app/design/widgets/term.dart';
import 'package:cet_app/features/command_palette.dart';
import 'package:cet_app/shell/nav.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show SemanticsData, SemanticsNode;
import 'package:flutter_test/flutter_test.dart';

/// 手机端（390×844）的排版约束。这些不是「看起来还行」的截图检查，
/// 而是把窄屏上已经被压坏过的地方固定成断言：顶栏不再重复页面标题、
/// 待审批徽标只占一个图标的位置、设备列表不再截断、筛选芯片不折行。

const _phone = Size(390, 844);

Future<MockMeshRepository> bootPhone(
  WidgetTester tester, {
  String path = '/',
}) async {
  tester.view.physicalSize = _phone;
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
  return repo;
}

String pathOf(WidgetTester tester) =>
    (tester.element(find.byType(NavScope)).widget as NavScope).notifier!.path;

/// 顶栏里实际画出来的文字。
List<String> topBarTexts(WidgetTester tester) {
  final bar = tester.getRect(find.byKey(const ValueKey('compact-bar')));
  final out = <String>[];
  for (final element in find.byType(Text).evaluate()) {
    final data = (element.widget as Text).data;
    if (data == null) continue;
    final box = element.renderObject! as RenderBox;
    if (!box.hasSize) continue;
    if (bar.contains(box.localToGlobal(Offset.zero))) out.add(data);
  }
  return out;
}

void main() {
  group('顶栏', () {
    for (final (path, title) in [
      ('/nodes', '设备'),
      ('/shares/pods', '共享算力'),
      ('/audit', '审计'),
      ('/settings', '设置'),
    ]) {
      testWidgets('$path 的顶栏不重复页面标题', (tester) async {
        await bootPhone(tester, path: path);
        final texts = topBarTexts(tester);
        // 顶栏还在，只是不再写目的地。
        expect(texts, contains('CET'));
        expect(texts, isNot(contains(title)));
      });
    }

    testWidgets('待审批只占一个图标宽，点开去审计页', (tester) async {
      await bootPhone(tester);
      final badge = find.byKey(const ValueKey('compact-approvals'));
      expect(badge, findsOneWidget);
      // 它是个跳转入口，不该长得像一条横幅。
      expect(tester.getSize(badge).width, lessThan(64));
      await tester.tap(badge);
      await tester.pump(const Duration(milliseconds: 400));
      expect(pathOf(tester), '/audit');
    });
  });

  group('设备页', () {
    testWidgets('手机上仍有「添加设备」入口', (tester) async {
      await bootPhone(tester, path: '/nodes');
      expect(find.text('添加设备'), findsOneWidget);
    });

    testWidgets('筛选芯片排成一行横向滑动，视图切换留在标题区', (tester) async {
      await bootPhone(tester, path: '/nodes');
      // TermChip 用 Text.rich 画标签，按控件取而不是按文字取。
      Finder chip(String label) =>
          find.byWidgetPredicate((w) => w is TermChip && w.label == label);
      final chips = ['全部', '在线', '走中继', '离线'];
      for (final label in chips) {
        expect(chip(label), findsOneWidget);
      }
      final tops = [for (final label in chips) tester.getRect(chip(label)).top];
      for (final top in tops) {
        expect(top, closeTo(tops.first, 0.5));
      }
      final scroller = tester.widget<SingleChildScrollView>(
        find
            .ancestor(
              of: chip('走中继'),
              matching: find.byType(SingleChildScrollView),
            )
            .first,
      );
      expect(scroller.scrollDirection, Axis.horizontal);
      expect(find.text('拓扑'), findsOneWidget);
    });

    testWidgets('筛选芯片可通过无障碍点击并筛选设备', (tester) async {
      final semantics = tester.ensureSemantics();
      await bootPhone(tester, path: '/nodes');
      final offline = find.byWidgetPredicate(
        (w) => w is TermChip && w.label == '离线',
      );
      expect(
        tester
            .getSemantics(offline)
            .getSemanticsData()
            .hasAction(SemanticsAction.tap),
        isTrue,
      );

      tester.semantics.tap(find.semantics.byLabel('离线'));
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('Mac mini'), findsOneWidget);
      expect(find.text('笔记本 air'), findsNothing);
      expect(find.text('工作站 desk'), findsNothing);
      semantics.dispose();
    });

    testWidgets('设备名和路径分成两行，不被表格列宽截断', (tester) async {
      await bootPhone(tester, path: '/nodes');
      // 表格里这两列在手机上会被截成「笔记本 …」「局域网直连 …」；
      // 手机版把它们拆成两行，所以两条文字的基线一定不在一行上。
      final name = find.text('笔记本 air');
      final path = find.textContaining('局域网直连').first;
      expect(name, findsOneWidget);
      expect(
        tester.getRect(path).top,
        greaterThan(tester.getRect(name).bottom - 1),
      );
      expect(find.textContaining('CPU '), findsWidgets);
    });

    testWidgets('配对时的四格图案在手机宽度内排得下', (tester) async {
      await bootPhone(tester, path: '/nodes');
      await tester.tap(find.text('添加设备'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('模拟：对方已扫码'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      // 四格写死 68 宽 + 左右各 6 的间距，加上对话框 28 的内边距，
      // 在 390 宽的屏幕上溢出 49px，debug 版第四格被裁掉并画上黄黑条纹。
      for (final icon in [
        Icons.rocket_launch_rounded,
        Icons.local_florist_rounded,
        Icons.anchor_rounded,
        Icons.diamond_rounded,
      ]) {
        final rect = tester.getRect(find.byIcon(icon));
        expect(rect.left, greaterThanOrEqualTo(0));
        expect(rect.right, lessThanOrEqualTo(_phone.width));
      }
      // 四格等高，没有一格被压扁。
      final heights = [
        for (final icon in [Icons.rocket_launch_rounded, Icons.diamond_rounded])
          tester.getRect(find.byIcon(icon)).height,
      ];
      expect(heights.first, closeTo(heights.last, 0.5));
    });

    testWidgets('设备详情不再重复底边栏已有的返回入口', (tester) async {
      await bootPhone(tester, path: '/nodes/desk');
      expect(find.text('‹ 设备列表'), findsNothing);
      // 详情本身渲染出来了，上面的断言才不是空洞地通过。
      expect(find.text('工作站 desk'), findsWidgets);
    });

    testWidgets('拓扑视图带线型图例，和总览页说的是同一件事', (tester) async {
      await bootPhone(tester, path: '/nodes');
      await tester.tap(find.text('拓扑'));
      await tester.pump(const Duration(milliseconds: 400));
      // 图里通往「存储 nas」的那条黄虚线，没有图例就只是一条看不懂颜色的线。
      expect(find.byType(TopologyLegend), findsOneWidget);
      expect(find.text('直连  '), findsOneWidget);
      expect(find.text('中继'), findsOneWidget);
      // 窄屏上标题和图标都得完整留在面板头里，不能被图例挤成省略号。
      expect(
        tester.getRect(find.text('网络拓扑')).right,
        lessThan(tester.getRect(find.text('直连  ')).left),
      );
    });

    testWidgets('拓扑视图应用设备筛选', (tester) async {
      await bootPhone(tester, path: '/nodes');
      await tester.tap(find.text('拓扑'));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(
        find.byWidgetPredicate((w) => w is TermChip && w.label == '离线'),
      );
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('Mac mini'), findsOneWidget);
      expect(find.text('笔记本 air'), findsNothing);
      expect(find.text('工作站 desk'), findsNothing);
      expect(find.text('存储 nas'), findsNothing);
      expect(find.text('手机 phone'), findsNothing);
      expect(find.text('平板 pad'), findsNothing);
    });

    testWidgets('拓扑筛选无结果时显示空状态', (tester) async {
      final repo = await bootPhone(tester, path: '/nodes');
      repo.nodes.removeWhere((n) => !n.online);
      repo.tick();
      await tester.tap(find.text('拓扑'));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(
        find.byWidgetPredicate((w) => w is TermChip && w.label == '离线'),
      );
      await tester.pump(const Duration(milliseconds: 400));

      expect(tester.takeException(), isNull);
      expect(find.text('没有符合条件的设备'), findsOneWidget);
    });

    testWidgets('拓扑只有一个节点时完整居中显示', (tester) async {
      final repo = await bootPhone(tester, path: '/nodes');
      repo.nodes.removeWhere((n) => !n.isSelf);
      repo.tick();
      await tester.tap(find.text('拓扑'));
      await tester.pump(const Duration(milliseconds: 400));

      final canvas = tester.getRect(find.byType(MeshTopology));
      final node = tester.getRect(
        find
            .ancestor(
              of: find.text('笔记本 air'),
              matching: find.byType(PressFeedback),
            )
            .first,
      );
      expect(node.center.dx, closeTo(canvas.center.dx, 0.5));
      expect(node.top, greaterThanOrEqualTo(canvas.top));
      expect(node.bottom, lessThanOrEqualTo(canvas.bottom));
      expect(tester.takeException(), isNull);
    });

    testWidgets('拓扑动画只推进绘制，不逐帧重建 painter', (tester) async {
      await bootPhone(tester, path: '/nodes');
      await tester.tap(find.text('拓扑'));
      await tester.pump(const Duration(milliseconds: 400));

      CustomPaint topologyPaint() => tester
          .widgetList<CustomPaint>(
            find.descendant(
              of: find.byType(MeshTopology),
              matching: find.byType(CustomPaint),
            ),
          )
          .singleWhere(
            (paint) =>
                paint.painter.runtimeType.toString() == '_TopologyPainter',
          );

      final before = topologyPaint().painter;
      await tester.pump(const Duration(milliseconds: 120));
      final after = topologyPaint().painter;
      expect(identical(before, after), isTrue);
    });

    testWidgets('240 宽分栏里的多节点拓扑不裁切节点', (tester) async {
      final repo = MockMeshRepository(autoTick: false);
      addTearDown(repo.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark, platform: TargetPlatform.macOS),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 240,
                height: 360,
                child: MeshTopology(nodes: repo.nodes),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 400));

      final canvas = tester.getRect(find.byType(MeshTopology));
      final nodes = find.descendant(
        of: find.byType(MeshTopology),
        matching: find.byType(PressFeedback),
      );
      expect(nodes.evaluate().length, greaterThan(1));
      for (final element in nodes.evaluate()) {
        final rect = tester.getRect(find.byWidget(element.widget));
        expect(rect.left, greaterThanOrEqualTo(canvas.left));
        expect(rect.right, lessThanOrEqualTo(canvas.right));
      }
    });

    testWidgets('空拓扑不启动循环动画', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark, platform: TargetPlatform.macOS),
          home: const Scaffold(body: MeshTopology(nodes: [])),
        ),
      );
      await tester.pump();
      expect(tester.binding.transientCallbackCount, 0);
    });
  });

  testWidgets('大仓搜索栏与添加设备按钮在手机上同行显示且不溢出', (tester) async {
    await bootPhone(tester);
    final search = find.byKey(const ValueKey('vault-search'));
    final add = find.byKey(const ValueKey('vault-add-device'));
    expect(search, findsOneWidget);
    expect(add, findsOneWidget);
    expect(tester.getRect(search).right, lessThan(tester.getRect(add).left));
    expect(tester.getRect(add).right, lessThanOrEqualTo(_phone.width));
  });

  group('终端', () {
    testWidgets('设备卡片铺满一行，不留半屏空白', (tester) async {
      await bootPhone(tester, path: '/terminal');
      final card = find.byKey(const ValueKey('terminal-card-air'));
      expect(card, findsOneWidget);
      final width = tester.getSize(card).width;
      // 390 减去两侧 16 的内边距；固定 236 宽会在右边空出小半屏。
      expect(width, greaterThan(330));
    });

    testWidgets('手机上的设备卡不再重复写「打开终端」', (tester) async {
      await bootPhone(tester, path: '/terminal');
      final card = find.byKey(const ValueKey('terminal-card-air'));
      // 整张卡就是按钮，卡里再写一遍「打开终端」只是重复；四台设备就是
      // 四张两百多像素的卡，第一屏全给它们了。
      expect(
        find.descendant(of: card, matching: find.text('打开终端')),
        findsNothing,
      );
      expect(tester.getSize(card).height, lessThan(80));
    });

    testWidgets('手机上的设备列表从顶部开始，不垂直居中', (tester) async {
      await bootPhone(tester, path: '/terminal');
      final card = find.byKey(const ValueKey('terminal-card-air'));
      final title = find.text('打开一个终端');
      // 居中会把第一张卡推到屏幕中间，上面空出两百多像素。
      expect(
        tester.getRect(card).top - tester.getRect(title).bottom,
        lessThan(120),
      );
    });

    testWidgets('顶栏第一个按钮是返回，而且分屏按钮在手机上收起', (tester) async {
      await bootPhone(tester, path: '/terminal');
      final back = find.byKey(const ValueKey('terminal-back-menu'));
      expect(back, findsOneWidget);
      expect(
        find.descendant(
          of: back,
          matching: find.byIcon(Icons.arrow_back_rounded),
        ),
        findsOneWidget,
      );
      // 手机上每多一个图标，标签区就少一格；分屏在这里也没有可读宽度。
      expect(find.byKey(const ValueKey('terminal-split-right')), findsNothing);
      expect(find.byKey(const ValueKey('terminal-split-down')), findsNothing);
    });

    testWidgets('手机上的设备列表自带返回，不把人困在里面', (tester) async {
      await bootPhone(tester, path: '/terminal');
      // 窄屏下设备列表整屏替换工作区，连工具栏都一起盖掉了；
      // 没有返回按钮的话，点开它之后屏幕上就找不到任何出口。
      await tester.tap(find.byKey(const ValueKey('terminal-toggle-vault')));
      await tester.pumpAndSettle();
      final back = find.byKey(const ValueKey('terminal-vault-back'));
      expect(back, findsOneWidget);
      await tester.tap(back);
      await tester.pumpAndSettle();
      // 退回来之后工具栏也跟着回来了。
      expect(find.byKey(const ValueKey('terminal-back-menu')), findsOneWidget);
    });
  });

  group('窄屏表格', () {
    testWidgets('共享算力的分栏条不用横向拨动就能看全', (tester) async {
      await bootPhone(tester, path: '/shares/pods');
      // 五个标签加上间距原本有 430 宽，比 390 屏减内边距还宽；拨动一下
      // 「共享 Pod」的「共」就被推到屏幕外，看着像标签丢了字。
      final bar = tester.state<ScrollableState>(
        find
            .ancestor(
              of: find.byKey(const ValueKey('shares-tab-0')),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      expect(bar.position.axis, Axis.horizontal);
      expect(bar.position.maxScrollExtent, 0);
      for (final label in ['Pod', '任务', '推理', '集群', '授权']) {
        expect(find.text(label), findsWidgets);
      }
    });

    testWidgets('共享算力标签可通过无障碍点击切换', (tester) async {
      final semantics = tester.ensureSemantics();
      await bootPhone(tester, path: '/shares/pods');
      final tab = find.byKey(const ValueKey('shares-tab-1'));
      expect(
        tester
            .getSemantics(tab)
            .getSemanticsData()
            .hasAction(SemanticsAction.tap),
        isTrue,
      );

      tester.semantics.tap(find.semantics.byLabel('任务'));
      await tester.pump(const Duration(milliseconds: 400));

      expect(pathOf(tester), '/shares/jobs');
      expect(find.text('finetune-lora'), findsOneWidget);
      semantics.dispose();
    });

    testWidgets('Pod 复选框有独立名称和状态，并可通过无障碍勾选', (tester) async {
      final semantics = tester.ensureSemantics();
      await bootPhone(tester, path: '/shares/pods');
      final checkbox = find.semantics.byLabel('选择 agent-box');
      expect(checkbox, findsOneWidget);
      var data = checkbox.evaluate().single.getSemanticsData();
      expect(data.flagsCollection.isChecked, CheckedState.isFalse);
      expect(data.hasAction(SemanticsAction.tap), isTrue);

      tester.semantics.tap(checkbox);
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('已选 1 个'), findsOneWidget);
      data = checkbox.evaluate().single.getSemanticsData();
      expect(data.flagsCollection.isChecked, CheckedState.isTrue);
      expect(pathOf(tester), '/shares/pods');
      semantics.dispose();
    });

    testWidgets('全选复选框有名称和状态，并可通过无障碍切换', (tester) async {
      final semantics = tester.ensureSemantics();
      final repo = await bootPhone(tester, path: '/shares/pods');
      final selectAll = find.semantics.byLabel('全选可管理的 Pod');
      expect(selectAll, findsOneWidget);
      expect(
        selectAll
            .evaluate()
            .single
            .getSemanticsData()
            .flagsCollection
            .isChecked,
        CheckedState.isFalse,
      );

      tester.semantics.tap(selectAll);
      await tester.pump(const Duration(milliseconds: 400));

      final manageable = repo.allPods.where((p) => repo.manages(p.nodeId));
      expect(find.text('已选 ${manageable.length} 个'), findsOneWidget);
      final clearAll = find.semantics.byLabel('取消全选');
      expect(
        clearAll.evaluate().single.getSemanticsData().flagsCollection.isChecked,
        CheckedState.isTrue,
      );
      tester.semantics.tap(clearAll);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.textContaining('已选 '), findsNothing);
      semantics.dispose();
    });

    testWidgets('总览的设备面板用两行式，设备名不被截断', (tester) async {
      await bootPhone(tester, path: '/overview');
      // 三列表格在 390 宽时会把「笔记本 air」压成「笔…」；两行式里名字独占一行。
      final name = find.text('笔记本 air');
      expect(name, findsWidgets);
      final path = find.textContaining('局域网直连').first;
      expect(
        tester.getRect(path).top,
        greaterThan(tester.getRect(name.first).bottom - 1),
      );
    });

    testWidgets('任务表的任务名和进度分成两行', (tester) async {
      await bootPhone(tester, path: '/shares/jobs');
      final name = find.text('finetune-lora');
      expect(name, findsOneWidget);
      final where = find.text('工作站 desk/ml');
      expect(where, findsWidgets);
      // 名字在上、Pod 路径在下，说明没有走桌面端三列表格。
      expect(
        tester.getRect(where.first).top,
        greaterThan(tester.getRect(name).bottom - 1),
      );
      // 名字宽度足够显示完整名称，而不是被列宽挤到省略号。
      expect(tester.getSize(name).width, greaterThan(70));
    });

    testWidgets('没有进度的任务显示耗时，不重复状态', (tester) async {
      await bootPhone(tester, path: '/shares/jobs');
      // 第一行的状态芯片已经写着「运行中」；右侧原来又写「进行中…」。
      expect(find.textContaining('进行中…'), findsNothing);
      // 桌面的「耗时」列在手机上被藏掉，改成占这一格。
      expect(find.text('6 分 40 秒'), findsOneWidget);
      // 排队中的任务耗时为零，显示 0 秒会像卡住。
      expect(find.text('—'), findsWidgets);
    });

    testWidgets('Pod 表把宿主和磁盘留在第二行', (tester) async {
      await bootPhone(tester, path: '/shares/pods');
      final name = find.text('agent-box');
      expect(name, findsOneWidget);
      // 桌面表格在手机上会把「宿主」「隔离级别」整列藏掉，磁盘条也被压成半截。
      final detail = find.textContaining('笔记本 air · T3');
      expect(detail, findsOneWidget);
      expect(
        tester.getRect(detail).top,
        greaterThan(tester.getRect(name).bottom - 1),
      );
      expect(find.text('12/80G'), findsOneWidget);
    });

    testWidgets('推理端点表把宿主、延迟、吞吐留在第二行', (tester) async {
      await bootPhone(tester, path: '/shares/inference');
      final model = find.text('qwen3-32b');
      expect(model, findsOneWidget);
      // 桌面表格在手机上只留「模型 / 负载」，选端点最需要的宿主和延迟都没了。
      final detail = find.textContaining('工作站 desk · Q4_K_M');
      expect(detail, findsOneWidget);
      expect(
        tester.getRect(detail).top,
        greaterThan(tester.getRect(model).bottom - 1),
      );
      expect(find.textContaining('tok/s'), findsWidgets);
    });

    testWidgets('嵌入端点的第二行不把「嵌入」写两遍', (tester) async {
      await bootPhone(tester, path: '/shares/inference');
      // 量化和吞吐在桌面表格里是两列；挤进一行后 bge-m3 曾经变成
      // 「存储 nas · FP16 · 嵌入 · 140ms · 嵌入」。
      final detail = find.textContaining('存储 nas · FP16');
      expect(detail, findsOneWidget);
      expect((tester.widget<Text>(detail).data!).split('嵌入').length - 1, 1);
    });

    testWidgets('授权表的说明文字独占一行，不被撤销按钮挤掉', (tester) async {
      await bootPhone(tester, path: '/shares/grants');
      final tenant = find.text('朋友 Lin');
      expect(tenant, findsOneWidget);
      final detail = find.textContaining('friend-tmp · 一次性分享');
      expect(detail, findsOneWidget);
      // 之前「+1h / 撤销」挂在整行右侧，说明文字只剩半行，截成「1h42…」。
      expect(
        tester.getRect(detail).top,
        greaterThan(tester.getRect(tenant).bottom - 1),
      );
      final revoke = find.byWidgetPredicate(
        (w) => w is TermAction && w.label == '撤销',
      );
      // 按钮回到第一行：与租户名同排，且不再侵占说明文字的宽度。
      expect(
        tester.getRect(revoke.first).top,
        lessThan(tester.getRect(detail).top),
      );
    });
  });

  group('审计页', () {
    testWidgets('待审批默认收起，审计日志留在第一屏', (tester) async {
      await bootPhone(tester, path: '/audit');
      // 两张审批卡各自带一整屏的内容；默认铺开时，下面的日志要滑很久才看得到。
      expect(find.byType(ApprovalCard), findsNothing);
      expect(find.text('待审批'), findsOneWidget);
      // 收起不等于藏起来：标题下面那行摘要说明是谁在等、多久后作废。
      expect(find.textContaining('后自动拒绝'), findsOneWidget);
      // 日志第一组落在首屏内，而不是被审批卡顶到两屏以下。
      final today = find.text('今天');
      expect(today, findsOneWidget);
      expect(tester.getRect(today).top, lessThan(_phone.height - 60));
    });

    testWidgets('待审批标题可通过无障碍展开', (tester) async {
      final semantics = tester.ensureSemantics();
      await bootPhone(tester, path: '/audit');
      final header = find.semantics.byLabel(RegExp(r'(^|\n)展开待审批(\n|$)'));
      expect(header, findsOneWidget);
      expect(find.byType(ApprovalCard), findsNothing);
      expect(
        header.evaluate().single.getSemanticsData().hasAction(
          SemanticsAction.tap,
        ),
        isTrue,
      );

      tester.semantics.tap(header);
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.byType(ApprovalCard), findsNWidgets(2));
      expect(
        find.semantics.byLabel(RegExp(r'(^|\n)收起待审批(\n|$)')),
        findsOneWidget,
      );
      semantics.dispose();
    });

    testWidgets('点标题展开待审批，卡片才建树', (tester) async {
      await bootPhone(tester, path: '/audit');
      await tester.tap(find.text('待审批'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(ApprovalCard), findsNWidgets(2));
      // 收起的摘要行整句消失（它带括号收尾）；卡片自己的倒计时仍写着
      // 「后自动拒绝」，那是卡片的一部分，不算摘要残留。
      expect(find.textContaining('后自动拒绝）'), findsNothing);
      // 再点一次收回去。
      await tester.tap(find.text('待审批'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(ApprovalCard), findsNothing);
    });

    testWidgets('只有最近一天的日志默认铺开', (tester) async {
      tester.view.physicalSize = _phone;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final repo = MockMeshRepository(autoTick: false);
      addTearDown(repo.dispose);
      // 演示数据都在最近 20 小时内，可能是同一天；补一条三天前的记录，
      // 让「更早的那天」确实存在。
      repo.events.add(
        ActivityEvent(
          time: DateTime.now().subtract(const Duration(days: 3)),
          kind: EventKind.security,
          title: '三天前的一次拒绝',
        ),
      );
      await tester.pumpWidget(
        CetApp(
          repo: repo,
          platformOverride: TargetPlatform.android,
          initialPath: '/audit',
        ),
      );
      await tester.pump(const Duration(milliseconds: 400));

      // 演示数据是「现在往前推若干小时」，跨过午夜就会分成昨天 / 今天两组，
      // 所以不能断言「只有一组是收起的」——那要看跑测试时几点。这里按
      // 语义断言：三天前那一组必须收起，最近那一天之外的事件行都不建树。
      final older = find.byWidgetPredicate(
        (w) =>
            w is TermPanel &&
            w.zh != '待审批' &&
            w.collapsible &&
            w.collapsedHint == '三天前的一次拒绝',
      );
      expect(older, findsOneWidget);
      // 收起的那组只剩标题和一行摘要，事件行不建树。
      expect(find.text('三天前的一次拒绝'), findsOneWidget);
      final newest = repo.events
          .map((e) => e.time)
          .reduce((a, b) => a.isAfter(b) ? a : b);
      bool sameDay(DateTime a, DateTime b) =>
          a.year == b.year && a.month == b.month && a.day == b.day;
      final todayCount = repo.events
          .where((e) => sameDay(e.time, newest))
          .length;
      expect(
        tester.widgetList<EventLine>(find.byType(EventLine)).length,
        todayCount,
      );
    });

    testWidgets('桌面端仍然全部展开', (tester) async {
      tester.view.physicalSize = const Size(1440, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final repo = MockMeshRepository(autoTick: false);
      addTearDown(repo.dispose);
      await tester.pumpWidget(
        CetApp(
          repo: repo,
          platformOverride: TargetPlatform.macOS,
          initialPath: '/audit',
        ),
      );
      await tester.pump(const Duration(milliseconds: 400));
      // 宽屏上一屏能放下，收起反而多一次点击。
      expect(find.byType(ApprovalCard), findsNWidgets(2));
      expect(
        tester.widgetList<EventLine>(find.byType(EventLine)).length,
        repo.events.length,
      );
    });
  });

  group('创建 Pod 抽屉', () {
    testWidgets('隔离级别的分段控件用短标签，整条塞得进手机', (tester) async {
      await bootPhone(tester, path: '/shares/pods');
      await tester.tap(find.text('创建 Pod'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      // 四个级别的全名连起来比抽屉还宽，曾经溢出 185px，debug 版直接画成
      // 黄黑条纹。手机上改用短标签，全名和解释留在下面那行提示里。
      expect(find.text('存储'), findsOneWidget);
      expect(find.text('WASM'), findsOneWidget);
      expect(find.text('微虚机'), findsOneWidget);
      expect(find.text('T2 原生进程舱'), findsNothing);
      // 抽屉内边距 24×2，控件不能宽过剩余宽度。
      final seg = tester.getSize(
        find
            .ancestor(
              of: find.text('微虚机'),
              matching: find.byType(CetSegmented<IsolationTier>),
            )
            .first,
      );
      expect(seg.width, lessThanOrEqualTo(_phone.width - 48));
    });
  });

  group('设置页', () {
    testWidgets('AI 设置输入框有与可见标题一致的无障碍名称', (tester) async {
      final semantics = tester.ensureSemantics();
      await bootPhone(tester, path: '/settings');
      for (final (key, label) in [
        ('ai-endpoint', '模型服务地址'),
        ('ai-model', '模型名'),
        ('ai-api-key', 'API 密钥（可选）'),
      ]) {
        final field = find.byKey(ValueKey(key));
        await tester.dragUntilVisible(
          field,
          find.byType(Scrollable).first,
          const Offset(0, -300),
        );
        await tester.pump(const Duration(milliseconds: 400));
        final editable = find.descendant(
          of: field,
          matching: find.byType(EditableText),
        );
        expect(
          tester.getSemantics(editable).getSemanticsData().label,
          contains(label),
        );
      }
      semantics.dispose();
    });

    testWidgets('AI 风险上限暴露选中状态并随切换更新', (tester) async {
      final semantics = tester.ensureSemantics();
      await bootPhone(tester, path: '/settings');
      final riskTitle = find.text('AI 的风险上限');
      await tester.dragUntilVisible(
        riskTitle,
        find.byType(Scrollable).first,
        const Offset(0, -300),
      );
      await tester.pump(const Duration(milliseconds: 400));

      SemanticsFinder risk(String label) => find.semantics.byLabel(label);
      SemanticsData data(FinderBase<SemanticsNode> finder) =>
          finder.evaluate().single.getSemanticsData();

      for (final label in ['风险 L0 只读', '风险 L1 沙箱内修改', '风险 L3 影响本机']) {
        expect(risk(label), findsOneWidget);
        expect(data(risk(label)).flagsCollection.isSelected, Tristate.isFalse);
        expect(data(risk(label)).hasAction(SemanticsAction.tap), isTrue);
      }
      expect(
        data(risk('风险 L2 沙箱内高影响')).flagsCollection.isSelected,
        Tristate.isTrue,
      );

      final disabled = risk('风险 L4 不可逆 / 安全相关');
      expect(disabled, findsOneWidget);
      expect(data(disabled).flagsCollection.isSelected, Tristate.isFalse);
      expect(data(disabled).hasAction(SemanticsAction.tap), isFalse);

      tester.semantics.tap(risk('风险 L1 沙箱内修改'));
      await tester.pump(const Duration(milliseconds: 400));

      expect(
        data(risk('风险 L1 沙箱内修改')).flagsCollection.isSelected,
        Tristate.isTrue,
      );
      expect(
        data(risk('风险 L2 沙箱内高影响')).flagsCollection.isSelected,
        Tristate.isFalse,
      );
      expect(find.textContaining('--max-risk 1'), findsOneWidget);
      semantics.dispose();
    });

    testWidgets('添加自建中继是独立的无障碍按钮', (tester) async {
      final semantics = tester.ensureSemantics();
      await bootPhone(tester, path: '/settings');
      final button = find.byWidgetPredicate(
        (w) => w is TermAction && w.label == '添加自建中继',
      );
      await tester.dragUntilVisible(
        button,
        find.byType(Scrollable).first,
        const Offset(0, -300),
      );
      await tester.pump(const Duration(milliseconds: 400));

      final semanticButton = find.semantics.byLabel('添加自建中继');
      expect(semanticButton, findsOneWidget);
      final node = semanticButton.evaluate().single;
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      expect(node.rect.size, tester.getSize(button));
      semantics.dispose();
    });
  });

  group('命令片段', () {
    testWidgets('网关地址不被拆成两行', (tester) async {
      await bootPhone(tester, path: '/shares/inference');
      // 交给 Text 自动换行会断成 `http://` / `127.0.0.1:4788/v1`，照抄就错。
      expect(find.text('http://127.0.0.1:4788/v1'), findsOneWidget);
      expect(find.textContaining('export OPENAI_BASE_URL='), findsOneWidget);
      // 两条命令各画一个提示符；续行不再重复，改成悬挂缩进。
      expect(
        find.descendant(of: find.byType(CodeBlock), matching: find.text(r'$ ')),
        findsNWidgets(2),
      );
    });

    testWidgets('MCP 命令不在 -- 和参数名之间断开', (tester) async {
      await bootPhone(tester, path: '/settings');
      await tester.dragUntilVisible(
        find.text('接入命令'),
        find.byType(Scrollable).first,
        const Offset(0, -300),
      );
      await tester.pump(const Duration(milliseconds: 400));
      // 之前折在 `--` / `profile` 之间，读起来像两个参数。
      expect(find.textContaining('--profile agent'), findsOneWidget);
      expect(find.text('--'), findsNothing);
    });
  });

  group('远程会话', () {
    testWidgets('工具条整条留在 390 宽的屏幕里', (tester) async {
      await bootPhone(tester, path: '/nodes/desk');
      final entry = find.byWidgetPredicate(
        (w) => w is TermAction && w.label == '远程桌面',
        description: 'TermAction(远程桌面)',
      );
      await tester.ensureVisible(entry.first);
      await tester.tap(entry.first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      // 连接是 1800 ms 的演示延时，等它过完工具条才出现。
      await tester.pump(const Duration(milliseconds: 1800));

      final bar = find.byKey(const ValueKey('session-toolbar'));
      expect(bar, findsOneWidget);
      // 九个按钮按 48 的默认点击区排下来要 480 宽，390 的屏幕右边直接
      // 溢出 37 像素，debug 版画黄黑条纹，release 版被裁掉。
      final rect = tester.getRect(bar);
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(_phone.width));
      // 工具条本身也得真的放得下所有按钮，而不是靠横向滚动藏起来。
      for (final icon in [
        Icons.keyboard_alt_rounded,
        Icons.content_paste_rounded,
        Icons.folder_open_rounded,
        Icons.monitor_rounded,
        Icons.volume_up_rounded,
        Icons.tune_rounded,
        Icons.mouse_rounded,
        Icons.auto_awesome_rounded,
        Icons.keyboard_arrow_down_rounded,
      ]) {
        final r = tester.getRect(find.byIcon(icon));
        expect(r.left, greaterThanOrEqualTo(0), reason: '$icon');
        expect(r.right, lessThanOrEqualTo(_phone.width), reason: '$icon');
      }
      // 手机上「AI 视图」只剩图标，文字标签会多占 90 宽。
      expect(find.text('AI 视图'), findsNothing);
    });
  });

  group('命令面板', () {
    testWidgets('键盘弹出后结果列表仍在键盘上方', (tester) async {
      await bootPhone(tester);
      showCommandPalette(
        tester.element(find.byType(NavScope)),
        (tester.element(find.byType(NavScope)).widget as NavScope).notifier!,
      );
      await tester.pump(const Duration(milliseconds: 300));
      final panel = find.byKey(const ValueKey('command-palette'));
      expect(panel, findsOneWidget);
      expect(tester.getRect(panel).right, lessThanOrEqualTo(_phone.width));

      // 输入法一弹出就是 300 上下，面板原本固定 480 高、居中偏上，
      // 底部几行会整个被键盘盖住，只剩顶上一两条结果看得见。
      const keyboard = 300.0;
      tester.view.viewInsets = const FakeViewPadding(bottom: keyboard);
      addTearDown(tester.view.resetViewInsets);
      await tester.pump(const Duration(milliseconds: 300));

      final rect = tester.getRect(panel);
      expect(rect.bottom, lessThanOrEqualTo(_phone.height - keyboard));
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(
        rect.height,
        greaterThan(200),
        reason: 'still shows a usable list',
      );
      // 首屏的路由项一个不少地画得出来。
      expect(
        find.descendant(of: panel, matching: find.text('总览')),
        findsOneWidget,
      );
    });
  });

  testWidgets('手机上不出现键盘专属提示', (tester) async {
    await bootPhone(tester, path: '/settings');
    // 手机没有 Esc 组合键，挂一个 KeyCap 等于没有入口。
    expect(find.textContaining('Ctrl+Alt+Shift+Esc'), findsNothing);
    expect(find.text('立即断开'), findsOneWidget);
  });

  testWidgets('窄屏的指标条是一张清单，不再是一摞卡片', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark, platform: TargetPlatform.android),
        home: Scaffold(
          body: SizedBox(
            width: _phone.width,
            child: const KpiStrip(
              items: [
                Kpi('A', '1', zh: '甲', sub: '说明甲'),
                Kpi('B', '2', zh: '乙', sub: '说明乙'),
                Kpi('C', '3', zh: '丙', sub: '说明丙'),
                Kpi('D', '4', zh: '丁', sub: '说明丁'),
                Kpi('E', '5', zh: '戊', sub: '说明戊'),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    // 五个指标仍然一个不少，名称、数值、说明都在。
    for (final t in ['甲', '乙', '丙', '丁', '戊', '1', '2', '3', '4', '5']) {
      expect(find.text(t), findsOneWidget);
    }
    // 卡片版在这里要占三行、约 340 逻辑像素；清单版压到 200 上下，
    // 首屏才留得出位置给下面真正要看的内容。
    final height = tester.getSize(find.byType(KpiStrip)).height;
    expect(height, lessThan(240));
  });

  testWidgets('宽屏的指标条仍然是一排卡片', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark, platform: TargetPlatform.macOS),
        home: const Scaffold(
          body: SizedBox(
            width: 1100,
            child: KpiStrip(
              items: [
                Kpi('A', '1', zh: '甲'),
                Kpi('B', '2', zh: '乙'),
                Kpi('C', '3', zh: '丙'),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final height = tester.getSize(find.byType(KpiStrip)).height;
    // 一行三张卡，各自带标签和数字，高度就是一张卡的高度。
    expect(height, lessThan(140));
  });
}
