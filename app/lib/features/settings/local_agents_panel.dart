import 'package:flutter/material.dart';

import '../../ai/ai_client.dart';
import '../../ai/local_agents.dart';
import '../../design/tokens.dart';
import '../../design/widgets/term.dart';

/// 设置里的「本机 AI 工具」：点一下才检测。能用的服务会给出「用这个服务」，
/// 密钥只在选用时交给 AI 助手，界面只显示「已读取」，从不显示内容。
class LocalAgentsPanel extends StatefulWidget {
  const LocalAgentsPanel({
    super.key,
    required this.loadFiles,
    required this.onUseService,
  });

  /// 检测时才调用：读本机文件。返回 null 表示当前平台读不到（网页版）。
  final Future<LocalFiles?> Function() loadFiles;

  /// 用户选了「用这个服务」：把地址、模型、协议和密钥交给 AI 助手。
  final void Function(AiServiceChoice service) onUseService;

  @override
  State<LocalAgentsPanel> createState() => _LocalAgentsPanelState();
}

class _LocalAgentsPanelState extends State<LocalAgentsPanel> {
  LocalAgentReport? _report;
  bool _checked = false;

  Future<void> _check() async {
    final files = await widget.loadFiles();
    if (!mounted) return;
    setState(() {
      _checked = true;
      _report = files == null ? null : probeLocalAgents(files);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            TermAction('检测本机', onTap: () => _check()),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                '读取 Claude Code 和 Codex 的配置与登录状态，选用服务后才使用密钥。',
                style: context.text.bodySmall?.copyWith(color: c.textMuted),
              ),
            ),
          ],
        ),
        if (_checked) ...[
          const SizedBox(height: 12),
          if (_report == null)
            Text(
              '网页版不能读取本机配置，请在桌面应用里检测。',
              style: context.text.bodyMedium?.copyWith(color: c.warning),
            )
          else ...[
            _claudeCard(context, _report!.claude),
            const SizedBox(height: 10),
            _codexCard(context, _report!.codex),
          ],
        ],
      ],
    );
  }

  Widget _card(BuildContext context, String title, List<Widget> lines) {
    final c = context.cet;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.surfaceSunken,
        borderRadius: BorderRadius.circular(context.metrics.radiusMd),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: context.text.titleSmall),
          const SizedBox(height: 6),
          ...lines,
        ],
      ),
    );
  }

  Widget _line(BuildContext context, String text, {Color? color}) => Padding(
    padding: const EdgeInsets.only(top: 3),
    child: Text(
      text,
      style: context.text.bodySmall?.copyWith(
        color: color ?? context.cet.textSecondary,
      ),
    ),
  );

  Widget _claudeCard(BuildContext context, ClaudeReport r) {
    final c = context.cet;
    final status = !r.installed
        ? '未安装'
        : r.loggedIn
        ? '已登录（${r.authSource == 'env' ? '环境变量' : '凭据文件'}）'
        : '已安装，未登录';
    final canUse = r.installed && r.model != null && r.apiKey != null;
    return _card(context, 'Claude Code', [
      _line(context, status, color: r.loggedIn ? c.good : c.textSecondary),
      _line(context, '接口：Anthropic 消息接口（和 Claude Code 相同）'),
      _line(context, '服务地址：${r.baseUrl ?? '默认 api.anthropic.com'}'),
      if (r.model != null)
        _line(context, '模型：${r.model}')
      else
        _line(
          context,
          '没有设置模型，请在 Claude Code 的设置里配 ANTHROPIC_MODEL。',
          color: c.warning,
        ),
      if (r.apiKey != null)
        _line(
          context,
          r.bearerAuth ? '令牌：已读取（Bearer）' : '密钥：已读取（x-api-key）',
          color: c.good,
        )
      else if (r.installed)
        _line(
          context,
          '只有登录、没有 API 密钥时，AI 助手用不了这个服务（Claude 登录令牌不能直接调用接口）。',
          color: c.warning,
        ),
      const SizedBox(height: 8),
      if (canUse)
        TermAction(
          '用这个服务',
          tone: ActionTone.primary,
          onTap: () => widget.onUseService(
            AiServiceChoice(
              endpoint: r.baseUrl ?? 'https://api.anthropic.com',
              model: r.model!,
              protocol: AiProtocol.anthropicMessages,
              apiKey: r.apiKey,
              bearerAuth: r.bearerAuth,
            ),
          ),
        ),
    ]);
  }

  Widget _codexCard(BuildContext context, CodexReport r) {
    final c = context.cet;
    final custom = r.custom;
    final status = !r.installed
        ? '未安装'
        : r.loggedIn
        ? '已登录（auth 文件）'
        : '已安装，未登录';
    return _card(context, 'Codex', [
      _line(context, status, color: r.loggedIn ? c.good : c.textSecondary),
      if (custom != null) ...[
        _line(context, '自定义服务：${custom.displayName}', color: c.textPrimary),
        if (custom.baseUrl != null) _line(context, '地址：${custom.baseUrl}'),
        if (custom.model != null) _line(context, '模型：${custom.model}'),
        _line(
          context,
          '接口：${_protocolName(custom.protocol)}（${custom.wireApi ?? '未写明'}）',
        ),
        if (custom.envKey != null)
          _line(
            context,
            custom.envKeySet
                ? '密钥 ${custom.envKey}：已读取'
                : '密钥变量 ${custom.envKey} 未设置，需要密钥时请在设置里手动填写。',
            color: custom.envKeySet ? c.good : c.warning,
          )
        else if (custom.apiKey != null)
          _line(context, '密钥：已从配置文件读取', color: c.good),
        const SizedBox(height: 8),
        if (custom.protocol == null)
          _line(context, '这个服务的接口类型认不出来，AI 助手不能直接用。', color: c.warning)
        else if (custom.baseUrl != null && custom.model != null)
          TermAction(
            '用这个服务',
            tone: ActionTone.primary,
            onTap: () => widget.onUseService(
              AiServiceChoice(
                endpoint: custom.baseUrl!,
                model: custom.model!,
                protocol: custom.protocol!,
                apiKey: custom.apiKey,
              ),
            ),
          ),
      ],
    ]);
  }

  static String _protocolName(AiProtocol? p) => switch (p) {
    AiProtocol.openaiChat => 'OpenAI chat 接口',
    AiProtocol.openaiResponses => 'OpenAI Responses 接口',
    AiProtocol.anthropicMessages => 'Anthropic 消息接口',
    null => '未知接口',
  };
}
