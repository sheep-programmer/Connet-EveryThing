import 'dart:async';

import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/app/core_dir.dart';
import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/core_repository.dart';
import 'package:cet_app/core/protocol.dart';
import 'package:cet_app/data/models.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/features/pairing/join_with_code_dialog.dart';
import 'package:cet_app/features/settings/settings_page.dart';
import 'package:cet_app/platform/platform_host.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _LiveCore implements JsonCore {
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
    approvals: [],
    events: [],
    endpoints: [],
  );
  @override
  Future<CmdResult> query(Map<String, Object?> query) async =>
      CmdResult.success;
  @override
  Future<CmdResult> dispatch(Command command) async => CmdResult.success;
  @override
  Future<CmdResult> dispatchJson(Map<String, Object?> command) async =>
      CmdResult.success;
  @override
  void pump() {}
  @override
  Future<void> dispose() => controller.close();
}

void main() {
  testWidgets('Android runtime describes native hosting and system consent', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const channel = MethodChannel(platformHostChannelName);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'remoteAccessStatus') {
            return {'screen': false, 'audio': false, 'input': false};
          }
          return {
            'platform': 'android',
            'state': 'stopped',
            'supported': true,
            'canStart': true,
            'canStop': false,
            'capabilities': <String, Object?>{},
          };
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });
    final repo = await CoreRepository.open(_LiveCore());
    addTearDown(repo.dispose);
    await tester.pumpWidget(
      CetScope(
        repo: repo,
        settings: AppSettings(),
        child: MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: const Scaffold(body: SettingsPage()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text('在下方启动手机 QUIC 宿主；用短码完成设备配对，远端查看与控制由你逐次批准。'),
      findsOneWidget,
    );
    expect(find.text('屏幕与系统声音需系统投屏授权，控制需无障碍授权；只采集允许共享的媒体播放。'), findsOneWidget);
    expect(find.textContaining('未启用远程桌面'), findsNothing);
    expect(find.text('让此手机成为被控设备'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant({TargetPlatform.android}));

  testWidgets(
    'Mac settings starts shared host and copies public endpoint without Android controls',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      var running = false;
      var screenAllowed = false;
      var inputAllowed = false;
      final requestedPermissions = <String>[];
      Map? started;
      String? copied;
      const address = '{"id":"public-peer","addrs":[]}';
      const channel = MethodChannel(platformHostChannelName);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'start') {
              started = call.arguments as Map;
              running = true;
            }
            if (call.method == 'stop') running = false;
            if (call.method == 'requestPermissions') {
              final permission =
                  (call.arguments as Map)['permission'] as String;
              requestedPermissions.add(permission);
              if (permission == 'screenRecording') screenAllowed = true;
              if (permission == 'accessibility') inputAllowed = true;
            }
            return {
              'platform': 'macos',
              'state': running ? 'running' : 'stopped',
              'supported': true,
              'canStart': !running,
              'canStop': running,
              'capabilities': {
                'rustQuicHost': {'supported': true, 'authorized': running},
                'screenCapture': {
                  'supported': true,
                  'authorized': screenAllowed,
                },
                'inputInjection': {
                  'supported': true,
                  'authorized': inputAllowed,
                },
              },
              'details': {
                'peerId': 'public-peer',
                'address': running ? address : '',
              },
            };
          });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              copied = (call.arguments as Map)['text'] as String;
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });
      final repo = await CoreRepository.open(_LiveCore());
      addTearDown(repo.dispose);
      await tester.pumpWidget(
        CetScope(
          repo: repo,
          settings: AppSettings(),
          child: MaterialApp(
            theme: buildTheme(Brightness.dark),
            home: const Scaffold(body: SettingsPage()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('屏幕录制'), findsOneWidget);
      expect(find.text('辅助功能'), findsOneWidget);
      expect(
        requestedPermissions,
        isEmpty,
        reason: 'permission prompts require a click',
      );
      expect(
        started,
        isNull,
        reason: 'opening Settings must not start listening',
      );
      final start = find.text('启动宿主');
      expect(start, findsOneWidget);
      await tester.ensureVisible(start);
      await tester.tap(start);
      await tester.pumpAndSettle();
      expect(started?['dataDir'], defaultCoreDataDir());
      expect(find.text('移动宿主'), findsNothing);
      expect(find.text('网络绑定'), findsNothing);
      expect(find.text('授予通知权限'), findsNothing);
      expect(find.text(address), findsOneWidget);
      final copy = find.text('复制地址');
      await tester.ensureVisible(copy);
      await tester.tap(copy);
      await tester.pumpAndSettle();
      expect(copied, address);
      final screenPermission = find.text('授予屏幕录制权限');
      await tester.ensureVisible(screenPermission);
      await tester.tap(screenPermission);
      await tester.pumpAndSettle();
      expect(requestedPermissions, ['screenRecording']);
      final inputPermission = find.text('授予辅助功能权限');
      await tester.ensureVisible(inputPermission);
      await tester.tap(inputPermission);
      await tester.pumpAndSettle();
      expect(requestedPermissions, ['screenRecording', 'accessibility']);
      expect(
        running,
        isTrue,
        reason: 'media permissions do not gate file/PTY hosting',
      );
      final stop = find.text('停止');
      await tester.ensureVisible(stop);
      await tester.tap(stop);
      await tester.pumpAndSettle();
      expect(running, isFalse);
    },
    variant: TargetPlatformVariant({TargetPlatform.macOS}),
  );

  testWidgets('设置里的跨设备连接直接打开短码加入向导', (tester) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final repo = await CoreRepository.open(_LiveCore());
    addTearDown(repo.dispose);
    await tester.pumpWidget(
      CetScope(
        repo: repo,
        settings: AppSettings(),
        child: MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: const Scaffold(body: SettingsPage()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final join = find.text('用短码加入网格');
    await tester.ensureVisible(join);
    await tester.tap(join);
    await tester.pumpAndSettle();
    expect(find.byType(JoinWithCodeDialog), findsOneWidget);
  });
}
