import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cet_app/features/terminal/terminal_pack.dart';
import 'package:cet_app/features/terminal/direct/bundle.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('扩展只接受数据、可读主题和需确认的单行片段', () {
    final p = TerminalPack.parse(TerminalPack.sample);
    expect(p.keywords, contains('READY'));
    expect(p.shortcuts, contains('工作目录'));
    for (final changes in [
      {'script': 'x'},
      {'dark': '#DDDDDD'},
      {'light': '#020202'},
      {
        'snippets': {'a': 'x\ny'},
      },
      {'name': '\u202E'},
    ]) {
      expect(
        () => TerminalPack.parse(
          jsonEncode({...jsonDecode(TerminalPack.sample) as Map, ...changes}),
        ),
        throwsFormatException,
      );
    }
  });
  test('ZIP、tar.gz 可由系统解压，文件夹与二进制内容一致', () async {
    final tmp = Directory.systemTemp.createTempSync('cet-archive-');
    addTearDown(() => tmp.delete(recursive: true));
    final content = Uint8List.fromList(List.generate(5001, (i) => i % 251));
    final entries = <BundleEntry>[
      (path: 'demo', bytes: null),
      (path: 'demo/name.bin', bytes: content),
    ];
    for (final zip in [true, false]) {
      final b = packFiles(entries, zip: zip);
      expect((await unpackFiles(b)).last.bytes, content);
      if (Platform.isMacOS || Platform.isLinux) {
        final file = File('${tmp.path}/demo.${zip ? "zip" : "tar.gz"}')
          ..writeAsBytesSync(b);
        final result = await Process.run(
          zip ? 'unzip' : 'tar',
          zip
              ? ['-p', file.path, 'demo/name.bin']
              : ['-xOzf', file.path, 'demo/name.bin'],
          stdoutEncoding: null,
        );
        expect(result.exitCode, 0, reason: result.stderr.toString());
        expect(result.stdout, content);
      }
    }
  });
  test('归档禁止回退、符号链接类型和损坏的校验内容', () async {
    for (final name in [
      '/etc',
      'C:/data',
      '../escape',
      'a//b',
      'file/../hidden',
      'logs/CON',
      'data/a.',
    ]) {
      expect(
        () => packFiles([(path: name, bytes: Uint8List(0))], zip: true),
        throwsFormatException,
      );
    }
    final blob = packFiles([
      (path: 'a', bytes: Uint8List.fromList([37])),
    ], zip: true);
    final crc = Uint8List.fromList(blob);
    crc[31] ^= 1;
    await expectLater(unpackFiles(crc), throwsFormatException);
    final link = Uint8List.fromList(blob);
    link[32 + 41] = 0xa0;
    await expectLater(unpackFiles(link), throwsFormatException);
  });
}
