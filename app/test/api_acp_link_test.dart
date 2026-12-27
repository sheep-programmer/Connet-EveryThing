import 'dart:async';
import 'dart:convert';

import 'package:cet_app/ai/acp/acp_client.dart';
import 'package:cet_app/ai/acp/acp_rpc.dart';
import 'package:cet_app/ai/acp/api_acp_link.dart';
import 'package:cet_app/ai/ai_client.dart';
import 'package:flutter_test/flutter_test.dart';

/// 假的模型传输层：记下每次请求的 body，回复由 [respond] 决定。
class _FakeTransport implements AiTransport {
  _FakeTransport(this.respond);

  final Future<Map<String, dynamic>> Function(Uri url, Map<String, dynamic> body)
  respond;
  final List<Map<String, dynamic>> bodies = [];

  @override
  Future<Map<String, dynamic>> post(
    Uri url,
    Map<String, dynamic> body,
    Map<String, String> headers,
  ) {
    bodies.add(body);
    return respond(url, body);
  }
}

Map<String, dynamic> _chat(String text) => {
  'choices': [
    {
      'message': {'content': text},
    },
  ],
};

AiClient _client(AiTransport transport) => AiClient(
  endpoint: 'https://api.example.com/v1',
  model: 'm1',
  transport: transport,
);

Future<void> _flush() => Future<void>.delayed(Duration.zero);

List<Object?> _contents(Map<String, dynamic> body) => [
  for (final m in body['messages'] as List) (m as Map)['content'],
];

void main() {
  test('握手：有 title 时界面显示 title，没有时显示 api', () async {
    final named = await AcpClient.start(
      ApiAcpLink(
        client: _client(_FakeTransport((_, _) async => _chat('x'))),
        title: 'API · m1',
      ),
    );
    expect(named.agentName, 'API · m1');
    expect(named.agentCapabilities, {'loadSession': false});
    await named.close();

    final bare = await AcpClient.start(
      ApiAcpLink(client: _client(_FakeTransport((_, _) async => _chat('x')))),
    );
    expect(bare.agentName, 'api');
    await bare.close();
  });

  test('一轮提问：回答作为文字块发回，返回 end_turn；请求带上系统提示和原话', () async {
    final transport = _FakeTransport((_, _) async => _chat('你好，世界'));
    final client = await AcpClient.start(
      ApiAcpLink(client: _client(transport)),
    );
    final session = await client.newSession(cwd: '/');
    final events = <AcpEvent>[];
    final sub = session.events.listen(events.add);

    expect(await session.prompt('打个招呼'), 'end_turn');
    await _flush();

    expect(
      events.whereType<AcpTextChunk>().map((e) => e.text).join(),
      '你好，世界',
    );
    expect(_contents(transport.bodies.single), [apiSystemPrompt, '打个招呼']);
    final messages = transport.bodies.single['messages'] as List;
    expect((messages.first as Map)['role'], 'system');

    await sub.cancel();
    await client.close();
  });

  test('多轮对话：下一轮的请求带上前面的问答', () async {
    final replies = <String>['第一答', '第二答'];
    final transport = _FakeTransport(
      (_, _) async => _chat(replies.removeAt(0)),
    );
    final client = await AcpClient.start(
      ApiAcpLink(client: _client(transport)),
    );
    final session = await client.newSession(cwd: '/');

    await session.prompt('问一');
    await session.prompt('问二');

    expect(_contents(transport.bodies.last), [
      apiSystemPrompt,
      '问一',
      '第一答',
      '问二',
    ]);
    await client.close();
  });

  test('模型报错：错误原样给出，这一问不留在历史里', () async {
    var calls = 0;
    final transport = _FakeTransport((_, _) async {
      calls++;
      if (calls == 1) throw const AiError('模型服务返回错误：额度不足');
      return _chat('好了');
    });
    final client = await AcpClient.start(
      ApiAcpLink(client: _client(transport)),
    );
    final session = await client.newSession(cwd: '/');

    await expectLater(
      session.prompt('第一问'),
      throwsA(
        isA<AcpError>().having((e) => e.message, 'message', contains('额度不足')),
      ),
    );
    expect(await session.prompt('第二问'), 'end_turn');
    expect(_contents(transport.bodies.last), [apiSystemPrompt, '第二问']);
    await client.close();
  });

  test('取消一轮：立刻以 cancelled 结束，模型迟到的回答不再显示', () async {
    final gate = Completer<Map<String, dynamic>>();
    final client = await AcpClient.start(
      ApiAcpLink(client: _client(_FakeTransport((_, _) => gate.future))),
    );
    final session = await client.newSession(cwd: '/');
    final events = <AcpEvent>[];
    final sub = session.events.listen(events.add);

    final pending = session.prompt('慢问题');
    await _flush();
    session.cancel();

    expect(await pending, 'cancelled');
    gate.complete(_chat('迟到的回答'));
    await _flush();
    await _flush();

    expect(events.whereType<AcpTextChunk>(), isEmpty);
    await sub.cancel();
    await client.close();
  });

  test('不认识的请求回 -32601；通知不回复', () async {
    final link = ApiAcpLink(
      client: _client(_FakeTransport((_, _) async => _chat('x'))),
    );
    final replies = <Map<String, dynamic>>[];
    final sub = link.lines.listen(
      (line) => replies.add(jsonDecode(line) as Map<String, dynamic>),
    );

    link.writeLine(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': 5,
        'method': 'fs/read_text_file',
        'params': <String, dynamic>{},
      }),
    );
    link.writeLine(
      jsonEncode({
        'jsonrpc': '2.0',
        'method': 'session/cancel',
        'params': <String, dynamic>{},
      }),
    );
    await _flush();

    expect(replies.single['id'], 5);
    expect(
      (replies.single['error'] as Map)['code'],
      AcpRpcError.methodNotFound,
    );
    await sub.cancel();
    link.kill();
  });

  test('kill 之后退出码为 0，输出流结束', () async {
    final link = ApiAcpLink(
      client: _client(_FakeTransport((_, _) async => _chat('x'))),
    );
    final done = link.lines.toList();
    link.kill();

    expect(await link.exitCode, 0);
    expect(await done, isEmpty);
  });
}
