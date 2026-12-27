import 'dart:async';

import 'acp_rpc.dart';

/// 一个 agent 会话里发生的事。界面按顺序渲染这些事件。
sealed class AcpEvent {
  const AcpEvent();
}

/// agent 正文的一段文字（流式，可能很多段）。
class AcpTextChunk extends AcpEvent {
  const AcpTextChunk(this.text);
  final String text;
}

/// agent 的思考过程（流式）。界面里要淡一些。
class AcpThoughtChunk extends AcpEvent {
  const AcpThoughtChunk(this.text);
  final String text;
}

/// 一次工具调用的新状态。第一次出现是 tool_call，之后的都是 tool_call_update。
class AcpToolUpdate extends AcpEvent {
  const AcpToolUpdate({
    required this.toolCallId,
    this.title,
    this.kind,
    this.status,
  });

  final String toolCallId;
  final String? title;
  final String? kind;

  /// `pending`、`in_progress`、`completed`、`failed` 之一，agent 没给就是空。
  final String? status;
}

/// agent 的计划清单（每次都是完整的列表）。
class AcpPlanEvent extends AcpEvent {
  const AcpPlanEvent(this.items);
  final List<AcpPlanItem> items;
}

class AcpPlanItem {
  const AcpPlanItem({required this.content, this.status = 'pending'});
  final String content;
  final String status;
}

class AcpPermissionOption {
  const AcpPermissionOption({
    required this.id,
    required this.name,
    this.kind = '',
  });

  final String id;
  final String name;

  /// `allow_once`、`allow_always`、`reject_once`、`reject_always` 之一。
  final String kind;

  bool get isReject => kind.startsWith('reject');
}

/// agent 请求用户批准一次操作。界面展示 [options]，用户选了就调用 [answer]；
/// 不答的话 [cancel] 会让 agent 知道这次没有批准。
class AcpPermissionRequest extends AcpEvent {
  AcpPermissionRequest._({
    required this.toolCallId,
    required this.title,
    required this.kind,
    required this.options,
    required this._onResolve,
  });

  final String toolCallId;
  final String? title;
  final String? kind;
  final List<AcpPermissionOption> options;
  final void Function(Map<String, dynamic> outcome) _onResolve;

  bool _resolved = false;
  String? _chosenOptionId;

  bool get resolved => _resolved;

  /// 用户选的选项编号；取消或还没选时为空。
  String? get chosenOptionId => _chosenOptionId;

  /// 用户选了 [optionId]。已经答过就忽略。
  void answer(String optionId) {
    if (_resolved) return;
    _chosenOptionId = optionId;
    _resolved = true;
    _onResolve({'outcome': 'selected', 'optionId': optionId});
  }

  /// 取消：agent 收到的是「没有批准」。
  void cancel() {
    if (_resolved) return;
    _resolved = true;
    _onResolve({'outcome': 'cancelled'});
  }
}

/// 一个已经连上的 agent 进程。负责初始化握手、开会话、收发消息。
class AcpClient {
  AcpClient._(this.link);

  /// 本实现支持的 ACP 协议版本。agent 返回别的版本就拒绝连接。
  static const protocolVersion = 1;

  final AcpLink link;
  late final AcpRpc _rpc;
  final Map<String, AcpSession> _sessions = {};
  final Completer<String> _closedWhy = Completer<String>();
  String? _closedReason;

  /// agent 自己报告的名字和版本，例如 `{name: codex-acp, version: ...}`。
  Map<String, dynamic> agentInfo = const {};

  /// agent 要求的登录方式（如果有）。
  List<Map<String, dynamic>> authMethods = const [];

  /// agent 支持哪些能力，原样保存。
  Map<String, dynamic> agentCapabilities = const {};

  /// 界面上显示的 agent 名字。
  String get agentName {
    final title = agentInfo['title'];
    final name = agentInfo['name'];
    if (title is String && title.isNotEmpty) return title;
    if (name is String && name.isNotEmpty) return name;
    return 'agent';
  }

  bool get isClosed => _closedReason != null;

  /// 连接结束时完成，内容是原因（进程退出、连接断开、主动关闭）。
  Future<String> get closed => _closedWhy.future;

  /// 启动握手：initialize。失败时抛出 [AcpError]，并且关掉进程。
  static Future<AcpClient> start(
    AcpLink link, {
    String clientName = 'CET',
    String clientVersion = '1.0.0',
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final client = AcpClient._(link);
    client._rpc = AcpRpc(
      input: link.lines,
      output: link.writeLine,
      onRequest: client._onRequest,
      onNotification: client._onNotification,
    );
    unawaited(client._rpc.closed.then(client._shutdown));
    unawaited(
      link.exitCode.then(
        (code) => client._shutdown('agent 已退出（退出码 $code）'),
        onError: (Object _) => client._shutdown('agent 已退出'),
      ),
    );

    try {
      final result = await client._rpc.request(
        'initialize',
        params: {
          'protocolVersion': protocolVersion,
          'clientCapabilities': {
            'fs': {'readTextFile': false, 'writeTextFile': false},
            'terminal': false,
          },
          'clientInfo': {'name': clientName, 'version': clientVersion},
        },
        timeout: timeout,
      );
      final version = result['protocolVersion'];
      if (version != protocolVersion) {
        throw AcpError('这个 agent 使用 ACP 协议 $version，本应用只支持 $protocolVersion');
      }
      client.agentInfo = _mapOf(result['agentInfo']);
      client.agentCapabilities = _mapOf(result['agentCapabilities']);
      final methods = result['authMethods'];
      client.authMethods = methods is List
          ? [
              for (final m in methods)
                if (m is Map) Map<String, dynamic>.from(m),
            ]
          : const [];
      return client;
    } on AcpError catch (error) {
      client._shutdown('握手失败');
      link.kill();
      throw AcpError(_withStderr(error.message, link.stderrTail));
    } on AcpRpcError catch (error) {
      client._shutdown('握手失败');
      link.kill();
      throw AcpError(
        _withStderr('和 agent 握手失败：${error.message}', link.stderrTail),
      );
    }
  }

  /// 新开一个会话，工作目录必须是绝对路径。
  Future<AcpSession> newSession({required String cwd}) async {
    _ensureOpen();
    final Map<String, dynamic> result;
    try {
      result = await _rpc.request(
        'session/new',
        params: {'cwd': cwd, 'mcpServers': <Object>[]},
        timeout: const Duration(seconds: 45),
      );
    } on AcpRpcError catch (error) {
      throw AcpError('新建会话失败：${error.message}');
    }
    final id = result['sessionId'];
    if (id is! String || id.isEmpty) {
      throw const AcpError('agent 没有返回会话编号');
    }
    final session = AcpSession._(this, id);
    _sessions[id] = session;
    return session;
  }

  /// 结束连接并杀掉 agent 进程。
  Future<void> close() async {
    _shutdown('已断开 agent');
    link.kill();
  }

  void _ensureOpen() {
    final reason = _closedReason;
    if (reason != null) throw AcpError(reason);
  }

  void _shutdown(String reason) {
    if (_closedReason != null) return;
    _closedReason = reason;
    for (final session in _sessions.values.toList()) {
      session._finish();
    }
    _sessions.clear();
    if (!_closedWhy.isCompleted) _closedWhy.complete(reason);
    unawaited(_rpc.close());
  }

  void _onNotification(String method, Map<String, dynamic> params) {
    if (method != 'session/update') return;
    final session = _sessionFor(params['sessionId']);
    session?._handleUpdate(params['update']);
  }

  Future<Object?> _onRequest(String method, Map<String, dynamic> params) async {
    if (method == 'session/request_permission') {
      final session = _sessionFor(params['sessionId']);
      if (session == null) {
        throw const AcpRpcError(AcpRpcError.invalidParams, '未知的会话');
      }
      return session._askPermission(params);
    }
    throw AcpRpcError(
      AcpRpcError.methodNotFound,
      '本应用不支持的方法：$method',
    );
  }

  AcpSession? _sessionFor(Object? id) => id is String ? _sessions[id] : null;

  static Map<String, dynamic> _mapOf(Object? raw) =>
      raw is Map ? Map<String, dynamic>.from(raw) : const {};

  static String _withStderr(String message, String stderr) {
    final tail = stderr.trim();
    if (tail.isEmpty) return message;
    final lines = tail.split('\n');
    final last = lines.last.trim();
    return '$message（$last）';
  }
}

/// 一个会话。[events] 是广播流；[prompt] 发一条消息并等它结束。
class AcpSession {
  AcpSession._(this._client, this.id);

  final AcpClient _client;
  final String id;
  final StreamController<AcpEvent> _events =
      StreamController<AcpEvent>.broadcast();
  final List<AcpPermissionRequest> _pendingPermissions = [];
  bool _busy = false;

  Stream<AcpEvent> get events => _events.stream;

  /// 上一条消息还没有结束。
  bool get busy => _busy;

  /// 发一条用户消息，返回 stopReason（例如 `end_turn`、`cancelled`）。
  /// 上一条还没结束时抛出 [AcpError]。
  Future<String> prompt(String text) async {
    if (_busy) throw const AcpError('上一条消息还没有回复完');
    _busy = true;
    try {
      final result = await _client._rpc.request(
        'session/prompt',
        params: {
          'sessionId': id,
          'prompt': [
            {'type': 'text', 'text': text},
          ],
        },
      );
      final stop = result['stopReason'];
      return stop is String ? stop : 'end_turn';
    } on AcpRpcError catch (error) {
      throw AcpError(error.message);
    } finally {
      _busy = false;
      for (final request in _pendingPermissions.toList()) {
        request.cancel();
      }
    }
  }

  /// 中止当前这一轮：告诉 agent，并把还没答的批准请求都当作取消。
  void cancel() {
    if (!_busy) return;
    _client._rpc.notify('session/cancel', params: {'sessionId': id});
    for (final request in _pendingPermissions.toList()) {
      request.cancel();
    }
  }

  void _handleUpdate(Object? raw) {
    if (raw is! Map) return;
    final update = Map<String, dynamic>.from(raw);
    switch (update['sessionUpdate']) {
      case 'agent_message_chunk':
        final text = _chunkText(update['content']);
        if (text != null) _emit(AcpTextChunk(text));
      case 'agent_thought_chunk':
        final text = _chunkText(update['content']);
        if (text != null) _emit(AcpThoughtChunk(text));
      case 'tool_call':
      case 'tool_call_update':
        final toolCallId = update['toolCallId'];
        if (toolCallId is! String) return;
        _emit(
          AcpToolUpdate(
            toolCallId: toolCallId,
            title: _string(update['title']),
            kind: _string(update['kind']),
            status: _string(update['status']),
          ),
        );
      case 'plan':
      case 'plan_update':
        final entries = update['entries'];
        if (entries is! List) return;
        _emit(
          AcpPlanEvent([
            for (final e in entries)
              if (e is Map)
                AcpPlanItem(
                  content: _string(e['content']) ?? '',
                  status: _string(e['status']) ?? 'pending',
                ),
          ]),
        );
    }
  }

  Future<Map<String, dynamic>> _askPermission(Map<String, dynamic> params) {
    final toolCall = params['toolCall'] is Map
        ? Map<String, dynamic>.from(params['toolCall'] as Map)
        : <String, dynamic>{};
    final rawOptions = params['options'];
    final options = <AcpPermissionOption>[
      if (rawOptions is List)
        for (final o in rawOptions)
          if (o is Map && o['optionId'] is String)
            AcpPermissionOption(
              id: o['optionId'] as String,
              name: _string(o['name']) ?? '选项',
              kind: _string(o['kind']) ?? '',
            ),
    ];
    final completer = Completer<Map<String, dynamic>>();
    late final AcpPermissionRequest request;
    request = AcpPermissionRequest._(
      toolCallId: _string(toolCall['toolCallId']) ?? '',
      title: _string(toolCall['title']),
      kind: _string(toolCall['kind']),
      options: options,
      onResolve: (outcome) {
        _pendingPermissions.remove(request);
        if (!completer.isCompleted) {
          completer.complete({'outcome': outcome});
        }
      },
    );
    _pendingPermissions.add(request);
    _emit(request);
    return completer.future;
  }

  void _finish() {
    for (final request in _pendingPermissions.toList()) {
      request.cancel();
    }
    if (!_events.isClosed) _events.close();
  }

  void _emit(AcpEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  static String? _chunkText(Object? content) {
    if (content is! Map || content['type'] != 'text') return null;
    final text = content['text'];
    return text is String && text.isNotEmpty ? text : null;
  }

  static String? _string(Object? value) =>
      value is String && value.isNotEmpty ? value : null;
}
