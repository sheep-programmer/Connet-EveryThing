import 'package:flutter/material.dart';

import '../../data/models.dart';
import '../tokens.dart';

/// 风险徽标：四格圆角方块（填充数 = 等级）+ 文字 + 颜色三重编码（docs/12 3.4）。
/// L0 □□□□ · L1 ■□□□ · L2 ■■□□ · L3 ■■■□ · L4 ■■■■
class RiskBadge extends StatelessWidget {
  const RiskBadge(
    this.risk, {
    super.key,
    this.showLabel = true,
    this.size = 18,
    this.compact = false,
  });
  final Risk risk;
  final bool showLabel;
  final double size;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final color = c.risk[risk.level];
    final glyph = CustomPaint(
      size: Size(size * 1.5, size * 0.5),
      painter: RiskGlyphPainter(risk: risk, color: color),
    );
    final text = compact ? risk.code : '${risk.code} · ${risk.label}';
    return Semantics(
      label: '风险 ${risk.code} ${risk.label}',
      child: ExcludeSemantics(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            glyph,
            if (showLabel) ...[
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.text.labelMedium?.copyWith(
                    color: color,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class RiskGlyphPainter extends CustomPainter {
  RiskGlyphPainter({required this.risk, required this.color});
  final Risk risk;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    const n = 4;
    const gap = 2.0;
    final w = (size.width - gap * (n - 1)) / n;
    for (var i = 0; i < n; i++) {
      final r = Rect.fromLTWH(i * (w + gap), 0, w, size.height);
      if (i < risk.level) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(r, const Radius.circular(1.5)),
          Paint()..color = color,
        );
      } else {
        canvas.drawRRect(
          RRect.fromRectAndRadius(r.deflate(0.5), const Radius.circular(1.5)),
          Paint()
            ..color = color.withValues(alpha: 0.7)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1,
        );
      }
    }
  }

  @override
  bool shouldRepaint(RiskGlyphPainter old) =>
      old.risk != risk || old.color != color;
}
