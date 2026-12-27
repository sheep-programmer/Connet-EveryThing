import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

enum CuteKind {
  terminal(Icons.terminal_rounded),
  devices(CupertinoIcons.desktopcomputer),
  overview(CupertinoIcons.chart_pie),
  compute(CupertinoIcons.cube_box),
  audit(CupertinoIcons.tray),
  settings(CupertinoIcons.gear_alt),
  appearance(CupertinoIcons.paintbrush),
  about(CupertinoIcons.info_circle),
  home(CupertinoIcons.square_grid_2x2),
  share(CupertinoIcons.dot_radiowaves_left_right),
  pause(CupertinoIcons.pause_circle),
  shield(CupertinoIcons.checkmark_shield),
  history(CupertinoIcons.clock),
  alert(CupertinoIcons.exclamationmark_triangle),
  add(CupertinoIcons.plus),
  check(CupertinoIcons.check_mark_circled),
  box(CupertinoIcons.cube),
  chat(CupertinoIcons.bubble_left_bubble_right),
  arrow(CupertinoIcons.arrow_right),
  person(CupertinoIcons.person),
  gauge(CupertinoIcons.speedometer),
  relay(CupertinoIcons.antenna_radiowaves_left_right);

  const CuteKind(this.icon);
  final IconData icon;
}

class CuteGlyph extends StatelessWidget {
  const CuteGlyph(this.kind, {super.key, this.size = 22, required this.color});

  final CuteKind kind;
  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) =>
      Icon(kind.icon, size: size, color: color);
}

class CuteBadge extends StatelessWidget {
  const CuteBadge(this.kind, {super.key, this.size = 32, required this.color});

  final CuteKind kind;
  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.10),
      borderRadius: BorderRadius.circular(size * 0.24),
    ),
    child: CuteGlyph(kind, size: size * 0.58, color: color),
  );
}
