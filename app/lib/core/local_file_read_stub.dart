import 'local_file_read.dart';

/// 网页版没有本机文件系统；模型导入仍可走 CLI / rpc-stdio / MCP。
Future<LocalFileRead> readLocalFileBytes(
  String path, {
  required int maxBytes,
}) async => const LocalFileRead.failure('当前平台不能读取本机文件；请在桌面端导入模型');
