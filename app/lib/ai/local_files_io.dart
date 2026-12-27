import 'dart:io';

import 'local_agents.dart';

/// 桌面版：读本机的 HOME 和配置目录，只做只读访问。
///
/// 从 Finder 启动时进程环境里没有终端里设的变量，所以还会跑一次登录 shell 的 `env`，
/// 把它的变量补进来（进程自己的优先）。钥匙串只查条目是否存在，不读内容。
Future<LocalFiles?> loadLocalFiles() async {
  final processEnv = Platform.environment;
  final home = processEnv['HOME'] ?? processEnv['USERPROFILE'] ?? '';
  if (home.isEmpty) return null;
  final env = {...await _loginShellEnv(processEnv), ...processEnv};
  return LocalFiles(
    home: home,
    env: env,
    exists: (path) =>
        FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound,
    read: (path) {
      final file = File(path);
      if (!file.existsSync()) return null;
      try {
        return file.readAsStringSync();
      } on FileSystemException {
        return null;
      }
    },
    keychainLogin:
        Platform.isMacOS &&
        await _keychainItemExists('Claude Code-credentials'),
  );
}

Future<Map<String, String>> _loginShellEnv(
  Map<String, String> processEnv,
) async {
  final shell = processEnv['SHELL'];
  if (shell == null || shell.isEmpty || Platform.isWindows) return const {};
  try {
    final result = await Process.run(shell, [
      '-l',
      '-c',
      'env',
    ]).timeout(const Duration(seconds: 4));
    if (result.exitCode != 0) return const {};
    return parseEnvOutput(result.stdout as String);
  } on Exception {
    return const {};
  }
}

/// `security find-generic-password` 不加 `-w`：只返回退出码，不输出密钥。
Future<bool> _keychainItemExists(String service) async {
  try {
    final result = await Process.run('security', [
      'find-generic-password',
      '-s',
      service,
    ]).timeout(const Duration(seconds: 4));
    return result.exitCode == 0;
  } on Exception {
    return false;
  }
}
