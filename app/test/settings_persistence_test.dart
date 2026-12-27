import 'package:cet_app/ai/ai_client.dart';
import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/app/settings_store.dart';
import 'package:cet_app/data/models.dart';
import 'package:cet_app/main.dart' show settingsForLaunch;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _MemoryStore implements AppSettingsStore {
  _MemoryStore([this.stored]);

  StoredSettings? stored;
  int saves = 0;

  @override
  StoredSettings? load() => stored;

  @override
  void save(StoredSettings settings) {
    saves++;
    stored = settings;
  }
}

void main() {
  test('普通启动恢复浅色主题，预览参数缺失或无效时不覆盖已存配置', () {
    final store = _MemoryStore(
      const StoredSettings(themeMode: ThemeMode.light),
    );
    final normal = settingsForLaunch(const {}, store: store);
    final invalid = settingsForLaunch(const {'theme': 'unknown'}, store: store);
    expect(normal.themeMode, ThemeMode.light);
    expect(invalid.themeMode, ThemeMode.light);
    expect(store.saves, 0);
    normal.dispose();
    invalid.dispose();
  });

  test('显式预览主题仍可切换到跟随系统', () {
    final store = _MemoryStore(
      const StoredSettings(themeMode: ThemeMode.light),
    );
    final settings = settingsForLaunch(const {'theme': 'system'}, store: store);
    expect(settings.themeMode, ThemeMode.system);
    expect(store.stored!.themeMode, ThemeMode.system);
    settings.dispose();
  });

  test('the stored settings survive an encode and decode round trip', () {
    const storedKey = 'test-stored-key';
    const original = StoredSettings(
      themeMode: ThemeMode.light,
      reduceMotion: true,
      sharePolicy: 'dedicated',
      allowRemoteView: false,
      allowUnattended: true,
      meshOnlyBrowse: false,
      mcpProfile: 'full',
      mcpMaxRisk: 4,
      yieldCpuPct: 65,
      terminalFontSize: 17,
      relayUrl: 'https://relay.example.com',
      endpoint: 'https://relay.example/anthropic',
      model: 'claude-sonnet-5-5',
      protocol: AiProtocol.anthropicMessages,
      apiKey: storedKey,
      bearerAuth: true,
    );
    final back = decodeSettings(encodeSettings(original))!;
    expect(back.themeMode, ThemeMode.light);
    expect(back.reduceMotion, isTrue);
    expect(back.sharePolicy, 'dedicated');
    expect(back.allowRemoteView, isFalse);
    expect(back.allowUnattended, isTrue);
    expect(back.meshOnlyBrowse, isFalse);
    expect(back.mcpProfile, 'full');
    expect(back.mcpMaxRisk, 4);
    expect(back.yieldCpuPct, 65);
    expect(back.terminalFontSize, 17);
    expect(back.relayUrl, 'https://relay.example.com');
    expect(back.endpoint, original.endpoint);
    expect(back.model, original.model);
    expect(back.protocol, AiProtocol.anthropicMessages);
    expect(back.apiKey, storedKey);
    expect(back.bearerAuth, isTrue);
  });

  test(
    'a file that is not valid settings is ignored rather than breaking the app',
    () {
      expect(decodeSettings('not json'), isNull);
      expect(decodeSettings('[1,2,3]'), isNull);
      final fallback = decodeSettings(
        '{"protocol":"unknown","themeMode":"neon","sharePolicy":"x","mcpProfile":"y"}',
      )!;
      expect(fallback.protocol, AiProtocol.openaiChat);
      expect(fallback.themeMode, ThemeMode.dark);
      expect(fallback.sharePolicy, 'idleOnly');
      expect(fallback.mcpProfile, 'agent');
    },
  );

  test('out-of-range numbers are clamped, not trusted', () {
    final saved = decodeSettings(
      '{"mcpMaxRisk":99,"yieldCpuPct":-4,"terminalFontSize":200}',
    )!;
    expect(saved.mcpMaxRisk, Risk.l4.index);
    expect(saved.yieldCpuPct, 5);
    expect(saved.terminalFontSize, 20);
  });

  test('a legacy AI-only file is still readable', () {
    final saved = decodeSettings(
      '{"endpoint":"http://127.0.0.1:3425/v1","model":"auto/deepseek",'
      '"protocol":"openai-chat","apiKey":"test-legacy-key"}',
    )!;
    expect(saved.endpoint, 'http://127.0.0.1:3425/v1');
    expect(saved.model, 'auto/deepseek');
    expect(saved.apiKey, 'test-legacy-key');
    expect(saved.themeMode, ThemeMode.dark);
    expect(saved.mcpProfile, 'agent');
  });

  test('settings start from what was stored last time', () {
    const restoredKey = 'test-restored-key';
    final s = AppSettings(
      store: _MemoryStore(
        const StoredSettings(
          themeMode: ThemeMode.light,
          reduceMotion: true,
          sharePolicy: 'always',
          mcpProfile: 'readonly',
          mcpMaxRisk: 3,
          yieldCpuPct: 40,
          terminalFontSize: 16,
          relayUrl: 'https://relay.example.com',
          endpoint: 'http://127.0.0.1:3425/v1',
          model: 'auto/deepseek',
          protocol: AiProtocol.openaiChat,
          apiKey: restoredKey,
        ),
      ),
    );
    expect(s.themeMode, ThemeMode.light);
    expect(s.reduceMotion, isTrue);
    expect(s.sharePolicy, SharePolicy.always);
    expect(s.mcpProfile, McpProfile.readonly);
    expect(s.mcpMaxRisk, Risk.l3);
    expect(s.yieldCpuPct, 40);
    expect(s.terminalFontSize, 16);
    expect(s.relayUrl, 'https://relay.example.com');
    expect(s.aiEndpoint, 'http://127.0.0.1:3425/v1');
    expect(s.aiModel, 'auto/deepseek');
    expect(s.aiApiKey, restoredKey);
    expect(s.aiConfigured, isTrue);
  });

  test('every settings change is saved, including the key', () {
    final store = _MemoryStore();
    final s = AppSettings(store: store);
    s.setThemeMode(ThemeMode.light);
    s.setSharePolicy(SharePolicy.dedicated);
    s.setMcpProfile(McpProfile.full);
    s.setMcpMaxRisk(Risk.l4);
    s.setTerminalFontSize(18);
    s.setRelayUrl('https://relay.example.com');
    s.setYieldCpuPct(90);
    s.setAiEndpoint('http://127.0.0.1:3425/v1');
    s.setAiModel('m');
    s.setAiApiKey('test-typed-key');
    s.setAiProtocol(AiProtocol.openaiResponses);
    expect(store.stored?.themeMode, ThemeMode.light);
    expect(store.stored?.sharePolicy, 'dedicated');
    expect(store.stored?.mcpProfile, 'full');
    expect(store.stored?.mcpMaxRisk, Risk.l4.index);
    expect(store.stored?.terminalFontSize, 18);
    expect(store.stored?.relayUrl, 'https://relay.example.com');
    expect(store.stored?.yieldCpuPct, 90);
    expect(store.stored?.endpoint, 'http://127.0.0.1:3425/v1');
    expect(store.stored?.model, 'm');
    expect(store.stored?.apiKey, 'test-typed-key');
    expect(store.stored?.protocol, AiProtocol.openaiResponses);
  });

  test('applying a whole service saves all of it once', () {
    final store = _MemoryStore();
    AppSettings(store: store).setAiService(
      const AiServiceChoice(
        endpoint: 'https://x/v1',
        model: 'qwen3',
        apiKey: 'svc-key',
      ),
    );
    expect(store.saves, 1);
    expect(store.stored?.apiKey, 'svc-key');
  });

  test('a failing store never breaks the settings UI', () {
    final s = AppSettings(store: _ThrowingStore());
    expect(() => s.setThemeMode(ThemeMode.light), returnsNormally);
    expect(s.themeMode, ThemeMode.light);
  });

  test('font size and yield are clamped at the setter', () {
    final s = AppSettings();
    s.setTerminalFontSize(100);
    s.setYieldCpuPct(0);
    expect(s.terminalFontSize, 20);
    expect(s.yieldCpuPct, 5);
  });

  test('without a store the settings stay in memory, as on the web', () {
    final s = AppSettings();
    s.setAiApiKey('test-memory-only');
    s.setThemeMode(ThemeMode.light);
    expect(s.aiApiKey, 'test-memory-only');
    expect(s.themeMode, ThemeMode.light);
  });
}

class _ThrowingStore implements AppSettingsStore {
  @override
  StoredSettings? load() => null;

  @override
  void save(StoredSettings settings) => throw const FileSystemExceptionStub();
}

class FileSystemExceptionStub implements Exception {
  const FileSystemExceptionStub();
}
