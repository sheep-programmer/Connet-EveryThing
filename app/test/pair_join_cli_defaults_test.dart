import 'dart:io';

import 'package:cet_app/core/bundled_cli.dart';
import 'package:cet_app/core/pair_join.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/features/pairing/join_with_code_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// Also run with --dart-define=CET_BIN='/bundled CET/Contents/MacOS/cet'
// to exercise a usable default in the service and the dialog. Without one,
// an empty executable must still fail closed instead of invoking a shell.
void main() {
  final defaultCli = defaultCetCliPath();

  for (final generate in [true, false]) {
    test(
      '${generate ? 'keygen' : 'join'} uses the helper for a blank executable',
      () async {
        final calls = <List<String>>[];
        final service = PairJoinService(
          run: (executable, arguments) async {
            calls.add([executable, ...arguments]);
            return ProcessResult(1, 0, generate ? '${'ab' * 32}\n' : '', '');
          },
        );
        final result = generate
            ? await service.generateKey(
                executable: '',
                keyFile: '/me/client.key',
              )
            : await service.join(
                executable: ' \t ',
                code: 'ABCD-EFGH',
                peerFile: '/host/mesh-address.json',
                keyFile: '/me/client.key',
                outputDir: '/me/paired',
              );
        expect(result.ok, defaultCli.isNotEmpty, reason: result.message);
        if (defaultCli.isEmpty) {
          expect(calls, isEmpty);
          expect(result.message, contains('CLI 路径'));
        } else {
          expect(calls.single, [
            defaultCli,
            if (generate) ...[
              'keygen',
              '/me/client.key',
            ] else ...[
              'pair',
              '--code',
              'ABCDEFGH',
              '--peer',
              '/host/mesh-address.json',
              '--key',
              '/me/client.key',
              '--output',
              '/me/paired',
            ],
          ]);
          if (generate) {
            expect(result.publicKey, 'ab' * 32);
          } else {
            expect(result.connectionsPath, '/me/paired/connections.json');
          }
        }
      },
    );

    test(
      '${generate ? 'keygen' : 'join'} keeps an explicit executable ahead of the helper',
      () async {
        final calls = <String>[];
        final service = PairJoinService(
          run: (executable, arguments) async {
            calls.add(executable);
            return ProcessResult(1, 0, generate ? '${'cd' * 32}\n' : '', '');
          },
        );
        final result = generate
            ? await service.generateKey(
                executable: ' /custom/cet ',
                keyFile: '/me/client.key',
              )
            : await service.join(
                executable: ' /custom/cet ',
                code: 'ABCD-EFGH',
                peerFile: '/host/mesh-address.json',
                keyFile: '/me/client.key',
                outputDir: '/me/paired',
              );
        expect(result.ok, isTrue, reason: result.message);
        expect(calls, ['/custom/cet']);
      },
    );
  }

  testWidgets('desktop pairing pre-fills the helper CLI path', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(body: JoinWithCodeDialog(service: PairJoinService())),
      ),
    );
    final field = tester.widget<TextField>(
      find.byKey(const ValueKey('join-cli')),
    );
    expect(field.controller!.text, defaultCli);
  });
}
