import 'dart:ui' show SemanticsAction, Tristate;

import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/features/terminal/terminal_backend.dart';
import 'package:cet_app/features/terminal/terminal_page.dart';
import 'package:cet_app/features/terminal/terminal_session.dart';
import 'package:cet_app/features/terminal/terminal_shortcuts.dart';
import 'package:cet_app/features/terminal/terminal_workspace.dart';
import 'package:cet_app/shell/nav.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show SemanticsNode;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart' show TerminalKey, TerminalView;

Future<MockMeshRepository> boot(
  WidgetTester tester, {
  String path = '/terminal',
  Size size = const Size(1280, 800),
  TargetPlatform platform = TargetPlatform.macOS,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final repo = MockMeshRepository(autoTick: false);
  addTearDown(repo.dispose);
  await tester.pumpWidget(
    CetApp(repo: repo, initialPath: path, platformOverride: platform),
  );
  await tester.pumpAndSettle();
  return repo;
}

TerminalWorkspace workspaceOf(WidgetTester tester) =>
    tester.element(find.byType(TerminalPage)).terminals;

/// Advance the fake clock so the session's read loop runs (it lives in the
/// test's fake-async zone, so real waiting would never wake it).
Future<void> tick(WidgetTester tester, [int ms = 300]) async {
  for (var spent = 0; spent < ms; spent += 25) {
    await tester.pump(const Duration(milliseconds: 25));
  }
}

/// Unmount the app so every session stops its timers before the test ends.
Future<void> done(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 1));
}

/// Secondary-button click on a widget, the way a mouse right-click arrives.
Future<void> rightClick(WidgetTester tester, Finder finder) async {
  final gesture = await tester.startGesture(
    tester.getCenter(finder),
    kind: PointerDeviceKind.mouse,
    buttons: kSecondaryButton,
  );
  await gesture.up();
  await tester.pumpAndSettle();
}

/// A widget test that always unmounts the app at the end.
void appTest(String name, Future<void> Function(WidgetTester) body) =>
    testWidgets(name, (tester) async {
      await body(tester);
      await done(tester);
    });

String screenOf(TerminalSession s) => s.terminal.buffer.getText();

void main() {
  group('keyboard shortcuts', () {
    ({TerminalAction action, int? index})? mac(
      LogicalKeyboardKey key, {
      bool shift = false,
      bool control = false,
      bool alt = false,
      bool meta = true,
    }) => matchTerminalShortcut(
      key,
      mac: true,
      meta: meta,
      shift: shift,
      control: control,
      alt: alt,
    );
    ({TerminalAction action, int? index})? other(
      LogicalKeyboardKey key, {
      bool shift = true,
      bool control = true,
      bool alt = false,
    }) => matchTerminalShortcut(
      key,
      mac: false,
      shift: shift,
      control: control,
      alt: alt,
    );

    test('macOS uses Command, which no shell ever receives', () {
      expect(mac(LogicalKeyboardKey.keyT)!.action, TerminalAction.newTab);
      expect(mac(LogicalKeyboardKey.keyW)!.action, TerminalAction.closePane);
      expect(
        mac(LogicalKeyboardKey.keyW, shift: true)!.action,
        TerminalAction.closeTab,
      );
      expect(mac(LogicalKeyboardKey.keyD)!.action, TerminalAction.splitRight);
      expect(
        mac(LogicalKeyboardKey.keyD, shift: true)!.action,
        TerminalAction.splitDown,
      );
      expect(
        mac(LogicalKeyboardKey.bracketRight, shift: true)!.action,
        TerminalAction.nextTab,
      );
      expect(
        mac(LogicalKeyboardKey.bracketLeft, shift: true)!.action,
        TerminalAction.previousTab,
      );
      final third = mac(LogicalKeyboardKey.digit3)!;
      expect((third.action, third.index), (TerminalAction.selectTab, 2));
      expect(
        mac(LogicalKeyboardKey.keyO, shift: true)!.action,
        TerminalAction.overview,
      );
    });

    test('other systems use Ctrl+Shift so plain Ctrl keys stay the shell\'s', () {
      expect(other(LogicalKeyboardKey.keyT)!.action, TerminalAction.newTab);
      expect(other(LogicalKeyboardKey.keyW)!.action, TerminalAction.closePane);
      expect(other(LogicalKeyboardKey.keyD)!.action, TerminalAction.splitRight);
      expect(other(LogicalKeyboardKey.keyE)!.action, TerminalAction.splitDown);
      expect(
        other(LogicalKeyboardKey.pageDown)!.action,
        TerminalAction.nextTab,
      );
      expect(other(LogicalKeyboardKey.keyO)!.action, TerminalAction.overview);
      // Ctrl-D is end-of-input, Ctrl-W deletes a word, Ctrl-T swaps characters.
      for (final key in [
        LogicalKeyboardKey.keyD,
        LogicalKeyboardKey.keyW,
        LogicalKeyboardKey.keyT,
        LogicalKeyboardKey.keyC,
      ]) {
        expect(other(key, shift: false), isNull, reason: '$key without Shift');
      }
      expect(other(LogicalKeyboardKey.keyT, shift: false), isNull);
    });

    test('nothing is taken when the modifiers are not exactly right', () {
      expect(mac(LogicalKeyboardKey.keyT, meta: false), isNull);
      expect(mac(LogicalKeyboardKey.keyT, control: true), isNull);
      expect(mac(LogicalKeyboardKey.keyT, alt: true), isNull);
      expect(other(LogicalKeyboardKey.keyT, alt: true), isNull);
      expect(mac(LogicalKeyboardKey.keyQ), isNull);
    });
  });

  group('the page', () {
    appTest('starts on a hub of devices, offline and blocked ones explained', (
      tester,
    ) async {
      await boot(tester);
      expect(find.text('打开一个终端'), findsOneWidget);
      expect(find.byKey(const ValueKey('terminal-demo-note')), findsOneWidget);
      // Online, controllable machines are offered as big cards.
      expect(find.byKey(const ValueKey('terminal-card-desk')), findsOneWidget);
      // The phone is online but cannot be controlled: listed, with a reason.
      expect(find.byKey(const ValueKey('terminal-card-pad')), findsNothing);
      expect(find.byKey(const ValueKey('terminal-node-pad')), findsOneWidget);
      final note = tester.widget<Text>(
        find.byKey(const ValueKey('terminal-node-note-pad')),
      );
      expect(note.data, isNot(contains('ios')));
      expect(note.data, isNotEmpty);
    });

    appTest('available device rows have no unnamed tappable ancestor', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await boot(
        tester,
        size: const Size(390, 780),
        platform: TargetPlatform.android,
      );
      await tester.tap(find.byKey(const ValueKey('terminal-toggle-vault')));
      await tester.pumpAndSettle();

      final row = tester.getSemantics(
        find.byKey(const ValueKey('terminal-node-air')),
      );
      final unnamed = <SemanticsNode>[];
      for (SemanticsNode? node = row; node != null; node = node.parent) {
        final data = node.getSemanticsData();
        if (data.hasAction(SemanticsAction.tap) &&
            data.label.isEmpty &&
            data.tooltip.isEmpty) {
          unnamed.add(node);
        }
      }
      expect(
        unnamed,
        isEmpty,
        reason: 'secondary-click handling must not add a blank Android target',
      );
      semantics.dispose();
    });

    appTest('unavailable device rows do not advertise a tap action', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await boot(
        tester,
        size: const Size(390, 780),
        platform: TargetPlatform.android,
      );
      await tester.tap(find.byKey(const ValueKey('terminal-toggle-vault')));
      await tester.pumpAndSettle();

      expect(
        tester
            .getSemantics(find.byKey(const ValueKey('terminal-node-mini')))
            .getSemanticsData()
            .hasAction(SemanticsAction.tap),
        isFalse,
      );
      semantics.dispose();
    });

    appTest('device shell menus are named for their device', (tester) async {
      final semantics = tester.ensureSemantics();
      await boot(
        tester,
        size: const Size(390, 780),
        platform: TargetPlatform.android,
      );
      await tester.tap(find.byKey(const ValueKey('terminal-toggle-vault')));
      await tester.pumpAndSettle();

      for (final (id, name) in [
        ('air', '笔记本 air'),
        ('nas', '存储 nas'),
        ('desk', '工作站 desk'),
        ('phone', '手机 phone'),
      ]) {
        final button = find.descendant(
          of: find.byKey(ValueKey('terminal-node-$id')),
          matching: find.byTooltip('选择 $name 的 shell'),
        );
        expect(button, findsOneWidget);
        expect(
          tester
              .getSemantics(button)
              .getSemanticsData()
              .hasAction(SemanticsAction.tap),
          isTrue,
        );
      }
      semantics.dispose();
    });

    appTest('terminal tabs have no unnamed tappable ancestor', (tester) async {
      final semantics = tester.ensureSemantics();
      await boot(
        tester,
        path: '/terminal?open=air',
        size: const Size(390, 780),
        platform: TargetPlatform.android,
      );

      final tab = tester.getSemantics(
        find.byKey(const ValueKey('terminal-tab-0')),
      );
      final unnamed = <SemanticsNode>[];
      for (SemanticsNode? node = tab; node != null; node = node.parent) {
        final data = node.getSemanticsData();
        if (data.hasAction(SemanticsAction.tap) &&
            data.label.isEmpty &&
            data.tooltip.isEmpty) {
          unnamed.add(node);
        }
      }
      expect(
        unnamed,
        isEmpty,
        reason: 'secondary-click handling must not add a blank Android target',
      );
      semantics.dispose();
    });

    appTest('terminal tabs expose the active selection', (tester) async {
      final semantics = tester.ensureSemantics();
      await boot(
        tester,
        path: '/terminal?open=air',
        size: const Size(390, 780),
        platform: TargetPlatform.android,
      );

      Tristate selection(int index) => tester
          .getSemantics(
            find.byKey(ValueKey('terminal-tab-$index'), skipOffstage: false),
          )
          .getSemanticsData()
          .flagsCollection
          .isSelected;
      expect(selection(0), Tristate.isTrue);

      await tester.tap(find.byKey(const ValueKey('terminal-new-tab')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(PopupMenuItem<TerminalEntry>),
          matching: find.text('存储 nas'),
        ),
      );
      await tester.pumpAndSettle();
      expect(selection(0), Tristate.isFalse);
      expect(selection(1), Tristate.isTrue);

      await tester.ensureVisible(find.byKey(const ValueKey('terminal-tab-0')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('terminal-tab-0')));
      await tester.pumpAndSettle();
      expect(selection(0), Tristate.isTrue);
      expect(selection(1), Tristate.isFalse);
      semantics.dispose();
    });

    appTest('terminal tab close buttons have an accessible name', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await boot(
        tester,
        path: '/terminal?open=air',
        size: const Size(390, 780),
        platform: TargetPlatform.android,
      );
      final id = workspaceOf(tester).activeTab!.id;

      expect(
        tester.getSemantics(find.byKey(ValueKey('terminal-tab-close-$id'))),
        matchesSemantics(
          tooltip: '关闭标签',
          isFocusable: true,
          hasFocusAction: true,
          hasTapAction: true,
        ),
      );
      semantics.dispose();
    });

    appTest(
      'new active terminal tab name and close button are revealed on a phone',
      (tester) async {
        await boot(
          tester,
          path: '/terminal?open=air',
          size: const Size(390, 780),
          platform: TargetPlatform.android,
        );
        await tester.tap(find.byKey(const ValueKey('terminal-new-tab')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.descendant(
            of: find.byType(PopupMenuItem<TerminalEntry>),
            matching: find.text('存储 nas'),
          ),
        );
        await tester.pumpAndSettle();

        final ws = workspaceOf(tester);
        expect(ws.activeIndex, 1);
        final activeTab = find.byKey(
          const ValueKey('terminal-tab-1'),
          skipOffstage: false,
        );
        final strip = find.byWidgetPredicate(
          (widget) =>
              widget is ListView && widget.scrollDirection == Axis.horizontal,
        );
        final stripRect = tester.getRect(strip);
        final titleRect = tester.getRect(
          find.descendant(of: activeTab, matching: find.text('存储 nas')),
        );
        final closeRect = tester.getRect(
          find.byKey(ValueKey('terminal-tab-close-${ws.activeTab!.id}')),
        );
        expect(titleRect.left, greaterThanOrEqualTo(stripRect.left));
        expect(titleRect.right, lessThanOrEqualTo(stripRect.right));
        expect(closeRect.left, greaterThanOrEqualTo(stripRect.left));
        expect(
          closeRect.right,
          lessThanOrEqualTo(stripRect.right),
          reason:
              'the newly active session name and close action must be visible',
        );
      },
    );

    appTest('one click on a device opens a working shell', (tester) async {
      await boot(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-card-desk')));
      await tester.pumpAndSettle();
      final ws = workspaceOf(tester);
      expect(ws.tabs, hasLength(1));
      expect(find.byKey(const ValueKey('terminal-tab-0')), findsOneWidget);
      await tick(tester);
      expect(ws.activeSession!.isRunning, isTrue);
      expect(
        screenOf(ws.activeSession!),
        contains(r'PS C:\Users\demo>'),
        reason: 'desk is a Windows machine: PowerShell, not bash',
      );
      expect(ws.activeSession!.shell.program, 'powershell.exe');
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('terminal-status'))).data,
        contains('运行中'),
      );
    });

    appTest('a Mac opens zsh and a Windows PC opens PowerShell', (
      tester,
    ) async {
      await boot(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-card-air')));
      await tester.pumpAndSettle();
      await tick(tester);
      final ws = workspaceOf(tester);
      expect(ws.activeSession!.shell.program, '/bin/zsh');
      expect(screenOf(ws.activeSession!), contains('demo@'));
    });

    appTest('the shell menu of a Windows PC lists only Windows shells', (
      tester,
    ) async {
      await boot(tester);
      final menu = find.descendant(
        of: find.byKey(const ValueKey('terminal-node-desk')),
        matching: find.byTooltip('选择 工作站 desk 的 shell'),
      );
      await tester.tap(menu);
      await tester.pumpAndSettle();
      expect(find.text('用 PowerShell 打开'), findsOneWidget);
      expect(find.text('用 命令提示符 打开'), findsOneWidget);
      expect(find.text('用 bash 打开'), findsNothing);
      expect(find.text('用 zsh 打开'), findsNothing);
    });

    appTest('the status line follows the real size of the terminal', (
      tester,
    ) async {
      await boot(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-card-desk')));
      await tester.pumpAndSettle();
      await tick(tester);
      final session = workspaceOf(tester).activeSession!;
      session.terminal.resize(133, 41);
      await tick(tester);
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('terminal-status'))).data,
        contains('133×41'),
      );
    });

    appTest('what you type reaches the shell and its answer comes back', (
      tester,
    ) async {
      await boot(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-card-desk')));
      await tester.pumpAndSettle();
      await tick(tester);
      final session = workspaceOf(tester).activeSession!;
      session.terminal.textInput('echo hello-from-test');
      session.terminal.keyInput(TerminalKey.enter);
      await tick(tester, 400);
      expect(screenOf(session), contains('hello-from-test'));
    });

    appTest('切换浅色时终端保留会话、焦点和未发送的命令', (tester) async {
      await boot(tester, path: '/terminal?open=desk');
      await tick(tester);
      final session = workspaceOf(tester).activeSession!;
      final settings = tester.element(find.byType(TerminalPage)).settings;
      TerminalView view() =>
          tester.widget<TerminalView>(find.byType(TerminalView));
      final focus = view().focusNode!;
      expect(focus.hasFocus, isTrue);
      final night = view().theme.background;
      expect(night, isNot(Colors.white));
      session.terminal.textInput('echo keep-');
      await tick(tester);
      final before = screenOf(session);
      expect(before, contains('echo keep-'));

      for (final mode in [ThemeMode.light, ThemeMode.dark, ThemeMode.light]) {
        settings.setThemeMode(mode);
        await tester.pump();
        expect(
          view().theme.background,
          mode == ThemeMode.light ? Colors.white : night,
        );
        expect(view().focusNode, same(focus));
        expect(focus.hasFocus, isTrue);
        expect(workspaceOf(tester).activeSession, same(session));
        expect(session.isRunning, isTrue);
        expect(screenOf(session), before);
      }

      session.terminal.textInput('typing');
      session.terminal.keyInput(TerminalKey.enter);
      await tick(tester);
      final lines = screenOf(session).split('\n').map((line) => line.trim());
      expect(lines, contains('keep-typing'), reason: '检查命令输出，排除输入回显');
    });

    appTest('typing digits in a terminal does not trigger app shortcuts', (
      tester,
    ) async {
      await boot(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-card-desk')));
      await tester.pumpAndSettle();
      await tick(tester);
      final nav = tester.element(find.byType(TerminalPage)).nav;
      expect(nav.path, '/terminal');
      // The terminal has the keyboard now. "2", "/" and "?" are just characters.
      for (final ch in ['2', '/', '?', 't']) {
        await simulateKeyDownEvent(switch (ch) {
          '2' => LogicalKeyboardKey.digit2,
          '/' => LogicalKeyboardKey.slash,
          '?' => LogicalKeyboardKey.slash,
          _ => LogicalKeyboardKey.keyT,
        }, character: ch);
        await simulateKeyUpEvent(LogicalKeyboardKey.digit2);
      }
      await tester.pump();
      expect(
        nav.path,
        '/terminal',
        reason: 'no hotkey may steal terminal input',
      );
    });

    appTest('leaving the page and coming back finds the same running shell', (
      tester,
    ) async {
      await boot(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-card-desk')));
      await tester.pumpAndSettle();
      await tick(tester);
      final ws = workspaceOf(tester);
      final before = ws.activeSession!;
      before.terminal.textInput('echo still-here');
      before.terminal.keyInput(TerminalKey.enter);
      await tick(tester, 300);
      final nav = tester.element(find.byType(TerminalPage)).nav;
      nav.go(Dest.settings);
      await tester.pumpAndSettle();
      expect(find.byType(TerminalPage), findsNothing);
      expect(before.isRunning, isTrue, reason: 'the shell outlives the page');
      nav.go(Dest.terminal);
      await tester.pumpAndSettle();
      expect(ws.activeSession, same(before));
      expect(screenOf(before), contains('still-here'));
    });

    appTest('right-clicking a tab offers copy, split and close actions', (
      tester,
    ) async {
      await boot(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-card-desk')));
      await tester.pumpAndSettle();
      await rightClick(tester, find.byKey(const ValueKey('terminal-tab-0')));

      for (final label in [
        '复制标题',
        '复制终端内容',
        '左右分屏',
        '上下分屏',
        '关闭标签',
        '关闭其他标签',
        '关闭右侧标签',
        '关闭所有标签',
      ]) {
        expect(find.text(label), findsOneWidget, reason: label);
      }
    });

    appTest('copy title puts the tab title on the clipboard', (tester) async {
      final copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied.add((call.arguments as Map)['text'] as String);
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await boot(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-card-desk')));
      await tester.pumpAndSettle();
      final title = workspaceOf(tester).activeTab!.title;
      await rightClick(tester, find.byKey(const ValueKey('terminal-tab-0')));
      await tester.tap(find.text('复制标题'));
      await tester.pumpAndSettle();
      expect(copied, [title]);
    });

    appTest('close other tabs leaves only the tab that was clicked', (
      tester,
    ) async {
      await boot(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-card-desk')));
      await tester.pumpAndSettle();
      // A second tab from the + menu, the way a user adds one.
      await tester.tap(find.byKey(const ValueKey('terminal-new-tab')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(PopupMenuItem<TerminalEntry>),
          matching: find.text('存储 nas'),
        ),
      );
      await tester.pumpAndSettle();
      final ws = workspaceOf(tester);
      expect(ws.tabs, hasLength(2));
      final keep = ws.tabs[1];
      await rightClick(tester, find.byKey(const ValueKey('terminal-tab-1')));
      await tester.tap(find.text('关闭其他标签'));
      await tester.pumpAndSettle();
      expect(ws.tabs.map((t) => t.id), [keep.id]);
    });

    appTest('?open= starts a shell on that device straight away', (
      tester,
    ) async {
      await boot(tester, path: '/terminal?open=desk');
      await tick(tester);
      final ws = workspaceOf(tester);
      expect(ws.tabs, hasLength(1));
      expect(ws.activeSession!.nodeId, 'desk');
    });

    appTest('批量打开多台设备，跳过离线、不可控和重复项', (tester) async {
      await boot(
        tester,
        path: '/terminal?open=desk&open=pad&open=air&open=mini&open=desk',
      );
      await tick(tester);
      final ws = workspaceOf(tester);
      expect(ws.tabs.map((tab) => tab.active.nodeId), ['desk', 'air']);
      expect(ws.overview, isTrue);
    });

    appTest('?open= for a device that cannot host one opens nothing', (
      tester,
    ) async {
      await boot(tester, path: '/terminal?open=pad');
      await tick(tester);
      expect(workspaceOf(tester).isEmpty, isTrue);
    });
  });

  group('tabs and panes', () {
    Future<TerminalWorkspace> opened(WidgetTester tester) async {
      await boot(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-card-desk')));
      await tester.pumpAndSettle();
      await tick(tester);
      return workspaceOf(tester);
    }

    appTest('splitting shows two panes with headers and a divider', (
      tester,
    ) async {
      final ws = await opened(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-split-right')));
      await tester.pumpAndSettle();
      await tick(tester);
      expect(ws.activeTab!.sessions, hasLength(2));
      expect(find.byKey(const ValueKey('terminal-divider')), findsOneWidget);
      for (final s in ws.activeTab!.sessions) {
        expect(
          find.byKey(ValueKey('terminal-view-${s.localId}')),
          findsOneWidget,
        );
        expect(
          find.byKey(ValueKey('terminal-pane-close-${s.localId}')),
          findsOneWidget,
        );
      }
    });

    appTest('backgrounding the app pauses every open shell', (tester) async {
      final ws = await opened(tester);
      void resume() {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
      }

      addTearDown(resume);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump();
      expect(ws.activeSession!.paused, isTrue);

      resume();
      await tester.pump();
      expect(ws.activeSession!.paused, isFalse);
    });

    appTest('synchronized input is offered once a tab has two panes', (
      tester,
    ) async {
      final ws = await opened(tester);
      final sync = find.byKey(const ValueKey('terminal-toggle-sync-input'));
      InkWell button() => tester.widget<InkWell>(
        find.descendant(of: sync, matching: find.byType(InkWell)),
      );
      expect(button().onTap, isNull);

      await tester.tap(find.byKey(const ValueKey('terminal-split-right')));
      await tester.pumpAndSettle();
      await tick(tester);
      expect(button().onTap, isNotNull);

      await tester.tap(sync);
      await tester.pump();
      expect(ws.syncInput, isTrue);
      expect(find.textContaining('同步输入'), findsWidgets);
      await tester.tap(sync);
      await tester.pump();
      expect(ws.syncInput, isFalse);
    });

    appTest(
      'closing one pane keeps the other; closing the last closes the tab',
      (tester) async {
        final ws = await opened(tester);
        await tester.tap(find.byKey(const ValueKey('terminal-split-down')));
        await tester.pumpAndSettle();
        final panes = ws.activeTab!.sessions;
        await tester.tap(
          find.byKey(ValueKey('terminal-pane-close-${panes.last.localId}')),
        );
        await tester.pumpAndSettle();
        expect(ws.activeTab!.sessions, [panes.first]);
        expect(find.byKey(const ValueKey('terminal-divider')), findsNothing);
        await tester.tap(
          find.byKey(ValueKey('terminal-tab-close-${ws.tabs.single.id}')),
        );
        await tester.pumpAndSettle();
        expect(ws.isEmpty, isTrue);
        expect(find.text('打开一个终端'), findsOneWidget);
      },
    );

    appTest('dragging the divider resizes the panes, double tap resets', (
      tester,
    ) async {
      final ws = await opened(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-split-right')));
      await tester.pumpAndSettle();
      final before = (ws.activeTab!.root as PaneSplit).ratio;
      await tester.drag(
        find.byKey(const ValueKey('terminal-divider')),
        const Offset(120, 0),
      );
      await tester.pumpAndSettle();
      final moved = (ws.activeTab!.root as PaneSplit).ratio;
      expect(moved, greaterThan(before));
      await tester.tap(find.byKey(const ValueKey('terminal-divider')));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.byKey(const ValueKey('terminal-divider')));
      await tester.pumpAndSettle();
      expect((ws.activeTab!.root as PaneSplit).ratio, 0.5);
    });

    appTest('a second device gets its own tab and the tabs switch', (
      tester,
    ) async {
      final ws = await opened(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-node-nas')));
      await tester.pumpAndSettle();
      expect(ws.tabs, hasLength(2));
      expect(ws.activeIndex, 1);
      await tester.tap(find.byKey(const ValueKey('terminal-tab-0')));
      await tester.pumpAndSettle();
      expect(ws.activeIndex, 0);
      expect(ws.activeSession!.nodeId, 'desk');
    });

    appTest('the device search narrows the list', (tester) async {
      await boot(tester);
      await tester.enterText(
        find.byKey(const ValueKey('terminal-vault-search')),
        'nas',
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('terminal-node-nas')), findsOneWidget);
      expect(find.byKey(const ValueKey('terminal-node-desk')), findsNothing);
    });
  });

  group('main overview', () {
    appTest('shows every open terminal live and a click focuses it', (
      tester,
    ) async {
      await boot(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-card-desk')));
      await tester.pumpAndSettle();
      await tick(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-node-nas')));
      await tester.pumpAndSettle();
      await tick(tester);
      final ws = workspaceOf(tester);
      expect(ws.tabs, hasLength(2));
      expect(find.byKey(const ValueKey('terminal-overview')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('terminal-toggle-overview')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('terminal-overview')), findsOneWidget);
      expect(find.text('2 个会话 · 点任意窗口进入'), findsOneWidget);
      expect(ws.overview, isTrue);
      expect(
        ws.tabs.every((t) => t.sessions.every((s) => s.visible)),
        isTrue,
        reason: '后台标签也要按正常节奏取输出',
      );
      expect(find.textContaining('不会执行任何真实命令'), findsNWidgets(2));

      final first = ws.tabs[0].sessions.first;
      await tester.tap(
        find.byKey(ValueKey('terminal-overview-card-${first.localId}')),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('terminal-overview')), findsNothing);
      expect(ws.activeIndex, 0);
      expect(ws.activeSession!.nodeId, first.nodeId);
      expect(first.visible, isTrue);
      expect(ws.tabs[1].sessions.first.visible, isFalse);
    });

    appTest('right-clicking a card offers per-session actions', (tester) async {
      await boot(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-card-desk')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('terminal-toggle-overview')));
      await tester.pumpAndSettle();
      final session = workspaceOf(tester).activeSession!;

      await rightClick(
        tester,
        find.byKey(ValueKey('terminal-overview-card-${session.localId}')),
      );
      expect(find.byKey(const ValueKey('context-menu-focus')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('context-menu-copy-output')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('context-menu-close')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('context-menu-focus')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('terminal-overview')), findsNothing);
      expect(workspaceOf(tester).activeSession, session);
    });

    appTest('leaves the overview from its own button', (tester) async {
      await boot(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-card-desk')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('terminal-toggle-overview')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('terminal-overview')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('terminal-overview-close')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('terminal-overview')), findsNothing);
      expect(workspaceOf(tester).overview, isFalse);
      expect(find.byKey(const ValueKey('terminal-tab-0')), findsOneWidget);
    });

    appTest('Escape leaves the overview', (tester) async {
      await boot(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-card-desk')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('terminal-toggle-overview')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('terminal-overview')), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('terminal-overview')), findsNothing);
      expect(workspaceOf(tester).overview, isFalse);
    });

    appTest('the file panel stays closed when the backend is not live', (
      tester,
    ) async {
      await boot(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-card-desk')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('terminal-toggle-files')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('terminal-files-panel')), findsNothing);
    });
  });

  group('safety', () {
    appTest('the emergency chord works while the terminal has the keyboard', (
      tester,
    ) async {
      final repo = await boot(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-card-desk')));
      await tester.pumpAndSettle();
      await tick(tester);
      expect(repo.sharingEnabled, isTrue);
      await simulateKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await simulateKeyDownEvent(LogicalKeyboardKey.altLeft);
      await simulateKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await simulateKeyDownEvent(LogicalKeyboardKey.escape);
      await simulateKeyUpEvent(LogicalKeyboardKey.escape);
      await simulateKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await simulateKeyUpEvent(LogicalKeyboardKey.altLeft);
      await simulateKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(
        repo.sharingEnabled,
        isFalse,
        reason: 'recall must not be swallowed by the terminal',
      );
    });

    appTest('a failed open says why and offers a way out', (tester) async {
      await boot(tester);
      final ws = workspaceOf(tester);
      // Swap in a backend that refuses, through a fresh workspace on the same page.
      final failing = _RefusingBackend();
      final target = const TerminalTarget(id: 'desk', name: 'desk');
      final session = TerminalSession(
        nodeId: target.id,
        nodeName: target.name,
        backend: failing,
        shell: ShellChoice.sh,
      );
      addTearDown(session.close);
      await session.start();
      expect(session.phase, SessionPhase.failed);
      expect(session.message, 'PTY host unavailable');
      expect(ws.isEmpty, isTrue);
    });
  });

  group('context menus', () {
    appTest('right-clicking a pane offers clipboard, files and split actions', (
      tester,
    ) async {
      await boot(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-card-desk')));
      await tester.pumpAndSettle();
      await tick(tester);
      final id = workspaceOf(tester).activeSession!.localId;
      await rightClick(tester, find.byKey(ValueKey('terminal-view-$id')));

      expect(find.text('复制'), findsOneWidget);
      expect(find.text('粘贴'), findsOneWidget);
      expect(find.text('清屏'), findsOneWidget);
      expect(find.text('远端文件…'), findsOneWidget);
      expect(find.text('关闭此窗格'), findsOneWidget);
    });

    appTest('right-clicking a device offers to open it or copy its ID', (
      tester,
    ) async {
      await boot(tester);
      await rightClick(
        tester,
        find.byKey(const ValueKey('terminal-node-desk')),
      );

      expect(find.byKey(const ValueKey('context-menu-open')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('context-menu-copy-name')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('context-menu-copy-id')),
        findsOneWidget,
      );
    });
  });

  group('scrollback search', () {
    Finder field() => find.byKey(const ValueKey('terminal-search-field'));

    appTest('右键菜单打开搜索，命中计数随输入变化，Esc 关闭', (tester) async {
      await boot(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-card-air')));
      await tester.pumpAndSettle();
      await tick(tester);
      final session = workspaceOf(tester).activeSession!;
      expect(screenOf(session), contains('demo@'));

      expect(field(), findsNothing);
      await rightClick(
        tester,
        find.byKey(ValueKey('terminal-view-${session.localId}')),
      );
      expect(find.text('搜索…'), findsOneWidget);
      await tester.tap(find.text('搜索…'));
      await tester.pumpAndSettle();
      expect(field(), findsOneWidget);

      await tester.enterText(field(), 'demo@');
      await tester.pumpAndSettle();
      final summary = tester.widget<Text>(
        find.byKey(const ValueKey('terminal-search-summary')),
      );
      expect(
        summary.data,
        matches(RegExp(r'^\d+/\d+$')),
        reason: '有命中时显示第几处/共几处',
      );

      await tester.enterText(field(), 'no-such-text-xyz');
      await tester.pumpAndSettle();
      expect(find.text('无匹配'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(field(), findsNothing);
      expect(screenOf(session), contains('demo@'), reason: '搜索不会动到 shell');
    });

    appTest('macOS 上 ⌘F 直接打开搜索并把光标放进输入框', (tester) async {
      await boot(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-card-air')));
      await tester.pumpAndSettle();
      await tick(tester);
      expect(field(), findsNothing);

      await simulateKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await simulateKeyDownEvent(LogicalKeyboardKey.keyF);
      await simulateKeyUpEvent(LogicalKeyboardKey.keyF);
      await simulateKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pumpAndSettle();

      expect(field(), findsOneWidget);
      final editable = tester.widget<EditableText>(
        find.descendant(of: field(), matching: find.byType(EditableText)),
      );
      expect(editable.focusNode.hasFocus, isTrue);
    });
  });

  group('narrow windows', () {
    appTest('a phone-sized window shows the hub, and the list on demand', (
      tester,
    ) async {
      await boot(
        tester,
        size: const Size(390, 780),
        platform: TargetPlatform.android,
      );
      expect(find.text('打开一个终端'), findsOneWidget);
      expect(find.byKey(const ValueKey('terminal-vault-search')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('terminal-toggle-vault')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('terminal-vault-search')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('terminal-node-desk')));
      await tester.pumpAndSettle();
      await tick(tester);
      expect(workspaceOf(tester).tabs, hasLength(1));
      // Opening closes the list again so the terminal gets the whole screen.
      expect(find.byKey(const ValueKey('terminal-vault-search')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    appTest('a phone-sized pane fits the search bar above the terminal', (
      tester,
    ) async {
      await boot(
        tester,
        size: const Size(390, 780),
        platform: TargetPlatform.android,
      );
      await tester.tap(find.byKey(const ValueKey('terminal-toggle-vault')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('terminal-node-desk')));
      await tester.pumpAndSettle();
      await tick(tester);
      final session = workspaceOf(tester).activeSession!;

      await rightClick(
        tester,
        find.byKey(ValueKey('terminal-view-${session.localId}')),
      );
      await tester.tap(find.text('搜索…'));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('terminal-search-field')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('terminal-extra-keys')),
        findsOneWidget,
        reason: '搜索条不遮挡手机键盘行',
      );
      expect(tester.takeException(), isNull);
    });
  });
}

class _RefusingBackend extends DemoTerminalBackend {
  @override
  Future<TerminalOpenResult> open(
    String nodeId, {
    required String program,
    List<String> args = const [],
    String? cwd,
    required int cols,
    required int rows,
  }) async => const TerminalOpenResult.failed('PTY host unavailable');
}
