import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'app/app_state.dart';
import 'app/settings_store.dart';
import 'app/boot_app.dart';
import 'app/core_dir.dart';
import 'shell/nav.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initializeAppDirectories();

  // 开发预览参数（仅 Web 有意义）：
  //   ?platform=android&theme=light&path=/shares/pods/desk/ml
  final q = kIsWeb ? Uri.base.queryParameters : const <String, String>{};
  final platform = switch (q['platform']) {
    'android' => TargetPlatform.android,
    'ios' => TargetPlatform.iOS,
    'macos' => TargetPlatform.macOS,
    'windows' => TargetPlatform.windows,
    'linux' => TargetPlatform.linux,
    _ => null,
  };
  final settings = settingsForLaunch(q, store: defaultAppSettingsStore());

  // 默认演示；CET_CORE=rust 使用真实核心及平台约定的私有目录。
  // 先让窗口出来，核心在启动页后面打开，避免冷启动时长时间空白。
  runApp(
    CetBoot(
      settings: settings,
      choice: q['core'],
      platform: platform,
      initialPath: pathFromQuery(q),
    ),
  );
}

/// 只有显式预览参数才覆盖已保存主题，普通启动恢复用户的选择。
AppSettings settingsForLaunch(
  Map<String, String> query, {
  AppSettingsStore? store,
}) {
  final settings = AppSettings(store: store);
  final theme = switch (query['theme']) {
    'light' => ThemeMode.light,
    'dark' => ThemeMode.dark,
    'system' => ThemeMode.system,
    _ => null,
  };
  if (theme != null) settings.setThemeMode(theme);
  return settings;
}
