/// Web 没有本地运行目录；本地模式在 Web 上本来就不受支持。
String? defaultCoreDataDir() => null;

Future<void> initializeAppDirectories() async {}

String? get androidApplicationFilesDirectory => null;
String? get iosApplicationHomeDirectory => null;
