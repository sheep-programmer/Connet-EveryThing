import 'dart:convert';
import 'dart:io';

import 'package:cet_app/services/desk_peer.dart';

import 'package:cet_app/services/access_desk.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('临时授权过期会释放监听端口和所有授权目录', () async {
    final dir = await Directory.systemTemp.createTemp('cet-expiry-');
    addTearDown(() => dir.delete(recursive: true));
    final desk = AccessDesk(libraryPath: Platform.environment['CET_DESK_LIB']);
    addTearDown(desk.stop);
    await desk.start([
      (name: 'tests', path: dir.path, create: false),
    ], ttl: const Duration(seconds: 1));
    final endpoint = Uri.parse(desk.origin);
    expect(desk.running, isTrue);
    for (int n = 0; n < 50 && desk.running; n++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(desk.running, isFalse);
    expect(desk.roots, isEmpty);
    expect(desk.bearer, isEmpty);
    final check = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      endpoint.port,
    );
    await check.close();
  }, skip: Platform.environment['CET_DESK_LIB'] == null);

  test('上游只允许手动选择的本机 MCP 路径', () {
    for (final endpoint in [
      'https://server.example/mcp',
      'http://localhost:8111/mcp',
      'http://127.0.0.1:8111/other',
      'http://127.0.0.1:8111/mcp?token=secret',
    ]) {
      expect(
        () => DeskPeer('test', Uri.parse(endpoint)),
        throwsFormatException,
      );
    }
  });
  test('本机工作区只接受当前凭据，隔离多目录并遮蔽敏感值', () async {
    final tmp = await Directory.systemTemp.createTemp('cet-desk-');
    addTearDown(() => tmp.delete(recursive: true));
    final ro = await tmp.createTemp('a');
    final rw = await tmp.createTemp('b');
    await File('${ro.path}/notes.txt')
        .writeAsString('sample\npassword=secret-test');
    await File('${ro.path}/SKILL.md').writeAsString('skill');
    await File('${ro.path}/.env').writeAsString('disabled');
    final service = AccessDesk(
      libraryPath: Platform.environment['CET_DESK_LIB'],
    );
    addTearDown(service.stop);
    await service.start([
      (name: 'one', path: ro.path, create: false),
      (name: 'two', path: rw.path, create: true),
    ]);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    var sid = '';
    Future<(int, String)> send(
      String method, {
      String? name,
      Map? args,
      String? token,
      String? origin,
    }) async {
      final req = await client.postUrl(Uri.parse('${service.origin}/mcp'));
      req.headers.contentType = ContentType.json;
      req.headers.set('Authorization', 'Bearer ${token ?? service.bearer}');
      if (sid.isNotEmpty) req.headers.set('Mcp-Session-Id', sid);
      if (origin != null) req.headers.set('Origin', origin);
      req.write(
        jsonEncode({
          'id': 1,
          'jsonrpc': '2.0',
          'method': method,
          'params': {'name': name, 'arguments': args},
        }),
      );
      final r = await req.close();
      sid = r.headers.value('Mcp-Session-Id') ?? sid;
      return (r.statusCode, await utf8.decoder.bind(r).join());
    }

    Future<String> tool(String name, Map args) async {
      final response = await send('tools/call', name: name, args: args);
      expect(response.$1, 200);
      return response.$2;
    }

    final admin = await (await client.getUrl(
      Uri.parse('${service.origin}/admin'),
    )).close();
    expect(admin.statusCode, 200);
    expect(admin.headers.value('cache-control'), contains('no-store'));
    expect(
      admin.headers.value('content-security-policy'),
      contains("frame-ancestors 'none'"),
    );
    final html = await utf8.decoder.bind(admin).join();
    expect(html, contains('本机工作区'));
    expect(html, isNot(contains(service.bearer)));
    expect(html, isNot(contains(ro.path)));
    expect((await send('initialize', token: 'no')).$1, 401);
    expect((await send('initialize', origin: 'https://other.example')).$1, 403);
    expect((await send('initialize')).$2, contains('protocolVersion'));
    expect((await send('tools/list')).$2, contains('read_file'));
    final file = await tool('read_file', {'root': 'one', 'path': 'notes.txt'});
    expect(file, contains('已隐藏'));
    expect(file, isNot(contains('secret-test')));
    expect(await tool('local_skills', {'root': 'one'}), contains('SKILL.md'));
    expect(
      await tool('search_files', {
        'root': 'one',
        'path': '',
        'query': 'sample',
      }),
      contains('notes.txt'),
    );
    for (final path in ['../notes.txt', '.env', '/etc/hosts']) {
      expect(
        await tool('read_file', {'root': 'one', 'path': path}),
        contains('"isError":true'),
      );
    }
    for (final root in ['one', 'two', 'two']) {
      final created = await tool('write_file', {
        'root': root,
        'path': 'new.txt',
        'content': 'ok',
      });
      if (root == 'one') expect(created, contains('"isError":true'));
    }
    expect(File('${ro.path}/new.txt').existsSync(), isFalse);
    expect(File('${rw.path}/new.txt').readAsStringSync(), 'ok');
    if (Platform.isMacOS || Platform.isLinux) {
      final proc = await Process.start(
        'python3',
        ['../scripts/cet-stdio.py'],
        environment: {
          'CET_MCP_URL': '${service.origin}/mcp',
          'CET_MCP_TOKEN': service.bearer,
        },
      );
      final data = proc.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .toList();
      final errors = proc.stderr.transform(utf8.decoder).join();
      for (final req in [
        {'id': 1, 'method': 'initialize'},
        {'method': 'notifications/initialized'},
        {'id': 2, 'method': 'tools/list'},
        {
          'id': 3,
          'method': 'tools/call',
          'params': {
            'name': 'read_file',
            'arguments': {'root': 'one', 'path': 'notes.txt'},
          },
        },
      ]) {
        proc.stdin.writeln(jsonEncode({'jsonrpc': '2.0', ...req}));
      }
      await proc.stdin.close();
      final replies = await data;
      expect(await proc.exitCode, 0, reason: await errors);
      expect(replies.map((e) => jsonDecode(e)['id']), [1, 2, 3]);
      expect(replies.last, contains('已隐藏'));
      expect(replies.join(), isNot(contains(service.bearer)));
    }
    final remote = AccessDesk(
      libraryPath: Platform.environment['CET_DESK_LIB'],
    );
    addTearDown(remote.stop);
    await remote.start([(name: 'project', path: ro.path, create: false)]);
    final peer = DeskPeer(
      'logs',
      Uri.parse('${remote.origin}/mcp'),
      key: remote.bearer,
    );
    await peer.discover();
    expect(peer.offered, contains('read_file'));
    expect(peer.offered, isNot(contains('write_file')));
    service.addPeer(peer, ['read_file']);
    sid = '';
    await send('initialize');
    expect((await send('tools/list')).$2, contains('logs__read_file'));
    expect(
      await tool('logs__read_file', {'root': 'project', 'path': 'notes.txt'}),
      contains('sample'),
    );
    expect(await tool('logs__search_files', {}), contains('未获授权'));
    service.removePeer('logs');
    expect(peer.closed, isTrue);
    sid = '';
    await send('initialize');
    final old = service.bearer;
    await service.revoke('two');
    expect((await send('tools/list', token: old)).$1, 401);
    expect((await send('tools/list')).$1, 404);
    sid = '';
    await send('initialize');
    expect((await send('tools/list')).$2, isNot(contains('write_file')));
    expect(service.history.join(), isNot(contains('secret-test')));
    await service.revoke('one');
    expect(service.running, isFalse);
  }, skip: Platform.environment['CET_DESK_LIB'] == null);
}
