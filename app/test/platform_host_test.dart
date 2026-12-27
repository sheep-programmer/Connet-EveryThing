import 'package:cet_app/platform/platform_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object?> _status({required bool notifications}) => {
  'platform': 'android',
  'state': notifications ? 'stopped' : 'blocked',
  'supported': true,
  'canStart': notifications,
  'canStop': false,
  'capabilities': {
    'notifications': {
      'supported': true,
      'authorized': notifications,
      if (!notifications) 'reasonCode': 'notification_permission_required',
    },
  },
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(platformHostChannelName);

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test(
    'Mac authorization targets only the permission selected by the user',
    () async {
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return {
              'platform': 'macos',
              'state': 'stopped',
              'supported': true,
              'canStart': true,
              'canStop': false,
              'capabilities': <String, Object?>{},
            };
          });
      final host = createPlatformHost(platform: TargetPlatform.macOS);
      expect(calls, isEmpty);
      final status = await host.requestPermissions(
        permission: 'screenRecording',
      );
      expect(status.canStart, isTrue);
      expect(calls.single.method, 'requestPermissions');
      expect(calls.single.arguments, {'permission': 'screenRecording'});
    },
  );

  test(
    'macOS uses the native host channel with the UI data directory',
    () async {
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return {
              'platform': 'macos',
              'state': call.method == 'start' ? 'running' : 'stopped',
              'supported': true,
              'canStart': call.method != 'start',
              'canStop': call.method == 'start',
              'capabilities': {
                'rustQuicHost': {
                  'supported': true,
                  'authorized': call.method == 'start',
                },
              },
            };
          });
      final host = createPlatformHost(platform: TargetPlatform.macOS);
      final before = await host.status();
      expect(before.canStart, isTrue);
      final started = await host.start(
        options: {'dataDir': '/private/ui/core'},
      );
      expect(started.isRunning, isTrue);
      expect(started.capabilities['rustQuicHost']?.usable, isTrue);
      expect((calls[1].arguments as Map)['dataDir'], '/private/ui/core');
      final stopped = await host.stop();
      expect(stopped.state, PlatformHostState.stopped);
      expect(calls.map((call) => call.method), ['status', 'start', 'stop']);
    },
  );

  test(
    'requestPermissions reaches the platform and returns its status',
    () async {
      final calls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call.method);
            return _status(notifications: false);
          });
      final host = createPlatformHost(platform: TargetPlatform.android);
      final status = await host.requestPermissions();
      expect(calls, ['requestPermissions']);
      expect(status.state, PlatformHostState.blocked);
      expect(status.canStart, isFalse);
      expect(status.capabilities['notifications']?.usable, isFalse);
    },
  );

  test('once the user allows it the host becomes startable', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async => _status(notifications: true),
        );
    final status = await createPlatformHost(platform: TargetPlatform.android)
        .status();
    expect(status.canStart, isTrue);
    expect(status.capabilities['notifications']?.usable, isTrue);
  });

  test('a missing channel is reported as unsupported, not thrown', () async {
    final status = await createPlatformHost(platform: TargetPlatform.android)
        .requestPermissions();
    expect(status.isUnsupported, isTrue);
  });

  test('platforms without a host have nothing to request and say so', () async {
    final status = await const UnsupportedPlatformHost(platform: 'linux')
        .requestPermissions();
    expect(status.isUnsupported, isTrue);
  });
}
