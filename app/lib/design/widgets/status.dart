import 'package:flutter/material.dart';

import '../../data/models.dart';
import '../tokens.dart';

/// 语义状态：永远「颜色 + 图标 + 文字」三者并用（docs/12 3.3）。
enum StatusLevel { good, warning, serious, critical, info, neutral }

extension StatusLevelX on StatusLevel {
  Color color(CetPalette c) => switch (this) {
    StatusLevel.good => c.good,
    StatusLevel.warning => c.warning,
    StatusLevel.serious => c.serious,
    StatusLevel.critical => c.critical,
    StatusLevel.info => c.info,
    StatusLevel.neutral => c.textMuted,
  };

  /// 文字与图标共用按亮度选好的状态色。
  Color textColor(CetPalette c, Brightness brightness) => color(c);

  /// 纯文本场景（命令面板）里的字形：✓ 正常 · ▲ 警告 · ◆ 严重 · ✕ 危急 · ● 信息 · ○ 无状态
  String get glyph => switch (this) {
    StatusLevel.good => '✓',
    StatusLevel.warning => '▲',
    StatusLevel.serious => '◆',
    StatusLevel.critical => '✕',
    StatusLevel.info => '●',
    StatusLevel.neutral => '○',
  };

  IconData get icon => switch (this) {
    StatusLevel.good => Icons.check_circle_rounded,
    StatusLevel.warning => Icons.warning_amber_rounded,
    StatusLevel.serious => Icons.error_outline_rounded,
    StatusLevel.critical => Icons.cancel_rounded,
    StatusLevel.info => Icons.info_outline_rounded,
    StatusLevel.neutral => Icons.circle_rounded,
  };
}

StatusLevel levelOf(Severity s) => switch (s) {
  Severity.info => StatusLevel.info,
  Severity.good => StatusLevel.good,
  Severity.warning => StatusLevel.warning,
  Severity.serious => StatusLevel.serious,
  Severity.critical => StatusLevel.critical,
};

/// 状态标签：图标 + 文字 + 颜色三重编码。默认是淡色底的小药丸，
/// 表格里用 [bare] 只留图标和文字。
class StatusChip extends StatelessWidget {
  const StatusChip({
    super.key,
    required this.level,
    required this.label,
    this.compact = false,
    this.bare = false,
  });

  final StatusLevel level;
  final String label;
  final bool compact;

  /// 去掉底色，只留图标和文字（表格里用）
  final bool bare;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final b = Theme.of(context).brightness;
    final color = level.color(c);
    final fg = level.textColor(c, b);
    final style = context.text.labelMedium?.copyWith(
      color: fg,
      fontSize: compact ? 11.5 : 12,
      height: 1.2,
      fontWeight: FontWeight.w500,
    );
    return Semantics(
      label: label,
      child: ExcludeSemantics(
        child: Container(
          padding: bare
              ? EdgeInsets.zero
              : EdgeInsets.symmetric(
                  horizontal: compact ? 7 : 9,
                  vertical: compact ? 2 : 3,
                ),
          decoration: bare
              ? null
              : BoxDecoration(
                  color: color.withValues(alpha: 0.13),
                  borderRadius: BorderRadius.circular(99),
                ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(level.icon, size: compact ? 12 : 13, color: fg),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  label,
                  style: style,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 中性小标签（隔离级别、角色等）：淡色底，没有边框。
class Tag extends StatelessWidget {
  const Tag(
    this.label, {
    super.key,
    this.icon,
    this.color,
    this.filled = false,
  });
  final String label;
  final IconData? icon;
  final Color? color;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final fg = color ?? c.textSecondary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: fg.withValues(alpha: filled ? 0.16 : 0.09),
        borderRadius: BorderRadius.circular(context.metrics.radiusXs),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 12, color: fg),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(
              label,
              style: context.text.labelMedium?.copyWith(
                color: fg,
                fontSize: 11.5,
                height: 1.2,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class StatusDot extends StatelessWidget {
  const StatusDot({
    super.key,
    required this.color,
    this.size = 8,
    this.ring = false,
  });
  final Color color;
  final double size;
  final bool ring;

  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    decoration: BoxDecoration(
      color: ring ? Colors.transparent : color,
      shape: BoxShape.circle,
      border: ring ? Border.all(color: color, width: 1.5) : null,
    ),
  );
}
