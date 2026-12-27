import 'dart:async';
import 'dart:convert';

/// 启动或连接 agent 失败：找不到程序、进程提前退出、协议版本不对等。界面直接显示 [message]。
class AcpError implements Exception {
  const AcpError(this.message);

  final String message;

  @override
  String toString() => message;
}

/// agent 返回的 JSON-RPC 错误，或者连接在请求返回之前断开。
class AcpRpcError implements Exception {
  const AcpRpcError(this.code, this.message, {this.data});

  static const methodNotFound = -32601;
  static const invalidParams = -32602;
  static const internal = -32603;
  static const closed = -32000;

  final int code;
  final String message;
  final Object? data;

  @override
  String toString() => message;
}

/// 一个 agent 进程的字节通道，按行收发 JSON。真实实现是子进程的 stdin/stdout，测试里是内存流。
abstract interface class AcpLink {
  /// agent 输出的每一行（不含换行）。
  Stream<String> get lines;

  /// 向 agent 写一行（会自动补换行）。
  void writeLine(String line);

  /// 进程退出码；内存实现可以永远不完成。
  Future<int> get exitCode;

  /// stderr 最后的一段文字，用于连接失败时给用户看原因。
  String get stderrTail;

  /// 结束进程。
  void kill();
}

/// agent 发来的请求。返回值作为 result 回复；抛出 [AcpRpcError] 则回复 error。
typedef AcpRequestHandler =
    Future<Object?> Function(String method, Map<String, dynamic> params);

/// agent 发来的通知（没有 id，不需要回复）。
typedef AcpNotificationHandler =
    void Function(String method, Map<String, dynamic> params);

/// JSON-RPC 2.0 收发：给请求配编号、把回复交回对应的调用方，并处理 agent 反过来发的请求和通知。
///
/// 每行一个 JSON 对象。解析不了的行交给 [onBadLine]，然后跳过，不影响后面的消息。
class AcpRpc {
  AcpRpc({
    required Stream<String> input,
    required this.output,
    this.onRequest,
    this.onNotification,
    this.onBadLine,
  }) {
    _subscription = input.listen(
      _onLine,
      onDone: () => _shutdown('agent 连接已断开'),
      onError: (Object error, StackTrace _) => _shutdown('agent 连接出错：$error'),
    );
  }

  /// 把一行 JSON 写给 agent（不含换行）。
  final void Function(String json) output;
  final AcpRequestHandler? onRequest;
  final AcpNotificationHandler? onNotification;
  final void Function(String line)? onBadLine;

  late final StreamSubscription<String> _subscription;
  final Map<int, Completer<Map<String, dynamic>>> _pending = {};
  final Completer<String> _closedCompleter = Completer<String>();
  int _nextId = 1;
  bool _closed = false;

  bool get isClosed => _closed;

  /// 通道结束时完成，内容是原因。
  Future<String> get closed => _closedCompleter.future;

  /// 发一个请求并等回复。[timeout] 为空则一直等，直到回复或连接断开。
  Future<Map<String, dynamic>> request(
    String method, {
    Map<String, dynamic>? params,
    Duration? timeout,
  }) {
    if (_closed) {
      return Future.error(const AcpRpcError(AcpRpcError.closed, 'agent 连接已关闭'));
    }
    final id = _nextId++;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    try {
      _send({
        'jsonrpc': '2.0',
        'id': id,
        'method': method,
        'params': params ?? <String, dynamic>{},
      });
    } catch (error) {
      _pending.remove(id);
      return Future.error(
        AcpRpcError(AcpRpcError.closed, '发送给 agent 失败：$error'),
      );
    }
    if (timeout == null) return completer.future;
    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _pending.remove(id);
        throw AcpRpcError(AcpRpcError.internal, '$method 超时，agent 没有回应');
      },
    );
  }

  /// 发一个通知（不等回复）。连接已断开时静默忽略。
  void notify(String method, {Map<String, dynamic>? params}) {
    if (_closed) return;
    _send({
      'jsonrpc': '2.0',
      'method': method,
      'params': params ?? <String, dynamic>{},
    });
  }

  /// 关闭收发。还在等的请求全部以 [AcpRpcError] 失败。
  Future<void> close() async {
    _shutdown('agent 连接已关闭');
    await _subscription.cancel();
  }

  void _send(Map<String, dynamic> message) => output(jsonEncode(message));

  void _onLine(String line) {
    final text = line.trim();
    if (text.isEmpty) return;
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      decoded = null;
    }
    if (decoded is! Map) {
      onBadLine?.call(text);
      return;
    }
    final message = Map<String, dynamic>.from(decoded);
    final method = message['method'];
    if (method is String) {
      final params = _paramsOf(message['params']);
      final id = message['id'];
      if (id != null) {
        unawaited(_answer(id, method, params));
      } else {
        onNotification?.call(method, params);
      }
      return;
    }
    if (message.containsKey('id') && message['id'] is int) {
      _complete(message);
      return;
    }
    onBadLine?.call(text);
  }

  void _complete(Map<String, dynamic> response) {
    final completer = _pending.remove(response['id'] as int);
    // 超时之后才到的回复：调用方已经走了，忽略。
    if (completer == null || completer.isCompleted) return;
    final error = response['error'];
    if (error is Map) {
      completer.completeError(
        AcpRpcError(
          error['code'] is int ? error['code'] as int : AcpRpcError.internal,
          error['message'] is String
              ? error['message'] as String
              : '未知错误',
          data: error['data'],
        ),
      );
      return;
    }
    final result = response['result'];
    completer.complete(
      result is Map ? Map<String, dynamic>.from(result) : <String, dynamic>{},
    );
  }

  Future<void> _answer(Object id, String method, Map<String, dynamic> params) async {
    final handler = onRequest;
    if (handler == null) {
      _writeSafely(_errorReply(id, AcpRpcError.methodNotFound, '不支持的方法：$method'));
      return;
    }
    Map<String, dynamic> reply;
    try {
      final result = await handler(method, params);
      reply = {'jsonrpc': '2.0', 'id': id, 'result': result ?? <String, dynamic>{}};
    } on AcpRpcError catch (error) {
      reply = _errorReply(id, error.code, error.message, data: error.data);
    } catch (error) {
      reply = _errorReply(id, AcpRpcError.internal, '$error');
    }
    _writeSafely(reply);
  }

  Map<String, dynamic> _errorReply(
    Object id,
    int code,
    String message, {
    Object? data,
  }) => {
    'jsonrpc': '2.0',
    'id': id,
    'error': {
      'code': code,
      'message': message,
      'data': ?data,
    },
  };

  /// 回复写不出去（连接已经断了）就算了，断开本身会由 [_shutdown] 处理。
  void _writeSafely(Map<String, dynamic> message) {
    if (_closed) return;
    try {
      _send(message);
    } catch (_) {}
  }

  void _shutdown(String reason) {
    if (_closed) return;
    _closed = true;
    final waiting = _pending.values.toList();
    _pending.clear();
    for (final completer in waiting) {
      if (!completer.isCompleted) {
        completer.completeError(AcpRpcError(AcpRpcError.closed, reason));
      }
    }
    if (!_closedCompleter.isCompleted) _closedCompleter.complete(reason);
  }

  static Map<String, dynamic> _paramsOf(Object? raw) =>
      raw is Map ? Map<String, dynamic>.from(raw) : <String, dynamic>{};
}
