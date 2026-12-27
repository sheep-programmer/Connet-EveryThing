import 'dart:convert';
import 'dart:io';

import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/core/core_open_ffi.dart';
import 'package:cet_app/core/core_repository.dart';
import 'package:cet_app/design/tokens.dart';
import 'package:cet_app/design/widgets/term.dart';
import 'package:cet_app/features/pairing/pairings_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ffi_core_test.dart' show findLibrary;
import 'helpers/native_io.dart';

void main() {
  final library = findLibrary();

  testWidgets(
    'FFI owner sees real invitation scope and expiry, confirms revoke in node details',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final temp = Directory.systemTemp.createTempSync('cet-pairings-ui-');
      FfiCore? openedCore;
      CoreRepository? openedRepo;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await runNativeIo(tester, () async {
          openedRepo?.dispose();
          await openedCore?.dispose();
          temp.deleteSync(recursive: true);
        }, reason: 'disposing the real pairing fixture');
      });

      late FfiCore core;
      late CoreRepository repo;
      late String nodeId, podId, invitationId, secret;
      late int expiresAtMs;
      const peerId =
          'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a';
      const deviceName = 'FFI paired device';
      const invitationTtl = Duration(minutes: 5);

      await tester.runAsync(() async {
        core = await openRustCore(
          libraryPath: library,
          mode: 'local',
          dataDir: temp.path,
          tickMs: 0,
        ) as FfiCore;
        openedCore = core;
        expect(core.info.isLive, isTrue);
        expect(core.info.isRust, isTrue);
        nodeId = (await core.snapshot()).nodes.single.id;
        expect(core.accessFor(nodeId).owner, isTrue);

        final podPending = await core.dispatchJson({
          'type': 'create_pod',
          'node_id': nodeId,
          'name': 'pairing-scope',
          'location': 'managed',
          'tier': 't1',
          'quota_gb': 1,
          'net': 'none',
        });
        expect(podPending.ok, isTrue, reason: podPending.errorMessage);
        final podCreated = await core.dispatchJson({
          'type': 'approve',
          'id': (podPending.data as Map)['approval_id'],
        });
        expect(podCreated.ok, isTrue, reason: podCreated.errorMessage);
        podId = (podCreated.data as Map)['pod_id'] as String;

        final pending = await core.dispatchJson({
          'type': 'create_pair_invite',
          'name': deviceName,
          'peer_id': peerId,
          'pod_id': podId,
          'expires_s': invitationTtl.inSeconds,
          'grant_expires_s': 3600,
        });
        expect(pending.ok, isTrue, reason: pending.errorMessage);
        expect((pending.data as Map)['status'], 'pending_approval');
        final approvalId = (pending.data as Map)['approval_id'] as String;
        final approval = (await core.snapshot()).approvals.single;
        expect(approval.id, approvalId);
        expect(approval.tool, 'create_pair_invite');
        final beforeApproval = await core.query({'type': 'pairings'});
        expect(beforeApproval.ok, isTrue, reason: beforeApproval.errorMessage);
        expect((beforeApproval.data as Map)['invitations'], isEmpty);

        // Exercise the same runtime command used by CLI approval. One-time
        // delivery stays in this fixture; the UI neither approves nor exports
        // credentials. CLI ticket/file delivery has its own integration tests.
        final before = DateTime.now().millisecondsSinceEpoch;
        final delivered = await core.dispatchJson({
          'type': 'approve',
          'id': approvalId,
        });
        final after = DateTime.now().millisecondsSinceEpoch;
        expect(delivered.ok, isTrue, reason: delivered.errorMessage);
        final data = delivered.data as Map;
        expect(data['delivery'], 'once');
        final offer = data['invitation'] as Map;
        invitationId = offer['id'] as String;
        secret = offer['secret'] as String;
        // Boolean assertions avoid printing a credential on assertion failure.
        expect(RegExp(r'^[0-9a-f]{64}$').hasMatch(secret), isTrue);
        expect(offer['peer_id'], peerId);
        expect(offer['pod_id'], podId);
        expiresAtMs = offer['expires_at_ms'] as int;
        expect(
          expiresAtMs,
          inInclusiveRange(
            before + invitationTtl.inMilliseconds,
            after + invitationTtl.inMilliseconds,
          ),
        );
        expect((await core.snapshot()).approvals, isEmpty);
        core.pump();
        repo = await CoreRepository.open(core);
        openedRepo = repo;
      });

      Future<Map> pairingRecord() async {
        final result = await runNativeIo(
          tester,
          () => core.query({'type': 'pairings'}),
          reason: 'reading the real pairing record',
        );
        expect(result.ok, isTrue, reason: result.errorMessage);
        expect(jsonEncode(result.data).contains(secret), isFalse);
        final records = (result.data as Map)['invitations'] as List;
        expect(records.length, 1);
        return records.single as Map;
      }

      final initial = await pairingRecord();
      expect(initial['id'], invitationId);
      expect(initial['pod_id'], podId);
      expect(initial['expires_at_ms'], expiresAtMs);
      expect(initial['revoked'], isFalse);
      expect(initial['active'], isFalse);
      expect(initial['grant_id'], isNull);

      await tester.pumpWidget(
        CetApp(
          repo: repo,
          initialPath: '/nodes/$nodeId',
          platformOverride: TargetPlatform.macOS,
        ),
      );
      await pumpNativeIoUntil(
        tester,
        () => find.text(deviceName).evaluate().isNotEmpty,
        reason: 'the scoped real pairing invitation',
      );
      final panel = find.byType(PairingsPanel);
      expect(panel, findsOneWidget);
      expect(tester.widget<PairingsPanel>(panel).nodeId, nodeId);
      expect(Theme.of(tester.element(panel)).brightness, Brightness.dark);
      expect(find.text(deviceName), findsOneWidget);
      expect(find.text(invitationId), findsOneWidget);
      expect(find.text(peerId), findsOneWidget);
      expect(find.text('租户 · Pod $podId'), findsOneWidget);
      expect(find.text('待配对'), findsOneWidget);
      expect(find.text('尚未兑换'), findsOneWidget);

      final expiry = DateTime.fromMillisecondsSinceEpoch(
        expiresAtMs,
        isUtc: true,
      );
      final expiryText =
          '${expiry.toIso8601String().split('.').first.replaceFirst('T', ' ')} UTC';
      final expiryRow = find.descendant(
        of: panel,
        matching: find.byWidgetPredicate(
          (widget) => widget is KvLine && widget.k == '邀请到期',
        ),
      );
      expect(tester.widget<KvLine>(expiryRow).v, expiryText);
      expect(find.text(expiryText), findsOneWidget);
      expect(
        find.textContaining(secret, findRichText: true).evaluate().isEmpty,
        isTrue,
      );
      expect(
        repo.events.any(
          (event) => '${event.title} ${event.subtitle}'.contains(secret),
        ),
        isFalse,
      );

      final revoke = find.byKey(ValueKey('revoke-pairing-$invitationId'));
      await tester.ensureVisible(revoke);
      await tester.tap(revoke);
      await pumpNativeIoUntil(
        tester,
        () => find.text('撤销设备配对？').evaluate().isNotEmpty,
        reason: 'the pairing revocation confirmation',
      );
      expect(find.text('撤销设备配对？'), findsOneWidget);
      expect(find.textContaining('邀请：$invitationId'), findsOneWidget);
      expect(
        (await pairingRecord())['revoked'],
        isFalse,
        reason: 'Opening confirmation must not revoke the invitation',
      );

      await tester.tap(find.byKey(const ValueKey('confirm-revoke-pairing')));
      await pumpNativeIoUntil(
        tester,
        () =>
            find.text('已撤销「$deviceName」的邀请及关联授权。').evaluate().isNotEmpty &&
            find.text('已撤销').evaluate().isNotEmpty &&
            revoke.evaluate().isNotEmpty &&
            tester.widget<TermAction>(revoke).onTap == null,
        reason: 'the real pairing revocation result',
      );
      final errorColor = tester.element(panel).cet.critical;
      final panelErrors = tester
          .widgetList<Text>(
            find.descendant(of: panel, matching: find.byType(Text)),
          )
          .where((widget) => widget.style?.color == errorColor)
          .map((widget) => (widget.data ?? '').replaceAll(secret, '[redacted]'))
          .join('\n');
      if (panelErrors.isNotEmpty) {
        printOnFailure('Pairing panel error: $panelErrors');
      }
      final revoked = await pairingRecord();
      expect(revoked['id'], invitationId);
      expect(revoked['revoked'], isTrue);
      expect(revoked['active'], isFalse);
      expect(revoked['pod_id'], podId);
      await runNativeIo(tester, () async {
        expect(
          (await core.snapshot()).approvals,
          isEmpty,
          reason: 'Revocation must take effect without a second approval',
        );
      }, reason: 'the approval snapshot after real pairing revocation');
      expect(find.text('已撤销'), findsOneWidget);
      expect(find.text('已撤销「$deviceName」的邀请及关联授权。'), findsOneWidget);
      expect(tester.widget<TermAction>(revoke).onTap, isNull);
      expect(
        find.textContaining(secret, findRichText: true).evaluate().isEmpty,
        isTrue,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: library == null,
  );
}
