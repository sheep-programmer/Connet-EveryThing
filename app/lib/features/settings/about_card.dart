import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/protocol.dart' show CoreInfo;
import '../../data/models.dart' show IsolationTierX;
import '../../design/motion.dart';
import '../../design/theme.dart' show monoStyle;
import '../../design/tokens.dart';
import '../../design/widgets/cet_logo.dart';
import '../../design/widgets/press_feedback.dart';
import '../../design/widgets/status.dart';

class AboutCard extends StatelessWidget {
  const AboutCard({super.key, required this.info});

  final CoreInfo info;

  @override
  Widget build(BuildContext context) {
    final palette = context.cet;
    final metrics = context.metrics;
    final version = appBuildName;
    void open() => showDialog<void>(
      context: context,
      builder: (_) => _AboutDialog(info: info),
    );

    return Semantics(
      button: true,
      label: ['关于 CET', ?version, if (info.isFallback) '已切换到演示模式'].join('，'),
      onTap: open,
      excludeSemantics: true,
      child: PressFeedback(
        key: const ValueKey('about-details'),
        onTap: open,
        hoveredLift: 0.015,
        pressedScale: 0.995,
        builder: (context, state) {
          final active = state.hovered || state.focused;
          return AnimatedContainer(
            duration: CetMotion.of(context, CetMotion.fast),
            curve: CetMotion.standard,
            padding: EdgeInsets.symmetric(
              vertical: 14,
              horizontal: metrics.isDesktop ? 18 : 14,
            ),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(metrics.radiusLg),
              border: Border.all(
                color: active ? palette.brand : palette.borderSubtle,
              ),
              gradient: LinearGradient(
                colors: [palette.brandSoft, palette.surfaceRaised],
                stops: const [0, 0.62],
              ),
            ),
            child: Row(
              children: [
                const CetLogo(size: 42),
                const SizedBox(width: 10),
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, bounds) => Row(
                      children: [
                        ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: bounds.maxWidth,
                          ),
                          child: Wrap(
                            spacing: 10,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text('CET', style: context.text.headlineLarge),
                              if (version != null)
                                Text(
                                  'v$version',
                                  style: monoStyle(
                                    context,
                                    color: palette.textSecondary,
                                  ),
                                ),
                            ],
                          ),
                        ),
                        Expanded(
                          child: CustomPaint(
                            size: const Size.fromHeight(40),
                            painter: _SignalPainter(palette.brand),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                if (info.isFallback) ...[
                  Icon(
                    Icons.warning_amber_rounded,
                    size: 18,
                    color: palette.warning,
                  ),
                  const SizedBox(width: 6),
                ],
                Text(
                  '关于',
                  style: context.text.labelLarge?.copyWith(
                    color: active ? palette.brand : palette.textSecondary,
                  ),
                ),
                const SizedBox(width: 4),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: palette.textMuted,
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _SignalPainter extends CustomPainter {
  const _SignalPainter(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width < 60) return;
    final width = size.width.clamp(0.0, 320.0);
    canvas.translate(size.width - width, size.height / 2);
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2
      ..shader = LinearGradient(
        colors: [
          color.withValues(alpha: 0),
          color.withValues(alpha: 0.48),
          color.withValues(alpha: 0),
        ],
        stops: const [0, 0.62, 1],
      ).createShader(Rect.fromLTWH(0, -20, width, 40));
    for (final (height, offset) in [(-13.0, 0.43), (0.0, 0.74), (13.0, 0.57)]) {
      final path = Path()
        ..moveTo(0, 0)
        ..cubicTo(width * 0.32, 0, width * 0.3, height, width * 0.5, height)
        ..cubicTo(width * 0.76, height, width * 0.6, 0, width, 0);
      canvas.drawPath(path, stroke);
      final metric = path.computeMetrics().first;
      final node = metric.getTangentForOffset(metric.length * offset)!.position;
      canvas.drawCircle(
        node,
        5,
        Paint()..color = color.withValues(alpha: 0.12),
      );
      canvas.drawCircle(
        node,
        2.1,
        Paint()..color = color.withValues(alpha: 0.82),
      );
    }
  }

  @override
  bool shouldRepaint(_SignalPainter oldDelegate) => color != oldDelegate.color;
}

class _AboutDialog extends StatelessWidget {
  const _AboutDialog({required this.info});
  final CoreInfo info;

  @override
  Widget build(BuildContext context) {
    final palette = context.cet;
    final caps = info.capabilities;
    final version = [
      if (appBuildName case final version?) 'v$version',
      if (appBuildNumber case final build?) '($build)',
    ].join(' ');
    final note = info.note?.trim();
    return Dialog(
      insetPadding: const EdgeInsets.all(16),
      constraints: const BoxConstraints(maxWidth: 412),
      backgroundColor: palette.surfaceRaised,
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                const CetLogo(size: 46),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('关于 CET', style: context.text.headlineMedium),
                      if (version.isNotEmpty)
                        Text(
                          version,
                          style: monoStyle(context, color: palette.textMuted),
                        ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '关闭',
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close_rounded, size: 19),
                ),
              ],
            ),
            const SizedBox(height: 18),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: palette.surfaceSunken,
                borderRadius: BorderRadius.circular(context.metrics.radiusMd),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '${info.name} ${info.version}'.trim(),
                        style: context.text.titleSmall,
                      ),
                      Tag(
                        info.isLive ? '本机核心' : '演示模式',
                        color: info.isLive ? palette.good : palette.warning,
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    [
                      if (info.backend.isNotEmpty) info.backend,
                      if (info.platform.isNotEmpty) info.platform,
                      '协议 v${info.protocolVersion}',
                      'ABI v${info.abiVersion}',
                    ].join('  ·  '),
                    style: monoStyle(context, color: palette.textSecondary),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            for (final (icon, label, available) in [
              (Icons.desktop_windows_outlined, '屏幕采集', caps.screenCapture),
              (Icons.mouse_outlined, '远程输入', caps.inputInjection),
              (Icons.graphic_eq_rounded, '音频采集', caps.audioCapture),
              (Icons.memory_rounded, 'GPU', caps.gpu),
            ])
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(
                  children: [
                    Icon(icon, size: 17, color: palette.textMuted),
                    const SizedBox(width: 10),
                    Expanded(child: Text(label, style: context.text.bodyLarge)),
                    Tooltip(
                      message: available ? '支持' : '不支持',
                      child: Icon(
                        available
                            ? Icons.check_circle_rounded
                            : Icons.remove_circle_outline,
                        size: 17,
                        color: available ? palette.good : palette.textMuted,
                      ),
                    ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(
                children: [
                  Icon(
                    Icons.layers_outlined,
                    size: 17,
                    color: palette.textMuted,
                  ),
                  const SizedBox(width: 10),
                  Expanded(child: Text('隔离级别', style: context.text.bodyLarge)),
                  Expanded(
                    child: Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 4,
                      runSpacing: 4,
                      children: [
                        if (caps.isolationTiers.isEmpty) const Tag('无'),
                        for (final tier in caps.isolationTiers)
                          Tooltip(message: tier.label, child: Tag(tier.code)),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            if (note != null && note.isNotEmpty) ...[
              const SizedBox(height: 6),
              const Divider(),
              ExpansionTile(
                initiallyExpanded: info.isFallback,
                tilePadding: EdgeInsets.zero,
                minTileHeight: 44,
                shape: const Border(),
                childrenPadding: const EdgeInsets.only(bottom: 4),
                expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
                title: Text(
                  info.isFallback ? '已切换到演示模式' : '诊断信息',
                  style: context.text.titleSmall?.copyWith(
                    color: info.isFallback
                        ? palette.warning
                        : palette.textSecondary,
                  ),
                ),
                children: [SelectableText(note, style: context.text.bodySmall)],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
