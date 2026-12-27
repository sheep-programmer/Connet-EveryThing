import '../data/mesh_repository.dart';
import 'cet_core.dart';
import 'core_repository.dart' show AlertError;
import 'protocol.dart';

abstract interface class LiveOperations {
  Future<CmdResult> query(Map<String, Object?> query);
  Future<CmdResult> execute(Map<String, Object?> command);
  CoreAccess accessFor(String nodeId);
  Capabilities capabilitiesFor(String nodeId);
  List<CoreConnection> get connections;
}

/// Optional capability: take a freshly paired connection without a restart.
abstract interface class ConnectionJoiner {
  bool get canJoinConnections;

  /// Throws if the node is unreachable, duplicated or fails verification; the
  /// existing connections are left untouched in that case.
  Future<void> joinConnections(String configFile, {String? label});
}

extension LiveRepository on MeshRepository {
  LiveOperations? get live =>
      coreInfo.isLive && this is LiveOperations ? this as LiveOperations : null;
  bool manages(String nodeId) => live?.accessFor(nodeId).owner ?? true;
  Capabilities capabilitiesFor(String nodeId) =>
      live?.capabilitiesFor(nodeId) ?? coreInfo.capabilities;
  bool canUseTerminal(String nodeId) {
    final access = live?.accessFor(nodeId) ?? const CoreAccess('owner');
    return access.allows('terminal') && capabilitiesFor(nodeId).pty;
  }

  bool usesPod(String podId) {
    final node = podById(podId)?.nodeId;
    return node != null && (live?.accessFor(node).canUsePod(podId) ?? true);
  }
}

/// 告警规则读写。规则存在每个节点的核心状态里，owner 可写、viewer 只读；
/// 演示仓库没有这些操作，界面据此隐藏整个面板。
abstract interface class AlertOperations {
  /// 规则与最近触发记录；失败抛 [AlertError]。
  Future<AlertView> alerts();

  /// 增改一条规则（按 id 替换）；返回 null 或给用户看的错误说明。
  Future<String?> setAlert(AlertRule rule);

  /// 删除一条规则；返回 null 或给用户看的错误说明。
  Future<String?> removeAlert(String id);
}

extension AlertAccess on MeshRepository {
  /// 当前仓库的告警操作；没有真实后端时返回 null。
  AlertOperations? get alertOperations {
    final repo = this;
    if (repo is AlertOperations) return repo as AlertOperations;
    return null;
  }
}
