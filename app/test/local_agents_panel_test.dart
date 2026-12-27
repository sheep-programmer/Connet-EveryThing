import 'package:cet_app/ai/ai_client.dart';
import 'package:cet_app/ai/local_agents.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/features/settings/local_agents_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _codex = '''
model = "qwen3"
model_provider = "relay"
[model_providers.relay]
name = "Relay Gateway"
base_url = "http://127.0.0.1:3425/v1"
wire_api = "chat"
''';

const _codexWithEnvKey = '''
model = "qwen3"
model_provider = "relay"
[model_providers.relay]
name = "Relay Gateway"
base_url = "http://127.0.0.1:3425/v1"
env_key = "RELAY_API_KEY"
wire_api = "chat"
''';

LocalFiles _files(
  Map<String, String> contents, {
  Map<String, String> env = const {},
}) => LocalFiles(
  home: '/Users/me',
  env: env,
  exists: (p) =>
      contents.containsKey(p) || contents.keys.any((k) => k.startsWith('$p/')),
  read: (p) => contents[p],
);

Future<void> _pump(
  WidgetTester tester,
  LocalFiles? files, {
  void Function(AiServiceChoice)? onUse,
}) async {
  tester.view.physicalSize = const Size(800, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark, platform: TargetPlatform.macOS),
      home: Scaffold(
        body: SingleChildScrollView(
          child: LocalAgentsPanel(
            loadFiles: () async => files,
            onUseService: onUse ?? (_) {},
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('nothing is read until the user asks to check the machine', (
    tester,
  ) async {
    await _pump(tester, _files({'/Users/me/.codex/config.toml': _codex}));
    expect(find.text('Relay Gateway'), findsNothing);
    expect(find.text('检测本机'), findsOneWidget);
  });

  testWidgets(
    'after checking, Codex shows its custom service and offers to use it',
    (tester) async {
      AiServiceChoice? chosen;
      await _pump(
        tester,
        _files({
          '/Users/me/.codex/config.toml': _codex,
          '/Users/me/.codex/auth.json': '{}',
        }),
        onUse: (s) => chosen = s,
      );
      await tester.tap(find.text('检测本机'));
      await tester.pump();
      expect(find.textContaining('Relay Gateway'), findsOneWidget);
      expect(find.textContaining('http://127.0.0.1:3425/v1'), findsOneWidget);

      await tester.tap(find.text('用这个服务'));
      await tester.pump();
      expect(chosen?.endpoint, 'http://127.0.0.1:3425/v1');
      expect(chosen?.model, 'qwen3');
      expect(chosen?.protocol, AiProtocol.openaiChat);
      expect(chosen?.apiKey, isNull);
    },
  );

  testWidgets(
    'a key named by the config is passed on, and the card only says it was read',
    (tester) async {
      AiServiceChoice? chosen;
      await _pump(
        tester,
        _files(
          {'/Users/me/.codex/config.toml': _codexWithEnvKey},
          env: const {'RELAY_API_KEY': 'test-env-key-value'},
        ),
        onUse: (s) => chosen = s,
      );
      await tester.tap(find.text('检测本机'));
      await tester.pump();
      expect(find.textContaining('已读取'), findsOneWidget);
      expect(find.textContaining('test-env-key-value'), findsNothing);
      await tester.tap(find.text('用这个服务'));
      await tester.pump();
      expect(chosen?.apiKey, 'test-env-key-value');
    },
  );

  testWidgets('a key the environment should provide but does not is said so', (
    tester,
  ) async {
    await _pump(
      tester,
      _files({'/Users/me/.codex/config.toml': _codexWithEnvKey}),
    );
    await tester.tap(find.text('检测本机'));
    await tester.pumpAndSettle();
    expect(find.textContaining('RELAY_API_KEY'), findsOneWidget);
    expect(find.textContaining('未设置'), findsOneWidget);
  });

  testWidgets(
    'a Responses Codex service is offered over the Responses protocol',
    (tester) async {
      AiServiceChoice? chosen;
      await _pump(
        tester,
        _files({
          '/Users/me/.codex/config.toml': '''
model_provider = "p"
model = "gpt-5.1-codex"
[model_providers.p]
base_url = "https://x/v1"
wire_api = "responses"
''',
        }),
        onUse: (s) => chosen = s,
      );
      await tester.tap(find.text('检测本机'));
      await tester.pump();
      expect(find.textContaining('Responses'), findsOneWidget);
      await tester.tap(find.text('用这个服务'));
      await tester.pump();
      expect(chosen?.protocol, AiProtocol.openaiResponses);
      expect(chosen?.endpoint, 'https://x/v1');
    },
  );

  testWidgets(
    'Claude Code: its own endpoint, model and token are offered as a service over the Messages protocol',
    (tester) async {
      AiServiceChoice? chosen;
      await _pump(
        tester,
        _files({
          '/Users/me/.claude/.credentials.json': '{"claudeAiOauth": {}}',
          '/Users/me/.claude/settings.json': '{"env": {"ANTHROPIC_BASE_URL": "https://relay.example/anthropic", "ANTHROPIC_MODEL": "claude-sonnet-5-5", "ANTHROPIC_AUTH_TOKEN": "test-env-token"}}',
        }),
        onUse: (s) => chosen = s,
      );
      await tester.tap(find.text('检测本机'));
      await tester.pump();
      expect(find.textContaining('已登录'), findsOneWidget);
      expect(
        find.textContaining('https://relay.example/anthropic'),
        findsOneWidget,
      );
      expect(find.textContaining('test-env-token'), findsNothing);

      await tester.tap(find.text('用这个服务'));
      await tester.pump();
      expect(chosen?.endpoint, 'https://relay.example/anthropic');
      expect(chosen?.model, 'claude-sonnet-5-5');
      expect(chosen?.protocol, AiProtocol.anthropicMessages);
      expect(chosen?.apiKey, 'test-env-token');
      expect(chosen?.bearerAuth, isTrue);
    },
  );

  testWidgets(
    'Claude Code without a model set cannot be offered yet, and it says what is missing',
    (tester) async {
      await _pump(
        tester,
        _files({
          '/Users/me/.claude/settings.json':
              '{"env": {"ANTHROPIC_API_KEY": "test-env-token"}}',
        }),
      );
      await tester.tap(find.text('检测本机'));
      await tester.pump();
      expect(find.text('用这个服务'), findsNothing);
      expect(find.textContaining('模型'), findsWidgets);
    },
  );

  testWidgets('a machine with neither tool says so', (tester) async {
    await _pump(tester, _files({}));
    await tester.tap(find.text('检测本机'));
    await tester.pumpAndSettle();
    expect(find.textContaining('未安装'), findsNWidgets(2));
  });

  testWidgets('the web version has no access to the machine and says so', (
    tester,
  ) async {
    await _pump(tester, null);
    await tester.tap(find.text('检测本机'));
    await tester.pumpAndSettle();
    expect(find.textContaining('网页版'), findsOneWidget);
  });
}
