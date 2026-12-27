import 'package:cet_app/features/terminal/terminal_shortcuts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('终端行高等于 Nerd Font 的 ascent + descent', () {
    // JetBrainsMonoNerdFontMono 的 OS/2 typo 指标是 1020 / -300，行高 1.32em。
    // 满块 █ 和 Powerline 圆角端点（U+E0B6/U+E0B4）就是按这个高度画的：
    // 行高再收紧，单元格背景会比字形矮一截，提示符两端会露出半圆与方块错位的台阶。
    expect(terminalStyle().height, closeTo(1.32, 0.001));
  });
}
