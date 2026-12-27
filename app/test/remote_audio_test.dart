import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:cet_app/features/session/remote_audio.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Map<String, Object> clip() => {
    'sample_rate': 8000,
    'channels': 1,
    'mime_type': 'audio/pcm;bits=16;endian=little',
    'pcm_base64': base64Encode([0, 0, 255, 127]),
  };
  test('PCM validates rate, channel, alignment, MIME and byte limit', () {
    final pcm = RemotePcm.parse(clip());
    expect(pcm.bytes, Uint8List.fromList([0, 0, 255, 127]));
    expect(pcm.peak, 32767);
    for (final bad in [
      {...clip(), 'sample_rate': 0},
      {...clip(), 'channels': 7},
      {
        ...clip(),
        'pcm_base64': base64Encode([1]),
      },
      {...clip(), 'pcm_base64': ''},
      {...clip(), 'mime_type': 'audio/mp3'},
      {...clip(), 'pcm_base64': '***'},
      {...clip(), 'pcm_base64': base64Encode(Uint8List(8 * 1024 * 1024 + 2))},
    ]) {
      expect(() => RemotePcm.parse(bad), throwsFormatException);
    }
  });
  test(
    'native player sends bounded PCM and stops only its own playback',
    () async {
      const channel = MethodChannel('dev.cet.cet_app/remote_media');
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return true;
          });
      final player = RemoteAudioPlayer();
      await player.play(RemotePcm.parse(clip()));
      await player.stop();
      expect(calls.map((c) => c.method), ['playPcm', 'stopAudio']);
      expect(calls.first.arguments['owner'], calls.last.arguments['owner']);
      expect(calls.first.arguments['pcm'], [0, 0, 255, 127]);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    },
  );
  test('native playback failure is propagated', () async {
    const channel = MethodChannel('dev.cet.cet_app/remote_media');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (_) async => throw PlatformException(code: 'audio_failed'),
        );
    await expectLater(
      RemoteAudioPlayer().play(RemotePcm.parse(clip())),
      throwsA(isA<PlatformException>()),
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });
}
