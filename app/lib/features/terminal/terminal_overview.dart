// 主终端（总览）：把所有标签、所有窗格里的终端并排铺开，一块屏幕同时看
// 多台机器在跑什么。预览读的是各会话真实的终端缓冲，随输出实时刷新；点任意
// 一块就把键盘交给它并退出总览。

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../design/shortcuts.dart';
import '../../design/theme.dart' show monoFamily, monoFamilyFallback;
import '../../design/tokens.dart';
import '../../design/widgets/context_menu.dart';
import '../../design/widgets/press_feedback.dart';
import '../../design/widgets/status.dart';
import '../../design/widgets/term.dart';
import 'terminal_session.dart';
import 'terminal_shortcuts.dart';
import 'terminal_workspace.dart';

class TerminalOverview extends StatefulWidget {
  const TerminalOverview({
    super.key,
    required this.workspace,
    required this.onClose,
  });

  final TerminalWorkspace workspace;
  final VoidCallback onClose;

  @override
  State<TerminalOverview> createState() => _TerminalOverviewState();
}

class _TerminalOverviewState extends State<TerminalOverview> {
  final _focus = FocusNode(debugLabel: 'terminal-overview');

  @override
  void initState() {
    super.initState();
    // 上一次点击可能把焦点留在标签栏上，autofocus 会因此跳过；总览一出现就
    // 主动接管键盘，Esc 和 ⇧⌘O 才能退出。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  List<TerminalSession> get _sessions => [
    for (final tab in widget.workspace.tabs) ...tab.sessions,
  ];

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final sessions = _sessions;
    return Focus(
      focusNode: _focus,
      onKeyEvent: (_, event) {
        if (event is! KeyDownEvent) return KeyEventResult.ignored;
        if (event.logicalKey == LogicalKeyboardKey.escape) {
          widget.onClose();
          return KeyEventResult.handled;
        }
        final keys = HardwareKeyboard.instance;
        final match = matchTerminalShortcut(
          event.logicalKey,
          mac: CetShortcut.isMac(context.platform),
          meta: keys.isMetaPressed,
          control: keys.isControlPressed,
          shift: keys.isShiftPressed,
          alt: keys.isAltPressed,
        );
        if (match?.action != TerminalAction.overview) {
          return KeyEventResult.ignored;
        }
        widget.onClose();
        return KeyEventResult.handled;
      },
      child: Container(
        key: const ValueKey('terminal-overview'),
        color: c.surfaceBase,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 12, 10, 8),
              child: Row(
                children: [
                  Icon(Icons.grid_view_rounded, size: 17, color: c.brand),
                  const SizedBox(width: 9),
                  Text('主终端', style: context.text.titleMedium),
                  const SizedBox(width: 8),
                  Text(
                    '${sessions.length} 个会话 · 点任意窗口进入',
                    key: const ValueKey('terminal-overview-count'),
                    style: context.text.bodySmall,
                  ),
                  const Spacer(),
                  TermAction(
                    '退出总览',
                    key: const ValueKey('terminal-overview-close'),
                    dense: true,
                    onTap: widget.onClose,
                  ),
                ],
              ),
            ),
            Expanded(
              child: LayoutBuilder(
                builder: (context, box) {
                  final columns = box.maxWidth < 560
                      ? 1
                      : box.maxWidth < 1000
                      ? 2
                      : math.min(4, (box.maxWidth / 420).floor().clamp(2, 4));
                  return GridView.builder(
                    padding: const EdgeInsets.fromLTRB(14, 2, 14, 14),
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: columns,
                      mainAxisSpacing: 10,
                      crossAxisSpacing: 10,
                      childAspectRatio: columns == 1 ? 2.1 : 1.45,
                    ),
                    itemCount: sessions.length,
                    itemBuilder: (context, index) => _OverviewCard(
                      key: ValueKey(
                        'terminal-overview-card-${sessions[index].localId}',
                      ),
                      session: sessions[index],
                      active: sessions[index] == widget.workspace.activeSession,
                      tabIndex: _tabIndexOf(sessions[index]),
                      onTap: () {
                        widget.workspace.focus(sessions[index]);
                        widget.onClose();
                      },
                      onMenu: (at) => _cardMenu(context, sessions[index], at),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _cardMenu(
    BuildContext context,
    TerminalSession session,
    Offset at,
  ) async {
    final ended =
        session.phase == SessionPhase.ended ||
        session.phase == SessionPhase.failed;
    final choice = await showCetContextMenu(
      context,
      at,
      [
        const CetMenuItem(
          id: 'focus',
          label: '进入这个终端',
          icon: Icons.open_in_full_rounded,
          tone: CetMenuTone.brand,
        ),
        const CetMenuItem(
          id: 'copy-output',
          label: '复制最近输出',
          icon: Icons.content_copy_rounded,
        ),
        const CetMenuItem(
          id: 'copy-id',
          label: '复制会话 ID',
          icon: Icons.fingerprint_rounded,
          enabled: true,
        ),
        if (ended)
          const CetMenuItem(
            id: 'reconnect',
            label: '重新连接',
            icon: Icons.refresh_rounded,
          ),
        const CetMenuItem.separator(),
        const CetMenuItem(
          id: 'close',
          label: '关闭这个会话',
          icon: Icons.close_rounded,
          tone: CetMenuTone.danger,
        ),
      ],
      title: session.label,
      subtitle: '${session.nodeName} · ${_phaseLabel(session.phase)}',
    );
    if (choice == null || !context.mounted) return;
    switch (choice) {
      case 'focus':
        widget.workspace.focus(session);
        widget.onClose();
      case 'copy-output':
        await Clipboard.setData(
          ClipboardData(text: session.recentText(lines: 500)),
        );
      case 'copy-id':
        await Clipboard.setData(
          ClipboardData(text: session.remoteId ?? session.localId),
        );
      case 'reconnect':
        await session.restart(
          selfApprove: widget.workspace.backend.canSelfApprove(session.nodeId),
        );
      case 'close':
        await widget.workspace.closeSession(session);
    }
  }

  int _tabIndexOf(TerminalSession session) {
    final tabs = widget.workspace.tabs;
    for (var i = 0; i < tabs.length; i++) {
      if (tabs[i].sessions.contains(session)) return i;
    }
    return -1;
  }
}

String _phaseLabel(SessionPhase phase) => switch (phase) {
  SessionPhase.running => '运行中',
  SessionPhase.opening => '正在打开',
  SessionPhase.awaitingApproval => '等待批准',
  SessionPhase.ended => '已结束',
  SessionPhase.failed => '失败',
};

class _OverviewCard extends StatelessWidget {
  const _OverviewCard({
    super.key,
    required this.session,
    required this.active,
    required this.tabIndex,
    required this.onTap,
    required this.onMenu,
  });

  final TerminalSession session;
  final bool active;
  final int tabIndex;
  final VoidCallback onTap;
  final ValueChanged<Offset> onMenu;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final (dot, ring, state) = switch (session.phase) {
      SessionPhase.running => (c.good, false, _phaseLabel(session.phase)),
      SessionPhase.opening => (c.warning, true, _phaseLabel(session.phase)),
      SessionPhase.awaitingApproval => (
        c.warning,
        true,
        _phaseLabel(session.phase),
      ),
      SessionPhase.ended => (c.textMuted, true, _phaseLabel(session.phase)),
      SessionPhase.failed => (c.critical, false, _phaseLabel(session.phase)),
    };
    final radius = BorderRadius.circular(context.metrics.radiusMd);
    return PressFeedback(
      onTap: onTap,
      onSecondaryTapDown: (details) => onMenu(details.globalPosition),
      pressedScale: 0.98,
      builder: (context, s) => Material(
        color: s.pressed
            ? Color.alphaBlend(
                c.textPrimary.withValues(alpha: 0.08),
                c.surfaceRaised,
              )
            : (s.hovered || s.focused
                  ? Color.alphaBlend(
                      c.textPrimary.withValues(alpha: 0.04),
                      c.surfaceRaised,
                    )
                  : c.surfaceRaised),
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: radius,
          side: BorderSide(
            color: active || s.focused ? c.brand : c.borderSubtle,
            width: active || s.focused ? 1.5 : 1,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              height: 32,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                color: c.surfaceSunken,
                border: Border(bottom: BorderSide(color: c.borderSubtle)),
              ),
              child: Row(
                children: [
                  StatusDot(color: dot, ring: ring, size: 7),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      session.label,
                      overflow: TextOverflow.ellipsis,
                      style: context.text.labelMedium?.copyWith(
                        color: c.textPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '$state${tabIndex < 0 ? '' : ' · ${tabIndex + 1}'}',
                    style: context.text.bodySmall?.copyWith(
                      color: state == '失败' ? c.critical : c.textMuted,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: Container(
                color: c.surfaceSunken.withValues(alpha: 0.5),
                padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
                child: _Preview(session: session),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// One live slice of a session: the tail of its buffer, repainted as output
/// arrives. xterm's terminal only exposes `addListener`, and it fires on every
/// written chunk, so the repaint is coalesced to one per frame — a busy shell
/// cannot schedule a rebuild storm.
class _Preview extends StatefulWidget {
  const _Preview({required this.session});
  final TerminalSession session;

  @override
  State<_Preview> createState() => _PreviewState();
}

class _PreviewState extends State<_Preview> {
  bool _queued = false;

  void _onOutput() {
    if (_queued) return;
    _queued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _queued = false;
      if (mounted) setState(() {});
    });
  }

  @override
  void initState() {
    super.initState();
    widget.session.terminal.addListener(_onOutput);
  }

  @override
  void didUpdateWidget(covariant _Preview old) {
    super.didUpdateWidget(old);
    if (old.session != widget.session) {
      old.session.terminal.removeListener(_onOutput);
      widget.session.terminal.addListener(_onOutput);
    }
  }

  @override
  void dispose() {
    widget.session.terminal.removeListener(_onOutput);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final buffer = widget.session.terminal.buffer;
    final lines = buffer.lines;
    // 一格预览放不下整个回滚缓冲，只取尾部；再多也读不出内容，却要在每帧
    // 为每个会话复制整段文字。
    final start = lines.length > 60 ? lines.length - 60 : 0;
    final text = [
      for (var i = start; i < lines.length; i++)
        lines[i].getText().replaceFirst(RegExp(r'\s+$'), ''),
    ];
    while (text.isNotEmpty && text.last.isEmpty) {
      text.removeLast();
    }
    if (text.isEmpty) {
      return Align(
        alignment: Alignment.bottomLeft,
        child: Text(
          widget.session.phase == SessionPhase.opening ? '正在连接…' : '（暂无输出）',
          style: context.text.bodySmall?.copyWith(color: c.textMuted),
        ),
      );
    }
    final style = TextStyle(
      fontFamily: monoFamily,
      fontFamilyFallback: monoFamilyFallback,
      fontSize: 10.5,
      height: 1.25,
      color: c.textSecondary,
    );
    return LayoutBuilder(
      builder: (context, box) {
        final perLine = style.fontSize! * style.height!;
        final count = math.max(1, (box.maxHeight / perLine).floor());
        final shown = text.length > count
            ? text.sublist(text.length - count)
            : text;
        return ClipRect(
          child: Align(
            alignment: Alignment.bottomLeft,
            child: Text(
              shown.join('\n'),
              maxLines: count,
              softWrap: false,
              overflow: TextOverflow.clip,
              style: style,
            ),
          ),
        );
      },
    );
  }
}
