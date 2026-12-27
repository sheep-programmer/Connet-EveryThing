/// 本应用认识的 ACP agent。每一条对应一个可执行程序，启动后说 ACP 协议。
class AcpAgentSpec {
  const AcpAgentSpec({
    required this.id,
    required this.name,
    required this.binary,
    required this.installHint,
    this.args = const [],
    this.unverified = false,
  });

  /// 内部编号，用于界面的 key，不显示。
  final String id;

  /// 显示名。
  final String name;

  /// 可执行程序名（不含 .cmd/.exe 后缀）。
  final String binary;

  /// 启动时追加的参数。
  final List<String> args;

  /// 没装时给用户看的安装命令。
  final String installHint;

  /// 启动参数还没有在真机上验证过，界面要标出来。
  final bool unverified;
}

const acpCatalog = <AcpAgentSpec>[
  AcpAgentSpec(
    id: 'claude',
    name: 'Claude Code',
    binary: 'claude-agent-acp',
    installHint: 'npm i -g @agentclientprotocol/claude-agent-acp',
  ),
  AcpAgentSpec(
    id: 'codex',
    name: 'Codex',
    binary: 'codex-acp',
    installHint: 'npm i -g @agentclientprotocol/codex-acp',
  ),
  AcpAgentSpec(
    id: 'gemini',
    name: 'Gemini CLI',
    binary: 'gemini',
    args: ['--experimental-acp'],
    installHint: 'npm i -g @google/gemini-cli',
    unverified: true,
  ),
];

/// 探测需要的本机环境。测试里可以换成假的。
class AcpHost {
  const AcpHost({
    required this.home,
    required this.pathEnv,
    required this.exists,
    required this.isWindows,
  });

  final String home;

  /// 原始 PATH（Mac 上从 GUI 启动时通常很短，所以还要补几个常用目录）。
  final String pathEnv;

  /// 文件是否存在（符号链接指向的文件存在才算）。
  final bool Function(String path) exists;

  final bool isWindows;
}

/// 一个 agent 的探测结果：找到了就有 [path]。
class AcpDetected {
  const AcpDetected(this.spec, this.path);

  final AcpAgentSpec spec;
  final String? path;

  bool get found => path != null;
}

/// 常见的全局安装目录。Mac 桌面版的 PATH 不会包含它们，所以要手动补上。
List<String> _extraDirs(String home, bool isWindows) => isWindows
    ? ['$home\\AppData\\Roaming\\npm', '$home\\.local\\bin']
    : [
        '$home/.local/bin',
        '/opt/homebrew/bin',
        '/usr/local/bin',
        '$home/.npm-global/bin',
        '$home/bin',
      ];

/// 在原来的 PATH 后面补上常用目录，去掉重复的。原来的顺序不变。
String augmentPath(String pathEnv, String home, bool isWindows) {
  final sep = isWindows ? ';' : ':';
  final dirs = <String>[];
  void add(String dir) {
    final d = dir.trim();
    if (d.isNotEmpty && !dirs.contains(d)) dirs.add(d);
  }

  pathEnv.split(sep).forEach(add);
  _extraDirs(home, isWindows).forEach(add);
  return dirs.join(sep);
}

/// 在 PATH（含补充目录）里找每个 agent 的可执行程序。
List<AcpDetected> detectAcpAgents(
  AcpHost host, {
  List<AcpAgentSpec> catalog = acpCatalog,
}) {
  final sep = host.isWindows ? ';' : ':';
  final dirs = augmentPath(host.pathEnv, host.home, host.isWindows).split(sep);
  final suffixes = host.isWindows ? const ['.cmd', '.exe', ''] : const [''];
  final slash = host.isWindows ? '\\' : '/';
  return [
    for (final spec in catalog)
      AcpDetected(spec, _find(host, spec, dirs, suffixes, slash)),
  ];
}

String? _find(
  AcpHost host,
  AcpAgentSpec spec,
  List<String> dirs,
  List<String> suffixes,
  String slash,
) {
  for (final dir in dirs) {
    for (final suffix in suffixes) {
      final candidate = '$dir$slash${spec.binary}$suffix';
      if (host.exists(candidate)) return candidate;
    }
  }
  return null;
}
