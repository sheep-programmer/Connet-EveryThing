import 'dart:convert';

import 'package:cet_app/ai/ai_agent.dart';
import 'package:cet_app/ai/ai_client.dart';
import 'package:cet_app/ai/cet_toolbox.dart';
import 'package:cet_app/core/app_operations.dart';
import 'package:cet_app/data/app_models.dart';
import 'package:flutter_test/flutter_test.dart';

/// Hands back the scripted model replies in order and records every request.
class _Script implements AiTransport {
  _Script(this.replies);

  final List<Map<String, dynamic>> replies;
  final List<Map<String, dynamic>> requests = [];

  @override
  Future<Map<String, dynamic>> post(
    Uri url,
    Map<String, dynamic> body,
    Map<String, String> headers,
  ) async {
    requests.add(body);
    return replies.removeAt(0);
  }
}

/// 和 [_Script] 一样按顺序回复，但允许把某一步写成一个要抛出的 [AiError]。
class _Flaky implements AiTransport {
  _Flaky(this.replies);

  final List<Object> replies;
  final List<Map<String, dynamic>> requests = [];

  @override
  Future<Map<String, dynamic>> post(
    Uri url,
    Map<String, dynamic> body,
    Map<String, String> headers,
  ) async {
    requests.add(body);
    final next = replies.removeAt(0);
    if (next is AiError) throw next;
    return next as Map<String, dynamic>;
  }
}

Map<String, dynamic> _anthropicText(String text) => {
  'content': [
    {'type': 'text', 'text': text},
  ],
};

Map<String, dynamic> _text(String text) => {
  'choices': [
    {
      'message': {'role': 'assistant', 'content': text},
    },
  ],
};

Map<String, dynamic> _call(String id, String name, Map<String, Object?> args) =>
    {
      'choices': [
        {
          'message': {
            'role': 'assistant',
            'content': null,
            'tool_calls': [
              {
                'id': id,
                'type': 'function',
                'function': {'name': name, 'arguments': jsonEncode(args)},
              },
            ],
          },
        },
      ],
    };

/// Records calls to the core and answers from fixed data.
class _Apps implements AppOperations {
  final acts = <String>[];
  final launches = <String>[];
  bool failTree = false;

  static const _entry = AppEntry(
    bundleId: 'com.apple.TextEdit',
    name: '文本编辑',
    version: '1.20',
    path: '/System/Applications/TextEdit.app',
  );

  @override
  Future<AppInventory> apps(String nodeId) async => const AppInventory(
    supported: true,
    reason: '',
    accessibilityTrusted: true,
    apps: [_entry],
  );

  @override
  Future<UiTree> uiTree(String nodeId, String bundleId) async {
    if (failTree) throw const AppError('这是密码或钥匙串类应用，AI 不能读取或操作它');
    return UiTree(
      bundleId: bundleId,
      window: '无标题',
      truncated: false,
      elements: const [
        UiElement(
          id: '0',
          role: 'AXWindow',
          name: '无标题',
          value: null,
          secure: false,
          actions: [],
        ),
        UiElement(
          id: '0.0',
          role: 'AXButton',
          name: '保存',
          value: null,
          secure: false,
          actions: ['AXPress'],
        ),
      ],
    );
  }

  @override
  Future<AppLaunchResult> launch(String nodeId, String bundleId) async {
    launches.add(bundleId);
    return const AppLaunchResult.pending('approval-1');
  }

  @override
  Future<AppFront> front(String nodeId) async => const AppFront(
    bundleId: 'com.example.front',
    name: 'Front',
    sensitive: false,
  );

  @override
  Future<AppLogs> logs(
    String nodeId,
    String bundleId, {
    int minutes = 15,
    int limit = 100,
    String? contains,
  }) async => const AppLogs(
    source: 'test',
    executable: 'Test',
    lines: [],
    truncated: false,
  );

  @override
  Future<AppActResult> act(
    String nodeId,
    String bundleId, {
    String? element,
    String? expectRole,
    String? expectName,
    AppUiFind? find,
    String? expectWindow,
    required AppUiActKind kind,
    String? text,
  }) async {
    acts.add('$element/$expectRole/${kind.name}/${text ?? ''}');
    return const AppActResult.pending('approval-2');
  }
}

CetToolbox _toolbox(_Apps apps, {String? screen}) =>
    CetToolbox(apps: apps, nodeId: 'desk', terminalScreen: () => screen);

void main() {
  test('the model can only see tools for reading and for requesting; none of them approve', () {
    final names = _toolbox(_Apps()).tools.map((t) => t.name).toSet();
    expect(names, {
      'apps_list',
      'app_front',
      'app_ui_tree',
      'app_logs',
      'app_launch',
      'app_ui_act',
      'terminal_screen',
      'terminal_suggest',
    });
    expect(
      names.any((n) => n.contains('approve') || n.contains('reject')),
      isFalse,
    );
  });

  test('a question that needs a tool gets the tool result and then the final answer', () async {
    final script = _Script([
      _call('c1', 'apps_list', {}),
      _text('一共 1 个应用：文本编辑。'),
    ]);
    final agent = AiAgent(
      client: AiClient(endpoint: 'http://x/v1', model: 'm', transport: script),
      toolbox: _toolbox(_Apps()),
    );
    final steps = await agent.send('有哪些应用？');

    expect(steps.map((s) => s.kind), [
      AiStepKind.toolCall,
      AiStepKind.toolResult,
      AiStepKind.text,
    ]);
    expect(steps[0].toolName, 'apps_list');
    expect(steps[1].result.toString(), contains('com.apple.TextEdit'));
    expect(steps[2].text, '一共 1 个应用：文本编辑。');

    // The second request carries the tool result, tied to the call id the model used.
    final messages = script.requests[1]['messages']! as List;
    expect(messages.last, containsPair('role', 'tool'));
    expect(messages.last, containsPair('tool_call_id', 'c1'));
  });

  test('asking to launch an app only queues it; the agent is told it cannot approve', () async {
    final apps = _Apps();
    final script = _Script([
      _call('c1', 'app_launch', {'bundle_id': 'com.apple.TextEdit'}),
      _text('已提交，等本机 owner 批准。'),
    ]);
    final agent = AiAgent(
      client: AiClient(endpoint: 'http://x/v1', model: 'm', transport: script),
      toolbox: _toolbox(apps),
    );
    final steps = await agent.send('打开文本编辑');
    expect(apps.launches, ['com.apple.TextEdit']);
    expect(steps[1].result.toString(), contains('pending_approval'));
    expect(steps[1].result.toString(), contains('approval-1'));
  });

  test('a button press is sent with the element, the role the model read, and the action', () async {
    final apps = _Apps();
    final toolbox = _toolbox(apps);
    final result = await toolbox.run(
      const AiToolCall(
        id: 'c',
        name: 'app_ui_act',
        arguments: {
          'bundle_id': 'com.apple.TextEdit',
          'element': '0.0',
          'expect_role': 'AXButton',
          'expect_name': '保存',
          'action': 'press',
        },
      ),
    );
    expect(apps.acts, ['0.0/AXButton/press/']);
    expect(result, {'status': 'pending_approval', 'approval_id': 'approval-2'});
  });

  test('typing text is passed through as set_text', () async {
    final apps = _Apps();
    await _toolbox(apps).run(
      const AiToolCall(
        id: 'c',
        name: 'app_ui_act',
        arguments: {
          'bundle_id': 'com.apple.TextEdit',
          'element': '0.1',
          'expect_role': 'AXTextField',
          'action': 'set_text',
          'text': '你好',
        },
      ),
    );
    expect(apps.acts, ['0.1/AXTextField/setText/你好']);
  });

  test(
    'a refused read becomes a tool error the model can explain, not a crash',
    () async {
      final apps = _Apps()..failTree = true;
      final script = _Script([
        _call('c1', 'app_ui_tree', {'bundle_id': 'com.bitwarden.desktop'}),
        _text('这个应用是密码类应用，AI 不能读取。'),
      ]);
      final agent = AiAgent(
        client: AiClient(
          endpoint: 'http://x/v1',
          model: 'm',
          transport: script,
        ),
        toolbox: _toolbox(apps),
      );
      final steps = await agent.send('看看密码应用');
      expect(steps[1].isError, isTrue);
      expect(steps[1].result.toString(), contains('密码或钥匙串'));
      expect(steps[2].text, '这个应用是密码类应用，AI 不能读取。');
    },
  );

  test('terminal_screen returns what is on the terminal; with no terminal open it says so', () async {
    final ok = await _toolbox(
      _Apps(),
      screen: '\$ ls\nREADME.md',
    ).run(const AiToolCall(id: 'c', name: 'terminal_screen', arguments: {}));
    expect(ok, {'text': '\$ ls\nREADME.md'});

    final none = await _toolbox(_Apps())
        .run(const AiToolCall(id: 'c', name: 'terminal_screen', arguments: {}));
    expect(none.toString(), contains('没有打开的终端'));
  });

  test(
    'terminal_suggest only proposes a command; nothing is typed or run',
    () async {
      final result = await _toolbox(_Apps()).run(
        const AiToolCall(
          id: 'c',
          name: 'terminal_suggest',
          arguments: {'command': 'df -h'},
        ),
      );
      expect(result, {'status': 'suggested', 'command': 'df -h'});
    },
  );

  test('an unknown tool name is answered with an error instead of stopping the conversation', () async {
    final result = await _toolbox(_Apps())
        .run(const AiToolCall(id: 'c', name: 'reboot_device', arguments: {}));
    expect(result.toString(), contains('没有这个工具'));
  });

  test('模型失败后，下一句仍能送出（Anthropic 的 user 轮次不能相邻）', () async {
    final script = _Flaky([
      const AiError('模型服务返回 500：内部错误'),
      _anthropicText('第二句的回答'),
    ]);
    final agent = AiAgent(
      client: AiClient(
        endpoint: 'http://x/v1',
        model: 'm',
        protocol: AiProtocol.anthropicMessages,
        transport: script,
      ),
      toolbox: _toolbox(_Apps()),
    );

    await expectLater(agent.send('第一句'), throwsA(isA<AiError>()));
    await agent.send('第二句');

    final turns = script.requests[1]['messages']! as List;
    expect(
      [for (final t in turns) (t as Map)['role']],
      ['user'],
      reason: '两次提问挨在一起时并成一个 user 轮次，而不是 user/user 相邻',
    );
    final body = jsonEncode(turns);
    expect(body, contains('第一句'), reason: '失败的那句没有被悄悄丢掉');
    expect(body, contains('第二句'));
  });

  test(
    'the loop stops after the step limit instead of looping forever',
    () async {
      final script = _Script([
        for (var i = 0; i < 10; i++) _call('c$i', 'apps_list', {}),
      ]);
      final agent = AiAgent(
        client: AiClient(
          endpoint: 'http://x/v1',
          model: 'm',
          transport: script,
        ),
        toolbox: _toolbox(_Apps()),
        maxSteps: 3,
      );
      await expectLater(agent.send('一直查'), throwsA(isA<AiError>()));
    },
  );

  test(
    'each step is reported as soon as it happens, not only at the end',
    () async {
      final script = _Script([_call('c1', 'apps_list', {}), _text('完成')]);
      final agent = AiAgent(
        client: AiClient(
          endpoint: 'http://x/v1',
          model: 'm',
          transport: script,
        ),
        toolbox: _toolbox(_Apps()),
      );
      final seen = <AiStepKind>[];
      await agent.send('列出', onStep: (step) => seen.add(step.kind));
      expect(seen, [
        AiStepKind.toolCall,
        AiStepKind.toolResult,
        AiStepKind.text,
      ]);
    },
  );
}
