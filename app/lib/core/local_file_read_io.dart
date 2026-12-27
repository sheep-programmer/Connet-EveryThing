import 'dart:io';

import 'local_file_read.dart';

Future<LocalFileRead> readLocalFileBytes(
  String path, {
  required int maxBytes,
}) async {
  final problem = absolutePathProblem(path, '清单文件');
  if (problem != null) return LocalFileRead.failure(problem);
  final file = File(path.trim());
  try {
    if (!await file.exists()) {
      return const LocalFileRead.failure('找不到清单文件，请检查路径');
    }
    final length = await file.length();
    if (length > maxBytes) {
      return LocalFileRead.failure(
        '清单超过 ${(maxBytes / 1024).round()} KiB；请用 CLI 或 MCP 导入更大的清单',
      );
    }
    return LocalFileRead.bytes(await file.readAsBytes());
  } on FileSystemException {
    return const LocalFileRead.failure('无法读取清单文件，请检查路径和访问权限');
  }
}
