import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../core/cluster_operations.dart';
import '../../core/live_operations.dart';
import '../../data/mesh_repository.dart';
import '../../design/tokens.dart';
import '../../design/widgets/term.dart';

/// 一次令牌申请的结果：直接拿到令牌，或需要本机 owner 先批准。
class ClusterTokenStep {
  const ClusterTokenStep.token(this.token) : approvalId = null;
  const ClusterTokenStep.pending(this.approvalId) : token = null;

  final String? token;
  final String? approvalId;

  bool get pending => approvalId != null;
}

/// 测试对话发出的请求；[token] 只放 Authorization 头，[body] 里不得包含它。
class ClusterChatRequest {
  const ClusterChatRequest({
    required this.endpoint,
    required this.token,
    required this.body,
    required this.model,
    required this.prompt,
  });

  final Uri endpoint;
  final String token;
  final String body;
  final String model;
  final String prompt;
}

abstract interface class ClusterTestTransport {
  Stream<String> send(ClusterChatRequest request);
}

/// 把内核操作、审批与传输层接到测试对话上，测试里可整体替换。
class ClusterTestSupport {
  const ClusterTestSupport({
    required this.issue,
    required this.approve,
    required this.transport,
    this.demo = false,
  });

  final Future<ClusterTokenStep> Function() issue;
  final Future<ClusterTokenStep> Function(String approvalId) approve;
  final ClusterTestTransport transport;

  /// 演示模式：令牌是内存里的演示值，输出明确标注「演示」。
  final bool demo;
}

/// 真实核心的接线：签发 10 分钟、单模型、限速、may_generate 的内存令牌。
ClusterTestSupport clusterTestSupportFor(
  MeshRepository repo, {
  required String modelId,
}) {
  final live = repo.live;
  if (live == null) {
    return ClusterTestSupport(
      demo: true,
      issue: () async => const ClusterTokenStep.token('demo-memory-token'),
      approve: (_) async => const ClusterTokenStep.token('demo-memory-token'),
      transport: const DemoClusterTestTransport(),
    );
  }
  Future<ClusterTokenStep> send(Map<String, Object?> command) async {
    final result = await live.execute(command);
    if (!result.ok) {
      throw ClusterError(result.errorMessage ?? '测试令牌申请失败');
    }
    final data = result.data;
    if (data is Map) {
      final token = data['token'];
      if (token is String && token.isNotEmpty) {
        return ClusterTokenStep.token(token);
      }
      final approvalId = data['approval_id'];
      if (data['status'] == 'pending_approval' &&
          approvalId is String &&
          approvalId.isNotEmpty) {
        return ClusterTokenStep.pending(approvalId);
      }
    }
    throw const ClusterError('核心没有返回测试令牌或审批编号');
  }

  return ClusterTestSupport(
    issue: () => send({
      'type': 'issue_cluster_token',
      'name': '集群测试对话',
      'pod_id': repo.self.id,
      'expires_s': 600,
      'models': [modelId],
      'max_requests_per_minute': 30,
      'max_sensitivity': 'private',
      'may_host': false,
      'may_generate': true,
    }),
    approve: (approvalId) => send({'type': 'approve', 'id': approvalId}),
    transport: const HttpClusterTestTransport(),
  );
}

/// 真实 HTTP 传输：SSE 增量拼出文本；错误按状态码给出中文说明。
class HttpClusterTestTransport implements ClusterTestTransport {
  const HttpClusterTestTransport({
    this.firstByteTimeout = const Duration(seconds: 120),
    this.idleTimeout = const Duration(seconds: 60),
  });

  /// Longest wait for the response headers. A large model may need a while to
  /// prefill before the first token, so this is much longer than the idle limit.
  final Duration firstByteTimeout;

  /// Longest silence allowed between two lines of the stream. A gateway that stops
  /// answering must end the conversation with a message, not spin forever.
  final Duration idleTimeout;

  @override
  Stream<String> send(ClusterChatRequest request) async* {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    try {
      final HttpClientResponse response;
      try {
        final post = await client.postUrl(request.endpoint);
        post.headers.contentType = ContentType.json;
        post.headers.set(
          HttpHeaders.authorizationHeader,
          'Bearer ${request.token}',
        );
        post.write(request.body);
        response = await post.close().timeout(firstByteTimeout);
      } on TimeoutException {
        throw ClusterError('测试对话超时：网关 ${_seconds(firstByteTimeout)} 秒内没有返回响应');
      }
      if (response.statusCode != HttpStatus.ok) {
        throw ClusterError('测试对话失败：HTTP ${response.statusCode}');
      }
      final lines = response
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .timeout(
            idleTimeout,
            onTimeout: (sink) => sink.addError(
              ClusterError('测试对话超时：网关 ${_seconds(idleTimeout)} 秒没有继续输出'),
            ),
          );
      await for (final line in lines) {
        if (!line.startsWith('data:')) continue;
        final payload = line.substring(5).trim();
        if (payload.isEmpty || payload == '[DONE]') continue;
        final Object? decoded;
        try {
          decoded = jsonDecode(payload);
        } on FormatException {
          continue;
        }
        if (decoded is! Map) continue;
        final choices = decoded['choices'];
        if (choices is! List || choices.isEmpty) continue;
        final choice = choices.first;
        if (choice is! Map) continue;
        final delta = choice['delta'] ?? choice['message'];
        if (delta is! Map) continue;
        final content = delta['content'];
        if (content is String && content.isNotEmpty) yield content;
      }
    } finally {
      client.close(force: true);
    }
  }
}

String _seconds(Duration duration) {
  final ms = duration.inMilliseconds;
  return ms % 1000 == 0 ? '${ms ~/ 1000}' : (ms / 1000).toStringAsFixed(1);
}

/// 演示传输：不发网络请求，输出明确标注「演示」。
class DemoClusterTestTransport implements ClusterTestTransport {
  const DemoClusterTestTransport();

  @override
  Stream<String> send(ClusterChatRequest request) async* {
    await Future<void>.delayed(const Duration(milliseconds: 120));
    yield '（演示）测试对话正常，';
    await Future<void>.delayed(const Duration(milliseconds: 120));
    yield '真实模式会在这里流式返回模型输出。';
  }
}

/// 测试对话：令牌只保存在这个 State 里，关闭即丢弃，不写设置、日志或快照。
class TestDialog extends StatefulWidget {
  const TestDialog({
    super.key,
    required this.modelId,
    required this.endpoint,
    required this.issueToken,
    required this.approveToken,
    required this.transport,
    this.demo = false,
  });

  final String modelId;
  final Uri endpoint;
  final Future<ClusterTokenStep> Function() issueToken;
  final Future<ClusterTokenStep> Function(String approvalId) approveToken;
  final ClusterTestTransport transport;
  final bool demo;

  @override
  State<TestDialog> createState() => _TestDialogState();
}

class _TestDialogState extends State<TestDialog> {
  final _prompt = TextEditingController();
  final _output = StringBuffer();
  String? _token;
  String? _approvalId;
  String? _error;
  bool _busy = false;
  bool _sending = false;
  StreamSubscription<String>? _subscription;

  @override
  void dispose() {
    _subscription?.cancel();
    _prompt.dispose();
    // 令牌只在这个 State 里，随页面一起丢弃。
    _token = null;
    super.dispose();
  }

  Future<void> _issue() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final step = await widget.issueToken();
      if (!mounted) return;
      setState(() {
        _busy = false;
        _token = step.token;
        _approvalId = step.approvalId;
      });
    } on ClusterError catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = error.message;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '申请测试令牌失败：$error';
      });
    }
  }

  Future<void> _approve() async {
    final approvalId = _approvalId;
    if (approvalId == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final step = await widget.approveToken(approvalId);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _token = step.token;
        _approvalId = step.approvalId;
      });
    } on ClusterError catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = error.message;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '批准测试令牌失败：$error';
      });
    }
  }

  Future<void> _send() async {
    final token = _token;
    final prompt = _prompt.text.trim();
    if (token == null || prompt.isEmpty || _sending) return;
    _output.clear();
    setState(() {
      _sending = true;
      _error = null;
    });
    final body = jsonEncode({
      'model': widget.modelId,
      'messages': [
        {'role': 'user', 'content': prompt},
      ],
      'stream': true,
    });
    final request = ClusterChatRequest(
      endpoint: widget.endpoint,
      token: token,
      body: body,
      model: widget.modelId,
      prompt: prompt,
    );
    _subscription = widget.transport
        .send(request)
        .listen(
          (chunk) {
            if (!mounted) return;
            setState(() => _output.write(chunk));
          },
          onError: (Object error) {
            if (!mounted) return;
            setState(() {
              _sending = false;
              _error = error is ClusterError ? error.message : '测试对话失败：$error';
            });
          },
          onDone: () {
            if (!mounted) return;
            setState(() => _sending = false);
          },
        );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return AlertDialog(
      title: Row(
        children: [
          const Text('测试对话'),
          if (widget.demo) ...[
            const SizedBox(width: 8),
            Text(
              '演示',
              style: context.text.labelMedium?.copyWith(color: c.brand),
            ),
          ],
        ],
      ),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '签发 10 分钟、单模型、限速、只读生成的内存令牌；令牌不会写入设置或磁盘。',
                style: context.text.bodySmall,
              ),
              const SizedBox(height: 12),
              if (_token == null && _approvalId == null)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TermAction(
                    '申请测试令牌',
                    tone: ActionTone.primary,
                    onTap: _busy ? null : _issue,
                  ),
                )
              else if (_token == null)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('等待本机 owner 批准', style: context.text.titleSmall),
                    const SizedBox(height: 4),
                    Text('审批编号：$_approvalId', style: context.text.bodySmall),
                    const SizedBox(height: 8),
                    TermAction(
                      '本机批准',
                      tone: ActionTone.primary,
                      onTap: _busy ? null : _approve,
                    ),
                  ],
                )
              else ...[
                Text(
                  '测试令牌已就绪（仅保存在内存）',
                  style: context.text.bodySmall?.copyWith(color: c.good),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('cluster-test-prompt'),
                  controller: _prompt,
                  enabled: !_sending,
                  decoration: const InputDecoration(
                    labelText: '测试消息',
                    hintText: '例如：用一句话介绍你自己',
                  ),
                  onSubmitted: (_) => _send(),
                ),
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TermAction(
                    '发送测试消息',
                    tone: ActionTone.primary,
                    onTap: _sending ? null : _send,
                  ),
                ),
                if (_sending) ...[
                  const SizedBox(height: 8),
                  const LinearProgressIndicator(minHeight: 2),
                ],
                if (_output.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Container(
                    key: const ValueKey('cluster-test-output'),
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: c.surfaceSunken,
                      border: Border.all(color: c.borderSubtle),
                    ),
                    child: Text(
                      _output.toString(),
                      style: context.text.bodyMedium,
                    ),
                  ),
                ],
              ],
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(
                  _error!,
                  style: context.text.bodySmall?.copyWith(color: c.critical),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
