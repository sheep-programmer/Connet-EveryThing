import 'dart:async';
import 'dart:convert';

import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/core_repository.dart';
import 'package:cet_app/core/protocol.dart';
import 'package:cet_app/core/pair_qr.dart';
import 'package:cet_app/data/models.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/features/pairing/join_with_code_dialog.dart';
import 'package:cet_app/features/pairing/pair_invite_dialog.dart';
import 'package:cet_app/features/pairing/pair_qr_view.dart';
import 'package:cet_app/platform/platform_host.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

final _friend = 'cd' * 32;
const _code = 'WX4P-7RTC';
const _secret = 'invite-secret-never-rendered';

ApprovalRequest _inviteApproval() => ApprovalRequest(
  id: 'approval-pair',
  risk: Risk.l4,
  who: 'owner',
  fromNode: 'host-a',
  targetNode: 'host-a',
  action: 'create_pair_invite',
  target: 'new-device',
  reason: '需要本机所有者确认',
  impact: '向公钥 cdcdcdcdcdcd… 的设备签发一次性邀请，兑换后授予观察者权限，授权 1 小时。',
  expiresAt: DateTime.now().add(const Duration(minutes: 5)),
  tool: 'create_pair_invite',
);

class _PairCore implements JsonCore {
  final commands = <Map<String, Object?>>[];
  final pending = <ApprovalRequest>[];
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
      case 'create_pair_invite':
        pending.add(_inviteApproval());
        controller.add(SnapshotEvent(await snapshot()));
        return const CmdResult(
          ok: true,
          data: {'status': 'pending_approval', 'approval_id': 'approval-pair'},
        );
      case 'approve':
        pending.clear();
        return CmdResult(
          ok: true,
          data: {
            'invitation': {
              'id': 'pair-123',
              'secret': _secret,
              'peer_id': _friend,
              'expires_at_ms': DateTime.now()
                  .add(const Duration(minutes: 5))
                  .millisecondsSinceEpoch,
              'pod_id': null,
            },
            'short_code': _code,
            'delivery': 'once',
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

Future<_PairCore> _open(
  WidgetTester tester, {
  String? nodeId,
  Size size = const Size(1000, 900),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final core = _PairCore();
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
                onPressed: () => showPairInviteDialog(context, nodeId: nodeId),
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
  testWidgets(
    'Mac starts its host, scans a phone identity and issues a QR only after approval',
    (tester) async {
      final mac = 'ab' * 32;
      final address = {
        'id': mac,
        'addrs': [
          {'Ip': '192.168.1.10:4500'},
        ],
      };
      var started = false;
      const channel = MethodChannel(platformHostChannelName);
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'start') started = true;
        return {
          'platform': 'macos',
          'state': started ? 'running' : 'stopped',
          'canStart': !started,
          'details': {'peerId': mac, 'address': jsonEncode(address)},
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final core = await _open(tester);
      await tester.tap(find.text('开启连接并扫描手机身份码'));
      await tester.pumpAndSettle();
      expect(started, isTrue);
      tester.widget<MobileScanner>(find.byType(MobileScanner)).onDetect!(
        BarcodeCapture(
          barcodes: [
            Barcode(
              rawValue: identityQr(_friend),
              format: BarcodeFormat.qrCode,
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(core.commands, isEmpty);
      await tester.tap(find.byKey(const ValueKey('pair-invite-create')));
      await tester.pumpAndSettle();
      expect(core.commands.single['peer_id'], _friend);
      expect(find.byType(PairQrImage), findsNothing);
      await tester.tap(find.byKey(const ValueKey('pair-invite-approve')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认'));
      await tester.pumpAndSettle();
      final raw = tester.widget<PairQrImage>(find.byType(PairQrImage)).data;
      expect(raw, isNot(contains(_secret)));
      expect(PairQrInvite.decode(raw, recipient: _friend).address, address);
    },
    variant: TargetPlatformVariant({TargetPlatform.macOS}),
  );

  testWidgets('手机上邀请表单和短码都排得下', (tester) async {
    final core = await _open(tester, size: const Size(390, 844));
    await tester.enterText(
      find.byKey(const ValueKey('pair-invite-peer')),
      _friend,
    );
    await tester.pump();
    // 两个有效期各四个芯片，加上三个输入框，是这条流程里最宽的一屏。
    for (final label in ['1 分钟', '10 分钟', '1 小时', '7 天']) {
      final rect = tester.getRect(find.text(label));
      expect(rect.left, greaterThanOrEqualTo(0), reason: label);
      expect(rect.right, lessThanOrEqualTo(390), reason: label);
    }
    await tester.tap(find.byKey(const ValueKey('pair-invite-create')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('pair-invite-approve')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    final code = tester.getRect(find.byKey(const ValueKey('pair-invite-code')));
    expect(code.right, lessThanOrEqualTo(390));
    expect(core.commands.map((c) => c['type']), [
      'create_pair_invite',
      'approve',
    ]);
  });

  testWidgets('签发、核对、批准后才显示一次性短码，且不渲染邀请密钥', (tester) async {
    final core = await _open(tester);
    await tester.enterText(
      find.byKey(const ValueKey('pair-invite-peer')),
      _friend,
    );
    await tester.enterText(
      find.byKey(const ValueKey('pair-invite-pod')),
      'host-a/ml',
    );
    await tester.tap(find.byKey(const ValueKey('pair-invite-expiry-600')));
    await tester.tap(find.byKey(const ValueKey('pair-invite-grant-86400')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('pair-invite-create')));
    await tester.pumpAndSettle();

    final sent = core.commands.single;
    expect(sent['type'], 'create_pair_invite');
    expect(sent['name'], 'new-device');
    expect(sent['peer_id'], _friend);
    expect(sent['pod_id'], 'host-a/ml');
    expect(sent['expires_s'], 600);
    expect(sent['grant_expires_s'], 86400);

    final impact = tester.widget<Text>(
      find.byKey(const ValueKey('pair-invite-impact')),
    );
    expect(impact.data, contains('观察者'));
    expect(find.byKey(const ValueKey('pair-invite-code')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('pair-invite-approve')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();

    expect(core.commands.map((c) => c['type']), [
      'create_pair_invite',
      'approve',
    ]);
    expect(core.commands.last['id'], 'approval-pair');
    expect(find.byKey(const ValueKey('pair-invite-code')), findsOneWidget);
    expect(find.text(_code), findsOneWidget);
    expect(find.textContaining('cet pair --code $_code'), findsOneWidget);
    // The invite secret is returned by the core but must never reach the UI.
    expect(find.textContaining(_secret), findsNothing);
  });

  testWidgets('不指定 Pod 时请求里没有 pod_id', (tester) async {
    final core = await _open(tester);
    await tester.enterText(
      find.byKey(const ValueKey('pair-invite-peer')),
      _friend,
    );
    await tester.tap(find.byKey(const ValueKey('pair-invite-create')));
    await tester.pumpAndSettle();
    expect(core.commands.single.containsKey('pod_id'), isFalse);
  });

  testWidgets('取消本机确认就不会批准，也不会拿到短码', (tester) async {
    final core = await _open(tester);
    await tester.enterText(
      find.byKey(const ValueKey('pair-invite-peer')),
      _friend,
    );
    await tester.tap(find.byKey(const ValueKey('pair-invite-create')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('pair-invite-approve')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(core.commands.map((c) => c['type']), ['create_pair_invite']);
    expect(find.byKey(const ValueKey('pair-invite-code')), findsNothing);
  });

  testWidgets('邀请表单可以直接转到短码加入向导', (tester) async {
    await _open(tester);
    await tester.tap(find.byKey(const ValueKey('pair-invite-join')));
    await tester.pumpAndSettle();
    expect(find.byType(JoinWithCodeDialog), findsOneWidget);
    expect(find.byType(PairInviteDialog), findsNothing);
  });

  testWidgets('非法公钥和名称在发请求之前就被拦下', (tester) async {
    final core = await _open(tester);
    for (final bad in ['', 'not-a-key', 'CD' * 32, '${'cd' * 31}c']) {
      await tester.enterText(
        find.byKey(const ValueKey('pair-invite-peer')),
        bad,
      );
      await tester.tap(find.byKey(const ValueKey('pair-invite-create')));
      await tester.pump();
      expect(
        find.byKey(const ValueKey('pair-invite-error')),
        findsOneWidget,
        reason: bad,
      );
    }
    await tester.enterText(
      find.byKey(const ValueKey('pair-invite-peer')),
      _friend,
    );
    await tester.enterText(
      find.byKey(const ValueKey('pair-invite-name')),
      'has space',
    );
    await tester.tap(find.byKey(const ValueKey('pair-invite-create')));
    await tester.pump();
    expect(find.byKey(const ValueKey('pair-invite-error')), findsOneWidget);
    expect(core.commands, isEmpty, reason: 'nothing reaches the core');
  });
}
