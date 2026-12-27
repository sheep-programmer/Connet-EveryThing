import '../core/app_operations.dart';
import 'app_models.dart';

/// 演示模式的应用数据：明确是样本，不反映任何真实设备。
/// 演示中不会真的启动应用，启动请求直接说明原因。
class DemoAppOperations implements AppOperations {
  const DemoAppOperations();

  static const _apps = [
    AppEntry(
      bundleId: 'com.apple.TextEdit',
      name: '文本编辑',
      version: '1.20',
      path: '/System/Applications/TextEdit.app',
    ),
    AppEntry(
      bundleId: 'com.apple.finder',
      name: '访达',
      version: '15.0',
      path: '/System/Library/CoreServices/Finder.app',
    ),
    AppEntry(
      bundleId: 'com.apple.Safari',
      name: 'Safari 浏览器',
      version: '19.0',
      path: '/Applications/Safari.app',
    ),
    AppEntry(
      bundleId: 'com.example.backup',
      name: '备份助手',
      version: '2.4',
      path: '/Applications/备份助手.app',
    ),
    AppEntry(
      bundleId: 'com.bitwarden.desktop',
      name: 'Bitwarden',
      version: '2025.1',
      path: '/Applications/Bitwarden.app',
    ),
  ];

  @override
  Future<AppInventory> apps(String nodeId) async => const AppInventory(
    supported: true,
    reason: '',
    accessibilityTrusted: true,
    apps: _apps,
  );

  @override
  Future<AppFront> front(String nodeId) async => const AppFront(
    bundleId: 'com.apple.TextEdit',
    name: '文本编辑',
    sensitive: false,
  );

  @override
  Future<AppLogs> logs(
    String nodeId,
    String bundleId, {
    int minutes = 15,
    int limit = 100,
    String? contains,
  }) async {
    if (bundleId == 'com.bitwarden.desktop') {
      throw const AppError('这是密码或钥匙串类应用，AI 不能读取或操作它');
    }
    return const AppLogs(
      source: 'demo',
      executable: '演示应用',
      lines: ['演示日志：这是样本数据，不反映真实设备'],
      truncated: false,
    );
  }

  @override
  Future<UiTree> uiTree(String nodeId, String bundleId) async {
    if (bundleId == 'com.bitwarden.desktop') {
      throw const AppError('这是密码或钥匙串类应用，AI 不能读取或操作它');
    }
    return UiTree(
      bundleId: bundleId,
      window: '演示窗口',
      truncated: false,
      elements: const [
        UiElement(
          id: '0',
          role: 'AXWindow',
          name: '演示窗口',
          value: null,
          secure: false,
          actions: [],
        ),
        UiElement(
          id: '0.0',
          role: 'AXButton',
          name: '保存',
          value: null,
          secure: false,
          actions: ['AXPress'],
        ),
        UiElement(
          id: '0.1',
          role: 'AXTextField',
          name: '标题',
          value: '未命名',
          secure: false,
          actions: ['AXConfirm'],
        ),
        UiElement(
          id: '0.2',
          role: 'AXSecureTextField',
          name: '口令',
          value: null,
          secure: true,
          actions: [],
        ),
      ],
    );
  }

  @override
  Future<AppLaunchResult> launch(String nodeId, String bundleId) async {
    throw const AppError('演示模式不会真的启动应用');
  }

  /// 演示模式不会操作任何真实应用。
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
    throw const AppError('演示模式不会真的操作应用');
  }
}
