import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cet_app/core/live_operations.dart';
import 'package:cet_app/core/remote_core.dart';
import 'package:cet_app/core/pair_join.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/features/pairing/join_with_code_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

final _suffix = Platform.isWindows ? '.exe' : '';
final _cet = File('../target/debug/cet$_suffix').absolute.path;
final _cetd = File('../target/debug/cetd$_suffix').absolute.path;

ProcessResult _ok([String stdout = '']) => ProcessResult(1, 0, stdout, '');
ProcessResult _fail(String stderr) => ProcessResult(1, 1, '', stderr);

class _Recorder {
  _Recorder(this.respond);
  final ProcessResult Function(String exe, List<String> args) respond;
  final calls = <List<String>>[];

  Future<ProcessResult> call(String exe, List<String> args) async {
    calls.add([exe, ...args]);
    return respond(exe, args);
  }
}

class _Joiner implements ConnectionJoiner {
  _Joiner({this.can = true, this.error});
  final bool can;
  final Object? error;
  final loaded = <(String, String?)>[];

  @override
  bool get canJoinConnections => can;

  @override
  Future<void> joinConnections(String configFile, {String? label}) async {
    if (error != null) throw error!;
    loaded.add((configFile, label));
  }
}

void main() {
  group('short code helpers', () {
    test('normalize and validate mirror the Rust core', () {
      expect(normalizeShortCode(' abcd-efgh '), 'ABCDEFGH');
      expect(isValidShortCode('abcd-efgh'), isTrue);
      expect(isValidShortCode('ABCDEFGH'), isTrue);
      // 0/O/1/I/L are not in the alphabet; length must be exactly 8.
      expect(isValidShortCode('ABCD-EFG0'), isFalse);
      expect(isValidShortCode('ABCD-EFGL'), isFalse);
      expect(isValidShortCode('ABCD-EFG'), isFalse);
      expect(isValidShortCode('ABCD-EFGHJ'), isFalse);
      expect(isValidShortCode(''), isFalse);
      expect(formatShortCode('abcdefgh'), 'ABCD-EFGH');
      expect(formatShortCode('ab'), 'AB');
    });
  });

  group('PairJoinService', () {
    test('passes the exact CLI contract without a shell', () async {
      final run = _Recorder((_, _) => _ok());
      final result = await PairJoinService(run: run.call).join(
        executable: ' /bin/cet ',
        code: 'abcd-efgh',
        peerFile: '/host/mesh-address.json',
        keyFile: '/me/client.key',
        outputDir: '/me/paired',
        relayUrl: ' https://relay.example ',
      );
      expect(result.ok, isTrue);
      expect(result.connectionsPath, '/me/paired/connections.json');
      expect(run.calls.single, [
        '/bin/cet',
        'pair',
        '--code',
        'ABCDEFGH',
        '--peer',
        '/host/mesh-address.json',
        '--key',
        '/me/client.key',
        '--output',
        '/me/paired',
        '--relay-url',
        'https://relay.example',
      ]);
    });

    test('omits relay when blank and joins Windows paths correctly', () async {
      final run = _Recorder((_, _) => _ok());
      final result = await PairJoinService(run: run.call).join(
        executable: r'C:\cet\cet.exe',
        code: 'ABCDEFGH',
        peerFile: r'C:\host\mesh-address.json',
        keyFile: r'C:\me\client.key',
        outputDir: r'C:\me\paired',
        relayUrl: '  ',
      );
      expect(run.calls.single, isNot(contains('--relay-url')));
      expect(result.connectionsPath, r'C:\me\paired\connections.json');
    });

    test('rejects bad input before spawning anything', () async {
      final run = _Recorder((_, _) => _ok());
      final service = PairJoinService(run: run.call);
      for (final bad in [
        await service.join(
          executable: '/bin/cet',
          code: 'nope',
          peerFile: '/p',
          keyFile: '/k',
          outputDir: '/o',
        ),
        await service.join(
          executable: 'relative/cet',
          code: 'ABCDEFGH',
          peerFile: '/p',
          keyFile: '/k',
          outputDir: '/o',
        ),
        await service.join(
          executable: '/bin/cet',
          code: 'ABCDEFGH',
          peerFile: 'relative/p.json',
          keyFile: '/k',
          outputDir: '/o',
        ),
        // A leading dash must never be smuggled in as a CLI flag.
        await service.join(
          executable: '/bin/cet',
          code: 'ABCDEFGH',
          peerFile: '/p',
          keyFile: '--output',
          outputDir: '/o',
        ),
      ]) {
        expect(bad.ok, isFalse);
      }
      expect(run.calls, isEmpty);
    });

    test('surfaces a bounded single-line reason on failure', () async {
      final long = 'pairing denied ${'x' * 400}\nsecond line with detail';
      final result =
          await PairJoinService(run: _Recorder((_, _) => _fail(long)).call)
              .join(
                executable: '/bin/cet',
                code: 'ABCDEFGH',
                peerFile: '/p',
                keyFile: '/k',
                outputDir: '/o',
              );
      expect(result.ok, isFalse);
      expect(result.connectionsPath, isNull);
      expect(result.message, startsWith('pairing denied'));
      expect(result.message.length, lessThanOrEqualTo(201));
      expect(result.message, isNot(contains('\n')));
    });

    test('handles launch failure and timeout', () async {
      final missing =
          await PairJoinService(
            run: (_, _) => throw const ProcessException('x', []),
          ).join(
            executable: '/bin/cet',
            code: 'ABCDEFGH',
            peerFile: '/p',
            keyFile: '/k',
            outputDir: '/o',
          );
      expect(missing.ok, isFalse);
      expect(missing.message, contains('无法启动'));

      final slow =
          await PairJoinService(
            run: (_, _) => Completer<ProcessResult>().future,
            deadline: const Duration(milliseconds: 20),
          ).join(
            executable: '/bin/cet',
            code: 'ABCDEFGH',
            peerFile: '/p',
            keyFile: '/k',
            outputDir: '/o',
          );
      expect(slow.ok, isFalse);
      expect(slow.message, contains('超时'));
    });

    test('keygen returns only the public key', () async {
      final run = _Recorder((_, _) => _ok('${'ab' * 32}\n'));
      final result = await PairJoinService(run: run.call)
          .generateKey(executable: '/bin/cet', keyFile: '/me/client.key');
      expect(result.ok, isTrue);
      expect(result.publicKey, 'ab' * 32);
      expect(run.calls.single, ['/bin/cet', 'keygen', '/me/client.key']);
    });
  });

  group('JoinWithCodeDialog', () {
    Future<_Recorder> open(
      WidgetTester tester, {
      ProcessResult Function(String, List<String>)? respond,
      bool supported = true,
    }) async {
      final run = _Recorder(respond ?? (_, _) => _ok('${'cd' * 32}\n'));
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: JoinWithCodeDialog(
              service: PairJoinService(run: run.call),
              supported: supported,
            ),
          ),
        ),
      );
      return run;
    }

    Future<void> fill(WidgetTester tester, {String code = 'abcd-efgh'}) async {
      Future<void> type(String key, String value) async {
        await tester.ensureVisible(find.byKey(ValueKey(key)));
        await tester.enterText(find.byKey(ValueKey(key)), value);
      }

      await type('join-cli', '/bin/cet');
      await type('join-key', '/me/client.key');
      await type('join-peer', '/host/mesh-address.json');
      await type('join-output', '/me/paired');
      await type('join-code', code);
      await tester.pump();
    }

    testWidgets('invalid code is rejected locally', (tester) async {
      final run = await open(tester);
      await fill(tester, code: 'abc');
      await tester.tap(find.byKey(const ValueKey('join-submit')));
      await tester.pump();
      expect(find.textContaining('短码应为 8 位'), findsOneWidget);
      expect(run.calls, isEmpty);
    });

    testWidgets('success shows config command and clears the spent code', (
      tester,
    ) async {
      final run = await open(tester, respond: (_, _) => _ok());
      await fill(tester);
      await tester.tap(find.byKey(const ValueKey('join-submit')));
      await tester.pumpAndSettle();
      expect(run.calls.single, containsAll(['pair', '--code', 'ABCDEFGH']));
      expect(find.byKey(const ValueKey('join-result')), findsOneWidget);
      expect(find.textContaining('配对成功'), findsOneWidget);
      expect(
        find.textContaining('CET_CONNECTIONS=/me/paired/connections.json'),
        findsOneWidget,
      );
      final codeField = tester.widget<TextField>(
        find.byKey(const ValueKey('join-code')),
      );
      expect(codeField.controller!.text, isEmpty);
    });

    testWidgets('failure keeps the form and shows the CLI reason', (
      tester,
    ) async {
      await open(tester, respond: (_, _) => _fail('pairing denied'));
      await fill(tester);
      await tester.tap(find.byKey(const ValueKey('join-submit')));
      await tester.pumpAndSettle();
      expect(find.textContaining('pairing denied'), findsOneWidget);
      expect(find.textContaining('配对成功'), findsNothing);
      final codeField = tester.widget<TextField>(
        find.byKey(const ValueKey('join-code')),
      );
      expect(codeField.controller!.text, 'abcd-efgh');
    });

    testWidgets('keygen shows the public key only', (tester) async {
      final run = await open(tester);
      await tester.enterText(
        find.byKey(const ValueKey('join-cli')),
        '/bin/cet',
      );
      await tester.enterText(
        find.byKey(const ValueKey('join-key')),
        '/me/client.key',
      );
      await tester.ensureVisible(find.byKey(const ValueKey('join-keygen')));
      await tester.tap(find.byKey(const ValueKey('join-keygen')));
      await tester.pumpAndSettle();
      expect(find.text('cd' * 32), findsOneWidget);
      expect(run.calls.single, ['/bin/cet', 'keygen', '/me/client.key']);
    });

    group('hot load', () {
      Future<_Joiner> joined(WidgetTester tester, _Joiner joiner) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(Brightness.dark),
            home: Scaffold(
              body: JoinWithCodeDialog(
                service: PairJoinService(run: (_, _) async => _ok()),
                joiner: joiner,
              ),
            ),
          ),
        );
        final fields = {
          'join-cli': '/bin/cet',
          'join-key': '/me/client.key',
          'join-peer': '/host/mesh-address.json',
          'join-output': '/me/paired',
          'join-code': 'abcd-efgh',
        };
        for (final entry in fields.entries) {
          await tester.ensureVisible(find.byKey(ValueKey(entry.key)));
          await tester.enterText(find.byKey(ValueKey(entry.key)), entry.value);
        }
        await tester.ensureVisible(find.byKey(const ValueKey('join-submit')));
        await tester.tap(find.byKey(const ValueKey('join-submit')));
        await tester.pumpAndSettle();
        return joiner;
      }

      testWidgets('loads the paired config without a restart', (tester) async {
        final joiner = await joined(tester, _Joiner());
        await tester.ensureVisible(find.byKey(const ValueKey('join-label')));
        await tester.enterText(find.byKey(const ValueKey('join-label')), '书房');
        await tester.ensureVisible(find.byKey(const ValueKey('join-load')));
        await tester.tap(find.byKey(const ValueKey('join-load')));
        await tester.pumpAndSettle();
        expect(joiner.loaded.single, ('/me/paired/connections.json', '书房'));
        expect(find.byKey(const ValueKey('join-loaded')), findsOneWidget);
        expect(find.byKey(const ValueKey('join-load')), findsNothing);
        expect(find.textContaining('flutter run'), findsNothing);
      });

      testWidgets('shows a sanitized reason when loading fails', (
        tester,
      ) async {
        await joined(
          tester,
          _Joiner(error: const FileSystemException('/secret/path/token')),
        );
        await tester.ensureVisible(find.byKey(const ValueKey('join-load')));
        await tester.tap(find.byKey(const ValueKey('join-load')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('join-load-error')), findsOneWidget);
        expect(find.textContaining('/secret'), findsNothing);
        // The restart path stays available as a fallback.
        expect(find.textContaining('CET_CONNECTIONS'), findsOneWidget);
      });

      testWidgets('shows a validation reason from the core verbatim', (
        tester,
      ) async {
        await joined(
          tester,
          _Joiner(error: const FormatException('该节点已在连接列表中')),
        );
        await tester.ensureVisible(find.byKey(const ValueKey('join-load')));
        await tester.tap(find.byKey(const ValueKey('join-load')));
        await tester.pumpAndSettle();
        expect(find.textContaining('该节点已在连接列表中'), findsOneWidget);
      });

      testWidgets('falls back to the restart command when unsupported', (
        tester,
      ) async {
        await joined(tester, _Joiner(can: false));
        expect(find.byKey(const ValueKey('join-load')), findsNothing);
        expect(find.textContaining('CET_CONNECTIONS'), findsOneWidget);
      });
    });

    testWidgets('mobile shows an honest unsupported message', (tester) async {
      await open(tester, supported: false);
      expect(find.textContaining('无法启动本地 QUIC 端点进程'), findsOneWidget);
      expect(find.byKey(const ValueKey('join-submit')), findsNothing);
    });
  });

  group('bridge arguments', () {
    // A stand-in executable that records its argv, so we can see exactly what
    // the control panel launches without needing a reachable node.
    Future<List<String>> launchedArgs({required bool lan}) async {
      final temp = await Directory.systemTemp.createTemp('cet-args-');
      addTearDown(() => temp.delete(recursive: true));
      final record = '${temp.path}/argv.txt';
      final fake = File('${temp.path}/fake-cet');
      await fake.writeAsString(
        '#!/bin/sh\nprintf "%s\\n" "\$@" > "$record"\nexit 1\n',
      );
      await Process.run('chmod', ['700', fake.path]);
      await File('${temp.path}/connections.json').writeAsString(
        jsonEncode({
          'version': 1,
          'connections': [
            {
              'transport': 'quic',
              'label': 'n',
              'executable': fake.path,
              'peer_file': 'host-address.json',
              'mesh_key': 'client.key',
              'token_file': 'worker.token',
              if (lan) 'lan': true,
            },
          ],
        }),
      );
      await expectLater(
        openRemoteCore(configFile: '${temp.path}/connections.json'),
        throwsA(isA<Object>()),
      );
      final file = File(record);
      for (var i = 0; i < 50 && !file.existsSync(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      return (await file.readAsString()).trim().split('\n');
    }

    test('lan: true adds --lan before the bridge subcommand', () async {
      final args = await launchedArgs(lan: true);
      expect(args, contains('--lan'));
      expect(args.last, 'rpc-stdio');
      expect(args.indexOf('--lan'), lessThan(args.indexOf('rpc-stdio')));
    }, skip: Platform.isWindows ? 'POSIX shell stub' : false);

    test('discovery stays off unless the connection asks for it', () async {
      expect(await launchedArgs(lan: false), isNot(contains('--lan')));
    }, skip: Platform.isWindows ? 'POSIX shell stub' : false);
  });

  group('real cet/cetd', () {
    final binaries = File(_cet).existsSync() && File(_cetd).existsSync();

    test(
      'short-code join redeems against a live daemon and is one-time',
      () async {
        final temp = await Directory.systemTemp.createTemp('cet-join-');
        addTearDown(() => temp.delete(recursive: true));
        final service = PairJoinService();

        final key = '${temp.path}/client.key';
        final generated = await service.generateKey(
          executable: _cet,
          keyFile: key,
        );
        expect(generated.ok, isTrue, reason: generated.message);
        final publicKey = generated.publicKey!;
        expect(publicKey, matches(RegExp(r'^[0-9a-f]{64}$')));
        // Keys are never overwritten.
        expect(
          (await service.generateKey(executable: _cet, keyFile: key)).ok,
          isFalse,
        );

        final other = await Process.run(_cet, ['keygen', '${temp.path}/o.key']);
        final root = '${temp.path}/host';
        final host = await Process.start(_cetd, [
          '--data-dir',
          root,
          '--listen',
          '127.0.0.1:0',
          '--gateway-listen',
          '127.0.0.1:0',
          '--mesh',
          '--allow-peer',
          (other.stdout as String).trim(),
        ]);
        host.stdout.drain<void>();
        host.stderr.drain<void>();
        addTearDown(() async {
          host.kill();
          await host.exitCode;
        });
        final elapsed = Stopwatch()..start();
        while (!File('$root/mesh-address.json').existsSync() ||
            !File('$root/daemon.json').existsSync()) {
          expect(elapsed.elapsed, lessThan(const Duration(seconds: 25)));
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));

        Future<Map> owner(List<String> args) async {
          final r = await Process.run(_cet, ['--data-dir', root, ...args]);
          expect(r.exitCode, 0, reason: '${r.stderr} ${r.stdout}');
          return (jsonDecode(r.stdout as String) as Map)['data'] as Map;
        }

        final invite = await owner([
          'invite',
          'gui-worker',
          '--peer-id',
          publicKey,
        ]);
        final created = await owner([
          'approve',
          invite['approval_id']! as String,
        ]);
        final code = created['short_code']! as String;

        final output = '${temp.path}/paired';
        final joined = await service.join(
          executable: _cet,
          code: code.toLowerCase(),
          peerFile: '$root/mesh-address.json',
          keyFile: key,
          outputDir: output,
        );
        expect(joined.ok, isTrue, reason: joined.message);
        expect(File(joined.connectionsPath!).existsSync(), isTrue);
        expect(File('$output/worker.token').existsSync(), isTrue);

        // The spent code cannot be replayed, even by the same device.
        final replay = await service.join(
          executable: _cet,
          code: code,
          peerFile: '$root/mesh-address.json',
          keyFile: key,
          outputDir: '${temp.path}/replay',
        );
        expect(replay.ok, isFalse);
        expect(replay.message, contains('denied'));
      },
      skip: binaries ? false : 'cargo build -p cet -p cetd required',
      timeout: const Timeout(Duration(seconds: 90)),
    );
    test(
      'a paired node is hot-loaded; duplicates and dead nodes roll back',
      () async {
        final temp = await Directory.systemTemp.createTemp('cet-hot-');
        addTearDown(() => temp.delete(recursive: true));
        Future<Process> start(String root, List<String> extra) async {
          final p = await Process.start(_cetd, [
            '--data-dir',
            root,
            '--listen',
            '127.0.0.1:0',
            '--gateway-listen',
            '127.0.0.1:0',
            '--tick-ms',
            '250',
            ...extra,
          ]);
          p.stdout.drain<void>();
          p.stderr.drain<void>();
          addTearDown(() async {
            p.kill();
            await p.exitCode;
          });
          final clock = Stopwatch()..start();
          while (!File('$root/daemon.json').existsSync() ||
              (extra.contains('--mesh') &&
                  !File('$root/mesh-address.json').existsSync())) {
            expect(clock.elapsed, lessThan(const Duration(seconds: 25)));
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
          await Future<void>.delayed(const Duration(milliseconds: 500));
          return p;
        }

        // The control panel starts with one local daemon, like a real session.
        final panelRoot = '${temp.path}/panel';
        await start(panelRoot, []);
        final core = await openRemoteCore(
          dataDir: panelRoot,
          pollMs: 250,
        ) as RemoteMeshCore;
        addTearDown(core.dispose);
        expect(core.connections, hasLength(1));

        final service = PairJoinService();
        final key = '${temp.path}/client.key';
        final publicKey = (await service.generateKey(
          executable: _cet,
          keyFile: key,
        )).publicKey!;
        final other = await Process.run(_cet, ['keygen', '${temp.path}/o.key']);
        final hostRoot = '${temp.path}/host';
        final host = await start(hostRoot, [
          '--mesh',
          '--allow-peer',
          (other.stdout as String).trim(),
        ]);

        Future<Map> owner(List<String> args) async {
          final r = await Process.run(_cet, ['--data-dir', hostRoot, ...args]);
          expect(r.exitCode, 0, reason: '${r.stderr} ${r.stdout}');
          return (jsonDecode(r.stdout as String) as Map)['data'] as Map;
        }

        final invite = await owner(['invite', 'hot', '--peer-id', publicKey]);
        final code =
            (await owner([
                  'approve',
                  invite['approval_id']! as String,
                ]))['short_code']!
                as String;
        final output = '${temp.path}/paired';
        final joined = await service.join(
          executable: _cet,
          code: code,
          peerFile: '$hostRoot/mesh-address.json',
          keyFile: key,
          outputDir: output,
        );
        expect(joined.ok, isTrue, reason: joined.message);

        await core.addConnections(joined.connectionsPath!, label: '书房');
        final added = core.connections.where((c) => c.label == '书房').single;
        expect(added.online, isTrue);
        expect(added.transport, 'quic');
        expect(added.role, 'viewer');
        expect(core.connections, hasLength(2));
        expect((await core.snapshot()).nodes, hasLength(2));

        // Same node again: rejected, and nothing leaks into the list.
        await expectLater(
          core.addConnections(joined.connectionsPath!, label: '重复'),
          throwsA(isA<Object>()),
        );
        expect(core.connections, hasLength(2));
        expect(core.connections.where((c) => c.label == '重复'), isEmpty);

        // Host goes away: a new attempt fails and the existing set is intact.
        host.kill();
        await host.exitCode;
        await expectLater(
          core.addConnections(joined.connectionsPath!, label: '掉线'),
          throwsA(isA<Object>()),
        );
        expect(core.connections.where((c) => c.label == '掉线'), isEmpty);
        expect(
          core.connections.where((c) => c.transport == 'daemon').single.online,
          isTrue,
        );

        // Bad config files never touch the live set either.
        await File('${temp.path}/bad.json').writeAsString('{"version":2}');
        await expectLater(
          core.addConnections('${temp.path}/bad.json'),
          throwsA(isA<FormatException>()),
        );
        expect(core.connections, hasLength(2));
      },
      skip: binaries ? false : 'cargo build -p cet -p cetd required',
      timeout: const Timeout(Duration(seconds: 120)),
    );
  });
}
