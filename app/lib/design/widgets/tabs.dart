import 'package:flutter/material.dart';

import '../tokens.dart';
import '../motion.dart';
import 'press_feedback.dart';

class CetTabItem<T> {
  const CetTabItem(this.value, this.label, {this.count, this.icon});
  final T value;
  final String label;
  final int? count;
  final IconData? icon;
}

/// 页内分栏。指针、键盘焦点和选中态都可以辨认。
class CetTabs<T> extends StatelessWidget {
  const CetTabs({
    super.key,
    required this.items,
    required this.selected,
    required this.onChanged,
    this.keyPrefix,
  });

  final List<CetTabItem<T>> items;
  final T selected;
  final ValueChanged<T> onChanged;

  /// 给每个标签一个 `ValueKey('$keyPrefix-$index')`，测试用
  final String? keyPrefix;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (var i = 0; i < items.length; i++)
            _Tab(
              key: keyPrefix == null ? null : ValueKey('$keyPrefix-$i'),
              item: items[i],
              active: items[i].value == selected,
              last: i == items.length - 1,
              onTap: () => onChanged(items[i].value),
            ),
        ],
      ),
    );
  }
}

class _Tab<T> extends StatefulWidget {
  const _Tab({
    super.key,
    required this.item,
    required this.active,
    required this.last,
    required this.onTap,
  });
  final CetTabItem<T> item;
  final bool active;
  final bool last;
  final VoidCallback onTap;

  @override
  State<_Tab<T>> createState() => _TabState<T>();
}

class _TabState<T> extends State<_Tab<T>> {
  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final active = widget.active;
    final mobile = context.windowClass.isCompact;
    final foreground = active ? c.brand : c.textSecondary;
    return Semantics(
      button: true,
      selected: active,
      label: widget.item.label,
      onTap: widget.onTap,
      child: ExcludeSemantics(
        child: PressFeedback(
          onTap: widget.onTap,
          builder: (context, s) => AnimatedContainer(
            duration: CetMotion.of(context, CetMotion.fast),
            padding: EdgeInsets.symmetric(
              horizontal: mobile ? 8 : 15,
              vertical: mobile ? 10 : 9,
            ),
            margin: EdgeInsets.only(
              right: widget.last
                  ? 0
                  : mobile
                  ? 2
                  : 7,
            ),
            decoration: BoxDecoration(
              color: active
                  ? c.brandSoft
                  : c.textPrimary.withValues(
                      alpha: s.pressed
                          ? .14
                          : s.hovered
                          ? .09
                          : .04,
                    ),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: s.focused ? c.brand : Colors.transparent,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!mobile && widget.item.icon != null) ...[
                  Icon(widget.item.icon, size: 17, color: foreground),
                  const SizedBox(width: 7),
                ],
                Text(
                  widget.item.label,
                  style: context.text.titleSmall?.copyWith(
                    fontSize: mobile ? 13 : 14,
                    color: foreground,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                  ),
                ),
                if (widget.item.count != null) ...[
                  SizedBox(width: mobile ? 3 : 6),
                  Text(
                    '${widget.item.count}',
                    style: context.text.bodySmall?.copyWith(
                      color: active ? c.brand : c.textMuted,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
