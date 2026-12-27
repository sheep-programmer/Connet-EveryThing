import 'dart:convert';
import 'dart:io';

import 'package:cet_app/app/core_dir.dart';
import 'package:cet_app/core/core_open.dart';
import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/pair_join.dart';
import 'package:cet_app/core/remote_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('iOS 原生短码配对、重试、读写和持久连接恢复', (tester) async {
    await initializeAppDirectories();
    final root = iosApplicationHomeDirectory!;
    final service = PairJoinService();
    final paths = await service.privatePaths();
    final identity = await service.generateKey(
      executable: '',
      keyFile: paths.keyFile,
    );
    expect(identity.ok, isTrue, reason: identity.message);
    final offer = File('$root/tmp/cet-offer.json');
    if (offer.existsSync()) await offer.delete();
    await File('$root/tmp/cet-public').writeAsString(identity.publicKey!);
    for (var i = 0; i < 240 && !offer.existsSync(); i++) {
      await tester.pump(const Duration(milliseconds: 250));
    }
    final spec = jsonDecode(await offer.readAsString()) as Map;
    await offer.delete();
    Future<JoinOutcome> join() => service.join(
      executable: '',
      code: spec['code'] as String,
      peerFile: '',
      peerJson: jsonEncode(spec['server']),
      keyFile: paths.keyFile,
      outputDir: '${paths.outputRoot}/${spec['server']['id']}',
    );
    final response = await join();
    expect(response.ok, isTrue, reason: response.message);
    final config = response.connectionsPath!;
    expect((await join()).connectionsPath, config);
    final state = defaultCoreDataDir()!;
    Future<JsonCore> open() async {
      final local = await openRustCore(
        mode: 'local',
        dataDir: state,
        tickMs: 1000,
      );
      return openLocalMeshCore(
        local as JsonCore,
        connectionRegistryPath: '$state/ui-connections.json',
      );
    }

    final core = await open();
    try {
      await (core as ConnectionAdder).addConnections(config, label: '测试 Mac');
      final node = (await core.snapshot()).nodes.singleWhere((n) => !n.isSelf);
      expect(node.online, isTrue);
      final access = core.accessFor(node.id);
      expect(access.role, 'tenant');
      final write = await core.dispatchJson({
        '_node_id': node.id,
        'type': 'write_file',
        'pod_id': access.podId!,
        'path': 'ios.txt',
        'content': 'iOS 测试',
      });
      expect(write.ok, isTrue, reason: write.errorMessage);
    } finally {
      await core.dispose();
    }
    final restored = await open();
    addTearDown(restored.dispose);
    for (var i = 0; i < 100; i++) {
      if ((await restored.snapshot()).nodes.any((n) => !n.isSelf && n.online)) {
        break;
      }
      await tester.pump(const Duration(milliseconds: 100));
    }
    final node = (await restored.snapshot()).nodes.singleWhere(
      (n) => !n.isSelf,
    );
    expect(node.online, isTrue);
    final read = await restored.query({
      '_node_id': node.id,
      'type': 'read_file',
      'pod_id': restored.accessFor(node.id).podId!,
      'path': 'ios.txt',
    });
    expect(read.ok, isTrue, reason: read.errorMessage);
    expect((read.data as Map)['content'], 'iOS 测试');
  }, skip: !Platform.isIOS || !const bool.fromEnvironment('CET_IOS_LAB'));
}
