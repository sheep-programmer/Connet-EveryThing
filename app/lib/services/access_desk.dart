import "dart:typed_data";
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../core/core_open_ffi.dart';
import 'mask_text.dart';
export 'mask_text.dart' show maskDeskText;
import 'desk_html.dart';
import 'desk_peer.dart';

typedef DeskRoot = ({String name, String path, bool create});
typedef _Grant = ({int handle, DeskRoot root});

class AccessDesk extends ChangeNotifier {
  AccessDesk({this.libraryPath});
  final String? libraryPath;
  late final _bridge = WorkspaceBridge(libraryPath: libraryPath);
  final _grants = <String, _Grant>{};
  final history = <String>[];
  final _sessions = <String, DateTime>{};
  final _events = <HttpResponse, String>{};
  final _peers = <String, DeskPeer>{};
  List<DeskPeer> get peers => _peers.values.toList();
  void addPeer(DeskPeer peer, Iterable<String> names) {
    if (!running ||
        peer.closed ||
        peer.uri.port == _http!.port ||
        _peers.containsKey(peer.alias) ||
        _peers.length >= 4) {
      throw StateError('上游不可用或重复');
    }
    peer.enable(names);
    _peers[peer.alias] = peer;
    rotate();
    _record('已接入 ${peer.alias} · ${peer.tools.length} 项只读工具');
  }

  void removePeer(String name) {
    final old = _peers.remove(name);
    if (old == null) return;
    old.close();
    rotate();
    _record('已断开 $name');
  }

  void _forget(String id) {
    _sessions.remove(id);
    for (final r in _events.keys.where((r) => _events[r] == id).toList()) {
      _events.remove(r);
      r.close().ignore();
    }
  }

  final _random = Random.secure();
  final _clock = Stopwatch();
  HttpServer? _http;
  Timer? _timer;
  int _generation = 0, _busy = 0, _rate = 0;
  bool _starting = false;
  Duration _duration = Duration.zero;
  String _token = '';
  bool get running => _http != null;
  bool get starting => _starting;
  Duration get remaining =>
      running ? _duration - _clock.elapsed : Duration.zero;
  String get bearer => _token;
  String get origin => running ? 'http://127.0.0.1:${_http!.port}' : '';
  List<DeskRoot> get roots => [for (final g in _grants.values) g.root];
  String get config => const JsonEncoder.withIndent('  ').convert({
    'mcpServers': {
      'cet': {
        'url': '$origin/mcp',
        'headers': {'Authorization': 'Bearer $_token'},
      },
    },
  });
  String _id() => base64Url
      .encode(List.generate(32, (_) => _random.nextInt(256)))
      .replaceAll('=', '');
  void _record(String label) {
    final now = DateTime.now().toIso8601String().substring(11, 19);
    history.insert(0, '$now   $label');
    if (history.length > 100) history.removeLast();
    notifyListeners();
  }

  Future<void> start(
    List<DeskRoot> requested, {
    Duration ttl = const Duration(minutes: 30),
  }) async {
    if (running || _starting) throw StateError('服务已在运行');
    if (requested.isEmpty ||
        requested.length > 8 ||
        ttl.inSeconds < 1 ||
        ttl > const Duration(hours: 8)) {
      throw StateError('请选择 1 至 8 个目录，有效期最多 8 小时');
    }
    final gen = ++_generation;
    final pending = <String, _Grant>{};
    _starting = true;
    notifyListeners();
    try {
      for (final root in requested) {
        if (!RegExp(r'^[A-Za-z][A-Za-z0-9_-]{0,31}$').hasMatch(root.name) ||
            pending.containsKey(root.name)) {
          throw StateError('目录代号重复或格式有误');
        }
        final dir = Directory(root.path);
        if (!dir.isAbsolute ||
            !await dir.exists() ||
            await FileSystemEntity.isLink(root.path)) {
          throw StateError('请选择可访问的绝对目录');
        }
        final path = await dir.resolveSymbolicLinks();
        final home =
            Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
        if (path == home ||
            path == dir.parent.path ||
            path
                .split(Platform.pathSeparator)
                .any((s) => s.startsWith('.') || s == 'Keychains')) {
          throw StateError('请授权单独的项目目录');
        }
        final handle = await _bridge.call({
          'op': 'open',
          'root': path,
          'create': root.create,
        }) as int;
        pending[root.name] = (handle: handle, root: root);
        if (gen != _generation) throw StateError('已取消启动');
      }
      final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      if (gen != _generation) {
        await srv.close(force: true);
        throw StateError('已取消启动');
      }
      _grants.addAll(pending);
      pending.clear();
      _http = srv;
      _token = _id();
      _rate = 0;
      _duration = ttl;
      _clock
        ..reset()
        ..start();
      _timer = Timer.periodic(const Duration(seconds: 1), (t) {
        if (remaining <= Duration.zero) {
          unawaited(stop());
          return;
        }
        if (t.tick % 60 == 0) _rate = 0;
        if (t.tick % 15 == 0) {
          for (final s in _events.keys.toList()) {
            s.write(': ping\n\n');
            unawaited(
              s.flush().catchError((Object _) {
                _events.remove(s);
              }),
            );
          }
        }
        notifyListeners();
      });
      srv.idleTimeout = const Duration(seconds: 12);
      srv.listen(
        (r) => _serve(r, srv),
        onError: (Object _) {
          if (srv == _http) unawaited(stop());
        },
      );
      _record('已启动 · ${roots.length} 个目录');
    } finally {
      _starting = false;
      notifyListeners();
      for (final grant in pending.values) {
        await _release(grant);
      }
    }
  }

  Future<void> _release(_Grant g) async {
    await _bridge.call({'op': 'close', 'handle': g.handle});
  }

  void _invalidate() {
    ++_generation;
    _sessions.clear();
    for (final s in _events.keys.toList()) {
      s.close().ignore();
    }
    _events.clear();
  }

  void rotate() {
    if (!running) return;
    _invalidate();
    _token = _id();
    _record('密钥已轮换 · 旧会话已终止');
  }

  Future<void> revoke(String name) async {
    final grant = _grants.remove(name);
    if (grant == null) return;
    if (_grants.isEmpty) {
      await stop();
    } else {
      rotate();
    }
    await _release(grant);
    _record('已撤销目录 $name');
  }

  Future<void> stop() async {
    final srv = _http;
    _http = null;
    _timer?.cancel();
    _clock.stop();
    _token = '';
    _invalidate();
    for (final peer in peers) {
      peer.close();
    }
    _peers.clear();
    final handles = _grants.values.toList();
    _grants.clear();
    if (srv != null) _record('已停止 · 全部凭据失效');
    await srv?.close(force: true);
    await Future.wait(handles.map(_release));
  }

  List<Map<String, dynamic>> get tools {
    const text = {'type': 'string'};
    final enabled = _grants.values.any((g) => g.root.create);
    return [
      for (final p in peers) ...p.tools,
      for (final item in const [
        ('list_roots', '列出授权代号及权限', <String>[]),
        ('list_directory', '列出相对目录中的文件', ['root', 'path']),
        ('read_file', '读取脱敏文本，最多 256 KiB', ['root', 'path']),
        ('read_file_batch', '批量读取最多 8 个文本', ['root', 'paths']),
        ('search_files', '从相对目录开始搜索文件名与文本', ['root', 'path', 'query']),
        ('local_skills', '列出目录中可用的 SKILL.md', ['root']),
        ('write_file', '新建文本，禁止覆盖', ['root', 'path', 'content']),
        ('create_directory', '创建空目录', ['root', 'path']),
      ])
        if (enabled || !{'write_file', 'create_directory'}.contains(item.$1))
          {
            'name': item.$1,
            'description': item.$2,
            'inputSchema': {
              'type': 'object',
              'additionalProperties': false,
              'properties': {
                for (final k in item.$3)
                  k: k == 'paths'
                      ? {'type': 'array', 'items': text, 'maxItems': 8}
                      : text,
              },
              'required': item.$3,
            },
            'annotations': {
              'readOnlyHint': !{
                'write_file',
                'create_directory',
              }.contains(item.$1),
              'destructiveHint': false,
            },
          },
    ];
  }

  Future<dynamic> _call(String name, Map args, int gen) async {
    final sep = name.indexOf('__');
    if (sep > 0) {
      final upstream = _peers[name.substring(0, sep)];
      if (upstream == null) throw const FormatException();
      final result = await upstream.call(name.substring(sep + 2), args);
      return result.map(maskDeskText).toList();
    }
    final schema = tools.firstWhere((t) => t['name'] == name);
    final required = (schema['inputSchema']['required'] as List).toSet();
    if (required.length != args.length || !required.containsAll(args.keys)) {
      throw const FormatException();
    }
    if (name == 'list_roots') {
      return [
        for (final r in roots) {'root': r.name, 'create': r.create},
      ];
    }
    final g = _grants[args['root']];
    if (g == null) throw const FormatException();
    final path = (args['path'] ?? '') as String;
    Future<dynamic> op(String action, String path) async {
      if (_generation != gen || remaining <= Duration.zero) {
        throw StateError('expired');
      }
      final value = await _bridge.call({
        'op': action,
        'handle': g.handle,
        'path': path,
        if (action == 'create') 'content': args['content'] as String,
      });
      if (_generation != gen) throw StateError('expired');
      return action == 'read' ? maskDeskText(value as String) : value;
    }

    switch (name) {
      case 'list_directory':
        return op('list', path);
      case 'read_file':
        return op('read', path);
      case 'write_file':
        return op('create', path);
      case 'create_directory':
        return op('mkdir', path);
      case 'read_file_batch':
        final paths = (args['paths'] as List).cast<String>();
        if (paths.isEmpty || paths.length > 8) throw const FormatException();
        return {for (final f in paths) f: await op('read', f)};
      case 'local_skills':
      case 'search_files':
        final skills = name == 'local_skills';
        final query = skills
            ? 'skill.md'
            : (args['query'] as String).toLowerCase().trim();
        if (query.isEmpty || query.length > 200) throw const FormatException();
        final queue = [path];
        final hits = <Map<String, dynamic>>[];
        int seen = 0, reads = 0, folders = 0;
        while (queue.isNotEmpty &&
            hits.length < 100 &&
            seen < 2048 &&
            folders++ < 80) {
          final parent = queue.removeLast();
          final entries = await op('list', parent) as List;
          for (final item in entries) {
            if (++seen > 2048 || hits.length >= 100) break;
            final n = item['name'] as String;
            final f = parent.isEmpty ? n : '$parent/$n';
            if (item['directory'] == true) {
              if (f.split('/').length < 8) queue.add(f);
              continue;
            }
            if (skills
                ? n.toLowerCase() == query
                : n.toLowerCase().contains(query)) {
              hits.add({'path': f});
            } else if (!skills && item['bytes'] <= 65536 && reads++ < 64) {
              try {
                final lines = (await op('read', f) as String).split('\n');
                final i = lines.indexWhere(
                  (l) => l.toLowerCase().contains(query),
                );
                if (i >= 0) {
                  hits.add({
                    'path': f,
                    'line': i + 1,
                    'text': lines[i].substring(0, min(240, lines[i].length)),
                  });
                }
              } on StateError {
                if (gen != _generation) rethrow;
              }
            }
          }
        }
        return {
          'items': hits,
          'limited':
              queue.isNotEmpty ||
              seen >= 2048 ||
              hits.length >= 100 ||
              reads >= 64,
        };
      default:
        throw const FormatException();
    }
  }

  bool _auth(String? value) {
    if (value == null ||
        value.length != _token.length + 7 ||
        !value.startsWith('Bearer ')) {
      return false;
    }
    var diff = 0;
    for (int i = 0; i < _token.length; i++) {
      diff |= value.codeUnitAt(i + 7) ^ _token.codeUnitAt(i);
    }
    return diff == 0 && _token.isNotEmpty;
  }

  Future<void> _serve(HttpRequest req, HttpServer own) async {
    final res = req.response;
    final gen = _generation;
    bool stream = false, counted = false;
    try {
      res.headers
        ..set('Cache-Control', 'no-store')
        ..set('X-Content-Type-Options', 'nosniff')
        ..set('X-Frame-Options', 'DENY')
        ..set('Referrer-Policy', 'no-referrer');
      if (_http != own || remaining <= Duration.zero) {
        res.statusCode = 410;
        return;
      }
      final originHeader = req.headers.value('origin');
      if (req.headers.value('host') != '127.0.0.1:${own.port}' ||
          originHeader != null && originHeader != origin) {
        res.statusCode = 403;
        return;
      }
      if (req.method == 'GET' && req.uri.path == '/admin') {
        res.headers.contentType = ContentType.html;
        res.headers.set(
          'Content-Security-Policy',
          "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
        );
        res.write(deskHtml);
        return;
      }
      if (req.uri.path != '/mcp') {
        res.statusCode = 404;
        return;
      }
      if (!_auth(req.headers.value('authorization'))) {
        res.statusCode = 401;
        return;
      }
      if (_busy >= 8 || ++_rate > 300) {
        res.statusCode = 429;
        return;
      }
      ++_busy;
      counted = true;
      for (final id in _sessions.keys.toList()) {
        if (DateTime.now().difference(_sessions[id]!) >
            const Duration(minutes: 10)) {
          _forget(id);
        }
      }
      final session = req.headers.value('Mcp-Session-Id');
      if (session != null && !_sessions.containsKey(session)) {
        res.statusCode = 404;
        return;
      }
      if (req.method == 'DELETE') {
        if (session == null) {
          res.statusCode = 400;
          return;
        }
        _forget(session);
        res.statusCode = 204;
        return;
      }
      if (req.method == 'GET' && session != null) {
        if (_events.length >= 4) {
          res.statusCode = 429;
          return;
        }
        res.headers.set('Content-Type', 'text/event-stream');
        res.bufferOutput = false;
        res.write(': connected\n\n');
        await res.flush();
        if (_generation != gen) return;
        stream = true;
        _events[res] = session;
        res.done.whenComplete(() => _events.remove(res)).ignore();
        return;
      }
      if (req.method != 'POST') {
        res.statusCode = 405;
        return;
      }
      if (req.headers.contentType?.mimeType != 'application/json') {
        res.statusCode = 415;
        return;
      }
      final body = BytesBuilder(copy: false);
      await for (final b in req.timeout(const Duration(seconds: 5))) {
        if (body.length + b.length > 512 * 1024) {
          res.statusCode = 413;
          return;
        }
        body.add(b);
      }
      if (_generation != gen || remaining <= Duration.zero) {
        res.statusCode = 401;
        return;
      }
      final doc = jsonDecode(utf8.decode(body.takeBytes())) as Map;
      final id = doc['id'];
      final method = doc['method'];
      if (doc['jsonrpc'] != '2.0' ||
          method is! String ||
          id != null && id is! int && id is! String) {
        res.statusCode = 400;
        return;
      }
      res.headers.contentType = ContentType.json;
      void respond(dynamic data) =>
          res.write(jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': data}));
      void failure(int code, String msg) => res.write(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'error': {'code': code, 'message': msg},
        }),
      );
      if (method == 'initialize') {
        if (_sessions.length >= 32) {
          res.statusCode = 429;
          return;
        }
        final sid = _id();
        _sessions[sid] = DateTime.now();
        res.headers.set('Mcp-Session-Id', sid);
        respond({
          'protocolVersion': '2025-06-18',
          'capabilities': {
            'tools': {'listChanged': false},
          },
          'serverInfo': {'name': 'CET', 'version': '1.0'},
        });
        return;
      }
      if (session == null || !_sessions.containsKey(session)) {
        res.statusCode = 400;
        return;
      }
      _sessions[session] = DateTime.now();
      if (method.startsWith('notifications/')) {
        res.statusCode = 202;
        return;
      }
      if (id == null) {
        res.statusCode = 400;
        return;
      }
      if (method == 'ping') {
        respond({});
        return;
      }
      if (method == 'tools/list') {
        respond({'tools': tools});
        return;
      }
      if (method != 'tools/call') {
        failure(-32601, '未提供此方法');
        return;
      }
      final params = doc['params'] as Map;
      final name = params['name'];
      if (!tools.any((t) => t['name'] == name)) {
        failure(-32602, '工具未获授权');
        return;
      }
      try {
        final value = await _call(
          name as String,
          (params['arguments'] ?? {}) as Map,
          gen,
        );
        if (gen != _generation ||
            !_sessions.containsKey(session) ||
            remaining <= Duration.zero) {
          res.statusCode = 410;
          return;
        }
        _record('$name · 完成');
        respond({
          'content': [
            {'type': 'text', 'text': jsonEncode(value)},
          ],
          'isError': false,
        });
      } catch (_) {
        _record('$name · 已拒绝');
        respond({
          'content': [
            {'type': 'text', 'text': '文件不可访问、未获授权或参数有误'},
          ],
          'isError': true,
        });
      }
    } catch (_) {
      try {
        res.statusCode = 400;
      } catch (_) {}
    } finally {
      if (counted) _busy--;
      if (!stream) {
        try {
          await res.close();
        } catch (_) {}
      }
    }
  }
}

final accessDesk = AccessDesk(
  libraryPath: const String.fromEnvironment('CET_TEST_FFI'),
);
void stopAccessDesk() => unawaited(accessDesk.stop());
