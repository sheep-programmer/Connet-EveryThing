import 'package:flutter/material.dart';

import '../../data/models.dart';
import '../format.dart';
import '../tokens.dart';
import 'press_feedback.dart';
import 'risk_badge.dart';
import 'status.dart';

String _hms(DateTime t) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
}

/// 事件行：时间、状态图标、标题与说明、风险、相对时间。
class EventLine extends StatelessWidget {
  const EventLine(
    this.event, {
    super.key,
    this.dense = false,
    this.onTap,
    this.showSubtitle = true,
  });
  final ActivityEvent event;
  final bool dense;
  final VoidCallback? onTap;
  final bool showSubtitle;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final lvl = levelOf(event.severity);
    final color = lvl == StatusLevel.info ? c.textSecondary : lvl.color(c);
    final small = context.text.bodySmall;

    Widget buildRow(bool narrow) => Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(_hms(event.time), style: small?.copyWith(color: c.textMuted)),
        const SizedBox(width: 8),
        Container(
          padding: const EdgeInsets.all(4),
          decoration: BoxDecoration(
            color: color.withValues(alpha: .1),
            shape: BoxShape.circle,
          ),
          child: Icon(lvl.icon, size: 14, color: color),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text.rich(
            TextSpan(
              children: [
                TextSpan(text: event.title, style: context.text.bodyLarge),
                if (showSubtitle && event.subtitle != null)
                  TextSpan(
                    text: '  ${event.subtitle}',
                    style: small?.copyWith(color: c.textMuted),
                  ),
              ],
            ),
          ),
        ),
        if (event.risk != null && !dense && !narrow) ...[
          const SizedBox(width: 8),
          RiskBadge(event.risk!, compact: true, size: 14),
        ],
        if (!narrow) ...[
          const SizedBox(width: 8),
          Text(fmtAgo(event.time), style: small?.copyWith(color: c.textMuted)),
        ],
      ],
    );

    return Semantics(
      button: onTap != null,
      onTap: onTap,
      label:
          '${fmtAgo(event.time)}，${event.title}${event.subtitle != null ? '，${event.subtitle}' : ''}',
      child: ExcludeSemantics(
        child: PressFeedback(
          onTap: onTap,
          pressedScale: 1,
          builder: (context, s) => Container(
            padding: EdgeInsets.symmetric(
              vertical: dense ? 5 : 10,
              horizontal: 2,
            ),
            decoration: BoxDecoration(
              color: s.pressed
                  ? context.cet.textPrimary.withValues(alpha: 0.09)
                  : (s.hovered || s.focused
                        ? context.cet.textPrimary.withValues(alpha: 0.05)
                        : Colors.transparent),
              borderRadius: BorderRadius.circular(6),
            ),
            // 窄容器里去掉风险徽标和相对时间，避免挤爆一行
            child: LayoutBuilder(
              builder: (context, box) => buildRow(box.maxWidth < 520),
            ),
          ),
        ),
      ),
    );
  }
}
