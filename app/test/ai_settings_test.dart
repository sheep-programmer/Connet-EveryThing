import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:cet_app/ai/ai_client.dart';
import 'package:cet_app/app/app_state.dart';

void main() {
  test('the AI assistant is not configured until both an endpoint and a model are set', () {
    final s = AppSettings();
    expect(s.aiConfigured, isFalse);
    s.setAiEndpoint('  http://127.0.0.1:3425/v1  ');
    expect(s.aiEndpoint, 'http://127.0.0.1:3425/v1');
    expect(s.aiConfigured, isFalse);
    s.setAiModel('auto/deepseek-v4.1-flash');
    expect(s.aiConfigured, isTrue);
    s.setAiEndpoint('   ');
    expect(s.aiConfigured, isFalse);
  });

  test('setting the AI fields tells listeners', () {
    final s = AppSettings();
    var calls = 0;
    s.addListener(() => calls++);
    s.setAiModel('m');
    expect(calls, 1);
  });

  testWidgets(
    'the settings page lets the user type the AI endpoint and model',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final repo = MockMeshRepository(autoTick: false);
      addTearDown(repo.dispose);
      await tester.pumpWidget(
        CetApp(
          repo: repo,
          platformOverride: TargetPlatform.macOS,
          initialPath: '/settings',
        ),
      );
      await tester.pump(const Duration(milliseconds: 400));

      await tester.enterText(
        find.byKey(const ValueKey('ai-endpoint')),
        'http://127.0.0.1:3425/v1',
      );
      await tester.enterText(
        find.byKey(const ValueKey('ai-model')),
        'auto/deepseek-v4.1-flash',
      );
      await tester.pump();
      final settings =
          (tester.element(find.byType(CetScope)).widget as CetScope).settings;
      expect(settings.aiEndpoint, 'http://127.0.0.1:3425/v1');
      expect(settings.aiModel, 'auto/deepseek-v4.1-flash');
      expect(settings.aiConfigured, isTrue);
    },
  );

  testWidgets(
    'the settings page has a masked field for an API key that the user types',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final repo = MockMeshRepository(autoTick: false);
      addTearDown(repo.dispose);
      await tester.pumpWidget(
        CetApp(
          repo: repo,
          platformOverride: TargetPlatform.macOS,
          initialPath: '/settings',
        ),
      );
      await tester.pump(const Duration(milliseconds: 400));
      final field = tester.widget<TextField>(
        find.byKey(const ValueKey('ai-api-key')),
      );
      expect(field.obscureText, isTrue);

      await tester.enterText(
        find.byKey(const ValueKey('ai-api-key')),
        'test-typed-key',
      );
      await tester.pump();
      final settings =
          (tester.element(find.byType(CetScope)).widget as CetScope).settings;
      expect(settings.aiApiKey, 'test-typed-key');
    },
  );

  test('applying a chosen service sets the endpoint, model, protocol and key together', () {
    final s = AppSettings();
    expect(s.aiProtocol, AiProtocol.openaiChat);
    s.setAiService(
      const AiServiceChoice(
        endpoint: 'https://relay.example/anthropic',
        model: 'claude-sonnet-5-5',
        protocol: AiProtocol.anthropicMessages,
        apiKey: 'test-service-key',
        bearerAuth: true,
      ),
    );
    expect(s.aiEndpoint, 'https://relay.example/anthropic');
    expect(s.aiModel, 'claude-sonnet-5-5');
    expect(s.aiProtocol, AiProtocol.anthropicMessages);
    expect(s.aiApiKey, 'test-service-key');
    expect(s.aiBearerAuth, isTrue);
    expect(s.aiConfigured, isTrue);
  });
}
