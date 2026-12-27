// 按平台选择实现：桌面/移动给出应用私有的默认运行目录，Web 没有。
export 'core_dir_stub.dart' if (dart.library.io) 'core_dir_io.dart';
