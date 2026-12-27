import 'dart:async';

import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/app/boot_app.dart';
import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('Mac 标题栏跟随主题，其他设置不会反复刷新窗口', (tester) async {
    const window = MethodChannel('dev.cet.cet_app/window');
    final messenger = tester.binding.defaultBinaryMessenger;
    final changes = <String>[];
    messenger.setMockMethodCallHandler(window, (call) async {
      expect(call.method, 'setAppearance');
      changes.add(call.arguments as String);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(window, null));
    final settings = AppSettings();
    addTearDown(settings.dispose);
    final repo = MockMeshRepository(autoTick: false);
    addTearDown(repo.dispose);
    await tester.pumpWidget(
      CetBoot(
        settings: settings,
        platform: TargetPlatform.macOS,
        open: () async => repo,
      ),
    );
    await tester.pump();
    settings.setThemeMode(ThemeMode.light);
    settings.setReduceMotion(true);
    settings.setThemeMode(ThemeMode.system);
    await tester.pumpWidget(const SizedBox.shrink());
    settings.setThemeMode(ThemeMode.dark);
    expect(changes, ['dark', 'light', 'system']);
  });

  testWidgets('the window appears before the core finishes opening', (
    tester,
  ) async {
    final opening = Completer<MockMeshRepository>();
    final repo = MockMeshRepository(autoTick: false);
    addTearDown(repo.dispose);

    await tester.pumpWidget(
      CetBoot(settings: AppSettings(), open: () => opening.future),
    );
    final logo = find.image(const AssetImage('assets/branding/cet-mark.png'));
    expect(logo, findsOneWidget);
    expect(find.byKey(const ValueKey('cet-boot-title')), findsOneWidget);
    expect(find.text('正在打开 CET'), findsOneWidget);
    expect(find.byType(CetApp), findsNothing);

    opening.complete(repo);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(CetApp), findsOneWidget);
    expect(logo, findsOneWidget);
    expect(find.byKey(const ValueKey('cet-boot-title')), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a core failure is explained and can be retried', (tester) async {
    var attempts = 0;
    await tester.pumpWidget(
      CetBoot(
        settings: AppSettings(),
        open: () async {
          attempts++;
          throw StateError('CET_DATA_DIR is missing');
        },
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('核心启动失败'), findsOneWidget);
    expect(find.textContaining('缺少真实核心运行目录'), findsOneWidget);
    expect(attempts, 1);

    await tester.tap(find.byKey(const ValueKey('cet-boot-retry')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(attempts, 2);
  });
}
