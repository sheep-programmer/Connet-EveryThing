import 'package:cet_app/ai/ai_client.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeTransport implements AiTransport {
  _FakeTransport(this.reply);

  final Map<String, dynamic> reply;
  Uri? url;
  Map<String, dynamic>? body;

  @override
  Future<Map<String, dynamic>> post(
    Uri url,
    Map<String, dynamic> body,
    Map<String, String> headers,
  ) async {
    this.url = url;
    this.body = body;
    return reply;
  }
}

const _tool = AiTool(
  name: 'apps_list',
  description: '列出设备上的应用',
  parameters: {'type': 'object', 'properties': {}},
);

void main() {
  test(
    'the request is an OpenAI-style chat call with the tools attached',
    () async {
      final transport = _FakeTransport({
        'choices': [
          {
            'message': {'role': 'assistant', 'content': '好'},
          },
        ],
      });
      final client = AiClient(
        endpoint: 'http://127.0.0.1:3425/v1/',
        model: 'auto/deepseek',
        transport: transport,
      );
      await client.complete(
        [const AiMessage.system('你是助手'), const AiMessage.user('列出应用')],
        [_tool],
      );
      expect(
        transport.url.toString(),
        'http://127.0.0.1:3425/v1/chat/completions',
      );
      final body = transport.body!;
      expect(body['model'], 'auto/deepseek');
      expect(body['messages'], [
        {'role': 'system', 'content': '你是助手'},
        {'role': 'user', 'content': '列出应用'},
      ]);
      expect(body['tools'], [
        {
          'type': 'function',
          'function': {
            'name': 'apps_list',
            'description': '列出设备上的应用',
            'parameters': {'type': 'object', 'properties': {}},
          },
        },
      ]);
    },
  );

  test(
    'a tool result goes back to the model with the id of the call it answers',
    () {
      final body = AiClient.requestBody(
        model: 'm',
        messages: [
          const AiMessage.user('查'),
          AiMessage.assistant(
            null,
            toolCalls: const [
              AiToolCall(id: 'call-1', name: 'apps_list', arguments: {}),
            ],
          ),
          const AiMessage.tool(id: 'call-1', content: '[]'),
        ],
        tools: const [],
      );
      final messages = body['messages']! as List;
      expect(messages[1], {
        'role': 'assistant',
        'content': null,
        'tool_calls': [
          {
            'id': 'call-1',
            'type': 'function',
            'function': {'name': 'apps_list', 'arguments': '{}'},
          },
        ],
      });
      expect(messages[2], {
        'role': 'tool',
        'tool_call_id': 'call-1',
        'content': '[]',
      });
    },
  );

  test('a plain answer has text and no tool calls', () {
    final reply = AiClient.parseReply({
      'choices': [
        {
          'message': {'role': 'assistant', 'content': '设备一共 6 台'},
        },
      ],
    });
    expect(reply.text, '设备一共 6 台');
    expect(reply.toolCalls, isEmpty);
  });

  test('tool calls come back with their arguments decoded', () {
    final reply = AiClient.parseReply({
      'choices': [
        {
          'message': {
            'role': 'assistant',
            'content': null,
            'tool_calls': [
              {
                'id': 'c1',
                'type': 'function',
                'function': {
                  'name': 'app_ui_tree',
                  'arguments': '{"bundle_id":"com.apple.TextEdit"}',
                },
              },
            ],
          },
        },
      ],
    });
    expect(reply.text, isNull);
    expect(reply.toolCalls.single.id, 'c1');
    expect(reply.toolCalls.single.name, 'app_ui_tree');
    expect(reply.toolCalls.single.arguments, {
      'bundle_id': 'com.apple.TextEdit',
    });
  });

  test('a reply with no choices is an error, not an empty answer', () {
    expect(() => AiClient.parseReply({'choices': []}), throwsA(isA<AiError>()));
  });

  test('a model whose tool arguments are not JSON is an error', () {
    expect(
      () => AiClient.parseReply({
        'choices': [
          {
            'message': {
              'tool_calls': [
                {
                  'id': 'c',
                  'function': {'name': 'apps_list', 'arguments': '{oops'},
                },
              ],
            },
          },
        ],
      }),
      throwsA(isA<AiError>()),
    );
  });
}
