import 'dart:io';

import 'package:flutter/services.dart';

String? _androidFilesDirectory;
String? _iosHomeDirectory;
String? get iosApplicationHomeDirectory => _iosHomeDirectory;

String? get androidApplicationFilesDirectory => _androidFilesDirectory;

/// Android 不保证提供 HOME。原生 filesDir 同时适用于多用户及不同包名。
Future<void> initializeAppDirectories() async {
  if (Platform.isIOS && _iosHomeDirectory == null) {
    try {
      final home = await const MethodChannel('dev.cet.cet_app/host')
          .invokeMethod<String>('applicationHomeDirectory');
      if (home != null &&
          home.startsWith('/') &&
          Directory(home).existsSync()) {
        _iosHomeDirectory = home;
      }
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
    return;
  }
  if (!Platform.isAndroid || _androidFilesDirectory != null) return;
  try {
    final path = await const MethodChannel('dev.cet.cet_app/host')
        .invokeMethod<String>('applicationFilesDirectory');
    if (path != null && path.startsWith('/') && Directory(path).existsSync()) {
      _androidFilesDirectory = path;
    }
  } on MissingPluginException {
    // 运行目录仍不可用，由启动页显示可重试的初始化错误。
  } on PlatformException {
    // 同上，绝不使用其它应用或系统目录作为替代。
  }
}

/// 本地模式的默认运行目录：本机自用不需要再设置 `CET_DATA_DIR`。
///
/// 用系统约定的应用数据目录，和 `settings_store_io.dart` 保持同一风格：
/// - macOS：`~/Library/Application Support/cet/core`
/// - Android：系统 `filesDir` 下的 `cet/core`
/// - Windows：`%APPDATA%\cet\core`
/// - Linux：`$XDG_STATE_HOME/cet/core`（默认 `~/.local/state/cet/core`）
///
/// 目录不可创建或不可写时返回 `null`，由调用方给出明确的启动错误，
/// 不会悄悄退回到演示模式。
String? defaultCoreDataDir() {
  final env = Platform.environment;
  final home = Platform.isIOS
      ? iosApplicationHomeDirectory
      : env['HOME'] ?? env['USERPROFILE'];
  if (Platform.isAndroid && _androidFilesDirectory == null) return null;
  if (!Platform.isAndroid && (home == null || home.isEmpty)) return null;
  final dir = Platform.isAndroid
      ? '$_androidFilesDirectory/cet/core'
      : Platform.isMacOS || Platform.isIOS
      ? '$home/Library/Application Support/cet/core'
      : Platform.isWindows
      ? '${env['APPDATA'] ?? '$home/AppData/Roaming'}/cet/core'
      : '${env['XDG_STATE_HOME'] ?? '$home/.local/state'}/cet/core';
  try {
    final created = Directory(dir)..createSync(recursive: true);
    // 数据目录里有令牌和终端记录：只让本人访问。
    if (!Platform.isWindows && !Platform.isIOS && !Platform.isAndroid) {
      Process.runSync('chmod', ['700', created.path]);
    }
    return created.path;
  } on FileSystemException {
    return null;
  }
}
