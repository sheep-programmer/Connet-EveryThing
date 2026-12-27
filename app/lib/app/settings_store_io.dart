import 'dart:io';

import 'settings_store.dart';
import 'core_dir.dart';

/// 原生客户端：保存到用户/应用私有目录，权限设为仅本人可读写。
///
/// 旧版把 AI 设置写在 `ai-settings.json`；首次读取新文件不存在时会读旧文件，
/// 下一次保存自动写入新文件。旧文件不自动删除，避免替用户销毁可能仍有用的密钥。
AppSettingsStore? createAppSettingsStore() {
  final home = Platform.isIOS
      ? iosApplicationHomeDirectory
      : Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
  final androidFiles = androidApplicationFilesDirectory;
  if (Platform.isAndroid && androidFiles == null) return null;
  if (!Platform.isAndroid && (home == null || home.isEmpty)) return null;
  final dir = Platform.isAndroid
      ? '$androidFiles/cet'
      : Platform.isMacOS || Platform.isIOS
      ? '$home/Library/Application Support/cet'
      : Platform.isWindows
      ? '${Platform.environment['APPDATA'] ?? '$home/AppData/Roaming'}/cet'
      : '$home/.config/cet';
  return FileAppSettingsStore(
    '$dir/settings.json',
    legacyPath: '$dir/ai-settings.json',
  );
}

class FileAppSettingsStore implements AppSettingsStore {
  FileAppSettingsStore(this.path, {this.legacyPath});

  final String path;
  final String? legacyPath;

  @override
  StoredSettings? load() {
    final current = _read(path);
    if (current != null) return current;
    final legacy = legacyPath;
    return legacy == null ? null : _read(legacy);
  }

  StoredSettings? _read(String filePath) {
    final file = File(filePath);
    if (!file.existsSync()) return null;
    try {
      return decodeSettings(file.readAsStringSync());
    } on FileSystemException {
      return null;
    }
  }

  @override
  void save(StoredSettings settings) {
    final file = File(path);
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(encodeSettings(settings));
    // 文件里有密钥：只让本人读写。
    if (!Platform.isWindows && !Platform.isIOS && !Platform.isAndroid) {
      Process.runSync('chmod', ['600', path]);
    }
  }
}
