import '../data/app_models.dart';
import '../data/mesh_repository.dart';
import 'live_operations.dart';

/// 应用接入失败时的中文说明，界面直接显示，不回退到编造的数据。
class AppError implements Exception {
  const AppError(this.message, {this.code});

  final String message;

  /// 后端错误码。`unsupported` 表示这个核心没有应用接口，界面应整块隐藏，
  /// 而不是把后端诊断当成一次读取失败画出来。
  final String? code;

  bool get unsupported => code == 'unsupported';

  @override
  String toString() => message;
}

/// [AppOperations.launch] 的结果：已经启动，或在等本机 owner 批准。
class AppLaunchResult {
  const AppLaunchResult.started() : approvalId = null;
  const AppLaunchResult.pending(String this.approvalId);

  final String? approvalId;

  bool get pending => approvalId != null;
}

/// 界面操作的种类：按下按钮，或往文本框里写字。
enum AppUiActKind { press, setText }

/// [AppOperations.act] 的结果：已经执行，或在等本机 owner 批准。
class AppActResult {
  const AppActResult.done() : approvalId = null;
  const AppActResult.pending(String this.approvalId);

  final String? approvalId;

  bool get pending => approvalId != null;
}

/// 按角色与名称查找元素（[AppOperations.act] 的另一种定位方式）。
/// 核心在执行时要求当前界面恰好只有一个匹配，否则拒绝。
class AppUiFind {
  const AppUiFind({required this.role, required this.name});

  final String role;
  final String name;
}

/// 设备上的应用：列表、界面结构、日志、启动与界面操作。每个调用都针对一个节点。
abstract interface class AppOperations {
  Future<AppInventory> apps(String nodeId);
  Future<UiTree> uiTree(String nodeId, String bundleId);
  Future<AppLaunchResult> launch(String nodeId, String bundleId);

  /// 用户现在正在使用的应用（只读，仅本机 owner）。
  Future<AppFront> front(String nodeId);

  /// 应用最近的系统日志（只读，仅本机 owner）。
  Future<AppLogs> logs(
    String nodeId,
    String bundleId, {
    int minutes = 15,
    int limit = 100,
    String? contains,
  });

  /// 对界面里的一个元素操作。两种定位方式二选一：
  /// - [element] + [expectRole]（+ [expectName]）：[uiTree] 里读到的路径与样子，界面变了核心会拒绝；
  /// - [find]：按角色与名称查找，当前界面必须恰好一个匹配。
  /// [expectWindow] 是读到的前窗口标题；前窗口已换成别的窗口时核心拒绝，路径不会落到别的窗口里。
  /// 写操作一律需要宿主的 owner 批准。
  Future<AppActResult> act(
    String nodeId,
    String bundleId, {
    String? element,
    String? expectRole,
    String? expectName,
    AppUiFind? find,
    String? expectWindow,
    required AppUiActKind kind,
    String? text,
  });
}

/// 真实核心：查询与命令都按 `_node_id` 路由到目标设备的守护进程。
class CoreAppOperations implements AppOperations {
  CoreAppOperations(this._live);

  final LiveOperations _live;

  Future<Map<String, dynamic>> _call(
    Map<String, Object?> request, {
    bool write = false,
  }) async {
    final result = write
        ? await _live.execute(request)
        : await _live.query(request);
    if (!result.ok) {
      throw AppError(result.errorMessage ?? '应用操作失败', code: result.errorCode);
    }
    final data = result.data;
    if (data is Map) return Map<String, dynamic>.from(data);
    throw const AppError('核心返回的应用数据格式无效');
  }

  @override
  Future<AppInventory> apps(String nodeId) async => AppInventory.fromJson(
    await _call({'type': 'app_list', '_node_id': nodeId}),
  );

  @override
  Future<UiTree> uiTree(String nodeId, String bundleId) async =>
      UiTree.fromJson(
        await _call({
          'type': 'app_ui_tree',
          'bundle_id': bundleId,
          '_node_id': nodeId,
        }),
      );

  @override
  Future<AppFront> front(String nodeId) async =>
      AppFront.fromJson(await _call({'type': 'app_front', '_node_id': nodeId}));

  @override
  Future<AppLogs> logs(
    String nodeId,
    String bundleId, {
    int minutes = 15,
    int limit = 100,
    String? contains,
  }) async => AppLogs.fromJson(
    await _call({
      'type': 'app_logs',
      'bundle_id': bundleId,
      'minutes': minutes,
      'limit': limit,
      'contains': ?contains,
      '_node_id': nodeId,
    }),
  );

  @override
  Future<AppLaunchResult> launch(String nodeId, String bundleId) async {
    final data = await _call({
      'type': 'app_launch',
      'bundle_id': bundleId,
      '_node_id': nodeId,
    }, write: true);
    final approval = data['approval_id'];
    if (data['status'] == 'pending_approval' && approval is String) {
      return AppLaunchResult.pending(approval);
    }
    return const AppLaunchResult.started();
  }

  @override
  Future<AppActResult> act(
    String nodeId,
    String bundleId, {
    String? element,
    String? expectRole,
    String? expectName,
    AppUiFind? find,
    String? expectWindow,
    required AppUiActKind kind,
    String? text,
  }) async {
    // Checked here so a malformed request never reaches the owner's approval queue.
    if (find == null && (element == null || expectRole == null)) {
      throw const AppError('请指定元素（element 与 expect_role），或改用 find 按角色与名称查找');
    }
    if (find != null &&
        (element != null || expectRole != null || expectName != null)) {
      throw const AppError('find 不能与 element、expect_role、expect_name 同时使用');
    }
    final target = find == null
        ? <String, Object?>{
            'element': element,
            'expect_role': expectRole,
            'expect_name': ?expectName,
          }
        : <String, Object?>{
            'find': {'role': find.role, 'name': find.name},
          };
    final data = await _call({
      'type': 'app_ui_act',
      '_node_id': nodeId,
      'request': {
        'bundle_id': bundleId,
        ...target,
        'expect_window': ?expectWindow,
        'action': switch (kind) {
          AppUiActKind.press => {'kind': 'press'},
          AppUiActKind.setText => {'kind': 'set_text', 'text': text ?? ''},
        },
      },
    }, write: true);
    final approval = data['approval_id'];
    if (data['status'] == 'pending_approval' && approval is String) {
      return AppActResult.pending(approval);
    }
    return const AppActResult.done();
  }
}

extension AppAccess on MeshRepository {
  /// 当前仓库的应用接入；演示仓库自带演示数据，真实核心走路由查询，
  /// 没有可用的后端时返回 null，界面据此不显示应用区块。
  AppOperations? get appOperations {
    final repo = this;
    if (repo is AppOperations) return repo as AppOperations;
    final operations = live;
    return operations == null ? null : CoreAppOperations(operations);
  }
}
