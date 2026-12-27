import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cet_app/core/cluster_operations.dart';
import 'package:cet_app/features/cluster/test_dialog.dart';
import 'package:flutter_test/flutter_test.dart';

ClusterChatRequest _request(Uri endpoint) => ClusterChatRequest(
  endpoint: endpoint,
  token: 'token-for-test',
  body: '{"messages":[]}',
  model: 'm1',
  prompt: 'hi',
);

void main() {
  test(
    'a gateway that stops responding mid-stream fails with a Chinese timeout',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        // Like a real gateway, read the whole request first.
        await request.drain<void>();
        request.response.statusCode = HttpStatus.ok;
        // Server-sent events must leave the server as soon as each one is written.
        request.response.bufferOutput = false;
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
        );
        // Bytes, not write(): the default text codec is latin1 and would reject 你.
        request.response.add(
          utf8.encode('data: {"choices":[{"delta":{"content":"你"}}]}\n\n'),
        );
        await request.response.flush();
        // Then go silent: the client must give up on its own.
      });
      final endpoint = Uri.parse(
        'http://127.0.0.1:${server.port}/v1/chat/completions',
      );
      const transport = HttpClusterTestTransport(
        firstByteTimeout: Duration(seconds: 5),
        idleTimeout: Duration(seconds: 1),
      );

      final chunks = <String>[];
      final failure = Completer<Object>();
      transport
          .send(_request(endpoint))
          .listen(
            chunks.add,
            onError: failure.complete,
            onDone: () => failure.isCompleted
                ? null
                : failure.completeError('stream closed without an error'),
          );

      final error = await failure.future.timeout(const Duration(seconds: 10));
      expect(chunks, ['你']);
      expect(error, isA<ClusterError>());
      expect((error as ClusterError).message, contains('没有继续输出'));
    },
  );
}
