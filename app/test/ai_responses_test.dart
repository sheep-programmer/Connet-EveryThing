import 'dart:convert';
import 'dart:io';

import 'package:cet_app/ai/ai_client.dart';
import 'package:flutter_test/flutter_test.dart';

class _Script implements AiTransport {
  _Script(this.replies);

  final List<Map<String, dynamic>> replies;
  final List<Uri> urls = [];
  final List<Map<String, String>> headers = [];
  final List<Map<String, dynamic>> bodies = [];

  @override
  Future<Map<String, dynamic>> post(
    Uri url,
    Map<String, dynamic> body,
    Map<String, String> headers,
  ) async {
    urls.add(url);
    this.headers.add(headers);
    bodies.add(body);
    return replies.removeAt(0);
  }
}

Map<String, dynamic> _outputText(String text) => {
  'object': 'response',
  'output': [
    {
      'type': 'message',
      'role': 'assistant',
      'content': [
        {'type': 'output_text', 'text': text},
      ],
    },
  ],
};

Map<String, dynamic> _functionCall(String callId, String name, String args) => {
  'object': 'response',
  'output': [
    {
      'type': 'function_call',
      'call_id': callId,
      'name': name,
      'arguments': args,
    },
  ],
};

const _tool = AiTool(
  name: 'apps_list',
  description: '列出应用',
  parameters: {'type': 'object', 'properties': {}},
);

void main() {
  group('the Responses API request', () {
    test(
      'the system prompt goes to instructions, tools are flat function tools',
      () {
        final body = AiClient.responsesBody(
          model: 'gpt-5.1-codex',
          messages: const [AiMessage.system('你是助手'), AiMessage.user('你好')],
          tools: const [_tool],
        );
        expect(body['model'], 'gpt-5.1-codex');
        expect(body['instructions'], '你是助手');
        expect(body['input'], [
          {'role': 'user', 'content': '你好'},
        ]);
        expect(body['tools'], [
          {
            'type': 'function',
            'name': 'apps_list',
            'description': '列出应用',
            'parameters': {'type': 'object', 'properties': {}},
          },
        ]);
      },
    );

    test('a function call and its output are sent as function_call and function_call_output items', () {
      final body = AiClient.responsesBody(
        model: 'm',
        messages: [
          const AiMessage.user('查'),
          AiMessage.assistant(
            null,
            toolCalls: const [
              AiToolCall(id: 'call_1', name: 'apps_list', arguments: {}),
            ],
          ),
          const AiMessage.tool(id: 'call_1', content: '[]'),
        ],
        tools: const [],
      );
      final input = body['input']! as List;
      expect(input[1], {
        'type': 'function_call',
        'call_id': 'call_1',
        'name': 'apps_list',
        'arguments': '{}',
      });
      expect(input[2], {
        'type': 'function_call_output',
        'call_id': 'call_1',
        'output': '[]',
      });
    });
  });

  group('the Responses API reply', () {
    test('output_text becomes the answer', () {
      final reply = AiClient.parseResponsesReply(_outputText('一共 6 台'));
      expect(reply.text, '一共 6 台');
      expect(reply.toolCalls, isEmpty);
    });

    test(
      'a function_call item becomes a tool call with its JSON arguments',
      () {
        final reply = AiClient.parseResponsesReply(
          _functionCall(
            'call_7',
            'app_ui_tree',
            '{"bundle_id":"com.apple.TextEdit"}',
          ),
        );
        expect(reply.toolCalls.single.id, 'call_7');
        expect(reply.toolCalls.single.name, 'app_ui_tree');
        expect(reply.toolCalls.single.arguments, {
          'bundle_id': 'com.apple.TextEdit',
        });
      },
    );

    test('an error object is reported as an error', () {
      expect(
        () => AiClient.parseResponsesReply({
          'error': {'message': 'model not found'},
        }),
        throwsA(
          isA<AiError>().having(
            (e) => e.message,
            'message',
            contains('model not found'),
          ),
        ),
      );
    });
  });

  test('the Responses request goes to /responses under the base URL, with a bearer key', () async {
    final script = _Script([_outputText('好')]);
    final reply = await AiClient(
      endpoint: 'https://gateway.example/v1/',
      model: 'm',
      protocol: AiProtocol.openaiResponses,
      apiKey: '{{SECRET_ngtoyq0h}}',
      transport: script,
    ).complete(const [AiMessage.user('hi')], const []);
    expect(reply.text, '好');
    expect(
      script.urls.single.toString(),
      'https://gateway.example/v1/responses',
    );
    expect(script.headers.single.containsKey('Authorization'), isTrue);
  });

  test(
    'a real Responses call reaches a server with the expected path and body',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      String? path;
      Map<String, dynamic>? sent;
      server.listen((request) async {
        path = request.uri.path;
        sent = jsonDecode(
          await utf8.decoder.bind(request).join(),
        ) as Map<String, dynamic>;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(_outputText('收到')));
        await request.response.close();
      });
      final reply = await AiClient(
        endpoint: 'http://127.0.0.1:${server.port}/v1',
        model: 'gpt-5.1-codex',
        protocol: AiProtocol.openaiResponses,
      ).complete(const [AiMessage.user('你好')], const []);
      expect(reply.text, '收到');
      expect(path, '/v1/responses');
      expect(sent!['model'], 'gpt-5.1-codex');
    },
  );
}
