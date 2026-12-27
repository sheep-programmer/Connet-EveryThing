import 'dart:convert';
import 'dart:io';

import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/core_open.dart';
import 'package:cet_app/core/rpc_transport.dart';
import 'package:cet_app/platform/platform_host.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// Uses the Runner MethodChannel and a real external QUIC client.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('Mac 内置宿主与界面共用运行时，停止仅结束远端会话', (tester) async {
    expect(Platform.isMacOS, isTrue);
    final temp = await Directory.systemTemp.createTemp('cet-macos-host-');
    addTearDown(() => temp.delete(recursive: true));
    final core = await openRustCore(
      mode: 'local',
      dataDir: '${temp.path}/core',
      tickMs: 1000,
    ) as JsonCore;
    addTearDown(core.dispose);
    final host = createPlatformHost(platform: TargetPlatform.macOS);
    addTearDown(host.stop);
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: Center(child: Text('CET · Mac 内置宿主验收'))),
      ),
    );
    expect((await host.status()).supported, isTrue);
    final started = await host.start(options: {'dataDir': '${temp.path}/core'});
    expect(started.isRunning, isTrue, reason: started.message);
    final firstNode = (await core.snapshot()).nodes.single.id;
    Map address(PlatformHostStatus state) =>
        jsonDecode(state.details['address'] as String) as Map;
    final published = address(started);
    expect((published['id'] as String).length, 64);
    final v4 =
        (published['addrs'] as List).cast<Map>().firstWhere(
              (entry) =>
                  entry['Ip'] is String &&
                  !(entry['Ip'] as String).contains('['),
            )['Ip']
            as String;
    final port = int.parse(v4.split(':').last);
    final peer = {
      'id': published['id'],
      'addrs': [
        {'Ip': '127.0.0.1:$port'},
      ],
    };
    final cli =
        Platform.environment['CET_TEST_CLI'] ??
        File('../target/debug/cet').absolute.path;
    expect(File(cli).existsSync(), isTrue, reason: '请先构建同版本 cet CLI');
    final key = '${temp.path}/client.key';
    final generated = await Process.run(cli, ['keygen', key]);
    expect(generated.exitCode, 0, reason: '${generated.stderr}');
    final public = '${generated.stdout}'.trim();
    Future<Map> approved(Map<String, Object?> command) async {
      final pending = await core.dispatchJson(command);
      expect(pending.ok, isTrue, reason: pending.errorMessage);
      final result = await core.dispatchJson({
        'type': 'approve',
        'id': (pending.data as Map)['approval_id'],
      });
      expect(result.ok, isTrue, reason: result.errorMessage);
      return result.data as Map;
    }

    final pod = await approved({
      'type': 'create_pod',
      'node_id': firstNode,
      'name': 'mac-gui-host-acceptance',
      'location': 'managed',
      'tier': 't0',
      'quota_gb': 1,
      'net': 'none',
    });
    final invite = await approved({
      'type': 'create_pair_invite',
      'name': '内置宿主验证',
      'peer_id': public,
      'pod_id': pod['pod_id'],
      'expires_s': 300,
      'grant_expires_s': 600,
    });
    final ticket = File('${temp.path}/invite.json');
    await ticket.writeAsString(
      jsonEncode({
        'version': 1,
        'server': peer,
        'invitation': invite['invitation'],
      }),
    );
    final pairing = await Process.run(cli, [
      'pair',
      ticket.path,
      '--key',
      key,
      '--output',
      '${temp.path}/paired',
    ]);
    expect(pairing.exitCode, 0, reason: '${pairing.stderr}');
    final peerFile = File('${temp.path}/peer.json')
      ..writeAsStringSync(jsonEncode(peer));
    final client = StdioRpcTransport(cli, [
      '--peer',
      peerFile.path,
      '--mesh-key',
      key,
      '--token-file',
      '${temp.path}/paired/worker.token',
    ]);
    addTearDown(client.close);
    final workspace = await client.call({
      'op': 'query',
      'query': {'type': 'workspace'},
    });
    expect(workspace.ok, isTrue, reason: workspace.errorMessage);
    expect((workspace.data as Map)['node_id'], firstNode);
    expect(core.info.capabilities.backgroundHost, isTrue);
    final written = await client.call({
      'op': 'command',
      'command': {
        'type': 'write_file',
        'pod_id': pod['pod_id'],
        'path': 'native-host.txt',
        'content': 'shared runtime',
      },
    });
    expect(written.ok, isTrue, reason: written.errorMessage);
    final visible = await core.query({
      'type': 'read_file',
      'pod_id': pod['pod_id'],
      'path': 'native-host.txt',
    });
    expect(visible.ok, isTrue);
    expect((visible.data as Map)['content'], 'shared runtime');
    if (core.info.capabilities.screenCapture) {
      final pending = await client.call({
        'op': 'command',
        'command': {'type': 'remote_view_open'},
      });
      expect(pending.ok, isTrue, reason: pending.errorMessage);
      final id = (pending.data as Map)['approval_id'] as String;
      expect(
        (await core.snapshot()).approvals.any((entry) => entry.id == id),
        isTrue,
      );
      final allowed = await core.dispatchJson({'type': 'approve', 'id': id});
      expect(allowed.ok, isTrue, reason: allowed.errorMessage);
      final session = (allowed.data as Map)['session_id'];
      final frame = await client.call({
        'op': 'query',
        'query': {
          'type': 'remote_view_frame',
          'request': {'session_id': session, 'max_bytes': 700000},
        },
      });
      expect(frame.ok, isTrue, reason: frame.errorMessage);
      expect((frame.data as Map)['width'] as int, greaterThan(100));
      final live = await host.status();
      expect(live.details['viewCount'], 1);
      // ignore: avoid_print
      print(
        'MAC APP HOST SCREEN: ${(frame.data as Map)['width']}x${(frame.data as Map)['height']}',
      );
    } else {
      // Permission checks must remain honest; no synthetic frame fallback.
      // ignore: avoid_print
      print('MAC APP HOST: screen capture requires owner system permission');
    }
    final stopped = await host.stop();
    expect(stopped.state, PlatformHostState.stopped, reason: stopped.message);
    expect((await core.snapshot()).sharingEnabled, isTrue);
    expect(
      (await core.query({'type': 'remote_view_list'})).data,
      containsPair('sessions', []),
    );
    final restart = await host.start(options: {'dataDir': '${temp.path}/core'});
    expect(restart.isRunning, isTrue, reason: restart.message);
    expect(address(restart)['id'], published['id']);
    await host.stop();
    // ignore: avoid_print
    print(
      'MAC APP HOST PROOF: same local runtime, bound pairing, network file write visible locally, peer sessions retired, local sharing preserved, identity stable on restart',
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
