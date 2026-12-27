import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/live_operations.dart';
import 'package:cet_app/core/protocol.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/design/widgets/term.dart';
import 'package:cet_app/features/session/ai_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 真实核心（非演示）的仓库：能力齐全，但有会话时由核心提供。
/// 演示会话的工具条里能打开 AI 视图，真实会话此前没有任何入口。
class _LiveRepo extends MockMeshRepository implements LiveOperations {
  _LiveRepo() : super(autoTick: false);

  @override
  CoreInfo get coreInfo => const CoreInfo(
    mode: 'local',
    name: 'cet-test',
    version: '0.1.0',
    protocolVersion: kProtocolVersion,
    abiVersion: kAbiVersion,
    backend: 'rust',
    platform: 'dart',
    capabilities: Capabilities.all,
  );

  @override
  CoreAccess accessFor(String nodeId) => const CoreAccess('owner');

  @override
  Capabilities capabilitiesFor(String nodeId) => Capabilities.all;

  @override
  List<CoreConnection> get connections => const [];

  @override
  Future<CmdResult> query(Map<String, Object?> query) async {
    if (query['type'] == 'remote_view_list') {
      return const CmdResult(ok: true, data: {'sessions': <Object?>[]});
    }
    return CmdResult.error('unsupported', 'test');
  }

  @override
  Future<CmdResult> execute(Map<String, Object?> command) async =>
      CmdResult.error('unsupported', 'test');
}

Finder action(String label) => find.byWidgetPredicate(
  (w) => w is TermAction && w.label == label,
  description: 'TermAction($label)',
);

Future<_LiveRepo> _boot(
  WidgetTester tester, {
  Size size = const Size(1440, 1000),
  TargetPlatform platform = TargetPlatform.macOS,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final repo = _LiveRepo();
  addTearDown(repo.dispose);
  await tester.pumpWidget(
    CetApp(repo: repo, platformOverride: platform, initialPath: '/nodes/desk'),
  );
  await tester.pump(const Duration(milliseconds: 400));
  return repo;
}

/// 会话页会启动秒表；测试结束前拆掉树，避免留下未取消的计时器。
Future<void> _teardown(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump();
}

Future<void> _openSession(WidgetTester tester) async {
  await tester.ensureVisible(action('远程桌面').first);
  await tester.tap(action('远程桌面').first);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  testWidgets('真实远程会话也能打开 AI 视图侧栏', (tester) async {
    await _boot(tester);
    await _openSession(tester);

    expect(find.byTooltip('AI 视图'), findsOneWidget);
    await tester.tap(find.byTooltip('AI 视图'));
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(AiViewPanel), findsOneWidget);
    expect(find.text('AI 视图'), findsOneWidget);
    await _teardown(tester);
  });

  testWidgets('手机上的真实远程会话用底部面板打开 AI 视图', (tester) async {
    await _boot(
      tester,
      size: const Size(390, 844),
      platform: TargetPlatform.android,
    );
    await _openSession(tester);

    await tester.tap(find.byTooltip('AI 视图'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(AiViewPanel), findsOneWidget);
    await _teardown(tester);
  });
}
