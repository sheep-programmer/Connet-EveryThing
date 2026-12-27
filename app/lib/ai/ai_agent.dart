import 'dart:convert';

import 'ai_client.dart';
import 'cet_toolbox.dart';

const defaultSystemPrompt =
    '你是 CET 的助手，帮用户管理他的设备。你只能通过提供的工具读取信息或请求操作。'
    '启动应用和界面操作都需要本机 owner 批准，你不能自己批准，要如实告诉用户现在是什么状态。'
    '需要在终端里运行命令时，用 terminal_suggest 把命令放进输入框，不要假装已经执行，由用户自己按回车。'
    '回答用中文，简短。';

enum AiStepKind { text, toolCall, toolResult }

/// 对话里的一步，界面按顺序显示：文字回答、工具调用、工具结果。
class AiStep {
  const AiStep.text(this.text)
    : kind = AiStepKind.text,
      toolName = null,
      arguments = null,
      result = null;

  const AiStep.toolCall(this.toolName, this.arguments)
    : kind = AiStepKind.toolCall,
      text = null,
      result = null;

  const AiStep.toolResult(this.toolName, this.result)
    : kind = AiStepKind.toolResult,
      text = null,
      arguments = null;

  final AiStepKind kind;
  final String? text;
  final String? toolName;
  final Map<String, dynamic>? arguments;
  final Object? result;

  bool get isError => result is Map && (result as Map).containsKey('error');
}

/// 一次对话：保存历史，循环「问模型 → 执行工具 → 把结果给模型」，直到模型给出文字回答。
class AiAgent {
  AiAgent({
    required this.client,
    required this.toolbox,
    this.maxSteps = 6,
    this.maxMessages = 80,
    String? systemPrompt,
  }) : _messages = [AiMessage.system(systemPrompt ?? defaultSystemPrompt)];

  /// 当前使用的模型服务。切换服务时只换客户端，对话历史留在原处。
  AiClient client;
  final CetToolbox toolbox;

  /// 一次提问里最多调用模型几次，防止工具一直循环。
  final int maxSteps;

  /// 保留的历史消息上限（不含系统提示）。只按完整轮次从最旧的开始丢弃，
  /// 避免把 assistant 的工具调用和它的 tool 结果拆散。
  final int maxMessages;

  final List<AiMessage> _messages;

  /// 发出一条用户消息，返回这一轮产生的全部步骤；[onStep] 每产生一步就调用一次。
  /// 模型出错时抛出 [AiError]。
  Future<List<AiStep>> send(
    String text, {
    void Function(AiStep step)? onStep,
  }) async {
    _trim();
    _messages.add(AiMessage.user(text));
    // 这一轮固定用开始时的服务；中途切换配置只影响下一句，不会让同一次
    // 问答的工具循环跨到另一个模型上。
    final client = this.client;
    final steps = <AiStep>[];
    void emit(AiStep step) {
      steps.add(step);
      onStep?.call(step);
    }

    for (var round = 0; round < maxSteps; round++) {
      final reply = await client.complete(_messages, toolbox.tools);
      if (reply.toolCalls.isEmpty) {
        final answer = reply.text ?? '';
        _messages.add(AiMessage.assistant(answer));
        emit(AiStep.text(answer));
        return steps;
      }
      _messages.add(
        AiMessage.assistant(reply.text, toolCalls: reply.toolCalls),
      );
      if (reply.text != null) emit(AiStep.text(reply.text!));
      for (final call in reply.toolCalls) {
        emit(AiStep.toolCall(call.name, call.arguments));
        final result = await toolbox.run(call);
        emit(AiStep.toolResult(call.name, result));
        _messages.add(AiMessage.tool(id: call.id, content: jsonEncode(result)));
      }
    }
    throw AiError('AI 连续调用工具超过 $maxSteps 次，已停止。请换个更具体的问题再试。');
  }

  /// 只保留最近若干完整轮次，最老的用户提问之前的内容整段丢弃。
  void _trim() {
    while (_messages.length > maxMessages) {
      final next = _messages.indexWhere((message) => message.role == 'user', 2);
      if (next <= 1) return;
      _messages.removeRange(1, next);
    }
  }

  /// 清空对话（保留系统提示）。
  void reset() => _messages.removeRange(1, _messages.length);
}
