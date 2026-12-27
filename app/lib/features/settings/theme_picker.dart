import 'package:flutter/material.dart';

import '../../design/motion.dart';
import '../../design/tokens.dart';
import '../../design/widgets/press_feedback.dart';

class SettingsThemePicker extends StatelessWidget {
  const SettingsThemePicker({
    super.key,
    required this.mode,
    required this.onChanged,
  });

  final ThemeMode mode;
  final ValueChanged<ThemeMode> onChanged;

  @override
  Widget build(BuildContext context) {
    final palette = context.cet;
    final radius = BorderRadius.circular(context.metrics.radiusMd);
    return LayoutBuilder(
      builder: (context, constraints) {
        final height = (constraints.maxWidth / 5).clamp(52.0, 88.0);
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: constraints.maxWidth < 400 ? 8 : 14,
          children: [
            for (final (value, label) in [
              (ThemeMode.dark, '深色'),
              (ThemeMode.light, '浅色'),
              (ThemeMode.system, '跟随系统'),
            ])
              Expanded(
                child: Semantics(
                  button: true,
                  selected: mode == value,
                  inMutuallyExclusiveGroup: true,
                  label: label,
                  onTap: () => onChanged(value),
                  excludeSemantics: true,
                  child: PressFeedback(
                    onTap: () => onChanged(value),
                    hoveredLift: 0.015,
                    pressedScale: 0.985,
                    builder: (context, state) {
                      final selected = mode == value;
                      final highlighted = state.hovered || state.focused;
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          AnimatedContainer(
                            height: height,
                            duration: CetMotion.of(context, CetMotion.fast),
                            curve: CetMotion.standard,
                            clipBehavior: Clip.antiAlias,
                            decoration: BoxDecoration(borderRadius: radius),
                            foregroundDecoration: BoxDecoration(
                              borderRadius: radius,
                              border: Border.all(
                                color: selected || highlighted
                                    ? palette.brand
                                    : palette.borderStrong,
                                width: selected ? 2 : 1,
                              ),
                            ),
                            child: CustomPaint(
                              painter: _WorkspacePreview(value),
                              child: selected
                                  ? Align(
                                      alignment: Alignment.topRight,
                                      child: Container(
                                        margin: const EdgeInsets.all(6),
                                        padding: const EdgeInsets.all(2),
                                        decoration: BoxDecoration(
                                          color: palette.brand,
                                          shape: BoxShape.circle,
                                        ),
                                        child: Icon(
                                          Icons.check_rounded,
                                          size: 13,
                                          color: palette.onBrand,
                                        ),
                                      ),
                                    )
                                  : null,
                            ),
                          ),
                          const SizedBox(height: 7),
                          Text(
                            label,
                            textAlign: TextAlign.center,
                            style: context.text.labelLarge?.copyWith(
                              color: selected
                                  ? palette.brand
                                  : palette.textSecondary,
                              fontWeight: selected
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _WorkspacePreview extends CustomPainter {
  const _WorkspacePreview(this.mode);
  final ThemeMode mode;

  @override
  void paint(Canvas canvas, Size size) {
    final width = size.width;
    final height = size.height;
    final rail = width * 0.23;
    final paint = Paint();
    void drawWorkspace(CetPalette palette) {
      void bar(
        double left,
        double top,
        double length,
        double thickness,
        Color color,
      ) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(left, top, length, thickness),
            const Radius.circular(2),
          ),
          paint..color = color,
        );
      }

      canvas.drawRect(Offset.zero & size, paint..color = palette.surfaceBase);
      canvas.drawRect(
        Rect.fromLTWH(0, 0, rail, height),
        paint..color = palette.surfaceSunken,
      );
      canvas.drawRect(
        Rect.fromLTWH(rail, 0, width - rail, height * 0.2),
        paint..color = palette.surfaceRaised,
      );
      bar(rail * 0.18, height * 0.1, rail * 0.48, 3, palette.textMuted);
      bar(
        rail * 0.1,
        height * 0.26,
        rail * 0.8,
        height * 0.14,
        palette.brandSoft,
      );
      bar(rail * 0.2, height * 0.32, rail * 0.5, 2, palette.brand);
      for (final index in [1, 2, 3]) {
        bar(
          rail * 0.2,
          height * (0.32 + index * 0.16),
          rail * 0.55,
          2,
          palette.borderStrong,
        );
      }
      bar(rail + 6, height * 0.09, width * 0.14, 2.5, palette.textMuted);
      final hub = Offset(width * 0.57, height * 0.6);
      final peers = [
        Offset(width * 0.36, height * 0.46),
        Offset(width * 0.79, height * 0.42),
        Offset(width * 0.74, height * 0.8),
      ];
      for (final peer in peers) {
        canvas.drawLine(
          hub,
          peer,
          paint..color = palette.brand.withValues(alpha: 0.65),
        );
        canvas.drawCircle(
          peer,
          height * 0.045,
          paint..color = palette.textMuted,
        );
      }
      canvas.drawCircle(hub, height * 0.13, paint..color = palette.brandSoft);
      canvas.drawCircle(hub, height * 0.065, paint..color = palette.brand);
    }

    drawWorkspace(mode == ThemeMode.light ? CetPalette.light : CetPalette.dark);
    if (mode == ThemeMode.system) {
      canvas.save();
      canvas.clipPath(
        Path()
          ..moveTo(width * 0.64, 0)
          ..lineTo(width, 0)
          ..lineTo(width, height)
          ..lineTo(width * 0.4, height)
          ..close(),
      );
      drawWorkspace(CetPalette.light);
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_WorkspacePreview oldDelegate) => mode != oldDelegate.mode;
}
