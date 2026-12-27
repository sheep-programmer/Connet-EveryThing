import 'dart:async';
import 'dart:convert';

import 'package:cet_app/ai/acp/acp_rpc.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _flush() => Future<void>.delayed(Duration.zero);

void main() {
  late StreamController<String> input;
  late List<Map<String, dynamic>> written;

  setUp(() {
    input = StreamController<String>();
    written = [];
  });

  tearDown(() async {
    if (!input.isClosed) await input.close();
  });

  AcpRpc rpcWith({
    AcpRequestHandler? onRequest,
    AcpNotificationHandler? onNotification,
    void Function(String line)? onBadLine,
  }) => AcpRpc(
    input: input.stream,
    output: (json) => written.add(Map<String, dynamic>.from(jsonDecode(json) as Map)),
    onRequest: onRequest,
    onNotification: onNotification,
    onBadLine: onBadLine,
  );

  void reply(Object id, Map<String, dynamic> body) =>
      input.add(jsonEncode({'jsonrpc': '2.0', 'id': id, ...body}));

  test('request 写出 JSON-RPC 2.0 消息，回复按编号交回调用方', () async {
    final rpc = rpcWith();
    final future = rpc.request('ping', params: {'a': 1});
    final sent = written.single;
    expect(sent['jsonrpc'], '2.0');
    expect(sent['method'], 'ping');
    expect(sent['params'], {'a': 1});
    reply(sent['id']! as Object, {'result': {'ok': true}});
    expect(await future, {'ok': true});
    await rpc.close();
  });

  test('error 回复变成 AcpRpcError，带上 agent 给的错误码', () async {
    final rpc = rpcWith();
    final future = rpc.request('session/new');
    reply(written.single['id']! as Object, {
      'error': {'code': -32602, 'message': '参数不对'},
    });
    await expectLater(
      future,
      throwsA(
        isA<AcpRpcError>()
            .having((e) => e.code, 'code', -32602)
            .having((e) => e.message, 'message', '参数不对'),
      ),
    );
    await rpc.close();
  });

  test('两个并发请求各自拿到自己的回复', () async {
    final rpc = rpcWith();
    final first = rpc.request('a');
    final second = rpc.request('b');
    final ids = {for (final m in written) m['method']: m['id']};
    // 故意倒着回：后发的先回。
    reply(ids['b']! as Object, {'result': {'who': 'b'}});
    reply(ids['a']! as Object, {'result': {'who': 'a'}});
    expect(await first, {'who': 'a'});
    expect(await second, {'who': 'b'});
    await rpc.close();
  });

  test('通知（没有 id）交给 onNotification，不回复', () async {
    final seen = <String>[];
    final rpc = rpcWith(
      onNotification: (method, params) => seen.add('$method:${params['x']}'),
    );
    input.add(jsonEncode({
      'jsonrpc': '2.0',
      'method': 'session/update',
      'params': {'x': 7},
    }));
    await _flush();
    expect(seen, ['session/update:7']);
    expect(written, isEmpty);
    await rpc.close();
  });

  test('agent 发来的请求由 onRequest 处理，结果原样回复', () async {
    final rpc = rpcWith(
      onRequest: (method, params) async {
        expect(method, 'session/request_permission');
        return {'outcome': 'ok'};
      },
    );
    input.add(jsonEncode({
      'jsonrpc': '2.0',
      'id': 42,
      'method': 'session/request_permission',
      'params': <String, dynamic>{},
    }));
    await _flush();
    expect(written.single, {
      'jsonrpc': '2.0',
      'id': 42,
      'result': {'outcome': 'ok'},
    });
    await rpc.close();
  });

  test('没有处理函数时，agent 的请求回 -32601', () async {
    final rpc = rpcWith();
    input.add(jsonEncode({
      'jsonrpc': '2.0',
      'id': 9,
      'method': 'fs/read_text_file',
      'params': <String, dynamic>{},
    }));
    await _flush();
    final error = written.single['error'] as Map;
    expect(written.single['id'], 9);
    expect(error['code'], AcpRpcError.methodNotFound);
    await rpc.close();
  });

  test('onRequest 抛出的 AcpRpcError 变成 error 回复', () async {
    final rpc = rpcWith(
      onRequest: (method, params) async {
        throw const AcpRpcError(AcpRpcError.invalidParams, '未知的会话');
      },
    );
    input.add(jsonEncode({
      'jsonrpc': '2.0',
      'id': 3,
      'method': 'session/request_permission',
      'params': <String, dynamic>{},
    }));
    await _flush();
    final error = written.single['error'] as Map;
    expect(error['code'], AcpRpcError.invalidParams);
    expect(error['message'], '未知的会话');
    await rpc.close();
  });

  test('解析不了的行交给 onBadLine，后面的消息照常处理', () async {
    final bad = <String>[];
    final rpc = rpcWith(onBadLine: bad.add);
    final future = rpc.request('ping');
    input.add('这不是 JSON');
    input.add('');
    reply(written.single['id']! as Object, {'result': <String, dynamic>{}});
    expect(await future, isEmpty);
    expect(bad, ['这不是 JSON']);
    await rpc.close();
  });

  test('超时的请求以 AcpRpcError 失败，晚到的回复被忽略', () async {
    final rpc = rpcWith();
    final future = rpc.request('initialize', timeout: const Duration(milliseconds: 10));
    await expectLater(future, throwsA(isA<AcpRpcError>()));
    // 晚到的回复不应该抛错或影响之后的请求。
    reply(written.single['id']! as Object, {'result': <String, dynamic>{}});
    final next = rpc.request('again');
    reply(written.last['id']! as Object, {'result': {'n': 2}});
    expect(await next, {'n': 2});
    await rpc.close();
  });

  test('通道结束时，还在等的请求全部失败，rpc 标记为已关闭', () async {
    final rpc = rpcWith();
    final future = rpc.request('session/prompt');
    await input.close();
    await expectLater(future, throwsA(isA<AcpRpcError>()));
    expect(rpc.isClosed, isTrue);
    expect(await rpc.closed, isNotEmpty);
  });

  test('关闭后再发请求直接失败，通知静默忽略', () async {
    final rpc = rpcWith();
    await rpc.close();
    await expectLater(rpc.request('ping'), throwsA(isA<AcpRpcError>()));
    rpc.notify('session/cancel');
    expect(written, isEmpty);
  });

  test('notify 只写出没有 id 的消息', () async {
    final rpc = rpcWith();
    rpc.notify('session/cancel', params: {'sessionId': 's1'});
    expect(written.single, {
      'jsonrpc': '2.0',
      'method': 'session/cancel',
      'params': {'sessionId': 's1'},
    });
    await rpc.close();
  });
}
