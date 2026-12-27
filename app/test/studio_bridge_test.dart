import 'dart:convert';
import 'dart:io';

import 'package:cet_app/services/access_desk.dart';
import 'package:cet_app/services/desk_peer.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final lib = Platform.environment['CET_DESK_LIB'];
  final python = Platform.environment['CET_STUDIO_PYTHON'];
  test('工作台经本机接入中心与标准输入输出客户端通信，撤销后旧凭据不可用', () async {
    final dir = await Directory.systemTemp.createTemp('cet-studio-');
    addTearDown(() => dir.delete(recursive: true));
    final db = '${dir.path}/sample.db';
    final create = await Process.run(python!, [
      '-c',
      'import sqlite3,sys; db=sqlite3.connect(sys.argv[1]); '
          'db.execute("create table items(id, token)"); '
          'db.execute("insert into items values(23, 16)"); db.commit(); db.close()',
      db,
    ]);
    expect(create.exitCode, 0);
    final studio = await Process.start(python, [
      '-B',
      '../scripts/studio/cet_studio.py',
      '--database',
      db,
      '--share-rows',
      '--minutes',
      '1',
    ]);
    addTearDown(() async {
      studio.kill();
      await studio.exitCode;
    });
    final lines = await studio.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .take(4)
        .toList()
        .timeout(const Duration(seconds: 8));
    final peer = DeskPeer(
      'studio',
      Uri.parse(lines[2].split(' ').last),
      key: lines[3].split(' ').last,
    );
    addTearDown(peer.close);
    await peer.discover();
    expect(peer.offered, ['code_diagnostics', 'db_catalog', 'db_rows']);
    final service = AccessDesk(libraryPath: lib);
    addTearDown(service.stop);
    await service.start([(name: 'sample', path: dir.path, create: false)]);
    service.addPeer(peer, ['db_rows', 'code_diagnostics']);
    final key = service.bearer;
    Future<(int, List<String>)> run() async {
      final proc = await Process.start(
        python,
        ['../scripts/cet-stdio.py'],
        environment: {
          'CET_MCP_URL': '${service.origin}/mcp',
          'CET_MCP_TOKEN': key,
        },
      );
      final output = proc.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .toList();
      var id = 0;
      for (final req in [
        {'method': 'initialize'},
        {'method': 'tools/list'},
        for (final call in [
          ('db_rows', {'table': 'items'}),
          ('code_diagnostics', {'language': 'json', 'source': '{'}),
          ('db_catalog', {}),
        ])
          {
            'method': 'tools/call',
            'params': {'name': 'studio__${call.$1}', 'arguments': call.$2},
          },
      ]) {
        proc.stdin.writeln(jsonEncode({'jsonrpc': '2.0', 'id': ++id, ...req}));
      }
      await proc.stdin.close();
      return (await proc.exitCode, await output);
    }

    final (code, replies) = await run();
    expect(code, 0);
    expect(replies, hasLength(5));
    expect(replies[1], isNot(contains('studio__db_catalog')));
    expect(replies[2], contains('23'));
    expect(replies[2], isNot(contains('token')));
    expect(replies[3], contains('语法有误'));
    expect(replies[4], contains('未获授权'));
    service.removePeer('studio');
    expect(peer.closed, isTrue);
    expect((await run()).$1, 1);
  }, skip: python == null || lib == null);
}
