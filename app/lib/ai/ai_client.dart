import 'dart:convert';

import 'ai_http_stub.dart' if (dart.library.io) 'ai_http_io.dart';

/// 模型或网络出错，或模型返回的内容不符合约定。界面直接显示 [message]。
class AiError implements Exception {
  const AiError(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 对话里的一条消息。
class AiMessage {
  const AiMessage._(this.role, this.content, this.toolCalls, this.toolCallId);

  const AiMessage.system(String text) : this._('system', text, const [], null);
  const AiMessage.user(String text) : this._('user', text, const [], null);

  const AiMessage.tool({required String id, required String content})
    : this._('tool', content, const [], id);

  factory AiMessage.assistant(
    String? text, {
    List<AiToolCall> toolCalls = const [],
  }) => AiMessage._('assistant', text, toolCalls, null);

  final String role;
  final String? content;
  final List<AiToolCall> toolCalls;

  /// 工具结果对应的调用编号（只有 `tool` 消息有）。
  final String? toolCallId;
}

/// 模型请求调用的一个工具。
class AiToolCall {
  const AiToolCall({
    required this.id,
    required this.name,
    required this.arguments,
  });

  final String id;
  final String name;
  final Map<String, dynamic> arguments;
}

/// 提供给模型的一个工具：名字、说明和参数的 JSON Schema。
class AiTool {
  const AiTool({
    required this.name,
    required this.description,
    required this.parameters,
  });

  final String name;
  final String description;
  final Map<String, dynamic> parameters;
}

/// 模型的一次回复：要么是文字，要么是工具调用，也可以两者都有。
class AiReply {
  const AiReply({this.text, this.toolCalls = const []});

  final String? text;
  final List<AiToolCall> toolCalls;
}

/// 接口协议。
/// - [openaiChat]：OpenAI 的 `chat/completions`（本机网关、大多数兼容服务）。
/// - [openaiResponses]：OpenAI 的 `responses`（Codex 自定义服务里 `wire_api = "responses"` 的那种）。
/// - [anthropicMessages]：Anthropic 的 `messages`（Claude Code 配的就是这个，也包括各种中转）。
enum AiProtocol { openaiChat, openaiResponses, anthropicMessages }

/// 一个选定的模型服务：地址、模型、协议和密钥。来自本机配置，或者用户手动填的。
class AiServiceChoice {
  const AiServiceChoice({
    required this.endpoint,
    required this.model,
    this.protocol = AiProtocol.openaiChat,
    this.apiKey,
    this.bearerAuth = false,
  });

  final String endpoint;
  final String model;
  final AiProtocol protocol;
  final String? apiKey;
  final bool bearerAuth;
}

/// 发送 JSON 并取回 JSON。桌面版用 `dart:io`，网页版没有实现。
abstract interface class AiTransport {
  Future<Map<String, dynamic>> post(
    Uri url,
    Map<String, dynamic> body,
    Map<String, String> headers,
  );
}

/// 模型服务客户端。按 [protocol] 决定请求的地址、格式和认证头。
class AiClient {
  AiClient({
    required this.endpoint,
    required this.model,
    this.protocol = AiProtocol.openaiChat,
    this.apiKey,
    this.bearerAuth = false,
    AiTransport? transport,
  }) : _transport = transport ?? createAiTransport();

  /// 基础地址。OpenAI 协议下是 `.../v1`，Anthropic 协议下是服务根地址（路径会自动补上）。
  final String endpoint;
  final String model;
  final AiProtocol protocol;

  /// 服务要的密钥；为空则不带认证头（本机网关通常不需要）。
  final String? apiKey;

  /// Anthropic 协议下，密钥是否用 `Authorization: Bearer` 发送（Claude Code 的 AUTH_TOKEN 就是这样）。
  /// 否则用 `x-api-key`。
  final bool bearerAuth;

  final AiTransport _transport;

  String get _base => endpoint.trim().replaceFirst(RegExp(r'/+$'), '');

  Future<AiReply> complete(List<AiMessage> messages, List<AiTool> tools) async {
    final key = _nonEmpty(apiKey);
    switch (protocol) {
      case AiProtocol.openaiChat:
        final json = await _transport.post(
          Uri.parse('$_base/chat/completions'),
          requestBody(model: model, messages: messages, tools: tools),
          {if (key != null) 'Authorization': 'Bearer $key'},
        );
        return parseReply(json);
      case AiProtocol.openaiResponses:
        final json = await _transport.post(
          Uri.parse('$_base/responses'),
          responsesBody(model: model, messages: messages, tools: tools),
          {if (key != null) 'Authorization': 'Bearer $key'},
        );
        return parseResponsesReply(json);
      case AiProtocol.anthropicMessages:
        final json = await _transport.post(
          Uri.parse(_anthropicUrl),
          anthropicBody(model: model, messages: messages, tools: tools),
          {
            'anthropic-version': '2023-06-01',
            if (key != null && bearerAuth) 'Authorization': 'Bearer $key',
            if (key != null && !bearerAuth) 'x-api-key': key,
          },
        );
        return parseAnthropicReply(json);
    }
  }

  /// `.../v1/messages`；基础地址已经以 `/v1` 结尾时不再重复。
  String get _anthropicUrl =>
      _base.endsWith('/v1') ? '$_base/messages' : '$_base/v1/messages';

  static String? _nonEmpty(String? value) {
    final t = value?.trim() ?? '';
    return t.isEmpty ? null : t;
  }

  // ── OpenAI chat/completions

  static Map<String, dynamic> requestBody({
    required String model,
    required List<AiMessage> messages,
    required List<AiTool> tools,
  }) => {
    'model': model,
    'messages': [for (final m in messages) _message(m)],
    if (tools.isNotEmpty)
      'tools': [
        for (final t in tools)
          {
            'type': 'function',
            'function': {
              'name': t.name,
              'description': t.description,
              'parameters': t.parameters,
            },
          },
      ],
  };

  static Map<String, dynamic> _message(AiMessage m) {
    if (m.role == 'tool') {
      return {
        'role': 'tool',
        'tool_call_id': m.toolCallId,
        'content': m.content ?? '',
      };
    }
    if (m.role == 'assistant' && m.toolCalls.isNotEmpty) {
      return {
        'role': 'assistant',
        'content': m.content,
        'tool_calls': [
          for (final call in m.toolCalls)
            {
              'id': call.id,
              'type': 'function',
              'function': {
                'name': call.name,
                'arguments': jsonEncode(call.arguments),
              },
            },
        ],
      };
    }
    return {'role': m.role, 'content': m.content ?? ''};
  }

  static AiReply parseReply(Map<String, dynamic> json) {
    final choices = json['choices'];
    if (choices is! List || choices.isEmpty || choices.first is! Map) {
      throw const AiError('模型没有返回内容');
    }
    final message = (choices.first as Map)['message'];
    if (message is! Map) throw const AiError('模型返回的消息格式无效');
    final text =
        message['content'] is String &&
            (message['content'] as String).isNotEmpty
        ? message['content'] as String
        : null;
    final raw = message['tool_calls'];
    final calls = <AiToolCall>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is! Map || item['function'] is! Map) {
          throw const AiError('模型返回的工具调用格式无效');
        }
        final function = item['function'] as Map;
        final name = function['name'];
        final arguments = function['arguments'];
        if (name is! String) throw const AiError('模型返回的工具调用没有名字');
        Map<String, dynamic> decoded;
        try {
          final value = arguments is String && arguments.isNotEmpty
              ? jsonDecode(arguments)
              : <String, dynamic>{};
          if (value is! Map) throw const FormatException('not an object');
          decoded = Map<String, dynamic>.from(value);
        } on FormatException {
          throw AiError('工具 $name 的参数不是有效的 JSON');
        }
        calls.add(
          AiToolCall(
            id: '${item['id'] ?? name}',
            name: name,
            arguments: decoded,
          ),
        );
      }
    }
    if (text == null && calls.isEmpty) throw const AiError('模型没有返回内容');
    return AiReply(text: text, toolCalls: calls);
  }

  // ── OpenAI responses

  static Map<String, dynamic> responsesBody({
    required String model,
    required List<AiMessage> messages,
    required List<AiTool> tools,
  }) {
    final instructions = [
      for (final m in messages)
        if (m.role == 'system' && (m.content ?? '').isNotEmpty) m.content!,
    ].join('\n\n');
    final input = <Map<String, dynamic>>[];
    for (final m in messages) {
      if (m.role == 'system') continue;
      if (m.role == 'tool') {
        input.add({
          'type': 'function_call_output',
          'call_id': m.toolCallId,
          'output': m.content ?? '',
        });
        continue;
      }
      if (m.role == 'assistant' && m.toolCalls.isNotEmpty) {
        if ((m.content ?? '').isNotEmpty) {
          input.add({'role': 'assistant', 'content': m.content});
        }
        for (final call in m.toolCalls) {
          input.add({
            'type': 'function_call',
            'call_id': call.id,
            'name': call.name,
            'arguments': jsonEncode(call.arguments),
          });
        }
        continue;
      }
      input.add({
        'role': m.role == 'assistant' ? 'assistant' : 'user',
        'content': m.content ?? '',
      });
    }
    return {
      'model': model,
      if (instructions.isNotEmpty) 'instructions': instructions,
      'input': input,
      if (tools.isNotEmpty)
        'tools': [
          for (final t in tools)
            {
              'type': 'function',
              'name': t.name,
              'description': t.description,
              'parameters': t.parameters,
            },
        ],
    };
  }

  static AiReply parseResponsesReply(Map<String, dynamic> json) {
    final error = json['error'];
    if (error is Map) {
      throw AiError('模型服务返回错误：${error['message'] ?? '未知错误'}');
    }
    final output = json['output'];
    if (output is! List) throw const AiError('模型返回的内容格式无效');
    final texts = <String>[];
    final calls = <AiToolCall>[];
    for (final item in output) {
      if (item is! Map) continue;
      switch (item['type']) {
        case 'message':
          final content = item['content'];
          if (content is List) {
            for (final part in content) {
              if (part is Map &&
                  part['type'] == 'output_text' &&
                  part['text'] is String) {
                final t = part['text'] as String;
                if (t.isNotEmpty) texts.add(t);
              }
            }
          }
        case 'function_call':
          final name = item['name'];
          if (name is! String) throw const AiError('模型返回的工具调用没有名字');
          final raw = item['arguments'];
          Map<String, dynamic> args;
          try {
            final value = raw is String && raw.isNotEmpty
                ? jsonDecode(raw)
                : <String, dynamic>{};
            if (value is! Map) throw const FormatException('not an object');
            args = Map<String, dynamic>.from(value);
          } on FormatException {
            throw AiError('工具 $name 的参数不是有效的 JSON');
          }
          calls.add(
            AiToolCall(
              id: '${item['call_id'] ?? name}',
              name: name,
              arguments: args,
            ),
          );
      }
    }
    final text = texts.isEmpty ? null : texts.join('\n');
    if (text == null && calls.isEmpty) throw const AiError('模型没有返回内容');
    return AiReply(text: text, toolCalls: calls);
  }

  // ── Anthropic messages

  static const _maxTokens = 4096;

  static Map<String, dynamic> anthropicBody({
    required String model,
    required List<AiMessage> messages,
    required List<AiTool> tools,
  }) {
    final system = [
      for (final m in messages)
        if (m.role == 'system' && (m.content ?? '').isNotEmpty) m.content!,
    ].join('\n\n');
    final turns = <Map<String, dynamic>>[];
    for (final m in messages) {
      if (m.role == 'system') continue;
      if (m.role == 'tool') {
        final block = {
          'type': 'tool_result',
          'tool_use_id': m.toolCallId,
          'content': m.content ?? '',
        };
        // Consecutive results share one user turn.
        final last = turns.isEmpty ? null : turns.last;
        if (last != null && last['role'] == 'user' && last['content'] is List) {
          (last['content'] as List).add(block);
        } else {
          turns.add({
            'role': 'user',
            'content': [block],
          });
        }
        continue;
      }
      if (m.role == 'assistant' && m.toolCalls.isNotEmpty) {
        turns.add({
          'role': 'assistant',
          'content': [
            if ((m.content ?? '').isNotEmpty)
              {'type': 'text', 'text': m.content},
            for (final call in m.toolCalls)
              {
                'type': 'tool_use',
                'id': call.id,
                'name': call.name,
                'input': call.arguments,
              },
          ],
        });
        continue;
      }
      final role = m.role == 'assistant' ? 'assistant' : 'user';
      if (role == 'user') {
        // Anthropic 要求 user/assistant 交替；上一次提问失败后没有回答，
        // 下一句就会紧挨着它。两句话并进同一个 user 轮次，否则服务端直接拒收。
        final last = turns.isEmpty ? null : turns.last;
        if (last != null && last['role'] == 'user') {
          final text = m.content ?? '';
          if (text.isEmpty) continue;
          final content = last['content'];
          if (content is List) {
            content.add({'type': 'text', 'text': text});
          } else {
            last['content'] = content is String && content.isNotEmpty
                ? '$content\n\n$text'
                : text;
          }
          continue;
        }
      }
      turns.add({'role': role, 'content': m.content ?? ''});
    }
    return {
      'model': model,
      'max_tokens': _maxTokens,
      if (system.isNotEmpty) 'system': system,
      'messages': turns,
      if (tools.isNotEmpty)
        'tools': [
          for (final t in tools)
            {
              'name': t.name,
              'description': t.description,
              'input_schema': t.parameters,
            },
        ],
    };
  }

  static AiReply parseAnthropicReply(Map<String, dynamic> json) {
    final error = json['error'];
    if (json['type'] == 'error' || error is Map) {
      final message = error is Map ? error['message'] : null;
      throw AiError('模型服务返回错误：${message ?? '未知错误'}');
    }
    final content = json['content'];
    if (content is! List) throw const AiError('模型返回的内容格式无效');
    final texts = <String>[];
    final calls = <AiToolCall>[];
    for (final block in content) {
      if (block is! Map) continue;
      switch (block['type']) {
        case 'text':
          if (block['text'] is String && (block['text'] as String).isNotEmpty) {
            texts.add(block['text'] as String);
          }
        case 'tool_use':
          final name = block['name'];
          final input = block['input'];
          if (name is! String) throw const AiError('模型返回的工具调用没有名字');
          calls.add(
            AiToolCall(
              id: '${block['id'] ?? name}',
              name: name,
              arguments: input is Map
                  ? Map<String, dynamic>.from(input)
                  : <String, dynamic>{},
            ),
          );
      }
    }
    final text = texts.isEmpty ? null : texts.join('\n');
    if (text == null && calls.isEmpty) throw const AiError('模型没有返回内容');
    return AiReply(text: text, toolCalls: calls);
  }
}
