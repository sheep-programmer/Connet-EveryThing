import 'dart:math' as math;
import 'dart:ui' show PathMetric;

import 'package:flutter/foundation.dart' show listEquals, mapEquals;
import 'package:flutter/material.dart';

import '../../data/models.dart';
import '../motion.dart';
import '../tokens.dart';
import 'device_visuals.dart';
import 'link_glow.dart';
import 'press_feedback.dart';

Color linkColor(CetPalette c, PathKind k) => switch (k) {
  PathKind.lan || PathKind.ipv6 || PathKind.direct => c.linkDirect,
  PathKind.peerRelay => c.linkPeer,
  PathKind.quic => c.brand,
  PathKind.relay => c.linkRelay,
  PathKind.pending => c.linkPending,
  PathKind.offline => c.linkOff,
};

/// 连线母题（docs/12 2.2）：线型本身就能区分状态，颜色只是辅助。
/// 直连实线 · 同伴中继实线 + 中点节点 · 中继虚线（流动）· 连接中点线（生长）· 离线断开。
void paintLink(
  Canvas canvas,
  Offset a,
  Offset b,
  PathKind kind,
  Color color,
  double phase, {
  double width = 2,
}) {
  final paint = Paint()
    ..color = color
    ..strokeWidth = width
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round;
  final d = b - a;
  final len = d.distance;
  if (len == 0) return;
  final dir = d / len;

  void dashed(double from, double to, double dash, double gap, double offset) {
    var t = from - (offset % (dash + gap));
    while (t < to) {
      final s = math.max(t, from);
      final e = math.min(t + dash, to);
      if (e > s) canvas.drawLine(a + dir * s, a + dir * e, paint);
      t += dash + gap;
    }
  }

  switch (kind) {
    case PathKind.lan:
    case PathKind.ipv6:
    case PathKind.direct:
    case PathKind.quic:
      canvas.drawLine(a, b, paint);
    case PathKind.peerRelay:
      canvas.drawLine(a, b, paint);
      final mid = a + d / 2;
      canvas.drawCircle(mid, width * 2.2, Paint()..color = color);
      canvas.drawCircle(
        mid,
        width * 0.9,
        Paint()..color = const Color(0xFFFFFFFF).withValues(alpha: 0.9),
      );
    case PathKind.relay:
      dashed(0, len, 5, 5, phase * 10);
    case PathKind.pending:
      final grown = len * phase;
      final dot = Paint()..color = color;
      for (var t = 0.0; t <= grown; t += 6) {
        canvas.drawCircle(a + dir * t, width * 0.55, dot);
      }
    case PathKind.offline:
      canvas.drawLine(a, a + dir * (len * 0.38), paint);
      canvas.drawLine(a + dir * (len * 0.62), b, paint);
  }
}

class _GlyphPainter extends CustomPainter {
  _GlyphPainter(this.kind, this.color, this.phase);
  final PathKind kind;
  final Color color;
  final double phase;

  @override
  void paint(Canvas canvas, Size size) {
    final y = size.height / 2;
    final a = Offset(3, y), b = Offset(size.width - 3, y);
    paintLink(canvas, a, b, kind, color, phase);
    final end = Paint()..color = color;
    canvas.drawCircle(a, 2.5, end);
    canvas.drawCircle(
      b,
      2.5,
      kind == PathKind.offline
          ? (Paint()..color = color.withValues(alpha: 0.5))
          : end,
    );
  }

  @override
  bool shouldRepaint(_GlyphPainter old) =>
      old.kind != kind || old.color != color || old.phase != phase;
}

/// 小型连线图标，只有「流动」类状态才会动画。
class PathGlyph extends StatefulWidget {
  const PathGlyph(this.kind, {super.key, this.width = 30});
  final PathKind kind;
  final double width;

  @override
  State<PathGlyph> createState() => _PathGlyphState();
}

class _PathGlyphState extends State<PathGlyph>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  );

  bool get _animated =>
      widget.kind == PathKind.relay || widget.kind == PathKind.pending;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(PathGlyph old) {
    super.didUpdateWidget(old);
    _sync();
  }

  void _sync() {
    if (_animated && !CetMotion.reduced(context)) {
      if (!_ctl.isAnimating) _ctl.repeat();
    } else {
      _ctl.stop();
      _ctl.value = widget.kind == PathKind.pending ? 0.6 : 0;
    }
  }

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = linkColor(context.cet, widget.kind);
    return SizedBox(
      width: widget.width,
      height: 12,
      child: AnimatedBuilder(
        animation: _ctl,
        builder: (_, _) =>
            CustomPaint(painter: _GlyphPainter(widget.kind, color, _ctl.value)),
      ),
    );
  }
}

/// 路径指示条：`● 直连 · IPv6 · 18 ms` / `◐ 经 nas 中继 · 31 ms`（docs/12 8.3）
class PathBadge extends StatelessWidget {
  const PathBadge({
    super.key,
    required this.path,
    this.compact = false,
    this.onTap,
  });
  final PathInfo path;
  final bool compact;
  final VoidCallback? onTap;

  String get label {
    final k = path.kind;
    final base = switch (k) {
      PathKind.peerRelay => path.via != null ? '经 ${path.via} 中继' : '同伴中继',
      PathKind.relay => path.via != null ? '中继 ${path.via}' : '中继',
      _ => k.label,
    };
    return base;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final color = linkColor(c, path.kind);
    final b = Theme.of(context).brightness;
    final textColor = path.kind == PathKind.relay && b == Brightness.light
        ? const Color(0xFF8A5F00)
        : (path.kind.isDirect && b == Brightness.light
              ? const Color(0xFF087A08)
              : color);
    final rtt = path.rttMs != null && path.kind != PathKind.offline
        ? ' · ${path.rttMs} ms'
        : '';
    final text = compact
        ? '${path.kind == PathKind.offline ? '离线' : label}$rtt'
        : '$label$rtt';

    final child = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        PathGlyph(path.kind, width: compact ? 22 : 28),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            text,
            overflow: TextOverflow.ellipsis,
            style: context.text.labelMedium?.copyWith(color: textColor),
          ),
        ),
      ],
    );
    final w = Semantics(
      label: '连接路径 $text',
      child: ExcludeSemantics(child: child),
    );
    if (onTap == null) return w;
    return PressFeedback(
      onTap: onTap,
      pressedScale: 0.98,
      builder: (context, s) => Container(
        padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 2),
        decoration: BoxDecoration(
          color: s.pressed
              ? context.cet.textPrimary.withValues(alpha: 0.1)
              : (s.hovered || s.focused
                    ? context.cet.textPrimary.withValues(alpha: 0.05)
                    : Colors.transparent),
          borderRadius: BorderRadius.circular(6),
        ),
        child: w,
      ),
    );
  }
}

/// 拓扑图的图例。线型本身就是信息（实线直连、虚线中继），没有图例时
/// 那条黄虚线只是一条看不懂的黄线；设备页和总览页都画同一张图，图例也
/// 必须是同一个，不然两页对同一条线的解释会走样。
class TopologyLegend extends StatelessWidget {
  const TopologyLegend({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final style = context.text.bodySmall;
    Widget item(PathKind kind, Color tint, String name) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        CustomPaint(
          size: const Size(21, 12),
          painter: _GlyphPainter(kind, tint, 0),
        ),
        const SizedBox(width: 4),
        Text(name, style: style),
      ],
    );
    return Wrap(
      spacing: 4,
      runSpacing: 4,
      alignment: WrapAlignment.end,
      children: [
        item(PathKind.direct, c.linkDirect, '直连  '),
        item(PathKind.relay, c.linkRelay, '中继'),
      ],
    );
  }
}

/// 网格拓扑：本机在中心，其它设备环绕，连线按路径类型着色与线型区分。
class MeshTopology extends StatefulWidget {
  const MeshTopology({
    super.key,
    required this.nodes,
    this.selectedId,
    this.onSelect,
    this.height = 360,
  });
  final List<MeshNode> nodes;
  final String? selectedId;
  final ValueChanged<MeshNode>? onSelect;
  final double height;

  @override
  State<MeshTopology> createState() => _MeshTopologyState();
}

class _MeshTopologyState extends State<MeshTopology>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1600),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAnimation();
  }

  @override
  void didUpdateWidget(covariant MeshTopology oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncAnimation();
  }

  void _syncAnimation() {
    if (CetMotion.reduced(context) || widget.nodes.isEmpty) {
      _ctl.stop();
      _ctl.value = 0;
    } else if (!_ctl.isAnimating) {
      _ctl.repeat();
    }
  }

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    if (widget.nodes.isEmpty) {
      return SizedBox(
        height: widget.height,
        child: Center(
          child: Text(
            '没有符合条件的设备',
            style: context.text.bodyMedium?.copyWith(color: c.textMuted),
          ),
        ),
      );
    }
    final self = widget.nodes.firstWhere(
      (n) => n.isSelf,
      orElse: () => widget.nodes.first,
    );
    final others = widget.nodes.where((n) => n.id != self.id).toList();

    return SizedBox(
      height: widget.height,
      child: LayoutBuilder(
        builder: (context, box) {
          final size = Size(box.maxWidth, box.maxHeight);
          final center = size.center(Offset.zero);
          final rx = math.max(0.0, size.width / 2 - 56);
          final ry = math.max(0.0, size.height / 2 - 52);
          final positions = <String, Offset>{self.id: center};
          for (var i = 0; i < others.length; i++) {
            final ang = -math.pi / 2 + 2 * math.pi * (i + 0.5) / others.length;
            positions[others[i].id] =
                center + Offset(math.cos(ang) * rx, math.sin(ang) * ry);
          }
          return Stack(
            children: [
              Positioned.fill(
                child: RepaintBoundary(
                  child: CustomPaint(
                    painter: _TopologyPainter(
                      center: center,
                      others: others,
                      positions: positions,
                      palette: c,
                      phase: _ctl,
                    ),
                  ),
                ),
              ),
              for (final n in widget.nodes)
                Positioned(
                  left: positions[n.id]!.dx - 56,
                  top: positions[n.id]!.dy - 30,
                  width: 112,
                  child: _TopoNode(
                    node: n,
                    selected: widget.selectedId == n.id,
                    onTap: widget.onSelect == null
                        ? null
                        : () => widget.onSelect!(n),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

class _TopoNode extends StatelessWidget {
  const _TopoNode({required this.node, required this.selected, this.onTap});
  final MeshNode node;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Semantics(
      button: true,
      label: '${node.name}，${node.online ? node.path.kind.label : '离线'}',
      child: PressFeedback(
        onTap: onTap,
        builder: (context, s) => Container(
          padding: const EdgeInsets.all(2),
          decoration: BoxDecoration(
            color: s.pressed
                ? c.textPrimary.withValues(alpha: 0.1)
                : (s.hovered || s.focused
                      ? c.textPrimary.withValues(alpha: 0.05)
                      : Colors.transparent),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.all(3),
                decoration: BoxDecoration(
                  color: c.surfaceRaised,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: selected ? c.brand : Colors.transparent,
                    width: 1.5,
                  ),
                ),
                child: DevicePortrait(node: node, size: 38),
              ),
              const SizedBox(height: 4),
              Text(
                node.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: context.text.labelMedium?.copyWith(
                  color: node.online ? c.textPrimary : c.textMuted,
                ),
              ),
              if (node.isSelf)
                Text(
                  '本机',
                  style: context.text.bodySmall?.copyWith(
                    fontSize: 11,
                    color: c.textMuted,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TopologyPainter extends CustomPainter {
  _TopologyPainter({
    required this.center,
    required this.others,
    required this.positions,
    required this.palette,
    required this.phase,
  }) : super(repaint: phase);

  final Offset center;
  final List<MeshNode> others;
  final Map<String, Offset> positions;
  final CetPalette palette;
  final Animation<double> phase;

  late final Map<String, Path> _paths = {
    for (final node in others) node.id: _pathFor(node),
  };
  late final Map<String, List<PathMetric>> _metrics = {
    for (final entry in _paths.entries)
      entry.key: entry.value.computeMetrics().toList(),
  };

  Path _pathFor(MeshNode node) {
    final direction = positions[node.id]! - center;
    final length = direction.distance;
    final path = Path();
    if (length == 0) return path;
    final unit = direction / length;
    final a = center + unit * 34;
    final b = positions[node.id]! - unit * 34;
    return path
      ..moveTo(a.dx, a.dy)
      ..lineTo(b.dx, b.dy);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final t = phase.value;
    final orbit = Rect.fromCenter(
      center: center,
      width: size.width - 140,
      height: size.height - 104,
    );
    final ring = Paint()
      ..color = palette.borderSubtle
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    canvas.drawOval(orbit, ring);
    paintOrbitSweep(canvas, orbit, palette.brand, t);

    for (var i = 0; i < others.length; i++) {
      final n = others[i];
      final p = positions[n.id]!;
      final dir = p - center;
      final len = dir.distance;
      if (len == 0) continue;
      final u = dir / len;
      final a = center + u * 34;
      final b = p - u * 34;
      final kind = n.online ? n.path.kind : PathKind.offline;
      final color = linkColor(palette, kind);
      final line = _paths[n.id]!;
      final live = n.online;
      if (live) paintLinkGlow(canvas, line, color, width: 2);
      paintLink(canvas, a, b, kind, color, t, width: 2);
      if (live) {
        paintFlowParticles(
          canvas,
          line,
          color,
          phase: (t + i * 0.23) % 1,
          width: 2,
          metrics: _metrics[n.id],
        );
      }
    }
  }

  @override
  bool shouldRepaint(_TopologyPainter old) =>
      old.center != center ||
      !listEquals(old.others, others) ||
      !mapEquals(old.positions, positions) ||
      old.palette != palette ||
      old.phase != phase;
}
