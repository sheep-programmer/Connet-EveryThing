import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cet_app/design/tokens.dart';
import 'package:cet_app/services/health_feed.dart';
import 'package:cet_app/services/temporary_link.dart';
import 'package:cet_app/services/web_skin.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('浏览器工作区与原生应用使用相同配色，取件页内嵌相同的样式与标志', () {
    final skins = webSkin.split('@media(prefers-color-scheme:dark)');
    expect(skins, hasLength(2));
    for (final (index, c) in [CetPalette.light, CetPalette.dark].indexed) {
      final colors = {
        'canvas': c.surfaceBase,
        'paper': c.surfaceRaised,
        'inset': c.surfaceSunken,
        'edge': c.borderSubtle,
        'rule': c.borderStrong,
        'ink': c.textPrimary,
        'sub': c.textMuted,
        'accent': c.brand,
        'soft': c.brandSoft,
        'on': c.onBrand,
        'ok': c.good,
        'error': c.critical,
      };
      for (final e in colors.entries) {
        final rgb = e.value.toARGB32().toRadixString(16).substring(2);
        expect(
          skins[index].replaceAll('#fff;', '#ffffff;'),
          contains('--${e.key}:#$rgb'),
          reason: e.key,
        );
      }
    }
    final pickup = File('../scripts/studio/receive.html').readAsStringSync();
    expect(pickup, contains(webSkin.trim()));
    expect(pickup, contains(webBrand));
    expect(pickup, contains(webTransfer));
  });

  final python = Platform.environment['CET_BROWSER_PYTHON'];
  test(
    '浏览器实测一次性取件、监控断开、加密取件和窄屏主题',
    () async {
      Future<TemporaryLink> open({NodeLoad Function()? health}) async {
        final host = await TemporaryLink.open(
          data: health == null ? Uint8List.fromList([1, 2, 3]) : Uint8List(0),
          name: 'report.bin',
          lifetime: const Duration(minutes: 2),
          public: false,
          allowed: () async => true,
          health: health,
        );
        addTearDown(host.close);
        return host;
      }

      final file = await open();
      final live = await open(
        health: () => const NodeLoad(18.5, 47.25, 9.75, 3),
      );
      final uri = file.link;
      final proc = await Process.start(python!, [
        '-B',
        '../scripts/qa/check-sharing-ui.py',
      ]);
      addTearDown(() => proc.kill());
      final output = utf8.decoder.bind(proc.stdout).join();
      final errors = utf8.decoder.bind(proc.stderr).join();
      proc.stdin.writeln(
        jsonEncode({'file': uri.toString(), 'live': live.link.toString()}),
      );
      await proc.stdin.close();
      final result = await proc.exitCode.timeout(const Duration(seconds: 55));
      final report = (await errors)
          .replaceAll(uri.fragment, '[hidden]')
          .replaceAll(live.link.fragment, '[hidden]');
      expect(result, 0, reason: report);
      expect(await output, contains('PASS sharing'));
      expect(file.claimed, isTrue);
    },
    skip: python == null,
    timeout: const Timeout(Duration(minutes: 1)),
  );
}
