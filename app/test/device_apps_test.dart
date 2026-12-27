import 'package:cet_app/core/app_operations.dart';
import 'package:cet_app/data/app_models.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/features/devices/device_apps.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeApps implements AppOperations {
  @override
  Future<AppFront> front(String nodeId) async => const AppFront(
    bundleId: 'com.example.front',
    name: 'Front',
    sensitive: false,
  );

  @override
  Future<AppLogs> logs(
    String nodeId,
    String bundleId, {
    int minutes = 15,
    int limit = 100,
    String? contains,
  }) async => const AppLogs(
    source: 'test',
    executable: 'Test',
    lines: [],
    truncated: false,
  );

  @override
  Future<AppActResult> act(
    String nodeId,
    String bundleId, {
    String? element,
    String? expectRole,
    String? expectName,
    AppUiFind? find,
    String? expectWindow,
    required AppUiActKind kind,
    String? text,
  }) async => const AppActResult.done();
  _FakeApps({this.trusted = true, this.launchError});

  final bool trusted;
  final String? launchError;
  final launches = <String>[];

  static const _apps = [
    AppEntry(
      bundleId: 'com.apple.TextEdit',
      name: '文本编辑',
      version: '1.20',
      path: '/System/Applications/TextEdit.app',
    ),
    AppEntry(
      bundleId: 'com.apple.Safari',
      name: 'Safari 浏览器',
      version: '19.0',
      path: '/Applications/Safari.app',
    ),
  ];

  @override
  Future<AppInventory> apps(String nodeId) async => AppInventory(
    supported: true,
    reason: '',
    accessibilityTrusted: trusted,
    apps: _apps,
  );

  @override
  Future<UiTree> uiTree(String nodeId, String bundleId) async => const UiTree(
    bundleId: 'com.apple.TextEdit',
    window: '未命名',
    truncated: true,
    elements: [
      UiElement(
        id: '0.0',
        role: 'AXButton',
        name: '保存',
        value: null,
        secure: false,
        actions: ['AXPress'],
      ),
      UiElement(
        id: '0.1',
        role: 'AXSecureTextField',
        name: '口令',
        value: null,
        secure: true,
        actions: [],
      ),
    ],
  );

  @override
  Future<AppLaunchResult> launch(String nodeId, String bundleId) async {
    launches.add(bundleId);
    final error = launchError;
    if (error != null) throw AppError(error);
    return const AppLaunchResult.pending('approval-7');
  }
}

Future<void> _pump(WidgetTester tester, AppOperations operations) async {
  tester.view.physicalSize = const Size(1200, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark, platform: TargetPlatform.macOS),
      home: Scaffold(
        body: SingleChildScrollView(
          child: DeviceAppsPanel(
            nodeId: 'host-a',
            operations: operations,
            demo: false,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('the panel lists the host apps and filters them by name', (
    tester,
  ) async {
    await _pump(tester, _FakeApps());

    expect(find.text('文本编辑'), findsOneWidget);
    expect(find.text('Safari 浏览器'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'safari');
    await tester.pumpAndSettle();

    expect(find.text('文本编辑'), findsNothing);
    expect(find.text('Safari 浏览器'), findsOneWidget);
  });

  testWidgets(
    'opening an app that needs approval says so, with the approval id',
    (tester) async {
      final operations = _FakeApps();
      await _pump(tester, operations);

      await tester.tap(find.text('打开').first);
      await tester.pumpAndSettle();

      expect(operations.launches, ['com.apple.TextEdit']);
      expect(find.textContaining('等待本机 owner 批准'), findsOneWidget);
      expect(find.textContaining('approval-7'), findsOneWidget);
    },
  );

  testWidgets(
    'a refused launch shows the reason instead of pretending to start',
    (tester) async {
      await _pump(tester, _FakeApps(launchError: '演示模式不会真的启动应用'));

      await tester.tap(find.text('打开').first);
      await tester.pumpAndSettle();

      expect(find.text('演示模式不会真的启动应用'), findsOneWidget);
      expect(find.textContaining('等待本机 owner 批准'), findsNothing);
    },
  );

  testWidgets(
    'the AI view shows the structure and never a secure field value',
    (tester) async {
      await _pump(tester, _FakeApps());

      await tester.tap(find.text('接入 AI').first);
      await tester.pumpAndSettle();

      expect(find.text('保存'), findsWidgets);
      expect(find.text('按钮'), findsWidgets);
      expect(find.text('密码框'), findsWidgets);
      expect(find.textContaining('值已隐藏'), findsOneWidget);
      expect(find.textContaining('已截断'), findsOneWidget);
      expect(find.textContaining('owner 批准'), findsWidgets);
    },
  );

  testWidgets('without accessibility permission the panel says what to grant', (
    tester,
  ) async {
    await _pump(tester, _FakeApps(trusted: false));

    expect(find.textContaining('辅助功能'), findsOneWidget);
    expect(find.textContaining('系统设置'), findsOneWidget);
  });

  testWidgets(
    'switching to another device reloads its apps, never shows the previous ones',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final operations = _PerNodeApps();

      Widget host(String nodeId) => MaterialApp(
        theme: buildTheme(Brightness.dark, platform: TargetPlatform.macOS),
        home: Scaffold(
          body: SingleChildScrollView(
            child: DeviceAppsPanel(
              nodeId: nodeId,
              operations: operations,
              demo: false,
            ),
          ),
        ),
      );

      await tester.pumpWidget(host('desk'));
      await tester.pumpAndSettle();
      expect(find.text('desk 的应用'), findsOneWidget);

      await tester.pumpWidget(host('nas'));
      await tester.pumpAndSettle();

      expect(operations.requested, ['desk', 'nas']);
      expect(find.text('nas 的应用'), findsOneWidget);
      expect(find.text('desk 的应用'), findsNothing);
    },
  );

  testWidgets(
    'a theme change while the AI view is open does not read the tree again',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final operations = _CountingTree();

      Widget host(Brightness brightness) => MaterialApp(
        theme: buildTheme(brightness, platform: TargetPlatform.macOS),
        home: Scaffold(
          body: SingleChildScrollView(
            child: DeviceAppsPanel(
              nodeId: 'desk',
              operations: operations,
              demo: false,
            ),
          ),
        ),
      );

      await tester.pumpWidget(host(Brightness.dark));
      await tester.pumpAndSettle();
      await tester.tap(find.text('接入 AI').first);
      await tester.pumpAndSettle();
      expect(operations.reads, 1);

      await tester.pumpWidget(host(Brightness.light));
      await tester.pumpAndSettle();

      expect(operations.reads, 1);
      expect(find.textContaining('AI 通过 app_ui_tree'), findsOneWidget);
    },
  );
}

class _PerNodeApps implements AppOperations {
  @override
  Future<AppFront> front(String nodeId) async => const AppFront(
    bundleId: 'com.example.front',
    name: 'Front',
    sensitive: false,
  );

  @override
  Future<AppLogs> logs(
    String nodeId,
    String bundleId, {
    int minutes = 15,
    int limit = 100,
    String? contains,
  }) async => const AppLogs(
    source: 'test',
    executable: 'Test',
    lines: [],
    truncated: false,
  );

  @override
  Future<AppActResult> act(
    String nodeId,
    String bundleId, {
    String? element,
    String? expectRole,
    String? expectName,
    AppUiFind? find,
    String? expectWindow,
    required AppUiActKind kind,
    String? text,
  }) async => const AppActResult.done();
  final requested = <String>[];

  @override
  Future<AppInventory> apps(String nodeId) async {
    requested.add(nodeId);
    return AppInventory(
      supported: true,
      reason: '',
      accessibilityTrusted: true,
      apps: [
        AppEntry(
          bundleId: 'com.$nodeId.app',
          name: '$nodeId 的应用',
          version: '1',
          path: '/Applications/$nodeId.app',
        ),
      ],
    );
  }

  @override
  Future<UiTree> uiTree(String nodeId, String bundleId) async =>
      throw UnimplementedError();

  @override
  Future<AppLaunchResult> launch(String nodeId, String bundleId) async =>
      const AppLaunchResult.pending('approval-9');
}

class _CountingTree extends _PerNodeApps {
  int reads = 0;

  @override
  Future<UiTree> uiTree(String nodeId, String bundleId) async {
    reads++;
    return const UiTree(
      bundleId: 'com.desk.app',
      window: '窗口',
      truncated: false,
      elements: [],
    );
  }
}
