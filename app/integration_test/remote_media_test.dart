import 'dart:convert';
import 'dart:typed_data' show Endian;
import 'dart:math' as math;

import 'package:cet_app/features/session/remote_audio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('原生播放器能播放 PCM、拒绝损坏数据并响应停止', (tester) async {
    const channel = MethodChannel('dev.cet.cet_app/remote_media');
    await expectLater(
      channel.invokeMethod<void>('playPcm', {
        'owner': 'native-check',
        'sampleRate': 0,
        'channels': 1,
        'pcm': Uint8List(2),
      }),
      throwsA(isA<PlatformException>()),
    );
    await expectLater(
      channel.invokeMethod<void>('saveScreenshot', {
        'image': Uint8List(0),
        'mimeType': 'image/png',
        'name': 'invalid.png',
      }),
      throwsA(isA<PlatformException>()),
    );
    final bytes = Uint8List(8000 * 2 * 2);
    final view = ByteData.sublistView(bytes);
    for (var i = 0; i < bytes.length ~/ 2; i++) {
      view.setInt16(
        i * 2,
        (math.sin(i * math.pi * 2 * 440 / 8000) * 3000).round(),
        Endian.little,
      );
    }
    final player = RemoteAudioPlayer();
    final playing = player.play(
      RemotePcm.parse({
        'sample_rate': 8000,
        'channels': 1,
        'mime_type': 'audio/pcm;bits=16;endian=little',
        'pcm_base64': base64Encode(bytes),
      }),
    );
    await tester.pump(const Duration(milliseconds: 150));
    await player.stop();
    await playing.timeout(const Duration(seconds: 3));
    await player.stop();
  });
}
