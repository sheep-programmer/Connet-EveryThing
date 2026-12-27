import 'dart:async';

import 'package:crypto/crypto.dart';

import 'dart:convert';
import 'dart:io';

import 'package:cet_app/features/terminal/direct/bundle.dart';

import 'package:cet_app/features/terminal/direct/identities.dart';
import 'package:cet_app/features/terminal/direct/readings.dart';
import 'package:dartssh2/dartssh2.dart';

import 'package:cet_app/features/terminal/direct/direct_backend.dart';
import 'package:cet_app/features/terminal/direct/profiles.dart';
import 'package:cet_app/features/terminal/direct/sftp_io.dart';
import 'package:cet_app/features/terminal/direct/socket_tools.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Book book;
  setUp(() {
    final tmp = Directory.systemTemp.createTempSync('direct-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    book = Book(tmp);
  });
  test('Netcatty CSV ignores secrets and duplicate endpoints', () {
    final batch = importHosts(
      'Groups,Label,Tags,Notes,Hostname/IP,Protocol,Port,Username,Password,KeyPath,Passphrase,Proxy,ProxyJump\r\n'
      'dev,"srv, A",db,unit,example.test,ssh,2222,test,NO_PASSWORD,~/id_key,NO_PASS,socks5://127.0.0.1:1080,qa@bastion:2222\r\n'
      'dev,B,db,,example.test,ssh,2222,test\r\n'
      'dev,D,,,,local',
      [],
    );
    expect(batch.duplicates, 1);
    expect(batch.skipped, 1);
    final h = batch.hosts.single;
    expect(h.name, 'srv, A');
    expect(h.jumps, 'qa@bastion:2222');
    expect(batch.ignoredSecrets, 1);
    book.hosts.add(h);
    book.save();
    expect(book.file.readAsStringSync(), isNot(contains('NO_')));
    expect((Book(book.dir)..load()).hosts.single.keyPath, '~/id_key');
  });
  test(
    'refuses malformed proxy, jump, unsafe child filename and bad ports',
    () {
      for (final s in ['..', 'a/b', '\\evil', '../host', 'C:escape', 'a\nb']) {
        expect(() => checkedName(s), throwsFormatException);
      }
      expect(() => parseProxy('http://me:pwd@proxy:80'), throwsFormatException);
      expect(() => parseJumps('me:pass@hop', 'user'), throwsFormatException);
      expect(() => checkedPort('65536'), throwsFormatException);
    },
  );
  test('Telnet negotiates fragmented NAWS, escaped FF and terminal type', () {
    final replies = <List<int>>[];
    final codec = TelnetCodec(replies.add);
    codec.feed([255, 253]);
    codec.feed([31, 255, 250, 24]);
    codec.feed([1, 255, 240]);
    expect(replies.first, [255, 251, 31]);
    expect(replies[1], [255, 250, 31, 0, 80, 0, 24, 255, 240]);
    expect(codec.feed([65, 255, 255, 66]), [65, 255, 66]);
    expect(replies.last, containsAll(ascii.encode('xterm-256color')));
  });
  test('Telnet socket runs without an SSH server', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final h = Host(
      label: 'Test',
      host: '127.0.0.1',
      port: server.port,
      wire: Wire.telnet,
    );
    final backend = DirectBackend(
      h,
      book,
      (_, _) async => null,
      (_, _, _) async => false,
    );
    final incoming = server.first;
    final id = (await backend.open(
      h.id,
      program: '',
      cols: 70,
      rows: 42,
    )).sessionId!;
    final socket = await incoming;
    addTearDown(socket.destroy);
    socket.add([255, 251, 1, 72, 105]);
    await socket.flush();
    expect(await socket.first.timeout(const Duration(seconds: 4)), [
      255,
      253,
      1,
    ]);
    expect((await backend.read(h.id, id)).bytes, [72, 105]);
    await backend.close(h.id, id);
  });
  test('新建 OpenSSH 密钥已加密，主机库仅登记路径', () async {
    final pub = await generateIdentity(book, 'unit', 'fixture-passphrase');
    final file = File(book.keyFiles['unit']!);
    final pem = file.readAsStringSync();
    expect(SSHKeyPair.isEncryptedPem(pem), isTrue);
    final key = SSHKeyPair.fromPem(pem, 'fixture-passphrase').single;
    expect(pub, contains(base64.encode(key.toPublicKey().encode())));
    expect(book.file.readAsStringSync(), isNot(contains('fixture-passphrase')));
    if (!Platform.isWindows) expect(file.statSync().mode & 63, 0);
    if (Platform.isMacOS) {
      final result = Process.runSync('/usr/bin/ssh-keygen', [
        '-y',
        '-f',
        file.path,
        '-P',
        'fixture-passphrase',
      ]);
      expect(result.exitCode, 0);
      expect(result.stdout.toString(), contains(pub.split(' ')[1]));
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
  final dir = Platform.environment['CET_TERMINAL_LAB'];
  group(
    'isolated SSH service',
    () {
      late List<int> ports;
      setUp(
        () => ports = (jsonDecode(
          File('$dir/ports.json').readAsStringSync(),
        ) as List).cast<int>(),
      );
      Host host([
        Login login = Login.password,
        String hops = '',
        String proxy = '',
      ]) => Host(
        label: 'Lab',
        host: '127.0.0.1',
        port: ports.first,
        user: 'client',
        login: login,
        keyPath: '$dir/identity',
        jumps: hops,
        proxy: proxy,
      );
      Future<String?> secret(Host h, String prompt) async =>
          prompt.contains('口令') ? 'test-key' : 'fixture';
      Future<bool> trust(Host h, String algo, String fp) async =>
          fp.startsWith('SHA256:');
      for (final login in Login.values) {
        test('shell input and resize via ${login.name}', () async {
          final h = host(login);
          final backend = DirectBackend(h, book, secret, trust);
          final opened = await backend.open(
            h.id,
            program: '',
            cols: 90,
            rows: 30,
          );
          expect(opened.error, isNull);
          final id = opened.sessionId!;
          addTearDown(() => backend.close(h.id, id));
          await backend.resize(h.id, id, 100, 40);
          await backend.write(h.id, id, utf8.encode('round-trip\n'));
          var text = '';
          for (int i = 0; i < 100 && !text.contains('echo-round-trip'); i++) {
            await Future<void>.delayed(const Duration(milliseconds: 30));
            text += utf8.decode(
              (await backend.read(h.id, id)).bytes,
              allowMalformed: true,
            );
          }
          expect(text, contains('echo-round-trip'));
          expect(book.pins.length, 1);
        });
      }
      test(
        'untrusted host and changed pin never reach password callback',
        () async {
          var prompts = 0;
          Future<String?> never(Host h, String p) async {
            prompts++;
            return null;
          }

          await expectLater(
            SecureLink.connect(host(), book, never, (_, _, _) async => false),
            throwsA(anything),
          );
          book.pins[host().pin] = 'different';
          await expectLater(
            SecureLink.connect(host(), book, never, trust),
            throwsA(isA<StateError>()),
          );
          expect(prompts, 0);
        },
      );
      test('HTTP CONNECT tunnel reaches the configured SSH host', () async {
        final proxy = File('$dir/proxy-port');
        if (!await proxy.exists()) {
          markTestSkipped('Requires the CONNECT fixture');
          return;
        }
        final p = (await proxy.readAsString()).trim();
        final tunnel = await SecureLink.connect(
          host(Login.password, '', 'http://127.0.0.1:$p'),
          book,
          secret,
          trust,
        );
        expect(tunnel.closed, isFalse);
        await tunnel.close();
      });
      test(
        'Linux readings calculate deltas from isolated SFTP fixtures',
        () async {
          final link = await SecureLink.connect(host(), book, secret, trust);
          addTearDown(link.close);
          final fs = await link.client.sftp();
          addTearDown(fs.close);
          final root = Directory('$dir/sftp/proc');
          Directory('${root.path}/net').createSync(recursive: true);
          final cpu = File('${root.path}/stat');
          final net = File('${root.path}/net/dev');
          cpu.writeAsStringSync('cpu 5 0 0 5 0 0 0 0\n');
          net.writeAsStringSync(' eth0: 1000 0 0 0 0 0 0 0 3000 0\n');
          File('${root.path}/meminfo')
              .writeAsStringSync('MemTotal: 10000 kB\nMemAvailable: 2500 kB\n');
          final sample = Readings.sample(fs);
          await Future<void>.delayed(const Duration(milliseconds: 370));
          cpu.writeAsStringSync('cpu 7 0 0 13 0 0 0 0\n');
          net.writeAsStringSync(' eth0: 2000 0 0 0 0 0 0 0 5000 0\n');
          final output = await sample;
          expect(output.cpu, closeTo(.2, .001));
          expect(output.memory, .75);
          expect(output.rx, greaterThan(0));
          expect(output.tx / output.rx, closeTo(2, .001));
        },
      );
      test('关闭 SSH 会话后监听被释放', () async {
        final direct = DirectBackend(host(), book, secret, trust);
        final session = await direct.open(
          'unit',
          program: '',
          cols: 100,
          rows: 38,
        );
        final ssh = direct.link(session.sessionId)!;
        final t = await ssh.forward(
          TunnelKind.local,
          0,
          '127.0.0.1',
          ports.last,
        );
        final bound = t.handle.port;
        await direct.close('unit', session.sessionId!);
        expect(ssh.closed, isTrue);
        await expectLater(
          Socket.connect('127.0.0.1', bound),
          throwsA(isA<SocketException>()),
        );
      });
      test('SFTP 保存断点，换连接后只向相同的主机和账号续传', () async {
        final one = await SecureLink.connect(host(), book, secret, trust);
        addTearDown(one.close);
        final fs = await one.client.sftp();
        final name = '${newId()}.bin';
        final source = File('$dir/sftp/$name')
          ..writeAsBytesSync(List.generate(1100037, (n) => n % 251));
        final task = await DownloadTicket.create(
          fs,
          one.origin,
          '/$name',
          book.dir,
        );
        addTearDown(task.discard);
        final gate = TransferControl();
        await expectLater(
          task.run(
            Transfer(
              fs,
              control: gate,
              onProgress: (n, _) {
                if (n >= 200000) gate.cancel(keep: true);
              },
            ),
            one.origin,
          ),
          throwsStateError,
        );
        expect(task.done, inInclusiveRange(200000, 250000));
        expect(task.target.existsSync(), isFalse);
        expect(DownloadTicket.pending(one.origin), contains(task));
        final wrong = (
          host: one.origin.host,
          user: 'someone-else',
          fingerprint: one.origin.fingerprint,
        );
        expect(DownloadTicket.pending(wrong), isEmpty);
        await expectLater(task.run(Transfer(fs), wrong), throwsStateError);
        await fs.close();
        await one.close();
        final second = await SecureLink.connect(host(), book, secret, trust);
        addTearDown(second.close);
        final next = await second.client.sftp();
        addTearDown(next.close);
        final start = task.done;
        final offsets = <int>[];
        final digest = await task.run(
          Transfer(next, onProgress: (n, _) => offsets.add(n)),
          second.origin,
        );
        expect(offsets.first, start);
        expect(offsets.last, source.lengthSync());
        expect(await sha256.bind(source.openRead()).first, digest);
        expect(await sha256.bind(task.target.openRead()).first, digest);
        expect(DownloadTicket.pending(one.origin), isEmpty);
        expect(task.scratch.existsSync(), isFalse);
      });
      test('SFTP 检查断点完整性、同名冲突和源文件变化', () async {
        final conn = await SecureLink.connect(host(), book, secret, trust);
        addTearDown(conn.close);
        final fs = await conn.client.sftp();
        addTearDown(fs.close);
        for (final scenario in ['local', 'source', 'target', 'cancel']) {
          final name = newId();
          final src = File('$dir/sftp/$name')
            ..writeAsBytesSync(List.filled(128 * 1024, 11));
          final ticket = await DownloadTicket.create(
            fs,
            conn.origin,
            '/$name',
            book.dir,
          );
          addTearDown(ticket.discard);
          final gate = TransferControl();
          await expectLater(
            ticket.run(
              Transfer(
                fs,
                control: gate,
                onProgress: (n, _) {
                  if (n >= 65536) gate.cancel(keep: scenario != 'cancel');
                },
              ),
              conn.origin,
            ),
            throwsStateError,
          );
          if (scenario != 'cancel') {
            if (scenario == 'local') {
              File('${ticket.scratch.path}/data')
                  .writeAsBytesSync(List.filled(ticket.done, 23));
            }
            if (scenario == 'source') {
              final time = src.lastModifiedSync();
              src.writeAsBytesSync(List.filled(128 * 1024, 55));
              src.setLastModifiedSync(time);
            }
            if (scenario == 'target') {
              ticket.target.writeAsStringSync('retained');
            }
            await expectLater(
              ticket.run(Transfer(fs), conn.origin),
              throwsStateError,
            );
          }
          expect(DownloadTicket.pending(conn.origin), isEmpty);
          expect(ticket.scratch.existsSync(), isFalse);
          if (scenario == 'target') {
            expect(ticket.target.readAsStringSync(), 'retained');
          } else {
            expect(ticket.target.existsSync(), isFalse);
          }
        }
      });
      test('SFTP 文件夹按块下载超过 32 MiB，暂停和取消时不遗留目标', () async {
        final conn = await SecureLink.connect(host(), book, secret, trust);
        addTearDown(conn.close);
        final fs = await conn.client.sftp();
        addTearDown(fs.close);
        final name = newId();
        final parent = Directory('$dir/sftp/$name')..createSync();
        final source = File('${parent.path}/large.bin')..createSync();
        final writer = source.openSync(mode: FileMode.write);
        writer.truncateSync(33 * 1024 * 1024 + 25);
        writer.setPositionSync(33 * 1024 * 1024);
        writer.writeStringSync('CET');
        writer.closeSync();
        File('${parent.path}/empty').createSync();
        final output = book.dir.createTempSync();
        late FolderJob job;
        final paused = Completer<void>();
        int seen = 0;
        job = FolderJob(
          fs,
          progress: (_, bytes) {
            seen = bytes;
            if (bytes > 30000 && !paused.isCompleted) {
              job.control.pause();
              paused.complete();
            }
          },
        );
        final run = job.download('/', [name], output);
        await paused.future;
        final saved = seen;
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(seen, saved);
        job.control.resume();
        final target = await run;
        expect(job.totalBytes, source.lengthSync());
        expect(job.totalItems, 3);
        final copy = File('${target.path}/$name/large.bin');
        expect(
          await sha256.bind(copy.openRead()).first,
          await sha256.bind(source.openRead()).first,
        );
        expect(File('${target.path}/$name/empty').lengthSync(), 0);
        final cancelDest = book.dir.createTempSync();
        job = FolderJob(
          fs,
          progress: (_, bytes) {
            if (bytes > 30000) job.cancelled = true;
          },
        );
        await expectLater(
          job.download('/', [name], cancelDest),
          throwsStateError,
        );
        expect(cancelDest.listSync(), isEmpty);
      }, timeout: const Timeout(Duration(seconds: 90)));
      test('SSH 通道中途断开可恢复；恢复只传输未完成部分', () async {
        final link = await SecureLink.connect(host(), book, secret, trust);
        addTearDown(link.close);
        final fs = await link.client.sftp();
        final src = File('$dir/sftp/${newId()}');
        final f = src.openSync(mode: FileMode.write);
        f.truncateSync(3 * 1024 * 1024 + 39);
        f.closeSync();
        final ticket = await DownloadTicket.create(
          fs,
          link.origin,
          '/${src.uri.pathSegments.last}',
          book.dir,
        );
        addTearDown(ticket.discard);
        var interrupted = false;
        final tx = Transfer(
          fs,
          disconnected: () => link.closed,
          onProgress: (offset, _) {
            if (offset >= 131072 && !interrupted) {
              interrupted = true;
              unawaited(link.close());
            }
          },
        );
        await expectLater(
          ticket.run(tx, link.origin).timeout(const Duration(seconds: 10)),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('已保留下载断点'),
            ),
          ),
        );
        expect(DownloadTicket.pending(link.origin), contains(ticket));
        expect(ticket.done, lessThan(ticket.expected.size));
        final checkpoint = ticket.done;
        final next = await SecureLink.connect(host(), book, secret, trust);
        addTearDown(next.close);
        final sftp = await next.client.sftp();
        addTearDown(sftp.close);
        int? initial;
        final result = await ticket.run(
          Transfer(
            sftp,
            onProgress: (n, _) {
              initial ??= n;
            },
          ),
          next.origin,
        );
        expect(initial, checkpoint);
        expect(result, await sha256.bind(src.openRead()).first);
        expect(result, await sha256.bind(ticket.target.openRead()).first);
      });
      test('SFTP 目录归档、批量下载、冲突保护和解包', () async {
        final link = await SecureLink.connect(host(), book, secret, trust);
        addTearDown(link.close);
        final s = await link.client.sftp();
        addTearDown(s.close);
        final folder = newId();
        await s.mkdir('/$folder');
        final src = File('${book.dir.path}/中文.bin')
          ..writeAsBytesSync(List.generate(25193, (n) => n % 251));
        await Transfer(s).upload(src, '/$folder');
        final job = FolderJob(s);
        for (final suffix in ['zip', 'tar.gz']) {
          final name = '$folder.$suffix';
          await job.archive('/', [folder], name);
          await expectLater(
            job.archive('/', [folder], name),
            throwsA(anything),
          );
          final dest = await job.download('/', [name], book.dir, extract: true);
          expect(
            File('${dest.path}/$folder/中文.bin').readAsBytesSync(),
            src.readAsBytesSync(),
          );
        }
        final direct = await job.download('/', [folder], book.dir);
        expect(
          File('${direct.path}/$folder/中文.bin').readAsBytesSync(),
          src.readAsBytesSync(),
        );
      });
      test('SSH jump and SFTP safe round trip', () async {
        final link = await SecureLink.connect(
          host(Login.password, 'client@127.0.0.1:${ports[1]}'),
          book,
          secret,
          trust,
        );
        addTearDown(link.close);
        expect(book.pins.length, 2);
        final s = await link.client.sftp();
        addTearDown(s.close);
        final tx = Transfer(s);
        final file = File('${book.dir.path}/${newId()}.txt')
          ..writeAsStringSync('hello世界' * 3700);
        final dest = '/${file.uri.pathSegments.last}';
        await tx.upload(file, '/');
        await expectLater(tx.upload(file, '/'), throwsA(anything));
        final output = book.dir.createTempSync();
        await tx.download(dest, output);
        expect(
          output.listSync().whereType<File>().single.readAsBytesSync(),
          file.readAsBytesSync(),
        );
        final old = await tx.readText(dest);
        await tx.saveText(dest, old, '测试');
        expect(await tx.readText(dest), '测试');
        await expectLater(tx.saveText(dest, old, 'conflict'), throwsStateError);
        final cancel = Transfer(s)..cancelled = true;
        final cancelDir = book.dir.createTempSync();
        await expectLater(cancel.download(dest, cancelDir), throwsStateError);
        expect(cancelDir.listSync(), isEmpty);
        await s.remove(dest);
      });
      test(
        'loopback forwards and SOCKS5 proxy reach the isolated service',
        () async {
          final link = await SecureLink.connect(host(), book, secret, trust);
          addTearDown(link.close);
          for (final kind in TunnelKind.values) {
            final t = await link.forward(kind, 0, '127.0.0.1', ports.last);
            expect(t.handle.port, greaterThan(0));
            if (kind == TunnelKind.dynamic) {
              final proxy = await SecureLink.connect(
                host(Login.password, '', 'socks5://127.0.0.1:${t.handle.port}'),
                book,
                secret,
                trust,
              );
              await proxy.close();
            } else {
              final s = await Socket.connect('127.0.0.1', t.handle.port);
              s.add([1, 2, 3]);
              expect(await s.first.timeout(const Duration(seconds: 5)), [
                1,
                2,
                3,
              ]);
              s.destroy();
            }
            await link.stop(t);
            await expectLater(
              Socket.connect('127.0.0.1', t.handle.port),
              throwsA(isA<SocketException>()),
            );
          }
        },
      );
    },
    skip: dir == null
        ? 'Set CET_TERMINAL_LAB for the loopback SSH fixture'
        : false,
  );
}
