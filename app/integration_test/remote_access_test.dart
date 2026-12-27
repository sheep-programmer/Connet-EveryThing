import 'dart:convert';
import 'dart:io';

import 'package:cet_app/app/core_dir.dart';
import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/core_open.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/features/session/remote_audio.dart';
import 'package:cet_app/platform/android_remote_access.dart';
import 'package:cet_app/platform/platform_host.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// Needs the human/harness to answer the Android system consent screens.
/// No shell capture/input fallback, permission writes, or mock core is used.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized()
          .shouldPropagateDevicePointerEvents =
      true;
  const hostChannel = MethodChannel('dev.cet.cet_app/host');
  testWidgets('Android 普通应用真实采集、声音、点击、文字和授权撤销', (tester) async {
    expect(Platform.isAndroid, isTrue);
    await initializeAppDirectories();
    final core = await openRustCore(
      mode: 'local',
      dataDir: defaultCoreDataDir(),
      tickMs: 1000,
    );
    addTearDown(core.dispose);
    final json = core as JsonCore;
    final text = TextEditingController();
    addTearDown(text.dispose);
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SafeArea(
            child: ListView(
              children: [
                const AndroidRemoteAccess(),
                TextField(
                  key: const ValueKey('remote-text-target'),
                  controller: text,
                  decoration: const InputDecoration(labelText: '远程文字验收'),
                ),
                StatefulBuilder(
                  builder: (context, update) => SizedBox(
                    height: 100,
                    child: FilledButton(
                      key: const ValueKey('remote-tap-target'),
                      onPressed: () => update(() => taps++),
                      child: Text('真实点击 $taps'),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    Future<void> wait(
      bool Function() done,
      String reason, [
      int seconds = 90,
    ]) async {
      final end = DateTime.now().add(Duration(seconds: seconds));
      while (!done() && DateTime.now().isBefore(end)) {
        await tester.pump(const Duration(milliseconds: 250));
      }
      expect(done(), isTrue, reason: reason);
    }

    await tester.pump();
    // Host and UI use exactly the same locked state directory.
    final host = createPlatformHost(platform: TargetPlatform.android);
    if ((await host.status()).capabilities['notifications']?.usable != true) {
      await host.requestPermissions();
      final permissionEnd = DateTime.now().add(const Duration(seconds: 60));
      while ((await host.status()).capabilities['notifications']?.usable !=
              true &&
          DateTime.now().isBefore(permissionEnd)) {
        await tester.pump(const Duration(milliseconds: 250));
      }
    }
    var hostState = await host.start(
      options: {'dataDir': defaultCoreDataDir()},
    );
    final hostDeadline = DateTime.now().add(const Duration(seconds: 30));
    while (!hostState.isRunning && DateTime.now().isBefore(hostDeadline)) {
      await tester.pump(const Duration(milliseconds: 500));
      hostState = await host.status();
    }
    expect(hostState.isRunning, isTrue, reason: '${hostState.message}');
    // Public endpoint only; no tokens or credentials in the log.
    // ignore: avoid_print
    print('REMOTE HOST ADDRESS: ${hostState.details['address']}');
    await tester.tap(find.byKey(const ValueKey('android-share-screen')));
    await wait(() => find.text('共享中').evaluate().isNotEmpty, '系统投屏尚未授权或启动失败');
    expect(core.info.capabilities.screenCapture, isTrue);
    expect(core.info.capabilities.audioCapture, isTrue);
    Future<Map> command(Map<String, Object?> command) async {
      var result = await json.dispatchJson(command);
      expect(result.ok, isTrue, reason: result.errorMessage);
      var data = result.data as Map;
      if (data['approval_id'] is String) {
        result = await json.dispatchJson({
          'type': 'approve',
          'id': data['approval_id'],
        });
        expect(result.ok, isTrue, reason: result.errorMessage);
        data = result.data as Map;
      }
      return data;
    }

    final opened = await command({'type': 'remote_view_open'});
    final session = opened['session_id'] as String;
    // A still screen remains a valid view; absence of animation is not a revoke.
    await tester.pump(const Duration(seconds: 5));
    final frame = await json.query({
      'type': 'remote_view_frame',
      'request': {'session_id': session, 'max_bytes': 700000},
    });
    expect(frame.ok, isTrue, reason: frame.errorMessage);
    final image = frame.data as Map;
    expect(image['driver'], 'android-media-projection');
    expect(image['width'] as num, greaterThan(200));
    final bytes = base64Decode(image['image_base64'] as String);
    expect(bytes.take(2), [255, 216]);
    await File('${androidApplicationFilesDirectory!}/remote-proof.jpg')
        .writeAsBytes(bytes);
    final saved = await RemoteAudioPlayer.channel.invokeMethod<String>(
      'saveScreenshot',
      {
        'image': bytes,
        'mimeType': 'image/jpeg',
        'name': 'cet-screen-${DateTime.now().millisecondsSinceEpoch}.jpg',
      },
    );
    expect(saved, contains('CET'));

    final access = await hostChannel.invokeMapMethod<String, Object?>(
      'remoteAccessStatus',
    );
    if (access?['input'] != true) {
      await tester.tap(find.byKey(const ValueKey('android-enable-control')));
    }
    await wait(
      () => find.text('已启用').evaluate().isNotEmpty,
      '请在系统页面开启 CET 无障碍控制并返回应用',
    );
    expect(core.info.capabilities.inputInjection, isTrue);
    await command({
      'type': 'remote_input_enable',
      'request': {'session_id': session},
    });
    await tester.pump(const Duration(milliseconds: 500));
    final target = tester.getCenter(
      find.byKey(const ValueKey('remote-tap-target')),
    );
    final size = tester.view.physicalSize / tester.view.devicePixelRatio;
    final tap = await json.dispatchJson({
      'type': 'remote_input',
      'request': {
        'session_id': session,
        'events': [
          {
            'type': 'mouse_move',
            'x': target.dx / size.width,
            'y': target.dy / size.height,
          },
          {'type': 'mouse_button', 'button': 'left', 'pressed': true},
          {'type': 'mouse_button', 'button': 'left', 'pressed': false},
        ],
      },
    });
    expect(tap.ok, isTrue, reason: tap.errorMessage);
    await wait(() => taps == 1, '真实点击未到达 Flutter 按钮', 8);
    await tester.tap(find.byKey(const ValueKey('remote-text-target')));
    await tester.pump(const Duration(milliseconds: 500));
    final typed = await json.dispatchJson({
      'type': 'remote_input',
      'request': {
        'session_id': session,
        'events': [
          {'type': 'text', 'text': 'CET 真实远程输入'},
        ],
      },
    });
    expect(typed.ok, isTrue, reason: typed.errorMessage);
    await wait(() => text.text == 'CET 真实远程输入', '无障碍文字未写入目标框', 8);
    await SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
    await tester.pump();

    final sourceReady = File(
      '${androidApplicationFilesDirectory!}/audio-source-ready.json',
    );
    final sourceStop = File(
      '${androidApplicationFilesDirectory!}/audio-source-stop.json',
    );
    final sourceStopped = File(
      '${androidApplicationFilesDirectory!}/audio-source-stopped.json',
    );
    for (final file in [sourceReady, sourceStop, sourceStopped]) {
      if (file.existsSync()) await file.delete();
    }
    // A separate ordinary test APK supplies real capturable MEDIA audio.
    // ignore: avoid_print
    print('REMOTE AUDIO SOURCE REQUESTED');
    await wait(sourceReady.existsSync, '独立音频源未启动', 40);
    final source = jsonDecode(await sourceReady.readAsString()) as Map;
    final uid = await hostChannel.invokeMethod<int>('applicationUid');
    expect(source['uid'], isNot(uid));
    expect(source['uid'] as int, greaterThanOrEqualTo(10000));
    await tester.tap(find.byKey(const ValueKey('remote-text-target')));
    await SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
    await tester.pump(const Duration(milliseconds: 300));
    final audio = await json.query({
      'type': 'remote_view_audio',
      'request': {'session_id': session, 'seconds': 1},
    });
    expect(audio.ok, isTrue, reason: audio.errorMessage);
    final clip = RemotePcm.parse(audio.data as Map);
    expect(clip.peak, greaterThan(100), reason: '必须确实采到其它应用的测试音，静音不能算通过');
    await sourceStop.writeAsString(jsonEncode({'nonce': source['nonce']}));
    await wait(sourceStopped.existsSync, '独立音频源未停止', 10);
    await tester.pump(const Duration(milliseconds: 500));
    final player = RemoteAudioPlayer();
    final playing = player.play(clip);
    await tester.pump(const Duration(milliseconds: 100));
    final filtered = await json.query({
      'type': 'remote_view_audio',
      'request': {'session_id': session, 'seconds': 1},
    });
    expect(filtered.ok, isTrue, reason: filtered.errorMessage);
    expect(
      RemotePcm.parse(filtered.data as Map).peak,
      0,
      reason: 'CET 接收的声音不会被再次采回，避免互控反馈',
    );
    await playing;
    await player.stop();
    // ignore: avoid_print
    print(
      'REMOTE PROOF: frame=${image['width']}x${image['height']} bytes=${bytes.length}; tap=$taps; text=${text.text}; audioPeak=${clip.peak}',
    );
    const testPeer = String.fromEnvironment('CET_TEST_PEER');
    if (testPeer.isNotEmpty) {
      final nodeId = (await core.snapshot()).nodes.single.id;
      final pod = await command({
        'type': 'create_pod',
        'node_id': nodeId,
        'name': 'remote-acceptance',
        'location': 'managed',
        'tier': 't0',
        'quota_gb': 1,
        'net': 'none',
      });
      await command({
        'type': 'write_file',
        'pod_id': pod['pod_id'],
        'path': 'network-size-check.txt',
        'content': 'x' * 40000,
      });
      final invite = await command({
        'type': 'create_pair_invite',
        'name': 'Mac acceptance',
        'peer_id': testPeer,
        'pod_id': pod['pod_id'],
        'expires_s': 300,
        'grant_expires_s': 600,
      });
      final root = androidApplicationFilesDirectory!;
      final done = File('$root/remote-client-done.json');
      if (done.existsSync()) await done.delete();
      await File('$root/remote-invite.json').writeAsString(
        jsonEncode({
          'version': 1,
          'server': jsonDecode(hostState.details['address'] as String),
          'invitation': invite['invitation'],
        }),
      );
      // The test owner approves only this fixture's remote-view requests.
      // ignore: avoid_print
      print('REMOTE QUIC FIXTURE READY');
      final end = DateTime.now().add(const Duration(seconds: 100));
      while (!done.existsSync() && DateTime.now().isBefore(end)) {
        for (final pending in (await core.snapshot()).approvals) {
          if (pending.action == 'remote_view_open' ||
              pending.action == 'remote_input_enable') {
            await json.dispatchJson({'type': 'approve', 'id': pending.id});
          }
        }
        await tester.pump(const Duration(milliseconds: 250));
      }
      expect(done.existsSync(), isTrue, reason: 'Mac QUIC 验收尚未完成');
      final proof = jsonDecode(await done.readAsString()) as Map;
      expect(proof['ok'], isTrue, reason: '${proof['error']}');
      expect(text.text, contains('来自Mac的QUIC'));
    }
    await hostChannel.invokeMethod<void>('disableRemoteControl');
    await wait(() => find.text('未启用').evaluate().isNotEmpty, '关闭控制未生效', 8);
    expect(core.info.capabilities.inputInjection, isFalse);
    final disabled = await json.query({'type': 'remote_view_list'});
    expect(
      ((disabled.data as Map)['sessions'] as List).every(
        (s) => (s as Map)['input_enabled'] != true,
      ),
      isTrue,
    );
    await hostChannel.invokeMethod<void>('stopScreenCapture');
    await wait(() => find.text('未共享').evaluate().isNotEmpty, '停止共享未生效', 8);
    expect(core.info.capabilities.screenCapture, isFalse);
    expect(core.info.capabilities.audioCapture, isFalse);
    final ended = await json.query({'type': 'remote_view_list'});
    expect((ended.data as Map)['sessions'], isEmpty);
    final revoked = await json.query({
      'type': 'remote_view_frame',
      'request': {'session_id': session, 'max_bytes': 700000},
    });
    expect(revoked.ok, isFalse);
    await json.dispatchJson({
      'type': 'remote_view_close',
      'request': {'session_id': session},
    });
    await host.stop();
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
