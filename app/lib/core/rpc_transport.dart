import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'protocol.dart';

const maxRpcFrame = 2 * 1024 * 1024;
const rpcDeadline = Duration(seconds: 35);

Future<String> readSmallFile(String path, int limit) async {
  final file = File(path);
  if (await file.length() > limit) throw const FormatException('配置文件超出大小限制');
  final bytes = await file
      .openRead(0, limit + 1)
      .fold<BytesBuilder>(BytesBuilder(), (b, chunk) => b..add(chunk));
  if (bytes.length > limit) throw const FormatException('配置文件超出大小限制');
  return utf8.decode(bytes.takeBytes());
}

/// 记住一次文件内容，并用「修改时间 + 大小 + 短 TTL」判断是否还能用。
/// RPC 调用很频繁（终端轮询一秒几十次），没必要每次都重读凭据文件。
class _CachedText {
  static const _maxAge = Duration(seconds: 2);
  String? _path;
  DateTime? _modified;
  int? _size;
  DateTime? _readAt;
  String? _value;

  Future<String> read(String path, int limit) async {
    final stat = await File(path).stat();
    final fresh =
        _value != null &&
        _path == path &&
        _modified == stat.modified &&
        _size == stat.size &&
        _readAt != null &&
        DateTime.now().difference(_readAt!) < _maxAge;
    if (fresh) return _value!;
    final value = await readSmallFile(path, limit);
    _path = path;
    _modified = stat.modified;
    _size = stat.size;
    _readAt = DateTime.now();
    _value = value;
    return value;
  }
}

abstract class RpcTransport {
  final String _prefix = List.generate(
    16,
    (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  int _sequence = 0;
  String nextId() => 'ui-$_prefix-${_sequence++}';
  Future<CmdResult> call(Map<String, Object?> action);
  Future<void> close();
}

/// Mobile clients run Rust QUIC inside the app. No executable or child process is
/// involved; native handles are owned by this transport and the Flutter engine.
class _MobileRpcSession {
  final Map<String, Completer<CmdResult>> pending = {};
  Future<int>? opening;
  Future<void>? closing;
  Future<void>? releasing;
  int? handle;
  bool retired = false;
}

class MobileRpcTransport extends RpcTransport {
  MobileRpcTransport(Map<String, Object?> config, {this.deadline = rpcDeadline})
    : config = Map.unmodifiable(config);

  static const _channel = MethodChannel('dev.cet.cet_app/mesh_client');
  final Map<String, Object?> config;
  final Duration deadline;
  final Set<_MobileRpcSession> _sessions = {};
  _MobileRpcSession? _session;
  Future<void>? _closing;
  bool _closed = false;

  Future<int> _open(_MobileRpcSession session) async {
    // Always observe the original future, including after its deadline: an open
    // that finishes after disposal must still release its native handle.
    final handle = await _channel.invokeMethod<int>('open', config);
    if (handle == null || handle <= 0) throw StateError('invalid handle');
    session.handle = handle;
    if (_closed || session.retired) {
      await _release(session, handle);
      throw StateError('closed');
    }
    return handle;
  }

  Future<void> _send(
    _MobileRpcSession session,
    String id,
    String request,
  ) async {
    try {
      final handle = await (session.opening ??= _open(
        session,
      )).timeout(deadline);
      if (_closed || session.retired || !session.pending.containsKey(id)) {
        return;
      }
      final response = await _channel.invokeMethod<String>('call', {
        'handle': handle,
        'request': request,
      });
      if (_closed || session.retired || !session.pending.containsKey(id)) {
        return;
      }
      if (response == null || utf8.encode(response).length > maxRpcFrame) {
        throw const FormatException('invalid frame');
      }
      final decoded = jsonDecode(response) as Json;
      if (decoded['id'] != id) {
        throw const FormatException('unexpected response id');
      }
      final result = CmdResult.fromJson(decoded);
      session.pending.remove(id)?.complete(result);
      if (result.errorCode == 'closed' || result.errorCode == 'transport') {
        unawaited(_retire(session, _interrupted()));
      }
    } catch (_) {
      // Native errors may contain credential paths; never reflect their text.
      unawaited(_retire(session, _interrupted()));
    }
  }

  @override
  Future<CmdResult> call(Map<String, Object?> action) async {
    if (_closed) return CmdResult.error('closed', '连接已关闭');
    if ((_session?.pending.length ?? 0) >= 16) {
      return CmdResult.error('busy', '请求过多');
    }
    final id = nextId();
    late final String request;
    try {
      request = jsonEncode({...action, 'id': id}..remove('token'));
      if (utf8.encode(request).length > maxRpcFrame) {
        return CmdResult.error('too_large', '请求超过 2 MiB');
      }
    } catch (_) {
      return CmdResult.error('invalid_argument', '请求格式无效');
    }
    final result = Completer<CmdResult>();
    final session = _session ??= _MobileRpcSession();
    _sessions.add(session);
    // Reserve before awaiting open so concurrent startup cannot bypass the cap.
    session.pending[id] = result;
    unawaited(_send(session, id, request));
    try {
      return await result.future.timeout(
        deadline,
        onTimeout: () {
          // Retire only this session. A later poll/manual retry can open a new
          // native handle; this failed write's future is completed exactly once
          // and its request is never enqueued on the replacement session.
          unawaited(_retire(session, _interrupted()));
          return CmdResult.error('transport', 'QUIC 调用超时；写操作不会自动重试');
        },
      );
    } finally {
      session.pending.remove(id);
    }
  }

  static CmdResult _interrupted() =>
      CmdResult.error('transport', 'QUIC 调用未完成；请核对状态后再执行写操作');

  Future<void> _release(_MobileRpcSession session, int handle) =>
      session.releasing ??= () async {
        try {
          await _channel
              .invokeMethod<void>('close', {'handle': handle})
              .timeout(deadline);
        } catch (_) {
          // Engine teardown also owns all remaining handles.
        }
      }();

  @override
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    await Future.wait([
      for (final session in _sessions.toList())
        _retire(session, CmdResult.error('closed', '连接已关闭')),
    ]);
  }

  Future<void> _retire(_MobileRpcSession session, CmdResult reason) =>
      session.closing ??= _disposeSession(session, reason);

  Future<void> _disposeSession(
    _MobileRpcSession session,
    CmdResult reason,
  ) async {
    session.retired = true;
    if (identical(_session, session)) _session = null;
    for (final pending in session.pending.values) {
      pending.complete(reason);
    }
    session.pending.clear();
    try {
      await session.opening?.timeout(deadline);
    } catch (_) {
      // _open releases a handle that arrives after this bounded wait.
    }
    final handle = session.handle;
    if (handle != null) await _release(session, handle);
    _sessions.remove(session);
  }
}

class LocalRpcTransport extends RpcTransport {
  LocalRpcTransport(this.dataDir, {this.tokenFile});
  final String dataDir;
  final String? tokenFile;
  final Set<Socket> _sockets = {};
  final _metadata = _CachedText();
  final _token = _CachedText();
  int _active = 0;
  bool _closed = false;

  @override
  Future<CmdResult> call(Map<String, Object?> action) async {
    if (_closed) return CmdResult.error('closed', '连接已关闭');
    if (_active >= 16) return CmdResult.error('busy', '请求过多，请稍后重试');
    _active++;
    Socket? socket;
    try {
      final metadata =
          jsonDecode(await _metadata.read('$dataDir/daemon.json', 4096)) as Map;
      if (metadata['protocol'] != kProtocolVersion) {
        throw const FormatException('daemon 协议版本不匹配');
      }
      final uri = Uri.parse('tcp://${metadata['listen']}');
      final address = InternetAddress.tryParse(
        uri.host.replaceAll(RegExp(r'[\[\]]'), ''),
      );
      if (address == null || !address.isLoopback || !uri.hasPort) {
        throw const FormatException('明文 RPC 仅允许 loopback 地址');
      }
      final token = (await _token.read(
        tokenFile ?? '$dataDir/owner.token',
        128,
      )).trim();
      if (!RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(token)) {
        throw const FormatException('令牌文件格式错误');
      }
      final id = nextId();
      final bytes = utf8.encode(
        jsonEncode({...action, 'id': id, 'token': token}),
      );
      if (bytes.length > maxRpcFrame) {
        return CmdResult.error('too_large', '请求超过 2 MiB');
      }
      socket = await Socket.connect(
        address,
        uri.port,
        timeout: const Duration(seconds: 5),
      );
      if (_closed) {
        socket.destroy();
        return CmdResult.error('closed', '连接已关闭');
      }
      _sockets.add(socket);
      final result = Completer<CmdResult>();
      final buffer = BytesBuilder();
      int? expected;
      final responseFuture = result.future
          .timeout(rpcDeadline)
          .catchError(
            (Object _) =>
                CmdResult.error('transport', 'daemon 响应未完成；写操作不会自动重试'),
          );
      socket.listen(
        (chunk) {
          if (result.isCompleted) return;
          try {
            buffer.add(chunk);
            if (buffer.length > maxRpcFrame + 4) {
              throw const FormatException('响应帧过大');
            }
            final data = buffer.toBytes();
            if (expected == null && data.length >= 4) {
              expected = ByteData.sublistView(data, 0, 4).getUint32(0);
              if (expected! < 1 || expected! > maxRpcFrame) {
                throw const FormatException('响应长度无效');
              }
            }
            if (expected != null && data.length >= expected! + 4) {
              if (data.length != expected! + 4) {
                throw const FormatException('响应包含额外数据');
              }
              final response = jsonDecode(utf8.decode(data.sublist(4))) as Json;
              if (response['id'] != id) {
                throw const FormatException('响应 ID 不匹配');
              }
              result.complete(CmdResult.fromJson(response));
            }
          } catch (e) {
            result.completeError(e);
          }
        },
        onError: (Object error) {
          if (!result.isCompleted) result.completeError(error);
        },
        onDone: () {
          if (!result.isCompleted) {
            result.completeError(const FormatException('连接提前关闭'));
          }
        },
      );
      final header = ByteData(4)..setUint32(0, bytes.length);
      socket.add(header.buffer.asUint8List());
      socket.add(bytes);
      await socket.flush();
      return await responseFuture;
    } catch (_) {
      // Do not reflect request contents or credential paths in UI errors.
      return CmdResult.error('transport', 'daemon 连接失败：请检查服务、协议版本与凭据文件');
    } finally {
      _active--;
      if (socket != null) {
        _sockets.remove(socket);
        socket.destroy();
      }
    }
  }

  @override
  Future<void> close() async {
    _closed = true;
    for (final socket in _sockets) {
      socket.destroy();
    }
    _sockets.clear();
  }
}

/// Uses Rust's QUIC implementation; the UI never implements a second crypto stack.
class StdioRpcTransport extends RpcTransport {
  StdioRpcTransport(
    this.executable,
    this.arguments, {
    this.deadline = rpcDeadline,
  });
  final String executable;
  final List<String> arguments;
  final Duration deadline;
  Process? _process;
  Future<void>? _starting;
  final Map<String, Completer<CmdResult>> _pending = {};
  bool _closed = false;

  @visibleForTesting
  int get pendingCount => _pending.length;

  Future<void> _start() async {
    if (_process != null) return;
    if (_starting != null) return _starting;
    final starting = _spawn();
    _starting = starting;
    try {
      await starting;
    } finally {
      _starting = null;
    }
  }

  Future<void> _spawn() async {
    if (_closed) throw StateError('closed');
    final process = await Process.start(executable, [
      ...arguments,
      'rpc-stdio',
    ], runInShell: false);
    if (_closed) {
      process.kill();
      throw StateError('closed');
    }
    _process = process;
    final buffer = BytesBuilder();
    process.stderr.listen(
      (_) {},
    ); // Drain, never mix diagnostics with protocol.
    process.stdout.listen(
      (chunk) {
        if (_process != process) return;
        try {
          var start = 0;
          for (var i = 0; i < chunk.length; i++) {
            if (chunk[i] != 10) continue;
            buffer.add(chunk.sublist(start, i));
            if (buffer.length >= maxRpcFrame) {
              throw const FormatException('frame too large');
            }
            final json = jsonDecode(utf8.decode(buffer.takeBytes())) as Json;
            final decoded = CmdResult.fromJson(json);
            final pending = _pending.remove(json['id']);
            if (pending == null) {
              throw const FormatException('unexpected response id');
            }
            pending.complete(decoded);
            start = i + 1;
          }
          buffer.add(chunk.sublist(start));
          if (buffer.length >= maxRpcFrame) {
            throw const FormatException('frame too large');
          }
        } catch (_) {
          _fail(process);
        }
      },
      onError: (_) => _fail(process),
      onDone: () => _fail(process),
    );
    unawaited(process.exitCode.then((_) => _fail(process)));
  }

  void _fail(Process process) {
    if (_process != process) return;
    _process = null;
    process.kill();
    for (final pending in _pending.values) {
      pending.complete(CmdResult.error('transport', 'QUIC 桥接已断开；写操作不会自动重试'));
    }
    _pending.clear();
  }

  @override
  Future<CmdResult> call(Map<String, Object?> action) async {
    if (_closed) return CmdResult.error('closed', '连接已关闭');
    if (_pending.length >= 16) return CmdResult.error('busy', '请求过多');
    final id = nextId();
    final line = '${jsonEncode({...action, 'id': id})}\n';
    if (utf8.encode(line).length > maxRpcFrame) {
      return CmdResult.error('too_large', '请求过大');
    }
    Process? process;
    try {
      await _start();
      process = _process;
      if (process == null) throw StateError('QUIC 桥接进程已退出');
      if (_pending.length >= 16) return CmdResult.error('busy', '请求过多');
      final result = Completer<CmdResult>();
      _pending[id] = result;
      process.stdin.write(line);
      await process.stdin.flush();
      return await result.future.timeout(deadline);
    } catch (_) {
      if (process != null) _fail(process);
      return CmdResult.error('transport', 'QUIC 调用未完成；请核对状态后再执行写操作');
    } finally {
      // Timeout and process-exit callbacks can race with the response. Never
      // leave a dead request occupying the bounded concurrency window.
      _pending.remove(id);
    }
  }

  @override
  Future<void> close() async {
    _closed = true;
    final process = _process;
    if (process == null) return;
    _fail(process);
    // _fail completes all pending calls immediately, but the OS process may
    // still be winding down. Await it so disposing a mesh does not leave a
    // live rpc-stdio child behind between tests or app restarts.
    try {
      await process.exitCode.timeout(const Duration(seconds: 2));
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      try {
        await process.exitCode.timeout(const Duration(seconds: 1));
      } on TimeoutException {
        // The process is detached or already gone; there is no safe retry for
        // an in-flight write, so closing the transport remains best effort.
      }
    } catch (_) {
      // Process.exitCode can complete with an OS error while it is closing.
    }
  }
}
