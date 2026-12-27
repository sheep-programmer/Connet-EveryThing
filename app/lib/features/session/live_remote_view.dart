import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/live_operations.dart';
import '../../core/protocol.dart';
import '../../design/tokens.dart';
import '../../design/widgets/press_feedback.dart';
import '../../design/widgets/term.dart';
import 'remote_input.dart';
import 'remote_audio.dart';
import 'stream_quality.dart';

Uint8List _decodeFrame(String encoded) => base64Decode(encoded);

class LiveRemoteView extends StatefulWidget {
  const LiveRemoteView({
    super.key,
    required this.nodeId,
    required this.operations,
    this.androidTarget = false,
    this.onConnectionChanged,
  });

  final String nodeId;
  final LiveOperations operations;
  final bool androidTarget;
  final ValueChanged<bool>? onConnectionChanged;

  @override
  State<LiveRemoteView> createState() => _LiveRemoteViewState();
}

class _LiveRemoteViewState extends State<LiveRemoteView>
    with WidgetsBindingObserver {
  final _knownSessions = <String>{};
  bool _appActive = true;
  Timer? _timer;
  var _quality = FramePacing();
  int? _display;
  List<int> _displays = [];
  int _nextTick = 0;
  String? _sessionId;
  String? _approvalId;
  String? _error;
  String _status = '未连接';
  String _driver = '';
  List<Map<String, dynamic>> _sessions = const [];
  Uint8List? _frame;
  int _width = 0;
  int _height = 0;

  /// 当前原生播放状态与实际 PCM 峰值；静音和采集错误分别显示。
  String? _audioNote;
  bool _audioBusy = false;
  bool _audioPlaying = false;
  int _audioGeneration = 0;
  final _audioPlayer = RemoteAudioPlayer();
  int _sequence = 0;
  bool _busy = false;
  ({Object owner, int generation})? _pollingRequest;
  ({Object owner, int generation})? _listingRequest;
  bool _closed = false;
  int _generation = 0;
  bool _paused = false;
  double _zoom = 1;
  final _transform = TransformationController();

  bool _current(int generation, [String? session]) =>
      mounted &&
      !_closed &&
      generation == _generation &&
      (session == null || session == _sessionId);

  void _connectionChanged(bool connected) {
    final generation = _generation;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_current(generation)) widget.onConnectionChanged?.call(connected);
    });
  }

  // Controlling is a separate, host-approved step from watching.
  final _focus = FocusNode(debugLabel: 'remote-input');
  final _heldKeys = <String>{};
  final _heldButtons = <int, String>{};
  InputPump? _pump;
  bool _inputEnabled = false;
  String? _inputApprovalId;
  bool _controlling = false;

  /// 手机端触控板：单指相对移动虚拟指针，轻点左键，双指轻点右键，双指滑动滚动，
  /// 长按后拖动等于按住左键拖拽。桌面端始终用绝对指针映射。
  bool _touchpad = true;
  Offset _cursor = const Offset(0.5, 0.5);
  final _pointers = <int, Offset>{};
  Offset? _pressStart;
  bool _pressMoved = false;
  bool _dragHeld = false;
  Timer? _longPress;
  bool _hadMulti = false;
  Offset? _twoFingerLast;
  bool _twoFingerScrolled = false;

  /// 手机端的功能键栏与当前按住的修饰键（Control/Alt/Shift/Meta）。
  bool _extraKeysOpen = false;
  final _modifiers = <String>{};

  /// 手机端可把底部工具条收成一行，给画面让出高度。
  bool _toolbarCollapsed = false;

  bool get _touchpadActive =>
      _controlling && _touchpad && !context.metrics.isDesktop;

  /// 页面被其它路由覆盖或应用进入后台时停止抓帧，不能后台空转。
  bool get _visible {
    if (!mounted || !_appActive) return false;
    return ModalRoute.of(context)?.isCurrent ?? true;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refreshSessions());
    _timer = Timer.periodic(const Duration(milliseconds: 200), (timer) {
      if (!_visible) return;
      if (_sessionId != null) {
        if (!_paused && timer.tick >= _nextTick && _pollingRequest == null) {
          _nextTick = timer.tick + _quality.ticks;
          unawaited(_capture());
        }
        if (timer.tick % 3 == 0) unawaited(_refreshSessions());
      } else if (_approvalId != null && timer.tick % 3 == 0) {
        unawaited(_refreshSessions());
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active =
        state != AppLifecycleState.hidden &&
        state != AppLifecycleState.paused &&
        state != AppLifecycleState.detached;
    if (active == _appActive) return;
    _appActive = active;
    if (!active) {
      unawaited(_stopControl());
      if (mounted) setState(_stopAudio);
      return;
    }
    if (!_visible) return;
    unawaited(_refreshSessions());
    if (_sessionId != null && !_paused) unawaited(_capture());
  }

  @override
  void didUpdateWidget(covariant LiveRemoteView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.nodeId != widget.nodeId ||
        oldWidget.operations != widget.operations) {
      _retire(oldWidget.operations, oldWidget.nodeId);
      unawaited(_refreshSessions());
    }
  }

  void _retire(LiveOperations operations, String nodeId) {
    final session = _sessionId;
    _generation++;
    _stopAudio();
    _audioNote = null;
    _releaseHeld();
    unawaited(_pump?.close());
    _pump = null;
    _sessionId = _approvalId = _inputApprovalId = null;
    _frame = null;
    _knownSessions.clear();
    _sessions = const [];
    _busy = _inputEnabled = _controlling = false;
    _listingRequest = _pollingRequest = null;
    _paused = false;
    _status = '未连接';
    _error = null;
    _connectionChanged(false);
    if (session != null) {
      unawaited(
        operations
            .execute({
              'type': 'remote_view_close',
              '_node_id': nodeId,
              'request': {'session_id': session},
            })
            .then<void>((_) {}, onError: (Object _) {}),
      );
    }
  }

  @override
  void dispose() {
    _closed = true;
    _longPress?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _stopAudio();
    _timer?.cancel();
    _frame = null;
    _releaseHeld();
    unawaited(_pump?.close());
    _focus.dispose();
    _transform.dispose();
    final session = _sessionId;
    if (session != null) {
      unawaited(
        widget.operations
            .execute({
              'type': 'remote_view_close',
              '_node_id': widget.nodeId,
              'request': {'session_id': session},
            })
            .then<void>((_) {}, onError: (Object _) {}),
      );
    }
    super.dispose();
  }

  Map<String, Object?> _routed(Map<String, Object?> value) => {
    '_node_id': widget.nodeId,
    ...value,
  };

  void _showError(CmdResult result, [String? fallback]) {
    if (!mounted) return;
    setState(() {
      _error = result.errorMessage ?? fallback ?? '操作失败';
      _busy = false;
    });
  }

  Future<void> _open() async {
    if (_busy || _sessionId != null || _approvalId != null) return;
    final generation = ++_generation;
    final operations = widget.operations;
    final nodeId = widget.nodeId;
    setState(() {
      _busy = true;
      _error = null;
      _status = '正在请求屏幕查看授权';
    });
    try {
      final result = await operations.execute({
        '_node_id': nodeId,
        'type': 'remote_view_open',
      });
      if (!_current(generation)) {
        final data = result.data;
        final session = data is Map ? data['session_id'] : null;
        if (session is String) {
          unawaited(
            operations
                .execute({
                  '_node_id': nodeId,
                  'type': 'remote_view_close',
                  'request': {'session_id': session},
                })
                .then<void>((_) {}, onError: (Object _) {}),
          );
        }
        return;
      }
      if (!result.ok) {
        _showError(result);
        return;
      }
      final data = result.data;
      final session = data is Map ? data['session_id'] : null;
      final approval = data is Map ? data['approval_id'] : null;
      setState(() {
        _busy = false;
        if (session is String) {
          _attach(session, data is Map ? '${data['driver'] ?? ''}' : '');
        } else if (approval is String) {
          _approvalId = approval;
          _status = '等待宿主批准屏幕查看';
        } else {
          _error = '核心没有返回查看会话或审批标识';
          _status = '未连接';
        }
      });
    } catch (error) {
      if (_current(generation)) {
        setState(() {
          _busy = false;
          _status = '连接失败';
          _error = '$error';
        });
      }
    }
  }

  Future<void> _refreshSessions() async {
    if (_closed || _listingRequest?.generation == _generation) return;
    final generation = _generation;
    final request = (owner: Object(), generation: generation);
    _listingRequest = request;
    try {
      final result = await widget.operations.query(
        _routed({'type': 'remote_view_list'}),
      );
      if (!_current(generation) ||
          !identical(_listingRequest?.owner, request.owner)) {
        return;
      }
      if (!result.ok) {
        if (_approvalId != null) _showError(result);
        return;
      }
      final data = result.data;
      final raw = data is Map ? data['sessions'] : null;
      final sessions = <Map<String, dynamic>>[
        if (raw is List)
          for (final item in raw)
            if (item is Map) item.cast<String, dynamic>(),
      ];
      final current = sessions
          .map((session) => session['session_id'])
          .whereType<String>()
          .toSet();
      String? attach;
      if (_approvalId != null) {
        final matched = sessions.where((s) => s['approval_id'] == _approvalId);
        if (matched.isNotEmpty) {
          attach = matched.first['session_id'] as String?;
        } else if (!sessions.any((s) => s.containsKey('approval_id'))) {
          // Compatibility with older peers: never guess among concurrent views.
          final fresh = current.difference(_knownSessions);
          if (fresh.length == 1) attach = fresh.single;
        }
      }
      setState(() {
        _sessions = sessions;
        final pending = data is Map ? data['pending_approvals'] : null;
        if (pending is List) {
          if (_approvalId != null &&
              attach == null &&
              !pending.contains(_approvalId)) {
            _approvalId = null;
            _status = '屏幕查看未获批准或已过期';
            _error = '请重新请求，并在目标设备上确认。';
          }
          if (_inputApprovalId != null && !pending.contains(_inputApprovalId)) {
            final granted = sessions.any(
              (s) =>
                  s['session_id'] == _sessionId &&
                  s['input_enabled'] == true &&
                  (!s.containsKey('input_approval_id') ||
                      s['input_approval_id'] == _inputApprovalId),
            );
            if (!granted) {
              _inputApprovalId = null;
              _error = '控制请求未获批准或已过期，可重新请求。';
            }
          }
        }
        if (_sessionId != null && !current.contains(_sessionId)) {
          _releaseHeld();
          unawaited(_pump?.close());
          _pump = null;
          _sessionId = null;
          _frame = null;
          _inputEnabled = _controlling = false;
          _inputApprovalId = null;
          _busy = false;
          _status = '会话已结束';
          _stopAudio();
          _connectionChanged(false);
        }
        final active = sessions.where((s) => s['session_id'] == _sessionId);
        if (_inputEnabled &&
            active.isNotEmpty &&
            active.first['input_enabled'] != true) {
          unawaited(_stopControl());
          _inputEnabled = false;
        }
        if (_inputApprovalId != null) {
          final mine = sessions.where((s) => s['session_id'] == _sessionId);
          if (mine.isNotEmpty &&
              mine.first['input_enabled'] == true &&
              (!mine.first.containsKey('input_approval_id') ||
                  mine.first['input_approval_id'] == _inputApprovalId)) {
            _inputEnabled = true;
            _inputApprovalId = null;
            _status = '已获准控制';
          }
        }
        _knownSessions
          ..clear()
          ..addAll(current);
        if (attach != null) {
          final selected = sessions.firstWhere(
            (session) => session['session_id'] == attach,
          );
          _attach(attach, '${selected['driver'] ?? ''}');
        }
      });
    } catch (error) {
      if (_current(generation) &&
          identical(_listingRequest?.owner, request.owner)) {
        setState(() => _error = '读取会话失败：$error');
      }
    } finally {
      if (identical(_listingRequest?.owner, request.owner)) {
        _listingRequest = null;
      }
    }
  }

  void _attach(String session, String driver) {
    _generation++;
    _releaseHeld();
    unawaited(_pump?.close());
    _pump = null;
    _stopAudio();
    _audioNote = null;
    _busy = false;
    _sessionId = session;
    _display = null;
    _displays = [];
    _quality = FramePacing();
    _nextTick = 0;
    _approvalId = null;
    _inputEnabled = false;
    _inputApprovalId = null;
    _controlling = false;
    _status = '已连接 · 只读画面';
    _driver = driver;
    _error = null;
    _frame = null;
    _sequence = 0;
    _paused = false;
    _zoom = 1;
    _transform.value = Matrix4.identity();
    _connectionChanged(true);
  }

  void _stopAudio() {
    if (_audioPlaying || _audioBusy) _audioNote = '声音已停止';
    _audioGeneration++;
    _audioPlaying = _audioBusy = false;
    unawaited(_audioPlayer.stop().catchError((Object _) {}));
  }

  Future<void> _captureAudio() async {
    if (_audioPlaying) {
      setState(_stopAudio);
      return;
    }
    final session = _sessionId;
    if (session == null) return;
    final operations = widget.operations;
    final nodeId = widget.nodeId;
    final generation = _generation;
    final audioGeneration = ++_audioGeneration;
    bool current() =>
        _current(generation, session) &&
        audioGeneration == _audioGeneration &&
        _audioPlaying;
    setState(() {
      _audioPlaying = true;
      _audioBusy = true;
      _audioNote = '正在采集远端声音…';
    });
    try {
      Future<CmdResult> requestClip() async {
        try {
          return await operations.query({
            '_node_id': nodeId,
            'type': 'remote_view_audio',
            'request': {'session_id': session, 'seconds': 1},
          });
        } catch (error) {
          return CmdResult.error('transport', '声音采集失败：$error');
        }
      }

      var next = requestClip();
      while (current()) {
        if (!_visible) {
          setState(_stopAudio);
          return;
        }
        final result = await next;
        if (!current()) return;
        if (!result.ok) throw StateError(result.errorMessage ?? '声音采集失败');
        if (result.data is! Map) throw const FormatException('核心没有返回音频数据');
        final pcm = RemotePcm.parse(result.data as Map);
        setState(() {
          _audioBusy = false;
          _audioNote = pcm.peak == 0
              ? '当前没有可共享的声音 · 峰值 0'
              : '正在播放 · ${pcm.sampleRate} Hz · ${pcm.channels} 声道 · 峰值 ${pcm.peak}';
        });
        final playing = _audioPlayer.play(pcm);
        // At most one prefetched clip. Playback and the next bounded capture
        // overlap, so receiving sound does not deliberately discard every other second.
        next = requestClip();
        await playing;
      }
    } catch (error) {
      if (current()) {
        setState(() {
          _stopAudio();
          _audioNote = '声音不可用：$error';
        });
      }
    }
  }

  Future<void> _capture() async {
    final session = _sessionId;
    final generation = _generation;
    if (_closed ||
        !_visible ||
        _pollingRequest?.generation == generation ||
        session == null) {
      return;
    }
    final request = (owner: Object(), generation: generation);
    _pollingRequest = request;
    final screen = _display;
    final elapsed = Stopwatch()..start();
    try {
      final result = await widget.operations.query(
        _routed({
          'type': 'remote_view_frame',
          'request': {
            'session_id': session,
            'max_bytes': _quality.budget,
            'display_id': ?screen,
          },
        }),
      );
      if (!_current(generation, session) ||
          !identical(_pollingRequest?.owner, request.owner)) {
        return;
      }
      if (!result.ok) {
        _quality.missed();
        final code = result.errorCode;
        if (code == 'forbidden' ||
            code == 'unauthorized' ||
            code == 'recalled') {
          setState(() {
            _releaseHeld();
            unawaited(_pump?.close());
            _pump = null;
            _inputEnabled = _controlling = false;
            _busy = false;
            _inputApprovalId = null;
            _sessionId = null;
            _frame = null;
            _stopAudio();
            _connectionChanged(false);
            _status = '查看会话已断开';
            _error = result.errorMessage;
          });
        } else if (_error == null) {
          setState(() => _error = result.errorMessage ?? '采集屏幕帧失败');
        }
        return;
      }
      final data = result.data;
      if (data is! Map || screen != _display || _paused) return;
      if (screen != null && data['display_id'] != screen) {
        setState(() => _error = '宿主没有返回选中的屏幕');
        return;
      }
      final displays = data['additional_displays'];
      if (displays is List) {
        _displays = displays
            .whereType<int>()
            .where((e) => e > 0)
            .take(32)
            .toList();
      }
      _quality.record(
        elapsed.elapsedMilliseconds,
        (data['image_base64'] as String?)?.length == null
            ? 0
            : (data['image_base64'] as String).length * 3 ~/ 4,
      );
      final sequence = (data['sequence'] as num?)?.toInt();
      // 画面没有新的帧时不必重新解码整张 PNG，只清理上一次错误。
      if (sequence != null && sequence == _sequence && _frame != null) {
        if (_error == null) return;
        setState(() => _error = null);
        return;
      }
      final encoded = data['image_base64'];
      if (encoded is! String) return;
      final Uint8List bytes;
      try {
        bytes = encoded.length < 64 * 1024
            ? base64Decode(encoded)
            : await compute(_decodeFrame, encoded);
      } on FormatException {
        if (_current(generation, session)) {
          setState(() => _error = '核心返回了无效的图片编码');
        }
        return;
      }
      if (!_current(generation, session) ||
          !identical(_pollingRequest?.owner, request.owner)) {
        return;
      }
      if (_display != screen || _paused) return;
      setState(() {
        _frame = bytes;
        _width = (data['width'] as num?)?.toInt() ?? 0;
        _height = (data['height'] as num?)?.toInt() ?? 0;
        _sequence = sequence ?? _sequence + 1;
        _driver = '${data['driver'] ?? _driver}';
        _status = screen != null
            ? '副屏 · 只读'
            : _controlling
            ? '实时帧 · 正在控制'
            : (_inputEnabled ? '实时帧 · 已获准控制' : '实时帧 · 只读');
        _error = null;
      });
    } catch (error) {
      if (_current(generation, session)) {
        _quality.missed();
        setState(() => _error = '获取画面失败：$error');
      }
    } finally {
      if (identical(_pollingRequest?.owner, request.owner)) {
        _pollingRequest = null;
      }
    }
  }

  Future<void> _requestInput() async {
    if (_display != null) return;
    final session = _sessionId;
    if (session == null) return;
    final operations = widget.operations;
    final nodeId = widget.nodeId;
    final generation = _generation;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await operations.execute({
        '_node_id': nodeId,
        'type': 'remote_input_enable',
        'request': {'session_id': session},
      });
      if (!_current(generation, session)) return;
      if (!result.ok) {
        _showError(result);
        return;
      }
      final data = result.data;
      setState(() {
        _busy = false;
        if (data is Map && data['input_enabled'] == true) {
          _inputEnabled = true;
          _status = '已获准控制';
        } else if (data is Map && data['approval_id'] is String) {
          _inputApprovalId = data['approval_id'] as String;
          _status = '等待宿主批准控制';
        } else {
          _error = '核心没有返回控制授权或审批标识';
        }
      });
    } catch (error) {
      if (_current(generation, session)) {
        setState(() {
          _busy = false;
          _error = '请求控制失败：$error';
        });
      }
    }
  }

  void _startControl() {
    if (_display != null) return;
    final session = _sessionId;
    if (session == null || !_inputEnabled || _controlling) return;
    final operations = widget.operations;
    final nodeId = widget.nodeId;
    final generation = _generation;
    _pump = InputPump(
      send: (events) => operations.execute({
        '_node_id': nodeId,
        'type': 'remote_input',
        'request': {'session_id': session, 'events': events},
      }),
      onError: (message) {
        if (_current(generation, session)) setState(() => _error = message);
      },
    );
    setState(() {
      _controlling = true;
      _error = null;
    });
    _focus.requestFocus();
  }

  /// Lift anything still held so the host never keeps a key or button down.
  void _releaseHeld() {
    final pump = _pump;
    if (pump == null) return;
    for (final key in _heldKeys) {
      pump.add({'type': 'key', 'key': key, 'pressed': false});
    }
    _heldKeys.clear();
    for (final button in _heldButtons.values) {
      pump.add({'type': 'mouse_button', 'button': button, 'pressed': false});
    }
    _heldButtons.clear();
  }

  Future<void> _stopControl() async {
    _releaseHeld();
    final pump = _pump;
    _pump = null;
    _modifiers.clear();
    if (mounted) {
      setState(() {
        _controlling = false;
        _extraKeysOpen = false;
      });
    }
    await pump?.close();
  }

  /// 发送一个具名按键；当前按住的修饰键会包在这一个键前后，不影响其它键。
  void _sendKeyName(String name) {
    final pump = _pump;
    if (pump == null) return;
    final mods = _modifiers.toList();
    for (final m in mods) {
      pump.add({'type': 'key', 'key': m, 'pressed': true});
      _heldKeys.add(m);
    }
    pump.add({'type': 'key', 'key': name, 'pressed': true});
    pump.add({'type': 'key', 'key': name, 'pressed': false});
    for (final m in mods.reversed) {
      pump.add({'type': 'key', 'key': m, 'pressed': false});
      _heldKeys.remove(m);
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    final pump = _pump;
    if (!_controlling || pump == null) return KeyEventResult.ignored;
    final events = keyEventToInput(event);
    if (events.isEmpty) return KeyEventResult.ignored;
    for (final input in events) {
      if (input['type'] == 'key') {
        final key = input['key'] as String;
        if (input['pressed'] == true) {
          _heldKeys.add(key);
        } else {
          _heldKeys.remove(key);
        }
      }
      pump.add(input);
    }
    return KeyEventResult.handled;
  }

  void _pointerMoved(PointerEvent event, Rect frame) {
    final at = fractionInFrame(event.localPosition, frame);
    if (!_controlling || at == null) return;
    _pump?.move(at.x, at.y);
  }

  void _pointerButton(PointerEvent event, Rect frame, bool pressed) {
    final pump = _pump;
    if (!_controlling || pump == null) return;
    final String button;
    if (pressed) {
      _focus.requestFocus();
      final at = fractionInFrame(event.localPosition, frame);
      if (at == null) return;
      pump.move(at.x, at.y);
      button = (event.buttons & kSecondaryButton) != 0
          ? 'right'
          : (event.buttons & kMiddleMouseButton) != 0
          ? 'middle'
          : 'left';
      _heldButtons[event.pointer] = button;
    } else {
      final held = _heldButtons.remove(event.pointer);
      if (held == null) return;
      button = held;
    }
    pump.add({'type': 'mouse_button', 'button': button, 'pressed': pressed});
  }

  void _pointerScrolled(PointerScrollEvent event) {
    if (!_controlling) return;
    int notches(double delta) {
      if (delta == 0) return 0;
      final n = (delta.abs() / 100).round().clamp(1, 20);
      return delta < 0 ? -n : n;
    }

    final dx = notches(event.scrollDelta.dx);
    final dy = notches(event.scrollDelta.dy);
    if (dx == 0 && dy == 0) return;
    _pump?.add({'type': 'scroll', 'dx': dx, 'dy': dy});
  }

  // ---------------------------------------------------------------- 触控板

  Offset _cursorPoint(Rect frame) => Offset(
    frame.left + _cursor.dx * frame.width,
    frame.top + _cursor.dy * frame.height,
  );

  void _moveCursorBy(Offset delta, Rect frame) {
    if (frame.width <= 0 || frame.height <= 0) return;
    final next = Offset(
      (_cursor.dx + delta.dx / frame.width).clamp(0.0, 1.0),
      (_cursor.dy + delta.dy / frame.height).clamp(0.0, 1.0),
    );
    if (next == _cursor) return;
    setState(() => _cursor = next);
    _pump?.move(next.dx, next.dy);
  }

  void _padClick(String button) {
    final pump = _pump;
    if (pump == null) return;
    pump.move(_cursor.dx, _cursor.dy);
    pump.add({'type': 'mouse_button', 'button': button, 'pressed': true});
    pump.add({'type': 'mouse_button', 'button': button, 'pressed': false});
  }

  void _padScroll(Offset delta) {
    int notches(double d) {
      if (d == 0) return 0;
      final n = (d.abs() / 20).round().clamp(1, 12);
      return d < 0 ? -n : n;
    }

    final dx = notches(delta.dx);
    final dy = notches(delta.dy);
    if (dx == 0 && dy == 0) return;
    _pump?.add({'type': 'scroll', 'dx': dx, 'dy': dy});
  }

  Offset _pointerAverage() {
    var sum = Offset.zero;
    for (final p in _pointers.values) {
      sum += p;
    }
    return sum / _pointers.length.toDouble();
  }

  void _padDown(PointerDownEvent event, Rect frame) {
    if (!_touchpadActive) return;
    _pointers[event.pointer] = event.localPosition;
    if (_pointers.length == 1) {
      _pressStart = event.localPosition;
      _pressMoved = false;
      _dragHeld = false;
      _longPress?.cancel();
      _longPress = Timer(const Duration(milliseconds: 450), () {
        if (!_touchpadActive || _pointers.length != 1 || _pressMoved) return;
        _dragHeld = true;
        _pump?.add({'type': 'mouse_button', 'button': 'left', 'pressed': true});
      });
    } else if (_pointers.length == 2) {
      _longPress?.cancel();
      _hadMulti = true;
      _twoFingerLast = _pointerAverage();
      _twoFingerScrolled = false;
    }
  }

  void _padMove(PointerMoveEvent event, Rect frame) {
    if (!_touchpadActive) return;
    final previous = _pointers[event.pointer];
    if (previous == null) return;
    _pointers[event.pointer] = event.localPosition;
    if (_pointers.length == 1 && !_hadMulti) {
      if (!_pressMoved &&
          _pressStart != null &&
          (event.localPosition - _pressStart!).distance > 6) {
        _pressMoved = true;
        _longPress?.cancel();
      }
      _moveCursorBy(event.localPosition - previous, frame);
    } else if (_pointers.length >= 2) {
      final average = _pointerAverage();
      final last = _twoFingerLast ?? average;
      _twoFingerLast = average;
      final delta = average - last;
      if (delta.distance > 2) _twoFingerScrolled = true;
      _padScroll(-delta);
    }
  }

  void _padUp(PointerUpEvent event) {
    if (!_pointers.containsKey(event.pointer)) return;
    _pointers.remove(event.pointer);
    if (_pointers.isEmpty) {
      _longPress?.cancel();
      if (_hadMulti) {
        if (!_twoFingerScrolled) _padClick('right');
        _hadMulti = false;
        _twoFingerLast = null;
        _twoFingerScrolled = false;
      } else if (_dragHeld) {
        _dragHeld = false;
        _pump?.add({
          'type': 'mouse_button',
          'button': 'left',
          'pressed': false,
        });
      } else if (!_pressMoved) {
        _padClick('left');
      }
      _pressStart = null;
      _pressMoved = false;
    } else if (_pointers.length >= 2) {
      _twoFingerLast = _pointerAverage();
    }
  }

  void _padCancel(PointerCancelEvent event) {
    _pointers.remove(event.pointer);
    _longPress?.cancel();
    if (_dragHeld) {
      _dragHeld = false;
      _pump?.add({'type': 'mouse_button', 'button': 'left', 'pressed': false});
    }
    if (_pointers.isEmpty) {
      _hadMulti = false;
      _pressStart = null;
      _pressMoved = false;
      _twoFingerLast = null;
      _twoFingerScrolled = false;
    }
  }

  Future<void> _close() async {
    final session = _sessionId;
    if (session == null || _busy) return;
    final operations = widget.operations;
    final nodeId = widget.nodeId;
    final generation = ++_generation;
    setState(() => _busy = true);
    _stopAudio();
    await _stopControl();
    if (!_current(generation, session)) return;
    try {
      final result = await operations.execute({
        '_node_id': nodeId,
        'type': 'remote_view_close',
        'request': {'session_id': session},
      });
      if (!_current(generation, session)) return;
      if (!result.ok) {
        _showError(result);
        return;
      }
      setState(() {
        _sessionId = null;
        _busy = false;
        _frame = null;
        _sessions = const [];
        _knownSessions.clear();
        _inputEnabled = false;
        _status = '已断开';
        _connectionChanged(false);
        _pollingRequest = _listingRequest = null;
      });
      await _refreshSessions();
    } catch (error) {
      if (_current(generation, session)) {
        setState(() {
          _busy = false;
          _error = '关闭会话失败，请重试：$error';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF0A0A09),
        border: Border.all(color: c.borderSubtle),
      ),
      child: _sessionId != null
          ? _viewer()
          : _approvalId != null
          ? _approvalView()
          : _openView(),
    );
  }

  Widget _openView() {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.all(20),
          children: [
            Align(
              alignment: Alignment.centerLeft,
              child: Container(
                width: 52,
                height: 52,
                margin: const EdgeInsets.only(bottom: 20),
                decoration: BoxDecoration(
                  color: context.cet.brand.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: context.cet.brand.withValues(alpha: 0.24),
                  ),
                ),
                child: Icon(
                  Icons.devices_rounded,
                  color: context.cet.brand,
                  size: 26,
                ),
              ),
            ),
            Text('进入远程工作区', style: context.text.headlineSmall),
            const SizedBox(height: 8),
            Text(
              '查看屏幕、操作设备、收听远端声音。连接后，常用工具会集中显示在画面下方。',
              style: context.text.bodyMedium?.copyWith(
                color: context.cet.textSecondary,
                height: 1.6,
              ),
            ),
            Container(
              margin: const EdgeInsets.symmetric(vertical: 20),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: context.cet.surfaceRaised,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: context.cet.borderSubtle),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.verified_user_rounded,
                    size: 18,
                    color: context.cet.brand,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      '先请求查看，再按需申请控制。每次授权由目标设备所有者确认。',
                      style: context.text.bodySmall?.copyWith(height: 1.5),
                    ),
                  ),
                ],
              ),
            ),
            TermAction(
              _busy ? '正在请求…' : '请求查看屏幕',
              key: const ValueKey('remote-view-open'),
              tone: ActionTone.primary,
              onTap: _busy ? null : _open,
            ),
            if (_sessions.isNotEmpty) ...[
              const SizedBox(height: 18),
              Text('可恢复的自有查看会话', style: context.text.labelLarge),
              for (final session in _sessions)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text('查看 ${session['session_id']}'),
                  subtitle: Text(
                    '${session['driver'] ?? ''} · 帧 ${session['sequence'] ?? 0}',
                  ),
                  trailing: TermAction(
                    '接入',
                    onTap: _busy
                        ? null
                        : () => setState(() {
                            _attach(
                              session['session_id'] as String,
                              '${session['driver'] ?? ''}',
                            );
                          }),
                  ),
                ),
            ],
            if (_error != null) _errorView(),
          ],
        ),
      ),
    );
  }

  Widget _approvalView() {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('等待屏幕查看授权', style: context.text.headlineSmall),
            const SizedBox(height: 10),
            SelectableText('审批 ID：$_approvalId'),
            const SizedBox(height: 8),
            const Text('宿主批准后，画面会自动出现在这里。批准只对本次查看会话有效。'),
            const SizedBox(height: 12),
            TermAction('取消等待', onTap: () => setState(() => _approvalId = null)),
            if (_error != null) _errorView(),
          ],
        ),
      ),
    );
  }

  Widget _viewer() {
    final c = context.cet;
    Widget tool(
      IconData icon,
      String label,
      VoidCallback? onTap, {
      bool selected = false,
      Key? key,
    }) => IconButton(
      key: key,
      tooltip: label,
      onPressed: onTap,
      isSelected: selected,
      style: IconButton.styleFrom(
        foregroundColor: selected ? c.brand : c.textSecondary,
        backgroundColor: selected ? c.brand.withValues(alpha: 0.14) : null,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
      icon: Icon(icon, size: 20),
    );
    final tools = <Widget>[
      tool(
        _paused ? Icons.play_arrow_rounded : Icons.pause_rounded,
        _paused ? '恢复画面' : '暂停画面',
        () {
          setState(() => _paused = !_paused);
          if (_paused) {
            _stopAudio();
            unawaited(_stopControl());
          } else {
            unawaited(_capture());
          }
        },
        selected: _paused,
      ),
      tool(Icons.fit_screen_rounded, '适应窗口', () {
        _transform.value = Matrix4.identity();
        setState(() => _zoom = 1);
      }),
      tool(Icons.zoom_in_rounded, '放大画面', () {
        _zoom = _zoom >= 3 ? 1 : _zoom + 0.5;
        _transform.value = Matrix4.diagonal3Values(_zoom, _zoom, 1);
        setState(() {});
      }),
      tool(
        Icons.screenshot_monitor_rounded,
        '保存截图',
        _frame == null ? null : _saveScreenshot,
      ),
      tool(
        Icons.tune_rounded,
        '屏幕与画质',
        _streamOptions,
        key: const ValueKey('remote-quality'),
      ),
      ..._controlActions(),
      if (!context.metrics.isDesktop &&
          (widget.operations.accessFor(widget.nodeId).allows('input') &&
              widget.operations.capabilitiesFor(widget.nodeId).inputInjection))
        tool(
          _touchpad ? Icons.mouse_rounded : Icons.touch_app_rounded,
          _touchpad ? '触控板模式（点按切到直接触控）' : '直接触控模式（点按切到触控板）',
          () => setState(() {
            _touchpad = !_touchpad;
            _pointers.clear();
            _pressStart = null;
            _pressMoved = false;
            _dragHeld = false;
            _longPress?.cancel();
            _hadMulti = false;
          }),
          selected: _touchpad,
          key: const ValueKey('remote-input-mode'),
        ),
      if (_controlling && !context.metrics.isDesktop)
        tool(
          Icons.keyboard_rounded,
          _extraKeysOpen ? '收起功能键' : '展开功能键',
          () => setState(() => _extraKeysOpen = !_extraKeysOpen),
          selected: _extraKeysOpen,
          key: const ValueKey('remote-function-keys-toggle'),
        ),
      if (_controlling && widget.androidTarget) ...[
        tool(
          Icons.arrow_back_rounded,
          '安卓返回',
          () => _navigation('AndroidBack'),
        ),
        tool(Icons.home_rounded, '安卓主屏幕', () => _navigation('AndroidHome')),
        tool(
          Icons.crop_square_rounded,
          '安卓最近任务',
          () => _navigation('AndroidRecents'),
        ),
      ],
      if (_controlling) tool(Icons.keyboard_alt_rounded, '发送文字', _sendText),
      tool(
        _audioPlaying
            ? Icons.volume_off_rounded
            : _audioBusy
            ? Icons.hourglass_top_rounded
            : Icons.volume_up_rounded,
        _audioPlaying ? '停止声音' : '播放远端声音',
        _busy ? null : _captureAudio,
        key: const ValueKey('remote-view-audio'),
      ),
      TermAction('关闭画面', onTap: _busy ? null : _close),
    ];

    final keyboard = MediaQuery.of(context).viewInsets.bottom;
    final mediaSize = MediaQuery.sizeOf(context);
    final landscape =
        !context.metrics.isDesktop &&
        mediaSize.width > mediaSize.height &&
        mediaSize.shortestSide < 500;

    Widget toolbar({required bool vertical}) {
      final desktop = context.metrics.isDesktop;
      return Container(
        key: const ValueKey('remote-live-toolbar'),
        width: vertical ? 56 : double.infinity,
        padding: EdgeInsets.symmetric(
          horizontal: vertical ? 4 : 8,
          vertical: 6,
        ),
        decoration: BoxDecoration(
          color: const Color(0xFF15191F),
          border: vertical
              ? Border(left: BorderSide(color: c.borderSubtle))
              : Border(top: BorderSide(color: c.borderSubtle)),
        ),
        child: !desktop && _toolbarCollapsed
            ? Center(
                child: IconButton(
                  key: const ValueKey('remote-toolbar-expand'),
                  tooltip: '展开工具条',
                  onPressed: () => setState(() => _toolbarCollapsed = false),
                  icon: Icon(Icons.more_horiz_rounded, color: c.textSecondary),
                ),
              )
            : vertical
            ? Column(
                children: [
                  Expanded(
                    child: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 4,
                        // 竖排只放图标按钮；文字按钮在 56 宽里会溢出，按其状态用图标补。
                        children: [
                          for (final w in tools)
                            if (w is IconButton) w,
                        ],
                      ),
                    ),
                  ),
                  if (_display != null)
                    tool(Icons.visibility_outlined, '副屏仅供查看', null)
                  else if (_controlling)
                    tool(
                      Icons.touch_app_rounded,
                      '释放控制',
                      () => unawaited(_stopControl()),
                      key: const ValueKey('remote-input-stop'),
                    )
                  else if (_inputEnabled)
                    tool(
                      Icons.touch_app_rounded,
                      '开始控制',
                      _startControl,
                      key: const ValueKey('remote-input-start'),
                    )
                  else if (_busy)
                    tool(Icons.hourglass_top_rounded, '处理中', null)
                  else if (_inputApprovalId != null)
                    tool(Icons.lock_clock_rounded, '等待宿主批准控制…', null)
                  else if (widget.operations
                      .capabilitiesFor(widget.nodeId)
                      .inputInjection)
                    tool(
                      Icons.lock_open_rounded,
                      '请求控制',
                      _busy ? null : _requestInput,
                      key: const ValueKey('remote-input-request'),
                    ),
                  tool(Icons.close_rounded, '关闭画面', _busy ? null : _close),
                  tool(
                    Icons.keyboard_arrow_down_rounded,
                    '收起工具条',
                    () => setState(() => _toolbarCollapsed = true),
                    key: const ValueKey('remote-toolbar-collapse'),
                  ),
                ],
              )
            : desktop
            ? Wrap(
                alignment: WrapAlignment.center,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 4,
                runSpacing: 4,
                children: tools,
              )
            : Row(
                children: [
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 4,
                        children: tools,
                      ),
                    ),
                  ),
                  tool(
                    Icons.keyboard_arrow_down_rounded,
                    '收起工具条',
                    () => setState(() => _toolbarCollapsed = true),
                    key: const ValueKey('remote-toolbar-collapse'),
                  ),
                ],
              ),
      );
    }

    final body = Column(
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: c.borderSubtle)),
          ),
          child: Row(
            children: [
              Icon(
                _controlling
                    ? Icons.touch_app_rounded
                    : Icons.cast_connected_rounded,
                color: c.brand,
                size: 18,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _paused ? '画面已暂停' : _status,
                  overflow: TextOverflow.ellipsis,
                  style: context.text.labelLarge,
                ),
              ),
              Text('$_width × $_height', style: context.text.bodySmall),
            ],
          ),
        ),
        Expanded(
          child: ClipRect(
            child: Padding(
              padding: EdgeInsets.fromLTRB(8, 8, landscape ? 66 : 8, 8),
              child: _frame == null
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.photo_size_select_actual_rounded,
                            size: 28,
                            color: c.textMuted,
                          ),
                          const SizedBox(height: 8),
                          Text('正在等待第一帧…', style: context.text.bodySmall),
                        ],
                      ),
                    )
                  : InteractiveViewer(
                      transformationController: _transform,
                      panEnabled: !_controlling,
                      scaleEnabled: !_controlling,
                      minScale: 1,
                      maxScale: 3,
                      child: _interactiveFrame(),
                    ),
            ),
          ),
        ),
        if (_controlling) _controlBanner(),
        if (_controlling && _extraKeysOpen && keyboard == 0) _functionKeys(),
        if (!landscape) toolbar(vertical: false),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
          child: Row(
            children: [
              Icon(Icons.lock_outline_rounded, size: 12, color: c.textMuted),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  '逐次授权 · 帧 $_sequence · $_driver',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.text.bodySmall,
                ),
              ),
            ],
          ),
        ),
        if (_audioNote != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Text(
              _audioNote!,
              key: const ValueKey('remote-view-audio-note'),
              style: context.text.bodySmall,
            ),
          ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: _errorView(),
          ),
      ],
    );
    return Stack(
      children: [
        body,
        if (landscape)
          Positioned(
            right: 6,
            top: 58,
            bottom: 84,
            child: toolbar(vertical: true),
          ),
        if (_controlling && keyboard > 0)
          Positioned(
            left: 0,
            right: 0,
            bottom: keyboard,
            child: _functionKeys(),
          ),
      ],
    );
  }

  void _navigation(String key) {
    if (!_controlling || !widget.androidTarget) return;
    _pump?.add({'type': 'key', 'key': key, 'pressed': true});
    _pump?.add({'type': 'key', 'key': key, 'pressed': false});
  }

  Future<void> _saveScreenshot() async {
    final frame = _frame;
    if (frame == null) return;
    try {
      final extension = frame.length > 2 && frame[0] == 0xff && frame[1] == 0xd8
          ? 'jpg'
          : 'png';
      final path = await RemoteAudioPlayer.channel.invokeMethod<String>(
        'saveScreenshot',
        {
          'image': frame,
          'mimeType': extension == 'jpg' ? 'image/jpeg' : 'image/png',
          'name':
              'cet-screen-${DateTime.now().millisecondsSinceEpoch}.$extension',
        },
      );
      if (path == null) return;
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('截图已保存：$path'),
            action: SnackBarAction(
              label: '复制路径',
              onPressed: () => Clipboard.setData(ClipboardData(text: path)),
            ),
          ),
        );
      }
    } catch (error) {
      if (mounted) setState(() => _error = '保存截图失败：$error');
    }
  }

  Future<void> _streamOptions() async {
    final session = _sessionId;
    if (session == null) return;
    final gen = _generation;
    final choice = await showDialog<({FrameProfile quality, int? display})>(
      context: context,
      builder: (context) {
        var quality = _quality.profile;
        var display = _display;
        final available = {..._displays, ?_display};
        return StatefulBuilder(
          builder: (context, update) => AlertDialog(
            title: const Row(
              children: [
                Icon(Icons.tune_rounded),
                SizedBox(width: 10),
                Flexible(child: Text('屏幕与画质')),
              ],
            ),
            content: SingleChildScrollView(
              child: SizedBox(
                width: 400,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: context.cet.surfaceSunken,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        '$_width × $_height  ·  ${_quality.latency} ms  ·  ${(_quality.received / 1048576).toStringAsFixed(1)} MiB\n${_quality.losses == 0 ? '最近响应正常' : '连续 ${_quality.losses} 帧未收到'}',
                        style: context.text.bodyMedium,
                      ),
                    ),
                    const SizedBox(height: 14),
                    Text('画质策略', style: context.text.titleSmall),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        for (final q in FrameProfile.values)
                          ChoiceChip(
                            label: Text(q.label),
                            selected: q == quality,
                            onSelected: (_) => update(() => quality = q),
                          ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Text('显示器', style: context.text.titleSmall),
                    Wrap(
                      spacing: 8,
                      children: [
                        ChoiceChip(
                          label: const Text('主屏'),
                          selected: display == null,
                          onSelected: (_) => update(() => display = null),
                        ),
                        for (final (n, id) in available.indexed)
                          ChoiceChip(
                            label: Text('副屏 ${n + 1}'),
                            selected: display == id,
                            onSelected: _controlling || _inputApprovalId != null
                                ? null
                                : (_) => update(() => display = id),
                          ),
                      ],
                    ),
                    Text(
                      available.isEmpty ? '宿主当前仅提供主屏。' : '副屏仅供查看，切换前请先释放键鼠控制。',
                      style: context.text.bodySmall,
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, (
                  quality: quality,
                  display: display,
                )),
                child: const Text('应用设置'),
              ),
            ],
          ),
        );
      },
    );
    if (choice == null || !_current(gen, session)) return;
    if (choice.display != null && (_controlling || _inputApprovalId != null)) {
      return;
    }
    setState(() {
      _quality.profile = choice.quality;
      if (_display != choice.display) {
        _display = choice.display;
        _frame = null;
        _sequence = 0;
        _error = null;
        _transform.value = Matrix4.identity();
        _zoom = 1;
        _status = _display == null ? '正在连接主屏' : '正在连接副屏 · 只读';
      }
      _nextTick = 0;
    });
    if (!_paused) unawaited(_capture());
  }

  Future<void> _sendText() async {
    final generation = _generation;
    final controller = TextEditingController();
    final value = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('发送到远程设备'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 128,
          decoration: InputDecoration(
            hintText: '输入文字，支持中文',
            suffixIcon: IconButton(
              tooltip: '从本机剪贴板填入，确认后发送',
              icon: const Icon(Icons.content_paste_rounded),
              onPressed: () async {
                final value = (await Clipboard.getData(Clipboard.kTextPlain))
                    ?.text;
                if (!dialogContext.mounted ||
                    value == null ||
                    !_current(generation) ||
                    !_controlling) {
                  return;
                }
                controller.text = String.fromCharCodes(value.runes.take(128));
              },
            ),
          ),
          onSubmitted: (value) => Navigator.pop(dialogContext, value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, controller.text),
            child: const Text('发送'),
          ),
        ],
      ),
    );
    // Dialog transitions retain their controller until the reverse animation ends.
    Future<void>.delayed(const Duration(milliseconds: 400), controller.dispose);
    if (!_current(generation) ||
        !_controlling ||
        value == null ||
        value.isEmpty) {
      return;
    }
    if (value.runes.any((r) => r < 32 || r == 127)) {
      setState(() => _error = '请发送可打印文字');
      return;
    }
    _pump?.add({'type': 'text', 'text': value});
  }

  Widget _interactiveFrame() {
    return LayoutBuilder(
      builder: (context, box) {
        final frame = containedImageRect(box.biggest, _width, _height);
        // 按实际显示尺寸解码，避免每帧都把全分辨率位图留在图片缓存里。
        final dpr = MediaQuery.devicePixelRatioOf(context);
        final displayWidth = (box.maxWidth * dpr).round();
        final cacheWidth = _width > 0
            ? math.min(displayWidth, _width)
            : displayWidth;
        final image = SizedBox.expand(
          child: Image.memory(
            _frame!,
            key: const ValueKey('remote-view-frame'),
            cacheWidth: cacheWidth,
            gaplessPlayback: true,
            fit: BoxFit.contain,
            filterQuality: FilterQuality.medium,
          ),
        );
        final touchpad = _touchpadActive;
        return Focus(
          focusNode: _focus,
          onKeyEvent: _onKey,
          onFocusChange: (focused) {
            if (!focused && _controlling) _releaseHeld();
          },
          child: Stack(
            children: [
              Positioned.fill(
                child: touchpad
                    ? Listener(
                        behavior: HitTestBehavior.opaque,
                        onPointerDown: (e) => _padDown(e, frame),
                        onPointerMove: (e) => _padMove(e, frame),
                        onPointerUp: _padUp,
                        onPointerCancel: _padCancel,
                        child: image,
                      )
                    : MouseRegion(
                        cursor: _controlling
                            ? SystemMouseCursors.precise
                            : MouseCursor.defer,
                        child: Listener(
                          behavior: HitTestBehavior.opaque,
                          onPointerHover: (e) => _pointerMoved(e, frame),
                          onPointerMove: (e) => _pointerMoved(e, frame),
                          onPointerDown: (e) => _pointerButton(e, frame, true),
                          onPointerUp: (e) => _pointerButton(e, frame, false),
                          onPointerCancel: (e) =>
                              _pointerButton(e, frame, false),
                          onPointerSignal: (e) {
                            if (e is PointerScrollEvent) _pointerScrolled(e);
                          },
                          child: image,
                        ),
                      ),
              ),
              if (touchpad && _frame != null)
                Positioned(
                  left: _cursorPoint(frame).dx - 11,
                  top: _cursorPoint(frame).dy - 11,
                  child: const IgnorePointer(
                    child: _PadCursor(key: ValueKey('remote-pad-cursor')),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  /// 手机端屏幕下方的功能键条：修饰键点亮后，下一个普通键会带上它。
  Widget _functionKeys() {
    const keys = <(String, String)>[
      ('Esc', 'Escape'),
      ('Tab', 'Tab'),
      ('Ctrl', 'Control'),
      ('Alt', 'Alt'),
      ('Shift', 'Shift'),
      ('⌘', 'Meta'),
      ('←', 'Left'),
      ('↑', 'Up'),
      ('↓', 'Down'),
      ('→', 'Right'),
      ('Enter', 'Enter'),
      ('⌫', 'Backspace'),
    ];
    const modifiers = {'Control', 'Alt', 'Shift', 'Meta'};
    return Container(
      key: const ValueKey('remote-function-keys'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      decoration: const BoxDecoration(color: Color(0xFF15191F)),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (final (label, name) in keys) ...[
              _PadKey(
                label: label,
                active: modifiers.contains(name) && _modifiers.contains(name),
                onTap: () {
                  if (modifiers.contains(name)) {
                    setState(() {
                      if (!_modifiers.add(name)) _modifiers.remove(name);
                    });
                  } else {
                    _sendKeyName(name);
                  }
                },
              ),
              const SizedBox(width: 6),
            ],
          ],
        ),
      ),
    );
  }

  Widget _controlBanner() {
    final c = context.cet;
    return Container(
      key: const ValueKey('remote-input-banner'),
      width: double.infinity,
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      color: c.critical.withValues(alpha: 0.18),
      child: Text(
        '● 正在控制远程设备：你的键盘和鼠标会作用于对方。点「释放控制」或关闭画面结束。',
        style: context.text.bodySmall?.copyWith(color: c.critical),
      ),
    );
  }

  List<Widget> _controlActions() {
    if (_display != null) return const [];
    if (!(widget.operations.accessFor(widget.nodeId).allows('input') &&
        widget.operations.capabilitiesFor(widget.nodeId).inputInjection)) {
      return const [];
    }
    if (_controlling) {
      return [
        TermAction(
          '释放控制',
          key: const ValueKey('remote-input-stop'),
          onTap: () => unawaited(_stopControl()),
        ),
        const SizedBox(width: 10),
      ];
    }
    if (_inputEnabled) {
      return [
        TermAction(
          '开始控制',
          key: const ValueKey('remote-input-start'),
          tone: ActionTone.primary,
          onTap: _startControl,
        ),
        const SizedBox(width: 10),
      ];
    }
    if (_inputApprovalId != null) {
      return [
        const Text('等待宿主批准控制…', key: ValueKey('remote-input-waiting')),
        const SizedBox(width: 10),
      ];
    }
    return [
      TermAction(
        '请求控制',
        key: const ValueKey('remote-input-request'),
        onTap: _busy ? null : _requestInput,
      ),
      const SizedBox(width: 10),
    ];
  }

  Widget _errorView() {
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Text(
        _error!,
        style: context.text.bodySmall?.copyWith(color: context.cet.critical),
      ),
    );
  }
}

/// 触控板模式下跟随手指移动的虚拟指针。
class _PadCursor extends StatelessWidget {
  const _PadCursor({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Container(
      width: 22,
      height: 22,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: c.brand.withValues(alpha: 0.18),
        border: Border.all(color: c.brand, width: 2),
      ),
      child: Container(
        width: 4,
        height: 4,
        decoration: BoxDecoration(color: c.brand, shape: BoxShape.circle),
      ),
    );
  }
}

/// 功能键条上的一个按键。
class _PadKey extends StatelessWidget {
  const _PadKey({
    required this.label,
    required this.onTap,
    this.active = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return PressFeedback(
      onTap: onTap,
      pressedScale: 0.92,
      builder: (context, s) => Container(
        constraints: const BoxConstraints(minWidth: 40, minHeight: 34),
        alignment: Alignment.center,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: active ? c.brand.withValues(alpha: 0.22) : c.surfaceRaised,
          borderRadius: BorderRadius.circular(context.metrics.radiusSm),
          border: Border.all(color: active ? c.brand : c.borderSubtle),
        ),
        child: Text(
          label,
          style: context.text.labelLarge?.copyWith(
            color: active ? c.brand : c.textPrimary,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}
