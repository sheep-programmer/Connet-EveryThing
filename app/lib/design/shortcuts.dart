import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// 快捷键的显示与绑定都从这里取，按当前系统决定：
/// macOS 用 ⌃ ⌥ ⇧ ⌘ 符号，按系统的固定顺序连写；
/// Windows 与 Linux 用 Ctrl / Alt / Shift 加号连接。
/// 界面上写的键和真正触发的键因此永远一致。
abstract final class CetShortcut {
  static bool isMac(TargetPlatform platform) =>
      platform == TargetPlatform.macOS;

  /// 主修饰键绑定：macOS 是 ⌘，其他系统是 Ctrl。
  static SingleActivator primary(
    TargetPlatform platform,
    LogicalKeyboardKey key, {
    bool shift = false,
  }) => SingleActivator(
    key,
    meta: isMac(platform),
    control: !isMac(platform),
    shift: shift,
  );

  /// 显示文字。[primary] 是主修饰键（macOS 的 ⌘，其他系统的 Ctrl）；
  /// [ctrl] 只在明确要的是 Control 键时使用，例如紧急收回的组合键。
  static String label(
    TargetPlatform platform,
    String key, {
    bool primary = false,
    bool ctrl = false,
    bool alt = false,
    bool shift = false,
  }) {
    if (isMac(platform)) {
      final mods = [
        if (ctrl) '⌃',
        if (alt) '⌥',
        if (shift) '⇧',
        if (primary) '⌘',
      ].join();
      return '$mods${_macKeyNames[key] ?? key}';
    }
    final mods = [
      if (primary || ctrl) 'Ctrl',
      if (alt) 'Alt',
      if (shift) 'Shift',
    ];
    return [...mods, key].join('+');
  }

  static const _macKeyNames = {'Esc': '⎋'};
}
