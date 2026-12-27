import 'ai_client.dart';

/// 网页版：浏览器里不能直接连本机或局域网的模型服务，明确说明，而不是假装在工作。
///
/// 参数与桌面版保持一致，调用方不必按平台写两套；网页版没有真实请求，
/// 所以超时设置在这里不起作用。
AiTransport createAiTransport({
  Duration connectTimeout = const Duration(seconds: 10),
  Duration responseTimeout = const Duration(minutes: 3),
  Duration bodyTimeout = const Duration(minutes: 3),
}) => const _Unavailable();

class _Unavailable implements AiTransport {
  const _Unavailable();

  @override
  Future<Map<String, dynamic>> post(
    Uri url,
    Map<String, dynamic> body,
    Map<String, String> headers,
  ) async {
    throw const AiError('网页版不能直接连接模型服务，请在桌面应用里使用 AI 助手');
  }
}
