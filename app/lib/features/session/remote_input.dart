import 'dart:async';

import 'package:flutter/services.dart';

import '../../core/protocol.dart';

/// Rectangle the frame occupies inside a box when drawn with BoxFit.contain.
Rect containedImageRect(Size box, int imageWidth, int imageHeight) {
  if (imageWidth <= 0 || imageHeight <= 0 || box.isEmpty) return Rect.zero;
  final scale = (box.width / imageWidth) < (box.height / imageHeight)
      ? box.width / imageWidth
      : box.height / imageHeight;
  final size = Size(imageWidth * scale, imageHeight * scale);
  return Offset((box.width - size.width) / 2, (box.height - size.height) / 2) &
      size;
}

/// Position inside the frame as fractions 0..1, or null in the letterbox. The
/// host receives fractions, so it never needs to know our window size or its
/// own scaling.
({double x, double y})? fractionInFrame(Offset local, Rect image) {
  if (image.isEmpty || !image.contains(local)) return null;
  return (
    x: ((local.dx - image.left) / image.width).clamp(0.0, 1.0),
    y: ((local.dy - image.top) / image.height).clamp(0.0, 1.0),
  );
}

/// Name the host accepts for [key], or null. Only a-z, 0-9 and the named keys
/// the protocol allows can cross the wire.
String? inputKeyName(LogicalKeyboardKey key) {
  final fixed = <LogicalKeyboardKey, String>{
    LogicalKeyboardKey.enter: 'Enter',
    LogicalKeyboardKey.numpadEnter: 'Enter',
    LogicalKeyboardKey.escape: 'Escape',
    LogicalKeyboardKey.tab: 'Tab',
    LogicalKeyboardKey.backspace: 'Backspace',
    LogicalKeyboardKey.delete: 'Delete',
    LogicalKeyboardKey.space: 'Space',
    LogicalKeyboardKey.arrowUp: 'Up',
    LogicalKeyboardKey.arrowDown: 'Down',
    LogicalKeyboardKey.arrowLeft: 'Left',
    LogicalKeyboardKey.arrowRight: 'Right',
    LogicalKeyboardKey.home: 'Home',
    LogicalKeyboardKey.end: 'End',
    LogicalKeyboardKey.pageUp: 'PageUp',
    LogicalKeyboardKey.pageDown: 'PageDown',
    LogicalKeyboardKey.shiftLeft: 'Shift',
    LogicalKeyboardKey.shiftRight: 'Shift',
    LogicalKeyboardKey.controlLeft: 'Control',
    LogicalKeyboardKey.controlRight: 'Control',
    LogicalKeyboardKey.altLeft: 'Alt',
    LogicalKeyboardKey.altRight: 'Alt',
    LogicalKeyboardKey.metaLeft: 'Meta',
    LogicalKeyboardKey.metaRight: 'Meta',
    LogicalKeyboardKey.f1: 'F1',
    LogicalKeyboardKey.f2: 'F2',
    LogicalKeyboardKey.f3: 'F3',
    LogicalKeyboardKey.f4: 'F4',
    LogicalKeyboardKey.f5: 'F5',
    LogicalKeyboardKey.f6: 'F6',
    LogicalKeyboardKey.f7: 'F7',
    LogicalKeyboardKey.f8: 'F8',
    LogicalKeyboardKey.f9: 'F9',
    LogicalKeyboardKey.f10: 'F10',
    LogicalKeyboardKey.f11: 'F11',
    LogicalKeyboardKey.f12: 'F12',
  };
  final name = fixed[key];
  if (name != null) return name;
  final label = key.keyLabel.toLowerCase();
  if (label.length == 1 && RegExp(r'^[a-z0-9]$').hasMatch(label)) return label;
  return null;
}

/// Wire events for one keyboard event. Keys the protocol knows are sent as key
/// presses (so shortcuts and modifiers behave); anything else that produced a
/// printable character (an IME result, an accented letter) is sent as text.
List<Map<String, Object?>> keyEventToInput(KeyEvent event) {
  final name = inputKeyName(event.logicalKey);
  if (name != null) {
    if (event is KeyRepeatEvent) {
      return [
        {'type': 'key', 'key': name, 'pressed': true},
      ];
    }
    return [
      {'type': 'key', 'key': name, 'pressed': event is KeyDownEvent},
    ];
  }
  final text = event.character;
  if (event is! KeyUpEvent &&
      text != null &&
      text.isNotEmpty &&
      text.runes.length <= 8 &&
      !text.runes.any((r) => r < 0x20 || r == 0x7f)) {
    return [
      {'type': 'text', 'text': text},
    ];
  }
  return const [];
}

/// Serialises input to the host: one request in flight, mouse movement
/// coalesced to the newest position, batches capped at the protocol limit, and
/// release events (key up, button up) never dropped.
class InputPump {
  InputPump({
    required this.send,
    this.onError,
    this.minInterval = const Duration(milliseconds: 16),
    this.backoff = const Duration(milliseconds: 300),
  });

  final Future<CmdResult> Function(List<Map<String, Object?>> events) send;
  final void Function(String message)? onError;
  final Duration minInterval;
  final Duration backoff;

  static const maxBatch = 64;

  final _queue = <Map<String, Object?>>[];
  Map<String, Object?>? _move;
  bool _running = false;
  bool _closed = false;

  int get pending => _queue.length + (_move == null ? 0 : 1);

  void move(double x, double y) {
    if (_closed) return;
    _move = {'type': 'mouse_move', 'x': x, 'y': y};
    _kick();
  }

  void add(Map<String, Object?> event) {
    if (_closed) return;
    // Keep ordering: a click must happen where the pointer was last moved to.
    _flushMove();
    _queue.add(event);
    _kick();
  }

  void _flushMove() {
    final move = _move;
    if (move != null) {
      _queue.add(move);
      _move = null;
    }
  }

  void _kick() {
    if (!_running) unawaited(_drain());
  }

  static bool _isRelease(Map<String, Object?> event) =>
      (event['type'] == 'key' || event['type'] == 'mouse_button') &&
      event['pressed'] == false;

  Future<void> _drain() async {
    _running = true;
    try {
      while (!_closed && pending > 0) {
        _flushMove();
        final batch = _queue.take(maxBatch).toList();
        _queue.removeRange(0, batch.length);
        final result = await send(batch);
        if (!result.ok) {
          onError?.call(result.errorMessage ?? '输入发送失败');
          // Presses and moves are stale after a failure; a release is not, or
          // the host would keep a key held.
          // This also covers releases queued while the failed request was in
          // flight: dropping those would leave the host's key held.
          final keep = [
            ...batch.where(_isRelease),
            ..._queue.where(_isRelease),
          ];
          _queue
            ..clear()
            ..addAll(keep);
          _move = null;
          await Future<void>.delayed(backoff);
        } else {
          await Future<void>.delayed(minInterval);
        }
      }
    } finally {
      _running = false;
    }
  }

  /// Wait until everything queued so far has been sent.
  Future<void> flush() async {
    while (!_closed && (_running || pending > 0)) {
      if (!_running) _kick();
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  /// Stop accepting input. Unsent presses and moves are dropped (they would be
  /// stale); queued releases are still sent.

  Future<void> close() async {
    _closed = true;
    _move = null;
    _queue.retainWhere(_isRelease);
    while (_running) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    if (_queue.isNotEmpty) {
      final rest = _queue.toList();
      _queue.clear();
      await send(rest);
    }
  }
}
