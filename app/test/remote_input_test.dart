import 'dart:async';

import 'package:cet_app/core/protocol.dart';
import 'package:cet_app/features/session/remote_input.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

KeyEvent _down(LogicalKeyboardKey key, {String? character}) => KeyDownEvent(
  physicalKey: PhysicalKeyboardKey.keyA,
  logicalKey: key,
  character: character,
  timeStamp: Duration.zero,
);

KeyEvent _up(LogicalKeyboardKey key) => KeyUpEvent(
  physicalKey: PhysicalKeyboardKey.keyA,
  logicalKey: key,
  timeStamp: Duration.zero,
);

void main() {
  group('coordinates', () {
    test('a wide frame in a tall box is letterboxed top and bottom', () {
      final rect = containedImageRect(const Size(400, 400), 1600, 900);
      expect(rect.left, 0);
      expect(rect.width, 400);
      expect(rect.height, 225);
      expect(rect.top, closeTo(87.5, 0.001));
    });

    test('fractions are relative to the frame, never the window', () {
      final rect = containedImageRect(const Size(400, 400), 1600, 900);
      final centre = fractionInFrame(const Offset(200, 200), rect)!;
      expect(centre.x, closeTo(0.5, 1e-9));
      expect(centre.y, closeTo(0.5, 1e-9));
      final corner = fractionInFrame(
        Offset(rect.right - 0.01, rect.bottom - 0.01),
        rect,
      )!;
      expect(corner.x, closeTo(1.0, 0.01));
      expect(corner.y, closeTo(1.0, 0.01));
    });

    test('the letterbox is not part of the remote screen', () {
      final rect = containedImageRect(const Size(400, 400), 1600, 900);
      expect(fractionInFrame(const Offset(200, 10), rect), isNull);
      expect(fractionInFrame(const Offset(200, 395), rect), isNull);
      expect(fractionInFrame(const Offset(-5, 200), rect), isNull);
    });

    test('an empty frame yields nothing to map', () {
      expect(containedImageRect(const Size(400, 400), 0, 0), Rect.zero);
      expect(fractionInFrame(const Offset(1, 1), Rect.zero), isNull);
    });
  });

  group('key mapping', () {
    test('letters, digits and named keys become protocol names', () {
      expect(inputKeyName(LogicalKeyboardKey.keyA), 'a');
      expect(inputKeyName(LogicalKeyboardKey.digit7), '7');
      expect(inputKeyName(LogicalKeyboardKey.enter), 'Enter');
      expect(inputKeyName(LogicalKeyboardKey.shiftRight), 'Shift');
      expect(inputKeyName(LogicalKeyboardKey.metaLeft), 'Meta');
      expect(inputKeyName(LogicalKeyboardKey.pageDown), 'PageDown');
      expect(inputKeyName(LogicalKeyboardKey.f12), 'F12');
    });

    test('anything outside the protocol is not sent as a key', () {
      expect(inputKeyName(LogicalKeyboardKey.f13), isNull);
      expect(inputKeyName(LogicalKeyboardKey.audioVolumeUp), isNull);
      expect(inputKeyName(LogicalKeyboardKey.printScreen), isNull);
      expect(inputKeyName(LogicalKeyboardKey.semicolon), isNull);
    });

    test('presses and releases carry the right flag', () {
      expect(keyEventToInput(_down(LogicalKeyboardKey.keyA, character: 'a')), [
        {'type': 'key', 'key': 'a', 'pressed': true},
      ]);
      expect(keyEventToInput(_up(LogicalKeyboardKey.keyA)), [
        {'type': 'key', 'key': 'a', 'pressed': false},
      ]);
    });

    test('a printable character without a protocol key is sent as text', () {
      expect(
        keyEventToInput(_down(LogicalKeyboardKey.semicolon, character: ';')),
        [
          {'type': 'text', 'text': ';'},
        ],
      );
      // Releasing such a key sends nothing: text has no release.
      expect(keyEventToInput(_up(LogicalKeyboardKey.semicolon)), isEmpty);
    });

    test('control characters never become text', () {
      expect(
        keyEventToInput(
          _down(LogicalKeyboardKey.printScreen, character: '\x1b'),
        ),
        isEmpty,
      );
      expect(
        keyEventToInput(
          _down(LogicalKeyboardKey.printScreen, character: '\u007f'),
        ),
        isEmpty,
      );
    });
  });

  group('InputPump', () {
    CmdResult ok() => const CmdResult(ok: true, data: {'delivered': 1});

    test('coalesces mouse movement to the newest position', () async {
      final sent = <List<Map<String, Object?>>>[];
      final gate = Completer<void>();
      final pump = InputPump(
        minInterval: Duration.zero,
        send: (events) async {
          sent.add(events);
          if (sent.length == 1) await gate.future;
          return ok();
        },
      );
      pump.move(0.1, 0.1);
      await Future<void>.delayed(Duration.zero);
      for (var i = 2; i <= 50; i++) {
        pump.move(i / 100, 0.5);
      }
      gate.complete();
      await pump.flush();
      await pump.close();
      expect(sent.length, 2, reason: 'one in flight, then one newest position');
      expect(sent.first.single['x'], 0.1);
      expect(sent.last.single['x'], 0.5);
    });

    test('a click is sent after the move that placed the pointer', () async {
      final sent = <Map<String, Object?>>[];
      final pump = InputPump(
        minInterval: Duration.zero,
        send: (events) async {
          sent.addAll(events);
          return ok();
        },
      );
      pump.move(0.25, 0.75);
      pump.add({'type': 'mouse_button', 'button': 'left', 'pressed': true});
      pump.add({'type': 'mouse_button', 'button': 'left', 'pressed': false});
      await pump.flush();
      await pump.close();
      expect(sent.map((e) => e['type']), [
        'mouse_move',
        'mouse_button',
        'mouse_button',
      ]);
      expect(sent.first['x'], 0.25);
      expect(sent[1]['pressed'], true);
      expect(sent[2]['pressed'], false);
    });

    test('batches never exceed the protocol limit', () async {
      final sizes = <int>[];
      final pump = InputPump(
        minInterval: Duration.zero,
        send: (events) async {
          sizes.add(events.length);
          return ok();
        },
      );
      for (var i = 0; i < 150; i++) {
        pump.add({'type': 'scroll', 'dx': 0, 'dy': 1});
      }
      await pump.flush();
      await pump.close();
      expect(
        sizes.every((n) => n <= InputPump.maxBatch),
        isTrue,
        reason: '$sizes',
      );
      expect(sizes.fold<int>(0, (a, b) => a + b), 150);
    });

    test(
      'after a failure stale presses are dropped but releases are kept',
      () async {
        var calls = 0;
        final sent = <List<Map<String, Object?>>>[];
        final errors = <String>[];
        final pump = InputPump(
          minInterval: Duration.zero,
          backoff: Duration.zero,
          onError: errors.add,
          send: (events) async {
            calls++;
            sent.add(events);
            return calls == 1
                ? CmdResult.error(
                    'rate_limited',
                    'too many input events per second',
                  )
                : ok();
          },
        );
        pump.add({'type': 'key', 'key': 'a', 'pressed': true});
        pump.add({'type': 'key', 'key': 'a', 'pressed': false});
        await pump.close();
        expect(errors, ['too many input events per second']);
        // The failed batch is retried with only its release, so a key can't stick.
        expect(sent.last, [
          {'type': 'key', 'key': 'a', 'pressed': false},
        ]);
      },
    );

    test('close sends queued releases and then refuses new input', () async {
      final sent = <Map<String, Object?>>[];
      final pump = InputPump(
        minInterval: Duration.zero,
        send: (events) async {
          sent.addAll(events);
          return ok();
        },
      );
      await pump.close();
      pump.add({'type': 'key', 'key': 'a', 'pressed': true});
      pump.move(0.5, 0.5);
      expect(pump.pending, 0);
      await pump.close();
      expect(sent, isEmpty);
    });
  });
}
