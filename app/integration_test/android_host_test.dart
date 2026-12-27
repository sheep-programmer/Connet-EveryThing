// Runs on a real Android device or emulator:
//   flutter test integration_test/android_host_test.dart -d <device> \
//     --dart-define=CET_CORE=local \
//     --dart-define=CET_DATA_DIR=/data/user/0/dev.cet.cet_app/files/cet-ui
//
// It proves what host-side tests cannot: the APK installs, the Rust library
// loads through dart:ffi on Android, and the foreground service starts a real
// iroh endpoint in the service process.
import 'package:cet_app/app/core_dir.dart';
import 'package:cet_app/core/core_open.dart';
import 'package:cet_app/design/widgets/term.dart';
import 'package:cet_app/main.dart' as app;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

Future<void> pumpUntil(
  WidgetTester tester,
  bool Function() done, {
  Duration timeout = const Duration(seconds: 45),
  String reason = 'condition not reached',
}) async {
  final end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    await tester.pump(const Duration(milliseconds: 250));
    if (done()) return;
  }
  fail(
    '$reason\nwidgets: ${find.byType(Widget).evaluate().length}'
    '\nvisible text: ${visibleTexts()}',
  );
}

/// What the user can read right now; makes a failed run diagnosable from the log.
List<String> visibleTexts() => [
  for (final element in find.byType(RichText).evaluate())
    (element.widget as RichText).text.toPlainText(),
];

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'dart:ffi loads libcet_ffi.so and runs a real local runtime on Android',
    (tester) async {
      // Directly, not through the UI: a silent fallback to the Dart fixture must
      // not be able to pass this test.
      await initializeAppDirectories();
      final files = androidApplicationFilesDirectory!;
      final core = await openRustCore(
        mode: 'local',
        tickMs: 1000,
        dataDir: '$files/cet-ffi-check',
      );
      addTearDown(core.dispose);
      expect(core.info.backend, 'rust');
      expect(core.info.isLive, isTrue);
      final snapshot = await core.snapshot();
      expect(snapshot.nodes, hasLength(1));
      final node = snapshot.nodes.single;
      expect(node.online, isTrue);
      // Real measurements from this device, not seeded numbers.
      expect(node.mem, inInclusiveRange(0.0, 100.0));
      // ignore: avoid_print
      print(
        'ANDROID CORE: ${core.info.name} ${core.info.version} node=${node.name} os=${node.os}',
      );
      // T2/T3 and input injection must not be advertised where no driver exists.
      expect(core.info.capabilities.inputInjection, isFalse);
      expect(
        core.info.capabilities.isolationTiers.length,
        lessThanOrEqualTo(2),
      );
    },
  );

  testWidgets('the foreground service starts a real QUIC endpoint on Android', (
    tester,
  ) async {
    app.main();
    await pumpUntil(
      tester,
      () => find.text('设置').evaluate().isNotEmpty,
      reason: 'the app shell never appeared',
    );

    await tester.tap(find.text('设置').first);
    await tester.pump(const Duration(seconds: 1));

    final start = find.byWidgetPredicate(
      (w) => w is TermAction && w.label == '启动宿主',
    );
    await tester.scrollUntilVisible(
      start,
      400,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump(const Duration(milliseconds: 500));

    // Android 13+ will not run a visible foreground service until notifications
    // are allowed, and the app has to ask. Use the app's own request button, then
    // the harness stands in for the user tapping "Allow" in the system dialog.
    // While busy the same button reads "处理中…" and is disabled.
    final startOrBusy = find.byWidgetPredicate(
      (w) => w is TermAction && (w.label == '启动宿主' || w.label == '处理中…'),
    );
    bool startEnabled() {
      final found = startOrBusy.evaluate();
      return found.isNotEmpty &&
          (found.first.widget as TermAction).label == '启动宿主' &&
          (found.first.widget as TermAction).onTap != null;
    }

    final grant = find.byKey(const ValueKey('host-grant-notifications'));
    await pumpUntil(
      tester,
      () => startEnabled() || grant.evaluate().isNotEmpty,
      reason: 'neither a start button nor a way to unblock appeared',
    );
    if (!startEnabled()) {
      // ignore: avoid_print
      print('HOST BLOCKED: asking for notification permission');
      await tester.ensureVisible(grant);
      await tester.tap(grant);
    }
    // A user may take a while with the system dialog; "refresh" is the fallback
    // when the app is not told that it came back to the foreground.
    final refresh = find.byWidgetPredicate(
      (w) => w is TermAction && w.label == '刷新',
    );
    var ticks = 0;
    await pumpUntil(
      tester,
      () {
        if (++ticks % 12 == 0 && refresh.evaluate().isNotEmpty) {
          tester.widget<TermAction>(refresh).onTap?.call();
        }
        return startEnabled();
      },
      timeout: const Duration(seconds: 90),
      reason: 'the host never became startable after requesting permission',
    );
    await tester.tap(
      find.byWidgetPredicate((w) => w is TermAction && w.label == '启动宿主'),
    );

    await pumpUntil(
      tester,
      () =>
          find.text('RUNNING').evaluate().isNotEmpty ||
          find.text('FAILED').evaluate().isNotEmpty ||
          find.text('BLOCKED').evaluate().isNotEmpty,
      reason: 'the host never left the starting state',
    );
    final state = [
      for (final s in ['RUNNING', 'FAILED', 'BLOCKED'])
        if (find.text(s).evaluate().isNotEmpty) s,
    ];
    expect(state, ['RUNNING'], reason: 'host state was $state');

    // A real endpoint id was published by the Rust side (64 hex characters).
    await pumpUntil(
      tester,
      () => find.textContaining('已生成公共地址').evaluate().isNotEmpty,
      reason: 'the QUIC endpoint never published an address',
    );
    final published = find.textContaining(RegExp(r'[0-9a-f]{64}'));
    expect(published, findsWidgets, reason: 'peer id should be shown');

    final stop = find.byWidgetPredicate(
      (w) => w is TermAction && w.label == '停止',
    );
    await tester.tap(stop);
    await pumpUntil(
      tester,
      () => find.text('RUNNING').evaluate().isEmpty,
      reason: 'the host did not stop',
    );
  });
}
