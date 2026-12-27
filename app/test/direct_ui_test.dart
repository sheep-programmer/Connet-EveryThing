import 'dart:io';

import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/features/terminal/direct/desk.dart';
import 'package:cet_app/features/terminal/direct/direct_backend.dart';
import 'package:cet_app/features/terminal/direct/profiles.dart';
import 'package:cet_app/features/terminal/direct/recordings.dart';
import 'package:cet_app/features/terminal/terminal_backend.dart';
import 'package:cet_app/features/terminal/terminal_page.dart';
import 'package:cet_app/features/terminal/terminal_workspace.dart';
import 'package:cet_app/features/terminal/terminal_session.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Book book;
  setUp(() {
    final tmp = Directory.systemTemp.createTempSync('direct-ui-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    book = Book(tmp);
  });
  for (final w in [390.0, 1280.0]) {
    testWidgets('主机管理可保存和编辑 · $w', (t) async {
      t.view.physicalSize = Size(w, 780);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final repo = MockMeshRepository(autoTick: false);
      addTearDown(repo.dispose);
      await t.pumpWidget(
        CetApp(
          repo: repo,
          initialPath: '/terminal',
          platformOverride: w < 600
              ? TargetPlatform.android
              : TargetPlatform.macOS,
        ),
      );
      await t.pumpAndSettle();
      final context = t.element(find.byType(TerminalPage));
      final pending = openDesk(context, storage: book);
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('new-ssh')));
      await t.pumpAndSettle();
      expect(find.text('新建连接'), findsOneWidget);
      await t.enterText(
        find.byKey(const ValueKey('direct-address')),
        '127.0.0.1',
      );
      await t.enterText(find.byKey(const ValueKey('direct-user')), 'unit');
      await t.tap(find.text('仅保存'));
      await t.pumpAndSettle();
      expect(book.hosts.single.address, 'unit@127.0.0.1:22');
      expect(find.text('127.0.0.1'), findsOneWidget);
      for (final name in ['身份', '转发', '片段', '状态', '录制']) {
        await t.ensureVisible(find.widgetWithText(ChoiceChip, name));
        await t.tap(find.widgetWithText(ChoiceChip, name));
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
      }
      await t.tap(find.byTooltip('关闭').last);
      await t.pumpAndSettle();
      await pending;
      await t.pumpWidget(const SizedBox.shrink());
    });
  }
  test('录制保存为本地回放并且不记录输入事件', () async {
    final session = TerminalSession(
      nodeId: 'demo',
      nodeName: '测试',
      backend: DemoTerminalBackend(),
      shell: ShellChoice.sh,
    );
    addTearDown(session.close);
    await session.start(selfApprove: true);
    expect(session.isRunning, isTrue);
    final tape = Cast(session, book)..start();
    session.send('echo record-test\r');
    for (
      var i = 0;
      i < 60 && !session.recentText().contains('record-test');
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 35));
    }
    session.stopRecording();
    await tape.saved;
    expect(
      (await Cast.load(tape.file)).map((v) => v.$2).join(),
      contains('record-test'),
    );
    expect(tape.file.readAsStringSync(), isNot(contains(',"i",')));
    if (!Platform.isWindows) expect(tape.file.statSync().mode & 63, 0);
  });
  test('分屏保留活动连接的后端，不误开 CET 会话', () async {
    final ws = TerminalWorkspace(backend: DemoTerminalBackend());
    addTearDown(ws.dispose);
    final h = Host(label: 'loop', host: '127.0.0.1', user: 'test', port: 0);
    final backend = DirectBackend(
      h,
      book,
      (_, _) async => null,
      (_, _, _) async => false,
    );
    final s = ws.openTab(
      TerminalTarget(
        id: h.id,
        name: h.name,
        transport: backend,
        protocol: 'SSH',
      ),
    )!;
    expect(ws.split(s, Axis.horizontal)!.backend, same(backend));
    expect(s.shell.label, 'SSH');
    await Future<void>.delayed(Duration.zero);
    expect(s.phase, SessionPhase.failed);
  });
}
