import 'package:cet_app/core/app_operations.dart';
import 'package:cet_app/data/app_models.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/design/widgets/term.dart';
import 'package:cet_app/features/session/ai_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeApps implements AppOperations {
  FakeApps({this.treeError});

  final AppError? treeError;
  final treeRequests = <String>[];

  @override
  Future<AppInventory> apps(String nodeId) async => const AppInventory(
    supported: true,
    reason: '',
    accessibilityTrusted: true,
    apps: [
      AppEntry(
        bundleId: 'com.apple.TextEdit',
        name: '文本编辑',
        version: '1.20',
        path: '/x',
      ),
    ],
  );

  @override
  Future<UiTree> uiTree(String nodeId, String bundleId) async {
    treeRequests.add('$nodeId/$bundleId');
    if (treeError != null) throw treeError!;
    return const UiTree(
      bundleId: 'com.apple.TextEdit',
      window: '无标题',
      truncated: false,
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
          role: 'AXTextField',
          name: '标题',
          value: '周报',
          secure: false,
          actions: ['AXConfirm'],
        ),
        UiElement(
          id: '0.2',
          role: 'AXSecureTextField',
          name: '口令',
          value: 'hunter2',
          secure: true,
          actions: [],
        ),
      ],
    );
  }

  @override
  Future<AppLaunchResult> launch(String nodeId, String bundleId) =>
      throw UnimplementedError();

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
  }) => throw UnimplementedError();
}

Future<void> _pump(WidgetTester tester, AppOperations? ops) async {
  tester.view.physicalSize = const Size(600, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark, platform: TargetPlatform.macOS),
      home: Scaffold(
        body: AiViewPanel(nodeId: 'desk', operations: ops, onClose: () {}),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  testWidgets('choosing an app shows its real interface elements', (
    tester,
  ) async {
    final ops = FakeApps();
    await _pump(tester, ops);
    await tester.tap(find.byType(TermChip).first);
    await tester.pumpAndSettle();
    expect(ops.treeRequests, ['desk/com.apple.TextEdit']);
    expect(find.text('保存'), findsOneWidget);
    expect(find.text('标题'), findsOneWidget);
    expect(find.textContaining('周报'), findsOneWidget);
  });

  testWidgets('a password field is shown without its value', (tester) async {
    await _pump(tester, FakeApps());
    await tester.tap(find.byType(TermChip).first);
    await tester.pumpAndSettle();
    expect(find.text('口令'), findsOneWidget);
    expect(find.textContaining('hunter2'), findsNothing);
    expect(find.textContaining('已隐藏'), findsOneWidget);
  });

  testWidgets(
    'when the core refuses the read, its reason is shown instead of an empty list',
    (tester) async {
      await _pump(
        tester,
        FakeApps(treeError: const AppError('这是密码或钥匙串类应用，AI 不能读取或操作它')),
      );
      await tester.tap(find.byType(TermChip).first);
      await tester.pumpAndSettle();
      expect(find.text('这是密码或钥匙串类应用，AI 不能读取或操作它'), findsOneWidget);
    },
  );

  testWidgets(
    'with no real core there is no interface to show, and it says so',
    (tester) async {
      await _pump(tester, null);
      expect(find.textContaining('没有连接真实的设备核心'), findsOneWidget);
      expect(find.text('保存'), findsNothing);
    },
  );

  testWidgets('before an app is chosen the panel says what to do next', (
    tester,
  ) async {
    await _pump(tester, FakeApps());
    expect(find.text('选一个应用'), findsOneWidget);
    await tester.tap(find.byType(TermChip).first);
    await tester.pumpAndSettle();
    expect(find.text('选一个应用'), findsNothing);
  });
}
