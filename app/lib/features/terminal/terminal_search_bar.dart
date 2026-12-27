import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../design/tokens.dart';

/// 终端回滚缓冲的搜索条：浮在窗格右上角，边输入边搜。
///
/// 键盘约定和系统的查找条一致：回车下一处，Shift+回车上一处，Esc 关闭；
/// 搜索框自己接住这几个键，免得它们被送进 shell。
class TerminalSearchBar extends StatelessWidget {
  const TerminalSearchBar({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.summary,
    required this.onChanged,
    required this.onPrevious,
    required this.onNext,
    required this.onClose,
  });

  final TextEditingController controller;
  final FocusNode focusNode;

  /// 计数文本，例如 `3/12`、`无匹配`。
  final String summary;
  final ValueChanged<String> onChanged;
  final VoidCallback onPrevious;
  final VoidCallback onNext;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final metrics = context.metrics;
    return Container(
      key: const ValueKey('terminal-search-bar'),
      height: 34,
      padding: const EdgeInsets.only(left: 10, right: 3),
      decoration: BoxDecoration(
        color: c.surfaceRaised,
        borderRadius: BorderRadius.circular(metrics.radiusSm),
        border: Border.all(color: c.borderStrong),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.16),
            blurRadius: 12,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.search_rounded, size: 15, color: c.textMuted),
          const SizedBox(width: 7),
          SizedBox(
            width: 168,
            child: Focus(
              onKeyEvent: (node, event) => _keys(event),
              child: TextField(
                key: const ValueKey('terminal-search-field'),
                controller: controller,
                focusNode: focusNode,
                autofocus: true,
                onChanged: onChanged,
                style: TextStyle(fontSize: 12.5, color: c.textPrimary),
                cursorColor: c.brand,
                cursorWidth: 1.4,
                decoration: InputDecoration(
                  isDense: true,
                  isCollapsed: true,
                  hintText: '在回滚缓冲里搜索',
                  hintStyle: TextStyle(fontSize: 12.5, color: c.textMuted),
                  border: InputBorder.none,
                  contentPadding: const EdgeInsets.symmetric(vertical: 9),
                ),
              ),
            ),
          ),
          if (summary.isNotEmpty) ...[
            const SizedBox(width: 6),
            Text(
              summary,
              key: const ValueKey('terminal-search-summary'),
              style: TextStyle(
                fontSize: 11.5,
                color: summary == '无匹配' ? c.textMuted : c.textSecondary,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
          const SizedBox(width: 4),
          _SearchButton(
            id: 'prev',
            icon: Icons.keyboard_arrow_up_rounded,
            tooltip: '上一处（Shift+回车）',
            onPressed: onPrevious,
          ),
          _SearchButton(
            id: 'next',
            icon: Icons.keyboard_arrow_down_rounded,
            tooltip: '下一处（回车）',
            onPressed: onNext,
          ),
          _SearchButton(
            id: 'close',
            icon: Icons.close_rounded,
            tooltip: '关闭（Esc）',
            onPressed: onClose,
          ),
        ],
      ),
    );
  }

  KeyEventResult _keys(KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      onClose();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter) {
      if (HardwareKeyboard.instance.isShiftPressed) {
        onPrevious();
      } else {
        onNext();
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }
}

class _SearchButton extends StatelessWidget {
  const _SearchButton({
    required this.id,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
  });

  final String id;
  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Tooltip(
      message: tooltip,
      waitDuration: const Duration(milliseconds: 500),
      child: InkResponse(
        key: ValueKey('terminal-search-$id'),
        onTap: onPressed,
        radius: 15,
        child: SizedBox(
          width: 26,
          height: 26,
          child: Icon(icon, size: 16, color: c.textSecondary),
        ),
      ),
    );
  }
}
