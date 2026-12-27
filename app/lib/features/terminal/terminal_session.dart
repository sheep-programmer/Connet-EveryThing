import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:xterm/xterm.dart';

import '../../data/models.dart';

import 'ai_conversation.dart';
import 'terminal_backend.dart';
import 'terminal_media.dart';

enum SessionPhase { opening, awaitingApproval, running, ended, failed }

/// The program a new terminal starts. Chosen by the client from what it knows
/// about the node; the host still validates it and the owner still approves it.
class ShellChoice {
  const ShellChoice(this.label, this.program, [this.args = const []]);
  final String label;
  final String program;
  final List<String> args;

  static const zsh = ShellChoice('zsh', '/bin/zsh', ['-l']);
  static const bash = ShellChoice('bash', '/bin/bash', ['-l']);
  static const sh = ShellChoice('sh', '/bin/sh');

  /// Windows shells are named, not pathed: the host resolves them from its own
  /// system directory, the way ConPTY-based terminals do.
  static const powershell = ShellChoice('PowerShell', 'powershell.exe', [
    '-NoLogo',
  ]);
  static const pwsh = ShellChoice('PowerShell 7', 'pwsh.exe', ['-NoLogo']);
  static const cmd = ShellChoice('命令提示符', 'cmd.exe');

  /// The shells that make sense on [os], the usual one first. A phone has none
  /// to offer; `sh` stays as the single fallback for an unknown system.
  static List<ShellChoice> forOs(OsKind? os) => switch (os) {
    OsKind.macos => const [zsh, bash, sh],
    OsKind.linux => const [bash, zsh, sh],
    OsKind.windows => const [powershell, pwsh, cmd],
    _ => const [sh],
  };

  bool get isWindowsShell => program.endsWith('.exe');
}

/// One terminal: an `xterm` emulator wired to a backend session. It owns the
/// read loop, ordered input, resize and the approval wait, and survives page
/// changes because the workspace (not the page) holds it.
class TerminalSession extends ChangeNotifier {
  TerminalSession({
    required this.nodeId,
    required this.nodeName,
    required this.backend,
    required this.shell,
    this.shellOptions = const [],
    this.cwd,
    Duration Function(int idleReads)? pollDelay,
    this.approvalPoll = const Duration(milliseconds: 500),
    this.approvalTimeout = const Duration(minutes: 5),
    this.maxLines = 5000,
    this.onLocalInput,
  }) : localId = 'term-${_counter++}',
       _pollDelay = pollDelay ?? _defaultDelay,
       terminal = Terminal(maxLines: maxLines) {
    terminal.onOutput = _onUserInput;
    terminal.onResize = (width, height, _, _) => _onResize(width, height);
    terminal.onTitleChange = (value) {
      final clean = value.trim();
      if (clean.isEmpty || clean == title) return;
      title = clean.length > 60 ? clean.substring(0, 60) : clean;
      notifyListeners();
    };
  }

  static var _counter = 0;

  /// Stable id for the UI (tabs, panes); unrelated to the host's session id.
  final String localId;
  final aiStore = TerminalAiStore();
  final viewController = TerminalController();
  VoidCallback? restoreInputFocus;

  String? get selectedOutput {
    final range = viewController.selection;
    if (range == null) return null;
    final output = terminal.buffer.getText(range).trimRight();
    return output.trim().isEmpty ? null : output;
  }

  final String nodeId;
  final String nodeName;
  final TerminalBackend backend;
  final Terminal terminal;
  // Explicitly inserted commands only. Never store arbitrary keystrokes or authentication replies.
  final recentCommands = <String>[];
  void rememberCommand(String command) {
    recentCommands.remove(command);
    recentCommands.insert(0, command);
    if (recentCommands.length > 40) recentCommands.removeLast();
  }

  void Function(String text)? _capture;
  void Function()? _finishRecording;
  bool get recording => _capture != null;

  void startRecording(void Function(String) capture, void Function() finish) {
    if (_disposed || !isRunning || recording) return;
    _capture = capture;
    _finishRecording = finish;
    notifyListeners();
  }

  void stopRecording() {
    if (!recording) return;
    _capture = null;
    final finish = _finishRecording;
    _finishRecording = null;
    finish?.call();
    if (!_disposed) notifyListeners();
  }

  ShellChoice shell;

  /// What "switch shell" may offer; the shells of the node's system.
  final List<ShellChoice> shellOptions;
  final String? cwd;
  final Duration approvalPoll, approvalTimeout;
  final Duration Function(int idleReads) _pollDelay;

  /// How much scrollback this session keeps. The visible screen is tiny compared
  /// with a long-running shell's history, so this is the main per-session memory
  /// knob when many terminals are open.
  final int maxLines;

  /// Called after the user types or pastes into this terminal (not for the
  /// programmatic [send]). The workspace uses it for synchronized typing.
  final void Function(String data)? onLocalInput;

  SessionPhase phase = SessionPhase.opening;

  /// Why the session is not running, or the last problem worth showing.
  String? message;
  String? approvalId;
  String title = '';
  String? remoteId;

  /// Hidden tabs are polled less often.
  bool visible = true;

  /// Set while the whole app is in the background: stop asking the host for
  /// output, and resume immediately when the window comes back.
  bool paused = false;

  int _cols = 80, _rows = 24;
  int get cols => _cols;
  int get rows => _rows;

  bool _disposed = false;
  int _generation = 0;
  int _idle = 0;
  bool _recovering = false;
  bool get recovering => _recovering;
  final _outage = Stopwatch();

  void _finishRecovery() {
    if (!_recovering) return;
    _outage
      ..stop()
      ..reset();
    _recovering = false;
    message = null;
    notifyListeners();
  }

  final _input = <int>[];
  int? _writingGeneration;
  Timer? _resizeTimer;
  Completer<void>? _readWake;
  final _decoded = StringBuffer();
  late ByteConversionSink _decoder = _newDecoder();

  /// A quiet shell does not need 40 reads a second. The delay grows with the
  /// number of empty reads; [wake] cuts the wait short as soon as there is new
  /// input, so typing never feels the backoff.
  static Duration _defaultDelay(int idle) => idle < 4
      ? const Duration(milliseconds: 25)
      : idle < 12
      ? const Duration(milliseconds: 60)
      : idle < 30
      ? const Duration(milliseconds: 140)
      : idle < 80
      ? const Duration(milliseconds: 320)
      : const Duration(milliseconds: 500);

  /// Interrupt the read loop's current idle wait. Safe to call at any time.
  void wake() {
    final waiting = _readWake;
    if (waiting != null && !waiting.isCompleted) waiting.complete();
  }

  Future<void> _idleWait(Duration delay) {
    if (_disposed) return Future<void>.value();
    final waiting = Completer<void>();
    _readWake = waiting;
    final timer = Timer(delay, () {
      if (!waiting.isCompleted) waiting.complete();
    });
    return waiting.future.whenComplete(() {
      timer.cancel();
      if (identical(_readWake, waiting)) _readWake = null;
    });
  }

  ByteConversionSink _newDecoder() => const Utf8Decoder(allowMalformed: true)
      .startChunkedConversion(StringConversionSink.fromStringSink(_decoded));

  bool get isRunning => phase == SessionPhase.running;
  String get label => title.isEmpty ? nodeName : '$nodeName · $title';

  /// Open the shell. [selfApprove] is for nodes the caller owns: the person who
  /// clicked "open terminal" on their own machine is the approver.
  Future<void> start({bool selfApprove = false}) async {
    final generation = ++_generation;
    _recovering = false;
    _input.clear();
    _outage
      ..stop()
      ..reset();
    _set(SessionPhase.opening, null);
    approvalId = null;
    if (_stale(generation)) return;
    final opened = await backend.open(
      nodeId,
      program: shell.program,
      args: shell.args,
      cwd: cwd,
      cols: _cols,
      rows: _rows,
    );
    if (_stale(generation)) {
      // Closed while the request was in flight: do not leave an orphan shell.
      final orphan = opened.sessionId;
      if (orphan != null) unawaited(backend.close(nodeId, orphan));
      return;
    }
    if (opened.error != null) return _fail(opened.error!);
    if (opened.sessionId != null) return _attach(opened.sessionId!);

    final approval = opened.approvalId!;
    if (selfApprove && backend.canSelfApprove(nodeId)) {
      final approved = await backend.approve(nodeId, approval);
      if (_stale(generation)) {
        final orphan = approved.sessionId;
        if (orphan != null) unawaited(backend.close(nodeId, orphan));
        return;
      }
      if (approved.error != null) return _fail(approved.error!);
      if (approved.sessionId != null) return _attach(approved.sessionId!);
    }
    approvalId = approval;
    _set(SessionPhase.awaitingApproval, '等待宿主所有者批准（审批 ID $approval）');
    await _waitForApproval(generation, approval);
  }

  Future<void> _waitForApproval(int generation, String approval) async {
    final tracker = backend;
    if (tracker is! TerminalApprovalTracker) return _fail('宿主不支持核对终端审批');
    final elapsed = Stopwatch()..start();
    while (!_stale(generation)) {
      await Future<void>.delayed(approvalPoll);
      if (_stale(generation)) return;
      if (elapsed.elapsed >= approvalTimeout) return _fail('审批已过期，没有打开终端');
      TerminalOpenResult result;
      try {
        result = await (tracker as TerminalApprovalTracker).resolveApproval(
          nodeId,
          approval,
        );
      } on Object {
        if (_stale(generation)) return;
        continue;
      }
      if (_stale(generation)) {
        final orphan = result.sessionId;
        if (orphan != null) unawaited(backend.close(nodeId, orphan));
        return;
      }
      if (result.error != null) return _fail(result.error!);
      if (result.sessionId != null) return _attach(result.sessionId!);
    }
  }

  void _attach(String session) {
    remoteId = session;
    approvalId = null;
    media.clear();
    _decoder = _newDecoder();
    _idle = 0;
    _set(SessionPhase.running, null);
    // The view may already know its size; make the shell agree with it.
    unawaited(backend.resize(nodeId, session, _cols, _rows));
    unawaited(_readLoop(_generation, session));
  }

  Future<void> _readLoop(int generation, String session) async {
    var failures = 0;
    while (!_stale(generation) && remoteId == session && isRunning) {
      if (paused) {
        // The window is in the background. Check back periodically, but do not
        // spend a request per terminal while nobody can see the result.
        await _idleWait(const Duration(seconds: 1));
        continue;
      }
      final TerminalChunk chunk;
      try {
        chunk = await backend.read(nodeId, session);
      } on Object catch (error) {
        if (_stale(generation) || !isRunning) return;
        if (++failures >= 8) return _fail('读取终端输出失败：$error');
        await _idleWait(_delayFor(_idle++));
        continue;
      }
      if (_stale(generation) || !isRunning) return;
      if (chunk.lost) return _end('连接已断开：${chunk.error ?? '会话不存在'}');
      if (chunk.transient && chunk.ended == null) {
        if (!_recovering) {
          _recovering = true;
          _input.clear();
          _outage
            ..reset()
            ..start();
          message = '连接中断，正在恢复原会话';
          notifyListeners();
        }
        if (_outage.elapsed >= const Duration(minutes: 2)) {
          return _fail('连接中断超过 2 分钟，请检查节点，再手动连接');
        }
        await _idleWait(
          Duration(milliseconds: 250 << (failures++).clamp(0, 4)),
        );
        continue;
      }
      if (_recovering && chunk.error == null && !chunk.lost) {
        _finishRecovery();
        if (chunk.ended == null) {
          unawaited(backend.resize(nodeId, session, _cols, _rows));
        }
      }
      if (chunk.bytes.isNotEmpty) {
        _feed(chunk.bytes);
        _idle = 0;
      } else {
        _idle++;
      }
      if (chunk.error != null) {
        if (++failures >= 8) return _fail('读取终端输出失败：${chunk.error}');
      } else {
        failures = 0;
      }
      if (chunk.ended != null) {
        // The process is gone; anything it printed last is still ours to show.
        try {
          final tail = await backend.read(nodeId, session);
          if (_stale(generation) || !isRunning) return;
          if (!tail.lost && tail.bytes.isNotEmpty) _feed(tail.bytes);
        } on Object {
          // The host can reap the exited process before we drain its tail.
          if (_stale(generation) || !isRunning) return;
        }
        return _end('进程已结束（${chunk.ended}）');
      }
      await _idleWait(_delayFor(_idle));
    }
  }

  Duration _delayFor(int idle) {
    final base = _pollDelay(idle);
    return visible ? base : base * 4;
  }

  final media = TerminalMedia();
  void _feed(List<int> bytes) {
    _decoder.add(bytes);
    final text = _decoded.toString();
    _decoded.clear();
    if (text.isNotEmpty) {
      _capture?.call(text);
      media.feed(terminal, text);
    }
  }

  void _end(String reason) {
    if (_disposed) return;
    terminal.write('\r\n\x1b[90m[$reason]\x1b[0m\r\n');
    _set(SessionPhase.ended, reason);
  }

  void _fail(String reason) {
    if (_disposed) return;
    _set(SessionPhase.failed, reason);
  }

  void _set(SessionPhase next, String? text) {
    if (_disposed) return;
    if (next != SessionPhase.running) {
      _input.clear();
      _recovering = false;
      _outage.stop();
      stopRecording();
    }
    phase = next;
    message = text;
    notifyListeners();
  }

  bool _stale(int generation) => _disposed || generation != _generation;

  // ---- input -------------------------------------------------------------

  void _onUserInput(String data) {
    if (!isRunning || recovering || data.isEmpty) return;
    _submitInput(data);
    // The read loop may be backing off after a quiet spell; do not make the
    // first output of a new command wait for that timer.
    onLocalInput?.call(data);
  }

  /// Send a string as if it had been typed (toolbar buttons, paste, another
  /// pane in synchronized-input mode). Never echoes to [onLocalInput].
  void send(String data) => _submitInput(data);

  void _submitInput(String data) {
    // Typing before the shell exists has nowhere to go; dropping it beats
    // replaying keystrokes into a prompt the user has not seen yet.
    if (!isRunning || recovering || data.isEmpty) return;
    _input.addAll(utf8.encode(data));
    _idle = 0;
    wake();
    if (_writingGeneration != _generation) unawaited(_flushInput(_generation));
  }

  Future<void> _flushInput(int generation) async {
    _writingGeneration = generation;
    try {
      while (!_stale(generation) &&
          _input.isNotEmpty &&
          isRunning &&
          !recovering) {
        final session = remoteId;
        if (session == null) return;
        final take = _input.length < 4096 ? _input.length : 4096;
        final bytes = _input.sublist(0, take);
        _input.removeRange(0, take);
        String? error;
        try {
          error = await backend.write(nodeId, session, bytes);
        } on TerminalAccessLost catch (lost) {
          if (!_stale(generation) && isRunning) _end('终端权限已收回：${lost.reason}');
          return;
        } on Object {
          error = '输入发送中断，未自动重发';
        }
        if (_stale(generation) || remoteId != session || !isRunning) return;
        if (error != null && !_recovering) {
          message = error;
          notifyListeners();
          _input.clear();
        }
      }
    } finally {
      if (_writingGeneration == generation) _writingGeneration = null;
    }
  }

  void _onResize(int width, int height) {
    if (width < 1 || height < 1) return;
    if (width == _cols && height == _rows) return;
    _cols = width;
    _rows = height;
    // The view reports its size while it is being laid out, when listeners must
    // not be told synchronously; the status line wants to show the new size.
    scheduleMicrotask(() {
      if (!_disposed) notifyListeners();
    });
    _resizeTimer?.cancel();
    // Dragging a divider fires dozens of sizes; only the last one matters.
    _resizeTimer = Timer(const Duration(milliseconds: 120), () {
      final session = remoteId;
      if (session != null && isRunning && !recovering && !_disposed) {
        unawaited(backend.resize(nodeId, session, _cols, _rows));
      }
    });
  }

  // ---- lifecycle ---------------------------------------------------------

  /// Drop the scrollback, keeping the visible screen. With many sessions open
  /// this is the quickest way to give memory back without closing a shell.
  void clearScrollback() {
    if (_disposed) return;
    media.clear();
    terminal.buffer.clearScrollback();
    notifyListeners();
  }

  /// The last [lines] lines of the buffer, for previews and copying.
  String recentText({int lines = 500}) {
    final buffer = terminal.buffer.lines;
    final start = buffer.length > lines ? buffer.length - lines : 0;
    return [for (var i = start; i < buffer.length; i++) buffer[i].getText()]
        .join('\n');
  }

  /// Start the same shell again after it ended or failed.
  Future<void> restart({bool selfApprove = false}) async {
    final old = remoteId;
    remoteId = null;
    if (old != null) unawaited(backend.close(nodeId, old));
    terminal.write('\r\n');
    await start(selfApprove: selfApprove);
  }

  /// Stop timers and loops; returns the host session that still has to be closed.
  String? _teardown() {
    _disposed = true;
    recentCommands.clear();
    stopRecording();
    _resizeTimer?.cancel();
    wake();
    final session = remoteId;
    remoteId = null;
    _input.clear();
    return session;
  }

  bool _notifierDisposed = false;

  /// Stop everything and tell the host to drop the shell.
  Future<void> close() async {
    if (_disposed) return;
    final session = _teardown();
    if (session != null) await backend.close(nodeId, session);
    dispose();
  }

  @override
  void dispose() {
    if (_notifierDisposed) return;
    _notifierDisposed = true;
    aiStore.dispose();
    viewController.dispose();
    media.dispose();
    if (!_disposed) {
      // Disposed without close(): still never leave a shell running on the host.
      final session = _teardown();
      if (session != null) unawaited(backend.close(nodeId, session));
    }
    super.dispose();
  }
}
