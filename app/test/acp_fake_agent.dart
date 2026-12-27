import 'dart:async';
import 'dart:convert';

import 'package:cet_app/ai/acp/acp_agents.dart';
import 'package:cet_app/ai/acp/acp_client.dart';
import 'package:cet_app/ai/acp/acp_rpc.dart';

/// 内存里的字节通道：客户端写进来的每一行交给 [_onWrite] 处理，
/// agent 的输出通过 [send] 按行送回客户端。没有真的子进程。
class MemoryAcpLink implements AcpLink {
  MemoryAcpLink(this._onWrite);

  final void Function(Map<String, dynamic> message) _onWrite;
  final StreamController<String> _toClient = StreamController<String>();
  final Completer<int> _exit = Completer<int>();
  bool killed = false;

  @override
  Stream<String> get lines => _toClient.stream;

  @override
  void writeLine(String line) {
    _onWrite(Map<String, dynamic>.from(jsonDecode(line) as Map));
  }

  /// agent 发出一条消息（自动编码成一行）。
  void send(Map<String, dynamic> message) {
    if (!_toClient.isClosed) _toClient.add(jsonEncode(message));
  }

  /// 模拟 agent 进程退出：退出码完成，输出流结束。
  void exit(int code) {
    if (!_exit.isCompleted) _exit.complete(code);
    if (!_toClient.isClosed) unawaited(_toClient.close());
  }

  @override
  Future<int> get exitCode => _exit.future;

  @override
  String get stderrTail => '';

  @override
  void kill() {
    killed = true;
    if (!_toClient.isClosed) unawaited(_toClient.close());
  }
}

/// 一个假的 ACP agent。它会回应 initialize、session/new、session/prompt，
/// 按 [replies] 发出文字片段；[askPermission] 为真时，在第一段文字之后请求一次批准，
/// 等客户端回答后再继续。
class FakeAgent {
  FakeAgent({
    this.name = 'fake-agent',
    this.title,
    this.protocolVersion = 1,
    this.sessionId = 'sess-1',
    this.replies = const ['好的，', '我看到了。'],
    this.askPermission = false,
    this.failInitialize = false,
    this.promptGate,
  }) {
    link = MemoryAcpLink(_onWrite);
  }

  final String name;
  final String? title;
  final int protocolVersion;
  final String sessionId;
  final List<String> replies;
  final bool askPermission;
  final bool failInitialize;
  final Completer<void>? promptGate;

  late final MemoryAcpLink link;

  /// 客户端发来的 cwd（session/new）。
  String? cwd;

  /// 客户端 initialize 时声明的参数（协议版本、能力、客户端信息）。
  Map<String, dynamic>? initializeParams;

  /// 客户端发来的每一条提问（session/prompt 的参数）。
  final List<Map<String, dynamic>> prompts = [];

  /// 客户端对批准请求的回答，例如 `{outcome: selected, optionId: allow}`。
  final List<Map<String, dynamic>> permissionAnswers = [];

  /// 客户端对 agent 请求回的 error（例如不支持的方法）。
  final List<Map<String, dynamic>> errorReplies = [];

  bool cancelled = false;

  final Map<int, Completer<Map<String, dynamic>>> _awaiting = {};
  int _nextRequestId = 1000;

  void _onWrite(Map<String, dynamic> message) {
    final method = message['method'];
    final id = message['id'];
    if (method == null) {
      // 这是客户端对 agent 请求的回复。
      final completer = _awaiting.remove(id);
      if (message['error'] is Map) {
        errorReplies.add(Map<String, dynamic>.from(message['error'] as Map));
      }
      completer?.complete(
        message['result'] is Map
            ? Map<String, dynamic>.from(message['result'] as Map)
            : <String, dynamic>{},
      );
      return;
    }
    final params = message['params'] is Map
        ? Map<String, dynamic>.from(message['params'] as Map)
        : <String, dynamic>{};
    switch (method) {
      case 'initialize':
        initializeParams = params;
        if (failInitialize) {
          _error(id, -32603, 'auth required');
          return;
        }
        _reply(id, {
          'protocolVersion': protocolVersion,
          'agentInfo': {
            'name': name,
            'version': '0.1.0',
            if (title != null) 'title': title,
          },
          'agentCapabilities': {'loadSession': false},
          'authMethods': <Object>[],
        });
      case 'session/new':
        cwd = params['cwd'] as String?;
        _reply(id, {'sessionId': sessionId});
      case 'session/prompt':
        prompts.add(params);
        cancelled = false;
        unawaited(_runPrompt(id));
      case 'session/cancel':
        cancelled = true;
      default:
        if (id != null) _error(id, -32601, '不支持：$method');
    }
  }

  Future<void> _runPrompt(Object? id) async {
    await promptGate?.future;
    var first = true;
    for (final text in replies) {
      if (cancelled) break;
      _update({
        'sessionUpdate': 'agent_message_chunk',
        'content': {'type': 'text', 'text': text},
      });
      if (first && askPermission) {
        first = false;
        _update({
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call-1',
          'title': 'ls -la',
          'kind': 'execute',
          'status': 'pending',
        });
        final reply = await _requestPermission();
        // 客户端的回复是 {outcome: {outcome: 'selected' | 'cancelled', ...}}。
        final inner = reply['outcome'] is Map
            ? Map<String, dynamic>.from(reply['outcome'] as Map)
            : <String, dynamic>{};
        permissionAnswers.add(inner);
        _update({
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'call-1',
          'status': inner['optionId'] == 'allow' ? 'completed' : 'failed',
        });
      }
    }
    _reply(id, {'stopReason': cancelled ? 'cancelled' : 'end_turn'});
  }

  Future<Map<String, dynamic>> _requestPermission() {
    final id = _nextRequestId++;
    final completer = Completer<Map<String, dynamic>>();
    _awaiting[id] = completer;
    link.send({
      'jsonrpc': '2.0',
      'id': id,
      'method': 'session/request_permission',
      'params': {
        'sessionId': sessionId,
        'toolCall': {
          'toolCallId': 'call-1',
          'title': 'ls -la',
          'kind': 'execute',
        },
        'options': [
          {'optionId': 'allow', 'name': '允许一次', 'kind': 'allow_once'},
          {'optionId': 'reject', 'name': '拒绝', 'kind': 'reject_once'},
        ],
      },
    });
    return completer.future;
  }

  /// 主动给客户端发一条 session/update（例如 plan）。
  void notifyUpdate(Map<String, dynamic> update) => _update(update);

  void _update(Map<String, dynamic> update) {
    link.send({
      'jsonrpc': '2.0',
      'method': 'session/update',
      'params': {'sessionId': sessionId, 'update': update},
    });
  }

  void _reply(Object? id, Map<String, dynamic> result) {
    link.send({'jsonrpc': '2.0', 'id': id, 'result': result});
  }

  void _error(Object? id, int code, String message) {
    link.send({
      'jsonrpc': '2.0',
      'id': id,
      'error': {'code': code, 'message': message},
    });
  }

  /// 给 connector 用：交出这个假 agent 的通道，握手在 AcpClient.start 里完成。
  Future<AcpClient> connect(AcpDetected _) => AcpClient.start(link);
}

/// 一个已经找到的假 agent 描述，供测试构造 [AcpDetected]。
AcpDetected fakeDetected({
  String id = 'codex',
  String name = 'Codex',
  String binary = 'codex-acp',
  String? path = '/usr/local/bin/codex-acp',
  bool unverified = false,
}) => AcpDetected(
  AcpAgentSpec(
    id: id,
    name: name,
    binary: binary,
    installHint: 'npm i -g $binary',
    unverified: unverified,
  ),
  path,
);
