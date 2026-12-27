import 'dart:io';
import 'dart:ui' as ui;

import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/core_open.dart';
import 'package:cet_app/core/core_repository.dart';
import 'package:cet_app/core/remote_core.dart';
import 'package:cet_app/features/compute/docker_panel.dart';
import 'package:cet_app/features/compute/permission_editor.dart';
import 'package:cet_app/features/compute/share_file.dart';
import 'package:cet_app/features/devices/health_link_dialog.dart';
import 'package:cet_app/shell/nav.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// Real embedded core using an isolated owner and an empty temporary Pod.
/// The opt-in Docker check reads an existing CET test container and runs
/// the sample script in a separate disposable sandbox.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const library = String.fromEnvironment('CET_TEST_LIB');
  const captures = String.fromEnvironment('CET_TEST_CAPTURES');
  const withDocker = bool.fromEnvironment('CET_TEST_DOCKER');
  testWidgets('本机核心 · 临时监控、文件分享、权限更新与容器读数', (tester) async {
    final root = await Directory.systemTemp.createTemp('cet-ui-check-');
    final local = await openRustCore(
      libraryPath: library.isEmpty ? null : library,
      mode: 'local',
      dataDir: root.path,
      tickMs: 1000,
    ) as JsonCore;
    final mesh = await openLocalMeshCore(local, pollMs: 800);
    final repo = await CoreRepository.open(mesh);
    final settings = AppSettings()
      ..setReduceMotion(true)
      ..setThemeMode(ThemeMode.dark);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      repo.dispose();
      settings.dispose();
      await local.dispose();
      await root.delete(recursive: true);
    });
    final node = repo.self.id;
    Future<Map> send(Map<String, Object?> cmd) async {
      final r = await repo.execute(cmd);
      expect(r.ok, isTrue, reason: r.errorMessage);
      return (r.data ?? {}) as Map;
    }

    Future<Map> approve(Map<String, Object?> cmd) async {
      final pending = await send(cmd);
      return send({'type': 'approve', 'id': pending['approval_id']});
    }

    final pod =
        (await approve({
              'type': 'create_pod',
              'node_id': node,
              'name': 'studio',
              'location': 'managed',
              'tier': 't1',
              'quota_gb': 1,
              'net': 'none',
            }))['pod_id']
            as String;
    await send({
      'type': 'write_file',
      'pod_id': pod,
      'path': 'release-notes.txt',
      'content': 'CET / transfer check',
    });
    await approve({
      'type': 'issue_token',
      'pod_id': pod,
      'name': '验证客户端',
      'expires_s': 1800,
    });
    final key = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: key,
        child: CetApp(
          repo: repo,
          settings: settings,
          initialPath: '/shares/pods',
        ),
      ),
    );
    Future<void> settle() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 520));
      await tester.pump();
    }

    Future<void> until(Finder finder) async {
      for (int i = 0; i < 100 && finder.evaluate().isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 180));
      }
      expect(finder, findsWidgets);
    }

    Future<void> tap(Finder item) async {
      await until(item);
      await tester.ensureVisible(item.first);
      await settle();
      await tester.tap(item.first);
      await settle();
    }

    Future<void> capture(String name) async {
      await settle();
      if (captures.isEmpty) return;
      final surface =
          key.currentContext!.findRenderObject() as RenderRepaintBoundary;
      final image = await surface.toImage(pixelRatio: 1.3);
      try {
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        await File('$captures/$name.png')
            .writeAsBytes(bytes!.buffer.asUint8List());
      } finally {
        image.dispose();
      }
    }

    await settle();
    final nav =
        (tester.element(find.byType(NavScope)).widget as NavScope).notifier!;
    await capture('live-compute');
    if (withDocker) {
      await tap(find.byKey(const ValueKey('docker-open')));
      await until(find.text('隔离自检'));
      expect(find.byType(DockerPanel), findsOneWidget);
      await capture('live-docker');
      await tap(find.byKey(const ValueKey('docker-job')));
      await tap(find.byKey(const ValueKey('docker-job-run')));
      await until(find.textContaining('退出码 0'));
      await capture('live-job');
      await tap(find.byTooltip('关闭任务窗口'));
      await tap(find.byTooltip('关闭'));
    }
    nav.push('/shares/grants');
    await settle();
    await tap(find.text('权限'));
    expect(find.byType(PermissionEditor), findsOneWidget);
    await tap(find.byKey(const ValueKey('permission-screen')));
    await capture('live-permissions');
    await tap(find.text('保存权限'));
    await until(find.text('自定义权限'));
    expect(repo.podById(pod)!.tenants.single.permissions!['input'], isFalse);
    nav.push('/shares/pods/$pod');
    await settle();
    await tap(find.byTooltip('一次性公网链接'));
    expect(find.byType(ShareFileDialog), findsOneWidget);
    await capture('live-file');
    await tap(find.text('关闭'));
    nav.push('/nodes/$node');
    await settle();
    await tap(find.byKey(const ValueKey('health-link')));
    expect(find.byType(HealthLinkDialog), findsOneWidget);
    await capture('live-monitor');
    await tap(find.text('关闭'));
    expect(find.byType(HealthLinkDialog), findsNothing);
  }, skip: !Platform.isMacOS);
}
