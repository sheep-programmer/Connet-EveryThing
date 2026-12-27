import 'dart:math' as math;
import 'dart:ui' show PathMetric;

import 'package:flutter/cupertino.dart' show CupertinoIcons;
import 'package:flutter/material.dart';

import '../../data/models.dart';
import '../format.dart' show osLabel;
import '../motion.dart';
import '../tokens.dart';
import 'device_visuals.dart';
import 'link_line.dart' show linkColor;
import 'motion_kit.dart';
import 'press_feedback.dart';
import 'status.dart';

class MeshTopologyHero extends StatefulWidget {
  const MeshTopologyHero({
    super.key,
    required this.nodes,
    required this.onSelect,
    this.height = 440,
    this.selectedId,
    this.onPair,
  });

  final List<MeshNode> nodes;
  final ValueChanged<MeshNode> onSelect;
  final double height;
  final String? selectedId;
  final VoidCallback? onPair;

  @override
  State<MeshTopologyHero> createState() => _MeshTopologyHeroState();
}

class _MeshTopologyHeroState extends State<MeshTopologyHero>
    with SingleTickerProviderStateMixin {
  late final AnimationController _phase = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 3300),
  );

  void _syncMotion() {
    final moving = widget.nodes.any((node) => !node.isSelf && node.online);
    if (!moving || CetMotion.reduced(context)) {
      _phase.stop();
    } else if (!_phase.isAnimating) {
      _phase.repeat();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMotion();
  }

  @override
  void didUpdateWidget(MeshTopologyHero oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncMotion();
  }

  @override
  void dispose() {
    _phase.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.cet;
    final hub = widget.nodes.where((node) => node.isSelf).firstOrNull;
    final peers = widget.nodes.where((node) => node != hub).toList();
    final invite = peers.isEmpty && widget.onPair != null;
    return LayoutBuilder(
      builder: (context, bounds) {
        final portrait = bounds.maxWidth < 570;
        final count = invite ? 1 : peers.length;
        final rows = (count / 2).ceil();
        final scale = MediaQuery.textScalerOf(context).scale(13) / 13;
        final tileHeight = (portrait ? 52.0 : 66.0) * math.max(1.0, scale);
        final tileWidth = portrait
            ? (bounds.maxWidth * (count <= 1 ? 0.69 : 0.45)).clamp(0.0, 185.0)
            : (bounds.maxWidth * 0.26).clamp(144.0, 208.0);
        final upperRows = rows ~/ 2;
        final minHeight = portrait
            ? (rows + 1) * (tileHeight + 10) + (count > 2 ? 68.0 : 32.0)
            : math.max(rows, 1) * (tileHeight + 16) + 36;
        final height = math.max(minHeight, widget.height);
        final size = Size(bounds.maxWidth, height);
        final center = size.center(Offset.zero);
        final gutter = math.min(48.0, size.width * 0.046);
        final rowGap = count == 0 ? 0.0 : 28.0;
        final beforeHub = upperRows == 0 ? 0.0 : rowGap;
        final stride = (height - beforeHub - rowGap) / (rows + 1);
        final hubPoint = portrait && count > 0
            ? Offset(center.dx, (upperRows + 0.5) * stride + beforeHub)
            : count == 1
            ? Offset(size.width * 0.27, center.dy)
            : center;

        Offset location(int index) {
          if (count == 1) {
            return portrait
                ? Offset(center.dx, height - hubPoint.dy)
                : Offset(size.width * 0.73, center.dy);
          }
          if (!portrait) {
            final sideCount = index.isEven ? rows : count ~/ 2;
            final edge = gutter + tileWidth / 2;
            return Offset(
              index.isEven ? edge : size.width - edge,
              height * (index ~/ 2 + 0.5) / sideCount,
            );
          }
          final row = index ~/ 2;
          final single = index.isEven && index == count - 1;
          return Offset(
            single ? center.dx : size.width * (index.isEven ? 0.26 : 0.74),
            row < upperRows
                ? (row + 0.5) * stride
                : (row + 1.5) * stride + beforeHub + rowGap,
          );
        }

        final positions = List.generate(count, location);
        final wires = <_Wire>[
          for (var index = 0; index < count; index++)
            _Wire(
              start: hubPoint,
              end: positions[index],
              vertical: portrait,
              node: invite ? null : peers[index],
              palette: palette,
              selected: !invite && widget.selectedId == peers[index].id,
            ),
        ];
        Widget tile(Offset point, MeshNode? node, {bool pair = false}) {
          final tap = node == null
              ? (pair ? widget.onPair : null)
              : () => widget.onSelect(node);
          final name = node?.name ?? (pair ? '扫码配对' : '此设备');
          final latency = node?.path.rttMs;
          final detail = pair
              ? '连接新设备'
              : node == null
              ? '本地客户端'
              : !node.online
              ? '离线'
              : node.isSelf
              ? '本机 · ${osLabel(node.os)}'
              : '${node.path.kind.label}${latency == null ? '' : ' · $latency ms'}';
          final accent = node == null || node.isSelf
              ? palette.brand
              : !node.online
              ? palette.textMuted
              : linkColor(palette, node.path.kind);
          final active = node != null && node.id == widget.selectedId;
          return Positioned(
            key: ValueKey(node?.id ?? (pair ? 'invite' : 'local')),
            left: point.dx - tileWidth / 2,
            top: point.dy - tileHeight / 2,
            width: tileWidth,
            height: tileHeight,
            child: Semantics(
              key: ValueKey(
                'topo-node-${node?.id ?? (pair ? 'invite' : 'local')}',
              ),
              button: tap != null,
              label: '$name，$detail',
              onTap: tap,
              child: ExcludeSemantics(
                child: CetReveal(
                  child: PressFeedback(
                    onTap: tap,
                    hoveredLift: 0.04,
                    builder: (context, state) {
                      final highlighted =
                          state.hovered || state.focused || active;
                      return AnimatedContainer(
                        duration: CetMotion.of(context, CetMotion.fast),
                        padding: EdgeInsets.symmetric(
                          horizontal: portrait ? 7 : 11,
                        ),
                        decoration: BoxDecoration(
                          color: palette.surfaceRaised,
                          borderRadius: BorderRadius.circular(15),
                          border: Border.all(
                            color: highlighted || pair
                                ? accent
                                : palette.borderStrong,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.065),
                              blurRadius: 8,
                              offset: const Offset(0, 3),
                            ),
                            BoxShadow(
                              color: accent.withValues(
                                alpha: highlighted ? 0.14 : 0,
                              ),
                              spreadRadius: 3,
                            ),
                          ],
                        ),
                        child: Row(
                          children: [
                            if (tileWidth >= 120) ...[
                              if (node != null && !pair)
                                DevicePortrait(
                                  node: node,
                                  size: portrait ? 26 : 38,
                                )
                              else
                                Container(
                                  width: portrait ? 26 : 34,
                                  height: portrait ? 26 : 34,
                                  decoration: BoxDecoration(
                                    color: accent.withValues(alpha: 0.12),
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Icon(
                                    pair
                                        ? CupertinoIcons.qrcode_viewfinder
                                        : node == null
                                        ? CupertinoIcons
                                              .dot_radiowaves_left_right
                                        : deviceIcon(node.kind),
                                    color: accent,
                                    size: portrait ? 15 : 19,
                                  ),
                                ),
                              SizedBox(width: portrait ? 6 : 10),
                            ],
                            Expanded(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: context.text.titleSmall?.copyWith(
                                      fontSize: portrait ? 12 : 13.5,
                                      color: pair
                                          ? accent
                                          : palette.textPrimary,
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  Row(
                                    children: [
                                      if (node != null) ...[
                                        StatusDot(color: accent, size: 5),
                                        const SizedBox(width: 5),
                                      ],
                                      Expanded(
                                        child: Text(
                                          detail,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: context.text.labelSmall
                                              ?.copyWith(
                                                fontSize: portrait ? 10 : 11,
                                                color: palette.textSecondary,
                                              ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          );
        }

        final content = SizedBox(
          height: height,
          width: size.width,
          child: Stack(
            children: [
              Positioned.fill(
                child: RepaintBoundary(
                  child: CustomPaint(painter: _Grid(palette, hubPoint)),
                ),
              ),
              Positioned.fill(
                child: RepaintBoundary(
                  child: CustomPaint(painter: _Wires(wires)),
                ),
              ),
              if (_phase.isAnimating)
                Positioned.fill(
                  child: RepaintBoundary(
                    child: CustomPaint(painter: _Flow(wires, _phase)),
                  ),
                ),
              if (widget.nodes.isNotEmpty || invite) tile(hubPoint, hub),
              for (var index = 0; index < count; index++)
                tile(
                  positions[index],
                  invite ? null : peers[index],
                  pair: invite,
                ),
            ],
          ),
        );
        return ClipRRect(
          borderRadius: BorderRadius.circular(context.metrics.radiusMd),
          child: bounds.hasBoundedHeight && height > bounds.maxHeight
              ? SingleChildScrollView(primary: false, child: content)
              : content,
        );
      },
    );
  }
}

class _Grid extends CustomPainter {
  const _Grid(this.palette, this.center);
  final CetPalette palette;
  final Offset center;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    canvas.drawRect(bounds, Paint()..color = palette.surfaceBase);
    canvas.drawRect(
      bounds,
      Paint()
        ..shader =
            RadialGradient(
              colors: [
                palette.brand.withValues(alpha: 0.085),
                palette.brand.withValues(alpha: 0),
              ],
            ).createShader(
              Rect.fromCircle(center: center, radius: size.shortestSide * 0.62),
            ),
    );
    final arc = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    for (var i = 1; i <= 4; i++) {
      arc.color = palette.brand.withValues(alpha: .12 - .018 * i);
      canvas.drawCircle(center, size.shortestSide * i * .18, arc);
    }
    final dots = Paint()..color = palette.textMuted.withValues(alpha: 0.18);
    for (double left = center.dx % 18; left < size.width; left += 18) {
      for (double top = center.dy % 18; top < size.height; top += 18) {
        canvas.drawCircle(Offset(left, top), 0.77, dots);
      }
    }
  }

  @override
  bool shouldRepaint(_Grid old) =>
      old.palette != palette || old.center != center;
}

class _Wire {
  _Wire({
    required Offset start,
    required Offset end,
    required bool vertical,
    required MeshNode? node,
    required CetPalette palette,
    required this.selected,
  }) : color = node == null
           ? palette.brand
           : node.online
           ? linkColor(palette, node.path.kind)
           : palette.linkOff,
       moving = node?.online ?? false,
       dashed = node == null || !node.online || node.path.kind.isRelayed {
    final midpoint = Offset.lerp(start, end, 0.5)!;
    path.moveTo(start.dx, start.dy);
    if (vertical) {
      path.cubicTo(start.dx, midpoint.dy, end.dx, midpoint.dy, end.dx, end.dy);
    } else {
      path.cubicTo(midpoint.dx, start.dy, midpoint.dx, end.dy, end.dx, end.dy);
    }
  }

  final Path path = Path();
  late final PathMetric? metric = path.computeMetrics().firstOrNull;
  final Color color;
  final bool moving;
  final bool dashed;
  final bool selected;
}

class _Wires extends CustomPainter {
  _Wires(this.wires);
  final List<_Wire> wires;

  @override
  void paint(Canvas canvas, Size size) {
    for (final wire in wires) {
      final brush = Paint()
        ..color = wire.color.withValues(alpha: wire.selected ? 1 : 0.72)
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = wire.selected ? 2 : 1.4;
      final metric = wire.metric;
      if (wire.dashed && metric != null) {
        for (double distance = 0; distance < metric.length; distance += 10) {
          canvas.drawPath(metric.extractPath(distance, distance + 5), brush);
        }
      } else {
        canvas.drawPath(wire.path, brush);
      }
    }
  }

  @override
  bool shouldRepaint(_Wires old) => wires != old.wires;
}

class _Flow extends CustomPainter {
  _Flow(this.wires, this.phase) : super(repaint: phase);
  final List<_Wire> wires;
  final Animation<double> phase;

  @override
  void paint(Canvas canvas, Size size) {
    final brush = Paint();
    for (final (index, wire) in wires.indexed) {
      if (!wire.moving) continue;
      final metric = wire.metric;
      if (metric == null) continue;
      final distance = ((phase.value + index * 0.23) % 1) * metric.length;
      final point = metric.getTangentForOffset(distance)?.position;
      if (point == null) continue;
      canvas.drawCircle(
        point,
        7,
        brush..color = wire.color.withValues(alpha: 0.12),
      );
      canvas.drawCircle(
        point,
        4,
        brush..color = wire.color.withValues(alpha: 0.28),
      );
      canvas.drawCircle(point, 2.5, brush..color = wire.color);
    }
  }

  @override
  bool shouldRepaint(_Flow old) => wires != old.wires;
}
