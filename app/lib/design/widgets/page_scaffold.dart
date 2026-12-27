import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../shell/nav.dart';
import '../motion.dart';
import '../tokens.dart';
import 'press_feedback.dart';

/// 页面标题区：大标题、一行说明、右侧操作。
class PageHeader extends StatelessWidget {
  const PageHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.actions = const [],
    this.command,
  });
  final String title;
  final String? subtitle;
  final List<Widget> actions;

  /// 早期版本在标题上方显示等价的 CLI 命令；现在不再画在页面标题上，
  /// 参数保留是为了不改动各页面，等价命令放在详情和确认框里（见 `CommandLine`）。
  final String? command;

  @override
  Widget build(BuildContext context) {
    final compact = context.windowClass.isCompact;
    final nav = NavScope.maybeOf(context);
    final parent = nav?.parentPath;
    final c = context.cet;
    final titleBlock = Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Semantics(
            header: true,
            child: Text(
              title,
              style: context.text.headlineLarge?.copyWith(
                fontWeight: FontWeight.w700,
                letterSpacing: -.55,
                fontSize: compact ? 22 : 29,
              ),
            ),
          ),
          if (subtitle != null)
            Padding(
              padding: const EdgeInsets.only(top: 5),
              child: Text(
                subtitle!,
                style: context.text.bodyMedium?.copyWith(
                  color: c.textSecondary,
                ),
              ),
            ),
        ],
      ),
    );
    final stackActions =
        compact ||
        MediaQuery.sizeOf(context).width < 780 ||
        MediaQuery.textScalerOf(context).scale(14) > 19;
    final buttons = Wrap(
      spacing: 6,
      runSpacing: 6,
      // 桌面：按钮靠右；手机：按钮放到标题下面，从左排。
      alignment: stackActions ? WrapAlignment.start : WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: actions,
    );
    final top = Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        // 子页面的左上角是返回上一层；主菜单没有这个按钮。
        // 手机端不显示：底边栏已经能切换目的地，再放一个返回键是重复的
        // 导航入口，还白占标题左侧的位置。
        if (parent != null && !compact) ...[
          _BackButton(onTap: () => nav!.up()),
          const SizedBox(width: 14),
        ],
        titleBlock,
        if (actions.isNotEmpty && !stackActions) ...[
          const SizedBox(width: 12),
          // flex 0：按钮只占自己的宽度，靠右，不和标题平分剩余宽度。
          Flexible(flex: 0, child: buttons),
        ],
      ],
    );
    return Padding(
      padding: EdgeInsets.only(bottom: compact ? 14 : 22),
      child: stackActions && actions.isNotEmpty
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [top, const SizedBox(height: 12), buttons],
            )
          : top,
    );
  }
}

/// 页面左上角的返回按钮：回到上一层，悬停和按下都有明显的反馈。
class _BackButton extends StatelessWidget {
  const _BackButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final m = context.metrics;
    return Tooltip(
      message: '返回上一层',
      child: Semantics(
        button: true,
        label: '返回上一层',
        onTap: onTap,
        child: ExcludeSemantics(
          child: PressFeedback(
            key: const ValueKey('page-back'),
            onTap: onTap,
            builder: (context, s) => AnimatedContainer(
              duration: CetMotion.of(context, CetMotion.fast),
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: s.pressed
                    ? c.textPrimary.withValues(alpha: 0.16)
                    : (s.hovered
                          ? c.textPrimary.withValues(alpha: 0.08)
                          : c.surfaceRaised),
                borderRadius: BorderRadius.circular(m.radiusMd),
                border: Border.all(color: s.focused ? c.brand : c.borderSubtle),
              ),
              child: Icon(
                Icons.chevron_left_rounded,
                size: 22,
                color: c.textPrimary,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 页面骨架：统一内边距、最大内容宽度和滚动。
class PageScaffold extends StatefulWidget {
  const PageScaffold({
    super.key,
    required this.title,
    this.subtitle,
    this.actions = const [],
    required this.children,
    this.maxWidth = 1360,
    this.command,
  });

  final String? command;

  final String title;
  final String? subtitle;
  final List<Widget> actions;
  final List<Widget> children;
  final double maxWidth;

  @override
  State<PageScaffold> createState() => _PageScaffoldState();
}

class _PageScaffoldState extends State<PageScaffold> {
  // 每个页面用自己的控制器，避免页面切换动画期间共享 PrimaryScrollController
  final ScrollController _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pad = context.workspaceInset;
    return Scrollbar(
      controller: _scroll,
      child: SingleChildScrollView(
        controller: _scroll,
        padding: EdgeInsets.fromLTRB(
          pad,
          context.windowClass.isCompact ? 8 : 24,
          pad,
          // 手机端底部只留一点呼吸空间：悬浮按钮早就去掉了（它压住了最后
          // 一行可点元素），再留 88 会在内容末尾凭空多出一大块空白。
          context.windowClass.isCompact ? 24 : 28,
        ),
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: widget.maxWidth),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                PageHeader(
                  title: widget.title,
                  subtitle: widget.subtitle,
                  actions: widget.actions,
                  command: widget.command,
                ),
                ...widget.children,
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 自适应网格：按可用宽度决定列数，每个子项等宽，不依赖固定高度。
class AdaptiveGrid extends StatelessWidget {
  const AdaptiveGrid({
    super.key,
    required this.children,
    this.minItemWidth = 320,
    this.spacing = 16,
  });
  final List<Widget> children;
  final double minItemWidth;
  final double spacing;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, box) {
        final cols = (box.maxWidth / minItemWidth).floor().clamp(1, 6);
        final w = math.max(0.0, (box.maxWidth - spacing * (cols - 1)) / cols);
        return Wrap(
          spacing: spacing,
          runSpacing: spacing,
          children: [for (final c in children) SizedBox(width: w, child: c)],
        );
      },
    );
  }
}
