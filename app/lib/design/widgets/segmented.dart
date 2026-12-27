import 'package:flutter/material.dart';

import '../tokens.dart';

class SegOption<T> {
  const SegOption(
    this.value,
    this.label, {
    this.icon,
    this.enabled = true,
    this.disabledHint,
    this.shortLabel,
  });
  final T value;
  final String label;
  final IconData? icon;

  /// 窄屏上用的短标签。四个隔离级别各带一句中文时，整条分段控件在手机上
  /// 比屏幕还宽；短标签让它仍然是一条能一眼扫完的选择器，完整说明交给下面
  /// 那行提示文字。
  final String? shortLabel;

  /// 不可用时显示成灰色且不能点（例如这台设备不支持某个隔离级别）
  final bool enabled;
  final String? disabledHint;
}

/// 分段选择器：凹下去的底槽里，选中项是浮起的白块（macOS 分段控件的样子）。
/// 自绘以保证各平台一致、中文标签不被压窄。
class CetSegmented<T> extends StatelessWidget {
  const CetSegmented({
    super.key,
    required this.options,
    required this.selected,
    required this.onChanged,
    this.semanticLabel,
  });

  final List<SegOption<T>> options;
  final T selected;
  final ValueChanged<T> onChanged;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    // 手机上按短标签排版：这条控件是「一眼选一个」的，不是用来说明概念的。
    final compact = context.windowClass.isCompact;
    return Semantics(
      label: semanticLabel,
      container: true,
      child: Container(
        padding: const EdgeInsets.all(2),
        decoration: BoxDecoration(
          color: c.textPrimary.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(context.metrics.radiusSm + 2),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final option in options)
              _Segment(
                option: option,
                compact: compact,
                selected: option.value == selected,
                onTap: () => onChanged(option.value),
              ),
          ],
        ),
      ),
    );
  }
}

class _Segment<T> extends StatelessWidget {
  const _Segment({
    required this.option,
    required this.selected,
    required this.onTap,
    this.compact = false,
  });
  final SegOption<T> option;
  final bool selected;
  final bool compact;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final m = context.metrics;
    final enabled = option.enabled;
    final fg = !enabled
        ? c.disabledText
        : (selected ? c.textPrimary : c.textSecondary);
    return Semantics(
      button: true,
      enabled: enabled,
      selected: selected,
      label: option.label,
      onTap: enabled ? onTap : null,
      child: ExcludeSemantics(
        child: Tooltip(
          message: enabled ? '' : (option.disabledHint ?? '当前不可用'),
          child: Material(
            color: selected ? c.surfaceRaised : Colors.transparent,
            elevation: selected ? 1 : 0,
            shadowColor: Colors.black.withValues(alpha: 0.35),
            borderRadius: BorderRadius.circular(m.radiusSm),
            child: InkWell(
              borderRadius: BorderRadius.circular(m.radiusSm),
              onTap: enabled ? onTap : null,
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: compact ? 9 : 13,
                  vertical: m.isDesktop ? 4 : 10,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (option.icon != null) ...[
                      Icon(option.icon, size: 14, color: fg),
                      const SizedBox(width: 6),
                    ],
                    Text(
                      compact
                          ? (option.shortLabel ?? option.label)
                          : option.label,
                      softWrap: false,
                      maxLines: 1,
                      style: context.text.labelMedium?.copyWith(
                        color: fg,
                        decoration: enabled ? null : TextDecoration.lineThrough,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
