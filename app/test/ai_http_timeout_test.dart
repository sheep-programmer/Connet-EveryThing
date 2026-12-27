import 'dart:convert';
import 'dart:io';

import 'package:cet_app/ai/ai_client.dart';
import 'package:cet_app/ai/ai_http_io.dart';
import 'package:flutter_test/flutter_test.dart';

/// 卡住的模型服务不能让 AI 面板永远停在「思考中」：无论是等响应头，
/// 还是响应体只发了一半，都必须超时并给出可读错误。
void main() {
  test('响应体发到一半就停住时会超时', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      await utf8.decoder.bind(request).join();
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"choices":');
      await request.response.flush();
      // 故意不关闭响应：模拟网关或模型服务卡在响应体中间。
    });

    final transport = createAiTransport(
      bodyTimeout: const Duration(milliseconds: 200),
    );
    final watch = Stopwatch()..start();
    await expectLater(
      transport.post(
        Uri.parse('http://127.0.0.1:${server.port}/v1/chat/completions'),
        const {},
        const {},
      ),
      throwsA(
        isA<AiError>().having(
          (error) => error.message,
          'message',
          contains('超时'),
        ),
      ),
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
  });

  test('服务一直不回响应头时也会超时', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      await utf8.decoder.bind(request).join();
      // 读完请求后什么都不回，连接保持打开。
    });

    final transport = createAiTransport(
      responseTimeout: const Duration(milliseconds: 200),
    );
    await expectLater(
      transport.post(
        Uri.parse('http://127.0.0.1:${server.port}/v1/chat/completions'),
        const {},
        const {},
      ),
      throwsA(
        isA<AiError>().having(
          (error) => error.message,
          'message',
          contains('超时'),
        ),
      ),
    );
  });
}
