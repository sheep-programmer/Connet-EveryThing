import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// A separate client per upstream. No redirects, inherited proxies, ambient
/// cookies or forwarding of a caller's authorization headers.
class DeskPeer {
  DeskPeer(this.alias, this.uri, {String key = ''}) : _key = key {
    if (!RegExp(r'^[a-z][a-z0-9]{0,15}$').hasMatch(alias) ||
        uri.scheme != 'http' ||
        uri.host != '127.0.0.1' ||
        !uri.hasPort ||
        uri.port < 1 ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.path != '/mcp' ||
        key.contains(RegExp(r'[\r\n]'))) {
      throw const FormatException('只支持 http://127.0.0.1:端口/mcp，代号使用小写字母和数字');
    }
    _client.findProxy = (_) => 'DIRECT';
    _client.connectionTimeout = const Duration(seconds: 4);
  }
  final String alias, _key;
  final Uri uri;
  final _client = HttpClient();
  final _offered = <String, Map<String, dynamic>>{};
  final _enabled = <String>{};
  int _id = 0;
  String? _session;
  bool closed = false;
  List<String> get offered => _offered.keys.toList();
  List<Map<String, dynamic>> get tools => [
    for (final name in _enabled)
      {..._offered[name]!, 'name': '${alias}__$name'},
  ];
  void enable(Iterable<String> names) {
    final next = names.toSet();
    if (next.isEmpty || next.any((n) => !_offered.containsKey(n))) {
      throw const FormatException('没有可用的只读工具');
    }
    _enabled
      ..clear()
      ..addAll(next);
  }

  Future<Map> _send(String method, Map params, {bool notify = false}) async {
    if (closed) throw StateError('上游已关闭');
    final id = ++_id;
    final req = await _client.postUrl(uri);
    req.followRedirects = false;
    req.headers.contentType = ContentType.json;
    req.headers.set('Accept', 'application/json, text/event-stream');
    if (_key.isNotEmpty) req.headers.set('Authorization', 'Bearer $_key');
    if (_session != null) req.headers.set('Mcp-Session-Id', _session!);
    req.write(
      jsonEncode({
        'jsonrpc': '2.0',
        'method': method,
        if (!notify) 'id': id,
        'params': params,
      }),
    );
    final response = await req.close();
    if (method == 'initialize') {
      _session = response.headers.value('Mcp-Session-Id');
    }
    final bytes = BytesBuilder(copy: false);
    await for (final part in response) {
      if (bytes.length + part.length > 1024 * 1024) throw StateError('上游响应超限');
      bytes.add(part);
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw StateError('上游未接受请求');
    }
    if (notify) return {};
    final result = jsonDecode(utf8.decode(bytes.takeBytes())) as Map;
    if (result['id'] != id ||
        result['jsonrpc'] != '2.0' ||
        result['result'] is! Map) {
      throw StateError('上游返回无效');
    }
    return result['result'] as Map;
  }

  Future<Map> _request(String method, Map params, {bool notify = false}) =>
      _send(method, params, notify: notify).timeout(
        const Duration(seconds: 10),
        onTimeout: () {
          close();
          throw TimeoutException('上游响应超时');
        },
      );

  Future<void> discover() async {
    await _request('initialize', {
      'protocolVersion': '2025-06-18',
      'capabilities': {},
      'clientInfo': {'name': 'CET', 'version': '1'},
    });
    await _request('notifications/initialized', {}, notify: true);
    final reply = await _request('tools/list', {});
    for (final entry in (reply['tools'] as List).take(64)) {
      if (entry is! Map ||
          entry['annotations'] is! Map ||
          entry['inputSchema'] is! Map) {
        continue;
      }
      final flags = entry['annotations'] as Map;
      final name = entry['name'];
      if (name is! String ||
          !RegExp(r'^[a-zA-Z][a-zA-Z0-9_-]{0,45}$').hasMatch(name) ||
          flags['readOnlyHint'] != true ||
          flags['destructiveHint'] != false) {
        continue;
      }
      if (jsonEncode(entry['inputSchema']).length > 8192 ||
          _offered.containsKey(name)) {
        continue;
      }
      _offered[name] = {
        'description': '本机服务 $alias · $name',
        'inputSchema': entry['inputSchema'],
        'annotations': {'readOnlyHint': true, 'destructiveHint': false},
      };
    }
  }

  Future<List<String>> call(String name, Map args) async {
    if (!_enabled.contains(name)) throw StateError('未批准此工具');
    final reply = await _request('tools/call', {
      'name': name,
      'arguments': args,
    });
    if (reply['isError'] == true || closed) throw StateError('调用未完成');
    return [
      for (final e in (reply['content'] as List).take(32))
        if (e is Map && e['type'] == 'text' && e['text'] is String)
          e['text'] as String,
    ];
  }

  void close() {
    closed = true;
    _client.close(force: true);
    _enabled.clear();
  }
}
