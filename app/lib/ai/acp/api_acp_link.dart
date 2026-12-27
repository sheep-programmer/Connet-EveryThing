import 'dart:async';
import 'dart:convert';

import '../ai_client.dart';
import 'acp_agents.dart';
import 'acp_rpc.dart';

/// API 登录的「agent」：不启动子进程，直接用 [AiClient] 调模型服务，但对外说的还是 ACP，
/// 所以对话、取消、断开等逻辑和本机 agent 完全共用。手机上只能走这一条路。
const apiAgentSpec = AcpAgentSpec(
  id: 'api',
  name: 'API 登录',
  binary: '',
  installHint: '',
);

/// API 登录的系统提示。注意它和本机 agent 无关，不能复用 ai_agent.dart 里那套带工具的提示。
const apiSystemPrompt =
    '你是 CET 终端里的助手，只通过文字回答问题。你现在没有工具，不能读取文件，也不能在设备上执行命令；'
    '需要执行的命令直接写出来，由用户自己运行。消息里可能附带终端屏幕的内容，把它当作参考。';

/// 用模型服务假装成一个 ACP agent 的通道，实现 [AcpLink]。
///
/// 客户端写进来的每一行 JSON 在这里处理：initialize、session/new、session/prompt、session/cancel。
/// 模型的回答作为 `session/update` 的文字块发回，再以 `end_turn` 结束这一轮。
/// 没有工具，所以不会有批准请求，也不会请求文件或终端。
class ApiAcpLink implements AcpLink {
  ApiAcpLink({
    required this.client,
    this.title,
    this.systemPrompt = apiSystemPrompt,
    this.maxMessages = 40,
  });

  static const _sessionId = 'api-1';

  final AiClient client;

  /// 界面上显示的名字，例如 `API · model-name`。
  final String? title;
  final String systemPrompt;

  /// 历史里保留的消息条数上限（用户和助手各算一条）。超过就丢最早的整轮。
  final int maxMessages;

  final StreamController<String> _toClient = StreamController<String>();
  final Completer<int> _exit = Completer<int>();
  final List<AiMessage> _turns = [];

  /// 正在等模型回答的那一轮的请求编号；没有在跑时为空。
  Object? _activeId;

  /// 每次开始或取消一轮都会加一。模型迟到的结果凭它识别并丢弃。
  int _generation = 0;
  bool _closed = false;

  @override
  Stream<String> get lines => _toClient.stream;

  @override
  Future<int> get exitCode => _exit.future;

  @override
  String get stderrTail => '';

  @override
  void writeLine(String line) {
    if (_closed) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(line);
    } on FormatException {
      return;
    }
    if (decoded is! Map) return;
    final message = Map<String, dynamic>.from(decoded);
    final method = message['method'];
    // 没有 method 的是客户端对 agent 请求的回复；这里不会向客户端发请求，忽略即可。
    if (method is! String) return;
    final id = message['id'];
    final params = message['params'] is Map
        ? Map<String, dynamic>.from(message['params'] as Map)
        : <String, dynamic>{};

    switch (method) {
      case 'session/cancel':
        _cancel();
      case 'initialize':
        if (id == null) return;
        _reply(id, {
          'protocolVersion': 1,
          'agentInfo': {
            'name': 'api',
            'version': '1.0.0',
            if (title != null) 'title': title,
          },
          'agentCapabilities': {'loadSession': false},
          'authMethods': <Object>[],
        });
      case 'session/new':
        if (id == null) return;
        _turns.clear();
        _reply(id, {'sessionId': _sessionId});
      case 'session/prompt':
        if (id == null) return;
        unawaited(_prompt(id, _textOf(params['prompt'])));
      default:
        if (id != null) {
          _fail(id, AcpRpcError.methodNotFound, '本应用不支持的方法：$method');
        }
    }
  }

  Future<void> _prompt(Object id, String text) async {
    if (text.isEmpty) {
      _fail(id, AcpRpcError.invalidParams, '消息是空的');
      return;
    }
    if (_activeId != null) {
      _fail(id, AcpRpcError.internal, '上一条消息还没有回复完');
      return;
    }
    final gen = ++_generation;
    _activeId = id;
    _turns.add(AiMessage.user(text));
    try {
      final reply = await client.complete([
        AiMessage.system(systemPrompt),
        ..._turns,
      ], const <AiTool>[]);
      // 等待期间被取消或断开：结果丢弃，回复已经在取消时发过了。
      if (gen != _generation) return;
      final answer = (reply.text ?? '').trim();
      _turns.add(AiMessage.assistant(answer));
      _trim();
      _activeId = null;
      if (answer.isNotEmpty) {
        _send({
          'jsonrpc': '2.0',
          'method': 'session/update',
          'params': {
            'sessionId': _sessionId,
            'update': {
              'sessionUpdate': 'agent_message_chunk',
              'content': {'type': 'text', 'text': answer},
            },
          },
        });
      }
      _reply(id, {'stopReason': 'end_turn'});
    } catch (error) {
      if (gen != _generation) return;
      _dropLastUser();
      _activeId = null;
      // 错误信息来自传输层，不带密钥；其它异常只给出文字，不附带堆栈。
      final message = error is AiError ? error.message : '$error';
      _fail(id, AcpRpcError.internal, message);
    }
  }

  /// 取消正在跑的一轮：立刻以 cancelled 结束，模型迟到的结果不再使用。
  void _cancel() {
    final id = _activeId;
    if (id == null) return;
    _activeId = null;
    _generation++;
    _dropLastUser();
    _reply(id, {'stopReason': 'cancelled'});
  }

  void _dropLastUser() {
    if (_turns.isNotEmpty && _turns.last.role == 'user') _turns.removeLast();
  }

  /// 超过上限时从最早的开始丢，但只丢到一条用户消息开头，保证对话从用户一方开始。
  void _trim() {
    if (_turns.length <= maxMessages) return;
    var start = _turns.length - maxMessages;
    while (start < _turns.length && _turns[start].role != 'user') {
      start++;
    }
    _turns.removeRange(0, start);
  }

  void _send(Map<String, dynamic> message) {
    if (!_toClient.isClosed) _toClient.add(jsonEncode(message));
  }

  void _reply(Object id, Map<String, dynamic> result) {
    _send({'jsonrpc': '2.0', 'id': id, 'result': result});
  }

  void _fail(Object id, int code, String message) {
    _send({
      'jsonrpc': '2.0',
      'id': id,
      'error': {'code': code, 'message': message},
    });
  }

  static String _textOf(Object? blocks) {
    if (blocks is! List) return '';
    return [
      for (final block in blocks)
        if (block is Map && block['type'] == 'text' && block['text'] is String)
          block['text'] as String,
    ].join('\n').trim();
  }

  @override
  void kill() {
    if (_closed) return;
    _closed = true;
    _generation++;
    _activeId = null;
    if (!_exit.isCompleted) _exit.complete(0);
    if (!_toClient.isClosed) unawaited(_toClient.close());
  }
}
