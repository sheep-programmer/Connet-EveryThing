import 'dart:math' as math;
import 'dart:ui' show PointMode;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';

import '../../data/models.dart';
import '../motion.dart';
import '../tokens.dart';
import 'device_visuals.dart';
import 'press_feedback.dart';

/// 网格首页的在线设备预览。轨道仅表示相对位置，不推断地理位置或延迟。
/// 只有已知的本机到对端的路径才会绘制连接。
class MeshOrbit extends StatelessWidget {
  const MeshOrbit({
    super.key,
    required this.nodes,
    required this.onSelect,
    required this.onExpand,
    this.selectedId,
  });

  final List<MeshNode> nodes;
  final ValueChanged<MeshNode> onSelect;
  final VoidCallback onExpand;
  final String? selectedId;

  static const _positions = [
    Offset(.19, .34),
    Offset(.82, .62),
    Offset(.32, .77),
    Offset(.68, .19),
    Offset(.86, .29),
    Offset(.60, .84),
  ];

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return LayoutBuilder(
      builder: (context, box) {
        final size = box.biggest;
        final small = size.width < 370 || size.height < 168;
        final center = size.center(Offset.zero);
        final online = nodes.where((n) => n.online);
        final self = online.where((n) => n.isSelf).firstOrNull;
        final peers = online.where((n) => !n.isSelf);
        final limit = small
            ? 0
            : size.width < 590 || size.height < 245
            ? 4
            : _positions.length;
        final shown = peers.take(limit).toList();
        Offset at(int i) => _positions[i].scale(size.width, size.height);
        final paths = [
          if (self != null)
            for (var i = 0; i < shown.length; i++)
              if (shown[i].path.kind != PathKind.pending &&
                  shown[i].path.kind != PathKind.offline)
                (at(i), shown[i].path.kind.isRelayed),
        ];
        Widget marker(MeshNode n, Offset origin, double extent) {
          final color = n.isSelf
              ? c.brand
              : n.path.kind.isRelayed
              ? c.linkRelay
              : c.linkDirect;
          final status = n.isSelf ? '本机' : n.path.kind.label;
          final info =
              '${n.name}，$status${!n.isSelf && n.rttMs != null ? '，${n.rttMs} ms' : ''}';
          return Positioned.fromRect(
            rect: Rect.fromCenter(
              center: origin,
              width: extent,
              height: extent,
            ),
            child: Semantics(
              label: info,
              button: true,
              selected: n.id == selectedId,
              onTap: () => onSelect(n),
              excludeSemantics: true,
              child: Tooltip(
                message: info,
                child: PressFeedback(
                  key: ValueKey('orbit-node-${n.id}'),
                  onTap: () => onSelect(n),
                  builder: (context, s) {
                    final active = s.focused || s.hovered || selectedId == n.id;
                    return AnimatedContainer(
                      duration: CetMotion.of(context, CetMotion.fast),
                      margin: EdgeInsets.all(active ? 0 : 3),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [
                            Color.alphaBlend(
                              color.withValues(alpha: n.isSelf ? .35 : .15),
                              c.surfaceRaised,
                            ),
                            c.surfaceRaised,
                          ],
                        ),
                        border: Border.all(
                          color: active
                              ? c.textPrimary
                              : color.withValues(alpha: .85),
                          width: active ? 2 : 1,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: color.withValues(alpha: active ? .42 : .23),
                            blurRadius: active ? 22 : 14,
                          ),
                          BoxShadow(
                            color: color.withValues(alpha: .09),
                            spreadRadius: n.isSelf ? 6 : 3,
                          ),
                        ],
                      ),
                      child: Icon(
                        deviceIcon(n.kind),
                        color: n.isSelf ? c.textPrimary : color,
                        size: extent * .41,
                      ),
                    );
                  },
                ),
              ),
            ),
          );
        }

        return Stack(
          fit: StackFit.expand,
          children: [
            RepaintBoundary(child: CustomPaint(painter: _Globe(dark))),
            if (paths.isNotEmpty)
              IgnorePointer(child: CustomPaint(painter: _Paths(paths, c))),
            if (small)
              Semantics(
                label: '打开网格全景',
                button: true,
                onTap: onExpand,
                excludeSemantics: true,
                child: PressFeedback(
                  onTap: onExpand,
                  builder: (context, s) => Align(
                    alignment: Alignment.bottomRight,
                    child: Container(
                      width: 28,
                      height: 28,
                      decoration: BoxDecoration(
                        color: c.surfaceRaised,
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: s.focused || s.hovered
                              ? c.brand
                              : c.borderStrong,
                        ),
                      ),
                      child: Icon(
                        Icons.open_in_full_rounded,
                        size: 14,
                        color: c.brand,
                      ),
                    ),
                  ),
                ),
              )
            else ...[
              if (self != null) marker(self, center, 60),
              for (var i = 0; i < shown.length; i++)
                marker(shown[i], at(i), 44),
              if (peers.length > shown.length)
                Positioned(
                  left: size.width * .1,
                  top: size.height * .64,
                  child: Tooltip(
                    message: '在全景中查看全部设备',
                    child: ActionChip(
                      label: Text('+${peers.length - shown.length}'),
                      onPressed: onExpand,
                    ),
                  ),
                ),
            ],
          ],
        );
      },
    );
  }
}

class _Paths extends CustomPainter {
  const _Paths(this.paths, this.colors);
  final List<(Offset, bool)> paths;
  final CetPalette colors;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    for (final (end, relay) in paths) {
      final color = relay ? colors.linkRelay : colors.linkDirect;
      final mid = (center + end) * .5;
      final path = Path()
        ..moveTo(center.dx, center.dy)
        ..quadraticBezierTo(
          mid.dx,
          mid.dy + (end.dy > center.dy ? 1 : -1) * size.height * .24,
          end.dx,
          end.dy,
        );
      final pen = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.35
        ..strokeCap = StrokeCap.round
        ..shader = LinearGradient(
          colors: [colors.brand, color],
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
        ).createShader(path.getBounds());
      final metric = path.computeMetrics().first;
      if (relay) {
        pen
          ..shader = null
          ..color = color;
        for (double t = 0; t < metric.length; t += 8) {
          canvas.drawPath(metric.extractPath(t, t + 3.5), pen);
        }
      } else {
        canvas.drawPath(path, pen);
      }
      final point = metric.getTangentForOffset(metric.length * .61)?.position;
      if (point != null) {
        canvas.drawCircle(
          point,
          5,
          Paint()..color = color.withValues(alpha: .17),
        );
        canvas.drawCircle(point, 2, Paint()..color = color);
      }
    }
  }

  @override
  bool shouldRepaint(_Paths old) =>
      colors != old.colors || !listEquals(paths, old.paths);
}

/// 固定星图和球面点阵在独立重绘边界内。读数变化只更新上层设备。
class _Globe extends CustomPainter {
  const _Globe(this.dark);
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final radius = math.min(size.height * .43, size.width * .32);
    if (radius <= 0) return;
    final center = size.center(Offset.zero);
    final ink = dark ? const Color(0xFF79B5FF) : const Color(0xFF4772D0);
    final aqua = dark ? const Color(0xFF6CE7FF) : const Color(0xFF0D84BC);
    final violet = dark ? const Color(0xFF9389FF) : const Color(0xFF7368CC);
    final bright = dark ? const Color(0xFFE5F7FF) : const Color(0xFF295BC7);
    final light = dark ? const Color(0xFF4378FF) : const Color(0xFF75ACFF);
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    canvas.translate(center.dx, center.dy);
    canvas.scale(radius);
    final width = size.width / radius, height = size.height / radius;
    void glow(Offset where, double r, Color color, double alpha) {
      canvas.drawCircle(
        where,
        r,
        Paint()
          ..shader = RadialGradient(
            colors: [
              color.withValues(alpha: alpha),
              color.withValues(alpha: 0),
            ],
          ).createShader(Rect.fromCircle(center: where, radius: r)),
      );
    }

    canvas.save();
    canvas.scale(math.min(width * .44, 3), height * .5);
    glow(Offset.zero, 1, light, dark ? .23 : .25);
    canvas.restore();
    final rng = math.Random(17);
    final speck = Paint();
    for (var i = 0; i < 360; i++) {
      final x = rng.nextDouble() * 2 - 1, y = rng.nextDouble() * 2 - 1;
      final a = (1 - x * x) * (1 - y * y) * rng.nextDouble();
      final p = Offset(x * width * .5, y * height * .5);
      if (p.distance < .98) continue;
      canvas.drawCircle(
        p,
        (i % 11 == 0 ? 1.2 : .6) / radius,
        speck..color = ink.withValues(alpha: a),
      );
    }
    final stroke = Paint()..style = PaintingStyle.stroke;
    void orbit(
      double x,
      double y,
      double angle,
      Color color,
      double alpha, {
      bool front = false,
    }) {
      canvas.save();
      canvas.rotate(angle);
      final rect = Rect.fromCenter(
        center: Offset.zero,
        width: x * 2,
        height: y * 2,
      );
      stroke
        ..strokeWidth = .85 / radius
        ..shader = SweepGradient(
          colors: [
            color.withValues(alpha: alpha * .15),
            color.withValues(alpha: alpha),
            color.withValues(alpha: alpha * .11),
            color.withValues(alpha: alpha * .7),
            color.withValues(alpha: alpha * .15),
          ],
        ).createShader(rect);
      canvas.drawArc(rect, 0, front ? math.pi : 2 * math.pi, false, stroke);
      stroke.shader = null;
      canvas.restore();
    }

    final long = math.min(width * .475, 3.3);
    for (var i = 0; i < 4; i++) {
      orbit(long - i * .16, .5 + i * .055, -.205, ink, i == 1 ? .6 : .21);
    }
    orbit(long * .78, .67, .34, violet, .54);
    orbit(long * .7, .76, -.5, aqua, .28);

    const sphere = Rect.fromLTWH(-1, -1, 2, 2);
    canvas.drawCircle(
      Offset.zero,
      1.13,
      Paint()
        ..shader = RadialGradient(
          stops: const [0, .85, .89, 1],
          colors: [
            light.withValues(alpha: 0),
            light.withValues(alpha: .08),
            light.withValues(alpha: dark ? .32 : .20),
            light.withValues(alpha: 0),
          ],
        ).createShader(sphere.inflate(.13)),
    );
    canvas.drawCircle(
      Offset.zero,
      1,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(-.33, -.44),
          radius: .77,
          colors: dark
              ? const [
                  Color(0xFF244B91),
                  Color(0xFF122B61),
                  Color(0xFF101D41),
                  Color(0xFF3459AB),
                ]
              : const [
                  Color(0xFFE5F4FF),
                  Color(0xFFC1DEFF),
                  Color(0xFFAACAF8),
                  Color(0xFF7FABF5),
                ],
          stops: const [0, .53, .83, 1],
        ).createShader(sphere),
    );
    canvas.save();
    canvas.clipPath(Path()..addOval(sphere));
    glow(const Offset(-.69, -.67), .8, aqua, .37);
    glow(const Offset(.8, .3), .8, violet, .36);
    canvas.rotate(-.35);

    // 先投影经纬网，再按亮度分组批量画点。球面背侧不参与绘制。
    final batches = List.generate(10, (_) => <Offset>[]);
    final lines = Path();
    const tilt = .34;
    final ct = math.cos(tilt), st = math.sin(tilt);
    final count = radius < 80 ? 44 : 76;
    for (var i = 1; i < count; i++) {
      final lat = math.pi * (i / count - .5);
      final ring = math.cos(lat), localY = math.sin(lat);
      final samples = (count * 3 * ring).ceil();
      var started = false;
      for (var j = 0; j <= samples; j++) {
        final lon = math.pi * 2 * (j / samples - .5);
        final z = math.cos(lon) * ring;
        final depth = z * ct - localY * st;
        if (depth < 0) {
          started = false;
          continue;
        }
        final x = math.sin(lon) * ring;
        final y = localY * ct + z * st;
        final wave =
            math.sin(4 * lon + 2 * math.sin(lat * 4)) +
            math.cos(lat * 11 - 1.5 * lon);
        final shade =
            (4.2 +
                    wave * 1.8 +
                    math.sin(lon * 8 + lat * 16) -
                    depth * 1.7 -
                    1.7 * y)
                .round()
                .clamp(0, 9);
        batches[shade].add(Offset(x, y));
        if (i % 8 == 0) {
          if (!started) {
            lines.moveTo(x, y);
            started = true;
          } else {
            lines.lineTo(x, y);
          }
        }
      }
    }
    canvas.drawPath(
      lines,
      stroke
        ..strokeWidth = .6 / radius
        ..color = ink.withValues(alpha: .39),
    );
    for (var i = 0; i < batches.length; i++) {
      final t = i / 9;
      final tint = Color.lerp(ink, bright, t)!;
      canvas.drawPoints(
        PointMode.points,
        batches[i],
        Paint()
          ..strokeCap = StrokeCap.round
          ..strokeWidth = (.85 + 1.15 * t) / radius
          ..color = tint.withValues(alpha: .21 + t * .65),
      );
    }
    canvas.restore();
    canvas.drawCircle(
      Offset.zero,
      1,
      stroke
        ..strokeWidth = 1.2 / radius
        ..shader = SweepGradient(
          colors: [ink, violet, ink.withValues(alpha: .12), aqua, bright, ink],
        ).createShader(sphere),
    );
    stroke.shader = null;
    orbit(long - .16, .555, -.205, aqua, .94, front: true);
    orbit(long * .78, .67, .34, violet, .67, front: true);
    orbit(long * .7, .76, -.5, aqua, .45, front: true);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_Globe old) => dark != old.dark;
}
