import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/app_state.dart';
import '../../core/pairing.dart';
import '../../data/models.dart';
import '../../features/compute/capsule_dialog.dart';
import '../../features/pairing/pair_invite_dialog.dart';
import '../format.dart';
import '../theme.dart';
import '../tokens.dart';
import 'cute_icons.dart';
import 'term.dart';
import 'risk_badge.dart';

class ApprovalCard extends StatefulWidget {
  const ApprovalCard({
    super.key,
    required this.request,
    required this.onApprove,
    required this.onReject,
    this.compact = false,
    this.initiallyCollapsed = false,
  });

  final ApprovalRequest request;
  final VoidCallback onApprove;
  final VoidCallback onReject;
  final bool compact;
  final bool initiallyCollapsed;

  @override
  State<ApprovalCard> createState() => _ApprovalCardState();
}

/// 动作 → 色块里的图标，让人一眼认出是什么类型的请求。
CuteKind _kindOf(String action) => switch (action) {
  'remote_view_open' => CuteKind.devices,
  'remote_input_enable' => CuteKind.settings,
  'terminal_open' => CuteKind.terminal,
  'app_launch' => CuteKind.add,
  'app_ui_act' => CuteKind.compute,
  _ => CuteKind.shield,
};

class _ApprovalCardState extends State<ApprovalCard> {
  Timer? _timer;
  bool _expanded = false;
  bool _busy = false;
  late bool _collapsed = widget.initiallyCollapsed;

  @override
  void initState() {
    super.initState();
    _startTimer();
  }

  /// 只在这一条审批真的还在倒计时时每秒重绘；过期后定时器立即停掉，
  /// 否则卡片即使一直留在列表里也会永久占用一个每秒唤醒。
  void _startTimer() {
    _timer?.cancel();
    if (_left == Duration.zero) return;
    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      setState(() {});
      if (_left == Duration.zero) timer.cancel();
    });
  }

  @override
  void didUpdateWidget(covariant ApprovalCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.request.id != widget.request.id) {
      _collapsed = widget.initiallyCollapsed;
      _expanded = false;
    }
    if (oldWidget.request.expiresAt != widget.request.expiresAt) _startTimer();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Duration get _left {
    final d = widget.request.expiresAt.difference(DateTime.now());
    return d.isNegative ? Duration.zero : d;
  }

  Future<void> _approve() async {
    if (_busy) return;
    final requestId = widget.request.id;
    setState(() => _busy = true);
    final ok = await confirmWithBiometrics(
      context,
      reason: widget.request.risk == Risk.l4
          ? '请确认身份，批准本次高风险操作'
          : '批准 ${widget.request.who} 的请求',
      longPress: widget.request.risk == Risk.l4,
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (ok && requestId == widget.request.id && _left > Duration.zero) {
      HapticFeedback.mediumImpact();
      widget.onApprove();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final r = widget.request;
    final who = r.params['requester_name'] ?? r.who;
    final target = context.repo.nodeById(r.targetNode)?.name ?? r.targetNode;
    final left = _left;
    final expired = left == Duration.zero;
    final live = context.repo.coreInfo.isLive;
    final capsule = live && isCapsuleApproval(r);
    final invitation = live && isPairInviteApproval(r);
    final secret = capsule || invitation;
    final riskColor = c.risk[r.risk.level];
    final action = switch (r.action) {
      'remote_view_open' => '查看屏幕与系统声音',
      'remote_input_enable' => '请求键鼠控制',
      'terminal_open' => '打开终端会话',
      'app_launch' => '启动应用',
      'app_ui_act' => '操作应用界面',
      _ => r.action,
    };
    final title = Row(
      children: [
        CuteGlyph(_kindOf(r.action), color: riskColor, size: 18),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                action,
                maxLines: _collapsed ? 1 : null,
                overflow: _collapsed ? TextOverflow.ellipsis : null,
                style: context.text.titleSmall,
              ),
              const SizedBox(height: 3),
              Text(
                '$who → $target',
                maxLines: _collapsed ? 1 : null,
                overflow: _collapsed ? TextOverflow.ellipsis : null,
                style: context.text.bodySmall,
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            RiskBadge(r.risk, compact: true, size: 14),
            const SizedBox(height: 3),
            Text(
              expired ? '已过期' : fmtClock(left),
              style: monoStyle(
                context,
                size: 11,
                color: expired || left.inSeconds < 30
                    ? c.critical
                    : c.textMuted,
              ),
            ),
          ],
        ),
        if (widget.initiallyCollapsed) ...[
          const SizedBox(width: 6),
          Icon(
            _collapsed
                ? Icons.chevron_right_rounded
                : Icons.expand_more_rounded,
            size: 17,
            color: c.textMuted,
          ),
        ],
      ],
    );
    Widget fact(String label, String value, {Color? tone}) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 48,
            child: Text(
              label,
              style: context.text.bodySmall?.copyWith(color: c.textMuted),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: context.text.bodyMedium?.copyWith(
                color: tone ?? c.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );
    final dense = widget.compact || context.windowClass.isCompact;
    return Container(
      margin: EdgeInsets.only(bottom: dense ? 4 : 8),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: _collapsed ? Colors.transparent : c.surfaceBase,
        borderRadius: BorderRadius.circular(context.metrics.radiusMd),
        border: Border.all(
          color: _collapsed ? Colors.transparent : c.borderStrong,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Material(
            type: MaterialType.transparency,
            child: InkWell(
              onTap: widget.initiallyCollapsed
                  ? () => setState(() => _collapsed = !_collapsed)
                  : null,
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: _collapsed ? 3 : 12,
                  vertical: dense ? 8 : 12,
                ),
                child: title,
              ),
            ),
          ),
          if (!_collapsed) ...[
            const Divider(),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (r.fromNode.isNotEmpty &&
                      r.fromNode != r.who &&
                      r.fromNode != r.targetNode)
                    fact('来源', r.fromNode),
                  fact('对象', r.target),
                  fact('理由', '“${r.reason}”', tone: c.textSecondary),
                  fact(
                    '影响',
                    r.impact,
                    tone: r.risk.level >= 3 ? riskColor : null,
                  ),
                  if (secret)
                    Text(
                      capsule
                          ? capsuleApprovalNotice
                          : pairInviteApprovalNotice,
                    ),
                  if (_expanded)
                    Container(
                      margin: const EdgeInsets.symmetric(vertical: 5),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: c.surfaceSunken,
                        borderRadius: BorderRadius.circular(
                          context.metrics.radiusSm,
                        ),
                      ),
                      child: SelectableText(
                        [
                          'tool: ${r.tool}',
                          if (r.fromNode.isNotEmpty) 'from: ${r.fromNode}',
                          for (final entry in r.params.entries)
                            '${entry.key}: ${entry.value}',
                          'request: ${r.id}',
                        ].join('\n'),
                        style: monoStyle(context, size: 11),
                      ),
                    ),
                  const SizedBox(height: 5),
                  Text(
                    '仅此一次 · 超时自动拒绝 · 请求方提供的理由不可信',
                    style: context.text.labelSmall,
                  ),
                ],
              ),
            ),
            const Divider(),
            Padding(
              padding: const EdgeInsets.all(8),
              child: Wrap(
                spacing: 6,
                runSpacing: 5,
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  TermAction(
                    _expanded ? '收起细节' : '技术细节',
                    dense: true,
                    onTap: () => setState(() => _expanded = !_expanded),
                  ),
                  TermAction(
                    '拒绝',
                    tone: ActionTone.danger,
                    hint: 'n',
                    onTap: expired || _busy ? null : widget.onReject,
                  ),
                  TermAction(
                    capsule
                        ? '在分享舱面板批准'
                        : invitation
                        ? '批准并显示邀请短码'
                        : live
                        ? '批准 · 本机确认'
                        : r.risk == Risk.l4
                        ? '长按批准'
                        : '批准 · 生物识别',
                    hint: 'y',
                    tone: ActionTone.primary,
                    onTap: expired || _busy
                        ? null
                        : capsule
                        ? () => showCapsuleDialog(context, approvalId: r.id)
                        : invitation
                        ? () => showPairInviteDialog(context, approvalId: r.id)
                        : _approve,
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

Future<bool> confirmWithBiometrics(
  BuildContext context, {
  required String reason,
  bool longPress = false,
}) async {
  if (context.repo.coreInfo.isLive) {
    return await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('本机操作确认'),
            content: Text(reason),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('确认'),
              ),
            ],
          ),
        ) ??
        false;
  }
  final res = await showDialog<bool>(
    context: context,
    barrierDismissible: true,
    builder: (_) => _BiometricDialog(reason: reason, longPress: longPress),
  );
  return res ?? false;
}

class _BiometricDialog extends StatefulWidget {
  const _BiometricDialog({required this.reason, required this.longPress});
  final String reason;
  final bool longPress;

  @override
  State<_BiometricDialog> createState() => _BiometricDialogState();
}

class _BiometricDialogState extends State<_BiometricDialog>
    with SingleTickerProviderStateMixin {
  late final AnimationController _hold =
      AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 800),
      )..addStatusListener((s) {
        if (s == AnimationStatus.completed) _done();
      });
  bool _ok = false;

  void _done() {
    if (_ok) return;
    setState(() => _ok = true);
    HapticFeedback.heavyImpact();
    Future.delayed(const Duration(milliseconds: 450), () {
      if (mounted) Navigator.of(context).pop(true);
    });
  }

  @override
  void dispose() {
    _hold.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 340),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('验证身份', style: context.text.titleLarge),
              const SizedBox(height: 6),
              Text(
                widget.reason,
                textAlign: TextAlign.center,
                style: context.text.bodyMedium,
              ),
              const SizedBox(height: 20),
              GestureDetector(
                onTap: widget.longPress ? null : _done,
                // 按下即开始计时，松手或移出就回退，不用等系统的长按判定时间
                onTapDown: widget.longPress ? (_) => _hold.forward() : null,
                onTapUp: widget.longPress
                    ? (_) {
                        if (!_ok) _hold.reverse();
                      }
                    : null,
                onTapCancel: widget.longPress
                    ? () {
                        if (!_ok) _hold.reverse();
                      }
                    : null,
                child: AnimatedBuilder(
                  animation: _hold,
                  builder: (_, _) => SizedBox(
                    width: 84,
                    height: 84,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        SizedBox.expand(
                          child: CircularProgressIndicator(
                            value: _ok ? 1 : _hold.value,
                            strokeWidth: 4,
                            color: _ok ? c.good : c.brand,
                            backgroundColor: c.borderSubtle,
                          ),
                        ),
                        Icon(
                          _ok ? Icons.check_rounded : Icons.fingerprint_rounded,
                          size: 44,
                          color: _ok ? c.good : c.brand,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Text(
                _ok
                    ? '已验证'
                    : (widget.longPress
                          ? '按住图标 0.8 秒'
                          : '点击图标，模拟 Face ID / 指纹'),
                style: context.text.bodySmall,
              ),
              const SizedBox(height: 16),
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('取消'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
