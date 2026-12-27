import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/design/shortcuts.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> boot(WidgetTester tester, TargetPlatform platform) async {
  tester.view.physicalSize = const Size(1440, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final repo = MockMeshRepository(autoTick: false);
  addTearDown(repo.dispose);
  await tester.pumpWidget(CetApp(repo: repo, platformOverride: platform));
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  test('macOS writes modifiers as symbols, in the system order', () {
    expect(CetShortcut.label(TargetPlatform.macOS, 'K', primary: true), '⌘K');
    expect(
      CetShortcut.label(TargetPlatform.macOS, 'D', primary: true, shift: true),
      '⇧⌘D',
    );
    expect(
      CetShortcut.label(
        TargetPlatform.macOS,
        'Esc',
        ctrl: true,
        alt: true,
        shift: true,
      ),
      '⌃⌥⇧⎋',
    );
  });

  test('Windows and Linux spell the modifiers out with plus signs', () {
    expect(
      CetShortcut.label(TargetPlatform.windows, 'K', primary: true),
      'Ctrl+K',
    );
    expect(
      CetShortcut.label(TargetPlatform.linux, 'D', primary: true, shift: true),
      'Ctrl+Shift+D',
    );
    expect(
      CetShortcut.label(
        TargetPlatform.windows,
        'Esc',
        ctrl: true,
        alt: true,
        shift: true,
      ),
      'Ctrl+Alt+Shift+Esc',
    );
  });

  test('the primary binding is ⌘ on macOS and Ctrl everywhere else', () {
    final mac = CetShortcut.primary(
      TargetPlatform.macOS,
      LogicalKeyboardKey.keyK,
    );
    expect((mac.meta, mac.control), (true, false));
    final windows = CetShortcut.primary(
      TargetPlatform.windows,
      LogicalKeyboardKey.keyK,
    );
    expect((windows.meta, windows.control), (false, true));
  });

  testWidgets('on macOS ⌘K opens the palette', (tester) async {
    await boot(tester, TargetPlatform.macOS);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('执行'), findsOneWidget);
  });

  testWidgets(
    'on Windows Ctrl+K opens the palette and Win+K does not',
    (tester) async {
      await boot(tester, TargetPlatform.windows);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('执行'), findsNothing);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('执行'), findsOneWidget);
    },
  );
}
