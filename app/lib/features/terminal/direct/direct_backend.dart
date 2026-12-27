import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/services.dart' show MethodChannel, PlatformException;
import 'package:libserialport/libserialport.dart';

import '../terminal_backend.dart';
import 'profiles.dart';
import 'sftp_io.dart' show DownloadOrigin;
import 'socket_tools.dart';

typedef AskSecret = Future<String?> Function(Host host, String prompt);
typedef ApproveKey = Future<bool> Function(
  Host host,
  String algorithm,
  String fingerprint,
);

enum TunnelKind { local, remote, dynamic }

class Tunnel {
  Tunnel(this.kind, this.destination, this.handle);
  final TunnelKind kind;
  final String destination;
  final SSHPortForward handle;
}

class SecureLink {
  final _chain = <SSHClient>[];
  late final DownloadOrigin _origin;
  DownloadOrigin get origin => _origin;
  final tunnels = <Tunnel>[];
  SSHClient get client => _chain.last;
  bool _closed = false;
  bool get closed => _closed || _chain.isEmpty || client.isClosed;
  static Future<SecureLink> connect(
    Host host,
    Book book,
    AskSecret secret,
    ApproveKey trust,
  ) async {
    host.validate();
    final link = SecureLink();
    try {
      String? verified;
      final hops = parseJumps(host.jumps, host.user);
      for (final entry in [...hops, host]) {
        final jump = entry != host;
        final stored = book.hosts
            .where(
              (h) =>
                  h.wire == Wire.ssh &&
                  h.pin == entry.pin &&
                  h.user == entry.user,
            )
            .firstOrNull;
        final h = jump ? (stored ?? entry) : host;
        if (jump && h.pin == host.pin) {
          throw const FormatException('跳板路径包含目标自身');
        }
        List<SSHIdentity>? ids;
        if (h.login == Login.key) {
          final key = File(expandHome(h.keyPath));
          if (await key.length() > 1024 * 1024) {
            throw const FormatException('私钥文件过大');
          }
          final pem = await key.readAsString();
          final password = SSHKeyPair.isEncryptedPem(pem)
              ? await secret(h, '私钥口令')
              : null;
          if (password == null && SSHKeyPair.isEncryptedPem(pem)) {
            throw StateError('已取消解锁');
          }
          ids = await Isolate.run(() => SSHKeyPair.fromPem(pem, password));
        } else if (h.login == Login.agent) {
          ids = await agentIdentities();
        }
        final socket = link._chain.isEmpty
            ? await dial(h, host.proxy)
            : await link.client
                  .forwardLocal(h.host, h.port)
                  .timeout(const Duration(seconds: 15));
        String? blocked;
        try {
          final ssh = SSHClient(
            socket,
            username: h.user,
            identities: ids,
            handshakeTimeout: const Duration(seconds: 90),
            authTimeout: const Duration(minutes: 2),
            keepAliveInterval: const Duration(seconds: 20),
            onVerifyHostKey: (type, raw) async {
              final fp = utf8.decode(raw);
              if (!jump) verified = fp;
              final saved = book.pins[h.pin];
              if (saved == fp) return true;
              if (saved != null) {
                blocked = '${h.pin} 主机指纹已变化。已阻止连接，请先向管理员核实。';
                return false;
              }
              if (!await trust(h, type, fp)) {
                blocked = '未信任主机指纹';
                return false;
              }
              final current = book.pins[h.pin];
              if (current != null) return current == fp;
              book.pins[h.pin] = fp;
              try {
                book.save();
              } catch (_) {
                book.pins.remove(h.pin);
                blocked = '无法保存主机指纹';
                return false;
              }
              return true;
            },
            onPasswordRequest: h.login == Login.password
                ? () => secret(h, '登录密码')
                : null,
            onUserInfoRequest: (request) async {
              if (request.prompts.length > 5) return null;
              final answers = <String>[];
              for (final p in request.prompts) {
                final value = await secret(h, p.promptText);
                if (value == null) return null;
                answers.add(value);
              }
              return answers;
            },
          );
          link._chain.add(ssh);
          ssh.done.ignore();
          await ssh.authenticated;
        } catch (e) {
          socket.destroy();
          if (blocked != null) throw StateError(blocked!);
          rethrow;
        }
      }
      final fingerprint = verified;
      if (fingerprint == null ||
          fingerprint.isEmpty ||
          book.pins[host.pin] != fingerprint) {
        throw StateError('无法确认服务器身份');
      }
      link._origin = (
        host: host.pin,
        user: host.user,
        fingerprint: fingerprint,
      );
      return link;
    } catch (_) {
      await link.close();
      rethrow;
    }
  }

  Future<Tunnel> forward(
    TunnelKind kind,
    int port,
    String target,
    int dest,
  ) async {
    if (closed) throw StateError('连接已关闭');
    checkedPort(port.toString(), zero: true);
    if (kind != TunnelKind.dynamic) {
      checkedHost(target);
      checkedPort(dest.toString());
    }
    final handle = await switch (kind) {
      TunnelKind.local => client.forwardLocalPort(
        target,
        dest,
        bindHost: '127.0.0.1',
        bindPort: port,
      ),
      TunnelKind.remote => client.forwardRemotePort(
        target,
        dest,
        bindHost: '127.0.0.1',
        bindPort: port,
      ),
      TunnelKind.dynamic => client.forwardDynamic(
        bindHost: '127.0.0.1',
        bindPort: port,
        options: const SSHDynamicForwardOptions(maxConnections: 32),
      ),
    };
    if (closed) {
      await handle.close();
      throw StateError('连接已关闭');
    }
    final tunnel = Tunnel(
      kind,
      kind == TunnelKind.dynamic ? 'SOCKS5' : '$target:$dest',
      handle,
    );
    tunnels.add(tunnel);
    return tunnel;
  }

  Future<void> stop(Tunnel t) async {
    await t.handle.close();
    tunnels.remove(t);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final t in tunnels.toList()) {
      t.handle.close().ignore();
    }
    tunnels.clear();
    for (final c in _chain.reversed) {
      try {
        await c.close().timeout(const Duration(seconds: 2));
      } catch (_) {
        c.socket.destroy();
      }
    }
  }
}

const _serial = MethodChannel('dev.cet.cet_app/serial');
Future<List<String>> systemPorts() async {
  if (Platform.isMacOS) {
    return await _serial.invokeListMethod<String>('list') ?? [];
  }
  return SerialPort.availablePorts;
}

class _Channel {
  final _buffer = BytesBuilder(copy: false);
  final subs = <StreamSubscription<List<int>>>[];
  String? ended;
  bool disposed = false;
  SecureLink? link;
  SSHSession? shell;
  Socket? telnet;
  TelnetCodec? codec;
  SerialPort? serial;
  String? nativePort;
  void listen(Stream<List<int>> stream) {
    subs.add(
      stream.listen(
        (data) {
          _buffer.add(codec?.feed(data) ?? data);
          if (_buffer.length >= 1024 * 1024) {
            for (final sub in subs) {
              if (!sub.isPaused) sub.pause();
            }
          }
        },
        onError: (Object e) {
          ended = '读取失败';
        },
        onDone: () {
          if (shell == null) ended = '连接关闭';
        },
        cancelOnError: true,
      ),
    );
  }

  Future<TerminalChunk> read() async {
    if (nativePort != null && ended == null) {
      try {
        final bytes = await _serial.invokeMethod<Uint8List>('read', {
          'id': nativePort,
        });
        if (bytes != null) _buffer.add(bytes);
      } catch (_) {
        ended = '串口已断开';
      }
    }
    if (serial != null && ended == null) {
      try {
        final available = serial!.bytesAvailable;
        if (available < 0) throw StateError('串口已断开');
        if (available > 0) _buffer.add(serial!.read(available.clamp(1, 65536)));
      } catch (_) {
        ended = '串口读取失败';
      }
    }
    for (final sub in subs) {
      if (sub.isPaused) sub.resume();
    }
    return TerminalChunk(_buffer.takeBytes(), ended: ended);
  }

  Future<void> close() async {
    if (disposed) return;
    disposed = true;
    for (final sub in subs) {
      sub.cancel().ignore();
    }
    telnet?.destroy();
    shell?.close();
    if (nativePort != null) {
      await _serial.invokeMethod<void>('close', {'id': nativePort});
    }
    if (serial != null) {
      try {
        if (serial!.isOpen) serial!.close();
      } finally {
        serial!.dispose();
      }
    }
    await link?.close();
  }
}

class DirectBackend implements TerminalBackend {
  DirectBackend(this.host, this.book, this.secret, this.trust);
  final Host host;
  final Book book;
  final AskSecret secret;
  final ApproveKey trust;
  final _channels = <String, _Channel>{};
  SecureLink? link(String? id) => _channels[id]?.link;
  @override
  bool get isDemo => false;
  @override
  bool canSelfApprove(String nodeId) => false;
  @override
  Future<Set<String>> sessions(String nodeId) async => _channels.keys.toSet();
  @override
  Future<({String? sessionId, String? error})> approve(
    String nodeId,
    String approvalId,
  ) async => (sessionId: null, error: '直连会话不使用 CET 审批');
  @override
  Future<TerminalOpenResult> open(
    String nodeId, {
    required String program,
    List<String> args = const [],
    String? cwd,
    required int cols,
    required int rows,
  }) async {
    final id = newId();
    final ch = _Channel();
    try {
      host.validate();
      switch (host.wire) {
        case Wire.ssh:
          final link = ch.link = await SecureLink.connect(
            host,
            book,
            secret,
            trust,
          );
          final shell = ch.shell = await link.client
              .shell(
                pty: SSHPtyConfig(width: cols, height: rows),
              )
              .timeout(const Duration(seconds: 20));
          ch.listen(shell.stdout);
          ch.listen(shell.stderr);
          shell.done.then(
            (_) {
              ch.ended = 'SSH 已结束';
            },
            onError: (Object e) {
              ch.ended = 'SSH 连接中断';
            },
          );
          link.client.done.then(
            (_) {
              ch.ended = 'SSH 连接关闭';
            },
            onError: (Object e) {
              ch.ended = 'SSH 连接中断';
            },
          );
        case Wire.telnet:
          final socket = ch.telnet = await Socket.connect(
            host.host,
            host.port,
            timeout: const Duration(seconds: 12),
          );
          socket.done.ignore();
          ch.codec = TelnetCodec(socket.add)..resize(cols, rows);
          ch.listen(socket);
        case Wire.serial:
          if (!(await systemPorts()).contains(host.host)) {
            throw StateError('串口不存在或未授权');
          }
          if (Platform.isMacOS) {
            await _serial.invokeMethod<void>('open', {
              'device': host.host,
              'id': id,
              'baud': host.baud,
            });
            ch.nativePort = id;
            break;
          }
          final port = ch.serial = SerialPort(host.host);
          if (!port.openReadWrite()) throw StateError('无法打开串口，请检查系统权限');
          final config = SerialPortConfig();
          try {
            config.baudRate = host.baud;
            config.bits = 8;
            config.parity = SerialPortParity.none;
            config.stopBits = 1;
            config.setFlowControl(SerialPortFlowControl.none);
            port.config = config;
          } finally {
            config.dispose();
          }
      }
      _channels[id] = ch;
      return TerminalOpenResult.session(id);
    } catch (e) {
      await ch.close();
      return TerminalOpenResult.failed(safeError(e));
    }
  }

  @override
  Future<TerminalChunk> read(String nodeId, String sessionId) async {
    final ch = _channels[sessionId];
    if (ch == null) return const TerminalChunk([], lost: true);
    final data = await ch.read();
    if (data.ended != null) unawaited(close(nodeId, sessionId));
    return data;
  }

  @override
  Future<String?> write(
    String nodeId,
    String sessionId,
    List<int> bytes,
  ) async {
    final ch = _channels[sessionId];
    if (ch == null) return '会话已结束';
    try {
      final data = Uint8List.fromList(bytes);
      if (ch.shell != null) {
        ch.shell!.write(data);
      } else if (ch.telnet != null) {
        ch.telnet!.add(TelnetCodec.escape(data));
        await ch.telnet!.flush();
      } else {
        int offset = 0;
        final deadline = Stopwatch()..start();
        while (offset < data.length) {
          if (ch.disposed || deadline.elapsed.inSeconds > 4) return '串口写入中止';
          final part = Uint8List.sublistView(data, offset);
          final n = ch.nativePort == null
              ? ch.serial!.write(part)
              : (await _serial.invokeMethod<int>('write', {
                      'id': ch.nativePort,
                      'bytes': part,
                    }) ??
                    -1);
          if (n < 0) return '串口写入失败';
          if (n == 0) {
            await Future<void>.delayed(const Duration(milliseconds: 8));
          }
          offset += n;
        }
      }
      return null;
    } catch (e) {
      return safeError(e);
    }
  }

  @override
  Future<String?> resize(
    String nodeId,
    String sessionId,
    int cols,
    int rows,
  ) async {
    final ch = _channels[sessionId];
    ch?.shell?.resizeTerminal(cols, rows);
    ch?.codec?.resize(cols, rows);
    return null;
  }

  @override
  Future<void> close(String nodeId, String sessionId) async {
    await _channels.remove(sessionId)?.close();
  }
}

String safeError(Object error) {
  if (error is PlatformException) {
    return switch (error.code) {
      'scope' => '文件路径超出应用传输目录',
      'open' || 'unavailable' => '系统文件选择器无法打开，请重试',
      'io' => '无法读写文件，请检查文件大小和访问权限',
      'busy' => '请先完成当前的文件选择',
      _ => '系统操作失败，请检查访问权限后重试',
    };
  }
  if (error is FormatException) return error.message;
  if (error is StateError) return error.message;
  if (error is FileSystemException) return '文件不可访问，请核对路径和权限';
  if (error is SocketException) return '网络连接失败，请核对地址、端口和防火墙';
  if (error is TimeoutException) return '请求超时，请检查连接';
  if (error is SSHKeyDecodeError) return '私钥格式或口令不正确';
  if (error is SSHAuthError) return '认证未通过，请检查用户和凭据';
  if (error is SftpStatusError) return 'SFTP 操作失败（${error.code}），请检查文件权限和路径';
  return '操作失败（${error.runtimeType}）';
}
