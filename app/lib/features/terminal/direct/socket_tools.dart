import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import 'profiles.dart';

class _Reader {
  _Reader(this.socket) : iterator = StreamIterator(socket);
  final Socket socket;
  final StreamIterator<Uint8List> iterator;
  Uint8List rest = Uint8List(0);
  Future<Uint8List> take(int count) async {
    if (count < 0 || count > 262144) throw const FormatException('响应过长');
    final out = BytesBuilder(copy: false);
    while (out.length < count) {
      if (rest.isEmpty) {
        if (!await iterator.moveNext()) throw const SocketException('连接已关闭');
        rest = iterator.current;
        continue;
      }
      final n = (count - out.length).clamp(0, rest.length);
      out.add(Uint8List.sublistView(rest, 0, n));
      rest = Uint8List.sublistView(rest, n);
    }
    return out.takeBytes();
  }

  Stream<Uint8List> stream() async* {
    if (rest.isNotEmpty) yield rest;
    while (await iterator.moveNext()) {
      yield iterator.current;
    }
  }
}

class _Tunnel implements SSHSocket {
  _Tunnel(this.reader);
  final _Reader reader;
  @override
  Stream<Uint8List> get stream => reader.stream();
  @override
  StreamSink<List<int>> get sink => reader.socket;
  @override
  Future<void> get done => reader.socket.done;
  @override
  Future<void> close() async {
    await reader.socket.close();
  }

  @override
  void destroy() => reader.socket.destroy();
  @override
  Future<void> flush() => reader.socket.flush();
}

Future<SSHSocket> dial(Host target, String proxy) async {
  const timeout = Duration(seconds: 15);
  if (proxy.isEmpty) {
    return SSHSocket.connect(target.host, target.port, timeout: timeout);
  }
  final via = parseProxy(proxy);
  final socket = await Socket.connect(via.host, via.port, timeout: timeout);
  socket.done.ignore();
  final reader = _Reader(socket);
  Future<void> handshake() async {
    final host = target.host, port = target.port;
    if (via.scheme == 'http') {
      final dest = host.contains(':') ? '[$host]:$port' : '$host:$port';
      socket.add(ascii.encode('CONNECT $dest HTTP/1.1\r\nHost: $dest\r\n\r\n'));
      final header = StringBuffer();
      int last = 0;
      while (last != 0x0d0a0d0a) {
        final b = (await reader.take(1))[0];
        header.writeCharCode(b);
        last = ((last << 8) | b) & 0xffffffff;
        if (header.length > 16384) throw const FormatException('代理响应过长');
      }
      if (!RegExp(r'^HTTP/1\.[01] 200\b').hasMatch(header.toString())) {
        throw const SocketException('HTTP 代理拒绝连接');
      }
    } else {
      socket.add([5, 1, 0]);
      final method = await reader.take(2);
      if (method[0] != 5 || method[1] != 0) {
        throw const SocketException('需要支持免密连接的 SOCKS5 代理');
      }
      final name = utf8.encode(host);
      if (name.length > 255) throw const FormatException('目标地址过长');
      final ip = InternetAddress.tryParse(host);
      socket.add([
        5,
        1,
        0,
        if (ip == null) ...[
          3,
          name.length,
          ...name,
        ] else ...[
          ip.type == InternetAddressType.IPv4 ? 1 : 4,
          ...ip.rawAddress,
        ],
        port >> 8,
        port & 255,
      ]);
      final reply = await reader.take(4);
      if (reply[0] != 5 || reply[1] != 0) {
        throw const SocketException('SOCKS5 代理拒绝连接');
      }
      final count = switch (reply[3]) {
        1 => 4,
        4 => 16,
        3 => (await reader.take(1))[0],
        _ => throw const FormatException('代理响应无效'),
      };
      await reader.take(count + 2);
    }
  }

  try {
    await handshake().timeout(timeout);
    return _Tunnel(reader);
  } catch (_) {
    socket.destroy();
    rethrow;
  }
}

Uint8List _u32(int n) => (ByteData(4)..setUint32(0, n)).buffer.asUint8List();

class _Frame {
  _Frame(this.bytes);
  final Uint8List bytes;
  int offset = 0;
  int integer() {
    final value = ByteData.sublistView(bytes).getUint32(offset);
    offset += 4;
    return value;
  }

  Uint8List blob() {
    final n = integer();
    final result = Uint8List.sublistView(bytes, offset, offset + n);
    offset += n;
    return result;
  }
}

// Only the local agent sees private keys. No agent channel is exposed to a peer.
Future<_Frame> _agent(List<int> request, int expected) async {
  final endpoint = Platform.environment['SSH_AUTH_SOCK'];
  if (endpoint == null || endpoint.isEmpty || Platform.isWindows) {
    throw StateError('未找到本地 SSH Agent，请检查 SSH_AUTH_SOCK');
  }
  final socket = await Socket.connect(
    InternetAddress(endpoint, type: InternetAddressType.unix),
    0,
    timeout: const Duration(seconds: 4),
  );
  socket.done.ignore();
  final reader = _Reader(socket);
  try {
    socket.add([..._u32(request.length), ...request]);
    final n = ByteData.sublistView(
      await reader.take(4).timeout(const Duration(seconds: 45)),
    ).getUint32(0);
    final bytes = await reader.take(n).timeout(const Duration(seconds: 6));
    if (bytes.isEmpty || bytes.first != expected) {
      throw StateError('SSH Agent 拒绝请求');
    }
    return _Frame(bytes)..offset = 1;
  } finally {
    socket.destroy();
  }
}

Future<List<SSHIdentity>> agentIdentities() async {
  final list = await _agent([
    SSHAgentProtocol.requestIdentities,
  ], SSHAgentProtocol.identitiesAnswer);
  final count = list.integer();
  if (count > 1024) throw const FormatException('Agent 返回的条目过多');
  final identities = <SSHIdentity>[];
  for (var i = 0; i < count; i++) {
    final key = list.blob();
    final title = utf8.decode(list.blob(), allowMalformed: true);
    final name = SSHHostKey.getType(key);
    final rsa = name == 'ssh-rsa';
    identities.add(
      SSHIdentity.custom(
        type: rsa ? 'rsa-sha2-512' : name,
        publicKey: SSHRawHostKey(key),
        comment: title,
        shouldProbe: true,
        signer: (data) async {
          final reply = await _agent([
            SSHAgentProtocol.signRequest,
            ..._u32(key.length),
            ...key,
            ..._u32(data.length),
            ...data,
            ..._u32(rsa ? SSHAgentProtocol.rsaSha2_512 : 0),
          ], SSHAgentProtocol.signResponse);
          return SSHRawSignature(reply.blob());
        },
      ),
    );
  }
  if (identities.isEmpty) throw StateError('SSH Agent 暂无可用身份');
  return identities;
}

// RFC 854 byte stream. Keep the parser state across fragmented socket reads.
class TelnetCodec {
  TelnetCodec(this.reply);
  final void Function(List<int>) reply;
  int _mode = 0, _command = 0;
  bool _naws = false;
  int cols = 80, rows = 24;
  final _options = <int>[];
  static List<int> escape(List<int> input) => [
    for (final b in input) ...[b, if (b == 255) 255],
  ];
  void resize(int w, int h) {
    cols = w;
    rows = h;
    if (_naws) {
      reply([
        255,
        250,
        31,
        ...escape([w >> 8, w & 255, h >> 8, h & 255]),
        255,
        240,
      ]);
    }
  }

  List<int> feed(List<int> bytes) {
    final out = <int>[];
    for (final b in bytes) {
      switch (_mode) {
        case 0:
          if (b == 255) {
            _mode = 1;
          } else {
            out.add(b);
          }
        case 1:
          _mode = 0;
          if (b == 255) {
            out.add(b);
          } else if (b == 250) {
            _options.clear();
            _mode = 3;
          } else if (b >= 251 && b <= 254) {
            _command = b;
            _mode = 2;
          }
        case 2:
          _mode = 0;
          if (_command == 251) {
            reply([
              255,
              [0, 1, 3].contains(b) ? 253 : 254,
              b,
            ]);
          }
          if (_command == 253) {
            reply([
              255,
              [0, 3, 24, 31].contains(b) ? 251 : 252,
              b,
            ]);
            if (b == 31) {
              _naws = true;
              resize(cols, rows);
            }
          }
          if (_command == 254 && b == 31) _naws = false;
        case 3:
          if (b == 255) {
            _mode = 4;
          } else if (_options.length < 128) {
            _options.add(b);
          }
        case 4:
          if (b == 240) {
            if (_options.length >= 2 && _options[0] == 24 && _options[1] == 1) {
              reply([
                255,
                250,
                24,
                0,
                ...ascii.encode('xterm-256color'),
                255,
                240,
              ]);
            }
            _mode = 0;
          } else {
            _mode = 3;
          }
      }
    }
    return out;
  }
}
