import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cet_app/core/remote_core.dart';
import 'package:cet_app/core/rpc_transport.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const channel = MethodChannel('dev.cet.cet_app/mesh_client');

Map<String, Object?> workspace() => {
  'node_id': 'remote-node',
  'access': {'role': 'owner'},
  'core': {
    'mode': 'local',
    'backend': 'rust',
    'protocol_version': 1,
    'abi_version': 1,
    'capabilities': <String, Object?>{},
  },
  'snapshot': {
    'protocol_version': 1,
    'sharing_enabled': true,
    'nodes': [
      {'id': 'remote-node', 'pods': <Object>[]},
    ],
    'jobs': <Object>[],
    'approvals': <Object>[],
    'events': <Object>[],
  },
};

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  final calls = <MethodCall>[];

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    root = await Directory.systemTemp.createTemp('cet-mobile-client-');
    calls.clear();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call);
      if (call.method == 'open') return 7;
      if (call.method == 'close') return null;
      final request = jsonDecode((call.arguments as Map)['request'] as String);
      return jsonEncode({'id': request['id'], 'ok': true, 'data': workspace()});
    });
  });
  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    await root.delete(recursive: true);
  });

  Future<String> config({Map<String, Object?> extra = const {}}) async {
    final file = File('${root.path}/connections.json');
    await file.writeAsString(
      jsonEncode({
        'version': 1,
        'connections': [
          {
            'transport': 'quic',
            'peer_file': 'peer.json',
            'mesh_key': 'mesh.key',
            'token_file': 'owner.token',
            'node_id': 'remote-node',
            ...extra,
          },
        ],
      }),
    );
    return file.path;
  }

  test('Android QUIC opens in process without an executable', () async {
    final core = await openRemoteCore(
      platform: TargetPlatform.android,
      configFile: await config(
        extra: {'lan': true, 'relay': 'https://relay.test'},
      ),
    ) as RemoteMeshCore;
    addTearDown(core.dispose);
    expect(core.connections.single.online, isTrue);
    expect((await core.snapshot()).nodes.single.isSelf, isFalse);
    expect(calls.first.method, 'open');
    expect(calls.first.arguments, {
      'peer_file': '${root.path}/peer.json',
      'mesh_key': '${root.path}/mesh.key',
      'token_file': '${root.path}/owner.token',
      'lan': true,
      'relay': 'https://relay.test',
    });
    await core.dispose();
    await core.dispose();
    expect(calls.where((c) => c.method == 'close'), hasLength(1));
  });

  test('iOS opens QUIC in process and releases its handle', () async {
    final core = await openRemoteCore(
      configFile: await config(),
      platform: TargetPlatform.iOS,
    ) as RemoteMeshCore;
    addTearDown(core.dispose);
    expect(core.connections.single.online, isTrue);
    expect(calls.first.method, 'open');
    expect(calls.first.arguments, isNot(contains('executable')));
    await core.dispose();
    expect(calls.where((c) => c.method == 'close'), hasLength(1));
  });

  test(
    'concurrent calls share one open and match out of order responses',
    () async {
      final requests = <String, Completer<String>>{};
      var opens = 0;
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'open') {
          opens++;
          return 7;
        }
        if (call.method == 'close') return null;
        final request = jsonDecode(
          (call.arguments as Map)['request'] as String,
        );
        expect(request['op'], 'query');
        expect(request['id'], isNot('supplied-id'));
        final pending = Completer<String>();
        requests[request['id'] as String] = pending;
        return pending.future;
      });
      final transport = MobileRpcTransport(const {});
      addTearDown(transport.close);
      final first = transport.call({'op': 'query', 'id': 'supplied-id'});
      final second = transport.call({'op': 'query'});
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(opens, 1);
      expect(requests.keys.toSet(), hasLength(2));
      final ids = requests.keys.toList();
      requests[ids[1]]!.complete(
        jsonEncode({'id': ids[1], 'ok': true, 'data': 2}),
      );
      requests[ids[0]]!.complete(
        jsonEncode({'id': ids[0], 'ok': true, 'data': 1}),
      );
      expect((await first).data, 1);
      expect((await second).data, 2);
    },
  );

  for (final mode in ['wrong-id', 'invalid-json', 'oversized', 'failure']) {
    test('rejects $mode response and never replays a write', () async {
      var writes = 0;
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'open') return 7;
        if (call.method == 'close') return null;
        writes++;
        final request = jsonDecode(
          (call.arguments as Map)['request'] as String,
        );
        expect(request['op'], 'command');
        return switch (mode) {
          'wrong-id' => jsonEncode({'id': 'wrong', 'ok': true}),
          'invalid-json' => '{broken',
          'oversized' => '中' * (maxRpcFrame ~/ 3 + 1),
          _ => throw PlatformException(
            code: 'failed',
            message: 'secret-credential',
          ),
        };
      });
      final transport = MobileRpcTransport(const {});
      addTearDown(transport.close);
      final result = await transport.call({
        'op': 'command',
        'command': {'type': 'recall_all'},
      });
      expect(result.ok, isFalse);
      expect(result.errorMessage, isNot(contains('secret-credential')));
      expect(writes, 1);
    });
  }

  test('bounds UTF8 requests before opening native client', () async {
    final transport = MobileRpcTransport(const {});
    addTearDown(transport.close);
    expect(
      (await transport.call({'op': 'query', 'data': '中' * (maxRpcFrame ~/ 3)}))
          .errorCode,
      'too_large',
    );
    expect(calls, isEmpty);
  });

  test('close cancels pending calls and is idempotent', () async {
    final pending = Completer<String>();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call);
      if (call.method == 'open') return 7;
      if (call.method == 'close') return null;
      return pending.future;
    });
    final transport = MobileRpcTransport(const {});
    final request = transport.call({'op': 'command'});
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await transport.close();
    expect((await request).errorCode, 'closed');
    await transport.close();
    expect((await transport.call({'op': 'query'})).errorCode, 'closed');
    expect(calls.where((c) => c.method == 'close'), hasLength(1));
    pending.complete('{"ok":true}');
  });

  test(
    'close during open releases late native handle without calling',
    () async {
      final opening = Completer<int>();
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        calls.add(call);
        if (call.method == 'open') return opening.future;
        return null;
      });
      final transport = MobileRpcTransport(const {});
      final request = transport.call({'op': 'query'});
      await Future<void>.delayed(Duration.zero);
      final closing = transport.close();
      expect((await request).errorCode, 'closed');
      opening.complete(7);
      await closing;
      expect(calls.map((c) => c.method), ['open', 'close']);
    },
  );

  test('concurrency includes calls waiting for open', () async {
    final opening = Completer<int>();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method == 'open') return opening.future;
      return null;
    });
    final transport = MobileRpcTransport(const {});
    final pending = List.generate(16, (_) => transport.call({'op': 'query'}));
    expect((await transport.call({'op': 'query'})).errorCode, 'busy');
    final closing = transport.close();
    opening.complete(7);
    await closing;
    expect(
      (await Future.wait(pending)).every((r) => r.errorCode == 'closed'),
      isTrue,
    );
  });

  test('timeout closes native client and cancels other requests', () async {
    final pending = Completer<String>();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call);
      if (call.method == 'open') return 7;
      if (call.method == 'close') return null;
      return pending.future;
    });
    final transport = MobileRpcTransport(
      const {},
      deadline: const Duration(milliseconds: 25),
    );
    final result = await transport.call({'op': 'command'});
    expect(result.errorCode, 'transport');
    await transport.close();
    expect(calls.where((c) => c.method == 'call'), hasLength(1));
    expect(calls.where((c) => c.method == 'close'), hasLength(1));
    pending.complete('{}');
  });

  test(
    'I6 timeout retires old handle and retry reads without replaying write',
    () async {
      final oldResponses = <Completer<String>>[];
      var opened = 0;
      var writes = 0;
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        calls.add(call);
        if (call.method == 'open') return ++opened;
        if (call.method == 'close') return null;
        final args = call.arguments as Map;
        final request = jsonDecode(args['request'] as String) as Map;
        if (request['op'] == 'command') writes++;
        if (args['handle'] == 1) {
          final response = Completer<String>();
          oldResponses.add(response);
          return response.future;
        }
        return jsonEncode({
          'id': request['id'],
          'ok': true,
          'data': 'fresh handle',
        });
      });
      final transport = MobileRpcTransport(
        const {},
        deadline: const Duration(milliseconds: 40),
      );
      addTearDown(transport.close);
      final write = transport.call({
        'op': 'command',
        'command': {'type': 'recall_all'},
      });
      final oldRead = transport.call({
        'op': 'query',
        'query': {'type': 'info'},
      });
      expect((await write).errorCode, 'transport');
      expect((await oldRead).ok, isFalse);
      final read = await transport.call({
        'op': 'query',
        'query': {'type': 'info'},
      });
      expect(read.ok, isTrue);
      expect(read.data, 'fresh handle');
      expect(opened, 2);
      expect(
        writes,
        1,
        reason: 'a retry query must never resend the failed write',
      );
      for (final response in oldResponses) {
        response.complete('{"id":"late","ok":true}');
      }
      await transport.close();
      expect(
        calls
            .where((c) => c.method == 'close')
            .map((c) => (c.arguments as Map)['handle']),
        unorderedEquals([1, 2]),
      );
    },
  );

  test('I6 timed out open cannot replace or close a newer session', () async {
    final lateOpen = Completer<int>();
    var opened = 0;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call);
      if (call.method == 'open') return ++opened == 1 ? lateOpen.future : 22;
      if (call.method == 'close') return null;
      final request =
          jsonDecode((call.arguments as Map)['request'] as String) as Map;
      return jsonEncode({
        'id': request['id'],
        'ok': true,
        'data': (call.arguments as Map)['handle'],
      });
    });
    final transport = MobileRpcTransport(
      const {},
      deadline: const Duration(milliseconds: 30),
    );
    addTearDown(() async {
      if (!lateOpen.isCompleted) lateOpen.complete(11);
      await transport.close();
    });
    expect((await transport.call({'op': 'query'})).ok, isFalse);
    final next = await transport.call({'op': 'query'});
    expect(next.ok, isTrue);
    expect(next.data, 22);
    lateOpen.complete(11);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect((await transport.call({'op': 'query'})).data, 22);
    expect(opened, 2);
    await transport.close();
    expect(
      calls
          .where((c) => c.method == 'close')
          .map((c) => (c.arguments as Map)['handle']),
      unorderedEquals([11, 22]),
    );
    expect((await transport.call({'op': 'query'})).errorCode, 'closed');
    expect(opened, 2, reason: 'explicit disposal must remain permanent');
  });
}
