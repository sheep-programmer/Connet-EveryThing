import 'package:cet_app/ai/ai_client.dart';
import 'package:cet_app/ai/local_agents.dart';
import 'package:flutter_test/flutter_test.dart';

const _codexConfig = '''
# Codex config
model = "gpt-5.1-codex"
model_provider = "relay"

[model_providers.relay]
name = "Relay Gateway"
base_url = "http://127.0.0.1:3425/v1"
env_key = "RELAY_API_KEY"
wire_api = "chat"

[model_providers.other]
base_url = "https://example.com/v1"
experimental_api_key = "sk-should-never-leave"
''';

void main() {
  group('reading Codex config.toml (never the key itself)', () {
    test('the active provider, its base URL, model and wire API are read', () {
      final c = parseCodexConfig(
        _codexConfig,
        env: const {'RELAY_API_KEY': 'k'},
      )!;
      expect(c.providerName, 'relay');
      expect(c.displayName, 'Relay Gateway');
      expect(c.baseUrl, 'http://127.0.0.1:3425/v1');
      expect(c.model, 'gpt-5.1-codex');
      expect(c.wireApi, 'chat');
      expect(c.envKey, 'RELAY_API_KEY');
      expect(c.envKeySet, isTrue);
    });

    test('the key is only reported as present, never returned', () {
      final c = parseCodexConfig(_codexConfig, env: const {})!;
      expect(c.envKeySet, isFalse);
      expect(c.toString(), isNot(contains('sk-')));
    });

    test('a hard-coded key in config is reported as a boolean, the value is dropped', () {
      final text = '''
model_provider = "other"
model = "m"
[model_providers.other]
base_url = "https://example.com/v1"
experimental_api_key = "sk-should-never-leave"
''';
      final c = parseCodexConfig(text, env: const {})!;
      expect(c.hasInlineKey, isTrue);
      expect(c.toString(), isNot(contains('sk-should-never-leave')));
    });

    test('the built-in openai provider is not a custom provider', () {
      expect(
        parseCodexConfig('model_provider = "openai"\n', env: const {}),
        isNull,
      );
    });

    test('a responses-only provider is not usable by the chat client', () {
      final c = parseCodexConfig('''
model_provider = "p"
[model_providers.p]
base_url = "https://x/v1"
wire_api = "responses"
''', env: const {})!;
      expect(c.protocol, AiProtocol.openaiResponses);
    });

    test('a quoted provider table name is supported', () {
      final c = parseCodexConfig('''
model_provider = "my-gw"
[model_providers."my-gw"]
base_url = "http://localhost:4000/v1"
wire_api = "chat"
''', env: const {})!;
      expect(c.baseUrl, 'http://localhost:4000/v1');
    });
  });

  group('reading Claude Code settings.json (never the key itself)', () {
    test('the base URL and model in the env block are read', () {
      final c = parseClaudeSettings('''
{"env": {"ANTHROPIC_BASE_URL": "https://relay.example/anthropic", "ANTHROPIC_MODEL": "claude-sonnet-5-5", "ANTHROPIC_API_KEY": "sk-ant-secret"}}
''');
      expect(c.baseUrl, 'https://relay.example/anthropic');
      expect(c.model, 'claude-sonnet-5-5');
      expect(c.hasApiKey, isTrue);
      expect(c.toString(), isNot(contains('sk-ant-secret')));
    });

    test('a file that is not JSON gives nothing rather than an error', () {
      final c = parseClaudeSettings('{not json');
      expect(c.baseUrl, isNull);
      expect(c.hasApiKey, isFalse);
    });
  });

  group('probing the machine', () {
    LocalFiles files(Map<String, String> contents) => LocalFiles(
      home: '/Users/me',
      env: const {},
      exists: (p) =>
          contents.containsKey(p) ||
          contents.keys.any((k) => k.startsWith('$p/')),
      read: (p) => contents[p],
    );

    test('nothing installed: both tools report as not found', () {
      final r = probeLocalAgents(files({}));
      expect(r.claude.installed, isFalse);
      expect(r.codex.installed, isFalse);
    });

    test('Claude Code with a credentials file counts as logged in, and its settings are read', () {
      final r = probeLocalAgents(
        files({
          '/Users/me/.claude/.credentials.json': '{"secret": "x"}',
          '/Users/me/.claude/settings.json':
              '{"env": {"ANTHROPIC_MODEL": "claude-opus-5-5"}}',
        }),
      );
      expect(r.claude.installed, isTrue);
      expect(r.claude.loggedIn, isTrue);
      expect(r.claude.authSource, 'credentials-file');
      expect(r.claude.model, 'claude-opus-5-5');
    });

    test('Codex with auth.json and a custom provider in config.toml', () {
      final r = probeLocalAgents(
        files({
          '/Users/me/.codex/auth.json': '{"tokens": {}}',
          '/Users/me/.codex/config.toml': _codexConfig,
        }),
      );
      expect(r.codex.installed, isTrue);
      expect(r.codex.loggedIn, isTrue);
      expect(r.codex.custom?.baseUrl, 'http://127.0.0.1:3425/v1');
    });

    test('CODEX_HOME overrides the default ~/.codex location', () {
      final r = probeLocalAgents(
        LocalFiles(
          home: '/Users/me',
          env: const {'CODEX_HOME': '/opt/codex'},
          exists: (p) => p == '/opt/codex/config.toml',
          read: (p) => p == '/opt/codex/config.toml' ? _codexConfig : null,
        ),
      );
      expect(r.codex.custom?.providerName, 'relay');
    });
  });

  group('Claude Code as a service', () {
    test(
      'a token in settings.json env is read as the key, sent as a bearer token',
      () {
        final c = parseClaudeSettings(
          '{"env": {"ANTHROPIC_BASE_URL": "https://relay.example/anthropic", '
          '"ANTHROPIC_AUTH_TOKEN": "test-settings-token", "ANTHROPIC_MODEL": "claude-sonnet-5-5"}}',
        );
        expect(c.baseUrl, 'https://relay.example/anthropic');
        expect(c.apiKey, 'test-settings-token');
        expect(c.bearerAuth, isTrue);
        expect(c.model, 'claude-sonnet-5-5');
      },
    );

    test('an API key in settings.json is sent as x-api-key', () {
      final c = parseClaudeSettings(
        '{"env": {"ANTHROPIC_API_KEY": "test-settings-apikey"}}',
      );
      expect(c.apiKey, 'test-settings-apikey');
      expect(c.bearerAuth, isFalse);
    });

    test('the process environment wins over settings.json, as it does for Claude Code', () {
      final r = probeLocalAgents(
        LocalFiles(
          home: '/Users/me',
          env: const {
            'ANTHROPIC_BASE_URL': 'https://env.example',
            'ANTHROPIC_AUTH_TOKEN': 'test-env-token',
          },
          exists: (p) =>
              p == '/Users/me/.claude' ||
              p == '/Users/me/.claude/settings.json',
          read: (p) => p == '/Users/me/.claude/settings.json'
              ? '{"env": {"ANTHROPIC_BASE_URL": "https://file.example", "ANTHROPIC_MODEL": "m1"}}'
              : null,
        ),
      );
      expect(r.claude.baseUrl, 'https://env.example');
      expect(r.claude.apiKey, 'test-env-token');
      expect(r.claude.bearerAuth, isTrue);
      expect(r.claude.model, 'm1');
    });

    test('the Claude report never prints its key', () {
      final r = probeLocalAgents(
        LocalFiles(
          home: '/Users/me',
          env: const {'ANTHROPIC_AUTH_TOKEN': 'test-env-token'},
          exists: (p) => p == '/Users/me/.claude',
          read: (_) => null,
        ),
      );
      expect(r.claude.toString(), isNot(contains('test-env-token')));
    });
  });

  group('Claude Code model names', () {
    test('without ANTHROPIC_MODEL, the default Sonnet model name is used, as Claude Code does', () {
      final r = probeLocalAgents(
        LocalFiles(
          home: '/Users/me',
          env: const {'ANTHROPIC_DEFAULT_SONNET_MODEL': 'claude-sonnet-5-5'},
          exists: (p) => p == '/Users/me/.claude',
          read: (_) => null,
        ),
      );
      expect(r.claude.model, 'claude-sonnet-5-5');
    });

    test(
      'the same fallback applies to a model named only in settings.json',
      () {
        final c = parseClaudeSettings(
          '{"env": {"ANTHROPIC_DEFAULT_OPUS_MODEL": "claude-opus-5-5"}}',
        );
        expect(c.model, 'claude-opus-5-5');
      },
    );
  });

  group('the Keychain login and the login shell environment', () {
    test('a Claude login held in the Keychain counts as logged in, without reading it', () {
      final r = probeLocalAgents(
        LocalFiles(
          home: '/Users/me',
          env: const {},
          exists: (p) => p == '/Users/me/.claude',
          read: (_) => null,
          keychainLogin: true,
        ),
      );
      expect(r.claude.loggedIn, isTrue);
      expect(r.claude.authSource, 'keychain');
    });

    test('the output of a login shell env is parsed into variables', () {
      final env = parseEnvOutput('''
PATH=/usr/bin:/bin
ANTHROPIC_BASE_URL=https://relay.example/anthropic
EMPTY=
# not a variable line
LANG=en_US.UTF-8
''');
      expect(env['ANTHROPIC_BASE_URL'], 'https://relay.example/anthropic');
      expect(env['LANG'], 'en_US.UTF-8');
      expect(env['EMPTY'], '');
      expect(env.containsKey('# not a variable line'), isFalse);
    });
  });

  group('usableAiServices: what the assistant chip can switch to', () {
    test(
      'a logged-in Claude Code with model and key becomes an Anthropic service',
      () {
        final r = probeLocalAgents(
          LocalFiles(
            home: '/Users/me',
            env: const {
              'ANTHROPIC_BASE_URL': 'https://relay.example',
              'ANTHROPIC_MODEL': 'claude-sonnet-5-5',
              'ANTHROPIC_AUTH_TOKEN': '{{SECRET_tok_1a2b3c}}',
            },
            exists: (p) => p == '/Users/me/.claude',
            read: (_) => null,
          ),
        );
        final s = usableAiServices(r);
        expect(s, hasLength(1));
        expect(s.single.endpoint, 'https://relay.example');
        expect(s.single.model, 'claude-sonnet-5-5');
        expect(s.single.protocol, AiProtocol.anthropicMessages);
        expect(s.single.apiKey, '{{SECRET_tok_1a2b3c}}');
        expect(s.single.bearerAuth, isTrue);
      },
    );

    test('a Codex custom service with a known protocol and full address becomes a service', () {
      final r = probeLocalAgents(
        LocalFiles(
          home: '/Users/me',
          env: const {'RELAY_API_KEY': 'k'},
          exists: (p) =>
              p == '/Users/me/.codex' || p == '/Users/me/.codex/config.toml',
          read: (p) =>
              p == '/Users/me/.codex/config.toml' ? _codexConfig : null,
        ),
      );
      final s = usableAiServices(r);
      expect(s.map((x) => x.model), contains('gpt-5.1-codex'));
      expect(
        s.firstWhere((x) => x.model == 'gpt-5.1-codex').endpoint,
        'http://127.0.0.1:3425/v1',
      );
    });

    test('nothing installed means an empty list, and the chip falls back to manual', () {
      final r = probeLocalAgents(
        LocalFiles(
          home: '/Users/me',
          env: const {},
          exists: (_) => false,
          read: (_) => null,
        ),
      );
      expect(usableAiServices(r), isEmpty);
    });
  });
}
