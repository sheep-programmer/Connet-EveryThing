import 'dart:convert';
import 'dart:io';

import 'package:cet_app/core/live_operations.dart';
import 'package:cet_app/core/pair_join.dart';
import 'package:cet_app/core/pair_qr.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/features/pairing/join_with_code_dialog.dart';
import 'package:cet_app/features/pairing/pair_qr_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

const _channel = MethodChannel('dev.cet.cet_app/mesh_client');
const _host = MethodChannel('dev.cet.cet_app/host');

class _Joiner implements ConnectionJoiner {
  _Joiner(this.canJoinConnections);
  @override
  final bool canJoinConnections;
  final loaded = <String>[];
  @override
  Future<void> joinConnections(String configFile, {String? label}) async {
    loaded.add(configFile);
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  final calls = <MethodCall>[];
  late PairJoinService service;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cet-pair-ui-');
    calls.clear();
    service = PairJoinService(
      android: true,
      run: (_, _) => throw StateError('Android must not execute a CLI'),
    );
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_host, (
      call,
    ) async {
      expect(call.method, 'applicationFilesDirectory');
      return root.path;
    });
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (
      call,
    ) async {
      calls.add(call);
      return jsonEncode(
        call.method == 'generateKey'
            ? {'ok': true, 'public_key': 'ab' * 32}
            : {
                'ok': true,
                'connections_file': '${root.path}/paired/connections.json',
              },
      );
    });
  });
  tearDown(() async {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_host, null);
    await root.delete(recursive: true);
  });

  test('Android generates identity and redeems code through native channel without CLI', () async {
    final generated = await service.generateKey(executable: '', keyFile: '');
    expect(generated.ok, isTrue);
    expect(generated.publicKey, 'ab' * 32);
    final paired = await service.join(
      executable: '',
      keyFile: '',
      outputDir: '',
      peerFile: '',
      peerJson: '{"id":"owner-public-key"}',
      code: 'abcd-efgh',
      relayUrl: ' https://relay.test ',
    );
    expect(paired.ok, isTrue);
    expect(paired.connectionsPath, '${root.path}/paired/connections.json');
    expect(calls.map((c) => c.method), ['generateKey', 'pairCode']);
    expect((calls.last.arguments as Map)['code'], 'ABCDEFGH');
    expect(
      (calls.last.arguments as Map)['peer_json'],
      '{"id":"owner-public-key"}',
    );
    expect((calls.last.arguments as Map)['relay'], 'https://relay.test');
    expect((calls.last.arguments as Map).containsKey('executable'), isFalse);
  });

  test('bad short code never reaches native pairing', () async {
    final paired = await service.join(
      executable: '',
      keyFile: '',
      outputDir: '',
      peerFile: '',
      peerJson: '{}',
      code: 'bad',
    );
    expect(paired.ok, isFalse);
    expect(calls, isEmpty);
  });

  test(
    'acceptance can keep existing file-based service arguments under filesDir',
    () async {
      final key = '${root.path}/mac-acceptance/client.key';
      final peer = '${root.path}/mac-acceptance/host-address.json';
      final output = '${root.path}/mac-acceptance/paired';
      expect(
        (await service.generateKey(executable: '', keyFile: key)).ok,
        isTrue,
      );
      expect(
        (await service.join(
          executable: '',
          code: 'ABCD-EFGH',
          peerFile: peer,
          keyFile: key,
          outputDir: output,
          relayUrl: '',
        )).ok,
        isTrue,
      );
      expect(calls.first.arguments, {'key_file': key});
      expect(calls.last.arguments, {
        'code': 'ABCDEFGH',
        'key_file': key,
        'peer_file': peer,
        'output_dir': output,
        'lan': false,
      });
    },
  );

  test(
    'native errors never reflect credentials or fall back to a process',
    () async {
      binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (
        _,
      ) async {
        throw PlatformException(
          code: 'unavailable',
          message: '/secret/key-and-token',
        );
      });
      final result = await service.generateKey(executable: '', keyFile: '');
      expect(result.ok, isFalse);
      expect(result.message, isNot(contains('/secret')));
    },
  );

  Future<void> open(
    WidgetTester tester, {
    _Joiner? joiner,
    bool scanFirst = false,
  }) async {
    tester.view.physicalSize = const Size(1100, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: JoinWithCodeDialog(
            service: service,
            joiner: joiner,
            scanFirst: scanFirst,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'Android scans a bound Mac invitation and confirms once before loading',
    (tester) async {
      final joiner = _Joiner(true);
      await open(tester, joiner: joiner, scanFirst: true);
      final identity = tester
          .widget<PairQrImage>(find.byType(PairQrImage))
          .data;
      final peer = readIdentityQr(identity);
      expect(peer, 'ab' * 32);
      final host = 'cd' * 32;
      final address = jsonEncode({
        'id': host,
        'addrs': [
          {'Ip': '192.168.1.10:4500'},
        ],
      });
      final raw = PairQrInvite.encode(
        code: 'ABCD-EFGH',
        recipient: peer,
        expiresAtMs: DateTime.now()
            .add(const Duration(minutes: 1))
            .millisecondsSinceEpoch,
        addressJson: address,
        hostId: host,
      );
      await tester.tap(find.byKey(const ValueKey('join-scan-invite')));
      await tester.pumpAndSettle();
      final detect = tester
          .widget<MobileScanner>(find.byType(MobileScanner))
          .onDetect!;
      final capture = BarcodeCapture(
        barcodes: [Barcode(rawValue: raw, format: BarcodeFormat.qrCode)],
      );
      detect(capture);
      detect(capture);
      await tester.pumpAndSettle();
      expect(find.text(host), findsOneWidget);
      expect(calls.map((call) => call.method), ['generateKey']);
      await tester.tap(find.byKey(const ValueKey('join-submit')));
      await tester.pumpAndSettle();
      expect(calls.map((call) => call.method), ['generateKey', 'pairCode']);
      expect((calls.last.arguments as Map)['peer_json'], address);
      expect(joiner.loaded, ['${root.path}/paired/connections.json']);
    },
  );

  Future<void> pair(WidgetTester tester) async {
    await tester.enterText(
      find.byKey(const ValueKey('join-peer')),
      '{"id":"owner-public-key"}',
    );
    await tester.enterText(
      find.byKey(const ValueKey('join-code')),
      'abcd-efgh',
    );
    await tester.ensureVisible(find.byKey(const ValueKey('join-submit')));
    await tester.tap(find.byKey(const ValueKey('join-submit')));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'Android form uses private defaults and pasted address JSON without CLI paths',
    (tester) async {
      await open(tester);
      expect(find.byKey(const ValueKey('join-cli')), findsNothing);
      expect(find.textContaining('EndpointAddr JSON'), findsOneWidget);
      expect(find.textContaining('cet/client/identity.key'), findsOneWidget);
      await tester.ensureVisible(find.byKey(const ValueKey('join-keygen')));
      await tester.tap(find.byKey(const ValueKey('join-keygen')));
      await tester.pumpAndSettle();
      expect(calls.single.method, 'generateKey');
      expect(find.text('ab' * 32), findsOneWidget);
    },
  );

  testWidgets(
    'local core saves configuration and explains actual restart loading limitation',
    (tester) async {
      await open(tester, joiner: _Joiner(false));
      await pair(tester);
      expect(find.textContaining('配对成功'), findsOneWidget);
      expect(find.byKey(const ValueKey('join-load')), findsNothing);
      expect(find.textContaining('仅重启当前应用不会'), findsOneWidget);
      expect(find.textContaining('CET_CORE=mesh'), findsOneWidget);
      expect(find.textContaining('flutter run'), findsNothing);
      expect(
        find.textContaining('${root.path}/paired/connections.json'),
        findsWidgets,
      );
    },
  );

  testWidgets(
    'remote-capable core loads saved Android configuration without redeeming again',
    (tester) async {
      final joiner = _Joiner(true);
      await open(tester, joiner: joiner);
      await pair(tester);
      expect(find.textContaining('CET_CORE=mesh'), findsNothing);
      await tester.ensureVisible(find.byKey(const ValueKey('join-load')));
      await tester.tap(find.byKey(const ValueKey('join-load')));
      await tester.pumpAndSettle();
      expect(joiner.loaded, ['${root.path}/paired/connections.json']);
      expect(calls.where((c) => c.method == 'pairCode'), hasLength(1));
      expect(find.byKey(const ValueKey('join-loaded')), findsOneWidget);
    },
  );
}
