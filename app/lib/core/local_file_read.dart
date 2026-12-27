import 'local_file_read_stub.dart'
    if (dart.library.io) 'local_file_read_io.dart';

/// 读取结果：要么有字节，要么有一句可以直接展示给用户的原因。
class LocalFileRead {
  const LocalFileRead.bytes(List<int> this.bytes) : error = null;
  const LocalFileRead.failure(String this.error) : bytes = null;

  final List<int>? bytes;
  final String? error;

  bool get ok => bytes != null;
}

/// 模型清单是文本但后端按字节数组接收；控制 RPC 上限为 2 MiB，
/// JSON 数组还会放大，所以界面保守地限制在 512 KiB。
const maxModelManifestBytes = 512 * 1024;

Future<LocalFileRead> readLocalModelManifest(String path) =>
    readLocalFileBytes(path, maxBytes: maxModelManifestBytes);

/// 绝对路径在三个桌面平台上都能先做一次本地检查，避免把相对路径
/// 发到核心后按守护进程的工作目录解析。
String? absolutePathProblem(String path, String label) {
  final value = path.trim();
  if (value.isEmpty) return '请填写$label';
  if (value.contains('\u0000')) return '$label 含有非法字符';
  final absolute =
      value.startsWith('/') ||
      value.startsWith(r'\\') ||
      RegExp(r'^[A-Za-z]:[\\/]').hasMatch(value);
  return absolute ? null : '$label 必须是绝对路径';
}
