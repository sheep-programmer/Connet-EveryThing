import 'dart:convert';
import 'dart:io';

import 'package:cet_app/app/core_dir.dart';
import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/core_open.dart';
import 'package:cet_app/core/pair_join.dart';
import 'package:cet_app/core/remote_core.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/features/session/remote_audio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// The Mac harness supplies a one-time invitation in the app-private directory.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('Android 原生短码配对 Mac，读取画面、文件和真实 PTY', (tester) async {
    await initializeAppDirectories();
    final root = androidApplicationFilesDirectory!;
    final service = PairJoinService();
    final paths = await service.privatePaths();
    final key = paths.keyFile;
    final identity = await service.generateKey(executable: '', keyFile: key);
    expect(identity.ok, isTrue, reason: identity.message);
    final offer = File('$root/mac-server-invite.json');
    if (offer.existsSync()) await offer.delete();
    final audioReady = File('$root/mac-audio-ready.json');
    if (audioReady.existsSync()) await audioReady.delete();
    final proof = File('$root/mac-client-proof.json');
    if (proof.existsSync()) await proof.delete();
    await File('$root/mac-client-public.json')
        .writeAsString(jsonEncode({'public_key': identity.publicKey}));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: const Scaffold(body: Center(child: Text('正在验证手机直连 Mac…'))),
      ),
    );
    // ignore: avoid_print
    print('ANDROID MAC CLIENT READY');
    final deadline = DateTime.now().add(const Duration(seconds: 80));
    while (!offer.existsSync() && DateTime.now().isBefore(deadline)) {
      await tester.pump(const Duration(milliseconds: 250));
    }
    expect(offer.existsSync(), isTrue, reason: 'Mac 邀请未准备完成');
    final spec = jsonDecode(await offer.readAsString()) as Map;
    Future<JoinOutcome> pair() => service.join(
      executable: '',
      code: spec['code'] as String,
      peerFile: '',
      peerJson: jsonEncode(spec['server']),
      keyFile: key,
      outputDir: '${paths.outputRoot}/${(spec['server'] as Map)['id']}',
    );
    final joined = await pair();
    expect(joined.ok, isTrue, reason: joined.message);
    final config = File(joined.connectionsPath!);
    final original = await config.readAsString();
    expect((await pair()).ok, isTrue, reason: '同路径重试应恢复原配对');
    expect(await config.readAsString(), original);

    final local = await openRustCore(
      mode: 'local',
      dataDir: defaultCoreDataDir(),
      tickMs: 1000,
    );
    final core = await openLocalMeshCore(local as JsonCore, pollMs: 500);
    addTearDown(core.dispose);
    await (core as ConnectionAdder).addConnections(
      config.path,
      label: '验收 Mac',
    );
    final snapshot = await core.snapshot();
    expect(snapshot.nodes, hasLength(2));
    final remote = snapshot.nodes.singleWhere((node) => !node.isSelf);
    expect(remote.online, isTrue);
    final access = core.accessFor(remote.id);
    expect(access.role, 'tenant');
    final pod = access.podId!;
    Future<Map> query(Map<String, Object?> query) async {
      final result = await core.query({...query, '_node_id': remote.id});
      expect(result.ok, isTrue, reason: result.errorMessage);
      return result.data as Map;
    }

    Future<Map> execute(Map<String, Object?> command) async {
      final result = await core.dispatchJson({
        ...command,
        '_node_id': remote.id,
      });
      expect(result.ok, isTrue, reason: result.errorMessage);
      return result.data as Map;
    }

    await execute({
      'type': 'write_file',
      'pod_id': pod,
      'path': 'android-quic.txt',
      'content': 'Android QUIC 原生客户端',
    });
    expect(
      (await query({
        'type': 'read_file',
        'pod_id': pod,
        'path': 'android-quic.txt',
      }))['content'],
      'Android QUIC 原生客户端',
    );
    final screen = await execute({'type': 'remote_view_open'});
    final approval = screen['approval_id'];
    String? viewSession;
    for (var i = 0; i < 80 && viewSession == null; i++) {
      final sessions =
          (await query({'type': 'remote_view_list'}))['sessions'] as List;
      for (final item in sessions.cast<Map>()) {
        if (item['approval_id'] == approval) {
          viewSession = item['session_id'] as String;
        }
      }
      if (viewSession == null) {
        await tester.pump(const Duration(milliseconds: 250));
      }
    }
    expect(viewSession, isNotNull, reason: 'Mac 尚未批准屏幕查看');
    final frame = await query({
      'type': 'remote_view_frame',
      'request': {'session_id': viewSession, 'max_bytes': 700000},
    });
    final bytes = base64Decode(frame['image_base64'] as String);
    expect(bytes.length, greaterThan(100));
    expect(frame['width'] as num, greaterThan(100));
    await File('$root/mac-remote-proof.jpg').writeAsBytes(bytes);
    // Start the known playback signal at the audio boundary. Pairing and the
    // first screen capture can outlive a short fixture recording.
    // ignore: avoid_print
    print('ANDROID MAC AUDIO REQUESTED');
    final audioDeadline = DateTime.now().add(const Duration(seconds: 15));
    while (!audioReady.existsSync() && DateTime.now().isBefore(audioDeadline)) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(audioReady.existsSync(), isTrue, reason: 'Mac 测试音源未开始播放');
    final audio = await query({
      'type': 'remote_view_audio',
      'request': {'session_id': viewSession, 'seconds': 1},
    });
    expect(audio['driver'], 'macos-screencapturekit');
    final clip = RemotePcm.parse(audio);
    expect(clip.peak, greaterThan(100), reason: 'Mac 系统播放测试信号必须真实到达手机');
    final player = RemoteAudioPlayer();
    addTearDown(player.stop);
    await player.play(clip);
    await player.stop();
    await execute({
      'type': 'remote_view_close',
      'request': {'session_id': viewSession},
    });

    await execute({
      'type': 'terminal_open',
      'spec': {'program': '/bin/sh', 'args': [], 'cols': 80, 'rows': 24},
    });
    String? terminal;
    for (var i = 0; i < 80 && terminal == null; i++) {
      final sessions =
          (await query({'type': 'terminal_list'}))['sessions'] as List;
      if (sessions.isNotEmpty) {
        terminal = (sessions.single as Map)['session_id'] as String;
      }
      if (terminal == null) {
        await tester.pump(const Duration(milliseconds: 250));
      }
    }
    expect(terminal, isNotNull, reason: 'Mac 尚未批准终端会话');
    await execute({
      'type': 'terminal_write',
      'request': {
        'session_id': terminal,
        'data_base64': base64Encode(
          utf8.encode("printf 'CET_%s_TO_%s_OK\\n' ANDROID MAC\n"),
        ),
      },
    });
    var output = '';
    for (var i = 0; i < 50 && !output.contains('CET_ANDROID_TO_MAC_OK'); i++) {
      final chunk = await query({
        'type': 'terminal_read',
        'request': {'session_id': terminal, 'max_bytes': 65536},
      });
      output += utf8.decode(
        base64Decode(chunk['data_base64'] as String),
        allowMalformed: true,
      );
      if (!output.contains('CET_ANDROID_TO_MAC_OK')) {
        await tester.pump(const Duration(milliseconds: 200));
      }
    }
    expect(output, contains('CET_ANDROID_TO_MAC_OK'));
    await execute({
      'type': 'terminal_close',
      'request': {'session_id': terminal},
    });
    // ignore: avoid_print
    print(
      'ANDROID->MAC QUIC PROOF: paired, retry recovered, local+remote nodes=2, file verified, screen=${frame['width']}x${frame['height']}, systemAudioPeak=${clip.peak}, PTY marker received',
    );
    await File('$root/mac-client-proof.json').writeAsString(
      jsonEncode({
        'ok': true,
        'width': frame['width'],
        'height': frame['height'],
        'bytes': bytes.length,
        'pty': true,
        'system_audio_peak': clip.peak,
        'files': true,
      }),
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
