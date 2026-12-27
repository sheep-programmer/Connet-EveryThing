import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'ai_client.dart';

/// 桌面版的 HTTP 实现：本机网关、局域网或中转服务。
///
/// 超时分成三段：建立连接、等响应头、读响应体。任何一段卡住都不能让
/// AI 面板永远停在「思考中」——面板没有取消按钮，用户只能重启应用。
AiTransport createAiTransport({
  Duration connectTimeout = const Duration(seconds: 10),
  Duration responseTimeout = const Duration(minutes: 3),
  Duration bodyTimeout = const Duration(minutes: 3),
}) => _IoTransport(
  connectTimeout: connectTimeout,
  responseTimeout: responseTimeout,
  bodyTimeout: bodyTimeout,
);

class _IoTransport implements AiTransport {
  const _IoTransport({
    this.connectTimeout = const Duration(seconds: 10),
    this.responseTimeout = const Duration(minutes: 3),
    this.bodyTimeout = const Duration(minutes: 3),
  });

  final Duration connectTimeout;
  final Duration responseTimeout;
  final Duration bodyTimeout;

  @override
  Future<Map<String, dynamic>> post(
    Uri url,
    Map<String, dynamic> body,
    Map<String, String> headers,
  ) async {
    final client = HttpClient()..connectionTimeout = connectTimeout;
    try {
      final request = await _within(
        client.postUrl(url),
        connectTimeout,
        '连接模型服务',
      );
      request.headers.contentType = ContentType.json;
      headers.forEach(request.headers.set);
      request.write(jsonEncode(body));
      final response = await _within(
        request.close(),
        responseTimeout,
        '等待模型服务响应',
      );
      final text = await _within(
        response.transform(utf8.decoder).join(),
        bodyTimeout,
        '读取模型服务响应',
      );
      if (response.statusCode != 200) {
        throw AiError('模型服务返回 ${response.statusCode}：${_errorText(text)}');
      }
      final decoded = jsonDecode(text);
      if (decoded is! Map) throw const AiError('模型服务返回的不是 JSON 对象');
      return Map<String, dynamic>.from(decoded);
    } on AiError {
      rethrow;
    } on TimeoutException {
      // _within 已把超时换成 AiError；这里兜底 HttpClient 自身抛出的超时。
      throw const AiError('模型服务响应超时，请检查网络或稍后重试');
    } on SocketException catch (e) {
      throw AiError('连不上模型服务：${e.message}');
    } on HttpException catch (e) {
      throw AiError('模型服务出错：${e.message}');
    } on FormatException {
      throw const AiError('模型服务返回的内容不是有效的 JSON');
    } finally {
      client.close(force: true);
    }
  }

  static Future<T> _within<T>(
    Future<T> future,
    Duration limit,
    String stage,
  ) async {
    try {
      return await future.timeout(limit);
    } on TimeoutException {
      throw AiError('$stage超时，请检查网络或稍后重试');
    }
  }

  static String _errorText(String text) {
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map && decoded['error'] is Map) {
        final message = (decoded['error'] as Map)['message'];
        if (message is String) return message;
      }
    } on FormatException {
      // 不是 JSON 就原样截断显示
    }
    return text.length > 200 ? '${text.substring(0, 200)}…' : text;
  }
}
