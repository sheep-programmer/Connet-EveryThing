import 'package:cet_app/ai/acp/acp_agents.dart';
import 'package:cet_app/ai/ai_client.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/features/terminal/ai_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'acp_fake_agent.dart';

/// 假的模型传输层：记下每次请求，回复固定文字。
class _FakeTransport implements AiTransport {
  _FakeTransport(this.reply);

  final String reply;
  final List<Map<String, dynamic>> bodies = [];

  @override
  Future<Map<String, dynamic>> post(
    Uri url,
    Map<String, dynamic> body,
    Map<String, String> headers,
  ) async {
    bodies.add(body);
    return {
      'choices': [
        {
          'message': {'content': reply},
        },
      ],
    };
  }
}

/// 真实等待（不用 pumpAndSettle：连接动画会一直转）。
Future<void> _until(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 400 && finder.evaluate().isEmpty; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump();
  }
  expect(finder, findsWidgets);
}

/// agent 的回复用 SelectableText 显示，所以按内容找，不能用 textContaining。
Finder _reply(String part) => find.byWidgetPredicate(
  (w) => w is SelectableText && (w.data ?? '').contains(part),
);

Future<void> _mount(
  WidgetTester tester, {
  String? nodeId = 'desk',
  bool isLocal = true,
  bool localAgents = true,
  FakeAgent? agent,
  String? Function()? selected,
  String? Function(String id)? output,
  List<AcpDetected> found = const [],
  AiServiceChoice? apiService,
  AiTransport? apiTransport,
  ValueChanged<AiServiceChoice>? onSaveApi,
}) async {
  tester.view.physicalSize = const Size(600, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark, platform: TargetPlatform.macOS),
      home: Scaffold(
        body: TerminalAiPanel(
          nodeId: nodeId,
          nodeName: '笔记本 air',
          isLocal: isLocal,
          localAgents: localAgents,
          selectedText: selected,
          terminalScreen: output ?? (_) => 'README.md\n\$ ',
          workingDirectory: '/Users/me',
          loadAgents: () async => found,
          connector: agent?.connect,
          apiService: apiService,
          apiTransport: apiTransport,
          onSaveApi: onSaveApi,
          onClose: () {},
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 100));
}

/// 挂载一个已安装的 Codex，点它连上，进入对话界面。
Future<void> _connectCodex(WidgetTester tester, FakeAgent agent) async {
  await _mount(
    tester,
    agent: agent,
    found: [
      fakeDetected(
        id: 'codex',
        name: 'Codex',
        path: '/usr/local/bin/codex-acp',
      ),
    ],
  );
  await _until(tester, find.text('已安装'));
  await tester.tap(find.text('Codex'));
  await tester.pump();
  await _until(tester, find.byKey(const ValueKey('ai-input')));
}

/// 在输入框里打字并发送。输入后要先跑一帧，发送按钮才会按新内容变成可用。
Future<void> _typeAndSend(WidgetTester tester, String text) async {
  await tester.enterText(find.byKey(const ValueKey('ai-input')), text);
  await tester.pump();
  await tester.tap(find.byKey(const ValueKey('send')));
  await tester.pump();
}

void main() {
  setUp(() {
    // 「已复制安装命令」会走剪贴板，测试里给个空实现。
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async => null,
        );
  });

  testWidgets('没有终端时提示先打开一个终端', (tester) async {
    await _mount(tester, nodeId: null);
    expect(find.text('先打开一个终端'), findsOneWidget);
    expect(find.byKey(const ValueKey('ai-input')), findsNothing);
  });

  testWidgets('远程设备：只显示 API 登录，本机 agent 不出现', (tester) async {
    await _mount(
      tester,
      nodeId: 'nas',
      isLocal: false,
      found: [
        fakeDetected(id: 'codex', name: 'Codex', path: '/usr/bin/codex-acp'),
      ],
    );
    expect(find.text('远程设备只能通过 API 登录。'), findsOneWidget);
    expect(find.text('API 登录'), findsOneWidget);
    expect(find.text('Codex'), findsNothing);
  });

  testWidgets('手机：只显示 API 登录，不检测也不列本机 agent', (tester) async {
    await _mount(
      tester,
      localAgents: false,
      found: [
        fakeDetected(id: 'codex', name: 'Codex', path: '/usr/bin/codex-acp'),
      ],
    );
    expect(find.text('手机上只能通过 API 登录。'), findsOneWidget);
    expect(find.text('API 登录'), findsOneWidget);
    expect(find.text('Codex'), findsNothing);
    expect(find.text('重新检测'), findsNothing);
  });

  testWidgets('API 未配置：点一下展开表单，保存后用模型服务连上并能对话', (tester) async {
    final transport = _FakeTransport('你好，我是模型');
    AiServiceChoice? saved;
    await _mount(
      tester,
      localAgents: false,
      apiTransport: transport,
      onSaveApi: (c) => saved = c,
    );
    expect(find.text('未配置'), findsOneWidget);

    await tester.tap(find.text('API 登录'));
    await tester.pump();
    await tester.enterText(
      find.byKey(const ValueKey('api-endpoint')),
      'https://api.example.com/v1',
    );
    await tester.enterText(find.byKey(const ValueKey('api-model')), 'm1');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('api-save')));
    await tester.pump();
    await _until(tester, find.byKey(const ValueKey('ai-input')));

    expect(saved?.endpoint, 'https://api.example.com/v1');
    expect(saved?.model, 'm1');
    expect(find.text('已连接 API · m1'), findsOneWidget);

    await _typeAndSend(tester, '你好');
    await _until(tester, _reply('你好，我是模型'));
    expect(transport.bodies, hasLength(1));
  });

  testWidgets('API 表单：地址或模型名为空时不保存', (tester) async {
    AiServiceChoice? saved;
    await _mount(tester, localAgents: false, onSaveApi: (c) => saved = c);
    await tester.tap(find.text('API 登录'));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('api-save')));
    await tester.pump();

    expect(find.text('地址和模型名都要填'), findsOneWidget);
    expect(saved, isNull);
    expect(find.byKey(const ValueKey('ai-input')), findsNothing);
  });

  testWidgets('API 已配置：行上直接显示模型名，点一下就连接，不展开表单', (tester) async {
    final transport = _FakeTransport('好的');
    await _mount(
      tester,
      localAgents: false,
      apiTransport: transport,
      apiService: const AiServiceChoice(
        endpoint: 'https://api.example.com/v1',
        model: 'gpt-x',
      ),
    );
    expect(find.text('gpt-x'), findsOneWidget);
    expect(find.byKey(const ValueKey('api-endpoint')), findsNothing);

    await tester.tap(find.text('API 登录'));
    await tester.pump();
    await _until(tester, find.byKey(const ValueKey('ai-input')));
    expect(find.text('已连接 API · gpt-x'), findsOneWidget);
  });

  testWidgets('选择页：装好的标已安装，没装的标未安装，Gemini 标未验证', (tester) async {
    await _mount(
      tester,
      found: [
        fakeDetected(
          id: 'codex',
          name: 'Codex',
          path: '/usr/local/bin/codex-acp',
        ),
      ],
    );
    await _until(tester, find.text('已安装'));

    expect(find.text('选一个 agent 接入'), findsOneWidget);
    expect(find.text('Codex'), findsOneWidget);
    expect(find.text('已安装'), findsOneWidget);
    expect(find.text('未安装'), findsNWidgets(2));
    expect(find.text('未验证'), findsOneWidget);
  });

  testWidgets('点装好的 Codex 连接，连上后显示已连接', (tester) async {
    final agent = FakeAgent(name: 'codex-acp', title: 'Codex');
    await _connectCodex(tester, agent);

    expect(agent.cwd, '/Users/me');
    expect(find.text('已连接 Codex'), findsOneWidget);
  });

  testWidgets('没装的 agent 点一下只复制安装命令，不会连接', (tester) async {
    final agent = FakeAgent();
    await _mount(tester, agent: agent);
    await _until(tester, find.text('未安装'));

    await tester.tap(find.text('Codex'));
    await tester.pump();
    await _until(tester, find.text('已复制安装命令'));

    expect(agent.cwd, isNull);
    expect(find.byKey(const ValueKey('ai-input')), findsNothing);
  });

  testWidgets('发消息：终端屏幕只作为背景发给 agent，界面里看不到', (tester) async {
    final agent = FakeAgent(name: 'codex-acp', title: 'Codex');
    await _connectCodex(tester, agent);

    await _typeAndSend(tester, '为什么报错');
    await _until(tester, _reply('我看到了'));

    final sent = (agent.prompts.single['prompt'] as List).single as Map;
    final text = sent['text'] as String;
    expect(text, contains('README.md'));
    expect(text, endsWith('为什么报错'));
    expect(find.textContaining('README.md'), findsNothing);
    expect(find.text('为什么报错'), findsOneWidget);
  });

  testWidgets('agent 请求批准：显示卡片，点允许一次后 agent 收到 allow', (tester) async {
    final agent = FakeAgent(
      name: 'codex-acp',
      title: 'Codex',
      askPermission: true,
      replies: ['我来运行。'],
    );
    await _connectCodex(tester, agent);

    await _typeAndSend(tester, '跑一下 ls');
    await _until(tester, find.text('需要你批准'));
    expect(find.text('允许一次'), findsOneWidget);

    await tester.tap(find.text('允许一次'));
    await tester.pump();
    await _until(tester, find.byKey(const ValueKey('send')));

    expect(agent.permissionAnswers.single['optionId'], 'allow');
    expect(find.text('需要你批准'), findsOneWidget);
  });

  test('附带内容先遮盖常见敏感值，再限制行数和长度', () {
    final text = prepareTerminalExcerpt(
      'hello\r\npassword=ask-before\r\nBearer fake-key\n-----BEGIN PRIVATE KEY-----\nabc\n-----END PRIVATE KEY-----',
    );
    expect(text, contains('hello'));
    for (final secret in ['ask-before', 'fake-key', 'abc']) {
      expect(text, isNot(contains(secret)));
    }
    expect(
      prepareTerminalExcerpt(List.generate(100, (n) => '$n').join('\n'))
          .split('\n')
          .length,
      80,
    );
    expect(
      prepareTerminalExcerpt('中' * 15000).length,
      lessThanOrEqualTo(12002),
    );
  });

  testWidgets('在发送范围中预览选区，发送后不继续附带选区或整屏', (tester) async {
    final agent = FakeAgent();
    await _mount(
      tester,
      agent: agent,
      found: [fakeDetected()],
      selected: () => 'selected line\npassword=do-not-share',
      output: (_) => 'full screen',
    );
    await _until(tester, find.text('已安装'));
    await tester.tap(find.text('Codex'));
    await _until(tester, find.byKey(const ValueKey('ai-input')));
    await tester.tap(find.byKey(const ValueKey('ai-context')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ai-scope-selection')));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 行'), findsOneWidget);
    await _typeAndSend(tester, '解释选区');
    await _until(tester, _reply('我看到了'));
    final first = agent.prompts.single.toString();
    expect(first, contains('selected line'));
    expect(first, isNot(contains('full screen')));
    expect(first, isNot(contains('do-not-share')));
    expect(find.text('只发问题'), findsOneWidget);
    await _until(tester, find.byKey(const ValueKey('send')));
    await _typeAndSend(tester, '第二问');
    await _until(tester, find.byKey(const ValueKey('send')));
    expect(agent.prompts, hasLength(2));
    expect(agent.prompts.last.toString(), isNot(contains('selected line')));
    expect(agent.prompts.last.toString(), isNot(contains('full screen')));
  });

  testWidgets('快捷提问只填入草稿，回车发送、代码块支持独立复制', (tester) async {
    final agent = FakeAgent(replies: ['查看当前目录\n```bash\npwd\n```']);
    await _connectCodex(tester, agent);
    await tester.tap(find.text('定位报错'));
    await tester.pump();
    expect(agent.prompts, isEmpty);
    final field = find.byKey(const ValueKey('ai-input'));
    expect(tester.widget<TextField>(field).controller!.text, contains('只读'));
    await tester.enterText(field, '/');
    await tester.pump();
    await tester.tap(find.text('解释输出').last);
    await tester.pump();
    expect(tester.widget<TextField>(field).controller!.text, startsWith('解释'));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await _until(tester, find.byTooltip('复制代码'));
    expect(agent.prompts, hasLength(1));
    String? copied;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = call.arguments['text'] as String;
          }
          return null;
        });
    await tester.tap(find.byTooltip('复制代码'));
    await tester.pump();
    expect(copied, 'pwd');
    expect(agent.prompts, hasLength(1));
  });

  testWidgets('新对话与历史回顾不向新模型重复发送旧消息', (tester) async {
    final transport = _FakeTransport('第一段回复');
    await _mount(
      tester,
      localAgents: false,
      apiService: const AiServiceChoice(
        endpoint: 'https://api.example.com/v1',
        model: 'local-test',
      ),
      apiTransport: transport,
    );
    await tester.tap(find.text('API 登录'));
    await _until(tester, find.byKey(const ValueKey('ai-input')));
    await _typeAndSend(tester, '旧问题');
    await _until(tester, _reply('第一段回复'));
    await _until(tester, find.byKey(const ValueKey('send')));
    await tester.tap(find.byKey(const ValueKey('ai-more')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('新对话'));
    await tester.pumpAndSettle();
    await _until(tester, find.byKey(const ValueKey('ai-input')));
    expect(find.text('旧问题'), findsNothing);
    await _typeAndSend(tester, '新问题');
    await _until(tester, _reply('第一段回复'));
    expect(transport.bodies, hasLength(2));
    expect(transport.bodies.last.toString(), isNot(contains('旧问题')));
    await tester.tap(find.byKey(const ValueKey('ai-more')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('对话记录（1）'));
    await tester.pumpAndSettle();
    expect(find.text('旧问题'), findsOneWidget);
    expect(transport.bodies, hasLength(2));
  });

  testWidgets('未开终端的独立对话不读取屏幕，也不启动本机工具', (tester) async {
    final transport = _FakeTransport('独立回答');
    await _mount(
      tester,
      nodeId: null,
      output: (_) => throw StateError('不应读取屏幕'),
      apiService: const AiServiceChoice(
        endpoint: 'https://api.example.com/v1',
        model: 'standalone',
      ),
      apiTransport: transport,
    );
    await tester.tap(find.byKey(const ValueKey('ai-standalone')));
    await tester.pump();
    expect(find.text('重新检测'), findsNothing);
    await tester.tap(find.text('API 登录'));
    await _until(tester, find.byKey(const ValueKey('ai-input')));
    expect(find.byKey(const ValueKey('ai-context')), findsNothing);
    await _typeAndSend(tester, '单独提问');
    await _until(tester, _reply('独立回答'));
    expect(transport.bodies.single.toString(), contains('单独提问'));
    expect(transport.bodies.single.toString(), isNot(contains('README.md')));
  });
}
