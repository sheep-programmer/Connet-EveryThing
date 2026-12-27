import 'dart:async';
import 'dart:convert';

import '../../core/live_operations.dart';
import '../../core/protocol.dart';

/// What opening a terminal produced: a running session, an approval to wait for
/// (the host owner has to say yes), or an error.
class TerminalOpenResult {
  const TerminalOpenResult.session(String this.sessionId)
    : approvalId = null,
      error = null;
  const TerminalOpenResult.approval(String this.approvalId)
    : sessionId = null,
      error = null;
  const TerminalOpenResult.failed(String this.error)
    : sessionId = null,
      approvalId = null;

  final String? sessionId, approvalId, error;
}

/// One slice of terminal output. [ended] is set once the process is gone.
class TerminalChunk {
  const TerminalChunk(
    this.bytes, {
    this.ended,
    this.error,
    this.lost = false,
    this.transient = false,
  });
  final List<int> bytes;

  /// A human-readable reason when the process is no longer running.
  final String? ended;

  /// Set when reading failed.
  final String? error;

  /// The session no longer exists or this credential lost access to it.
  final bool lost;
  final bool transient;
}

/// The seam between the terminal UI and whatever runs the shell. The UI never
/// talks to the core directly, so it can be driven by a scripted fake in tests
/// and by a demo shell when there is no real backend.
abstract interface class TerminalBackend {
  /// True for the scripted demo shell; the UI says so out loud.
  bool get isDemo;

  /// Whether this credential may approve its own `terminal_open` (it owns the node).
  bool canSelfApprove(String nodeId);

  Future<TerminalOpenResult> open(
    String nodeId, {
    required String program,
    List<String> args = const [],
    String? cwd,
    required int cols,
    required int rows,
  });

  /// Approve a pending request on a node this credential owns. On success the
  /// new session id comes back so the caller does not have to go looking for it.
  Future<({String? sessionId, String? error})> approve(
    String nodeId,
    String approvalId,
  );

  /// Session ids for diagnostics. Never infer the outcome of a request from them.
  Future<Set<String>> sessions(String nodeId);

  Future<TerminalChunk> read(String nodeId, String sessionId);

  /// Returns an error message, or null.
  Future<String?> write(String nodeId, String sessionId, List<int> bytes);
  Future<String?> resize(String nodeId, String sessionId, int cols, int rows);
  Future<void> close(String nodeId, String sessionId);
}

/// Approval identity is part of the protocol. A newly listed session alone
/// cannot identify which one of several concurrent requests was approved.
abstract interface class TerminalApprovalTracker {
  Future<TerminalOpenResult> resolveApproval(String nodeId, String approvalId);
}

class TerminalAccessLost implements Exception {
  const TerminalAccessLost(this.reason);
  final String reason;
}

/// The real thing: `terminal_*` commands through the core.
class LiveTerminalBackend implements TerminalBackend, TerminalApprovalTracker {
  LiveTerminalBackend(this.operations);
  final LiveOperations operations;

  @override
  bool get isDemo => false;

  @override
  bool canSelfApprove(String nodeId) => operations.accessFor(nodeId).owner;

  Map<String, Object?> _routed(String nodeId, Map<String, Object?> value) => {
    '_node_id': nodeId,
    ...value,
  };

  static const _upgrade = '请升级宿主 CET 核心后重试，当前版本无法核对终端审批编号';
  static const _transient = {'offline', 'transport', 'timeout'};
  static const _denied = {'forbidden', 'unauthorized', 'recalled'};

  Future<CmdResult> _list(String nodeId) =>
      operations.query(_routed(nodeId, {'type': 'terminal_list'}));

  @override
  Future<TerminalOpenResult> resolveApproval(
    String nodeId,
    String approvalId,
  ) async {
    final result = await _list(nodeId);
    if (!result.ok) {
      if (_transient.contains(result.errorCode)) {
        return TerminalOpenResult.approval(approvalId);
      }
      return TerminalOpenResult.failed(_why(result));
    }
    final data = result.data;
    if (data is! Map ||
        data['pending_approval_ids'] is! List ||
        data['sessions'] is! List) {
      return const TerminalOpenResult.failed(_upgrade);
    }
    final matches = (data['sessions'] as List)
        .whereType<Map>()
        .where((s) => s['approval_id'] == approvalId)
        .toList();
    final pending = (data['pending_approval_ids'] as List).contains(approvalId);
    if (matches.isEmpty && pending) {
      return TerminalOpenResult.approval(approvalId);
    }
    if (matches.length == 1 && !pending) {
      final id = matches.single['session_id'];
      if (id is String && id.isNotEmpty) return TerminalOpenResult.session(id);
    }
    return const TerminalOpenResult.failed('申请已被拒绝、过期或会话已关闭');
  }

  @override
  Future<TerminalOpenResult> open(
    String nodeId, {
    required String program,
    List<String> args = const [],
    String? cwd,
    required int cols,
    required int rows,
  }) async {
    // Older hosts cannot correlate a remote approval. Avoid leaving a
    // request behind when this client could never safely attach to it.
    if (!canSelfApprove(nodeId)) {
      final check = await _list(nodeId);
      if (!check.ok) return TerminalOpenResult.failed(_why(check));
      final reply = check.data;
      if (reply is! Map || reply['pending_approval_ids'] is! List) {
        return const TerminalOpenResult.failed(_upgrade);
      }
    }
    final result = await operations.execute(
      _routed(nodeId, {
        'type': 'terminal_open',
        'spec': {
          'program': program,
          'args': args,
          if (cwd != null && cwd.isNotEmpty) 'cwd': cwd,
          'cols': cols,
          'rows': rows,
        },
      }),
    );
    if (!result.ok) return TerminalOpenResult.failed(_why(result));
    final data = result.data;
    final session = data is Map ? data['session_id'] : null;
    final approval = data is Map ? data['approval_id'] : null;
    if (session is String) return TerminalOpenResult.session(session);
    if (approval is String) return TerminalOpenResult.approval(approval);
    return const TerminalOpenResult.failed('核心没有返回会话或审批标识');
  }

  @override
  Future<({String? sessionId, String? error})> approve(
    String nodeId,
    String approvalId,
  ) async {
    final result = await operations.execute(
      _routed(nodeId, {'type': 'approve', 'id': approvalId}),
    );
    if (!result.ok) return (sessionId: null, error: _why(result));
    final data = result.data;
    final session = data is Map ? data['session_id'] : null;
    return (sessionId: session is String ? session : null, error: null);
  }

  @override
  Future<Set<String>> sessions(String nodeId) async {
    final result = await _list(nodeId);
    final data = result.data;
    final raw = result.ok && data is Map ? data['sessions'] : null;
    return {
      if (raw is List)
        for (final item in raw)
          if (item is Map && item['session_id'] is String)
            item['session_id'] as String,
    };
  }

  @override
  Future<TerminalChunk> read(String nodeId, String sessionId) async {
    final result = await operations.query(
      _routed(nodeId, {
        'type': 'terminal_read',
        'request': {'session_id': sessionId, 'max_bytes': 65536},
      }),
    );
    if (!result.ok) {
      final code = result.errorCode;
      final lost = _denied.contains(code);
      return TerminalChunk(
        const [],
        error: _why(result),
        lost: lost,
        transient: _transient.contains(code),
      );
    }
    final data = result.data;
    final encoded = data is Map ? data['data_base64'] : null;
    final status = data is Map ? data['status'] : null;
    final bytes = encoded is String && encoded.isNotEmpty
        ? base64Decode(encoded)
        : const <int>[];
    String? ended;
    if (status is Map && status['state'] != 'running') {
      ended = '${status['state']}';
    }
    return TerminalChunk(bytes, ended: ended);
  }

  @override
  Future<String?> write(
    String nodeId,
    String sessionId,
    List<int> bytes,
  ) async {
    final result = await operations.execute(
      _routed(nodeId, {
        'type': 'terminal_write',
        'request': {
          'session_id': sessionId,
          'data_base64': base64Encode(bytes),
        },
      }),
    );
    if (!result.ok && _denied.contains(result.errorCode)) {
      throw TerminalAccessLost(_why(result));
    }
    return result.ok ? null : _why(result);
  }

  @override
  Future<String?> resize(
    String nodeId,
    String sessionId,
    int cols,
    int rows,
  ) async {
    final result = await operations.execute(
      _routed(nodeId, {
        'type': 'terminal_resize',
        'request': {'session_id': sessionId, 'cols': cols, 'rows': rows},
      }),
    );
    return result.ok ? null : _why(result);
  }

  @override
  Future<void> close(String nodeId, String sessionId) async {
    await operations.execute(
      _routed(nodeId, {
        'type': 'terminal_close',
        'request': {'session_id': sessionId},
      }),
    );
  }

  static String _why(CmdResult result) => result.errorMessage ?? '操作失败';
}

/// A scripted stand-in used only in demo mode. It runs **nothing**: it answers a
/// handful of commands with canned text so the interface can be explored. The
/// banner it prints says so, and [isDemo] makes the UI say so too.
class DemoTerminalBackend implements TerminalBackend {
  DemoTerminalBackend({this.hostName = 'demo-host'});
  final String hostName;
  final _shells = <String, _DemoShell>{};
  var _next = 0;

  @override
  bool get isDemo => true;

  @override
  bool canSelfApprove(String nodeId) => true;

  @override
  Future<TerminalOpenResult> open(
    String nodeId, {
    required String program,
    List<String> args = const [],
    String? cwd,
    required int cols,
    required int rows,
  }) async {
    final id = 'demo-${_next++}';
    _shells[id] = _DemoShell(
      nodeId == '' ? hostName : nodeId,
      _flavorOf(program),
    );
    return TerminalOpenResult.session(id);
  }

  @override
  Future<({String? sessionId, String? error})> approve(
    String nodeId,
    String approvalId,
  ) async => (sessionId: null, error: null);

  @override
  Future<Set<String>> sessions(String nodeId) async => _shells.keys.toSet();

  @override
  Future<TerminalChunk> read(String nodeId, String sessionId) async {
    final shell = _shells[sessionId];
    if (shell == null) return const TerminalChunk([], lost: true);
    final bytes = shell.take();
    return TerminalChunk(bytes, ended: shell.exited ? 'exited' : null);
  }

  @override
  Future<String?> write(
    String nodeId,
    String sessionId,
    List<int> bytes,
  ) async {
    _shells[sessionId]?.feed(utf8.decode(bytes, allowMalformed: true));
    return null;
  }

  @override
  Future<String?> resize(
    String nodeId,
    String sessionId,
    int cols,
    int rows,
  ) async => null;

  @override
  Future<void> close(String nodeId, String sessionId) async {
    _shells.remove(sessionId);
  }
}

enum _Flavor { posix, powershell, cmd }

_Flavor _flavorOf(String program) {
  final name = program.split(RegExp(r'[\\/]')).last.toLowerCase();
  if (name.startsWith('powershell') || name.startsWith('pwsh')) {
    return _Flavor.powershell;
  }
  return name.startsWith('cmd') ? _Flavor.cmd : _Flavor.posix;
}

class _DemoShell {
  _DemoShell(this.node, this.flavor) {
    _out.write('\x1b[90m演示终端：这里不会执行任何真实命令。输入 help 看可用的演示命令。\x1b[0m\r\n');
    _prompt();
  }

  final String node;
  final _Flavor flavor;
  final _out = StringBuffer();
  final _line = StringBuffer();
  bool exited = false;

  List<int> take() {
    if (_out.isEmpty) return const [];
    final text = _out.toString();
    _out.clear();
    return utf8.encode(text);
  }

  void _prompt() => _out.write(switch (flavor) {
    _Flavor.posix => '\x1b[32mdemo@$node\x1b[0m:\x1b[34m~\x1b[0m\$ ',
    _Flavor.powershell => 'PS C:\\Users\\demo> ',
    _Flavor.cmd => 'C:\\Users\\demo>',
  });

  void feed(String data) {
    for (final rune in data.runes) {
      final ch = String.fromCharCode(rune);
      switch (rune) {
        case 13 || 10:
          _out.write('\r\n');
          _run(_line.toString().trim());
          _line.clear();
        case 127 || 8:
          if (_line.isNotEmpty) {
            final s = _line.toString();
            _line
              ..clear()
              ..write(s.substring(0, s.length - 1));
            _out.write('\b \b');
          }
        case 3:
          _line.clear();
          _out.write('^C\r\n');
          _prompt();
        case 12:
          _out.write('\x1b[2J\x1b[H');
          _prompt();
          _out.write(_line);
        case 4:
          if (_line.isEmpty) {
            _out.write('logout\r\n');
            exited = true;
          }
        default:
          if (rune >= 32) {
            _line.write(ch);
            _out.write(ch);
          }
      }
    }
  }

  /// Each shell answers to its own command names: `dir` and `cls` on cmd,
  /// `Get-Location` and `Get-Date` on PowerShell (which also keeps the usual
  /// aliases), `ls` and `pwd` on a Unix shell.
  String? _canonical(String name) {
    final lower = name.toLowerCase();
    const shared = {'help', 'echo', 'whoami', 'hostname', 'colors'};
    if (shared.contains(lower)) return lower;
    return switch (flavor) {
      _Flavor.posix => const {
        'ls': 'ls',
        'pwd': 'pwd',
        'uname': 'uname',
        'date': 'date',
        'clear': 'clear',
        'exit': 'exit',
        'logout': 'exit',
      }[name],
      _Flavor.powershell => const {
        'dir': 'ls',
        'ls': 'ls',
        'get-childitem': 'ls',
        'pwd': 'pwd',
        'get-location': 'pwd',
        'get-date': 'date',
        'cls': 'clear',
        'clear': 'clear',
        'clear-host': 'clear',
        'write-output': 'echo',
        'exit': 'exit',
      }[lower],
      _Flavor.cmd => const {
        'dir': 'ls',
        'cd': 'pwd',
        'date': 'date',
        'ver': 'uname',
        'cls': 'clear',
        'exit': 'exit',
      }[lower],
    };
  }

  String get _home => flavor == _Flavor.posix ? '/home/demo' : r'C:\Users\demo';

  void _run(String command) {
    if (command.isEmpty) return _prompt();
    final parts = command.split(RegExp(r'\s+'));
    switch (_canonical(parts.first)) {
      case 'help':
        _out.write(switch (flavor) {
          _Flavor.posix => 'help  ls  pwd  whoami  hostname  uname  date  echo  clear  colors  exit\r\n',
          _Flavor.powershell => 'help  dir  Get-Location  whoami  hostname  Get-Date  echo  cls  colors  exit\r\n',
          _Flavor.cmd => 'help  dir  cd  whoami  hostname  ver  date  echo  cls  colors  exit\r\n',
        });
      case 'ls':
        _out.write(
          flavor == _Flavor.posix
              ? '\x1b[34mpods\x1b[0m  \x1b[34mmodels\x1b[0m  notes.txt  \x1b[32mrun.sh\x1b[0m\r\n'
              : '    <DIR>  pods\r\n    <DIR>  models\r\n     1 KB  notes.txt\r\n     2 KB  run.ps1\r\n',
        );
      case 'pwd':
        _out.write('$_home\r\n');
      case 'whoami':
        _out.write(flavor == _Flavor.posix ? 'demo\r\n' : '$node\\demo\r\n');
      case 'hostname':
        _out.write('$node\r\n');
      case 'uname':
        _out.write(
          flavor == _Flavor.cmd
              ? 'CET-Demo [Version 10.0 (scripted)]\r\n'
              : 'CET-Demo 1.0 (scripted)\r\n',
        );
      case 'date':
        _out.write('${DateTime.now().toIso8601String()}\r\n');
      case 'echo':
        _out.write('${parts.skip(1).join(' ')}\r\n');
      case 'colors':
        for (var i = 0; i < 8; i++) {
          _out.write('\x1b[4${i}m  \x1b[0m');
        }
        _out.write('\r\n');
      case 'clear':
        _out.write('\x1b[2J\x1b[H');
      case 'exit':
        _out.write(flavor == _Flavor.posix ? 'logout\r\n' : '');
        exited = true;
        return;
      default:
        _out.write(switch (flavor) {
          _Flavor.posix => '${parts.first}: 演示终端不执行真实命令\r\n',
          _Flavor.powershell => "${parts.first} : 演示终端不执行真实命令\r\n",
          _Flavor.cmd => "'${parts.first}' 不是内部或外部命令（演示终端不执行真实命令）\r\n",
        });
    }
    _prompt();
  }
}
