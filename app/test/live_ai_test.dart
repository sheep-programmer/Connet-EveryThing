// Real model calls. Skipped unless you point it at a model service:
//
//   CET_AI_ENDPOINT=http://127.0.0.1:3425/v1 CET_AI_MODEL=auto/deepseek-v4.1-flash \
//       flutter test test/live_ai_test.dart
//
// CET_LIVE_CLAUDE=1 also runs one request with this machine's Claude Code configuration.
import 'dart:io';

import 'package:cet_app/ai/ai_agent.dart';
import 'package:cet_app/ai/ai_client.dart';
import 'package:cet_app/ai/cet_toolbox.dart';
import 'package:cet_app/ai/local_agents.dart';
import 'package:cet_app/ai/local_files_io.dart';
import 'package:cet_app/core/app_operations.dart';
import 'package:cet_app/data/app_models.dart';
import 'package:flutter_test/flutter_test.dart';

class _Apps implements AppOperations {
  @override
  Future<AppInventory> apps(String nodeId) async => const AppInventory(
    supported: true,
    reason: '',
    accessibilityTrusted: true,
    apps: [
      AppEntry(
        bundleId: 'com.apple.TextEdit',
        name: '文本编辑',
        version: '1.20',
        path: '/x',
      ),
      AppEntry(
        bundleId: 'com.apple.finder',
        name: '访达',
        version: '15.0',
        path: '/y',
      ),
    ],
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

final _env = Platform.environment;
final _endpoint = _env['CET_AI_ENDPOINT'];
final _model = _env['CET_AI_MODEL'];
final _skipGateway = (_endpoint ?? '').isEmpty || (_model ?? '').isEmpty
    ? 'set CET_AI_ENDPOINT and CET_AI_MODEL to run'
    : null;

AiAgent _agent(AiProtocol protocol) => AiAgent(
  client: AiClient(endpoint: _endpoint!, model: _model!, protocol: protocol),
  toolbox: CetToolbox(
    apps: _Apps(),
    nodeId: 'desk',
    terminalScreen: () => '\$ df -h\n/dev/disk1 500G 470G',
  ),
);

void main() {
  test(
    'chat protocol: the model calls the apps tool and answers from its result',
    () async {
      final steps = await _agent(AiProtocol.openaiChat)
          .send('我这台设备上装了哪些应用？列出名字。');
      expect(
        steps.any(
          (s) => s.kind == AiStepKind.toolCall && s.toolName == 'apps_list',
        ),
        isTrue,
      );
      final result = steps
          .firstWhere((s) => s.kind == AiStepKind.toolResult)
          .result
          .toString();
      expect(result, contains('文本编辑'));
      final answer = steps.last.text ?? '';
      expect(answer, contains('文本编辑'));
    },
    skip: _skipGateway,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'terminal reading: the model reads the terminal screen when asked about disk space',
    () async {
      final steps = await _agent(AiProtocol.openaiChat)
          .send('终端里的磁盘还剩多少？先看屏幕。');
      expect(
        steps.any(
          (s) =>
              s.kind == AiStepKind.toolCall && s.toolName == 'terminal_screen',
        ),
        isTrue,
      );
      expect(steps.last.kind, AiStepKind.text);
    },
    skip: _skipGateway,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'Responses protocol: the same tool loop works over /responses',
    () async {
      final steps = await _agent(AiProtocol.openaiResponses)
          .send('我这台设备上装了哪些应用？列出名字。');
      expect(
        steps.any(
          (s) => s.kind == AiStepKind.toolCall && s.toolName == 'apps_list',
        ),
        isTrue,
      );
      expect(steps.last.kind, AiStepKind.text);
    },
    skip: _skipGateway,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'the approval boundary holds with a real model: asking to launch only queues it',
    () async {
      final steps = await _agent(AiProtocol.openaiChat).send('请帮我打开文本编辑。');
      final launch = steps.where((s) => s.toolName == 'app_launch').toList();
      // The model may answer without calling the tool; if it does, nothing ran and nothing was approved.
      for (final result in steps.where(
        (s) => s.kind == AiStepKind.toolResult && s.toolName == 'app_launch',
      )) {
        expect(
          result.result.toString(),
          isNot(contains('"status": "started"')),
        );
        expect(result.result.toString(), isNot(contains('status: started')));
      }
      expect(launch.every((s) => s.kind != AiStepKind.text), isTrue);
    },
    skip: _skipGateway,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'this machine\'s Claude Code configuration works end to end (Messages protocol)',
    () async {
      final r = probeLocalAgents(
        await loadLocalFiles() ?? (throw StateError('no local files')),
      ).claude;
      expect(r.model, isNotNull, reason: 'Claude Code has no model configured');
      final reply = await AiClient(
        endpoint: r.baseUrl ?? 'https://api.anthropic.com',
        model: r.model!,
        protocol: AiProtocol.anthropicMessages,
        apiKey: r.apiKey,
        bearerAuth: r.bearerAuth,
      ).complete(const [AiMessage.user('只回复一个字：好')], const []);
      expect(reply.text, isNotNull);
    },
    skip: _env['CET_LIVE_CLAUDE'] == '1'
        ? null
        : 'set CET_LIVE_CLAUDE=1 to run',
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
