import '../data/cluster_models.dart';
import '../data/mesh_repository.dart';

/// 集群操作的失败一律带上可读的中文说明，界面不用猜错误码。
class ClusterError implements Exception {
  const ClusterError(this.message, {this.code});

  final String message;

  /// 后端错误码。`unsupported` 表示这个核心根本没有集群接口，界面应该
  /// 说明「不支持」而不是把后端诊断当成一次读取失败。
  final String? code;

  bool get unsupported => code == 'unsupported';

  @override
  String toString() => message;
}

/// [ClusterOperations.start] 的结果：要么已经开始（有 run id），
/// 要么在等本机 owner 批准（有审批 id）。
class ClusterStartResult {
  const ClusterStartResult.started(String this.runId) : approvalId = null;
  const ClusterStartResult.pending(String this.approvalId, {this.runId});

  final String? runId;
  final String? approvalId;

  bool get pending => approvalId != null;
}

/// [ClusterOperations.importModel] 的结果。导入是 L4 操作，远程发起时
/// 核心会先排队等本机 owner 批准，此时还没有模型 id。
class ModelImportResult {
  const ModelImportResult.imported(String this.modelId) : approvalId = null;
  const ModelImportResult.pending(String this.approvalId) : modelId = null;

  final String? modelId;
  final String? approvalId;

  bool get pending => approvalId != null;
}

/// [ClusterOperations.removeModel] 的结果；移除同样是 L4 操作。
class ModelRemoveResult {
  const ModelRemoveResult.removed() : approvalId = null;
  const ModelRemoveResult.pending(String this.approvalId);

  final String? approvalId;

  bool get pending => approvalId != null;
}

/// 集群规划与运行接口，真实核心和演示仓库共用。
abstract interface class ClusterOperations {
  Future<ClusterDevices> devices();
  Future<List<ClusterModelSummary>> models();

  /// 导入一个已签名的模型清单。对象目录是运行核心的那台机器上的绝对路径。
  /// 已经被本机 owner 授权时直接返回模型 id，否则返回待审批编号。
  Future<ModelImportResult> importModel({
    required List<int> manifest,
    required String objectRoot,
  });

  /// 从本机模型库移除引用。正在运行时由核心拒绝；未被授权时进入审批队列。
  Future<ModelRemoveResult> removeModel(String modelId);
  Future<ClusterPreview> preview({
    required String modelId,
    required List<String> devices,
    List<int>? cuts,
    required String sensitivity,
  });
  Future<ClusterRun?> run(String? runId);
  Future<ClusterRunMetrics?> metrics(String runId);
  Future<ClusterStageStatus> stageStatus(String runId, int stage);
  Future<String?> plan({
    required String modelId,
    required String sensitivity,
    List<String> devices = const [],
    List<int>? cuts,
  });
  Future<ClusterStartResult> start(String planId);
  Future<String?> stop(String runId, {int drainSeconds = 10});
}

extension ClusterAccess on MeshRepository {
  /// 当前仓库的集群操作；不支持时给出中文错误而不是静默空数据。
  ClusterOperations get cluster {
    final repository = this;
    if (repository is ClusterOperations) {
      return repository as ClusterOperations;
    }
    throw const ClusterError('当前后端不支持集群操作');
  }

  /// 演示数据必须显示「演示」徽章；真实 Rust 核心不显示。
  bool get clusterIsDemo => !coreInfo.isRust;
}
