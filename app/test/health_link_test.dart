import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cet_app/services/health_feed.dart';
import 'package:cet_app/services/temporary_link.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('临时监控只提供四项数值，MCP 需要身份、初始化和有效会话', () async {
    bool enabled = true;
    final host = await TemporaryLink.open(
      data: Uint8List(0),
      name: 'health',
      lifetime: const Duration(minutes: 2),
      allowed: () async => enabled,
      public: false,
      health: () => const NodeLoad(7.125, 45.5, 1.25, 8),
    );
    addTearDown(host.close);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final uri = host.link;
    String? session;
    Future<(int, dynamic)> call(
      String path, {
      Map? json,
      String? origin,
      bool authorized = true,
      String? verb,
    }) async {
      final req = await client.openUrl(
        verb ?? (json == null ? 'GET' : 'POST'),
        uri.resolve(path),
      );
      if (authorized) {
        req.headers.set('Authorization', 'Bearer ${uri.fragment}');
      }
      if (origin != null) req.headers.set('Origin', origin);
      if (session != null) req.headers.set('Mcp-Session-Id', session!);
      if (json != null) {
        req.headers.contentType = ContentType.json;
        req.headers.set('Accept', 'application/json, text/event-stream');
        req.headers.set('MCP-Protocol-Version', '2025-06-18');
        req.write(jsonEncode({'jsonrpc': '2.0', ...json}));
      }
      final res = await req.close();
      session ??= res.headers.value('Mcp-Session-Id');
      final body = await utf8.decodeStream(res);
      return (res.statusCode, body.isEmpty ? null : jsonDecode(body));
    }

    expect((await call('/status', authorized: false)).$1, 401);
    expect((await call('/status', origin: 'https://example.invalid')).$1, 403);
    expect((await call('/receive', verb: 'POST')).$1, 404);
    final snapshot = (await call('/status')).$2;
    expect(snapshot, {
      'cpu_percent': 7.13,
      'memory_percent': 45.5,
      'down_mbps': 1.25,
      'up_mbps': 8,
    });
    expect((await call('/mcp')).$1, 405);
    const list = {'method': 'tools/list', 'id': 2};
    expect((await call('/mcp', json: list)).$1, 400);
    final init = await call(
      '/mcp',
      json: {
        'method': 'initialize',
        'id': 1,
        'params': {
          'protocolVersion': '2025-06-18',
          'capabilities': {},
          'clientInfo': {'name': 'test', 'version': '1'},
        },
      },
    );
    expect(init.$2['result']['serverInfo']['name'], 'cet-health');
    expect(session, isNotEmpty);
    expect((await call('/mcp', json: list)).$2['error']['code'], -32002);
    expect(
      (await call('/mcp', json: {'method': 'notifications/initialized'})).$1,
      202,
    );
    expect(
      (await call('/mcp', json: list)).$2['result']['tools'].single['name'],
      'node_health',
    );
    for (final tool in [
      'terminal_open',
      'read_file',
      'docker',
      'snapshot',
      'issue_token',
    ]) {
      final denied = await call(
        '/mcp',
        json: {
          'method': 'tools/call',
          'id': 3,
          'params': {'name': tool},
        },
      );
      expect(denied.$2['error']['code'], -32602);
    }
    final read = await call(
      '/mcp',
      json: {
        'method': 'tools/call',
        'id': 4,
        'params': {'name': 'node_health', 'arguments': {}},
      },
    );
    expect(read.$2['result']['structuredContent'], snapshot);
    expect(host.samples, 2);
    expect((await call('/mcp', verb: 'DELETE')).$1, 204);
    expect((await call('/mcp', json: list)).$1, 404);
    enabled = false;
    expect((await call('/status')).$1, 410);
  });
}
