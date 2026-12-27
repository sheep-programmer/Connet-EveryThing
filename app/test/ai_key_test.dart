import 'dart:convert';
import 'dart:io';

import 'package:cet_app/ai/ai_client.dart';
import 'package:cet_app/ai/local_agents.dart';
import 'package:cet_app/app/app_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('the key a local config needs', () {
    test('a key named by env_key is taken from the environment', () {
      final c = parseCodexConfig(
        '''
model_provider = "relay"
[model_providers.relay]
base_url = "http://localhost:4000/v1"
env_key = "RELAY_API_KEY"
wire_api = "chat"
''',
        env: const {'RELAY_API_KEY': 'test-key-from-env'},
      )!;
      expect(c.apiKey, 'test-key-from-env');
    });

    test('a key written in the config is used when no env_key is set', () {
      final c = parseCodexConfig('''
model_provider = "p"
[model_providers.p]
base_url = "http://localhost:4000/v1"
experimental_api_key = "test-inline-key"
wire_api = "chat"
''', env: const {})!;
      expect(c.apiKey, 'test-inline-key');
    });

    test('no key anywhere gives null, not an empty string', () {
      final c = parseCodexConfig('''
model_provider = "p"
[model_providers.p]
base_url = "http://localhost:4000/v1"
env_key = "MISSING_KEY"
''', env: const {})!;
      expect(c.apiKey, isNull);
      expect(c.envKeySet, isFalse);
    });
  });

  group('sending the key', () {
    test(
      'the key goes out as a bearer token, and no header is sent without one',
      () async {
        final seen = <String?>[];
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((request) async {
          seen.add(request.headers.value(HttpHeaders.authorizationHeader));
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode({
              'choices': [
                {
                  'message': {'role': 'assistant', 'content': 'ok'},
                },
              ],
            }),
          );
          await request.response.close();
        });
        final endpoint = 'http://127.0.0.1:${server.port}/v1';

        await AiClient(
          endpoint: endpoint,
          model: 'm',
          apiKey: 'test-bearer-value',
        ).complete(const [AiMessage.user('hi')], const []);
        await AiClient(
          endpoint: endpoint,
          model: 'm',
        ).complete(const [AiMessage.user('hi')], const []);

        expect(seen, ['Bearer test-bearer-value', null]);
      },
    );
  });

  group('settings hold the key in memory only', () {
    test('the key is stored, tells listeners, and does not decide whether the assistant is configured', () {
      final s = AppSettings();
      var calls = 0;
      s.addListener(() => calls++);
      expect(s.aiApiKey, '');
      s.setAiApiKey('  test-typed-key  ');
      expect(s.aiApiKey, 'test-typed-key');
      expect(calls, 1);
      expect(s.aiConfigured, isFalse);
    });
  });
}
