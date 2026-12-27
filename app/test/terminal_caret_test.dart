import 'dart:ui' as ui;

import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/app/settings_store.dart';
import 'package:cet_app/features/terminal/terminal_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

import 'terminal_page_test.dart' show appTest, boot, tick, workspaceOf;

Finder id(String name) => find.byKey(ValueKey(name));

/// Read pixels from only the cursor's repaint boundary. A coordinate error on
/// row two is otherwise very easy to miss against a dark terminal theme.
Future<Rect?> pixels(WidgetTester t, {String layer = 'terminal-caret'}) async {
  final target = find
      .ancestor(of: id(layer), matching: find.byType(RepaintBoundary))
      .first;
  final render = t.renderObject<RenderRepaintBoundary>(target);
  return t.runAsync<Rect?>(() async {
    final image = await render.toImage();
    try {
      final data = (await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      ))!;
      int x1 = image.width, y1 = image.height, x2 = -1, y2 = -1;
      for (int y = 0; y < image.height; y++) {
        for (int x = 0; x < image.width; x++) {
          if (data.getUint8((y * image.width + x) * 4 + 3) == 0) continue;
          if (x < x1) x1 = x;
          if (y < y1) y1 = y;
          if (x > x2) x2 = x;
          if (y > y2) y2 = y;
        }
      }
      return x2 < 0
          ? null
          : Rect.fromLTRB(x1.toDouble(), y1.toDouble(), x2 + 1.0, y2 + 1.0);
    } finally {
      image.dispose();
    }
  });
}

void main() {
  test('光标偏好严格校验并向前兼容', () {
    final saved = decodeSettings(
      encodeSettings(
        const StoredSettings(
          cursorBlink: false,
          cursorLine: false,
          cursorShape: CursorShape.underline,
        ),
      ),
    )!;
    expect(saved.cursorShape, CursorShape.underline);
    expect(saved.cursorBlink, isFalse);
    expect(saved.cursorLine, isFalse);
    final previous = decodeSettings(
      '{"cursorShape":"other","cursorBlink":"yes"}',
    )!;
    expect(previous.cursorShape, CursorShape.bar);
    expect(previous.cursorBlink, isTrue);
  });
  appTest('逐像素核对竖线、下划线、双宽光标、选择和隐藏光标', (t) async {
    await boot(t, path: '/terminal?open=desk');
    await tick(t);
    final settings = t.element(find.byType(TerminalPage)).settings
      ..setCursorBlink(false);
    final terminal = workspaceOf(t).activeSession!.terminal;
    final view = t.state<TerminalViewState>(find.byType(TerminalView));
    view.widget.focusNode!.requestFocus();
    terminal.write('\x1b[2J\x1b[4;9H中\x1b[4;9H');
    await t.pump();
    await t.pump();
    final origin = t.getTopLeft(id('terminal-caret'));
    final expected = view.globalCursorRect.shift(-origin);
    final bar = (await pixels(t))!;
    expect(bar.left, closeTo(expected.left, 1.1));
    expect(bar.top, closeTo(expected.top, 1.1));
    expect(bar.height, closeTo(expected.height, 2));
    expect(bar.width, lessThanOrEqualTo(4));
    expect(
      (await pixels(t, layer: 'terminal-line'))!.top,
      closeTo(expected.top, 1.1),
    );

    settings.setCursorShape(CursorShape.underline);
    await t.pump();
    final underline = (await pixels(t))!;
    expect(underline.bottom, closeTo(expected.bottom, 1));
    expect(underline.width, closeTo(expected.width * 2, 1.5));
    expect(underline.height, lessThanOrEqualTo(4));
    settings.setCursorShape(CursorShape.block);
    await t.pump();
    final block = (await pixels(t))!;
    expect(block.width, closeTo(expected.width * 2, 1.5));
    expect(block.height, closeTo(expected.height, 2));
    final row = terminal.buffer.lines[terminal.buffer.absoluteCursorY];
    view.widget.controller!.setSelection(
      row.createAnchor(8),
      row.createAnchor(10),
    );
    await t.pump();
    expect(await pixels(t), isNull);
    expect(await pixels(t, layer: 'terminal-line'), isNull);
    view.widget.controller!.clearSelection();
    terminal.write('\x1b[?25l');
    await t.pump();
    expect(await pixels(t), isNull);
    terminal.write('\x1b[?25h');
    await t.pump();
    expect(await pixels(t), isNotNull);
    terminal.write('line\r\n' * 100);
    await tick(t, 80);
    final scroller = view.widget.scrollController!;
    scroller.jumpTo(scroller.position.minScrollExtent);
    await t.pump();
    expect(await pixels(t), isNull);
    scroller.jumpTo(scroller.position.maxScrollExtent);
    await t.pump();
    expect(await pixels(t), isNotNull);
  });
  appTest('闪烁只在焦点窗格，减少动态效果时停闪，输出时立即常亮', (t) async {
    await boot(t, path: '/terminal?open=desk');
    await tick(t);
    final settings = t.element(find.byType(TerminalPage)).settings;
    final terminal = workspaceOf(t).activeSession!.terminal;
    final view = t.state<TerminalViewState>(find.byType(TerminalView));
    view.widget.focusNode!.requestFocus();
    terminal.write('A');
    await t.pump();
    expect(await pixels(t), isNotNull);
    await t.pump(const Duration(milliseconds: 585));
    await t.pump(const Duration(milliseconds: 585));
    expect(await pixels(t), isNull);
    terminal.write('B');
    await t.pump();
    expect(await pixels(t), isNotNull);
    settings.setReduceMotion(true);
    settings.setCursorLine(false);
    await t.pump();
    await t.pump(const Duration(milliseconds: 650));
    await t.pump(const Duration(milliseconds: 650));
    expect(await pixels(t), isNotNull);
    expect(t.state<TerminalViewState>(find.byType(TerminalView)), same(view));
    expect(id('terminal-line'), findsNothing);
    view.widget.focusNode!.unfocus();
    await t.pump();
    await t.pump();
    expect((await pixels(t))!.width, greaterThan(5));
  });
  appTest('同一设备的分屏拥有独立的助手、草稿和选区', (t) async {
    await boot(t, path: '/terminal?open=desk');
    await tick(t);
    final ws = workspaceOf(t);
    final a = ws.activeSession!;
    a.aiStore.conversationFor(a.nodeId)
      ..draft = 'left'
      ..attach('only-left', selection: true);
    await t.tap(id('terminal-split-right'));
    await t.pumpAndSettle();
    await tick(t);
    final b = ws.activeSession!;
    expect(a.nodeId, b.nodeId);
    expect(a.localId, isNot(b.localId));
    expect(b.aiStore.conversationFor(b.nodeId).draft, isEmpty);
    expect(b.aiStore.conversationFor(b.nodeId).attachment, isNull);
    expect(b.viewController, isNot(same(a.viewController)));
    ws.focus(a);
    await t.pump();
    expect(ws.activeSession!.aiStore.conversationFor(a.nodeId).draft, 'left');
  });

  appTest('中等宽度用快捷键打开助手，缩回后焦点回到当前终端', (t) async {
    await boot(t, path: '/terminal?open=desk', size: const Size(850, 690));
    await tick(t);
    Future<void> toggle() async {
      await t.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.keyI);
      await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await t.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await t.pumpAndSettle();
    }

    await toggle();
    expect(find.text('AI 助手'), findsOneWidget);
    expect(t.getSize(find.byType(TerminalView)).width, greaterThan(420));
    await t.tap(id('terminal-toggle-ai'));
    await tick(t);
    expect(find.text('AI 助手'), findsNothing);
    expect(
      t.widget<TerminalView>(find.byType(TerminalView)).focusNode!.hasFocus,
      isTrue,
    );
  });
}
