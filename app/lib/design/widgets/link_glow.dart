import 'dart:math' as math;
import 'dart:ui' show PathMetric;

import 'package:flutter/material.dart';

/// 连线光效：线底下的柔光、沿线流动的光点、节点外圈的呼吸光晕、轨道上的扫光。
///
/// 全部由一个 0–1 循环的 phase 驱动，调用方决定用哪个控制器。
/// 「减少动态效果」开启时，调用方把控制器停在 0：光点停在线的起点，
/// 光晕和扫光画成静态的一份，线本身和底光照常画。
const double _tailLen = 26;

/// 线底下一层模糊的粗线，让线看起来在发光。
void paintLinkGlow(Canvas canvas, Path path, Color color, {double width = 2}) {
  canvas.drawPath(
    path,
    Paint()
      ..color = color.withValues(alpha: 0.28)
      ..strokeWidth = width + 6
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4),
  );
}

/// 沿线流动的光点：按线的长度放 1–3 个，彼此等距，各自带一小段尾迹。
/// 光点从线的起点流向终点，所以调用方要保证 path 的方向就是数据流向。
void paintFlowParticles(
  Canvas canvas,
  Path path,
  Color color, {
  required double phase,
  double width = 2,
  List<PathMetric>? metrics,
}) {
  final tail = Paint()
    ..color = color.withValues(alpha: 0.9)
    ..strokeWidth = width + 1.5
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round;
  final halo = Paint()
    ..color = color.withValues(alpha: 0.7)
    ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3);
  final head = Paint()..color = Colors.white.withValues(alpha: 0.95);

  final segments = metrics ?? path.computeMetrics();
  for (final metric in segments) {
    final len = metric.length;
    if (len <= 0) continue;
    final count = math.min(3, math.max(1, (len / 90).round()));
    for (var i = 0; i < count; i++) {
      final s = ((phase + i / count) % 1) * len;
      canvas.drawPath(metric.extractPath(math.max(0, s - _tailLen), s), tail);
      final pos = metric.getTangentForOffset(s)?.position;
      if (pos == null) continue;
      canvas.drawCircle(pos, width * 2.4, halo);
      canvas.drawCircle(pos, width * 0.9, head);
    }
  }
}

/// 节点外圈的呼吸光晕：从节点边缘向外扩散并淡出。
void paintPulseRing(Canvas canvas, RRect box, Color color, double phase) {
  final t = phase % 1;
  canvas.drawRRect(
    box.inflate(2 + 10 * t),
    Paint()
      ..color = color.withValues(alpha: 0.42 * (1 - t))
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6,
  );
}

/// 轨道上转动的一段亮弧：后面拖一段淡的尾，前端是亮的一小段。
void paintOrbitSweep(Canvas canvas, Rect orbit, Color color, double phase) {
  final start = (phase % 1) * 2 * math.pi;
  canvas.drawArc(
    orbit,
    start,
    1.2,
    false,
    Paint()
      ..color = color.withValues(alpha: 0.18)
      ..strokeWidth = 5
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3),
  );
  canvas.drawArc(
    orbit,
    start + 0.95,
    0.25,
    false,
    Paint()
      ..color = color.withValues(alpha: 0.85)
      ..strokeWidth = 2.2
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round,
  );
}
