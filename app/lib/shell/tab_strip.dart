import 'package:flutter/material.dart';

import '../design/motion.dart';
import '../design/tokens.dart';
import '../design/widgets/context_menu.dart';
import '../design/widgets/press_feedback.dart';
import 'nav.dart';

/// 工作区标签和分屏拖动手柄。
/// 每个打开的页面/终端一个圆角标签，带彩色徽标、状态点、右键菜单与拖拽分屏。
class TabStrip extends StatefulWidget {
  const TabStrip({super.key, required this.nav});

  final NavController nav;

  @override
  State<TabStrip> createState() => _TabStripState();
}

class _TabStripState extends State<TabStrip> {
  final _chipKeys = <int, GlobalKey>{};
  (int?, String, int, double)? _lastViewport;

  @override
  Widget build(BuildContext context) {
    final nav = widget.nav;
    final tabs = nav.tabs;
    final ids = tabs.map((tab) => tab.id).toSet();
    _chipKeys.removeWhere((id, _) => !ids.contains(id));
    if (tabs.isEmpty) return const SizedBox.shrink();
    return SizedBox(
      key: const ValueKey('tab-strip'),
      height: 36,
      child: LayoutBuilder(
        builder: (context, box) {
          final current = nav.activeNavTab;
          final view = (
            current?.id,
            current == null ? '' : nav.tabTitle(current),
            tabs.length,
            box.maxWidth,
          );
          if (view != _lastViewport) {
            _lastViewport = view;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              final chip =
                  _chipKeys[widget.nav.activeNavTab?.id]?.currentContext;
              if (chip == null) return;
              Scrollable.ensureVisible(chip, alignment: 0.5);
            });
          }
          return SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                for (var i = 0; i < tabs.length; i++)
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: box.maxWidth),
                    child: Draggable<int>(
                      key: _chipKeys.putIfAbsent(tabs[i].id, GlobalKey.new),
                      data: tabs[i].id,
                      dragAnchorStrategy: (_, _, _) => _dragAnchor,
                      feedback: _DragChip(
                        label: nav.tabTitle(tabs[i]),
                        dest: nav.destOf(tabs[i].path),
                      ),
                      childWhenDragging: Opacity(
                        opacity: 0.4,
                        child: _TabChip(
                          dest: nav.destOf(tabs[i].path),
                          label: nav.tabTitle(tabs[i]),
                          active: i == nav.activeTab,
                          index: i,
                          onTap: () {},
                          onClose: () {},
                          onMenu: (_) {},
                        ),
                      ),
                      child: _TabChip(
                        key: ValueKey('tab-$i'),
                        index: i,
                        dest: nav.destOf(tabs[i].path),
                        label: nav.tabTitle(tabs[i]),
                        active: i == nav.activeTab,
                        onTap: () => nav.activateTab(i),
                        onClose: () => nav.closeTab(i),
                        onMenu: (at) => _showMenu(context, nav, i, at),
                      ),
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }
}

const Offset _dragAnchor = Offset(24, 15);

Future<void> _showMenu(
  BuildContext context,
  NavController nav,
  int index,
  Offset at,
) async {
  if (index < 0 || index >= nav.tabs.length) return;
  final tab = nav.tabs[index];
  final choice = await showCetContextMenu(context, at, [
    const CetMenuItem(
      id: 'duplicate',
      label: '复制标签',
      icon: Icons.copy_all_rounded,
    ),
    const CetMenuItem(
      id: 'rename',
      label: '重命名标签',
      icon: Icons.drive_file_rename_outline,
    ),
    const CetMenuItem.separator(),
    CetMenuItem(
      id: 'others',
      label: '关闭其他标签',
      icon: Icons.tab_unselected_rounded,
      enabled: nav.tabs.length > 1,
    ),
    const CetMenuItem(
      id: 'close',
      label: '关闭标签',
      icon: Icons.close_rounded,
      tone: CetMenuTone.danger,
    ),
  ], title: nav.tabTitle(tab));
  index = nav.tabs.indexWhere((candidate) => candidate.id == tab.id);
  if (choice == null || index < 0) return;
  switch (choice) {
    case 'duplicate':
      nav.duplicateTab(index);
    case 'rename':
      if (context.mounted) await _rename(context, nav, index);
    case 'others':
      nav.closeOtherTabs(index);
    case 'close':
      nav.closeTab(index);
  }
}

Future<void> _rename(BuildContext context, NavController nav, int index) async {
  final tab = nav.tabs[index];
  var draft = tab.title ?? '';
  final name = await showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('重命名标签'),
      content: TextFormField(
        initialValue: draft,
        onChanged: (value) => draft = value,
        autofocus: true,
        decoration: InputDecoration(hintText: nav.destOf(tab.path).label),
        onFieldSubmitted: (v) => Navigator.of(ctx).pop(v),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(ctx).pop(draft),
          child: const Text('确定'),
        ),
      ],
    ),
  );
  if (name != null) {
    nav.renameTab(
      nav.tabs.indexWhere((candidate) => candidate.id == tab.id),
      name,
    );
  }
}

Color _tabAccent(Dest dest, CetPalette c) => switch (dest) {
  Dest.terminal => const Color(0xFFEA580C),
  Dest.devices => const Color(0xFF0EA5E9),
  Dest.compute => const Color(0xFF8B5CF6),
  Dest.overview => const Color(0xFF10B981),
  Dest.activity => const Color(0xFFF59E0B),
  Dest.settings => c.textMuted,
};

class _DragChip extends StatelessWidget {
  const _DragChip({required this.label, required this.dest});

  final String label;
  final Dest dest;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Material(
      color: Colors.transparent,
      child: Container(
        height: 28,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: c.surfaceRaised,
          border: Border.all(color: c.brand),
          borderRadius: BorderRadius.circular(7),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.35),
              blurRadius: 12,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(dest.selectedIcon, size: 13, color: c.brand),
            const SizedBox(width: 6),
            Text(
              label,
              style: context.text.labelLarge?.copyWith(
                fontSize: 12.5,
                color: c.textPrimary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TabChip extends StatelessWidget {
  const _TabChip({
    super.key,
    required this.index,
    required this.dest,
    required this.label,
    required this.active,
    required this.onTap,
    required this.onClose,
    required this.onMenu,
  });

  final int index;
  final Dest dest;
  final String label;
  final bool active;
  final VoidCallback onTap;
  final VoidCallback onClose;
  final ValueChanged<Offset> onMenu;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final accent = _tabAccent(dest, c);
    return GestureDetector(
      excludeFromSemantics: true,
      onSecondaryTapDown: (d) => onMenu(d.globalPosition),
      child: Semantics(
        container: true,
        explicitChildNodes: true,
        button: true,
        selected: active,
        label: label,
        onTap: onTap,
        child: PressFeedback(
          excludeGestureSemantics: true,
          onTap: onTap,
          pressedScale: 0.99,
          builder: (context, s) => AnimatedContainer(
            duration: CetMotion.of(context, CetMotion.fast),
            curve: CetMotion.standard,
            constraints: const BoxConstraints(maxWidth: 220),
            height: 32,
            margin: const EdgeInsets.only(right: 4),
            padding: const EdgeInsets.only(left: 7, right: 4),
            decoration: BoxDecoration(
              color: active
                  ? c.brandSoft
                  : (s.pressed
                        ? c.textPrimary.withValues(alpha: 0.10)
                        : (s.hovered
                              ? c.textPrimary.withValues(alpha: 0.05)
                              : Colors.transparent)),
              borderRadius: BorderRadius.circular(9),
              border: Border.all(
                color: s.focused
                    ? c.brand
                    : active
                    ? c.brand.withValues(alpha: 0.25)
                    : (s.hovered ? c.borderSubtle : Colors.transparent),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                ExcludeSemantics(
                  child: Container(
                    width: 17,
                    height: 17,
                    decoration: BoxDecoration(
                      color: active ? accent : accent.withValues(alpha: 0.22),
                      borderRadius: BorderRadius.circular(4.5),
                    ),
                    child: Icon(
                      active ? dest.selectedIcon : dest.icon,
                      size: 12,
                      color: active ? Colors.white : accent,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: ExcludeSemantics(
                    child: Text(
                      label,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: context.text.labelLarge?.copyWith(
                        fontSize: 13,
                        color: active ? c.textPrimary : c.textSecondary,
                        fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                      ),
                    ),
                  ),
                ),
                if (dest == Dest.terminal) ...[
                  const SizedBox(width: 5),
                  ExcludeSemantics(
                    child: Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: c.good,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
                ],
                const SizedBox(width: 3),
                _CloseButton(
                  key: ValueKey('tab-close-$index'),
                  label: '关闭标签 $label',
                  onTap: onClose,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CloseButton extends StatelessWidget {
  const _CloseButton({super.key, required this.onTap, required this.label});
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Semantics(
      container: true,
      button: true,
      label: label,
      onTap: onTap,
      excludeSemantics: true,
      child: Tooltip(
        message: '关闭标签',
        child: PressFeedback(
          onTap: onTap,
          builder: (context, s) => Container(
            width: 18,
            height: 18,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: s.pressed
                  ? c.textPrimary.withValues(alpha: 0.18)
                  : (s.hovered
                        ? c.textPrimary.withValues(alpha: 0.10)
                        : Colors.transparent),
              borderRadius: BorderRadius.circular(4),
            ),
            child: Icon(
              Icons.close_rounded,
              size: 13,
              color: s.hovered ? c.textPrimary : c.textMuted,
            ),
          ),
        ),
      ),
    );
  }
}
