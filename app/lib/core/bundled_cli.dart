import 'dart:io';

/// Explicit CET_BIN wins. Packaged desktop apps resolve their sibling
/// CLI from the running executable, even after the bundle has been moved.
/// Empty means no usable default; the caller can ask for an explicit CLI path.
String defaultCetCliPath({
  String? configuredPath,
  String? executablePath,
  bool? macOS,
  bool? linux,
  bool? windows,
}) {
  const configured = String.fromEnvironment('CET_BIN');
  final override = (configuredPath ?? configured).trim();
  if (override.isNotEmpty) return override;
  final isWindows =
      windows ?? (macOS == null && linux == null && Platform.isWindows);
  final isLinux = linux ?? (macOS == null && !isWindows && Platform.isLinux);
  if (!isWindows && !isLinux && !(macOS ?? Platform.isMacOS)) return '';
  try {
    final executable = File(executablePath ?? Platform.resolvedExecutable)
        .absolute;
    final dir = executable.parent;
    if (isWindows) {
      if (executable.uri.pathSegments.last.toLowerCase() != 'cet_app.exe' ||
          !File.fromUri(dir.uri.resolve('cet_ffi.dll')).existsSync()) {
        return '';
      }
    } else if (isLinux) {
      if (!executable.path.endsWith('/cet_app') ||
          !File.fromUri(dir.uri.resolve('lib/libcet_ffi.so')).existsSync()) {
        return '';
      }
    } else if (!dir.path.endsWith('/Contents/MacOS') ||
        !dir.parent.parent.path.endsWith('.app')) {
      return '';
    }
    final cli = File.fromUri(dir.uri.resolve(isWindows ? 'cet.exe' : 'cet'));
    if ((isLinux || isWindows) && FileSystemEntity.isLinkSync(cli.path)) {
      return '';
    }
    final stat = cli.statSync();
    // 0x49 = the POSIX owner/group/other execute bits.
    if (stat.type != FileSystemEntityType.file ||
        (!isWindows && (stat.mode & 0x49) == 0)) {
      return '';
    }
    return cli.path;
  } on FileSystemException {
    return '';
  }
}
