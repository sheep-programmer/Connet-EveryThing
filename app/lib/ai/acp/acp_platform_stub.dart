import 'acp_agents.dart';
import 'acp_rpc.dart';

/// 网页版没有本机环境，探测直接返回空。
AcpHost? currentAcpHost() => null;

/// 网页版不能启动本机进程。
Future<AcpLink> launchAcpProcess({
  required String executable,
  required List<String> arguments,
  required String pathEnv,
  required String workingDirectory,
}) async {
  throw const AcpError('网页版不能启动本机 agent，请使用桌面版。');
}

/// 网页版和手机不能启动本机 agent，只能走 API 登录。
const bool localAgentsSupported = false;
