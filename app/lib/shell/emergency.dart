import '../features/terminal/direct/desk_stub.dart'
    if (dart.library.io) '../features/terminal/direct/sftp_io.dart'
    show clearDownloadCache;
import '../services/access_stub.dart'
    if (dart.library.io) '../services/access_desk.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/app_state.dart';

/// 紧急收回（docs/04 6）：断开所有会话、冻结所有任务。固定组合键
/// `Ctrl+Alt+Shift+Esc` 触发，外壳和终端窗格共用同一个入口，
/// 这样终端在吃键盘的时候也不会吞掉它。
void emergencyRecall(BuildContext context) {
  stopAccessDesk();
  clearDownloadCache();
  context.repo.recallAll();
  HapticFeedback.heavyImpact();
  ScaffoldMessenger.maybeOf(context)
    ?..hideCurrentSnackBar()
    ..showSnackBar(const SnackBar(content: Text('已紧急收回：会话已断开，所有任务已冻结')));
}

/// 是不是紧急收回组合键。
bool isEmergencyChord(KeyEvent event) {
  final keyboard = HardwareKeyboard.instance;
  return event is KeyDownEvent &&
      event.logicalKey == LogicalKeyboardKey.escape &&
      keyboard.isControlPressed &&
      keyboard.isAltPressed &&
      keyboard.isShiftPressed;
}
