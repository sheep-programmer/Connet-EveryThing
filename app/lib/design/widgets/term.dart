import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../motion.dart';
import '../theme.dart' show monoStyle;
import 'cute_icons.dart';
import 'press_feedback.dart';
import '../tokens.dart';
import 'status.dart';

/// 基础部件：卡片、按钮、开关、量表、指标卡、表格。
/// 视觉规则：分层表面（窗口 / 工具区 / 内容），一条很淡的分隔线，
/// 圆角，系统字体；状态靠「图标 + 文字 + 颜色」，不靠颜色单独表达。
/// 类名沿用早期的 `Term*`，外观已是桌面应用风格。

// ---------------------------------------------------------------- 色彩

/// 量表颜色：80% 起转琥珀，95% 起转橙（docs/12 8.2）。
Color meterColor(CetPalette c, double pct, {Color? base}) {
  if (pct >= 95) return c.serious;
  if (pct >= 80) return c.warning;
  return base ?? c.brand;
}

String levelGlyph(StatusLevel l) => l.glyph;

// ---------------------------------------------------------------- 卡片

/// 面板图标和标题共用同一个功能标识，标题的翻译不影响图标。
IconData _panelIcon(String title) => switch (title) {
  'NODES' || 'NODE' => Icons.devices_rounded,
  'LINK' || 'TOPOLOGY' => Icons.hub_outlined,
  'SHARED COMPUTE' || 'SHARED PODS' => Icons.view_in_ar_outlined,
  'ATTENTION' || 'PENDING APPROVALS' => Icons.notifications_none_rounded,
  'APPS' => Icons.apps_rounded,
  'WORKSPACE' => Icons.folder_open_rounded,
  'STATUS' => Icons.sensors_rounded,
  'METRICS' || 'RESOURCES' => Icons.monitor_heart_outlined,
  'STORAGE' || 'SNAPSHOTS' => Icons.storage_rounded,
  'SECURITY' || 'GRANTS' => Icons.verified_user_outlined,
  'INFERENCE POOL' || 'ENDPOINTS' || 'UNIFIED ENDPOINT' => Icons.route_outlined,
  'CLUSTER' || 'CLUSTER RUN' => Icons.account_tree_outlined,
  'HARDWARE' => Icons.memory_rounded,
  'JOBS' => Icons.play_circle_outline_rounded,
  'OFFLINE' => Icons.cloud_off_outlined,
  'EVENT LOG' || 'AUDIT LOG' => Icons.history_rounded,
  _ => Icons.layers_outlined,
};

class TermPanel extends StatefulWidget {
  const TermPanel({
    super.key,
    required this.title,
    this.zh,
    required this.child,
    this.count,
    this.trailing,
    this.padding = const EdgeInsets.fromLTRB(14, 4, 14, 14),
    this.accent,
    this.flush = false,
    this.collapsible = false,
    this.initiallyExpanded = true,
    this.collapsedHint,
    this.icon,
    this.leadingIcon,
  });

  /// 名称；有 [zh] 时 [zh] 作为标题显示，这里的值只给无障碍与测试用。
  final String title;

  final CuteKind? icon;
  final IconData? leadingIcon;

  /// 中文名，作为标题显示
  final String? zh;
  final Widget child;
  final int? count;
  final Widget? trailing;
  final EdgeInsetsGeometry padding;

  /// 强调色（边框）：例如有待审批时用风险色
  final Color? accent;

  /// 内容贴边（表格用）
  final bool flush;

  /// 标题行可点：内容能整块收起。默认展开，行为和以前一样。
  final bool collapsible;

  /// 可收起时，第一次画出来的状态。
  final bool initiallyExpanded;

  /// 收起后标题下面那行灰色摘要。收起状态只剩一个标题，用户得知道
  /// 里面装的是什么，才敢决定要不要展开。
  final String? collapsedHint;

  @override
  State<TermPanel> createState() => _TermPanelState();
}

class _TermPanelState extends State<TermPanel> {
  late bool _expanded = widget.initiallyExpanded;

  @override
  void didUpdateWidget(covariant TermPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 换了内容（例如切到另一天的日志）就回到调用方给的初始状态，
    // 免得上一次手动收起的姿态跟着跑到别的面板上。
    if (oldWidget.initiallyExpanded != widget.initiallyExpanded ||
        oldWidget.collapsible != widget.collapsible) {
      _expanded = widget.initiallyExpanded;
    }
  }

  void _toggle() {
    if (!widget.collapsible) return;
    setState(() => _expanded = !_expanded);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final m = context.metrics;
    final name = widget.zh ?? widget.title;
    final collapsible = widget.collapsible;
    final open = !collapsible || _expanded;

    final header = Container(
      constraints: BoxConstraints(minHeight: m.isDesktop ? 52 : 48),
      padding: const EdgeInsets.fromLTRB(14, 6, 10, 6),
      child: Row(
        children: [
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: (widget.accent ?? c.brand).withValues(alpha: .10),
              borderRadius: BorderRadius.circular(9),
            ),
            child: Icon(
              widget.icon?.icon ??
                  widget.leadingIcon ??
                  _panelIcon(widget.title),
              color: widget.accent ?? c.brand,
              size: 17,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.text.titleLarge,
                  ),
                ),
                if (widget.count != null) ...[
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: (widget.accent ?? c.textPrimary).withValues(
                        alpha: widget.accent == null ? 0.08 : 0.16,
                      ),
                      borderRadius: BorderRadius.circular(m.radiusXs),
                    ),
                    child: Text(
                      '${widget.count}',
                      style: context.text.labelMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: widget.accent ?? c.textSecondary,
                        height: 1.3,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (widget.trailing != null)
            Flexible(
              child: Align(
                alignment: Alignment.centerRight,
                child: widget.trailing!,
              ),
            ),
          if (collapsible) ...[
            const SizedBox(width: 4),
            AnimatedRotation(
              // 展开时箭头朝上：点一下是「收起来」，和箭头指的方位一致。
              turns: _expanded ? 0.5 : 0,
              duration: CetMotion.of(context, CetMotion.fast),
              curve: CetMotion.standard,
              child: Icon(
                Icons.expand_more_rounded,
                size: 20,
                color: c.textMuted,
              ),
            ),
          ],
        ],
      ),
    );

    return Semantics(
      container: true,
      label: name,
      child: Container(
        decoration: BoxDecoration(
          color: c.surfaceRaised,
          border: Border.all(
            color: widget.accent == null
                ? c.borderSubtle
                : widget.accent!.withValues(alpha: 0.35),
          ),
          borderRadius: BorderRadius.circular(m.radiusLg),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (collapsible)
              Semantics(
                button: true,
                expanded: _expanded,
                label: '${_expanded ? '收起' : '展开'}$name',
                onTap: _toggle,
                child: ExcludeSemantics(
                  child: PressFeedback(
                    onTap: _toggle,
                    pressedScale: 1,
                    builder: (context, s) => ColoredBox(
                      color: s.pressed
                          ? c.textPrimary.withValues(alpha: 0.09)
                          : (s.hovered || s.focused
                                ? c.textPrimary.withValues(alpha: 0.05)
                                : Colors.transparent),
                      child: header,
                    ),
                  ),
                ),
              )
            else
              header,
            if (!open && widget.collapsedHint != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 0, 18, 12),
                child: Text(
                  widget.collapsedHint!,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: context.text.bodySmall?.copyWith(color: c.textMuted),
                ),
              ),
            // 收起时内容完全不建树：待审批卡片自带每秒倒计时，留在树里
            // 即使看不见也还在唤醒。
            if (open) ...[
              if (widget.flush) Divider(height: 1, color: c.borderSubtle),
              Padding(
                padding: widget.flush ? EdgeInsets.zero : widget.padding,
                child: widget.child,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- 按钮

enum ActionTone { normal, primary, danger }

/// 主操作用实色，表格内的次要操作保留轻量背景。
/// 危险动作用红色文字。[hint] 只放进悬停提示里，不画在按钮上。
class TermAction extends StatefulWidget {
  const TermAction(
    this.label, {
    super.key,
    this.onTap,
    this.tone = ActionTone.normal,
    this.hint,
    this.icon,
    this.dense = false,
    this.busy = false,
  });

  final String label;
  final VoidCallback? onTap;
  final ActionTone tone;

  /// 动作正在执行：显示转圈、不再响应点击，直到调用方把它置回 false。
  final bool busy;

  /// 快捷键提示，例如 `p`；只出现在悬停提示里
  final String? hint;
  final IconData? icon;
  final bool dense;

  @override
  State<TermAction> createState() => _TermActionState();
}

class _TermActionState extends State<TermAction> {
  @override
  Widget build(BuildContext context) {
    return PressFeedback(
      onTap: widget.busy ? null : widget.onTap,
      builder: (context, state) => _body(context, state),
    );
  }

  Widget _body(BuildContext context, PressState s) {
    final c = context.cet;
    final m = context.metrics;
    final enabled = widget.onTap != null && !widget.busy;
    final filled = widget.tone == ActionTone.primary && !widget.dense;
    final accent = switch (widget.tone) {
      ActionTone.normal => c.textPrimary,
      ActionTone.primary => c.brand,
      ActionTone.danger => c.critical,
    };

    // Pressed is one step darker than hovered, so a click reads as a click.
    final Color fg;
    final Color bg;
    if (!enabled) {
      fg = c.disabledText;
      bg = c.surfaceSunken;
    } else if (filled) {
      fg = c.onBrand;
      bg = s.pressed
          ? c.brandPressed
          : (s.hovered ? c.brandPressed.withValues(alpha: 0.9) : c.brand);
    } else if (widget.tone == ActionTone.normal) {
      fg = c.textPrimary;
      bg = c.textPrimary.withValues(
        alpha: s.pressed
            ? .16
            : s.hovered
            ? .11
            : .055,
      );
    } else {
      fg = accent;
      bg = accent.withValues(
        alpha: s.pressed
            ? .18
            : s.hovered
            ? .14
            : .09,
      );
    }
    final height = m.isDesktop && widget.dense ? 26.0 : m.controlHeight;
    // Keyboard focus draws a ring; it never changes the colours.
    final ring = s.focused
        ? Border.all(color: c.brand, width: 2)
        : (!filled && !widget.dense && widget.tone == ActionTone.normal
              ? Border.all(
                  color: enabled
                      ? c.borderSubtle
                      : c.borderSubtle.withValues(alpha: 0.7),
                )
              : null);
    Widget button = Semantics(
      container: true,
      button: true,
      enabled: enabled,
      label: widget.label,
      onTap: enabled ? widget.onTap : null,
      child: ExcludeSemantics(
        child: AnimatedContainer(
          duration: CetMotion.of(context, CetMotion.fast),
          constraints: BoxConstraints(minHeight: height),
          padding: EdgeInsets.symmetric(horizontal: widget.dense ? 8 : 11),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(
              widget.dense ? m.radiusXs : m.radiusSm,
            ),
            // 一般动作（非表格内的小按钮）带一圈淡边，才看得出是按钮
            border: ring,
          ),
          // Row + min: 垂直居中，但不会因为设了对齐就撑满父级宽度
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (widget.busy) ...[
                SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(strokeWidth: 1.8, color: fg),
                ),
                const SizedBox(width: 8),
              ] else if (widget.icon != null) ...[
                Icon(widget.icon, size: m.isDesktop ? 15 : 17, color: fg),
                const SizedBox(width: 6),
              ],
              Flexible(
                child: Text(
                  widget.label,
                  textAlign: TextAlign.center,
                  style: context.text.labelLarge?.copyWith(
                    fontSize: widget.dense ? 12 : 13,
                    color: fg,
                    fontWeight: filled || widget.tone != ActionTone.normal
                        ? FontWeight.w600
                        : FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (widget.hint != null && enabled) {
      button = Tooltip(
        message: '${widget.label}（快捷键 ${widget.hint}）',
        child: button,
      );
    }
    return button;
  }
}

/// 小键帽，用来提示快捷键。
class KeyCap extends StatelessWidget {
  const KeyCap(this.label, {super.key});
  final String label;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: c.textPrimary.withValues(alpha: 0.07),
        borderRadius: BorderRadius.circular(5),
      ),
      child: Text(
        label,
        style: context.text.labelMedium?.copyWith(
          fontSize: 11,
          height: 1.3,
          color: c.textSecondary,
        ),
      ),
    );
  }
}

/// 开关：圆角滑块，打开是品牌色。
class TermSwitch extends StatefulWidget {
  const TermSwitch({
    super.key,
    required this.value,
    required this.onChanged,
    this.semanticLabel,
  });
  final bool value;
  final ValueChanged<bool> onChanged;
  final String? semanticLabel;

  @override
  State<TermSwitch> createState() => _TermSwitchState();
}

class _TermSwitchState extends State<TermSwitch> {
  bool _hover = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final mobile = !context.metrics.isDesktop;
    final width = mobile ? 48.0 : 38.0;
    final height = mobile ? 28.0 : 22.0;
    final thumb = height - 6;
    final on = widget.value;
    // 按下时滑块拉长一截，松手回弹；悬停时轨道颜色加深，指向可点的东西。
    final track = on
        ? (_hover ? c.brandPressed : c.brand)
        : (_hover ? c.textMuted : c.borderStrong);
    return Semantics(
      container: true,
      toggled: on,
      label: widget.semanticLabel,
      onTap: () => widget.onChanged(!on),
      child: ExcludeSemantics(
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (_) => setState(() => _pressed = true),
            onTapUp: (_) => setState(() => _pressed = false),
            onTapCancel: () => setState(() => _pressed = false),
            onTap: () => widget.onChanged(!on),
            child: Padding(
              padding: EdgeInsets.symmetric(vertical: mobile ? 8 : 2),
              child: AnimatedContainer(
                duration: CetMotion.of(context, CetMotion.base),
                curve: CetMotion.standard,
                width: width,
                height: height,
                padding: const EdgeInsets.all(3),
                alignment: on ? Alignment.centerRight : Alignment.centerLeft,
                decoration: BoxDecoration(
                  color: track,
                  borderRadius: BorderRadius.circular(99),
                ),
                child: Container(
                  width: _pressed ? thumb + 5 : thumb,
                  height: thumb,
                  decoration: BoxDecoration(
                    color: on ? c.onBrand : c.surfaceRaised,
                    borderRadius: BorderRadius.circular(99),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- 量表与曲线

/// 进度条：圆角细条，宽度随容器；超过阈值换色。
class CellBar extends StatelessWidget {
  const CellBar({
    super.key,
    required this.value,
    this.color,
    this.thresholds = true,
    this.height = 6,
  });

  /// 0..100
  final double value;
  final Color? color;

  /// 80% 转琥珀、95% 转橙（资源占用用；任务进度不要用）
  final bool thresholds;
  final double height;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final v = value.clamp(0, 100).toDouble();
    final col = thresholds ? meterColor(c, v, base: color) : (color ?? c.brand);
    return SizedBox(
      height: height,
      child: TweenAnimationBuilder<double>(
        tween: Tween(end: v),
        duration: CetMotion.of(context, CetMotion.slow),
        curve: CetMotion.standard,
        builder: (_, t, _) => CustomPaint(
          size: Size.fromHeight(height),
          painter: _BarPainter(t, col, c.textPrimary.withValues(alpha: 0.1)),
        ),
      ),
    );
  }
}

class _BarPainter extends CustomPainter {
  _BarPainter(this.v, this.color, this.track);
  final double v;
  final Color color;
  final Color track;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0) return;
    final radius = Radius.circular(size.height / 2);
    canvas.drawRRect(
      RRect.fromRectAndRadius(Offset.zero & size, radius),
      Paint()..color = track,
    );
    if (v <= 0) return;
    // 有占用就至少画出一个圆头，0.5% 也看得见
    final w = math.max(size.height, size.width * v / 100);
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(0, 0, w, size.height), radius),
      Paint()..color = color,
    );
  }

  @override
  bool shouldRepaint(_BarPainter old) =>
      old.v != v || old.color != color || old.track != track;
}

/// 一行量表：标签 + 进度条 + 数值。
class MeterRow extends StatelessWidget {
  const MeterRow({
    super.key,
    required this.label,
    required this.value,
    this.text,
    this.color,
    this.thresholds = true,
    this.labelWidth = 38,
    this.textWidth = 56,
  });

  final String label;
  final double value;
  final String? text;
  final Color? color;
  final bool thresholds;
  final double labelWidth;
  final double textWidth;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final warn = thresholds && value >= 80;
    return Semantics(
      label: '$label ${text ?? '${value.round()}%'}',
      child: ExcludeSemantics(
        child: Row(
          children: [
            SizedBox(
              width: labelWidth,
              child: Text(
                label,
                style: context.text.bodySmall?.copyWith(color: c.textMuted),
              ),
            ),
            Expanded(
              child: CellBar(
                value: value,
                color: color,
                thresholds: thresholds,
              ),
            ),
            const SizedBox(width: 10),
            SizedBox(
              width: textWidth,
              child: Text(
                text ?? '${value.round()}%',
                textAlign: TextAlign.right,
                maxLines: 1,
                overflow: TextOverflow.clip,
                style: context.text.bodySmall?.copyWith(
                  color: warn ? meterColor(c, value) : c.textPrimary,
                  fontWeight: warn ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 迷你曲线：一排圆角细柱，最新一根最亮。
class BlockSpark extends StatelessWidget {
  const BlockSpark({
    super.key,
    required this.values,
    this.color,
    this.height = 22,
    this.max = 100,
  });
  final List<double> values;
  final Color? color;
  final double height;
  final double max;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return SizedBox(
      height: height,
      width: double.infinity,
      child: CustomPaint(
        painter: _SparkBars(values, color ?? c.series[0], c.borderSubtle, max),
      ),
    );
  }
}

class ListenableBlockSpark extends StatelessWidget {
  const ListenableBlockSpark({
    super.key,
    required this.source,
    this.color,
    this.height = 22,
    this.max = 100,
  });
  final ValueNotifier<List<double>> source;
  final Color? color;
  final double height;
  final double max;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<List<double>>(
    valueListenable: source,
    builder: (_, v, _) =>
        BlockSpark(values: v, color: color, height: height, max: max),
  );
}

class _SparkBars extends CustomPainter {
  _SparkBars(this.values, this.color, this.base, this.max);
  final List<double> values;
  final Color color;
  final Color base;
  final double max;

  @override
  void paint(Canvas canvas, Size size) {
    if (values.isEmpty || size.width <= 0) return;
    const gap = 2.0;
    // 固定 60 格：数据还不够 60 个时靠右排列，新数据从右边长出来，柱子宽度不会忽大忽小
    const capacity = 60;
    final slots = math.max(
      1,
      math.min(capacity, ((size.width + gap) / (2.5 + gap)).floor()),
    );
    final data = values.length > slots
        ? values.sublist(values.length - slots)
        : values;
    final w = (size.width - gap * (slots - 1)) / slots;
    final top = math.max(max, 1);
    final offset = slots - data.length;
    for (var i = 0; i < data.length; i++) {
      final f = (data[i] / top).clamp(0.0, 1.0);
      final h = math.max(2.0, f * size.height);
      final age = (i + 1) / data.length; // 越新越亮
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH((offset + i) * (w + gap), size.height - h, w, h),
          Radius.circular(math.min(w / 2, 1.5)),
        ),
        Paint()..color = color.withValues(alpha: 0.3 + 0.7 * age),
      );
    }
  }

  @override
  bool shouldRepaint(_SparkBars old) => true;
}

// ---------------------------------------------------------------- 指标卡

class Kpi {
  const Kpi(
    this.label,
    this.value, {
    this.zh,
    this.unit,
    this.sub,
    this.level,
    this.icon,
  });

  /// 名称（有 [zh] 时 [zh] 显示，这里只给无障碍用）
  final String label;

  /// 中文名，作为标签显示
  final String? zh;
  final String value;
  final String? unit;
  final String? sub;
  final StatusLevel? level;
  final IconData? icon;
}

/// 宽屏将读数排成连续的仪表带，窄屏按行显示。
///
/// 窄屏上换成一张「名称 → 数值」的紧凑清单。手机宽度下这些卡片只能排两列，
/// 五六个指标就是三到四行、三百多像素——首屏全给了指标，真正要看的列表
/// 得滑一屏才露头。清单把同样的信息压进一张卡，高度大约是卡片版的一半。
class KpiStrip extends StatelessWidget {
  const KpiStrip({super.key, required this.items});
  final List<Kpi> items;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, box) {
        if (items.isEmpty) return const SizedBox.shrink();
        // 按可用宽度判断，而不是窗口宽度：侧栏展开、分栏预览里同一块
        // 指标条也可能只剩手机那么宽，那时卡片同样排不下。
        if (box.maxWidth < 600) return _DenseKpiStrip(items: items);
        final cols = math.min((box.maxWidth / 122).floor(), items.length);
        final rowCount = (items.length / cols).ceil();
        final perRow = (items.length / rowCount).ceil();
        return DecoratedBox(
          decoration: BoxDecoration(
            color: context.cet.surfaceRaised,
            border: Border.all(color: context.cet.borderSubtle),
            borderRadius: BorderRadius.circular(context.metrics.radiusLg),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var start = 0; start < items.length; start += perRow) ...[
                if (start > 0) const Divider(),
                Row(
                  children: [
                    for (
                      var index = start;
                      index < math.min(start + perRow, items.length);
                      index++
                    ) ...[
                      if (index != start)
                        const SizedBox(
                          height: 64,
                          child: VerticalDivider(width: 1),
                        ),
                      Expanded(child: _KpiCell(items[index])),
                    ],
                  ],
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

class _KpiCell extends StatelessWidget {
  const _KpiCell(this.k);
  final Kpi k;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final color = k.level?.color(c) ?? c.brand;
    return Semantics(
      label:
          '${k.label} ${k.value}${k.unit ?? ''}${k.sub != null ? '，${k.sub}' : ''}',
      child: ExcludeSemantics(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  if (k.icon != null) ...[
                    Container(
                      width: 22,
                      height: 22,
                      decoration: BoxDecoration(
                        color: color.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      alignment: Alignment.center,
                      child: Icon(k.icon, size: 13, color: color),
                    ),
                    const SizedBox(width: 7),
                  ],
                  Flexible(
                    child: Text(
                      k.zh ?? k.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.text.bodySmall,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    Text(
                      k.value,
                      style: context.text.displayMedium?.copyWith(
                        color: k.level == null ? c.textPrimary : color,
                        fontSize: 27,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (k.unit != null) ...[
                      const SizedBox(width: 5),
                      Text(k.unit!, style: context.text.bodyMedium),
                    ],
                  ],
                ),
              ),
              if (k.sub != null)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    k.sub!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.text.bodySmall?.copyWith(color: c.textMuted),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 窄屏的指标清单：一张卡、一行一个指标，名称在左、数值在右。
/// 同样的信息，高度只有卡片版的一半，首屏留给下面的列表。
class _DenseKpiStrip extends StatelessWidget {
  const _DenseKpiStrip({required this.items});
  final List<Kpi> items;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 3),
      decoration: BoxDecoration(
        color: c.surfaceRaised,
        border: Border.all(color: c.borderSubtle),
        borderRadius: BorderRadius.circular(context.metrics.radiusMd),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) Container(height: 1, color: c.borderSubtle),
            _DenseKpiRow(items[i]),
          ],
        ],
      ),
    );
  }
}

class _DenseKpiRow extends StatelessWidget {
  const _DenseKpiRow(this.k);
  final Kpi k;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final color = k.level == null ? c.textPrimary : k.level!.color(c);
    return Semantics(
      label:
          '${k.label} ${k.value}${k.unit ?? ''}${k.sub != null ? '，${k.sub}' : ''}',
      child: ExcludeSemantics(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(
            children: [
              if (k.icon != null) ...[
                Container(
                  width: 20,
                  height: 20,
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  alignment: Alignment.center,
                  child: Icon(k.icon, size: 12, color: color),
                ),
                const SizedBox(width: 7),
              ],
              if (k.level != null) ...[
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: color,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 6),
              ],
              Text(
                k.zh ?? k.label,
                style: context.text.bodyMedium?.copyWith(
                  color: c.textSecondary,
                ),
              ),
              if (k.sub != null) ...[
                // 说明用括号括起来：它自己常常就带「·」分隔（「3 运行 ·
                // 0 暂停」），再拿分隔点接在名称后面，一行里会出现三个
                // 同级的点，读起来像并列的三个名称。
                Expanded(
                  child: Text(
                    '（${k.sub!}）',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.text.bodySmall?.copyWith(color: c.textMuted),
                  ),
                ),
              ] else
                const Spacer(),
              const SizedBox(width: 10),
              Text(
                k.value,
                style: context.text.titleLarge?.copyWith(color: color),
              ),
              if (k.unit != null) ...[
                const SizedBox(width: 4),
                Text(
                  k.unit!,
                  style: context.text.bodySmall?.copyWith(
                    color: c.textSecondary,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- 表格
class TermColumn {
  const TermColumn(
    this.title, {
    this.width,
    this.flex = 1,
    this.align = Alignment.centerLeft,
    this.priority = 1,
    this.sortable = false,
  });

  final String title;

  /// 固定宽度；为空则按 [flex] 分剩余空间
  final double? width;
  final int flex;
  final Alignment align;

  /// 1 = 始终显示；2 = 窗口 ≥ 680 时显示；3 = 窗口 ≥ 1000 时显示
  final int priority;
  final bool sortable;
}

/// 表格：表头是次级文字色的小标题，行之间只有一条淡线，悬停高亮，选中行有底色和左侧强调条。
class TermTable<T> extends StatelessWidget {
  const TermTable({
    super.key,
    required this.columns,
    required this.rows,
    required this.cells,
    required this.rowKey,
    this.onTap,
    this.onMenu,
    this.activeKey,
    this.selected,
    this.onToggle,
    this.onToggleAll,
    this.checkboxLabel,
    this.toggleAllLabel,
    this.selectable,
    this.sortColumn,
    this.sortAscending = true,
    this.onSort,
    this.emptyText = '没有数据',
  });

  final List<TermColumn> columns;
  final List<T> rows;

  /// 返回与 [columns] 一一对应的单元格
  final List<Widget> Function(BuildContext context, T row) cells;
  final String Function(T row) rowKey;
  final ValueChanged<T>? onTap;

  /// 右键行时给出全局坐标，由页面决定菜单内容。
  final void Function(T row, Offset at)? onMenu;
  final String? activeKey;

  /// 多选：传入已选键集合即启用复选列
  final Set<String>? selected;
  final void Function(T row, bool value)? onToggle;
  final ValueChanged<bool>? onToggleAll;

  /// 行复选框的无障碍名称；不给时用通用名称。
  final String Function(T row)? checkboxLabel;

  /// 表头全选复选框的无障碍名称。
  final String? toggleAllLabel;

  /// 这一行是否允许勾选。只读 / 租户身份下批量操作不可用，
  /// 对应的行不画复选框，表头全选也只覆盖可勾选的行。
  final bool Function(T row)? selectable;
  final int? sortColumn;
  final bool sortAscending;
  final ValueChanged<int>? onSort;
  final String emptyText;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final rowH = context.metrics.rowHeight;
    return LayoutBuilder(
      builder: (context, box) {
        final tier = box.maxWidth >= 1000 ? 3 : (box.maxWidth >= 680 ? 2 : 1);
        final visible = [
          for (var i = 0; i < columns.length; i++)
            if (columns[i].priority <= tier) i,
        ];
        final selectableRows = selected == null
            ? <T>[]
            : [
                for (final row in rows)
                  if (selectable == null || selectable!(row)) row,
              ];
        final checks =
            selected != null && (rows.isEmpty || selectableRows.isNotEmpty);

        Widget cellBox(int i, Widget child) {
          final col = columns[i];
          final box = Align(alignment: col.align, child: child);
          return col.width != null
              ? SizedBox(width: col.width, child: box)
              : Expanded(flex: col.flex, child: box);
        }

        Widget checkbox(String label, bool value, ValueChanged<bool>? cb) =>
            SizedBox(
              width: 30,
              child: MergeSemantics(
                child: Semantics(
                  label: label,
                  checked: value,
                  child: InkWell(
                    onTap: cb == null ? null : () => cb(!value),
                    child: Center(
                      child: Container(
                        width: 16,
                        height: 16,
                        decoration: BoxDecoration(
                          color: value ? c.brand : Colors.transparent,
                          border: Border.all(
                            color: value ? c.brand : c.borderStrong,
                          ),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: value
                            ? Icon(
                                Icons.check_rounded,
                                size: 12,
                                color: c.onBrand,
                              )
                            : null,
                      ),
                    ),
                  ),
                ),
              ),
            );

        final allSelected =
            checks &&
            selectableRows.isNotEmpty &&
            selectableRows.every((r) => selected!.contains(rowKey(r)));

        final header = Container(
          height: 36,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: c.surfaceSunken,
            border: Border(bottom: BorderSide(color: c.borderSubtle)),
          ),
          child: Row(
            children: [
              if (checks)
                checkbox(
                  allSelected ? '取消全选' : (toggleAllLabel ?? '全选'),
                  allSelected,
                  selectableRows.isEmpty ? null : onToggleAll,
                ),
              for (final i in visible)
                cellBox(
                  i,
                  InkWell(
                    onTap: columns[i].sortable && onSort != null
                        ? () => onSort!(i)
                        : null,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 4,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              columns[i].title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: context.text.labelMedium?.copyWith(
                                fontWeight: FontWeight.w500,
                                color: sortColumn == i
                                    ? c.textPrimary
                                    : c.textMuted,
                              ),
                            ),
                          ),
                          if (sortColumn == i)
                            Text(
                              sortAscending ? ' ↑' : ' ↓',
                              style: context.text.labelMedium?.copyWith(
                                color: c.brand,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );

        if (rows.isEmpty) {
          return Column(
            children: [
              header,
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 28),
                child: Text(
                  emptyText,
                  style: context.text.bodyMedium?.copyWith(color: c.textMuted),
                ),
              ),
            ],
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            header,
            for (final r in rows)
              _TermRow(
                height: rowH,
                active: activeKey != null && activeKey == rowKey(r),
                checked: checks && selected!.contains(rowKey(r)),
                onTap: onTap == null ? null : () => onTap!(r),
                onMenu: onMenu == null ? null : (at) => onMenu!(r, at),
                child: Row(
                  children: [
                    if (checks)
                      if (selectable == null || selectable!(r))
                        checkbox(
                          checkboxLabel?.call(r) ?? '选择此行',
                          selected!.contains(rowKey(r)),
                          onToggle == null ? null : (v) => onToggle!(r, v),
                        )
                      else
                        const SizedBox(width: 30),
                    ...(() {
                      final all = cells(context, r);
                      return [
                        for (final i in visible)
                          cellBox(
                            i,
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                              ),
                              child: all[i],
                            ),
                          ),
                      ];
                    })(),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }
}

class _TermRow extends StatelessWidget {
  const _TermRow({
    required this.child,
    required this.height,
    required this.active,
    required this.checked,
    this.onTap,
    this.onMenu,
  });
  final Widget child;
  final double height;
  final bool active;
  final bool checked;
  final VoidCallback? onTap;
  final ValueChanged<Offset>? onMenu;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return PressFeedback(
      onTap: onTap,
      onSecondaryTapDown: onMenu == null
          ? null
          : (details) => onMenu!(details.globalPosition),
      pressedScale: 1,
      builder: (context, s) {
        final bg = active
            ? c.brandSoft
            : checked
            ? c.brandSoft.withValues(alpha: 0.5)
            : (s.pressed
                  ? c.textPrimary.withValues(alpha: 0.09)
                  : (s.hovered || s.focused
                        ? c.textPrimary.withValues(alpha: 0.05)
                        : Colors.transparent));
        return Container(
          constraints: BoxConstraints(minHeight: height),
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: bg,
            border: Border(
              left: BorderSide(
                color: active || s.focused ? c.brand : Colors.transparent,
                width: 2,
              ),
              bottom: BorderSide(color: c.borderSubtle.withValues(alpha: 0.7)),
            ),
          ),
          alignment: Alignment.centerLeft,
          child: child,
        );
      },
    );
  }
}

// ---------------------------------------------------------------- 小件

/// 等价的命令行：给想复制命令的人看，放在详情和确认框里，不放在页面标题上。
class CommandLine extends StatelessWidget {
  const CommandLine(this.command, {super.key, this.trailing});
  final String command;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: c.surfaceSunken,
        borderRadius: BorderRadius.circular(context.metrics.radiusSm),
      ),
      child: Row(
        children: [
          Text(r'$ ', style: monoStyle(context, size: 12, color: c.textMuted)),
          Flexible(
            child: Text(
              command,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: monoStyle(context, size: 12, color: c.textSecondary),
            ),
          ),
          if (trailing != null) ...[const Spacer(), trailing!],
        ],
      ),
    );
  }
}

/// 命令片段：等宽字体、`$` 提示符、整段可复制。
///
/// 手机上一行只放得下 ~38 个字符，而 `export OPENAI_BASE_URL=http://127.0.0.1:4788/v1`
/// 有 49 个：交给 Text 自动换行会从 URL 中间劈成 `http://` / `127.0.0.1:4788/v1`，
/// `claude mcp add …` 则会在 `--` 和 `profile` 之间断开。这里自己按空格折行、
/// 悬挂缩进对齐到提示符右侧，超长参数才退到 `=` 后断，读起来和终端里一样。
class CodeBlock extends StatelessWidget {
  const CodeBlock(this.code, {super.key, this.prompt = r'$ '});

  /// 要显示的原文；`复制` 复制的是它，不是折行后的样子。
  final String code;

  /// 每行开头的提示符；传 null 表示不画（纯输出块）。
  final String? prompt;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final compact = context.windowClass.isCompact;
    final style = monoStyle(
      context,
      size: compact ? 11.5 : 12,
      color: c.textPrimary,
    );
    final promptStyle = style.copyWith(color: c.brand);
    // 等宽字体每字符约 0.6em，够估算了。
    final charWidth = style.fontSize! * 0.6;
    final promptWidth = _cells(prompt ?? '') * charWidth;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(10, 8, 8, 6),
      decoration: BoxDecoration(
        color: c.surfaceSunken,
        border: Border.all(color: c.borderSubtle),
        borderRadius: BorderRadius.circular(context.metrics.radiusSm),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LayoutBuilder(
            builder: (context, box) {
              // 留一个字符余量，免得正好卡在换行边界上又被 Text 折一次。
              final capacity =
                  ((box.maxWidth - promptWidth) / charWidth).floor() - 1;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final line in code.split('\n'))
                    for (final (i, seg) in _wrap(line, capacity).indexed)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 2),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (prompt != null)
                              SizedBox(
                                width: promptWidth,
                                child: Text(
                                  i == 0 ? prompt! : '',
                                  style: promptStyle,
                                ),
                              ),
                            Expanded(child: SelectableText(seg, style: style)),
                          ],
                        ),
                      ),
                ],
              );
            },
          ),
          Align(
            alignment: Alignment.centerRight,
            child: CopyText(
              code,
              display: '复制',
              style: context.text.bodySmall?.copyWith(color: c.brand),
            ),
          ),
        ],
      ),
    );
  }

  /// 终端单元格宽度：CJK 与全角标点占两格。
  static int _cells(String s) {
    var n = 0;
    for (final r in s.runes) {
      n +=
          r >= 0x1100 &&
              (r <= 0x115f ||
                  (r >= 0x2e80 && r <= 0xa4cf) ||
                  (r >= 0xac00 && r <= 0xd7a3) ||
                  (r >= 0xf900 && r <= 0xfaff) ||
                  (r >= 0xfe30 && r <= 0xfe6f) ||
                  (r >= 0xff00 && r <= 0xff60) ||
                  (r >= 0xffe0 && r <= 0xffe6))
          ? 2
          : 1;
    }
    return n;
  }

  /// 按空格贪心折行；单段比一行还长时退到 `=` 后断，实在没有就硬断。
  static List<String> _wrap(String line, int capacity) {
    if (capacity < 12 || _cells(line) <= capacity) return [line];
    final out = <String>[];
    var rest = line;
    while (_cells(rest) > capacity) {
      var used = 0;
      var space = -1;
      var eq = -1;
      for (var i = 0; i < rest.length; i++) {
        used += _cells(rest[i]);
        if (used > capacity) break;
        if (rest[i] == ' ') space = i;
        if (rest[i] == '=') eq = i;
      }
      var cut = space;
      // `export FOO=…` 里第一个空格在 6，按它断会把 `export` 单独留在行首，
      // 不如断在 `=` 后面。
      if (eq > 0 && (cut <= 8 || cut < eq)) cut = eq + 1;
      if (cut <= 0) cut = rest.length;
      out.add(rest.substring(0, cut).trimRight());
      rest = rest.substring(cut).trimLeft();
    }
    if (rest.isNotEmpty) out.add(rest);
    return out;
  }
}

/// 复制到剪贴板的行内文本
class CopyText extends StatelessWidget {
  const CopyText(this.text, {super.key, this.display, this.style});
  final String text;
  final String? display;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: '点击复制',
      child: PressFeedback(
        onTap: () {
          Clipboard.setData(ClipboardData(text: text));
          ScaffoldMessenger.maybeOf(context)
            ?..hideCurrentSnackBar()
            ..showSnackBar(
              const SnackBar(
                content: Text('已复制'),
                duration: Duration(seconds: 1),
              ),
            );
        },
        pressedScale: 0.98,
        builder: (context, s) => Container(
          decoration: BoxDecoration(
            color: s.pressed
                ? context.cet.textPrimary.withValues(alpha: 0.1)
                : (s.hovered || s.focused
                      ? context.cet.textPrimary.withValues(alpha: 0.05)
                      : Colors.transparent),
            borderRadius: BorderRadius.circular(4),
          ),
          child: Text(
            display ?? text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: style ?? context.text.bodySmall,
          ),
        ),
      ),
    );
  }
}

/// 一行 `key  value`，用在详情面板里。
class KvLine extends StatelessWidget {
  const KvLine(
    this.k,
    this.v, {
    super.key,
    this.valueColor,
    this.keyWidth = 92,
    this.trailing,
  });
  final String k;
  final String v;
  final Color? valueColor;
  final double keyWidth;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: keyWidth,
            child: Text(
              k,
              style: context.text.bodySmall?.copyWith(color: c.textMuted),
            ),
          ),
          Expanded(
            child: Text(
              v,
              style: context.text.bodyLarge?.copyWith(
                color: valueColor ?? c.textPrimary,
              ),
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}

/// 过滤用的小药丸：选中是品牌色底，没选中是淡底。
class TermChip extends StatelessWidget {
  const TermChip(
    this.label, {
    super.key,
    required this.selected,
    required this.onTap,
    this.count,
  });
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final int? count;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final mobile = !context.metrics.isDesktop;
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      onTap: onTap,
      child: ExcludeSemantics(
        child: PressFeedback(
          onTap: onTap,
          builder: (context, s) => AnimatedContainer(
            duration: CetMotion.of(context, CetMotion.fast),
            padding: EdgeInsets.symmetric(
              horizontal: 12,
              vertical: mobile ? 9 : 5,
            ),
            decoration: BoxDecoration(
              color: selected
                  ? (s.pressed ? c.brand.withValues(alpha: 0.22) : c.brandSoft)
                  : (s.pressed
                        ? c.textPrimary.withValues(alpha: 0.14)
                        : (s.hovered
                              ? c.textPrimary.withValues(alpha: 0.09)
                              : c.textPrimary.withValues(alpha: 0.05))),
              borderRadius: BorderRadius.circular(20),
              border: s.focused ? Border.all(color: c.brand, width: 2) : null,
            ),
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: label,
                    style: context.text.labelLarge?.copyWith(
                      fontSize: 12.5,
                      color: selected ? c.brand : c.textPrimary,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    ),
                  ),
                  if (count != null)
                    TextSpan(
                      text: '  $count',
                      style: context.text.labelMedium?.copyWith(
                        color: selected ? c.brand : c.textMuted,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 一个指标块：标题 + 当前值 + 一行块状曲线。
class MetricBlock extends StatelessWidget {
  const MetricBlock({
    super.key,
    required this.label,
    required this.value,
    this.caption,
    required this.source,
    this.color,
    this.percent,
    this.max = 100,
  });
  final String label;
  final String value;
  final String? caption;
  final ValueNotifier<List<double>> source;
  final Color? color;

  /// 提供时按阈值着色并显示方块条
  final double? percent;
  final double max;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final warn = percent != null && percent! >= 80;
    final col = percent == null
        ? (color ?? c.series[0])
        : meterColor(c, percent!, base: color);
    return Semantics(
      label: '$label $value${caption != null ? '，$caption' : ''}',
      child: ExcludeSemantics(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: color ?? c.series[0],
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 8),
                Text(label, style: context.text.bodySmall),
                const Spacer(),
                if (warn)
                  Icon(Icons.warning_amber_rounded, size: 15, color: col),
                if (warn) const SizedBox(width: 3),
                Text(
                  value,
                  style: context.text.titleLarge?.copyWith(
                    color: warn ? col : c.textPrimary,
                  ),
                ),
              ],
            ),
            if (caption != null)
              Padding(
                padding: const EdgeInsets.only(top: 1, left: 15),
                child: Text(
                  caption!,
                  style: context.text.bodySmall,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            const SizedBox(height: 6),
            ListenableBlockSpark(
              source: source,
              color: color,
              height: 26,
              max: max,
            ),
          ],
        ),
      ),
    );
  }
}
