/// 本机进程的入口。桌面版真的启动子进程，网页版给出说明。
library;

export 'acp_platform_stub.dart' if (dart.library.io) 'acp_platform_io.dart';
