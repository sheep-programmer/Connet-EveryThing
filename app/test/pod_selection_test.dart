import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/live_operations.dart';
import 'package:cet_app/core/protocol.dart';
import 'package:cet_app/data/mesh_repository.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 演示仓库永远是 owner；这里把连接改成真实核心里的只读/租户身份，
/// 用来复现「界面上能勾选，点了却没反应」的非 owner 场景。
class _AccessRepo extends MockMeshRepository implements LiveOperations {
  _AccessRepo(this._accessForNode) : super(autoTick: false);

  final CoreAccess Function(String nodeId) _accessForNode;

  @override
  CoreInfo get coreInfo => const CoreInfo(
    mode: 'local',
    name: 'cet-test',
    version: '0.1.0',
    protocolVersion: kProtocolVersion,
    abiVersion: kAbiVersion,
    backend: 'rust',
    platform: 'dart',
    capabilities: Capabilities.all,
  );

  @override
  CoreAccess accessFor(String nodeId) => _accessForNode(nodeId);

  @override
  Capabilities capabilitiesFor(String nodeId) => Capabilities.all;

  @override
  List<CoreConnection> get connections => const [];

  @override
  Future<CmdResult> query(Map<String, Object?> query) async =>
      CmdResult.error('unsupported', 'test');

  @override
  Future<CmdResult> execute(Map<String, Object?> command) async =>
      CmdResult.error('unsupported', 'test');
}

Future<void> _boot(
  WidgetTester tester,
  MeshRepository repo, {
  Size size = const Size(1440, 1000),
  TargetPlatform platform = TargetPlatform.macOS,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    CetApp(repo: repo, platformOverride: platform, initialPath: '/shares/pods'),
  );
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  testWidgets('只读连接不显示点了也没用的批量选择', (tester) async {
    final semantics = tester.ensureSemantics();
    final repo = _AccessRepo((_) => const CoreAccess('readonly'));
    addTearDown(repo.dispose);
    await _boot(tester, repo);

    // 列表本身照常显示，只是不提供 owner 才有的批量暂停/继续。
    expect(find.text('agent-box'), findsOneWidget);
    expect(find.semantics.byLabel('选择 agent-box'), findsNothing);
    expect(find.semantics.byLabel('全选可管理的 Pod'), findsNothing);
    expect(find.textContaining('已选 '), findsNothing);
    semantics.dispose();
  });

  testWidgets('手机上的只读连接同样不显示批量选择', (tester) async {
    final semantics = tester.ensureSemantics();
    final repo = _AccessRepo((_) => const CoreAccess('observer'));
    addTearDown(repo.dispose);
    await _boot(
      tester,
      repo,
      size: const Size(390, 844),
      platform: TargetPlatform.android,
    );

    expect(find.text('agent-box'), findsOneWidget);
    expect(find.semantics.byLabel('选择 agent-box'), findsNothing);
    expect(find.semantics.byLabel('全选可管理的 Pod'), findsNothing);
    expect(find.textContaining('已选 '), findsNothing);
    semantics.dispose();
  });

  testWidgets('部分节点可管理时，只有可管理的 Pod 能被勾选', (tester) async {
    final semantics = tester.ensureSemantics();
    final repo = _AccessRepo(
      (nodeId) => CoreAccess(nodeId == 'desk' ? 'owner' : 'tenant'),
    );
    addTearDown(repo.dispose);
    await _boot(tester, repo);

    // desk 上的两个 Pod 归我管，其余节点上的不可勾选。
    expect(find.semantics.byLabel('选择 ml'), findsOneWidget);
    expect(find.semantics.byLabel('选择 friend-tmp'), findsOneWidget);
    expect(find.semantics.byLabel('选择 agent-box'), findsNothing);
    expect(find.semantics.byLabel('选择 backup'), findsNothing);

    tester.semantics.tap(find.semantics.byLabel('全选可管理的 Pod'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('已选 2 个'), findsOneWidget);
    semantics.dispose();
  });
}
