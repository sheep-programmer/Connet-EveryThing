import 'package:flutter/foundation.dart';

import '../core/core_open.dart';
import '../core/cet_core.dart';
import '../core/core_repository.dart';
import '../core/remote_open.dart';
import '../data/mesh_repository.dart';
import '../data/mock_mesh_repository.dart';
import 'core_dir.dart';

/// 显式区分真实运行与演示。真实模式初始化失败时显示错误，不能回退成假设备。
/// `--dart-define=CET_CORE=rust` 即可在本机自用；运行目录缺省时使用系统约定的
/// 应用私有目录，只有 daemon / mesh 仍必须显式提供节点配置。
Future<MeshRepository> openRepository({
  String? choice,
  String? libraryPath,
  int tickMs = 1000,

  /// 测试替换默认运行目录；正常运行使用平台约定目录。
  String? fallbackDataDir,
}) async {
  const fromEnv = String.fromEnvironment('CET_CORE', defaultValue: 'demo');
  const dataDir = String.fromEnvironment('CET_DATA_DIR');
  final want = choice ?? fromEnv;
  if (!['demo', 'mock', 'rust', 'local', 'daemon', 'mesh'].contains(want)) {
    throw ArgumentError(
      '未知 CET_CORE：$want；请选择 demo / mock / rust / local / daemon / mesh',
    );
  }
  if (want == 'daemon' || want == 'mesh') {
    if (kIsWeb) {
      throw UnsupportedError('浏览器不支持 daemon / QUIC 真实连接，请使用桌面或移动原生客户端');
    }
    const connections = String.fromEnvironment('CET_CONNECTIONS');
    if (connections.isEmpty && dataDir.isEmpty) {
      throw ArgumentError(
        'daemon / mesh 模式需要 CET_DATA_DIR 或 CET_CONNECTIONS；请提供已有节点配置',
      );
    }
    final core = await openRemoteCore(
      dataDir: dataDir,
      configFile: connections,
      pollMs: tickMs,
    );
    return CoreRepository.open(core);
  }
  if (want == 'mock') return MockMeshRepository();
  final local = want == 'rust' || want == 'local';
  if (kIsWeb) {
    if (local) throw UnsupportedError('Web 不能直接加载 Rust，请使用本机客户端');
    return MockMeshRepository(fallbackReason: '演示模式 · Web 不加载本机 Rust 核心');
  }
  // 本机自用不再要求设置 CET_DATA_DIR：没有显式目录时使用应用私有的默认目录。
  if (local) await initializeAppDirectories();
  final resolvedDataDir = dataDir.isNotEmpty
      ? dataDir
      : (local ? (fallbackDataDir ?? defaultCoreDataDir()) : '');
  if (local && (resolvedDataDir == null || resolvedDataDir.isEmpty)) {
    throw ArgumentError('真实 Rust 模式需要 CET_DATA_DIR；请提供应用私有的绝对运行目录');
  }
  try {
    final core = await openRustCore(
      libraryPath: libraryPath,
      tickMs: tickMs,
      mode: local ? 'local' : 'demo',
      dataDir: resolvedDataDir == null || resolvedDataDir.isEmpty
          ? null
          : resolvedDataDir,
    );
    final managed = local && core is JsonCore
        ? await openLocalMeshCore(
            core,
            pollMs: tickMs,
            connectionRegistryPath: '$resolvedDataDir/ui-connections.json',
          )
        : core;
    return await CoreRepository.open(managed);
  } catch (e) {
    if (local) rethrow;
    debugPrint('Rust 演示核心未加载：$e');
    return MockMeshRepository(fallbackReason: '演示模式 · Rust 演示核心未加载：$e');
  }
}

/// 把启动阶段的异常变成可以直接展示给用户的短提示。
///
/// 动态库加载错误可能包含机器上的绝对路径，配置读取错误也可能包含
/// 用户的文件名；这里按错误类别归纳，避免把路径、令牌或内部诊断直接
/// 放进界面，同时保留下一步可执行的检查项。
String startupErrorMessage(Object error) {
  final raw = error.toString();
  if (raw.contains('Web 不能') || raw.contains('浏览器不支持')) {
    return '当前浏览器不能运行真实 Rust、daemon 或 QUIC 核心。请使用桌面/移动原生客户端；Web 仅支持演示模式。';
  }
  if (raw.contains('CET_DATA_DIR')) {
    return '缺少真实核心运行目录。请用 CET_DATA_DIR 指向应用私有目录，并确认该目录可读写且没有被另一个 CET 进程占用。';
  }
  if (raw.contains('CET_CONNECTIONS')) {
    return '缺少远程连接配置。请用 CET_CONNECTIONS 指向 connections.json，或为 daemon 模式提供 CET_DATA_DIR。';
  }
  if (raw.contains('找不到 Rust 核心动态库') || raw.contains('没有 dart:ffi')) {
    return '找不到当前平台的 Rust 核心动态库。请先构建对应平台产物，并确认它已放入应用包的标准目录；Web 不支持动态库。';
  }
  if (raw.contains('ABI 版本') || raw.contains('ABI')) {
    return 'Rust 核心 ABI 与 Flutter 客户端不匹配。请用同一版本重新构建 cet-ffi 和应用。';
  }
  if (raw.contains('协议版本') || raw.contains('协议不兼容')) {
    return 'Rust 核心协议版本与 Flutter 客户端不匹配。请升级或重新构建两端后再连接。';
  }
  if (raw.contains('FileSystemException') || raw.contains('无法读取')) {
    return '无法读取核心或连接配置。请确认目录、connections.json 和令牌文件存在，并授予应用所需的文件访问权限。';
  }
  // 顺序很重要：先判「连不上」，再判「凭据不对」。「凭据」这个词也出现在
  // 连接失败的复合消息里，先匹配它会把「daemon 没在跑」误报成「令牌有问题」。
  if (raw.contains('daemon 连接失败') || raw.contains('未能连接任何节点')) {
    return '无法连接远程节点。请确认 daemon 正在运行、配置中的节点地址有效（含端口转发），并检查令牌和协议版本。';
  }
  if (raw.contains('invalid, expired or revoked credential') ||
      raw.contains('令牌')) {
    return '远程凭据不可用或格式不正确。请检查令牌文件权限，并重新导出配对配置。';
  }
  if (raw.contains('客户端配置') || raw.contains('transport 仅支持')) {
    return '远程连接配置无效。请检查 version、connections，以及每个连接的 transport 和必需路径。';
  }
  if (raw.contains('未知 CET_CORE')) {
    return raw.replaceFirst('Invalid argument(s): ', '');
  }
  return '真实核心启动失败。请检查平台产物、运行目录和连接配置，然后重试。';
}
