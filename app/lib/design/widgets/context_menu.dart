import 'package:flutter/material.dart';

import '../tokens.dart';

/// 全应用统一的右键菜单：图标 + 名称 + 可选快捷键/说明，危险操作单独着色，
/// 禁用项保留位置（用户仍能看到完整能力菜单）。
///
/// 菜单项用字符串 id 标识，调用方按 id 分派，避免每个界面各写一套枚举。
enum CetMenuTone { normal, danger, brand }

@immutable
class CetMenuItem {
  const CetMenuItem({
    required this.id,
    required this.label,
    this.icon,
    this.hint,
    this.tone = CetMenuTone.normal,
    this.enabled = true,
    this.checked,
    this.dividerBefore = false,
  });

  /// 只画一条分隔线；[id] 不会被选中。
  const CetMenuItem.separator()
    : id = '',
      label = '',
      icon = null,
      hint = null,
      tone = CetMenuTone.normal,
      enabled = false,
      checked = null,
      dividerBefore = true;

  final String id, label;
  final IconData? icon;
  final String? hint;
  final CetMenuTone tone;
  final bool enabled;

  /// 非 null 时在右侧画勾，用来表达可切换状态。
  final bool? checked;
  final bool dividerBefore;

  bool get isSeparator => id.isEmpty;
}

/// 在 [globalPosition] 打开菜单，返回被选中的 id；点菜单外或按 Esc 返回 null。
Future<String?> showCetContextMenu(
  BuildContext context,
  Offset globalPosition,
  List<CetMenuItem> items, {
  String? title,
  String? subtitle,
}) async {
  if (items.where((item) => !item.isSeparator).isEmpty) return null;
  final c = context.cet;
  final m = context.metrics;
  final overlay =
      Navigator.of(context).overlay!.context.findRenderObject() as RenderBox;
  final anchor = overlay.globalToLocal(globalPosition);
  final selection = await showMenu<String>(
    context: context,
    color: c.surfaceRaised,
    surfaceTintColor: Colors.transparent,
    elevation: 18,
    shadowColor: Colors.black.withValues(alpha: 0.35),
    position: RelativeRect.fromRect(
      anchor & Size.zero,
      Offset.zero & overlay.size,
    ),
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(m.radiusMd),
      side: BorderSide(color: c.borderSubtle),
    ),
    items: [
      if (title != null)
        PopupMenuItem<String>(
          key: const ValueKey('context-menu-title'),
          enabled: false,
          height: subtitle == null ? 34 : 46,
          padding: const EdgeInsets.fromLTRB(12, 2, 12, 2),
          child: SizedBox(
            width: 212,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.text.labelLarge?.copyWith(
                    color: c.textSecondary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (subtitle != null)
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.text.bodySmall?.copyWith(
                      color: c.textMuted,
                      fontSize: 11,
                    ),
                  ),
              ],
            ),
          ),
        ),
      if (title != null) const PopupMenuDivider(height: 1),
      for (final item in items)
        if (item.isSeparator)
          const PopupMenuDivider(height: 9)
        else
          PopupMenuItem<String>(
            key: ValueKey('context-menu-${item.id}'),
            value: item.id,
            enabled: item.enabled,
            height: 34,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: _MenuRow(item: item),
          ),
    ],
  );
  return selection;
}

class _MenuRow extends StatelessWidget {
  const _MenuRow({required this.item});

  final CetMenuItem item;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final color = !item.enabled
        ? c.disabledText
        : switch (item.tone) {
            CetMenuTone.normal => c.textPrimary,
            CetMenuTone.danger => c.critical,
            CetMenuTone.brand => c.brand,
          };
    return SizedBox(
      width: 212,
      child: Row(
        children: [
          SizedBox(
            width: 24,
            child: item.checked == true
                ? Icon(Icons.check_rounded, size: 15, color: color)
                : item.checked == false
                ? const SizedBox.shrink()
                : item.icon == null
                ? const SizedBox.shrink()
                : Icon(item.icon, size: 15, color: color),
          ),
          Expanded(
            child: Text(
              item.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: context.text.bodyMedium?.copyWith(
                color: color,
                fontSize: 13,
              ),
            ),
          ),
          if (item.hint != null) ...[
            const SizedBox(width: 16),
            Text(
              item.hint!,
              style: context.text.bodySmall?.copyWith(
                color: c.textMuted,
                fontSize: 11,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 把任意区域变成右键菜单触发区。内部控件自己的右键处理优先（事件从里向外
/// 冒泡），因此列表行可以直接嵌在「空白区菜单」里面。
class CetContextMenuRegion extends StatelessWidget {
  const CetContextMenuRegion({
    super.key,
    required this.child,
    required this.items,
    this.onSelected,
    this.title,
    this.subtitle,
    this.enabled = true,
    this.behavior = HitTestBehavior.translucent,
  });

  final Widget child;
  final List<CetMenuItem> Function() items;
  final ValueChanged<String>? onSelected;
  final String? title, subtitle;
  final bool enabled;
  final HitTestBehavior behavior;

  Future<void> _open(BuildContext context, Offset position) async {
    final choice = await showCetContextMenu(
      context,
      position,
      items(),
      title: title,
      subtitle: subtitle,
    );
    if (choice != null) onSelected?.call(choice);
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
    behavior: behavior,
    onSecondaryTapDown: enabled
        ? (details) => _open(context, details.globalPosition)
        : null,
    child: child,
  );
}
