import 'package:flutter/services.dart';
import 'package:flutter/material.dart' show Colors;
import 'package:xterm/xterm.dart';

import '../../design/theme.dart';
import '../../design/tokens.dart';
import 'terminal_pack.dart';

/// Things the terminal page does from the keyboard.
enum TerminalAction {
  newTab,
  closePane,
  closeTab,
  splitRight,
  splitDown,
  nextTab,
  previousTab,
  selectTab,
  overview,
}

/// Which action, if any, a key press means.
///
/// macOS uses ⌘ (which no shell ever receives). Elsewhere Ctrl+Shift is used,
/// because plain Ctrl+letter belongs to the shell (Ctrl-D is end-of-input,
/// Ctrl-W deletes a word) and must never be taken from it.
({TerminalAction action, int? index})? matchTerminalShortcut(
  LogicalKeyboardKey key, {
  required bool mac,
  bool meta = false,
  bool control = false,
  bool shift = false,
  bool alt = false,
}) {
  ({TerminalAction action, int? index}) hit(TerminalAction a, [int? i]) =>
      (action: a, index: i);
  if (alt) return null;
  if (mac) {
    if (!meta || control) return null;
    if (key == LogicalKeyboardKey.keyT && !shift) {
      return hit(TerminalAction.newTab);
    }
    if (key == LogicalKeyboardKey.keyW) {
      return hit(shift ? TerminalAction.closeTab : TerminalAction.closePane);
    }
    if (key == LogicalKeyboardKey.keyD) {
      return hit(shift ? TerminalAction.splitDown : TerminalAction.splitRight);
    }
    if (shift && key == LogicalKeyboardKey.bracketRight) {
      return hit(TerminalAction.nextTab);
    }
    if (shift && key == LogicalKeyboardKey.bracketLeft) {
      return hit(TerminalAction.previousTab);
    }
    if (shift && key == LogicalKeyboardKey.keyO) {
      return hit(TerminalAction.overview);
    }
    if (!shift) {
      final index = _digit(key);
      if (index != null) return hit(TerminalAction.selectTab, index);
    }
    return null;
  }
  if (!control || !shift || meta) return null;
  if (key == LogicalKeyboardKey.keyT) return hit(TerminalAction.newTab);
  if (key == LogicalKeyboardKey.keyW) return hit(TerminalAction.closePane);
  if (key == LogicalKeyboardKey.keyX) return hit(TerminalAction.closeTab);
  if (key == LogicalKeyboardKey.keyD) return hit(TerminalAction.splitRight);
  if (key == LogicalKeyboardKey.keyE) return hit(TerminalAction.splitDown);
  if (key == LogicalKeyboardKey.pageDown) return hit(TerminalAction.nextTab);
  if (key == LogicalKeyboardKey.pageUp) return hit(TerminalAction.previousTab);
  if (key == LogicalKeyboardKey.keyO) return hit(TerminalAction.overview);
  return null;
}

int? _digit(LogicalKeyboardKey key) {
  const digits = [
    LogicalKeyboardKey.digit1,
    LogicalKeyboardKey.digit2,
    LogicalKeyboardKey.digit3,
    LogicalKeyboardKey.digit4,
    LogicalKeyboardKey.digit5,
    LogicalKeyboardKey.digit6,
    LogicalKeyboardKey.digit7,
    LogicalKeyboardKey.digit8,
    LogicalKeyboardKey.digit9,
  ];
  final i = digits.indexOf(key);
  return i < 0 ? null : i;
}

/// Terminal colours. The terminal keeps a dark surface in dark mode and a paper
/// surface in light mode, with an ANSI palette tuned for each so that colours
/// like blue and bright-black stay readable on their own background.
TerminalTheme terminalThemeFor(
  CetPalette c, {
  required bool dark,
  bool customCursor = false,
}) {
  if (dark) {
    return TerminalTheme(
      cursor: customCursor ? Colors.transparent : c.brand,
      selection: c.brand.withValues(alpha: 0.35),
      foreground: const Color(0xFFDAE4F4),
      background: terminalPack.value?.dark ?? const Color(0xFF0B111B),
      black: const Color(0xFF2A2A27),
      red: const Color(0xFFE5534B),
      green: const Color(0xFF57AB5A),
      yellow: const Color(0xFFC69026),
      blue: const Color(0xFF539BF5),
      magenta: const Color(0xFFB083F0),
      cyan: const Color(0xFF39C5CF),
      white: const Color(0xFFADBAC7),
      brightBlack: const Color(0xFF768390),
      brightRed: const Color(0xFFFF7B72),
      brightGreen: const Color(0xFF6BC46D),
      brightYellow: const Color(0xFFDAAA3F),
      brightBlue: const Color(0xFF6CB6FF),
      brightMagenta: const Color(0xFFDCBDFB),
      brightCyan: const Color(0xFF56D4DD),
      brightWhite: const Color(0xFFF0F0EA),
      searchHitBackground: c.warning.withValues(alpha: 0.4),
      searchHitBackgroundCurrent: c.warning,
      searchHitForeground: const Color(0xFF000000),
    );
  }
  return TerminalTheme(
    cursor: customCursor ? Colors.transparent : c.brand,
    selection: c.brand.withValues(alpha: 0.14),
    foreground: const Color(0xFF101C30),
    background: terminalPack.value?.light ?? const Color(0xFFFFFFFF),
    black: const Color(0xFF24292F),
    red: const Color(0xFFCF222E),
    green: const Color(0xFF116329),
    yellow: const Color(0xFF8A5A00),
    blue: const Color(0xFF104FA7),
    magenta: const Color(0xFF6035A8),
    cyan: const Color(0xFF006169),
    white: const Color(0xFF47586B),
    brightBlack: const Color(0xFF57606A),
    brightRed: const Color(0xFFA40E26),
    brightGreen: const Color(0xFF087333),
    brightYellow: const Color(0xFF633C01),
    brightBlue: const Color(0xFF075BBC),
    brightMagenta: const Color(0xFF7036BE),
    brightCyan: const Color(0xFF006978),
    brightWhite: const Color(0xFF596778),
    searchHitBackground: const Color(0xFFFFF1B7),
    searchHitBackgroundCurrent: const Color(0xFFFFCF61),
    searchHitForeground: const Color(0xFF000000),
  );
}

TerminalStyle terminalStyle({double size = 13}) => TerminalStyle(
  fontSize: size,
  // 必须等于字体的 ascent + descent（1020 + 300 / 1000 = 1.32）。
  // 满块 █ 和 Powerline 圆角端点就是按这个高度画的：行高再收紧，
  // 单元格背景就比字形矮一截，提示符两端会露出半圆和方块错位的台阶。
  height: 1.32,
  fontFamily: terminalMonoFamily,
  fontFamilyFallback: terminalFontFallback,
);
