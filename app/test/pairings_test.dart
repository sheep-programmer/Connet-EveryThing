import 'dart:async';

import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/core_repository.dart';
import 'package:cet_app/core/pairing.dart';
import 'package:cet_app/core/protocol.dart';
import 'package:cet_app/data/models.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/design/widgets/approval_card.dart';
import 'package:cet_app/design/widgets/term.dart';
import 'package:cet_app/features/pairing/pair_invite_dialog.dart';
import 'package:cet_app/features/pairing/pairings_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _secret = 'bearer-secret-must-never-appear';

Map<String, Object?> _entry({
  String id = 'pair-phone',
  bool revoked = false,
  bool active = true,
  bool redeemed = true,
  bool expired = false,
  String? pod = 'host-a/pod-1',
}) => {
  'id': id,
  'name': 'phone $id',
  'peer_id': List.filled(64, 'a').join(),
  'pod_id': pod,
  'expires_at_ms': DateTime.now()
      .add(Duration(hours: expired ? -1 : 1))
      .millisecondsSinceEpoch,
  'revoked': revoked,
  'active': active,
  'grant_id': redeemed ? 'grant-$id' : null,
  'grant_expires_at_ms': redeemed
      ? DateTime.now()
            .add(Duration(hours: expired ? -1 : 2))
            .millisecondsSinceEpoch
      : null,
  // Extra fields must never enter the metadata view or history.
  'secret': _secret,
  'token': _secret,
};

ApprovalRequest _approval(String tool) => ApprovalRequest(
  id: 'approval-1',
  risk: Risk.l3,
  who: 'owner',
  fromNode: 'host-a',
  targetNode: 'host-a',
  action: tool,
  target: 'local',
  reason: '需要本机所有者确认',
  impact: '执行绑定参数',
  expiresAt: DateTime.now().add(const Duration(minutes: 5)),
  tool: tool,
);

class _PairingCore implements JsonCore {
  String role = 'owner';
  final commands = <Map<String, Object?>>[];
  final queries = <Map<String, Object?>>[];
  List<Map<String, Object?>> entries = [_entry()];
  List<ApprovalRequest> pending = [];
  CmdResult? queryFailure, commandFailure;
  Object? queryException, commandException;
  Completer<CmdResult>? deferredQuery;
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
  CoreAccess accessFor(String nodeId) => CoreAccess(role);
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
    approvals: pending,
    events: [],
    endpoints: [],
  );
  @override
  Future<CmdResult> query(Map<String, Object?> query) async {
    // 启动时仓库会预取历史曲线；配对测试不关心它，也不让它占用
    // deferredQuery——那是用来延迟配对查询本身的。
    if (query['type'] == 'metrics') {
      return const CmdResult(ok: true, data: []);
    }
    queries.add(Map.of(query));
    if (queryException != null) throw queryException!;
    if (deferredQuery case final deferred?) return deferred.future;
    return queryFailure ?? CmdResult(ok: true, data: {'invitations': entries});
  }

  @override
  Future<CmdResult> dispatch(Command command) => dispatchJson(command.toJson());
  @override
  Future<CmdResult> dispatchJson(Map<String, Object?> command) async {
    commands.add(Map.of(command));
    if (commandException != null) throw commandException!;
    if (commandFailure case final failure?) return failure;
    if (command['type'] == 'revoke_pair_invite') {
      entries = [
        for (final entry in entries)
          if (entry['id'] == command['id'])
            {...entry, 'revoked': true, 'active': false}
          else
            entry,
      ];
    }
    return CmdResult.success;
  }

  @override
  void pump() {}
  @override
  Future<void> dispose() => controller.close();
}

Finder _action(String label) => find.byWidgetPredicate(
  (widget) => widget is TermAction && widget.label == label,
);

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<CoreRepository> _repo(_PairingCore core) async {
  final repo = await CoreRepository.open(core);
  addTearDown(repo.dispose);
  return repo;
}

Future<void> _panel(
  WidgetTester tester,
  CoreRepository repo, {
  String node = 'host-a',
  bool online = true,
}) => tester.pumpWidget(
  MaterialApp(
    theme: buildTheme(Brightness.dark),
    home: Scaffold(
      body: SingleChildScrollView(
        child: PairingsPanel(nodeId: node, online: online, operations: repo),
      ),
    ),
  ),
);

void main() {
  for (final size in [const Size(360, 740), const Size(1440, 1000)]) {
    testWidgets('real node detail shows pairings in dark $size', (
      tester,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final core = _PairingCore();
      final repo = await _repo(core);
      await tester.pumpWidget(
        CetApp(
          repo: repo,
          initialPath: '/nodes/host-a',
          platformOverride: size.width < 600
              ? TargetPlatform.android
              : TargetPlatform.macOS,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(PairingsPanel), findsOneWidget);
      expect(
        Theme.of(tester.element(find.byType(PairingsPanel))).brightness,
        Brightness.dark,
      );
      expect(find.text('租户 · Pod host-a/pod-1'), findsOneWidget);
      expect(find.text('有效'), findsOneWidget);
      expect(find.text('邀请到期'), findsOneWidget);
      expect(find.text('授权到期'), findsOneWidget);
      expect(find.textContaining(_secret), findsNothing);
      expect(core.queries, [
        {'type': 'app_list', '_node_id': 'host-a'},
        {'type': 'pairings', '_node_id': 'host-a'},
        {'type': 'cluster_devices'},
      ]);
      await _tap(tester, _action('签发邀请'));
      expect(find.byType(PairInviteDialog), findsOneWidget);
      expect(find.byKey(const ValueKey('pair-invite-peer')), findsOneWidget);
      expect(find.text('示意二维码'), findsNothing);
      expect(core.commands, isEmpty, reason: '打开表单不应签发邀请');
      expect(tester.takeException(), isNull);
      await _tap(tester, find.text('取消'));
      await tester.pumpWidget(const SizedBox());
    });
  }

  for (final role in ['readonly', 'observer', 'tenant']) {
    testWidgets('$role never queries or exposes owner pairing controls', (
      tester,
    ) async {
      final core = _PairingCore()..role = role;
      final repo = await _repo(core);
      await tester.pumpWidget(CetApp(repo: repo, initialPath: '/nodes/host-a'));
      await tester.pumpAndSettle();
      expect(find.textContaining('仅节点所有者'), findsOneWidget);
      expect(_action('刷新配对'), findsNothing);
      expect(_action('签发邀请'), findsNothing);
      expect(_action('撤销配对'), findsNothing);
      expect(find.text('phone pair-phone'), findsNothing);
      expect(core.queries, isEmpty);
      expect(core.commands, isEmpty);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('metadata distinguishes pending, expired, active and revoked', (
    tester,
  ) async {
    final core = _PairingCore()
      ..entries = [
        _entry(id: 'pending', redeemed: false, active: false, pod: null),
        _entry(
          id: 'expired-invite',
          redeemed: false,
          active: false,
          expired: true,
        ),
        _entry(id: 'expired-grant', active: false, expired: true),
        _entry(id: 'inactive', active: false),
        _entry(id: 'revoked', revoked: true, active: false),
      ];
    await _panel(tester, await _repo(core));
    await tester.pumpAndSettle();
    for (final status in ['待配对', '邀请已过期', '授权已过期', '未激活', '已撤销']) {
      expect(find.text(status), findsOneWidget);
    }
    expect(find.text('观察者 · 只读'), findsOneWidget);
    expect(
      tester
          .widget<TermAction>(
            find.byKey(const ValueKey('revoke-pairing-revoked')),
          )
          .onTap,
      isNull,
    );
    expect(find.textContaining(_secret), findsNothing);
  });

  testWidgets('revoke confirms, cancels, targets selected node and refreshes', (
    tester,
  ) async {
    final core = _PairingCore();
    await _panel(tester, await _repo(core), node: 'host-b');
    await tester.pumpAndSettle();
    await _tap(tester, _action('撤销配对'));
    expect(find.textContaining('节点：host-b'), findsOneWidget);
    expect(core.commands, isEmpty);
    await _tap(tester, find.text('取消'));
    expect(core.commands, isEmpty);
    await _tap(tester, _action('撤销配对'));
    await _tap(tester, find.byKey(const ValueKey('confirm-revoke-pairing')));
    expect(core.commands, [
      {'type': 'revoke_pair_invite', '_node_id': 'host-b', 'id': 'pair-phone'},
    ]);
    expect(core.queries, hasLength(2));
    expect(find.text('已撤销'), findsOneWidget);
    expect(tester.widget<TermAction>(_action('撤销配对')).onTap, isNull);
  });

  testWidgets(
    'query errors and malformed responses recover with explicit refresh',
    (tester) async {
      final core = _PairingCore()
        ..queryFailure = CmdResult.error('forbidden', 'denied');
      await _panel(tester, await _repo(core));
      await tester.pumpAndSettle();
      expect(find.textContaining('无权管理'), findsOneWidget);
      expect(_action('撤销配对'), findsNothing);
      core.queryFailure = const CmdResult(
        ok: true,
        data: {'invitations': 'malformed'},
      );
      await _tap(tester, _action('刷新配对'));
      expect(find.textContaining('无法读取配对记录'), findsOneWidget);
      core.queryFailure = null;
      core.queryException = StateError(_secret);
      await _tap(tester, _action('刷新配对'));
      expect(find.textContaining(_secret), findsNothing);
      core.queryException = null;
      core.entries = [];
      await _tap(tester, _action('刷新配对'));
      expect(find.textContaining('暂无邀请'), findsOneWidget);
      expect(find.textContaining('无法读取配对记录'), findsNothing);
    },
  );

  testWidgets(
    'failed and uncertain revokes do not claim success or retry automatically',
    (tester) async {
      final core = _PairingCore()
        ..commandFailure = CmdResult.error('unavailable', '存储不可用');
      await _panel(tester, await _repo(core));
      await tester.pumpAndSettle();
      await _tap(tester, _action('撤销配对'));
      await _tap(tester, find.text('确认撤销'));
      expect(find.text('存储不可用'), findsOneWidget);
      expect(find.text('有效'), findsOneWidget);
      expect(core.commands, hasLength(1));
      core.commandFailure = null;
      core.commandException = StateError(_secret);
      await _tap(tester, _action('撤销配对'));
      await _tap(tester, find.text('确认撤销'));
      expect(find.textContaining('未能确认撤销结果'), findsOneWidget);
      expect(find.textContaining(_secret), findsNothing);
      expect(core.commands, hasLength(2));
      expect(core.queries, hasLength(1));
    },
  );

  testWidgets(
    'node switch ignores an old response and permission loss clears records',
    (tester) async {
      final oldQuery = Completer<CmdResult>();
      final core = _PairingCore()..deferredQuery = oldQuery;
      final repo = await _repo(core);
      await _panel(tester, repo);
      await tester.pump();
      core.deferredQuery = null;
      core.entries = [_entry(id: 'new-node')];
      await _panel(tester, repo, node: 'host-b');
      await tester.pumpAndSettle();
      oldQuery.complete(
        CmdResult(
          ok: true,
          data: {
            'invitations': [_entry(id: 'old-node')],
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('phone new-node'), findsOneWidget);
      expect(find.text('phone old-node'), findsNothing);
      core.role = 'readonly';
      await _panel(tester, repo, node: 'host-b');
      await tester.pumpAndSettle();
      expect(find.text('phone new-node'), findsNothing);
      expect(core.queries, hasLength(2));
      expect(_action('撤销配对'), findsNothing);
    },
  );

  testWidgets('losing owner access while confirming never dispatches revoke', (
    tester,
  ) async {
    final core = _PairingCore();
    await _panel(tester, await _repo(core));
    await tester.pumpAndSettle();
    await _tap(tester, _action('撤销配对'));
    core.role = 'readonly';
    await _tap(tester, find.text('确认撤销'));
    expect(core.commands, isEmpty);
    expect(_action('撤销配对'), findsNothing);
  });

  testWidgets('offline nodes do not query pairings', (tester) async {
    final core = _PairingCore();
    await _panel(tester, await _repo(core), online: false);
    await tester.pumpAndSettle();
    expect(find.textContaining('节点离线'), findsOneWidget);
    expect(core.queries, isEmpty);
  });

  testWidgets(
    'invitation approvals open the dedicated dialog without consuming delivery',
    (tester) async {
      final request = _approval('create_pair_invite');
      final core = _PairingCore()..pending = [request];
      final repo = await _repo(core);
      var approved = false;
      await tester.pumpWidget(
        CetScope(
          repo: repo,
          settings: AppSettings(),
          child: MaterialApp(
            theme: buildTheme(Brightness.dark),
            home: Scaffold(
              body: SingleChildScrollView(
                child: ApprovalCard(
                  request: request,
                  onApprove: () => approved = true,
                  onReject: () {},
                ),
              ),
            ),
          ),
        ),
      );
      expect(_action('批准 · 生物识别'), findsNothing);
      await _tap(tester, _action('批准并显示邀请短码'));
      expect(find.byType(PairInviteDialog), findsOneWidget);
      expect(find.byKey(const ValueKey('pair-invite-impact')), findsOneWidget);
      expect(approved, isFalse);
      expect(core.commands, isEmpty, reason: '打开对话框不应批准或消费邀请');
      expect(await repo.approve(request.id), pairInviteApprovalNotice);
      expect(core.commands, isEmpty);
      await tester.pumpWidget(const SizedBox());
    },
  );

  test('ordinary approvals continue to dispatch', () async {
    final core = _PairingCore()..pending = [_approval('create_pod')];
    final repo = await _repo(core);
    expect(await repo.approve('approval-1'), isNull);
    expect(core.commands, [
      {'type': 'approve', 'id': 'approval-1'},
    ]);
  });
}
