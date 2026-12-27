import 'dart:convert';

import 'package:cet_app/data/models.dart';
import 'package:cet_app/features/terminal/terminal_backend.dart';
import 'package:cet_app/features/terminal/terminal_session.dart';
import 'package:cet_app/features/terminal/terminal_workspace.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_terminal_backend.dart';

const mac = TerminalTarget(id: 'a', name: 'Mac mini', os: OsKind.macos);
const box = TerminalTarget(id: 'b', name: 'Linux box', os: OsKind.linux);
const win = TerminalTarget(id: 'c', name: 'PC', os: OsKind.windows);

Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 20));

TerminalWorkspace workspace(FakeBackend backend, {int max = 16}) {
  final w = TerminalWorkspace(backend: backend, maxSessions: max);
  addTearDown(w.dispose);
  return w;
}

void main() {
  test('opening a node starts the shell that fits its system', () async {
    final backend = FakeBackend();
    final w = workspace(backend);
    w.openTab(mac);
    w.openTab(box);
    w.openTab(win);
    await settle();
    expect(backend.opens.map((o) => o.program), [
      '/bin/zsh',
      '/bin/bash',
      'powershell.exe',
    ]);
    expect(w.tabs, hasLength(3));
    expect(w.activeIndex, 2, reason: 'the newest tab has focus');
  });

  test('every system offers its own shells, never another one\'s', () {
    List<String> names(OsKind os) =>
        ShellChoice.forOs(os).map((s) => s.program).toList();
    expect(names(OsKind.macos), ['/bin/zsh', '/bin/bash', '/bin/sh']);
    expect(names(OsKind.linux), ['/bin/bash', '/bin/zsh', '/bin/sh']);
    expect(names(OsKind.windows), ['powershell.exe', 'pwsh.exe', 'cmd.exe']);
    expect(win.defaultShell.args, ['-NoLogo']);
    for (final unix in [OsKind.macos, OsKind.linux]) {
      expect(ShellChoice.forOs(unix).any((s) => s.isWindowsShell), isFalse);
    }
    expect(
      ShellChoice.forOs(OsKind.windows).every((s) => s.isWindowsShell),
      isTrue,
      reason: 'no /bin/bash on Windows',
    );
  });

  test('a split pane keeps the shell list of its system', () async {
    final w = workspace(FakeBackend());
    final first = w.openTab(win)!;
    final second = w.split(first, Axis.horizontal)!;
    expect(second.shellOptions.map((s) => s.label), [
      'PowerShell',
      'PowerShell 7',
      '命令提示符',
    ]);
    expect(second.shell.program, 'powershell.exe');
  });

  test(
    'the demo shell speaks the dialect of the shell it was opened as',
    () async {
      final demo = DemoTerminalBackend();
      Future<String> run(ShellChoice shell, String command) async {
        final opened = await demo.open(
          'desk',
          program: shell.program,
          args: shell.args,
          cols: 80,
          rows: 24,
        );
        final id = opened.sessionId!;
        final banner = String.fromCharCodes(
          (await demo.read('desk', id)).bytes,
        );
        await demo.write('desk', id, '$command\r'.codeUnits);
        final out = utf8.decode((await demo.read('desk', id)).bytes);
        return banner + out;
      }

      final ps = await run(ShellChoice.powershell, 'Get-Location');
      expect(ps, contains(r'PS C:\Users\demo>'));
      expect(ps, contains('C:\\Users\\demo\r\n'));
      expect(ps, isNot(contains('demo@desk')));

      final cmd = await run(ShellChoice.cmd, 'ls');
      expect(cmd, contains(r'C:\Users\demo>'));
      expect(cmd, contains('不是内部或外部命令'));

      final cmdDir = await run(ShellChoice.cmd, 'dir');
      expect(cmdDir, contains('<DIR>'));

      final sh = await run(ShellChoice.zsh, 'pwd');
      expect(sh, contains('demo@desk'));
      expect(sh, contains('/home/demo'));

      final posixDir = await run(ShellChoice.bash, 'dir');
      expect(
        posixDir,
        contains('演示终端不执行真实命令'),
        reason: 'dir is not a Unix command',
      );
    },
  );

  test('only the visible tab is polled at full speed', () async {
    final w = workspace(FakeBackend());
    final first = w.openTab(mac)!;
    final second = w.openTab(box)!;
    expect(first.visible, isFalse);
    expect(second.visible, isTrue);
    w.activate(0);
    expect(first.visible, isTrue);
    expect(second.visible, isFalse);
  });

  test('main overview keeps every tab polling at full speed', () async {
    final w = workspace(FakeBackend());
    final first = w.openTab(mac)!;
    final second = w.openTab(box)!;
    w.setOverview(true);
    expect(w.overview, isTrue);
    expect(first.visible, isTrue);
    expect(second.visible, isTrue);
    w.setOverview(false);
    expect(w.overview, isFalse);
    expect(first.visible, isFalse, reason: 'behind the active tab again');
    expect(second.visible, isTrue);
  });

  group('multi-device input', () {
    test('synchronized typing reaches every pane in the tab, once', () async {
      final backend = FakeBackend();
      final w = workspace(backend);
      final first = w.openTab(mac)!;
      w.split(first, Axis.horizontal);
      w.setSyncInput(true);
      await settle();

      final before = backend.writes.length;
      first.terminal.textInput('uptime\r');
      await settle();
      expect(
        backend.writes.length - before,
        2,
        reason: 'the pane itself and its partner',
      );

      w.setSyncInput(false);
      final quiet = backend.writes.length;
      first.terminal.textInput('x');
      await settle();
      expect(backend.writes.length - quiet, 1);
    });

    test('synchronized typing never leaks into another tab', () async {
      final backend = FakeBackend();
      final w = workspace(backend);
      final first = w.openTab(mac)!;
      w.split(first, Axis.horizontal);
      w.openTab(box);
      w.setSyncInput(true);
      await settle();

      final before = backend.writes.length;
      first.terminal.textInput('x');
      await settle();
      expect(backend.writes.length - before, 2);
    });

    test('a paused workspace pauses and wakes every shell', () async {
      final w = workspace(FakeBackend());
      final a = w.openTab(mac)!;
      final b = w.split(a, Axis.horizontal)!;
      w.setPaused(true);
      expect(a.paused, isTrue);
      expect(b.paused, isTrue);
      w.setPaused(false);
      expect(a.paused, isFalse);
      expect(b.paused, isFalse);
    });
  });

  test('the saved font size is restored and changes are reported', () {
    final seen = <double>[];
    final w = TerminalWorkspace(
      backend: FakeBackend(),
      initialFontSize: 17,
      onFontSizeChanged: seen.add,
    );
    addTearDown(w.dispose);
    expect(w.fontSize, 17);
    w.setFontSize(15);
    expect(seen, [15]);
    // Clamping still reports the value actually used.
    w.setFontSize(99);
    expect(seen, [15, TerminalWorkspace.maxFontSize]);
  });

  test('font size stays readable and shared by every pane', () async {
    final w = workspace(FakeBackend());
    expect(w.fontSize, 13);
    w.setFontSize(18);
    expect(w.fontSize, 18);
    w.setFontSize(99);
    expect(w.fontSize, TerminalWorkspace.maxFontSize);
    w.setFontSize(1);
    expect(w.fontSize, TerminalWorkspace.minFontSize);
  });

  group('splitting', () {
    test('puts the new shell beside the old one on the same node', () async {
      final backend = FakeBackend();
      final w = workspace(backend);
      final first = w.openTab(mac)!;
      final second = w.split(first, Axis.horizontal)!;
      await settle();
      final root = w.activeTab!.root as PaneSplit;
      expect(root.axis, Axis.horizontal);
      expect((root.first as PaneLeaf).session, first);
      expect((root.second as PaneLeaf).session, second);
      expect(second.nodeId, first.nodeId);
      expect(w.activeSession, second, reason: 'the new pane takes focus');
      expect(w.activeTab!.title, 'Mac mini · 2');
      expect(backend.opens, hasLength(2));
    });

    test('nesting works and closing a pane collapses its split', () async {
      final w = workspace(FakeBackend());
      final a = w.openTab(mac)!;
      final b = w.split(a, Axis.horizontal)!;
      final c = w.split(b, Axis.vertical)!;
      final tree = w.activeTab!.root as PaneSplit;
      expect(tree.second, isA<PaneSplit>());
      expect(w.activeTab!.sessions, [a, b, c]);

      await w.closeSession(b);
      expect(w.activeTab!.sessions, [a, c]);
      expect(w.activeTab!.root, isA<PaneSplit>());
      expect(
        (w.activeTab!.root as PaneSplit).second,
        isA<PaneLeaf>(),
        reason: 'the inner split collapsed into its survivor',
      );

      await w.closeSession(c);
      expect(w.activeTab!.root, isA<PaneLeaf>());
      expect(w.activeSession, a);
    });

    test('closing the focused pane hands focus to a surviving one', () async {
      final w = workspace(FakeBackend());
      final a = w.openTab(mac)!;
      final b = w.split(a, Axis.horizontal)!;
      expect(w.activeSession, b);
      await w.closeSession(b);
      expect(w.activeSession, a);
    });
  });

  group('tab menu', () {
    test('closing the other tabs keeps only the chosen one', () async {
      final w = workspace(FakeBackend());
      w.openTab(mac);
      w.openTab(box);
      w.openTab(win);
      await w.closeOtherTabs(w.tabs[1]);
      expect(w.tabs.map((t) => t.active.nodeName), ['Linux box']);
      expect(w.activeTab!.active.nodeName, 'Linux box');
    });

    test('closing to the right keeps the tabs on the left, including the chosen one', () async {
      final w = workspace(FakeBackend());
      w.openTab(mac);
      w.openTab(box);
      w.openTab(win);
      await w.closeTabsToRight(w.tabs[1]);
      expect(w.tabs.map((t) => t.active.nodeName), ['Mac mini', 'Linux box']);
    });

    test('closing to the right from the last tab changes nothing', () async {
      final w = workspace(FakeBackend());
      w.openTab(mac);
      w.openTab(box);
      await w.closeTabsToRight(w.tabs.last);
      expect(w.tabs, hasLength(2));
    });
  });

  group('closing', () {
    test('the last pane of a tab removes the tab and the host shell', () async {
      final backend = FakeBackend();
      final w = workspace(backend);
      final a = w.openTab(mac)!;
      await settle();
      await w.closeSession(a);
      expect(w.isEmpty, isTrue);
      expect(w.activeIndex, -1);
      expect(backend.closed, ['s1']);
    });

    test('the active index follows the tabs that remain', () async {
      final w = workspace(FakeBackend());
      w.openTab(mac);
      w.openTab(box);
      w.openTab(win);
      await w.closeTab(w.tabs[2]); // active, last
      expect(w.activeIndex, 1);
      await w.closeTab(w.tabs[0]); // before the active one
      expect(w.tabs, hasLength(1));
      expect(w.activeIndex, 0);
      expect(w.activeTab!.active.nodeName, 'Linux box');
    });

    test('closing a tab closes every shell in it', () async {
      final backend = FakeBackend()
        ..openResult = const TerminalOpenResult.session('x');
      final w = workspace(backend);
      final a = w.openTab(mac)!;
      w.split(a, Axis.vertical);
      await settle();
      await w.closeTab(w.tabs.single);
      expect(backend.closed, ['x', 'x']);
    });

    test('disposing the workspace never leaves shells on the host', () async {
      final backend = FakeBackend();
      final w = TerminalWorkspace(backend: backend);
      w.openTab(mac);
      w.openTab(box);
      await settle();
      w.dispose();
      await settle();
      expect(backend.closed, hasLength(2));
    });
  });

  test('a cap on open shells is enforced and explained', () async {
    final w = workspace(FakeBackend(), max: 2);
    final a = w.openTab(mac)!;
    expect(w.openTab(box), isNotNull);
    expect(w.blockedReason, contains('2'));
    expect(w.openTab(win), isNull);
    expect(w.split(a, Axis.horizontal), isNull);
    expect(w.sessionCount, 2);
  });

  test('tabs can be walked in both directions and wrap', () async {
    final w = workspace(FakeBackend());
    w.openTab(mac);
    w.openTab(box);
    w.openTab(win);
    w.next();
    expect(w.activeIndex, 0);
    w.previous();
    expect(w.activeIndex, 2);
  });

  test('divider positions stay inside a usable range', () async {
    final w = workspace(FakeBackend());
    final a = w.openTab(mac)!;
    w.split(a, Axis.horizontal);
    final split = w.activeTab!.root as PaneSplit;
    w.resizeSplit(split, 0.01);
    expect((w.activeTab!.root as PaneSplit).ratio, 0.15);
    w.resizeSplit(w.activeTab!.root as PaneSplit, 5);
    expect((w.activeTab!.root as PaneSplit).ratio, 0.85);
    w.resizeSplit(w.activeTab!.root as PaneSplit, 0.4);
    expect((w.activeTab!.root as PaneSplit).ratio, 0.4);
  });

  test('a confirmation lasts for the run, per node', () {
    final w = workspace(FakeBackend());
    expect(w.isConfirmed('a'), isFalse);
    w.confirm('a');
    expect(w.isConfirmed('a'), isTrue);
    expect(w.isConfirmed('b'), isFalse);
  });

  test('focusing a pane in another tab switches to that tab', () async {
    final w = workspace(FakeBackend());
    final a = w.openTab(mac)!;
    final b = w.split(a, Axis.horizontal)!;
    w.openTab(box);
    expect(w.activeIndex, 1);
    w.focus(a);
    expect(w.activeIndex, 0);
    expect(w.activeSession, a);
    expect(b.visible, isTrue);
  });

  test('every tab announces changes so the page redraws', () async {
    final w = workspace(FakeBackend());
    var notified = 0;
    w.addListener(() => notified++);
    final a = w.openTab(mac)!;
    final before = notified;
    w.split(a, Axis.horizontal);
    expect(notified, greaterThan(before));
  });

  test('a node keeps its shell while the user looks at another tab', () async {
    final w = workspace(FakeBackend());
    final macSession = w.openTab(mac)!;
    final boxSession = w.openTab(box)!;
    expect(w.activeSession, boxSession);
    // AI 的对话绑定设备：切走之后仍要能找到原来那台设备的终端。
    expect(w.sessionForNode('a'), macSession);
    expect(w.sessionForNode('b'), boxSession);
    expect(w.sessionForNode('c'), isNull);
  });

  test('shell choice can be overridden per tab', () async {
    final backend = FakeBackend();
    final w = workspace(backend);
    w.openTab(mac, shell: ShellChoice.sh);
    await settle();
    expect(backend.opens.single.program, '/bin/sh');
    expect(backend.opens.single.args, isEmpty);
  });
}
