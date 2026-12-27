import 'dart:convert';
import 'dart:io';

import 'acp_agents.dart';
import 'acp_rpc.dart';

/// 当前机器的探测环境；拿不到主目录时返回空。
AcpHost? currentAcpHost() {
  final env = Platform.environment;
  final isWindows = Platform.isWindows;
  final home = isWindows
      ? (env['USERPROFILE'] ?? env['HOME'])
      : env['HOME'];
  if (home == null || home.isEmpty) return null;
  return AcpHost(
    home: home,
    pathEnv: env['PATH'] ?? env['Path'] ?? '',
    exists: (path) => File(path).existsSync(),
    isWindows: isWindows,
  );
}

/// 启动一个 agent 子进程，通过 stdin/stdout 说 ACP。
///
/// [pathEnv] 应该是 [augmentPath] 的结果，让 agent 脚本里的 `node` 也能找到。
/// Windows 上的 .cmd/.bat 必须经过 shell 才能运行。
Future<AcpLink> launchAcpProcess({
  required String executable,
  required List<String> arguments,
  required String pathEnv,
  required String workingDirectory,
}) async {
  final isWindows = Platform.isWindows;
  final lower = executable.toLowerCase();
  final needsShell =
      isWindows && (lower.endsWith('.cmd') || lower.endsWith('.bat'));
  final Process process;
  try {
    process = await Process.start(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      environment: {isWindows ? 'Path' : 'PATH': pathEnv},
      runInShell: needsShell,
    );
  } on ProcessException catch (error) {
    throw AcpError('无法启动 $executable：${error.message}');
  }
  return _IoAcpLink(process);
}

class _IoAcpLink implements AcpLink {
  _IoAcpLink(this._process) {
    _lines = _process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter());
    // 没人读 stderr 进程会卡住，所以一直读，只保留末尾一段。
    _process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen(_onStderr, onError: (Object _) {});
    // 进程退出后写 stdin 会报错，这里吞掉，断开由 exitCode 通知。
    _process.stdin.done.catchError((Object _) {});
  }

  static const _keep = 2000;

  final Process _process;
  late final Stream<String> _lines;
  final StringBuffer _stderr = StringBuffer();

  @override
  Stream<String> get lines => _lines;

  @override
  void writeLine(String line) {
    try {
      _process.stdin.add(utf8.encode('$line\n'));
    } on StateError {
      // stdin 已经关闭，进程正在退出。
    }
  }

  @override
  Future<int> get exitCode => _process.exitCode;

  @override
  String get stderrTail => _stderr.toString();

  @override
  void kill() {
    _process.kill();
  }

  void _onStderr(String chunk) {
    _stderr.write(chunk);
    if (_stderr.length > _keep * 2) {
      final text = _stderr.toString();
      _stderr
        ..clear()
        ..write(text.substring(text.length - _keep));
    }
  }
}

/// 只有桌面系统能跑本机 agent；手机上只能走 API 登录。
bool get localAgentsSupported => !Platform.isIOS && !Platform.isAndroid;
