import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/core_open_ffi.dart';
import 'package:cet_app/core/core_repository.dart';
import 'package:cet_app/core/remote_core.dart';
import 'package:cet_app/features/compute/share_file.dart';
import 'package:cet_app/services/docker_host.dart';
import 'package:cet_app/services/temporary_link.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ffi_core_test.dart' show findLibrary;

Future<(int, List<int>)> receive(
  Uri uri, {
  String? key,
  bool chunked = false,
}) async {
  final client = HttpClient();
  try {
    final req = await client.postUrl(uri.resolve('/receive'));
    req.headers.set('Authorization', 'Bearer ${key ?? uri.fragment}');
    if (!chunked) req.contentLength = 0;
    final response = await req.close();
    final body = await response.fold<List<int>>([], (a, b) => a..addAll(b));
    return (response.statusCode, body);
  } finally {
    client.close(force: true);
  }
}

void main() {
  Future<TemporaryLink> create({
    Future<bool> Function()? allowed,
    Duration ttl = const Duration(seconds: 30),
  }) async {
    final link = await TemporaryLink.open(
      data: Uint8List.fromList([1, 2, 3]),
      name: '记录.bin',
      public: false,
      lifetime: ttl,
      allowed: allowed ?? () async => true,
    );
    addTearDown(link.close);
    return link;
  }

  test('预览页不带凭据，无凭据不消费，隧道空请求体可用，取件只允许一次', () async {
    final link = await create();
    final uri = link.link;
    expect(uri.host, '127.0.0.1');
    expect(uri.query, isEmpty);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final page = await (await client.getUrl(uri.removeFragment())).close();
    final content = await utf8.decoder.bind(page).join();
    expect(content, isNot(contains(uri.fragment)));
    expect(page.headers.value('cache-control'), contains('no-store'));
    expect((await receive(uri, key: 'wrong')).$1, 403);
    final success = await receive(uri, chunked: true);
    expect(success.$1, 200);
    expect(success.$2, [1, 2, 3]);
    expect((await receive(uri)).$1, 410);
    expect(link.claimed, isTrue);
  });
  test('两个并发领取请求仅一个可取到内容', () async {
    final link = await create(
      allowed: () async {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        return true;
      },
    );
    final uri = link.link;
    final r = await Future.wait([receive(uri), receive(uri)]);
    expect(r.where((v) => v.$1 == 200), hasLength(1));
    expect(r.singleWhere((v) => v.$1 != 200).$2, isEmpty);
  });
  test('取件前复核权限，撤销后不返回文件', () async {
    var permitted = true;
    final link = await create(allowed: () async => permitted);
    final uri = link.link;
    permitted = false;
    final revoked = await receive(uri);
    expect(revoked.$1, 410);
    expect(revoked.$2, isEmpty);
    expect(link.claimed, isFalse);
  });
  test('过期自动关闭，手动撤销可重复执行，禁止无限期分享', () async {
    final link = await create(ttl: const Duration(milliseconds: 100));
    await Future<void>.delayed(const Duration(milliseconds: 220));
    expect(link.closed, isTrue);
    await link.close();
    expect(() => link.link, throwsStateError);
    await expectLater(
      create(ttl: const Duration(minutes: 31)),
      throwsArgumentError,
    );
  });
  test('本机 Rust Pod 文件经分块和摘要校验后才能分享，收回后拒绝取件', () async {
    final dir = await Directory.systemTemp.createTemp('cet-link-unit-');
    final core = await openRustCore(
      mode: 'local',
      dataDir: dir.path,
      tickMs: 0,
      libraryPath: findLibrary(),
    ) as JsonCore;
    final mesh = await openLocalMeshCore(core, pollMs: 10000);
    final repo = await CoreRepository.open(mesh);
    addTearDown(() async {
      repo.dispose();
      await core.dispose();
      await dir.delete(recursive: true);
    });
    Future<Map> send(Map<String, Object?> command) async {
      final r = await repo.execute(command);
      expect(r.ok, isTrue, reason: r.errorMessage);
      return (r.data ?? {}) as Map;
    }

    final pending = await send({
      'type': 'create_pod',
      'node_id': repo.self.id,
      'name': 'file-test',
      'location': 'managed',
      'tier': 't1',
      'quota_gb': 1,
      'net': 'none',
    });
    final p = await send({'type': 'approve', 'id': pending['approval_id']});
    final id = p['pod_id'] as String;
    const file = '测试.txt';
    final message = '文件校验' * 7200;
    await send({
      'type': 'write_file',
      'pod_id': id,
      'path': file,
      'content': message,
    });
    final pod = repo.podById(id)!;
    Future<TemporaryLink> publish() => sharePodFile(
      repo,
      pod,
      file,
      const Duration(minutes: 1),
      cancelled: () => false,
      public: false,
    );
    final link = await publish();
    addTearDown(link.close);
    final r = await receive(link.link);
    expect(r.$1, 200);
    expect(utf8.decode(r.$2), message);
    final second = await publish();
    addTearDown(second.close);
    final url = second.link;
    await send({'type': 'recall_all'});
    expect((await receive(url)).$1, 410);
  }, skip: findLibrary() == null);
  test('容器显示保留缺测状态，特权和挂载容器不显示隔离标记', () {
    final data = {
      'id': 'a' * 64,
      'image': 'alpine',
      'status': 'running',
      'running': true,
      'network': 'none',
      'user': '65534:65534',
      'readonly': true,
      'privileged': false,
      'mounts': 0,
      'binds': 0,
      'drop': ['ALL'],
      'security': ['no-new-privileges'],
      'nano': 500000000,
      'bytes': 67108864,
      'pids': 32,
    };
    final ok = SandboxSample.parse(data, null);
    expect(ok.isolated, isTrue);
    expect(ok.cpu, isNull);
    expect(ok.memory, isNull);
    for (final bad in [
      {'privileged': true},
      {'mounts': 1},
      {'binds': 1},
      {'user': '0'},
      {'network': 'host'},
      {'nano': 0},
    ]) {
      expect(SandboxSample.parse({...data, ...bad}, null).isolated, isFalse);
    }
  });
}
