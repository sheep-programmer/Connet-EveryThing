import 'dart:convert';
import 'dart:io';

import 'package:cet_app/services/access_desk.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final lib = Platform.environment['CET_DESK_LIB'];
  final python = Platform.environment['CET_BROWSER_PYTHON'];
  test(
    '浏览器操作本机接入中心的只读目录与允许新建的目录',
    () async {
      final dir = await Directory.systemTemp.createTemp('cet-browser-');
      addTearDown(() => dir.delete(recursive: true));
      final read = await dir.createTemp('read');
      final write = await dir.createTemp('write');
      await File('${read.path}/notes.txt')
          .writeAsString('testing\npassword=temporary-example');
      await File('${read.path}/SKILL.md').writeAsString('skill');
      final nested = await Directory('${read.path}/project').create();
      await File('${nested.path}/status.txt').writeAsString('ready');
      final service = AccessDesk(libraryPath: lib);
      addTearDown(service.stop);
      await service.start([
        (name: 'read', path: read.path, create: false),
        (name: 'write', path: write.path, create: true),
      ]);
      final proc = await Process.start(python!, [
        '-B',
        '../scripts/qa/check-studio.py',
        '--access',
      ]);
      addTearDown(() => proc.kill());
      final output = utf8.decoder.bind(proc.stdout).join();
      final errors = utf8.decoder.bind(proc.stderr).join();
      proc.stdin.writeln(
        jsonEncode({'base': service.origin, 'token': service.bearer}),
      );
      await proc.stdin.close();
      final code = await proc.exitCode.timeout(const Duration(seconds: 35));
      expect(
        code,
        0,
        reason: (await errors).replaceAll(service.bearer, '[hidden]'),
      );
      expect(await output, contains('PASS CET admin'));
      expect(await File('${write.path}/added.txt').readAsString(), 'approved');
      expect(await File('${read.path}/added.txt').exists(), isFalse);
    },
    timeout: const Timeout(Duration(seconds: 45)),
    skip: python == null || lib == null,
  );
}
