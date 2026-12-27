import 'dart:io';

import 'package:cet_app/features/terminal/direct/documents.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dev.cet.cet_app/documents');
  for (final name in [
    '中文.bin',
    null,
    '../secret',
    r'C:\test',
    'network-failed',
  ]) {
    test('系统文件上传不会保留临时副本 · $name', () async {
      late File staged;
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        expect(call.method, 'pickUpload');
        staged = File((call.arguments as Map)['path']);
        await staged.writeAsBytes([0, 168, 255, 47]);
        return name;
      });
      addTearDown(
        () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      var calls = 0;
      final result = withUploadDocument((src, remote) async {
        calls++;
        expect(remote, name);
        expect(await src.readAsBytes(), [0, 168, 255, 47]);
        if (name == 'network-failed') throw StateError('disconnected');
      });
      if (name == null || name == '中文.bin') {
        await result;
      } else {
        await expectLater(
          result,
          name == 'network-failed' ? throwsStateError : throwsFormatException,
        );
      }
      expect(calls, name == '中文.bin' || name == 'network-failed' ? 1 : 0);
      expect(staged.parent.existsSync(), isFalse);
    });
  }
}
