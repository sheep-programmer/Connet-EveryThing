import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/app/settings_store.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/features/terminal/terminal_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// Exercises the real API transport against a local fixture without secrets.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('终端选区、问答、主题和草稿跟随当前窗格', (tester) async {
    const dir = String.fromEnvironment('CET_TEST_CAPTURES');
    final requests = <String>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      requests.add(await utf8.decoder.bind(req).join());
      req.response.headers.contentType = ContentType.json;
      req.response.write(
        jsonEncode({
          'choices': [
            {
              'message': {
                'role': 'assistant',
                'content': '/srv 使用率为 91%，其中备份目录占 376 GB。先按大小列出备份的一级子目录，确认空间集中在哪里。\n\n```bash\ndu -h --max-depth=1 /srv/backups | sort -hr\n```\n\n这条命令只统计目录大小，不会删除文件。',
              },
            },
          ],
        }),
      );
      await req.response.close();
    });
    final settings = AppSettings()
      ..setCursorBlink(false)
      ..setTerminalFontSize(15)
      ..setAiEndpoint('http://127.0.0.1:${server.port}/v1')
      ..setAiModel('本机测试服务');
    final repo = MockMeshRepository(autoTick: false);
    addTearDown(repo.dispose);
    addTearDown(settings.dispose);
    final key = GlobalKey();
    Finder byId(String name) => find.byKey(ValueKey(name));
    Future<void> settle() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 420));
      await tester.pump();
    }

    Future<void> capture(String name) async {
      await settle();
      expect(tester.takeException(), isNull);
      if (dir.isEmpty) return;
      final surface =
          key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final image = await surface.toImage(pixelRatio: 1.25);
      try {
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        await File('$dir/$name.png').writeAsBytes(bytes!.buffer.asUint8List());
      } finally {
        image.dispose();
      }
    }

    Future<void> waitFor(Finder target) async {
      for (var i = 0; i < 80 && target.evaluate().isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 90));
      }
      expect(target, findsWidgets);
    }

    await tester.pumpWidget(
      RepaintBoundary(
        key: key,
        child: CetApp(repo: repo, settings: settings, initialPath: '/terminal'),
      ),
    );
    await settle();
    await tester.tap(byId('terminal-card-nas'));
    await settle();
    final ws = tester.element(find.byType(TerminalPage)).terminals;
    final session = ws.activeSession!;
    final t = session.terminal;
    t.write(
      '\x1b[2J\x1b[H\x1b[1;36mstorage\x1b[0m   Debian GNU/Linux 13   x86_64\r\n\r\n\x1b[32mops@nas\x1b[0m  \x1b[34m~/archive\x1b[0m  ❯ df -h /srv\r\nFilesystem       Size  Used Avail Use% Mounted on\r\n/dev/nvme0n1p2   480G  435G   45G  91% /srv\r\n\r\n\x1b[32mops@nas\x1b[0m  \x1b[34m~/archive\x1b[0m  ❯ du -sh /srv/*\r\n376G    /srv/backups\r\n 46G    /srv/media\r\n 13G    /srv/logs\r\n\r\n\x1b[32mops@nas\x1b[0m  \x1b[34m~/archive\x1b[0m  ❯ ',
    );
    await capture('caret');
    await tester.tap(byId('terminal-cursor-options'));
    await capture('options');
    await tester.tap(find.widgetWithText(ChoiceChip, '方块'));
    await tester.tap(find.text('完成'));
    await settle();
    expect(settings.cursorShape, CursorShape.block);
    await capture('block');
    settings.setCursorShape(CursorShape.underline);
    await capture('underline');
    settings.setCursorShape(CursorShape.bar);
    final lines = [
      for (var i = 0; i < t.buffer.lines.length; i++) t.buffer.lines[i],
    ];
    final first = lines.indexWhere((line) => line.getText().contains('nvme0'));
    final last = lines.indexWhere(
      (line) => line.getText().contains('/srv/logs'),
    );
    expect(first, greaterThanOrEqualTo(0));
    expect(last, greaterThan(first));
    session.viewController.setSelection(
      lines[first].createAnchor(0),
      lines[last].createAnchor(17),
    );
    await tester.tap(byId('terminal-toggle-ai'));
    await settle();
    await tester.tap(find.text('API 登录'));
    await waitFor(byId('ai-input'));
    await capture('welcome');
    await tester.tap(byId('ai-context'));
    await capture('scope');
    await tester.tap(byId('ai-scope-freeze'));
    await settle();
    await tester.enterText(byId('ai-input'), '哪些目录占用最多？先给我只读检查命令。');
    await tester.pump();
    await tester.tap(byId('send'));
    await waitFor(find.byTooltip('复制代码'));
    expect(requests, hasLength(1));
    expect(requests.single, contains('/srv/backups'));
    expect(requests.single, isNot(contains('x86_64')));
    expect(find.text('只发问题'), findsOneWidget);
    session.viewController.clearSelection();
    await capture('chat');
    settings.setThemeMode(ThemeMode.light);
    await capture('day');
    await tester.tap(byId('ai-input'));
    await settle();
    await tester.enterText(byId('ai-input'), '只保留草稿');
    await settle();
    final chat = session.aiStore.conversationFor(session.nodeId);
    expect(chat.draft, '只保留草稿', reason: '编辑时同步未发送的草稿');
    await tester.tap(byId('terminal-toggle-ai'));
    await settle();
    expect(byId('ai-input'), findsNothing);
    expect(chat.draft, '只保留草稿', reason: '临时收起面板后保留草稿');
    await tester.tap(byId('terminal-toggle-ai'));
    await settle();
    expect(
      tester.widget<TextField>(byId('ai-input')).controller!.text,
      '只保留草稿',
    );
    expect(requests, hasLength(1));
    await tester.pumpWidget(const SizedBox.shrink());
    await settle();
  }, skip: !Platform.isMacOS);
}
