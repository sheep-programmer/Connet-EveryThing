import 'dart:io';

import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/app/core_dir.dart';
import 'package:cet_app/app/settings_store.dart';
import 'package:cet_app/app/settings_store_io.dart';
import 'package:cet_app/core/core_repository.dart';
import 'package:cet_app/main.dart' as app;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('普通 Android 启动恢复私有设置并直接进入真实核心', (tester) async {
    await app.main();
    for (var i = 0; i < 80 && find.byType(CetApp).evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 250));
    }
    expect(find.byType(CetApp), findsOneWidget);
    expect(find.text('核心启动失败'), findsNothing);
    final scope = tester.element(find.byType(CetApp)).widget as CetApp;
    final repo = scope.repo as CoreRepository;
    expect(repo.coreInfo.isLive, isTrue);
    expect(repo.self.online, isTrue);
    final root = androidApplicationFilesDirectory!;
    expect(defaultCoreDataDir(), '$root/cet/core');
    final store = defaultAppSettingsStore()! as FileAppSettingsStore;
    expect(store.path, '$root/cet/settings.json');
    final settings = AppSettings(store: store)..setThemeMode(ThemeMode.light);
    expect(File(store.path).existsSync(), isTrue);
    final restored = app.settingsForLaunch(const {}, store: store);
    expect(restored.themeMode, ThemeMode.light);
    settings.setThemeMode(ThemeMode.dark);
    settings.dispose();
    restored.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
