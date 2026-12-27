import 'dart:async';

import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/core_repository.dart';
import 'package:cet_app/core/pairing.dart';
import 'package:cet_app/core/protocol.dart';
import 'package:cet_app/data/models.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/features/compute/capsule_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

final _friend = 'ab' * 32;
const _code = 'KQ7M-2XPR';

ApprovalRequest _capsuleApproval() => ApprovalRequest(
  id: 'approval-cap',
  risk: Risk.l4,
  who: 'owner',
  fromNode: 'host-a',
  targetNode: 'host-a',
  action: 'create_capsule',
  target: 'friend-tmp',
  reason: '需要本机所有者确认',
  impact: '创建仅 WASM 的分享舱「friend-tmp」（5 GB），授予公钥 abababababab… 的设备访问；1 天 后自动销毁舱内全部文件与该设备的访问。',
  expiresAt: DateTime.now().add(const Duration(minutes: 5)),
  tool: 'create_capsule',
);

class _CapsuleCore implements JsonCore {
  final commands = <Map<String, Object?>>[];
  final pending = <ApprovalRequest>[];
  CmdResult? createFailure, approveFailure;
  final controller = StreamController<CoreEvent>.broadcast(sync: true);

  @override
  CoreInfo get info => CoreInfo.fromJson({
    'mode': 'local',
    'name': 'test',
    'backend': 'rust',
    'protocol_version': 1,
    'abi_version': 1,
  });
  @override
  CoreAccess accessFor(String nodeId) => const CoreAccess('owner');
  @override
  List<CoreConnection> get connections => [];
  @override
  Stream<CoreEvent> get events => controller.stream;
  @override
  Future<MeshSnapshot> snapshot() async => MeshSnapshot(
    sharingEnabled: true,
    nodes: [
      MeshNode(
        id: 'host-a',
        name: 'Owner host',
        os: OsKind.linux,
        osVersion: 'Linux',
        kind: DeviceKind.server,
        online: true,
        path: PathInfo(kind: PathKind.direct),
        hardware: 'test host',
        cpu: 0,
        mem: 0,
        isSelf: true,
      ),
    ],
    jobs: [],
    approvals: List.of(pending),
    events: [],
    endpoints: [],
  );
  @override
  Future<CmdResult> query(Map<String, Object?> query) async =>
      CmdResult.success;
  @override
  Future<CmdResult> dispatch(Command command) => dispatchJson(command.toJson());
  @override
  Future<CmdResult> dispatchJson(Map<String, Object?> command) async {
    commands.add(Map.of(command));
    switch (command['type']) {
      case 'create_capsule':
        if (createFailure != null) return createFailure!;
        pending.add(_capsuleApproval());
        controller.add(SnapshotEvent(await snapshot()));
        return const CmdResult(
          ok: true,
          data: {'status': 'pending_approval', 'approval_id': 'approval-cap'},
        );
      case 'approve':
        if (approveFailure != null) return approveFailure!;
        pending.clear();
        return CmdResult(
          ok: true,
          data: {
            'pod_id': 'host-a/friend-tmp',
            'short_code': _code,
            'expires_at_ms': DateTime.now()
                .add(const Duration(days: 1))
                .millisecondsSinceEpoch,
          },
        );
      case 'reject':
        pending.clear();
        return CmdResult.success;
    }
    return CmdResult.success;
  }

  @override
  void pump() {}
  @override
  Future<void> dispose() => controller.close();
}

Future<_CapsuleCore> _open(
  WidgetTester tester, {
  Size size = const Size(1000, 900),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final core = _CapsuleCore();
  final repo = await CoreRepository.open(core);
  addTearDown(repo.dispose);
  await tester.pumpWidget(
    CetScope(
      repo: repo,
      settings: AppSettings(),
      child: MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => showCapsuleDialog(context),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return core;
}

void main() {
  testWidgets('创建、核对、批准后才显示一次性短码', (tester) async {
    final core = await _open(tester);
    await tester.enterText(find.byKey(const ValueKey('capsule-peer')), _friend);
    await tester.tap(find.byKey(const ValueKey('capsule-ttl-86400')));
    await tester.tap(find.byKey(const ValueKey('capsule-quota-5')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('capsule-create')));
    await tester.pumpAndSettle();

    final sent = core.commands.single;
    expect(sent['type'], 'create_capsule');
    expect(sent['name'], 'friend-tmp');
    expect(sent['peer_id'], _friend);
    expect(sent['ttl_s'], 86400);
    expect(sent['quota_gb'], 5);

    // The owner reads exactly what the approval grants before saying yes.
    final impact = tester.widget<Text>(
      find.byKey(const ValueKey('capsule-impact')),
    );
    expect(impact.data, contains('自动销毁'));
    expect(impact.data, contains('abababababab'));
    expect(find.byKey(const ValueKey('capsule-code')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('capsule-approve')));
    await tester.pumpAndSettle();
    // Local confirmation, as for every other owner decision.
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();

    expect(core.commands.map((c) => c['type']), ['create_capsule', 'approve']);
    expect(core.commands.last['id'], 'approval-cap');
    expect(find.byKey(const ValueKey('capsule-code')), findsOneWidget);
    expect(find.text(_code), findsOneWidget);
    expect(find.textContaining('只显示这一次'), findsOneWidget);
    expect(find.textContaining('cet pair --code $_code'), findsOneWidget);
  });

  testWidgets('取消本机确认就不会批准，也不会拿到短码', (tester) async {
    final core = await _open(tester);
    await tester.enterText(find.byKey(const ValueKey('capsule-peer')), _friend);
    await tester.tap(find.byKey(const ValueKey('capsule-create')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('capsule-approve')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(core.commands.map((c) => c['type']), ['create_capsule']);
    expect(find.byKey(const ValueKey('capsule-code')), findsNothing);
  });

  testWidgets('不合格的输入在发请求之前就被拦下', (tester) async {
    final core = await _open(tester);
    for (final bad in ['', 'not-a-key', 'AB' * 32, '${'ab' * 31}a']) {
      await tester.enterText(find.byKey(const ValueKey('capsule-peer')), bad);
      await tester.tap(find.byKey(const ValueKey('capsule-create')));
      await tester.pump();
      expect(
        find.byKey(const ValueKey('capsule-error')),
        findsOneWidget,
        reason: bad,
      );
    }
    await tester.enterText(find.byKey(const ValueKey('capsule-peer')), _friend);
    await tester.enterText(
      find.byKey(const ValueKey('capsule-name')),
      'has space',
    );
    await tester.tap(find.byKey(const ValueKey('capsule-create')));
    await tester.pump();
    expect(find.byKey(const ValueKey('capsule-error')), findsOneWidget);
    expect(core.commands, isEmpty, reason: 'nothing reaches the core');
  });

  testWidgets('手机上分享舱表单和短码都排得下', (tester) async {
    final core = await _open(tester, size: const Size(390, 844));
    await tester.enterText(find.byKey(const ValueKey('capsule-peer')), _friend);
    await tester.pump();
    // 表单里的四个有效期芯片和四个配额芯片都必须在屏幕内，
    // 否则手机上会横向溢出（debug 版直接画黄黑条纹）。
    for (final label in ['30 分钟', '2 小时', '1 天', '7 天', '1 GB', '50 GB']) {
      final rect = tester.getRect(find.text(label));
      expect(rect.left, greaterThanOrEqualTo(0), reason: label);
      expect(rect.right, lessThanOrEqualTo(390), reason: label);
    }
    await tester.tap(find.byKey(const ValueKey('capsule-create')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('capsule-approve')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    // 短码是这一屏唯一要看的东西，28 号等宽字不能被挤到换行。
    final code = tester.getRect(find.byKey(const ValueKey('capsule-code')));
    expect(code.right, lessThanOrEqualTo(390));
    expect(code.width, greaterThan(0));
    expect(core.commands.map((c) => c['type']), ['create_capsule', 'approve']);
  });

  testWidgets('核心拒绝时原样显示原因，停留在表单', (tester) async {
    final core = await _open(tester);
    core.createFailure = CmdResult.error(
      'operation_failed',
      'Pod name already exists',
    );
    await tester.enterText(find.byKey(const ValueKey('capsule-peer')), _friend);
    await tester.tap(find.byKey(const ValueKey('capsule-create')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Pod name already exists'), findsOneWidget);
    expect(find.byKey(const ValueKey('capsule-create')), findsOneWidget);
  });

  testWidgets('从审批卡片进入时直接核对并批准', (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final core = _CapsuleCore()..pending.add(_capsuleApproval());
    final repo = await CoreRepository.open(core);
    addTearDown(repo.dispose);
    await tester.pumpWidget(
      CetScope(
        repo: repo,
        settings: AppSettings(),
        child: MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () =>
                    showCapsuleDialog(context, approvalId: 'approval-cap'),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('capsule-name')), findsNothing);
    expect(find.textContaining('自动销毁'), findsWidgets);
    await tester.tap(find.byKey(const ValueKey('capsule-reject')));
    await tester.pumpAndSettle();
    expect(core.commands.single['type'], 'reject');
    expect(core.pending, isEmpty);
  });

  test('通用“批准”不能用来批准分享舱，否则短码会丢', () async {
    final core = _CapsuleCore()..pending.add(_capsuleApproval());
    final repo = await CoreRepository.open(core);
    addTearDown(repo.dispose);
    final result = await repo.approve('approval-cap');
    expect(result, capsuleApprovalNotice);
    expect(
      core.commands,
      isEmpty,
      reason: 'the core was never asked to approve',
    );
    expect(isCapsuleApproval(_capsuleApproval()), isTrue);
    expect(isSecretDeliveryApproval(_capsuleApproval()), isTrue);
  });

  test('Pod 的到期时间随快照解码，没有时为空', () {
    final base = {
      'id': 'host-a/gift',
      'node_id': 'host-a',
      'name': 'gift',
      'tier': 't1',
      'state': 'ready',
      'used_gb': 0.0,
      'quota_gb': 1.0,
      'cpu_cores': 1,
      'mem_quota_gb': 0.06,
      'net': 'none',
    };
    expect(decodePod(base).expiresAt, isNull);
    final at = DateTime.utc(2026, 11, 1, 12).millisecondsSinceEpoch;
    expect(
      decodePod({...base, 'expires_at_ms': at}).expiresAt,
      DateTime.utc(2026, 11, 1, 12),
    );
  });
}
