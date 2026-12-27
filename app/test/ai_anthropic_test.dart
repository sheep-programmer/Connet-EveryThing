import 'dart:convert';
import 'dart:io';

import 'package:cet_app/ai/ai_agent.dart';
import 'package:cet_app/ai/ai_client.dart';
import 'package:cet_app/ai/cet_toolbox.dart';
import 'package:cet_app/core/app_operations.dart';
import 'package:cet_app/data/app_models.dart';
import 'package:flutter_test/flutter_test.dart';

/// Records requests and answers with scripted JSON.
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

Map<String, dynamic> _text(String text) => {
  'type': 'message',
  'role': 'assistant',
  'content': [
    {'type': 'text', 'text': text},
  ],
  'stop_reason': 'end_turn',
};

Map<String, dynamic> _toolUse(
  String id,
  String name,
  Map<String, Object?> input,
) => {
  'type': 'message',
  'role': 'assistant',
  'content': [
    {'type': 'tool_use', 'id': id, 'name': name, 'input': input},
  ],
  'stop_reason': 'tool_use',
};

const _tool = AiTool(
  name: 'apps_list',
  description: '列出应用',
  parameters: {'type': 'object', 'properties': {}},
);

void main() {
  group('the Messages API request', () {
    test('the system prompt is top level, and tools use input_schema', () {
      final body = AiClient.anthropicBody(
        model: 'claude-sonnet-5-5',
        messages: const [AiMessage.system('你是助手'), AiMessage.user('你好')],
        tools: const [_tool],
      );
      expect(body['model'], 'claude-sonnet-5-5');
      expect(body['system'], '你是助手');
      expect(body['max_tokens'], isA<int>());
      expect(body['messages'], [
        {'role': 'user', 'content': '你好'},
      ]);
      expect(body['tools'], [
        {
          'name': 'apps_list',
          'description': '列出应用',
          'input_schema': {'type': 'object', 'properties': {}},
        },
      ]);
    });

    test('a tool call is echoed as tool_use, and its results go back as tool_result blocks', () {
      final body = AiClient.anthropicBody(
        model: 'm',
        messages: [
          const AiMessage.user('查'),
          AiMessage.assistant(
            null,
            toolCalls: const [
              AiToolCall(id: 'toolu_1', name: 'apps_list', arguments: {}),
            ],
          ),
          const AiMessage.tool(id: 'toolu_1', content: '[]'),
          const AiMessage.tool(id: 'toolu_2', content: '{"ok":true}'),
        ],
        tools: const [],
      );
      final messages = body['messages']! as List;
      expect(messages[1], {
        'role': 'assistant',
        'content': [
          {
            'type': 'tool_use',
            'id': 'toolu_1',
            'name': 'apps_list',
            'input': <String, dynamic>{},
          },
        ],
      });
      // Both results go into one user turn, as the API expects.
      expect(messages[2], {
        'role': 'user',
        'content': [
          {'type': 'tool_result', 'tool_use_id': 'toolu_1', 'content': '[]'},
          {
            'type': 'tool_result',
            'tool_use_id': 'toolu_2',
            'content': '{"ok":true}',
          },
        ],
      });
      expect(messages.length, 3);
    });
  });

  group('the Messages API reply', () {
    test('text blocks become the answer', () {
      final reply = AiClient.parseAnthropicReply(_text('设备一共 6 台'));
      expect(reply.text, '设备一共 6 台');
      expect(reply.toolCalls, isEmpty);
    });

    test('tool_use blocks become tool calls with their input', () {
      final reply = AiClient.parseAnthropicReply(
        _toolUse('toolu_9', 'app_ui_tree', {'bundle_id': 'com.apple.TextEdit'}),
      );
      expect(reply.toolCalls.single.id, 'toolu_9');
      expect(reply.toolCalls.single.name, 'app_ui_tree');
      expect(reply.toolCalls.single.arguments, {
        'bundle_id': 'com.apple.TextEdit',
      });
    });

    test('an error object from the server is reported as an error', () {
      expect(
        () => AiClient.parseAnthropicReply({
          'type': 'error',
          'error': {
            'type': 'authentication_error',
            'message': 'invalid x-api-key',
          },
        }),
        throwsA(
          isA<AiError>().having(
            (e) => e.message,
            'message',
            contains('invalid x-api-key'),
          ),
        ),
      );
    });
  });

  group('where the request goes', () {
    test(
      'the Messages path is appended to the base URL, as Claude Code does',
      () async {
        final script = _Script([_text('好')]);
        await AiClient(
          endpoint: 'https://relay.example/anthropic/',
          model: 'm',
          protocol: AiProtocol.anthropicMessages,
          transport: script,
        ).complete(const [AiMessage.user('hi')], const []);
        expect(
          script.urls.single.toString(),
          'https://relay.example/anthropic/v1/messages',
        );
      },
    );

    test(
      'a base URL that already ends in /v1 is not given a second one',
      () async {
        final script = _Script([_text('好')]);
        await AiClient(
          endpoint: 'https://relay.example/v1',
          model: 'm',
          protocol: AiProtocol.anthropicMessages,
          transport: script,
        ).complete(const [AiMessage.user('hi')], const []);
        expect(
          script.urls.single.toString(),
          'https://relay.example/v1/messages',
        );
      },
    );
  });

  group('how the key is sent', () {
    test('an API key goes in x-api-key, a bearer token in Authorization, with the version header', () async {
      final script = _Script([_text('好'), _text('好')]);
      await AiClient(
        endpoint: 'https://relay.example',
        model: 'm',
        protocol: AiProtocol.anthropicMessages,
        apiKey: 'test-x-api-key',
        transport: script,
      ).complete(const [AiMessage.user('hi')], const []);
      await AiClient(
        endpoint: 'https://relay.example',
        model: 'm',
        protocol: AiProtocol.anthropicMessages,
        apiKey: 'test-bearer-token',
        bearerAuth: true,
        transport: script,
      ).complete(const [AiMessage.user('hi')], const []);
      expect(script.headers[0]['x-api-key'], 'test-x-api-key');
      expect(script.headers[0]['anthropic-version'], isNotEmpty);
      expect(script.headers[0].containsKey('Authorization'), isFalse);
      expect(script.headers[1]['Authorization'], 'Bearer test-bearer-token');
      expect(script.headers[1].containsKey('x-api-key'), isFalse);
    });

    test('the real Messages request reaches a server with the right path, headers and body', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      String? path;
      String? apiKey;
      String? version;
      Map<String, dynamic>? sent;
      server.listen((request) async {
        path = request.uri.path;
        apiKey = request.headers.value('x-api-key');
        version = request.headers.value('anthropic-version');
        sent = jsonDecode(
          await utf8.decoder.bind(request).join(),
        ) as Map<String, dynamic>;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(_text('收到')));
        await request.response.close();
      });
      final reply =
          await AiClient(
            endpoint: 'http://127.0.0.1:${server.port}/relay',
            model: 'claude-sonnet-5-5',
            protocol: AiProtocol.anthropicMessages,
            apiKey: 'test-real-key',
          ).complete(const [
            AiMessage.system('系统'),
            AiMessage.user('你好'),
          ], const []);
      expect(reply.text, '收到');
      expect(path, '/relay/v1/messages');
      expect(apiKey, 'test-real-key');
      expect(version, isNotEmpty);
      expect(sent!['model'], 'claude-sonnet-5-5');
      expect(sent!['system'], '系统');
    });
  });

  test('the agent runs the same tool loop over the Messages API', () async {
    final script = _Script([
      _toolUse('toolu_1', 'apps_list', {}),
      _text('一共 0 个应用。'),
    ]);
    final agent = AiAgent(
      client: AiClient(
        endpoint: 'https://relay.example',
        model: 'm',
        protocol: AiProtocol.anthropicMessages,
        transport: script,
      ),
      toolbox: CetToolbox(
        apps: _NoApps(),
        nodeId: 'desk',
        terminalScreen: () => null,
      ),
    );
    final steps = await agent.send('有哪些应用？');
    expect(steps.map((s) => s.kind), [
      AiStepKind.toolCall,
      AiStepKind.toolResult,
      AiStepKind.text,
    ]);
    // The second request carries the tool_result for the call the model made.
    final second = jsonEncode(script.bodies[1]['messages']);
    expect(second, contains('tool_result'));
    expect(second, contains('toolu_1'));
  });
}

class _NoApps implements AppOperations {
  @override
  Future<AppInventory> apps(String nodeId) async => const AppInventory(
    supported: true,
    reason: '',
    accessibilityTrusted: true,
    apps: [],
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}
