import 'package:flutter/foundation.dart';

import '../app/core_dir.dart';
import 'platform_host.dart';

Future<PlatformHostStatus> startAppHost(
  PlatformHost host, {
  required String relay,
}) async {
  const configured = String.fromEnvironment('CET_DATA_DIR');
  final dataDir = configured.isNotEmpty ? configured : defaultCoreDataDir();
  if (dataDir == null || dataDir.isEmpty) {
    return PlatformHostStatus.failed(
      platform: defaultTargetPlatform.name,
      errorCode: 'missing_data_dir',
      message: '无法取得本机核心运行目录，请检查应用目录权限',
    );
  }
  return host.start(
    options: {
      'dataDir': dataDir,
      if (relay.trim().isNotEmpty) 'relay': relay.trim(),
    },
  );
}
