import 'package:flutter/material.dart';

import '../../data/models.dart';
import '../format.dart';
import '../tokens.dart';
import 'device_visuals.dart';
import 'link_line.dart';
import 'status.dart';
import 'term.dart';

/// 表格单元格与行内小件。

StatusLevel podStateLevel(PodState s) => switch (s) {
  PodState.ready => StatusLevel.good,
  PodState.busy => StatusLevel.info,
  PodState.throttled => StatusLevel.warning,
  PodState.paused => StatusLevel.neutral,
  PodState.draining => StatusLevel.serious,
};

class PodStateChip extends StatelessWidget {
  const PodStateChip(this.state, {super.key, this.bare = true});
  final PodState state;
  final bool bare;

  @override
  Widget build(BuildContext context) => StatusChip(
    level: podStateLevel(state),
    label: state.label,
    bare: bare,
    compact: true,
  );
}

StatusLevel jobStateLevel(JobState s) => switch (s) {
  JobState.running => StatusLevel.info,
  JobState.queued || JobState.staging => StatusLevel.neutral,
  JobState.throttled => StatusLevel.warning,
  JobState.uploading => StatusLevel.info,
  JobState.succeeded => StatusLevel.good,
  JobState.failed => StatusLevel.critical,
  JobState.cancelled => StatusLevel.neutral,
};

class JobStateChip extends StatelessWidget {
  const JobStateChip(this.state, {super.key});
  final JobState state;

  @override
  Widget build(BuildContext context) => StatusChip(
    level: jobStateLevel(state),
    label: state.label,
    bare: true,
    compact: true,
  );
}

/// 设备名单元格：状态点 + 设备图标 + 名称（离线变暗）
class NodeCell extends StatelessWidget {
  const NodeCell(this.node, {super.key, this.showOs = false});
  final MeshNode node;
  final bool showOs;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        StatusDot(
          color: node.online ? linkColor(c, node.path.kind) : c.textMuted,
          ring: !node.online,
          size: 8,
        ),
        const SizedBox(width: 8),
        Icon(
          deviceIcon(node.kind),
          size: 14,
          color: node.online ? c.textSecondary : c.textMuted,
        ),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            node.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: context.text.titleMedium?.copyWith(
              color: node.online ? c.textPrimary : c.textMuted,
            ),
          ),
        ),
        if (node.isSelf) ...[const SizedBox(width: 6), const Tag('本机')],
      ],
    );
  }
}

/// 行内量表：方块条 + 右侧数值
class MiniBar extends StatelessWidget {
  const MiniBar({
    super.key,
    required this.value,
    this.text,
    this.color,
    this.thresholds = true,
    this.textWidth = 44,
  });
  final double value;
  final String? text;
  final Color? color;
  final bool thresholds;
  final double textWidth;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final warn = thresholds && value >= 80;
    final label = Text(
      text ?? '${value.round()}%',
      textAlign: TextAlign.right,
      maxLines: 1,
      overflow: TextOverflow.clip,
      style: context.text.bodySmall?.copyWith(
        color: warn ? meterColor(c, value) : c.textPrimary,
      ),
    );
    return LayoutBuilder(
      builder: (context, box) {
        final barWidth = box.maxWidth - textWidth - 6;
        // 列太窄放不下条形时，只显示数值
        if (barWidth < 28) {
          return Align(alignment: Alignment.centerLeft, child: label);
        }
        return Row(
          children: [
            Expanded(
              child: CellBar(
                value: value,
                color: color,
                thresholds: thresholds,
                height: 6,
              ),
            ),
            const SizedBox(width: 6),
            SizedBox(width: textWidth, child: label),
          ],
        );
      },
    );
  }
}

class Dim extends StatelessWidget {
  const Dim(this.text, {super.key, this.align});
  final String text;
  final TextAlign? align;

  @override
  Widget build(BuildContext context) => Text(
    text,
    textAlign: align,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: context.text.bodySmall?.copyWith(color: context.cet.textMuted),
  );
}

class Plain extends StatelessWidget {
  const Plain(
    this.text, {
    super.key,
    this.align,
    this.bold = false,
    this.color,
  });
  final String text;
  final TextAlign? align;
  final bool bold;
  final Color? color;

  @override
  Widget build(BuildContext context) => Text(
    text,
    textAlign: align,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: context.text.bodyLarge?.copyWith(
      color: color ?? context.cet.textPrimary,
      fontWeight: bold ? FontWeight.w600 : FontWeight.w400,
    ),
  );
}

/// 路径单元格
class PathCell extends StatelessWidget {
  const PathCell(this.node, {super.key});
  final MeshNode node;

  @override
  Widget build(BuildContext context) {
    if (!node.online) return const Dim('离线');
    return PathBadge(path: node.path, compact: true);
  }
}

String fmtLastActive(Duration? d) => d == null
    ? '从未'
    : (d.inSeconds < 60 ? '${d.inSeconds}s 前' : fmtAgoDuration(d));
