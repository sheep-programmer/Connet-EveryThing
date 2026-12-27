import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

/// Start native work in runAsync, then keep pumping while it completes. An
/// awaited command may first drain an earlier poll started by a widget callback
/// in the fake-async zone, so blocking inside runAsync alone can deadlock.
Future<T> runNativeIo<T>(
  WidgetTester tester,
  Future<T> Function() operation, {
  required String reason,
}) async {
  late T value;
  Object? failure;
  StackTrace? failureStack;
  var completed = false;
  await tester.runAsync(() async {
    unawaited(
      Future<T>.sync(operation).then<void>(
        (result) {
          value = result;
          completed = true;
        },
        onError: (Object error, StackTrace stack) {
          failure = error;
          failureStack = stack;
          completed = true;
        },
      ),
    );
  });
  await pumpNativeIoUntil(tester, () => completed, reason: reason);
  if (failure != null) {
    Error.throwWithStackTrace(failure!, failureStack!);
  }
  return value;
}

/// Pump widget timers/frames while giving real FFI isolates time to complete.
/// Success depends on an observable result, not on the absence of animations.
Future<void> pumpNativeIoUntil(
  WidgetTester tester,
  bool Function() ready, {
  required String reason,
  Duration timeout = const Duration(seconds: 10),
}) async {
  final elapsed = Stopwatch()..start();
  while (true) {
    await tester.pump(const Duration(milliseconds: 20));
    expect(tester.takeException(), isNull, reason: 'While waiting for $reason');
    if (ready()) return;
    if (elapsed.elapsed >= timeout) {
      throw TestFailure('Timed out waiting for $reason after $timeout.');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
  }
}
