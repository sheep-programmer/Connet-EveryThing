import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/core/protocol.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/design/widgets/topology_hero.dart';
import 'package:cet_app/features/devices/device_detail.dart';
import 'package:cet_app/features/overview/mesh_topology_page.dart';
import 'package:cet_app/features/pairing/pair_qr_view.dart';
import 'package:cet_app/features/settings/about_card.dart';
import 'package:cet_app/features/settings/theme_picker.dart';
import 'package:cet_app/platform/platform_host.dart';
import 'package:cet_app/shell/nav.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<MockMeshRepository> launch(
    WidgetTester tester, {
    String path = '/',
    double width = 1360,
    bool single = false,
  }) async {
    tester.view.physicalSize = Size(width, 840);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final repo = MockMeshRepository(autoTick: false);
    addTearDown(repo.dispose);
    if (single) repo.nodes.removeWhere((node) => !node.isSelf);
    await tester.pumpWidget(
      CetApp(
        repo: repo,
        platformOverride: width < 600
            ? TargetPlatform.android
            : TargetPlatform.macOS,
        initialPath: path,
      ),
    );
    await tester.pump(const Duration(milliseconds: 420));
    return repo;
  }

  Future<void> press(WidgetTester tester, Finder target) async {
    await tester.tap(target);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 420));
  }

  Finder key(String label) => find.byKey(ValueKey(label));
  Finder logoIn(Finder parent) => find.descendant(
    of: parent,
    matching: find.image(const AssetImage('assets/branding/cet-mark.png')),
  );
  NavController nav(WidgetTester tester) =>
      NavScope.of(tester.element(key('shell-home')));

  testWidgets('收起导航文字、切换主题后仍能通过大仓打开正确的设备详情', (tester) async {
    await launch(tester);
    await press(tester, key('toggle-explorer'));
    expect(logoIn(key('shell-home')), findsOneWidget);
    await press(tester, find.byTooltip('切换为浅色'));
    expect(find.byTooltip('切换为深色'), findsOneWidget);
    await press(tester, key('toggle-explorer'));
    await press(tester, key('vault-node-desk'));
    expect(key('vault-inspector'), findsOneWidget);
    await press(tester, find.text('打开完整节点详情'));
    expect(nav(tester).path, '/nodes/desk');
  });

  testWidgets('大仓点选节点更新右侧抽屉操作目标，离线设备不会保留远控操作', (tester) async {
    final repo = await launch(tester);
    final peer = repo.nodes.firstWhere(
      (node) => node.online && !node.isSelf && node.id != 'desk',
    );
    await press(tester, key('vault-node-${peer.id}'));
    expect(
      tester.widget<DeviceActions>(find.byType(DeviceActions)).node.id,
      peer.id,
    );
    await press(
      tester,
      key('vault-node-${repo.nodes.firstWhere((node) => !node.online).id}'),
    );
    expect(find.byType(DeviceActions), findsNothing);
    await press(tester, find.byWidgetPredicate((w) => w is Semantics && w.properties.label == '在线'));
    expect(
      key('vault-node-${repo.nodes.firstWhere((node) => !node.online).id}'),
      findsNothing,
    );
  });

  testWidgets('设备清单的拓扑全景按钮可打开全屏拓扑页面并返回', (tester) async {
    await launch(tester, path: '/nodes');
    await press(tester, find.text('拓扑全景'));
    expect(find.byType(MeshTopologyPage), findsOneWidget);
    await press(tester, find.byTooltip('返回'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(MeshTopologyPage), findsNothing);
  });

  testWidgets('窄屏双倍字号可以完整显示拓扑节点和配对步骤', (tester) async {
    final repo = MockMeshRepository(autoTick: false);
    addTearDown(repo.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark, platform: TargetPlatform.android),
        home: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(2)),
          child: Scaffold(
            body: SingleChildScrollView(
              child: Column(
                children: [
                  const SizedBox(
                    width: 240,
                    child: PairSteps(step: 1, labels: ['出示身份码', '确认邀请', '已配对']),
                  ),
                  SizedBox(
                    width: 290,
                    child: MeshTopologyHero(
                      nodes: repo.nodes,
                      height: 326,
                      onSelect: (_) {},
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));
    final canvas = tester.getRect(find.byType(MeshTopologyHero));
    for (final node in repo.nodes) {
      final tile = tester.getRect(key('topo-node-${node.id}'));
      expect(tile.intersect(canvas), tile);
    }
    expect(find.text('出示身份码'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final width in [320.0, 390.0, 1360.0]) {
    testWidgets('$width 宽首次配对有可用入口', (tester) async {
      await launch(tester, width: width, single: true);
      await press(tester, key('vault-invite-card'));
      expect(find.byType(Dialog), findsOneWidget);
    });
  }

  for (final width in [360.0, 1360.0]) {
    testWidgets('$width 宽从设置目录跳转到外观', (tester) async {
      await launch(tester, path: '/settings', width: width);
      expect(find.text('检测本机'), width < 600 ? findsNothing : findsOneWidget);
      if (width < 600) {
        await press(tester, key('settings-sections'));
        await press(
          tester,
          find.descendant(
            of: find.byType(PopupMenuItem<String>),
            matching: find.text('外观'),
          ),
        );
      } else {
        await press(tester, key('jump-appearance'));
      }
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('减少动态效果').hitTestable(), findsOneWidget);
      if (width >= 600) {
        expect(
          tester
              .widget<Semantics>(
                find
                    .descendant(
                      of: key('jump-appearance'),
                      matching: find.byType(Semantics),
                    )
                    .first,
              )
              .properties
              .selected,
          isTrue,
        );
      }
      final settings = tester
          .element(find.byType(SettingsThemePicker))
          .settings;
      for (final (label, mode) in [
        ('浅色', ThemeMode.light),
        ('跟随系统', ThemeMode.system),
        ('深色', ThemeMode.dark),
      ]) {
        await press(tester, find.text(label));
        expect(settings.themeMode, mode);
      }
    });

    testWidgets('$width 宽关于栏只显示应用版本，诊断信息按需展开', (tester) async {
      final repo = await launch(tester, path: '/settings', width: width);
      if (width < 600) {
        await press(tester, key('settings-sections'));
        await press(
          tester,
          find.descendant(
            of: find.byType(PopupMenuItem<String>),
            matching: find.text('关于'),
          ),
        );
      } else {
        await press(tester, key('jump-about'));
      }
      await tester.pump(const Duration(milliseconds: 400));
      final card = key('about-details');
      expect(card.hitTestable(), findsOneWidget);
      expect(logoIn(key('shell-home')), findsOneWidget);
      expect(logoIn(card), findsOneWidget);
      expect(tester.getSize(card).height, lessThan(100));
      expect(find.text('v$appBuildName'), findsOneWidget);
      expect(find.textContaining(repo.coreInfo.name), findsNothing);
      expect(find.text('核心能力'), findsNothing);
      expect(find.text('数据后端'), findsNothing);
      final chevron = find.descendant(
        of: card,
        matching: find.byIcon(Icons.chevron_right_rounded),
      );
      expect(
        tester.getTopRight(card).dx - tester.getTopRight(chevron).dx,
        lessThan(24),
      );
      await press(tester, card);
      expect(find.text('关于 CET'), findsOneWidget);
      expect(logoIn(find.byType(Dialog)), findsOneWidget);
      expect(find.textContaining(repo.coreInfo.name), findsOneWidget);
      expect(find.text(repo.coreInfo.note!), findsNothing);
      await press(tester, find.text('诊断信息'));
      expect(find.text(repo.coreInfo.note!), findsOneWidget);
      await press(
        tester,
        find.descendant(
          of: find.byType(Dialog),
          matching: find.byTooltip('关闭'),
        ),
      );
      expect(find.byType(Dialog), findsNothing);
      expect(card.hitTestable(), findsOneWidget);
    });
  }

  testWidgets('授权状态刷新后，关闭弹窗仍停在关于栏', (tester) async {
    const channel = MethodChannel(platformHostChannelName);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var message = '';
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'remoteAccessStatus') {
        return {if (message.isNotEmpty) 'message': message};
      }
      return {'platform': 'android', 'state': 'stopped'};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await launch(tester, path: '/settings', width: 390);
    final scroll = tester
        .widget<SingleChildScrollView>(key('settings-content'))
        .controller!;
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pump();
    final before = scroll.offset;
    await press(tester, key('about-details'));
    message = '授权状态已更新\n请检查系统权限';
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    await press(
      tester,
      find.descendant(of: find.byType(Dialog), matching: find.byTooltip('关闭')),
    );
    expect(scroll.position.maxScrollExtent, greaterThan(before));
    expect(scroll.position.extentAfter, 0);
    expect(key('about-details').hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant({TargetPlatform.android}));

  testWidgets('窄屏双倍字号能查看主题选项和核心回退原因', (tester) async {
    const reason = '测试核心未加载';
    tester.view.physicalSize = const Size(320, 624);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light, platform: TargetPlatform.android),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(2)),
          child: child!,
        ),
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              children: [
                SettingsThemePicker(mode: ThemeMode.system, onChanged: (_) {}),
                AboutCard(info: CoreInfo.mock(reason: reason)),
              ],
            ),
          ),
        ),
      ),
    );
    expect(find.byIcon(Icons.warning_amber_rounded), findsOneWidget);
    await press(tester, key('about-details'));
    expect(find.text(reason), findsOneWidget);
    await tester.ensureVisible(find.text(reason));
    await tester.pumpAndSettle();
    expect(find.text(reason).hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
