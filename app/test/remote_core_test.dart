import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/core_repository.dart';
import 'package:cet_app/core/core_open.dart';
import 'package:cet_app/core/protocol.dart' show kProtocolVersion;
import 'package:cet_app/core/remote_core.dart';
import 'package:cet_app/core/rpc_transport.dart';
import 'package:cet_app/data/models.dart';

final _suffix = Platform.isWindows ? '.exe' : '';
final _cet = File('../target/debug/cet$_suffix').absolute.path;
final _cetd = File('../target/debug/cetd$_suffix').absolute.path;

Future<void> eventually(
  Future<bool> Function() predicate, {
  Duration timeout = const Duration(seconds: 8),
  String reason = 'state did not converge',
}) async {
  final elapsed = Stopwatch()..start();
  while (elapsed.elapsed < timeout) {
    if (await predicate()) return;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  fail(reason);
}

Future<Process> daemon(String root, {String? peer}) async {
  final process = await Process.start(_cetd, [
    '--data-dir',
    root,
    '--listen',
    '127.0.0.1:0',
    '--gateway-listen',
    '127.0.0.1:0',
    '--tick-ms',
    '250',
    if (peer != null) ...['--mesh', '--allow-peer', peer],
  ]);
  process.stdout.drain<void>();
  process.stderr.drain<void>();
  addTearDown(() async {
    process.kill();
    await process.exitCode;
  });
  await eventually(() async {
    try {
      final info =
          jsonDecode(await File('$root/daemon.json').readAsString()) as Map;
      return info['pid'] == process.pid &&
          (peer == null || File('$root/mesh-address.json').existsSync());
    } catch (_) {
      return false;
    }
  });
  return process;
}

Future<Map> approved(JsonCore core, Map<String, Object?> command) async {
  final pending = await core.dispatchJson(command);
  expect(pending.ok, isTrue, reason: pending.errorMessage);
  final result = await core.dispatchJson({
    'type': 'approve',
    'id': (pending.data as Map)['approval_id'],
  });
  expect(result.ok, isTrue, reason: result.errorMessage);
  return result.data as Map;
}

Future<String> createPod(JsonCore core, String node, String name) async =>
    (await approved(core, {
          'type': 'create_pod',
          'node_id': node,
          'name': name,
          'location': 'managed',
          'tier': 't1',
          'quota_gb': 1,
          'net': 'none',
        }))['pod_id']
        as String;

void main() {
  final binaries = File(_cet).existsSync() && File(_cetd).existsSync();

  test(
    'resume probes an offline peer once despite a concurrent resume',
    () async {
      final temp = await Directory.systemTemp.createTemp('cet-resume-');
      addTearDown(() => temp.delete(recursive: true));
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final sockets = <Socket>[];
      addTearDown(() {
        for (final socket in sockets) {
          socket.destroy();
        }
      });
      await File('${temp.path}/daemon.json').writeAsString(
        jsonEncode({'listen': '127.0.0.1:${server.port}', 'protocol': 1}),
      );
      await File('${temp.path}/owner.token').writeAsString('a' * 64);
      var online = true;
      var requests = 0;
      server.listen((socket) {
        sockets.add(socket);
        final buffer = BytesBuilder();
        var sent = false;
        socket.listen((chunk) {
          if (sent) return;
          buffer.add(chunk);
          final bytes = buffer.toBytes();
          if (bytes.length < 4 ||
              bytes.length < 4 + ByteData.sublistView(bytes).getUint32(0)) {
            return;
          }
          sent = true;
          requests++;
          final request = jsonDecode(utf8.decode(bytes.sublist(4))) as Map;
          expect(request['query'], {'type': 'workspace'});
          final reply = utf8.encode(
            jsonEncode({
              'id': request['id'],
              'ok': online,
              if (!online)
                'error': {'code': 'transport', 'message': 'link down'},
              if (online)
                'data': {
                  'node_id': 'host',
                  'core': {
                    'mode': 'local',
                    'protocol_version': kProtocolVersion,
                  },
                  'access': {'role': 'owner'},
                  'snapshot': {
                    'protocol_version': kProtocolVersion,
                    'sharing_enabled': true,
                    'nodes': [
                      {'id': 'host', 'online': true},
                    ],
                  },
                },
            }),
          );
          socket.add(
            (ByteData(4)..setUint32(0, reply.length)).buffer.asUint8List(),
          );
          socket.add(reply);
        });
      });

      final core = await openRemoteCore(
        dataDir: temp.path,
        pollMs: 60000,
      ) as RemoteMeshCore;
      addTearDown(core.dispose);
      online = false;
      expect(core.connections.single.latency, isNotNull);
      core.pump();
      await eventually(() async => !core.connections.single.online);
      final offline = core.connections.single;
      expect(offline.failures, greaterThan(0));
      expect(offline.nextRetry, isNotNull);
      online = true;
      core.pump();
      expect(requests, 2, reason: 'background polling still respects backoff');
      await Future.wait([core.refreshAfterResume(), core.refreshAfterResume()]);
      expect(core.connections.single.online, isTrue);
      expect(
        requests,
        3,
        reason: 'resume probes immediately and coalesces calls',
      );
    },
  );

  test('重启恢复配对记录，远端离线保留设备且本机照常启动', () async {
    final temp = await Directory.systemTemp.createTemp('cet-saved-client-');
    addTearDown(() => temp.delete(recursive: true));
    final remoteRoot = '${temp.path}/remote';
    var process = await daemon(remoteRoot);
    final catalog = '${temp.path}/local/ui-connections.json';
    final config = File('${temp.path}/connection.json');
    await config.writeAsString(
      jsonEncode({
        'version': 1,
        'connections': [
          {'transport': 'daemon', 'data_dir': 'remote', 'label': '保存的远端'},
        ],
      }),
    );
    Future<JsonCore> start() async => openLocalMeshCore(
      await openRustCore(
        mode: 'local',
        dataDir: '${temp.path}/local',
        tickMs: 0,
      ) as JsonCore,
      pollMs: 250,
      connectionRegistryPath: catalog,
    );
    final first = await start();
    await (first as ConnectionAdder).addConnections(config.path);
    expect((await first.snapshot()).nodes, hasLength(2));
    final savedNode = first.connections
        .singleWhere((c) => c.transport == 'daemon')
        .nodeId;
    await first.dispose();
    process.kill();
    await process.exitCode;
    final restarted = await start();
    addTearDown(restarted.dispose);
    final offline = await restarted.snapshot();
    expect(offline.nodes, hasLength(2));
    expect(offline.nodes.singleWhere((n) => n.id == savedNode).online, isFalse);
    expect(offline.nodes.singleWhere((n) => n.isSelf).online, isTrue);
    expect(
      restarted.connections.singleWhere((c) => c.nodeId == savedNode).label,
      '保存的远端',
    );
    expect(
      (await restarted.query({'type': 'audit', 'after': 0, 'limit': 5})).ok,
      isTrue,
    );
    process = await daemon(remoteRoot);
    expect(await (restarted as ConnectionRetrier).retryConnections(), isEmpty);
    expect((await restarted.snapshot()).nodes.every((n) => n.online), isTrue);
  }, skip: !binaries);

  test('本机核心可直接接入新连接，同时保留本机身份和本地操作', () async {
    final temp = await Directory.systemTemp.createTemp('cet-local-mesh-');
    addTearDown(() => temp.delete(recursive: true));
    final local = await openRustCore(
      mode: 'local',
      dataDir: '${temp.path}/local',
      tickMs: 0,
    );
    final core = await openLocalMeshCore(local as JsonCore, pollMs: 250);
    addTearDown(core.dispose);
    expect(core, isA<ConnectionAdder>());
    final before = await core.snapshot();
    expect(before.nodes.single.isSelf, isTrue);
    final self = before.nodes.single.id;
    await daemon('${temp.path}/remote');
    final config = File('${temp.path}/connections.json');
    await config.writeAsString(
      jsonEncode({
        'version': 1,
        'connections': [
          {'label': 'new node', 'transport': 'daemon', 'data_dir': 'remote'},
        ],
      }),
    );
    await (core as ConnectionAdder).addConnections(config.path);
    final snapshot = await core.snapshot();
    expect(snapshot.nodes, hasLength(2));
    final remote = core.connections.singleWhere((c) => c.transport == 'daemon');
    expect(remote.latency, isNotNull);
    expect(remote.nextRetry, isNull);
    expect(snapshot.nodes.where((n) => n.isSelf).single.id, self);
    expect((await core.query({'type': 'info', '_node_id': self})).ok, isTrue);
    expect(core.accessFor(self).owner, isTrue);
    expect(
      (await core.query({'type': 'audit', 'after': 0, 'limit': 5})).ok,
      isTrue,
      reason: '加入远端后原有本机审计仍可用',
    );
    expect(
      (await core.query({'type': 'alert_list'})).ok,
      isTrue,
      reason: '无显式目标的本机管理功能保留默认路由',
    );
  }, skip: !binaries);

  test(
    'daemon aggregation routes writes, scopes UI, records metrics, and reconnects without replay',
    () async {
      final temp = await Directory.systemTemp.createTemp('cet-client-');
      addTearDown(() => temp.delete(recursive: true));
      final rootA = '${temp.path}/a', rootB = '${temp.path}/b';
      final a = await daemon(rootA);
      await daemon(rootB);
      final config = File('${temp.path}/connections.json');
      await config.writeAsString(
        jsonEncode({
          'version': 1,
          'connections': [
            {'label': 'alpha', 'transport': 'daemon', 'data_dir': 'a'},
            {'label': 'beta', 'transport': 'daemon', 'data_dir': 'b'},
          ],
        }),
      );
      final core = await openRemoteCore(
        configFile: config.path,
        pollMs: 250,
      ) as JsonCore;
      addTearDown(core.dispose);
      final repo = await CoreRepository.open(core);
      addTearDown(repo.dispose);
      final initial = await core.snapshot();
      expect(initial.nodes, hasLength(2));
      final nodeA = initial.nodes[0].id, nodeB = initial.nodes[1].id;
      final podA = await createPod(core, nodeA, 'alpha-pod');
      final podB = await createPod(core, nodeB, 'beta-pod');
      expect((await core.query({'type': 'info'})).errorCode, 'target');
      expect(
        (await core.dispatchJson({
          'type': 'write_file',
          'pod_id': podB,
          'path': 'hello.txt',
          'content': 'only beta',
        })).ok,
        isTrue,
      );
      expect(
        (await core.query({
          'type': 'read_file',
          'pod_id': podB,
          'path': 'hello.txt',
        })).data,
        {'content': 'only beta'},
      );
      expect(
        (await core.query({
          'type': 'read_file',
          'pod_id': podA,
          'path': 'hello.txt',
        })).ok,
        isFalse,
      );
      await eventually(
        () async => repo.nodes.every((n) => n.cpuHistory.value.length >= 2),
      );
      expect(repo.nodes.every((n) => n.cpuHistory.value.length <= 60), isTrue);
      final grant = await approved(core, {
        'type': 'issue_token',
        '_node_id': nodeB,
        'name': 'scoped-worker',
        'pod_id': podB,
        'expires_s': 600,
      });
      final token = File('${temp.path}/tenant.token');
      await token.writeAsString(grant['token'] as String);
      final tenantConfig = File('${temp.path}/tenant.json');
      await tenantConfig.writeAsString(
        jsonEncode({
          'version': 1,
          'connections': [
            {
              'transport': 'daemon',
              'data_dir': 'b',
              'token_file': 'tenant.token',
            },
          ],
        }),
      );
      final tenant = await openRemoteCore(
        configFile: tenantConfig.path,
        pollMs: 250,
      ) as JsonCore;
      addTearDown(tenant.dispose);
      expect(tenant.accessFor(nodeB).role, 'tenant');
      expect((await tenant.snapshot()).nodes.single.pods.single.id, podB);
      expect((await tenant.snapshot()).nodes.single.isSelf, isFalse);
      expect(
        (await tenant.dispatchJson({
          'type': 'set_pod_paused',
          'pod_id': podB,
          'paused': true,
        })).errorCode,
        'forbidden',
      );
      final job = await tenant.dispatchJson({
        'type': 'submit_job',
        'pod_id': podB,
        'name': 'remote-answer',
        'spec': {
          'module': '(module (func (export "run") (result i64) i64.const 42))',
          'export': 'run',
          'fuel': 10000,
          'memory_mb': 1,
        },
      });
      expect(job.ok, isTrue);
      final jobId = (job.data as Map)['job_id'];
      await eventually(() async {
        final output = await tenant.query({
          'type': 'job_output',
          'job_id': jobId,
        });
        return output.ok && (output.data as Map)['output']?['value'] == 42;
      });
      a.kill();
      await a.exitCode;
      await eventually(() async => !core.connections[0].online);
      expect(core.connections[0].sharingEnabled, isNull);
      // Manual retry must attempt now instead of waiting for the backoff, and
      // report which peers are still unreachable.
      final retrier = core as ConnectionRetrier;
      expect(retrier.canRetryConnections, isTrue);
      expect(await retrier.retryConnections(), ['alpha']);
      // Offline owner views are excluded from a broadcast. The remaining
      // online owner is still managed successfully, so the UI does not show a
      // misleading partial failure for a node it could not reach.
      expect((await core.dispatchJson({'type': 'recall_all'})).ok, isTrue);
      expect(
        (await core.dispatchJson({
          'type': 'write_file',
          'pod_id': podA,
          'path': 'never.txt',
          'content': 'not queued',
        })).errorCode,
        'offline',
      );
      await daemon(rootA);
      expect(await retrier.retryConnections(), isEmpty);
      expect(core.connections[0].online, isTrue);
      expect(
        (await core.query({
          'type': 'read_file',
          'pod_id': podA,
          'path': 'never.txt',
        })).ok,
        isFalse,
      );
      expect((await core.dispatchJson({'type': 'resume_sharing'})).ok, isTrue);
      await core.dispatchJson({
        'type': 'revoke_token',
        '_node_id': nodeB,
        'id': grant['id'],
      });
      await eventually(() async => !tenant.connections.single.online);
    },
    skip: !binaries ? 'cargo build -p cet -p cetd required' : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('本机节点的路径读数不被传输层改写：核心报未测量就显示未测量', () async {
    final temp = await Directory.systemTemp.createTemp('cet-self-path-');
    addTearDown(() => temp.delete(recursive: true));
    final root = '${temp.path}/host';
    await daemon(root);
    final core = await openRemoteCore(dataDir: root, pollMs: 250) as JsonCore;
    addTearDown(core.dispose);

    final node = (await core.snapshot()).nodes.single;
    expect(node.isSelf, isTrue);
    // 核心上报 pending（本机没有可测量的对端链路）；传输层不能把它
    // 说成「局域网直连」——那会让界面显示一个并不存在的测量值。
    expect(
      node.path.kind,
      PathKind.pending,
      reason: '核心报 pending 时必须保留，不能被 loopback 传输改写成 lan',
    );
    expect(node.path.rttMs, isNull);
    expect(node.path.whyNotDirect, isNotNull);
  });

  test(
    'desktop QUIC bridge scopes workspace, reconnects and rechecks revocation',
    () async {
      final temp = await Directory.systemTemp.createTemp('cet-quic-client-');
      addTearDown(() => temp.delete(recursive: true));
      final key = '${temp.path}/client.key';
      final generated = await Process.run(_cet, ['keygen', key]);
      expect(generated.exitCode, 0);
      final root = '${temp.path}/host';
      final publicKey = (generated.stdout as String).trim();
      final host = await daemon(root, peer: publicKey);
      final owner =
          await openRemoteCore(dataDir: root, pollMs: 250) as JsonCore;
      addTearDown(owner.dispose);
      final node = (await owner.snapshot()).nodes.single.id;
      final pod = await createPod(owner, node, 'quic-pod');
      final grant = await approved(owner, {
        'type': 'issue_token',
        'name': 'quic-tenant',
        'pod_id': pod,
        'expires_s': 600,
      });
      await File('${temp.path}/tenant.token')
          .writeAsString(grant['token'] as String);
      final config = File('${temp.path}/mesh.json');
      await config.writeAsString(
        jsonEncode({
          'version': 1,
          'connections': [
            {
              'transport': 'quic',
              'label': 'remote',
              'executable': _cet,
              'peer_file': 'host/mesh-address.json',
              'mesh_key': 'client.key',
              'token_file': 'tenant.token',
              'node_id': node,
            },
          ],
        }),
      );
      final remote = await openRemoteCore(
        configFile: config.path,
        pollMs: 1000,
      ) as JsonCore;
      addTearDown(remote.dispose);
      expect(remote.accessFor(node).role, 'tenant');
      expect(
        (await remote.dispatchJson({
          'type': 'create_directory',
          'pod_id': pod,
          'path': 'quic',
        })).ok,
        isTrue,
      );
      expect(
        (await remote.dispatchJson({
          'type': 'write_file',
          'pod_id': pod,
          'path': 'quic/message.txt',
          'content': 'over encrypted QUIC',
        })).ok,
        isTrue,
      );
      final read = await owner.query({
        'type': 'read_file',
        'pod_id': pod,
        'path': 'quic/message.txt',
      });
      expect((read.data as Map)['content'], 'over encrypted QUIC');
      expect(
        (await remote.query({'type': 'files', 'pod_id': 'other/pod'}))
            .errorCode,
        'target',
      );
      expect((await remote.snapshot()).nodes.single.isSelf, isFalse);
      if (!Platform.isWindows) {
        const open = <String, Object?>{
          'type': 'terminal_open',
          'spec': {
            'program': '/bin/sh',
            'args': <String>[],
            'rows': 24,
            'cols': 80,
          },
        };
        final own = await owner.dispatchJson(open);
        final first = await remote.dispatchJson(open);
        final pending = await remote.dispatchJson(open);
        expect(
          own.ok && first.ok && pending.ok,
          isTrue,
          reason: first.errorMessage,
        );
        final ownerId = (own.data as Map)['approval_id'];
        final firstId = (first.data as Map)['approval_id'];
        final otherId = (pending.data as Map)['approval_id'];
        final before = await remote.query({'type': 'terminal_list'});
        expect(
          (before.data as Map)['pending_approval_ids'],
          unorderedEquals([firstId, otherId]),
        );
        expect(
          (await owner.dispatchJson({'type': 'reject', 'id': ownerId})).ok,
          isTrue,
        );
        final approvedSession = await owner.dispatchJson({
          'type': 'approve',
          'id': firstId,
        });
        expect(
          approvedSession.ok,
          isTrue,
          reason: approvedSession.errorMessage,
        );
        final actual = (approvedSession.data as Map)['session_id'];
        final listed =
            (await remote.query({'type': 'terminal_list'})).data as Map;
        expect(listed['pending_approval_ids'], [otherId]);
        expect(
          (listed['sessions'] as List).single,
          containsPair('approval_id', firstId),
        );
        expect(
          (listed['sessions'] as List).single,
          containsPair('session_id', actual),
        );
        final limited = await owner.dispatchJson({
          'type': 'set_tenant_permissions',
          'grant_id': grant['id'],
          'pod_id': pod,
          'permissions': {
            'write': true,
            'jobs': true,
            'terminal': false,
            'screen': false,
            'input': false,
            'apps': false,
          },
        });
        expect(limited.ok, isTrue, reason: limited.errorMessage);
        expect((await remote.query({'type': 'terminal_list'})).ok, isFalse);
        expect(
          (await remote.query({
            'type': 'terminal_read',
            'request': {'session_id': actual, 'max_bytes': 1024},
          })).ok,
          isFalse,
        );
        expect(
          (await owner.dispatchJson({'type': 'approve', 'id': otherId})).ok,
          isFalse,
        );
        final after =
            (await owner.query({'type': 'terminal_list'})).data as Map;
        expect(after['sessions'], isEmpty);
      }
      host.kill();
      await host.exitCode;
      await eventually(
        () async => !remote.connections.single.online,
        timeout: const Duration(seconds: 45),
        reason: 'QUIC did not detect stopped daemon',
      );
      await daemon(root, peer: publicKey);
      await eventually(
        () async => remote.connections.single.online,
        timeout: const Duration(seconds: 45),
        reason: 'QUIC did not reconnect after daemon restart',
      );
      expect(
        ((await remote.query({
              'type': 'read_file',
              'pod_id': pod,
              'path': 'quic/message.txt',
            })).data
            as Map)['content'],
        'over encrypted QUIC',
      );
      await eventually(
        () async => owner.connections.single.online,
        timeout: const Duration(seconds: 45),
        reason: 'loopback owner did not reconnect after daemon restart',
      );
      expect(
        (await owner.dispatchJson({
          'type': 'revoke_token',
          '_node_id': node,
          'id': grant['id'],
        })).ok,
        isTrue,
      );
      await eventually(
        () async => !remote.connections.single.online,
        reason: 'QUIC session did not observe revoked credential',
      );
    },
    skip: !binaries ? 'cargo build -p cet -p cetd required' : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  for (final mode in ['fragmented', 'oversized', 'wrong-id', 'truncated']) {
    test('framed transport validates $mode response', () async {
      final temp = await Directory.systemTemp.createTemp('cet-frame-');
      addTearDown(() => temp.delete(recursive: true));
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final clients = <Socket>[];
      addTearDown(() async {
        for (final client in clients) {
          client.destroy();
        }
        await server.close();
      });
      await File('${temp.path}/owner.token').writeAsString('a' * 64);
      await File('${temp.path}/daemon.json').writeAsString(
        jsonEncode({'listen': '127.0.0.1:${server.port}', 'protocol': 1}),
      );
      server.listen((socket) {
        clients.add(socket);
        final bytes = BytesBuilder();
        var sent = false;
        socket.listen((chunk) async {
          if (sent) return;
          bytes.add(chunk);
          final all = bytes.toBytes();
          if (all.length < 4 ||
              all.length < 4 + ByteData.sublistView(all).getUint32(0)) {
            return;
          }
          sent = true;
          final request = jsonDecode(utf8.decode(all.sublist(4))) as Map;
          final response = utf8.encode(
            jsonEncode({
              'id': mode == 'wrong-id' ? 'wrong' : request['id'],
              'ok': true,
              'data': {'checked': true},
            }),
          );
          final header = ByteData(4)
            ..setUint32(
              0,
              mode == 'oversized' ? maxRpcFrame + 1 : response.length,
            );
          socket.add(header.buffer.asUint8List().sublist(0, 2));
          await socket.flush();
          socket.add(header.buffer.asUint8List().sublist(2));
          if (mode != 'truncated' && mode != 'oversized') {
            for (final byte in response) {
              socket.add([byte]);
            }
          }
          await socket.flush();
          await socket.close();
        });
      });
      final transport = LocalRpcTransport(temp.path);
      addTearDown(transport.close);
      final result = await transport.call({
        'op': 'query',
        'query': {'type': 'workspace'},
      });
      expect(result.ok, mode == 'fragmented');
    });
  }

  test(
    'plaintext RPC rejects nonloopback destinations before connecting',
    () async {
      final temp = await Directory.systemTemp.createTemp('cet-frame-');
      addTearDown(() => temp.delete(recursive: true));
      await File(
        '${temp.path}/daemon.json',
      ).writeAsString(jsonEncode({'listen': '192.0.2.1:9999', 'protocol': 1}));
      final transport = LocalRpcTransport(temp.path);
      addTearDown(transport.close);
      expect(
        (await transport.call({
          'op': 'query',
          'query': {'type': 'info'},
        })).errorCode,
        'transport',
      );
    },
  );

  test('stdio timeout removes pending request and can close cleanly', () async {
    final temp = await Directory.systemTemp.createTemp('cet-stdio-');
    addTearDown(() => temp.delete(recursive: true));
    final script = File('${temp.path}/silent.dart');
    await script.writeAsString('''
import 'dart:io';

void main(List<String> args) {
  stdin.listen((_) {});
}
''');
    final transport = StdioRpcTransport(Platform.resolvedExecutable, [
      script.path,
    ], deadline: const Duration(milliseconds: 100));
    addTearDown(transport.close);

    final result = await transport.call({'op': 'query', 'query': {}});
    expect(result.errorCode, 'transport');
    expect(transport.pendingCount, 0);
    await transport.close();
  });

  test('连接配置在启动进程前校验对象和 connections 类型', () async {
    final temp = await Directory.systemTemp.createTemp('cet-config-');
    addTearDown(() => temp.delete(recursive: true));
    final config = File('${temp.path}/connections.json');
    await config.writeAsString(jsonEncode({'version': 1, 'connections': {}}));
    await expectLater(
      openRemoteCore(configFile: config.path),
      throwsA(isA<FormatException>()),
    );
  });
}
