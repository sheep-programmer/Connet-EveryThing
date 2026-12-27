import 'protocol.dart';

/// 界面看到的核心。Rust 核心（通过 FFI）、测试替身都实现它。
///
/// 全部方法都是异步或事件驱动的：现在的 FFI 实现碰巧是同步调用，
/// 但接口不假设这一点，以后搬到后台 isolate 或换成别的桥都不用改界面。
abstract interface class CetCore {
  CoreInfo get info;

  /// 当前完整状态。
  Future<MeshSnapshot> snapshot();

  /// 核心推来的事件：结构变化推整份快照，高频指标推轻量的指标帧。
  Stream<CoreEvent> get events;

  /// 执行一条命令。命令自己的失败放在 [CmdResult]，不会抛异常。
  Future<CmdResult> dispatch(Command command);

  /// 立刻取走并分发累积的事件。命令执行后调用，让界面不用等下一次轮询。
  void pump();

  Future<void> dispose();
}

class CoreAccess {
  const CoreAccess(this.role, {this.podId, this.permissions});
  final Map<String, bool>? permissions;
  bool allows(String action) =>
      owner ||
      (role == 'tenant' &&
          (permissions == null || permissions![action] == true));
  final String role;
  final String? podId;
  bool get owner => role == 'owner';
  bool canUsePod(String id) => owner || (role == 'tenant' && podId == id);
}

class CoreConnection {
  const CoreConnection({
    required this.nodeId,
    required this.label,
    required this.transport,
    required this.role,
    required this.online,
    this.lastSeen,
    this.error,
    this.sharingEnabled,
    this.latency,
    this.failures = 0,
    this.nextRetry,
  });
  final String nodeId, label, transport, role;
  final bool online;
  final DateTime? lastSeen;
  final String? error;
  final bool? sharingEnabled;

  /// 最近一次成功拉取工作区的往返耗时（含序列化）。只描述客户端实际测到的
  /// 一次快照请求，不代表链路 RTT 或带宽；离线时保留最后一次成功读数。
  final Duration? latency;

  /// 连续失败次数，成功后归零。用于在界面上解释自动重连的退避节奏。
  final int failures;

  /// 距离下一次自动重试的时间；在线或没有待重试时为 null。
  final Duration? nextRetry;
}

/// Transport-independent real operations, shared by FFI, daemon and QUIC clients.
abstract interface class JsonCore implements CetCore {
  Future<CmdResult> query(Map<String, Object?> query);
  Future<CmdResult> dispatchJson(Map<String, Object?> command);
  CoreAccess accessFor(String nodeId);
  List<CoreConnection> get connections;
}
