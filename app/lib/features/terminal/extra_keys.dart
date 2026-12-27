import 'package:flutter/material.dart';

import '../../design/tokens.dart';
import '../../design/widgets/layout.dart';
import '../../design/widgets/press_feedback.dart';
import 'terminal_session.dart';

/// 手机终端的补充键：Esc、Tab、Ctrl 组合、方向键。
///
/// 系统软键盘上这几个键一个都没有，而少了它们终端基本只能敲最简单的命令：
/// Tab 补全用不了，vim 进去了退不出来，跑起来的任务没法 Ctrl+C，历史命令也
/// 翻不了。这一排键放在终端和系统键盘之间，只在窄屏出现；桌面上实体键盘什么
/// 都有，再画一排只是白占高度。
class TerminalExtraKeys extends StatelessWidget {
  const TerminalExtraKeys({super.key, required this.session});

  final TerminalSession session;

  /// Ctrl 组合键。软键盘打不出控制字符，而「按住 Ctrl 再点字母」需要拦截
  /// 输入法的文本连接，做不到；列出常用组合让人直接点，反而更不容易按错。
  static const _combos = <(String, String, String)>[
    ('Ctrl+C', '中断正在运行的命令', '\x03'),
    ('Ctrl+D', '结束输入；在提示符下退出 shell', '\x04'),
    ('Ctrl+Z', '挂起当前任务，回到提示符', '\x1a'),
    ('Ctrl+L', '清屏', '\x0c'),
    ('Ctrl+R', '搜索历史命令', '\x12'),
    ('Ctrl+A', '光标移到行首', '\x01'),
    ('Ctrl+E', '光标移到行尾', '\x05'),
    ('Ctrl+U', '删掉光标之前的内容', '\x15'),
    ('Ctrl+K', '删掉光标之后的内容', '\x0b'),
    ('Ctrl+W', '删掉前一个单词', '\x17'),
  ];

  /// 第二屏的控制键：不常用，但全屏程序里少不了。
  static const _more = <(String, String)>[
    ('Home 行首', '\x1b[H'),
    ('End 行尾', '\x1b[F'),
    ('PgUp 上翻一页', '\x1b[5~'),
    ('PgDn 下翻一页', '\x1b[6~'),
    ('Del 删除光标处的字符', '\x1b[3~'),
    ('Alt+Enter 发送 Esc 后回车', '\x1b\r'),
  ];

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return ListenableBuilder(
      listenable: session,
      builder: (context, _) {
        final enabled = session.isRunning;
        void send(String data) => session.send(data);
        return Container(
          key: const ValueKey('terminal-extra-keys'),
          height: 46,
          padding: const EdgeInsets.symmetric(horizontal: 4),
          decoration: BoxDecoration(
            color: c.surfaceBase,
            border: Border(top: BorderSide(color: c.borderSubtle)),
          ),
          child: Row(
            children: [
              Expanded(
                // 键比屏幕宽，横着滑；两端淡出，不硬切半个键。
                child: ScrollFade(
                  fade: 18,
                  child: Row(
                    children: [
                      _ExtraKey(
                        name: 'esc',
                        label: 'Esc',
                        enabled: enabled,
                        onTap: () => send('\x1b'),
                      ),
                      _ExtraKey(
                        name: 'tab',
                        label: 'Tab',
                        enabled: enabled,
                        onTap: () => send('\t'),
                      ),
                      _ExtraMenu(
                        name: 'ctrl',
                        label: 'Ctrl',
                        tooltip: 'Ctrl 组合键',
                        enabled: enabled,
                        items: [
                          for (final (label, hint, _) in _combos)
                            PopupMenuItem(
                              value: label,
                              child: _ComboLine(label: label, hint: hint),
                            ),
                        ],
                        onSelected: (label) {
                          for (final (name, _, data) in _combos) {
                            if (name == label) send(data);
                          }
                        },
                      ),
                      _ExtraKey(
                        name: 'pipe',
                        label: '|',
                        enabled: enabled,
                        onTap: () => send('|'),
                      ),
                      _ExtraKey(
                        name: 'tilde',
                        label: '~',
                        enabled: enabled,
                        onTap: () => send('~'),
                      ),
                      _ExtraKey(
                        name: 'left',
                        icon: Icons.arrow_back_rounded,
                        tooltip: '左方向键',
                        enabled: enabled,
                        onTap: () => send('\x1b[D'),
                      ),
                      _ExtraKey(
                        name: 'down',
                        icon: Icons.arrow_downward_rounded,
                        tooltip: '下方向键',
                        enabled: enabled,
                        onTap: () => send('\x1b[B'),
                      ),
                      _ExtraKey(
                        name: 'up',
                        icon: Icons.arrow_upward_rounded,
                        tooltip: '上方向键',
                        enabled: enabled,
                        onTap: () => send('\x1b[A'),
                      ),
                      _ExtraKey(
                        name: 'right',
                        icon: Icons.arrow_forward_rounded,
                        tooltip: '右方向键',
                        enabled: enabled,
                        onTap: () => send('\x1b[C'),
                      ),
                      _ExtraMenu(
                        name: 'more',
                        icon: Icons.more_horiz_rounded,
                        tooltip: 'Home / End / 翻页',
                        enabled: enabled,
                        items: [
                          for (final (label, _) in _more)
                            PopupMenuItem(value: label, child: Text(label)),
                        ],
                        onSelected: (label) {
                          for (final (name, data) in _more) {
                            if (name == label) send(data);
                          }
                        },
                      ),
                    ],
                  ),
                ),
              ),
              _ExtraKey(
                name: 'keyboard',
                icon: Icons.keyboard_hide_rounded,
                tooltip: '收起键盘；点终端任意处重新唤起',
                enabled: true,
                onTap: () => FocusManager.instance.primaryFocus?.unfocus(),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _ComboLine extends StatelessWidget {
  const _ComboLine({required this.label, required this.hint});
  final String label;
  final String hint;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [
      Text(label),
      Text(hint, style: context.text.bodySmall),
    ],
  );
}

/// 一个键的外形：统一的尺寸、圆角和禁用态，文字键和图标键共用。
class _KeyFace extends StatelessWidget {
  const _KeyFace({this.label, this.icon, required this.enabled});

  final String? label;
  final IconData? icon;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final color = enabled ? c.textSecondary : c.disabledText;
    return Container(
      height: 34,
      constraints: const BoxConstraints(minWidth: 42),
      padding: const EdgeInsets.symmetric(horizontal: 10),
      margin: const EdgeInsets.symmetric(horizontal: 3),
      decoration: BoxDecoration(
        color: c.surfaceRaised,
        borderRadius: BorderRadius.circular(context.metrics.radiusSm),
        border: Border.all(color: c.borderSubtle),
      ),
      alignment: Alignment.center,
      child: icon != null
          ? Icon(icon, size: 17, color: color)
          : Text(
              label!,
              style: context.text.labelLarge?.copyWith(
                color: color,
                fontSize: 13,
                fontWeight: FontWeight.w500,
              ),
            ),
    );
  }
}

class _ExtraKey extends StatelessWidget {
  const _ExtraKey({
    required this.name,
    this.label,
    this.icon,
    this.tooltip,
    required this.enabled,
    required this.onTap,
  });

  final String name;
  final String? label;
  final IconData? icon;
  final String? tooltip;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final key = ValueKey('extra-key-$name');
    final face = _KeyFace(label: label, icon: icon, enabled: enabled);
    // 手机触摸目标的推荐高度是 44–48，键帽本身只有 34 高，把可点区域
    // 通过 InkWell 扩到整行高度，免得上下差几个像素就点空。
    final child = PressFeedback(
      key: key,
      onTap: enabled ? onTap : null,
      pressedScale: 0.94,
      builder: (context, s) => Container(
        decoration: BoxDecoration(
          color: s.pressed
              ? context.cet.textPrimary.withValues(alpha: 0.09)
              : (s.hovered || s.focused
                    ? context.cet.textPrimary.withValues(alpha: 0.05)
                    : Colors.transparent),
          borderRadius: BorderRadius.circular(context.metrics.radiusSm),
        ),
        child: SizedBox(height: 44, child: Center(child: face)),
      ),
    );
    return tooltip == null ? child : Tooltip(message: tooltip!, child: child);
  }
}

/// 外形和 [_ExtraKey] 一样，点开是一份菜单（Ctrl 组合键、翻页键）。
class _ExtraMenu extends StatelessWidget {
  const _ExtraMenu({
    required this.name,
    this.label,
    this.icon,
    required this.tooltip,
    required this.enabled,
    required this.items,
    required this.onSelected,
  });

  final String name;
  final String? label;
  final IconData? icon;
  final String tooltip;
  final bool enabled;
  final List<PopupMenuEntry<String>> items;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) => PopupMenuButton<String>(
    key: ValueKey('extra-key-$name'),
    tooltip: tooltip,
    enabled: enabled,
    padding: EdgeInsets.zero,
    onSelected: onSelected,
    itemBuilder: (_) => items,
    child: SizedBox(
      height: 44,
      child: Center(
        child: _KeyFace(label: label, icon: icon, enabled: enabled),
      ),
    ),
  );
}
