import 'dart:convert';

import 'ai_client.dart';

/// 本机 Claude Code 和 Codex 的只读检测。
///
/// 只读取「配置是什么」和「有没有登录」，从不读出秘密：API key 只报告有没有，
/// 值不进入任何对象、界面或日志。钥匙串不读（只能靠一次系统调用拿到秘密，这里不做）。
class CodexConfig {
  const CodexConfig({
    required this.providerName,
    required this.displayName,
    required this.baseUrl,
    required this.envKey,
    required this.envKeySet,
    required this.hasInlineKey,
    required this.model,
    required this.wireApi,
    this.apiKey,
  });

  /// 这个服务要用的 key：环境变量里的值优先，否则是配置里写的那个。
  /// 只有用户选用这个服务时才交给 AI 助手；界面只显示「已读取」，不显示内容。
  final String? apiKey;

  final String providerName;
  final String displayName;
  final String? baseUrl;

  /// 配置里指定从哪个环境变量取 key（只有变量名，没有值）。
  final String? envKey;

  /// 那个环境变量在当前进程里是否存在。
  final bool envKeySet;

  /// 配置文件里是否直接写了 key（只报告有无，不返回内容）。
  final bool hasInlineKey;
  final String? model;

  /// Codex 的接口协议：`chat` 是 OpenAI 的 chat/completions，`responses` 是另一种。
  final String? wireApi;

  /// 对应 CET 的哪种接口协议。未写明时按 chat 处理（Codex 旧配置的习惯）；认不出的为 null。
  AiProtocol? get protocol => switch (wireApi) {
    null || 'chat' => AiProtocol.openaiChat,
    'responses' => AiProtocol.openaiResponses,
    _ => null,
  };
}

/// 解析 Codex 的 config.toml，只取判断需要的几个键。
/// 返回 null 表示没有自定义服务（用的是内置的 openai，或配置不完整）。
CodexConfig? parseCodexConfig(String text, {required Map<String, String> env}) {
  final tables = _parseToml(text);
  final root = tables[_tableId(const [])] ?? const {};
  final active = (root['model_provider'] ?? '').trim();
  if (active.isEmpty || active == 'openai') return null;
  final provider = tables[_tableId(['model_providers', active])];
  if (provider == null) return null;

  final envKey = (provider['env_key'] ?? '').trim();
  final envValue = envKey.isEmpty ? '' : (env[envKey] ?? '').trim();
  final inlineKey =
      (provider['experimental_api_key'] ?? provider['api_key'] ?? '').trim();
  return CodexConfig(
    apiKey: envValue.isNotEmpty
        ? envValue
        : (inlineKey.isNotEmpty ? inlineKey : null),
    providerName: active,
    displayName: (provider['name'] ?? '').trim().isEmpty
        ? active
        : provider['name']!.trim(),
    baseUrl: _nonEmpty(provider['base_url']),
    envKey: envKey.isEmpty ? null : envKey,
    envKeySet: envKey.isNotEmpty && (env[envKey] ?? '').trim().isNotEmpty,
    hasInlineKey:
        (provider['experimental_api_key'] ?? provider['api_key'] ?? '')
            .trim()
            .isNotEmpty,
    model: _nonEmpty(root['model']),
    wireApi: _nonEmpty(provider['wire_api']),
  );
}

class ClaudeSettings {
  const ClaudeSettings({
    this.baseUrl,
    this.model,
    this.apiKey,
    this.bearerAuth = false,
  });

  final String? baseUrl;
  final String? model;

  /// settings.json 里配的密钥的值（只在用户选用这个服务时才交出去）。
  final String? apiKey;

  /// 这个值是不是 AUTH_TOKEN（用 `Authorization: Bearer` 发送），否则是 API_KEY（用 `x-api-key`）。
  final bool bearerAuth;

  bool get hasApiKey => apiKey != null;
}

/// 解析 Claude Code 的 settings.json 里的 env 段。格式不对就什么都不报告。
ClaudeSettings parseClaudeSettings(String text) {
  final Object? decoded;
  try {
    decoded = jsonDecode(text);
  } on FormatException {
    return const ClaudeSettings();
  }
  final env = decoded is Map ? decoded['env'] : null;
  if (env is! Map) return const ClaudeSettings();
  return ClaudeSettings(
    baseUrl: _envText(env, 'ANTHROPIC_BASE_URL'),
    model: _claudeModel(env),
    apiKey:
        _envText(env, 'ANTHROPIC_AUTH_TOKEN') ??
        _envText(env, 'ANTHROPIC_API_KEY'),
    bearerAuth: _envText(env, 'ANTHROPIC_AUTH_TOKEN') != null,
  );
}

String? _claudeModel(Map env) =>
    _claudeModelFrom(env.map((k, v) => MapEntry('$k', '$v')));

/// Claude Code 选模型：ANTHROPIC_MODEL 优先，否则用各档的默认模型名。
String? _claudeModelFrom(Map<String, String> env) =>
    _nonEmpty(env['ANTHROPIC_MODEL']) ??
    _nonEmpty(env['ANTHROPIC_DEFAULT_SONNET_MODEL']) ??
    _nonEmpty(env['ANTHROPIC_DEFAULT_OPUS_MODEL']) ??
    _nonEmpty(env['ANTHROPIC_DEFAULT_HAIKU_MODEL']);

String? _envText(Map env, String key) =>
    env[key] is String ? _nonEmpty(env[key] as String) : null;

/// 对文件系统的最小只读接口：探测只通过它访问磁盘，测试里可以换成内存版本。
class LocalFiles {
  const LocalFiles({
    required this.home,
    required this.env,
    required this.exists,
    required this.read,
    this.keychainLogin = false,
  });

  final String home;
  final Map<String, String> env;
  final bool Function(String path) exists;
  final String? Function(String path) read;

  /// macOS 钥匙串里有 Claude Code 的登录条目。只看有没有，不读内容。
  final bool keychainLogin;
}

/// 解析 `env` 命令的输出（一行一个 KEY=VALUE）。
Map<String, String> parseEnvOutput(String text) {
  final env = <String, String>{};
  for (final line in const LineSplitter().convert(text)) {
    final eq = line.indexOf('=');
    if (eq <= 0 || line.startsWith('#')) continue;
    env[line.substring(0, eq)] = line.substring(eq + 1);
  }
  return env;
}

class ClaudeReport {
  const ClaudeReport({
    required this.installed,
    required this.loggedIn,
    this.authSource,
    this.baseUrl,
    this.model,
    this.apiKey,
    this.bearerAuth = false,
  });

  /// 有 Claude Code 的配置目录（说明装过并用过）。
  final bool installed;
  final bool loggedIn;

  /// 登录来源：`env`（环境变量里的 key）、`credentials-file`（登录后写的凭据文件）。
  final String? authSource;

  /// Claude Code 实际使用的服务地址和模型（环境变量优先于 settings.json）。
  final String? baseUrl;
  final String? model;

  /// 服务要的密钥（只在选用这个服务时交出去）。
  final String? apiKey;

  /// 密钥是 AUTH_TOKEN（Bearer）还是 API_KEY（x-api-key）。
  final bool bearerAuth;
}

class CodexReport {
  const CodexReport({
    required this.installed,
    required this.loggedIn,
    this.authSource,
    this.custom,
  });

  final bool installed;
  final bool loggedIn;

  /// 登录来源：`auth-file` 表示 `codex login` 写过 auth.json。
  final String? authSource;

  /// 配置里的自定义模型服务；没有时为 null。
  final CodexConfig? custom;
}

class LocalAgentReport {
  const LocalAgentReport({required this.claude, required this.codex});

  final ClaudeReport claude;
  final CodexReport codex;
}

LocalAgentReport probeLocalAgents(LocalFiles f) {
  String join(String dir, String name) => '$dir/$name';

  // ── Claude Code
  final claudeDir =
      _nonEmpty(f.env['CLAUDE_CONFIG_DIR']) ?? join(f.home, '.claude');
  final claudeEnvAuth = [
    'ANTHROPIC_API_KEY',
    'CLAUDE_CODE_OAUTH_TOKEN',
    'ANTHROPIC_AUTH_TOKEN',
  ].any((k) => (f.env[k] ?? '').trim().isNotEmpty);
  final claudeCredentials = f.exists(join(claudeDir, '.credentials.json'));
  final claudeKeychain = f.keychainLogin;
  final settings = parseClaudeSettings(
    f.read(join(claudeDir, 'settings.json')) ?? '',
  );
  // Claude Code reads the process environment before settings.json.
  final envToken = _nonEmpty(f.env['ANTHROPIC_AUTH_TOKEN']);
  final envKey = _nonEmpty(f.env['ANTHROPIC_API_KEY']);
  final claude = ClaudeReport(
    installed: f.exists(claudeDir),
    loggedIn: claudeEnvAuth || claudeCredentials || claudeKeychain,
    authSource: claudeEnvAuth
        ? 'env'
        : claudeCredentials
        ? 'credentials-file'
        : claudeKeychain
        ? 'keychain'
        : null,
    baseUrl: _nonEmpty(f.env['ANTHROPIC_BASE_URL']) ?? settings.baseUrl,
    model: _claudeModelFrom(f.env) ?? settings.model,
    apiKey: envToken ?? envKey ?? settings.apiKey,
    bearerAuth: envToken != null
        ? true
        : (envKey != null ? false : settings.bearerAuth),
  );

  // ── Codex
  final codexHome = _nonEmpty(f.env['CODEX_HOME']) ?? join(f.home, '.codex');
  final configPath = join(codexHome, 'config.toml');
  final codexAuth = f.exists(join(codexHome, 'auth.json'));
  final configText = f.read(configPath);
  final codex = CodexReport(
    installed: f.exists(codexHome) || f.exists(configPath),
    loggedIn: codexAuth,
    authSource: codexAuth ? 'auth-file' : null,
    custom: configText == null
        ? null
        : parseCodexConfig(configText, env: f.env),
  );

  return LocalAgentReport(claude: claude, codex: codex);
}

String? _nonEmpty(String? value) {
  final t = value?.trim() ?? '';
  return t.isEmpty ? null : t;
}

/// 够用的 TOML 子集：`[a.b]` / `[a."b-c"]` 表头，`key = "text"` / 数字 / 布尔 的键值，`#` 注释。
/// 数组、内联表、多行字符串不解析，遇到就跳过。返回 表路径（见 [_tableId]） → (键 → 值文本)。
Map<String, Map<String, String>> _parseToml(String text) {
  final tables = <String, Map<String, String>>{_tableId(const []): {}};
  var current = <String>[];
  for (final raw in const LineSplitter().convert(text)) {
    final line = _stripComment(raw).trim();
    if (line.isEmpty) continue;
    if (line.startsWith('[') && line.endsWith(']')) {
      current = _tableKey(line.substring(1, line.length - 1));
      tables.putIfAbsent(_tableId(current), () => {});
      continue;
    }
    final eq = line.indexOf('=');
    if (eq <= 0) continue;
    final key = line.substring(0, eq).trim().replaceAll('"', '');
    final value = _tomlValue(line.substring(eq + 1).trim());
    if (value == null) continue;
    tables.putIfAbsent(_tableId(current), () => {})[key] = value;
  }
  return tables;
}

/// 表路径的字符串形式，用作 Map 的键（List 作为键比较的是对象身份，不是内容）。
String _tableId(List<String> path) => path.join('\u001f');

List<String> _tableKey(String header) {
  final parts = <String>[];
  final re = RegExp(r'"([^"]*)"|([^.\s]+)');
  for (final m in re.allMatches(header)) {
    parts.add(m.group(1) ?? m.group(2)!);
  }
  return parts;
}

String? _tomlValue(String raw) {
  if (raw.startsWith('"')) {
    final end = raw.indexOf('"', 1);
    return end < 0 ? null : raw.substring(1, end);
  }
  if (raw == 'true' || raw == 'false') return raw;
  if (RegExp(r'^-?\d+(\.\d+)?$').hasMatch(raw)) return raw;
  return null;
}

String _stripComment(String line) {
  var inString = false;
  for (var i = 0; i < line.length; i++) {
    final ch = line[i];
    if (ch == '"') inString = !inString;
    if (ch == '#' && !inString) return line.substring(0, i);
  }
  return line;
}

/// 把检测结果整理成 AI 助手里可以直接切换的服务列表。
/// 规则和设置页「用这个服务」一致：Claude Code 要装了且读得到模型和密钥，
/// Codex 自定义服务要有地址和模型、协议认得出来。
List<AiServiceChoice> usableAiServices(LocalAgentReport report) {
  final claude = report.claude;
  final services = <AiServiceChoice>[
    if (claude.installed && claude.model != null && claude.apiKey != null)
      AiServiceChoice(
        endpoint: claude.baseUrl ?? 'https://api.anthropic.com',
        model: claude.model!,
        protocol: AiProtocol.anthropicMessages,
        apiKey: claude.apiKey,
        bearerAuth: claude.bearerAuth,
      ),
  ];
  final custom = report.codex.custom;
  if (report.codex.installed &&
      custom != null &&
      custom.protocol != null &&
      custom.baseUrl != null &&
      custom.model != null) {
    services.add(
      AiServiceChoice(
        endpoint: custom.baseUrl!,
        model: custom.model!,
        protocol: custom.protocol!,
        apiKey: custom.apiKey,
      ),
    );
  }
  return services;
}
