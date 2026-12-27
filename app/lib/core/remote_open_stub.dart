import 'cet_core.dart';

Future<JsonCore> openLocalMeshCore(
  JsonCore local, {
  int pollMs = 1000,
  String? connectionRegistryPath,
}) => Future.error(UnsupportedError('浏览器不支持本机核心'));
Future<CetCore> openRemoteCore({
  String? dataDir,
  String? configFile,
  int pollMs = 1000,
}) => Future.error(UnsupportedError('浏览器不支持本机 daemon / QUIC 客户端，请使用原生应用'));
