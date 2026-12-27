import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'package:cet_app/features/settings/access_panel.dart';
import 'package:cet_app/services/access_desk.dart';

import 'dart:ui' as ui;

import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/app/bootstrap.dart';
import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/features/terminal/direct/desk.dart';
import 'package:cet_app/features/terminal/direct/documents.dart';
import 'package:cet_app/features/terminal/direct/profiles.dart';
import 'package:cet_app/features/terminal/direct/recordings.dart';
import 'package:cet_app/features/terminal/terminal_page.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const lab = String.fromEnvironment('CET_SSH_LAB');
  const mobilePort = int.fromEnvironment('CET_SSH_LAB_PORT');
  final mobile = Platform.isIOS || Platform.isAndroid;
  testWidgets('SSH 工作区 · 主机指纹、认证、交互终端、SFTP 和重连', (tester) async {
    final folder = mobile
        ? '${Directory.systemTemp.path}/cet-lab-captures'
        : lab;
    if (mobile) Directory(folder).createSync(recursive: true);
    final port = mobile
        ? mobilePort
        : jsonDecode(File('$folder/ports.json').readAsStringSync())[0] as int;
    final tmp = Directory.systemTemp.createTempSync('cet-ssh-check');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final book = Book(Directory('${tmp.path}/connections'));
    final repo = await openRepository(
      choice: 'rust',
      fallbackDataDir: '${tmp.path}/core',
      libraryPath: const String.fromEnvironment('CET_TEST_FFI'),
    );
    addTearDown(repo.dispose);
    final settings = AppSettings()..setThemeMode(ThemeMode.dark);
    addTearDown(settings.dispose);
    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: CetApp(repo: repo, settings: settings, initialPath: '/terminal'),
      ),
    );
    Future<void> wait([int ms = 500]) async {
      await tester.pump();
      await tester.pump(Duration(milliseconds: ms));
      await tester.pump();
    }

    Future<void> capture(String name) async {
      final r =
          boundary.currentContext!.findRenderObject() as RenderRepaintBoundary;
      final image = await r.toImage(pixelRatio: 1.25);
      try {
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        await File('$folder/$name.png')
            .writeAsBytes(bytes!.buffer.asUint8List());
      } finally {
        image.dispose();
      }
    }

    Future<void> until(bool Function() check) async {
      for (int i = 0; i < 45 && !check(); i++) {
        await tester.pump(const Duration(milliseconds: 120));
      }
      if (!check()) await capture('failed-state');
      expect(check(), isTrue);
    }

    Finder key(String s) => find.byKey(ValueKey(s));
    await wait();
    final page = tester.element(find.byType(TerminalPage));
    final ws = page.terminals;
    final desk = openDesk(page, storage: book);
    await wait();
    await tester.tap(key('new-ssh'));
    await wait();
    await tester.enterText(
      key('direct-address'),
      Platform.isAndroid ? '10.0.2.2' : '127.0.0.1',
    );
    await tester.enterText(key('direct-port'), '$port');
    await tester.enterText(key('direct-user'), 'client');
    await wait(150);
    await capture('editor');
    await tester.tap(key('direct-connect'));
    await wait();
    await desk.timeout(const Duration(seconds: 6));
    await until(() => find.text('信任并连接').evaluate().isNotEmpty);
    await wait();
    await capture('pin');
    await tester.tap(find.text('信任并连接'));
    await wait();
    Future<void> password() async {
      await until(() => key('direct-input').evaluate().isNotEmpty);
      await wait();
      await tester.enterText(key('direct-input'), 'fixture');
      await tester.tap(find.text('认证'));
      await wait();
      await until(() => ws.activeSession?.isRunning == true);
    }

    await password();
    final first = ws.activeSession!;
    final rec = Cast(first, book)..start();
    first.send('hello-cet\r');
    await until(() => first.recentText().contains('echo-hello-cet'));
    first.stopRecording();
    await rec.saved;
    expect(book.file.readAsStringSync(), isNot(contains('fixture')));
    await wait();
    await tester.tap(key('terminal-toggle-files'));
    await until(() => find.text('SFTP 文件').evaluate().isNotEmpty);
    await wait();
    Future<void> checkDownload(File result, String expected) async {
      await tester.ensureVisible(key('sftp-download-transfer-lab.bin'));
      await tester.tap(key('sftp-download-transfer-lab.bin'));
      await wait();
      await tester.tap(find.text('下载'));
      await until(() => key('sftp-keep').evaluate().isNotEmpty);
      await tester.tap(key('sftp-pause'));
      await wait();
      expect(find.text('已暂停'), findsOneWidget);
      expect(result.existsSync(), isFalse);
      await capture('paused');
      await tester.tap(key('sftp-keep'));
      await until(() => find.text('续传').evaluate().isNotEmpty);
      await wait();
      await capture('checkpoint');
      expect(result.existsSync(), isFalse);
      await tester.tap(find.text('续传'));
      await wait();
      await tester.tap(find.text('继续下载'));
      for (
        int i = 0;
        i < 240 && find.textContaining('SHA-256 ').evaluate().isEmpty;
        i++
      ) {
        await tester.pump(const Duration(milliseconds: 120));
      }
      expect(find.textContaining('已传输 ·'), findsOneWidget);
      expect(expected, (await sha256.bind(result.openRead()).first).toString());
      await capture('finished');
    }

    expect(find.text('本机'), findsWidgets);
    if (mobile) {
      await until(() => find.text('demo.txt').evaluate().isNotEmpty);
      await capture('files');
      final local = File('${transferDirectory().path}/demo.txt');
      expect(local.existsSync(), isFalse);
      await tester.tap(find.byTooltip('下载到本机').first);
      await wait();
      await tester.tap(find.text('下载'));
      await until(
        () =>
            local.existsSync() &&
            find.textContaining('已传输').evaluate().isNotEmpty,
      );
      expect(await local.readAsString(), 'CET SFTP round trip\n');
      await local.delete();
      const mobileSha = String.fromEnvironment('CET_SSH_DOWNLOAD_SHA');
      if (mobileSha.isNotEmpty) {
        final result = File('${transferDirectory().path}/transfer-lab.bin');
        expect(result.existsSync(), isFalse);
        await checkDownload(result, mobileSha);
        await result.delete();
      }
    } else {
      final local = tmp.createTempSync('SFTP-');
      final files = [
        for (final name in ['first', 'second'])
          File('${local.path}/$name.bin')..writeAsBytesSync([0, 1, 2, 255]),
      ];
      await tester.tap(find.text(homePath()));
      await wait();
      await tester.enterText(key('direct-input'), local.path);
      await tester.tap(find.text('确定'));
      await until(() => find.text('first.bin').evaluate().isNotEmpty);
      await wait();
      final zone = tester.widget<DropTarget>(key('direct-sftp-drop'));
      final drop = DropDetails(
        items: [for (final file in files) DropFileItem.fromPath(file.path)],
        localPosition: Offset.zero,
        globalPosition: Offset.zero,
        operation: DropOperation.copy,
      );
      final done = Future.sync(() => zone.onDrop(drop));
      await until(() => find.text('上传 2 个文件？').evaluate().isNotEmpty);
      await wait();
      await tester.tap(find.text('上传'));
      await until(() => find.textContaining('已上传 2 个文件').evaluate().isNotEmpty);
      await done;
      for (final file in files) {
        final remote = File('$folder/sftp/${file.uri.pathSegments.last}');
        expect(remote.readAsBytesSync(), file.readAsBytesSync());
      }
      await wait();
      await capture('batch');
      await zone.onDrop(drop);
      await wait();
      expect(find.textContaining('本批未上传'), findsOneWidget);
      await tester.tap(find.byTooltip('多选远端文件'));
      await wait();
      for (final name in ['first.bin', 'second.bin']) {
        final checkbox = key('sftp-select-$name');
        await tester.ensureVisible(checkbox);
        await tester.tap(checkbox);
        await wait(100);
      }
      await wait();
      await tester.tap(find.text('归档 · 2'));
      await wait();
      await tester.tap(find.text('创建'));
      await until(() => find.text('bundle.zip').evaluate().isNotEmpty);
      await wait();
      await capture('archive');
      expect(File('$folder/sftp/bundle.zip').lengthSync(), greaterThan(100));
      expect(find.byTooltip('多选远端文件'), findsOneWidget);
      await wait();
      final large = File('$folder/sftp/transfer-lab.bin')..createSync();
      final sink = large.openSync(mode: FileMode.write);
      sink.truncateSync(16 * 1024 * 1024 + 77);
      sink.setPositionSync(16 * 1024 * 1024);
      sink.writeStringSync('CET confirmed data');
      sink.closeSync();
      final result = File('${local.path}/transfer-lab.bin');
      await tester.tap(find.byTooltip('刷新').last);
      await until(() => find.text('transfer-lab.bin').evaluate().isNotEmpty);
      await checkDownload(
        result,
        (await sha256.bind(large.openRead()).first).toString(),
      );
    }
    await tester.tap(find.byTooltip('关闭').last);
    await wait();
    if (mobile) {
      first.send('exit\r');
      await until(() => !first.isRunning);
      final restarted = first.restart();
      await password();
      await restarted;
      first.send('resume-cet\r');
      await until(() => first.recentText().contains('echo-resume-cet'));
      settings.setThemeMode(ThemeMode.light);
      await wait();
      await capture('day');
      await ws.closeTab(ws.activeTab!);
      await tester.pumpWidget(const SizedBox.shrink());
      await wait();
      expect(tester.takeException(), isNull);
      return;
    }
    first.send('media-check\r');
    await until(() => first.recentText().contains('GRAPH-OK'));
    await wait(1000);
    expect(find.byType(RawImage), findsWidgets);
    await capture('media');
    await tester.tap(key('terminal-split-right'));
    await wait();
    await password();
    expect(ws.sessionCount, 2);
    final second = ws.activeSession!;
    second.send('split-check\r');
    await until(() => second.recentText().contains('echo-split-check'));
    await wait();
    await capture('split');
    settings.setThemeMode(ThemeMode.light);
    await wait();
    await capture('day');
    final again = openDesk(page, storage: book);
    await wait();
    await capture('book');
    await tester.tap(find.widgetWithText(ChoiceChip, '转发'));
    await wait();
    await capture('forward');
    await tester.tap(find.widgetWithText(ChoiceChip, '录制'));
    await wait();
    await tester.tap(find.byIcon(Icons.play_circle_outline_rounded).last);
    await until(() => find.text('终端回放').evaluate().isNotEmpty);
    await wait();
    await tester.tap(find.byTooltip('关闭').last);
    await wait();
    await tester.tap(find.byTooltip('关闭').last);
    await wait();
    await again;
    addTearDown(accessDesk.stop);
    final root = tmp.createTempSync('desk');
    await accessDesk.start([
      (name: 'docs', path: root.path, create: false),
      (name: 'drops', path: tmp.createTempSync('drops').path, create: true),
    ]);
    final panel = showDialog<void>(
      context: page,
      builder: (_) => const AccessForm(),
    );
    await wait();
    await capture('desk');
    await tester.tap(find.text('立即关闭'));
    await wait();
    expect(accessDesk.running, isFalse);
    await tester.tap(find.byTooltip('关闭').last);
    await wait();
    await panel;
    await ws.closeTab(ws.activeTab!);
    await wait();
    await tester.pumpWidget(const SizedBox.shrink());
    await wait();
    expect(tester.takeException(), isNull);
  }, skip: mobile ? mobilePort <= 0 : !Platform.isMacOS || lab.isEmpty);
}
