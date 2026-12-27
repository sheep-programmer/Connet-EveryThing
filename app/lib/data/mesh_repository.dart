import 'package:flutter/foundation.dart';

import '../core/protocol.dart' show CoreInfo;
import 'models.dart';

/// 界面层与 cetd 之间的唯一接口。
/// 现在由 [MockMeshRepository] 实现；接入 Rust 核心（flutter_rust_bridge）后，
/// 只需要提供另一个实现，界面代码不用改。
abstract interface class MeshRepository implements Listenable {
  List<MeshNode> get nodes;
  MeshNode get self;
  List<Job> get jobs;
  List<ApprovalRequest> get approvals;
  List<ActivityEvent> get events;
  List<InferenceEndpoint> get endpoints;

  /// 全局共享开关（false = 已收回全部算力）
  bool get sharingEnabled;

  /// 当前后端的信息（Rust 核心或模拟）和它报告的平台能力。
  CoreInfo get coreInfo;

  /// 没有被调用方处理的命令错误，界面据此弹提示。
  Stream<String> get errors;

  MeshNode? nodeById(String id);
  Pod? podById(String id);
  List<Pod> get allPods;

  /// 所有会改变状态的操作返回 `null`（成功）或一句给用户看的错误说明。
  /// 没有自己处理返回值的调用方，错误会同时出现在 [errors] 流里（界面据此弹提示）。
  Future<String?> approve(String requestId);
  Future<String?> reject(String requestId);
  Future<String?> recallAll();
  Future<String?> resumeSharing();
  Future<String?> setPodPaused(String podId, bool paused);
  Future<String?> createPod({
    required String nodeId,
    required String name,
    required String location,
    required IsolationTier tier,
    required double quotaGb,
    required NetPolicy net,
  });
  Future<String?> cancelJob(String jobId);
  Future<String?> revokeTenant(String podId, String tenantName);
  Future<String?> extendTenant(String podId, String tenantName, Duration by);
  Future<String?> resizePod(String podId, double quotaGb);
  Future<String?> snapshotPod(String podId);
  Future<String?> destroyPod(String podId);

  /// 释放核心连接与后台定时器。界面退出时必须调用，否则进程会留着
  /// 轮询任务和套接字直到强制结束。
  void dispose();
}
