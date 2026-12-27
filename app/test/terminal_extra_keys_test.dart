import 'dart:convert';

import 'package:cet_app/design/theme.dart';
import 'package:cet_app/features/terminal/extra_keys.dart';
import 'package:cet_app/features/terminal/terminal_backend.dart';
import 'package:cet_app/features/terminal/terminal_session.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'terminal_page_test.dart';

class _RecordingBackend extends DemoTerminalBackend {
  final sent = <int>[];

  @override
  Future<String?> write(
    String nodeId,
    String sessionId,
    List<int> bytes,
  ) async {
    sent.addAll(bytes);
    return super.write(nodeId, sessionId, bytes);
  }
}

void main() {
  testWidgets('extra keys send the exact bytes a keyboard would', (
    tester,
  ) async {
    final backend = _RecordingBackend();
    final session = TerminalSession(
      nodeId: 'desk',
      nodeName: 'desk',
      backend: backend,
      shell: ShellChoice.sh,
    );
    await session.start();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(body: TerminalExtraKeys(session: session)),
      ),
    );
    await tester.pump();
    expect(session.isRunning, isTrue);

    Future<void> sends(String name, String expected) async {
      backend.sent.clear();
      await tester.tap(find.byKey(ValueKey('extra-key-$name')));
      await tester.pump();
      await tester.pump();
      expect(
        utf8.decode(backend.sent),
        expected,
        reason: '$name must send the same bytes as the physical key',
      );
    }

    await sends('esc', '\x1b');
    await sends('tab', '\t');
    await sends('pipe', '|');
    await sends('tilde', '~');
    await sends('left', '\x1b[D');
    await sends('down', '\x1b[B');
    await sends('up', '\x1b[A');
    await sends('right', '\x1b[C');

    backend.sent.clear();
    await tester.tap(find.byKey(const ValueKey('extra-key-ctrl')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(PopupMenuItem<String>, 'Ctrl+C'));
    await tester.pumpAndSettle();
    await tester.pump();
    expect(utf8.decode(backend.sent), '\x03');

    backend.sent.clear();
    await tester.tap(find.byKey(const ValueKey('extra-key-more')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(PopupMenuItem<String>, 'PgUp 上翻一页'));
    await tester.pumpAndSettle();
    await tester.pump();
    expect(utf8.decode(backend.sent), '\x1b[5~');

    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await session.close();
  });

  testWidgets('icon-only arrow keys expose their direction names', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final session = TerminalSession(
      nodeId: 'desk',
      nodeName: 'desk',
      backend: DemoTerminalBackend(),
      shell: ShellChoice.sh,
    );
    await session.start();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(body: TerminalExtraKeys(session: session)),
      ),
    );
    await tester.pump();

    for (final (name, label) in [
      ('left', '左方向键'),
      ('down', '下方向键'),
      ('up', '上方向键'),
      ('right', '右方向键'),
    ]) {
      expect(
        tester.getSemantics(find.byKey(ValueKey('extra-key-$name'))),
        matchesSemantics(
          tooltip: label,
          isFocusable: true,
          hasFocusAction: true,
          hasTapAction: true,
        ),
      );
    }

    semantics.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
    await session.close();
  });

  group('in the app', () {
    appTest('a phone gets the extra keys only once a terminal is open', (
      tester,
    ) async {
      await boot(
        tester,
        size: const Size(390, 780),
        platform: TargetPlatform.android,
      );
      expect(find.byKey(const ValueKey('terminal-extra-keys')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('terminal-toggle-vault')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('terminal-node-desk')));
      await tester.pumpAndSettle();
      await tick(tester);

      expect(find.byKey(const ValueKey('terminal-extra-keys')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('extra-key-ctrl')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(PopupMenuItem<String>, 'Ctrl+C'));
      await tester.pumpAndSettle();
      await tick(tester);
      expect(screenOf(workspaceOf(tester).activeSession!), contains('^C'));
      expect(tester.takeException(), isNull);
    });

    appTest('a desktop keyboard makes the extra keys unnecessary', (
      tester,
    ) async {
      await boot(tester);
      await tester.tap(find.byKey(const ValueKey('terminal-node-desk')));
      await tester.pumpAndSettle();
      await tick(tester);
      expect(workspaceOf(tester).activeSession, isNotNull);
      expect(find.byKey(const ValueKey('terminal-extra-keys')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
