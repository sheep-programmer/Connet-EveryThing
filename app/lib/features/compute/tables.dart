import 'package:flutter/material.dart';

import '../../core/live_operations.dart';
import 'pod_workbench.dart';
import 'permission_editor.dart';

import '../../data/mesh_repository.dart';
import '../../data/models.dart';
import '../../design/format.dart';
import '../../design/tokens.dart';
import '../../design/widgets/cells.dart';
import '../../design/widgets/device_visuals.dart';
import '../../design/widgets/link_line.dart';
import '../../design/widgets/press_feedback.dart';
import '../../design/widgets/status.dart';
import '../../design/widgets/term.dart';
import '../../shell/nav.dart';

Duration? soonestExpiry(Pod p) => p.tenants
    .where((t) => t.expires != null)
    .map((t) => t.expires!)
    .fold<Duration?>(null, (a, b) => a == null || b < a ? b : a);

/// `12/80G`、`6.4/50G`、`364/400G`：用量带一位小数（小于 10 时），配额取整。
String fmtRatioG(double used, double quota) =>
    '${used >= 10 ? used.round() : used.toStringAsFixed(1)}/${quota.round()}G';

String fmtShortGb(double v) =>
    v >= 100 ? '${v.toStringAsFixed(0)}G' : '${v.toStringAsFixed(1)}G';

/// 列表行共用的底色：悬停或键盘焦点提亮，按下再深一层。
Color _rowSurface(
  CetPalette c,
  PressState s, {
  Color base = Colors.transparent,
}) {
  final overlay = s.pressed
      ? c.textPrimary.withValues(alpha: 0.09)
      : (s.hovered || s.focused ? c.textPrimary.withValues(alpha: 0.05) : null);
  return overlay == null ? base : Color.alphaBlend(overlay, base);
}

// ====================================================================
// Pod 表
// ====================================================================

enum PodSort { name, node, state, disk, tenants }

class PodsTable extends StatelessWidget {
  const PodsTable({
    super.key,
    required this.repo,
    required this.pods,
    this.compact = false,
    this.selected,
    this.onToggle,
    this.onToggleAll,
    this.sort,
    this.sortAscending = true,
    this.onSort,
    this.activeKey,
  });

  final MeshRepository repo;
  final List<Pod> pods;

  /// 仪表盘里的精简版：少几列、没有行内操作
  final bool compact;
  final Set<String>? selected;
  final void Function(Pod, bool)? onToggle;
  final ValueChanged<bool>? onToggleAll;
  final PodSort? sort;
  final bool sortAscending;
  final ValueChanged<PodSort>? onSort;
  final String? activeKey;

  static const _sortByColumn = <int, PodSort>{
    0: PodSort.name,
    1: PodSort.node,
    3: PodSort.state,
    4: PodSort.disk,
    9: PodSort.tenants,
  };

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    // 手机：桌面表格只剩 Pod / 状态 / 磁盘 三列，宿主和隔离级别都被藏掉，
    // 复选框还要再吃掉 30 宽。改成两行式，宿主与磁盘都留在行内。
    if (context.windowClass.isCompact) {
      return _CompactPodList(
        repo: repo,
        pods: pods,
        selected: selected,
        onToggle: onToggle,
        onToggleAll: onToggleAll,
        activeKey: activeKey,
      );
    }
    final columns = <TermColumn>[
      const TermColumn('Pod', flex: 3, sortable: true),
      TermColumn('宿主', flex: 3, priority: compact ? 3 : 2, sortable: true),
      const TermColumn('隔离级别', width: 84, priority: 2),
      const TermColumn('状态', width: 84, sortable: true),
      const TermColumn('磁盘', flex: 4, sortable: true),
      TermColumn('CPU', flex: 3, priority: compact ? 3 : 2),
      const TermColumn('内存', flex: 3, priority: 3),
      const TermColumn('显存', flex: 3, priority: 3),
      const TermColumn('网络', width: 92, priority: 3),
      const TermColumn(
        '租户',
        width: 52,
        align: Alignment.centerRight,
        priority: 2,
        sortable: true,
      ),
      const TermColumn(
        '到期',
        width: 70,
        align: Alignment.centerRight,
        priority: 3,
      ),
      if (!compact)
        const TermColumn(
          '',
          width: 150,
          align: Alignment.centerRight,
          priority: 2,
        ),
    ];

    final sortCol = sort == null
        ? null
        : _sortByColumn.entries.where((e) => e.value == sort).firstOrNull?.key;

    return TermTable<Pod>(
      columns: columns,
      rows: pods,
      rowKey: (p) => p.id,
      activeKey: activeKey,
      selected: selected,
      onToggle: onToggle,
      onToggleAll: onToggleAll,
      checkboxLabel: (p) => '选择 ${p.name}',
      toggleAllLabel: '全选可管理的 Pod',
      selectable: (p) => repo.manages(p.nodeId),
      sortColumn: sortCol,
      sortAscending: sortAscending,
      onSort: onSort == null
          ? null
          : (i) {
              final s = _sortByColumn[i];
              if (s != null) onSort!(s);
            },
      emptyText: '没有符合条件的 Pod',
      onTap: (p) => context.nav.selectPod(p.id),
      cells: (context, p) {
        final node = repo.nodeById(p.nodeId);
        final soon = soonestExpiry(p);
        return [
          Plain(p.name, bold: true),
          Plain(node?.name ?? p.nodeId),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: TierBadge(p.tier),
          ),
          PodStateChip(p.state),
          MiniBar(
            value: p.usedFraction * 100,
            text: fmtRatioG(p.usedGb, p.quotaGb),
            textWidth: 70,
          ),
          p.measured
              ? MiniBar(
                  value: p.cpuCores == 0 ? 0 : p.cpuPct / p.cpuCores,
                  text: '${p.cpuPct.round()}%',
                )
              : const Dim('—'),
          p.measured
              ? MiniBar(
                  value: p.memQuotaGb == 0 ? 0 : p.memGb / p.memQuotaGb * 100,
                  text: fmtShortGb(p.memGb),
                )
              : const Dim('—'),
          p.hasGpu
              ? MiniBar(
                  value: p.gpuMemGb / p.gpuMemQuotaGb! * 100,
                  text: fmtShortGb(p.gpuMemGb),
                )
              : const Dim('—'),
          Dim(p.net.label),
          Text(
            '${p.tenants.length}',
            style: context.text.bodyLarge?.copyWith(
              color: p.tenants.isEmpty ? c.textMuted : c.textPrimary,
            ),
          ),
          soon == null
              ? const Dim('—')
              : Text(
                  fmtShortDuration(soon),
                  maxLines: 1,
                  style: context.text.bodySmall?.copyWith(
                    color: soon < const Duration(hours: 3)
                        ? c.warning
                        : c.textSecondary,
                  ),
                ),
          if (!compact)
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (repo.manages(p.nodeId))
                    TermAction(
                      p.state == PodState.paused ? '继续' : '暂停',
                      dense: true,
                      onTap: () =>
                          repo.setPodPaused(p.id, p.state != PodState.paused),
                    ),
                  const SizedBox(width: 6),
                  TermAction(
                    '打开',
                    dense: true,
                    tone: ActionTone.primary,
                    icon: Icons.arrow_outward_rounded,
                    onTap: () => context.nav.selectPod(p.id),
                  ),
                ],
              ),
            ),
        ];
      },
    );
  }
}

/// 手机上的 Pod 行：第一行 = 复选 + Pod 名 + 状态，第二行 = 宿主/隔离级别 + 磁盘。
class _CompactPodList extends StatelessWidget {
  const _CompactPodList({
    required this.repo,
    required this.pods,
    required this.selected,
    required this.onToggle,
    required this.onToggleAll,
    required this.activeKey,
  });

  final MeshRepository repo;
  final List<Pod> pods;
  final Set<String>? selected;
  final void Function(Pod, bool)? onToggle;
  final ValueChanged<bool>? onToggleAll;
  final String? activeKey;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    if (pods.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 28),
        child: Center(
          child: Text(
            '没有符合条件的 Pod',
            style: context.text.bodyMedium?.copyWith(color: c.textMuted),
          ),
        ),
      );
    }
    final manageable = [
      for (final p in pods)
        if (repo.manages(p.nodeId)) p,
    ];
    final checks =
        selected != null && onToggle != null && manageable.isNotEmpty;
    final allSelected =
        checks && manageable.every((p) => selected!.contains(p.id));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (checks && onToggleAll != null)
          Container(
            height: 36,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  color: c.borderSubtle.withValues(alpha: 0.7),
                ),
              ),
            ),
            child: Row(
              children: [
                _CheckBox(
                  label: allSelected ? '取消全选' : '全选可管理的 Pod',
                  value: allSelected,
                  onTap: () => onToggleAll!(!allSelected),
                ),
                const SizedBox(width: 10),
                Text(
                  allSelected ? '取消全选' : '全选可管理的 Pod',
                  style: context.text.labelMedium?.copyWith(color: c.textMuted),
                ),
              ],
            ),
          ),
        for (final p in pods)
          _CompactPodRow(
            repo: repo,
            pod: p,
            checked: checks && selected!.contains(p.id),
            showCheckbox: checks,
            onToggle: checks && repo.manages(p.nodeId)
                ? (v) => onToggle!(p, v)
                : null,
            active: activeKey != null && activeKey == p.id,
          ),
      ],
    );
  }
}

class _CompactPodRow extends StatelessWidget {
  const _CompactPodRow({
    required this.repo,
    required this.pod,
    required this.checked,
    required this.showCheckbox,
    required this.onToggle,
    required this.active,
  });

  final MeshRepository repo;
  final Pod pod;
  final bool checked;
  final bool showCheckbox;
  final ValueChanged<bool>? onToggle;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final node = repo.nodeById(pod.nodeId);
    final soon = soonestExpiry(pod);
    return PressFeedback(
      onTap: () => context.nav.selectPod(pod.id),
      pressedScale: 1,
      builder: (context, s) => Container(
        decoration: BoxDecoration(
          color: _rowSurface(
            c,
            s,
            base: active ? c.brandSoft : Colors.transparent,
          ),
          border: Border(
            left: BorderSide(
              color: active || s.focused ? c.brand : Colors.transparent,
              width: 2,
            ),
            bottom: BorderSide(color: c.borderSubtle.withValues(alpha: 0.7)),
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 11, 14, 11),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  if (showCheckbox) ...[
                    if (onToggle != null)
                      _CheckBox(
                        label: '选择 ${pod.name}',
                        value: checked,
                        onTap: () => onToggle!(!checked),
                      )
                    else
                      const SizedBox(width: 28, height: 28),
                    const SizedBox(width: 8),
                  ],
                  // 名字占满左侧，状态与到期靠右对齐，正好压在下面磁盘数值的右边缘上。
                  Expanded(
                    child: Text(
                      pod.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.text.titleMedium?.copyWith(
                        color: c.textPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  PodStateChip(pod.state),
                  // 到期原本是桌面端的独立一列，窄屏被藏掉。放在第一行右端：
                  // 塞进第二行会把宿主名挤成「笔记本 a…」。
                  if (soon != null) ...[
                    const SizedBox(width: 6),
                    Text(
                      fmtShortDuration(soon),
                      maxLines: 1,
                      style: context.text.labelMedium?.copyWith(
                        color: soon < const Duration(hours: 3)
                            ? c.warning
                            : c.textMuted,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 6),
              Padding(
                padding: EdgeInsets.only(left: showCheckbox ? 36 : 0),
                child: Row(
                  children: [
                    // 宿主名先拿够宽度：按比例分配时磁盘条占了 4/5，
                    // 「笔记本 air · T3」被压成「笔记本 a…」。
                    Expanded(
                      child: Text(
                        '${node?.name ?? pod.nodeId} · ${pod.tier.code}'
                        '${pod.tenants.isEmpty ? '' : ' · ${pod.tenants.length} 租户'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.text.bodySmall?.copyWith(
                          color: c.textMuted,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    SizedBox(
                      width: 128,
                      child: MiniBar(
                        value: pod.usedFraction * 100,
                        text: fmtRatioG(pod.usedGb, pod.quotaGb),
                        textWidth: 60,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 与桌面表格同一套视觉的 16px 复选框。
class _CheckBox extends StatelessWidget {
  const _CheckBox({
    required this.label,
    required this.value,
    required this.onTap,
  });

  final String label;
  final bool value;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return MergeSemantics(
      child: Semantics(
        label: label,
        checked: value,
        child: InkWell(
          onTap: onTap,
          customBorder: const CircleBorder(),
          child: Padding(
            padding: const EdgeInsets.all(6),
            child: Container(
              width: 16,
              height: 16,
              decoration: BoxDecoration(
                color: value ? c.brand : Colors.transparent,
                border: Border.all(color: value ? c.brand : c.borderStrong),
                borderRadius: BorderRadius.circular(4),
              ),
              child: value
                  ? Icon(Icons.check_rounded, size: 12, color: c.onBrand)
                  : null,
            ),
          ),
        ),
      ),
    );
  }
}

// ====================================================================
// 任务表
// ====================================================================

class JobsTable extends StatelessWidget {
  const JobsTable({
    super.key,
    required this.repo,
    required this.jobs,
    this.compact = false,
    this.showPod = true,
  });
  final MeshRepository repo;
  final List<Job> jobs;
  final bool compact;
  final bool showPod;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    // 手机上三列表格把任务名压成「finetu…」、把状态和进度挤在右侧。
    // 换成两行：名字独占一行，状态 / 进度 / Pod 放第二行。
    if (context.windowClass.isCompact) {
      return _CompactJobList(repo: repo, jobs: jobs, showPod: showPod);
    }
    final columns = <TermColumn>[
      const TermColumn('任务', flex: 3),
      if (showPod) TermColumn('Pod', flex: 2, priority: compact ? 3 : 2),
      const TermColumn('请求方', flex: 2, priority: 3),
      const TermColumn('状态', width: 92),
      const TermColumn('进度', flex: 3),
      const TermColumn(
        '耗时',
        width: 84,
        align: Alignment.centerRight,
        priority: 2,
      ),
      const TermColumn(
        '剩余',
        width: 84,
        align: Alignment.centerRight,
        priority: 3,
      ),
      if (!compact)
        const TermColumn(
          '',
          width: 150,
          align: Alignment.centerRight,
          priority: 2,
        ),
    ];
    return TermTable<Job>(
      columns: columns,
      rows: jobs,
      rowKey: (j) => j.id,
      emptyText: '没有任务',
      onTap: showPod
          ? (j) {
              final pod = repo.podById(j.podId);
              if (pod != null) context.nav.selectPod(pod.id);
            }
          : null,
      cells: (context, j) {
        final pod = repo.podById(j.podId);
        final node = pod == null ? null : repo.nodeById(pod.nodeId);
        return [
          Row(
            children: [
              Flexible(child: Plain(j.name, bold: true)),
              const SizedBox(width: 6),
              Flexible(child: Dim(j.id)),
            ],
          ),
          if (showPod)
            Plain(node == null ? j.podId : '${node.name}/${pod!.name}'),
          Plain(j.requester),
          JobStateChip(j.state),
          j.progress == null
              ? Dim(j.state.isActive ? '进行中…' : '—')
              : MiniBar(
                  value: j.progress! * 100,
                  thresholds: false,
                  color: j.state == JobState.failed ? c.critical : c.series[0],
                ),
          j.state == JobState.queued
              ? const Dim('—', align: TextAlign.right)
              : Text(
                  fmtDuration(j.elapsed),
                  maxLines: 1,
                  style: context.text.bodySmall,
                ),
          j.eta != null && j.state.isActive
              ? Text(
                  '~${fmtDuration(j.eta!)}',
                  maxLines: 1,
                  style: context.text.bodySmall,
                )
              : const Dim('—', align: TextAlign.right),
          if (!compact)
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (repo.live != null && repo.usesPod(j.podId))
                    TermAction(
                      '结果',
                      dense: true,
                      onTap: () => showJobOutput(context, repo.live!, j.id),
                    ),
                  if (j.state.isActive &&
                      pod != null &&
                      repo.manages(pod.nodeId))
                    TermAction(
                      '取消',
                      tone: ActionTone.danger,
                      dense: true,
                      onTap: () => repo.cancelJob(j.id),
                    ),
                ],
              ),
            ),
        ];
      },
    );
  }
}

/// 手机上的任务行：第一行任务名 + 状态，第二行 Pod 与进度。
class _CompactJobList extends StatelessWidget {
  const _CompactJobList({
    required this.repo,
    required this.jobs,
    required this.showPod,
  });

  final MeshRepository repo;
  final List<Job> jobs;
  final bool showPod;

  @override
  Widget build(BuildContext context) {
    if (jobs.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 28),
        child: Center(
          child: Text(
            '没有任务',
            style: context.text.bodyMedium?.copyWith(
              color: context.cet.textMuted,
            ),
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final j in jobs)
          _CompactJobRow(repo: repo, job: j, showPod: showPod),
      ],
    );
  }
}

class _CompactJobRow extends StatelessWidget {
  const _CompactJobRow({
    required this.repo,
    required this.job,
    required this.showPod,
  });

  final MeshRepository repo;
  final Job job;
  final bool showPod;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final pod = repo.podById(job.podId);
    final node = pod == null ? null : repo.nodeById(pod.nodeId);
    final where = node == null ? job.podId : '${node.name}/${pod!.name}';
    return PressFeedback(
      onTap: showPod && pod != null
          ? () => context.nav.selectPod(pod.id)
          : null,
      pressedScale: 1,
      builder: (context, s) => Container(
        padding: const EdgeInsets.fromLTRB(14, 11, 14, 11),
        decoration: BoxDecoration(
          color: _rowSurface(c, s),
          border: Border(
            bottom: BorderSide(color: c.borderSubtle.withValues(alpha: 0.7)),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Flexible(
                  child: Text(
                    job.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.text.titleMedium?.copyWith(
                      color: c.textPrimary,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                JobStateChip(job.state),
              ],
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  flex: 3,
                  child: Text(
                    showPod ? where : job.id,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.text.bodySmall?.copyWith(color: c.textMuted),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 4,
                  child: job.progress == null
                      ? Align(
                          alignment: Alignment.centerRight,
                          child: Text(
                            // 状态芯片已经把「排队中 / 运行中」说了，这里再写
                            // 「进行中…」是同一句话说两遍。桌面上这一列是
                            // 「耗时」，手机上没有别的列放它；排队中的耗时是
                            // 零，显示 0 秒会像卡住了，跟桌面一样留空。
                            job.state == JobState.queued
                                ? '—'
                                : fmtDuration(job.elapsed),
                            style: context.text.bodySmall?.copyWith(
                              color: c.textMuted,
                            ),
                          ),
                        )
                      : MiniBar(
                          value: job.progress! * 100,
                          thresholds: false,
                          color: job.state == JobState.failed
                              ? c.critical
                              : c.series[0],
                          textWidth: 38,
                        ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// ====================================================================
// 推理端点表
// ====================================================================

class EndpointsTable extends StatelessWidget {
  const EndpointsTable({super.key, required this.repo, this.compact = false});
  final MeshRepository repo;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    // 手机：表格只剩「模型 / 负载」两列，宿主、延迟、吞吐全被藏掉，
    // 而这三项正是选端点时要看的。改成两行式。
    if (context.windowClass.isCompact) {
      return _CompactEndpointList(repo: repo);
    }
    final columns = <TermColumn>[
      const TermColumn('模型', flex: 3),
      const TermColumn('宿主', flex: 2, priority: 2),
      const TermColumn('量化', width: 96, priority: 3),
      const TermColumn('负载', flex: 3),
      const TermColumn(
        '延迟',
        width: 70,
        align: Alignment.centerRight,
        priority: 2,
      ),
      const TermColumn(
        '速度',
        width: 90,
        align: Alignment.centerRight,
        priority: 2,
      ),
      if (!compact) const TermColumn('端点', flex: 5, priority: 3),
    ];
    return TermTable<InferenceEndpoint>(
      columns: columns,
      rows: repo.endpoints,
      rowKey: (e) => e.url,
      emptyText: '网格里还没有推理端点',
      cells: (context, e) => [
        Row(
          children: [
            Container(
              width: 6,
              height: 6,
              color: c.series[repo.endpoints.indexOf(e) % c.series.length],
            ),
            const SizedBox(width: 8),
            Flexible(child: Plain(e.model, bold: true)),
          ],
        ),
        Plain(repo.nodeById(e.nodeId)?.name ?? e.nodeId),
        Dim(e.quant),
        MiniBar(value: e.loadPct),
        Text('${e.latencyMs}ms', style: context.text.bodySmall),
        Text(
          e.tokensPerSec > 0 ? '${e.tokensPerSec} tok/s' : '嵌入',
          style: context.text.bodySmall,
        ),
        if (!compact)
          CopyText(
            e.url,
            style: context.text.bodySmall?.copyWith(color: c.brand),
          ),
      ],
    );
  }
}

/// 手机上的端点行：第一行 = 色点 + 模型名 + 负载条，
/// 第二行 = 宿主 · 量化 · 延迟 · 吞吐。
class _CompactEndpointList extends StatelessWidget {
  const _CompactEndpointList({required this.repo});

  final MeshRepository repo;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final rows = repo.endpoints;
    if (rows.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 28),
        child: Center(
          child: Text(
            '网格里还没有推理端点',
            style: context.text.bodyMedium?.copyWith(color: c.textMuted),
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < rows.length; i++)
          _CompactEndpointRow(
            repo: repo,
            endpoint: rows[i],
            color: c.series[i % c.series.length],
          ),
      ],
    );
  }
}

class _CompactEndpointRow extends StatelessWidget {
  const _CompactEndpointRow({
    required this.repo,
    required this.endpoint,
    required this.color,
  });

  final MeshRepository repo;
  final InferenceEndpoint endpoint;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final e = endpoint;
    // 桌面表格里「量化」和「速度」是两列，各写一次不算重复；挤进一行后
    // `FP16 · 嵌入 · 140ms · 嵌入` 就成了同一句话说两遍。没有 tok/s 的端点
    // 只在量化没写明用途时才补一个「嵌入」。
    final speed = e.tokensPerSec > 0 ? '${e.tokensPerSec} tok/s' : '嵌入';
    final detail = [
      repo.nodeById(e.nodeId)?.name ?? e.nodeId,
      e.quant,
      '${e.latencyMs}ms',
      if (e.tokensPerSec > 0 || !e.quant.contains('嵌入')) speed,
    ].join(' · ');
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 11, 14, 11),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: c.borderSubtle.withValues(alpha: 0.7)),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(width: 6, height: 6, color: color),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  e.model,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.text.titleMedium?.copyWith(
                    color: c.textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: 110,
                child: MiniBar(value: e.loadPct, textWidth: 36),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Padding(
            padding: const EdgeInsets.only(left: 14),
            child: Text(
              detail,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: context.text.bodySmall?.copyWith(color: c.textMuted),
            ),
          ),
        ],
      ),
    );
  }
}

// ====================================================================
// 授权表
// ====================================================================

List<Grant> allGrants(MeshRepository repo) => [
  for (final n in repo.nodes)
    for (final p in n.pods)
      for (final t in p.tenants) Grant(pod: p, node: n, tenant: t),
];

class GrantsTable extends StatelessWidget {
  const GrantsTable({super.key, required this.repo, required this.grants});
  final MeshRepository repo;
  final List<Grant> grants;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    // 手机上「租户」和「POD」两列只剩半个字宽，两列都被截成「Claude…」
    // 「笔记本 air/…」，撤销按钮还要抢位置。改成两行式。
    if (context.windowClass.isCompact) {
      return _CompactGrantList(repo: repo, grants: grants);
    }
    return TermTable<Grant>(
      columns: const [
        TermColumn('租户', flex: 3),
        TermColumn('角色', width: 92, priority: 2),
        TermColumn('POD', flex: 3),
        TermColumn('隔离', width: 64, priority: 3),
        TermColumn('到期', width: 96, priority: 2),
        TermColumn('最近使用', width: 96, priority: 2),
        TermColumn('令牌', width: 110, priority: 3),
        TermColumn('', width: 150, align: Alignment.centerRight),
      ],
      rows: grants,
      rowKey: (g) => g.id,
      emptyText: '还没有任何授权。把 Pod 分享给其他设备或 AI 代理后，会出现在这里。',
      onTap: (g) => context.nav.selectPod(g.pod.id),
      cells: (context, g) {
        final exp = g.tenant.expires;
        return [
          Row(
            children: [
              Container(
                width: 16,
                height: 16,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: c
                      .series[g.tenant.name.hashCode.abs() % c.series.length]
                      .withValues(alpha: 0.25),
                  border: Border.all(
                    color: c
                        .series[g.tenant.name.hashCode.abs() % c.series.length],
                  ),
                ),
                child: Text(
                  g.tenant.name.characters.first,
                  style: context.text.labelMedium?.copyWith(
                    fontSize: 9,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Flexible(child: Plain(g.tenant.name, bold: true)),
            ],
          ),
          Dim(g.tenant.role),
          Row(
            children: [Flexible(child: Plain('${g.node.name}/${g.pod.name}'))],
          ),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: TierBadge(g.pod.tier),
          ),
          exp == null
              ? const Dim('长期')
              : Text(
                  fmtShortDuration(exp),
                  maxLines: 1,
                  style: context.text.bodySmall?.copyWith(
                    color: exp < const Duration(hours: 3)
                        ? c.warning
                        : c.textSecondary,
                  ),
                ),
          Dim(fmtLastActive(g.tenant.lastActive)),
          Dim(
            ellipsizeMiddle(
              g.tenant.tokenFingerprint ??
                  'demo-${g.id.hashCode.abs().toRadixString(16)}',
              head: 6,
              tail: 4,
            ),
          ),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerRight,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (g.tenant.permissions != null &&
                    g.tenant.tokenFingerprint != null &&
                    repo.live != null &&
                    repo.manages(g.node.id))
                  TermAction(
                    '权限',
                    icon: Icons.tune_rounded,
                    dense: true,
                    onTap: () => showPermissionEditor(context, g, repo.live!),
                  ),
                if (exp != null && !repo.coreInfo.isLive)
                  TermAction(
                    '+1h',
                    dense: true,
                    onTap: () => repo.extendTenant(
                      g.pod.id,
                      g.tenant.name,
                      const Duration(hours: 1),
                    ),
                  ),
                TermAction(
                  '撤销',
                  tone: ActionTone.danger,
                  dense: true,
                  onTap: () => confirmRevoke(context, repo, g),
                ),
              ],
            ),
          ),
        ];
      },
    );
  }
}

/// 手机上的授权行：第一行租户名，第二行 Pod 路径与到期时间。
class _CompactGrantList extends StatelessWidget {
  const _CompactGrantList({required this.repo, required this.grants});

  final MeshRepository repo;
  final List<Grant> grants;

  @override
  Widget build(BuildContext context) {
    if (grants.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 16),
        child: Center(
          child: Text(
            '还没有任何授权。把 Pod 分享给其他设备或 AI 代理后，会出现在这里。',
            textAlign: TextAlign.center,
            style: context.text.bodyMedium?.copyWith(
              color: context.cet.textMuted,
            ),
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final g in grants) _CompactGrantRow(repo: repo, grant: g),
      ],
    );
  }
}

class _CompactGrantRow extends StatelessWidget {
  const _CompactGrantRow({required this.repo, required this.grant});

  final MeshRepository repo;
  final Grant grant;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final g = grant;
    final exp = g.tenant.expires;
    final color = c.series[g.tenant.name.hashCode.abs() % c.series.length];
    return PressFeedback(
      onTap: () => context.nav.selectPod(g.pod.id),
      pressedScale: 1,
      builder: (context, s) => Container(
        padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
        decoration: BoxDecoration(
          color: _rowSurface(c, s),
          border: Border(
            bottom: BorderSide(color: c.borderSubtle.withValues(alpha: 0.7)),
          ),
        ),
        // 动作放第一行、说明独占第二行。之前动作挂在整行右侧，把
        // 「工作站 desk/friend-tmp · 一次性分享 · 1h42m…」压成一条省略号。
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 16,
                  height: 16,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.25),
                    border: Border.all(color: color),
                  ),
                  child: Text(
                    g.tenant.name.characters.first,
                    style: context.text.labelMedium?.copyWith(
                      fontSize: 9,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    g.tenant.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.text.titleMedium?.copyWith(
                      color: c.textPrimary,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                if (g.tenant.permissions != null &&
                    g.tenant.tokenFingerprint != null &&
                    repo.live != null &&
                    repo.manages(g.node.id))
                  TermAction(
                    '权限',
                    icon: Icons.tune_rounded,
                    dense: true,
                    onTap: () => showPermissionEditor(context, g, repo.live!),
                  ),
                if (exp != null && !repo.coreInfo.isLive)
                  TermAction(
                    '+1h',
                    dense: true,
                    onTap: () => repo.extendTenant(
                      g.pod.id,
                      g.tenant.name,
                      const Duration(hours: 1),
                    ),
                  ),
                TermAction(
                  '撤销',
                  tone: ActionTone.danger,
                  dense: true,
                  onTap: () => confirmRevoke(context, repo, g),
                ),
              ],
            ),
            const SizedBox(height: 5),
            Text(
              '${g.node.name}/${g.pod.name} · ${g.tenant.role}'
              '${exp == null ? ' · 长期' : ' · ${fmtShortDuration(exp)}后到期'}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: context.text.bodySmall?.copyWith(
                color: exp != null && exp < const Duration(hours: 3)
                    ? c.warning
                    : c.textMuted,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

Future<void> confirmRevoke(
  BuildContext context,
  MeshRepository repo,
  Grant g,
) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              CommandLine(
                'cet grant revoke ${g.pod.id} --tenant "${g.tenant.name}"',
              ),
              const SizedBox(height: 14),
              Text(
                '撤销 ${g.tenant.name} 对 ${g.node.name}/${g.pod.name} 的授权？',
                style: ctx.text.titleLarge,
              ),
              const SizedBox(height: 6),
              Text(
                '令牌会加入撤销列表，该租户正在进行的会话会被立即断开；它在 Pod 里的任务也会被终止。',
                style: ctx.text.bodyMedium,
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TermAction('取消', onTap: () => Navigator.pop(ctx, false)),
                  const SizedBox(width: 8),
                  TermAction(
                    '撤销授权',
                    tone: ActionTone.danger,
                    onTap: () => Navigator.pop(ctx, true),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    ),
  );
  if (ok != true) return;
  final id = g.tenant.tokenFingerprint;
  if (repo.live != null && id != null) {
    final result = await repo.live!.execute({
      'type': 'revoke_token',
      'id': id,
      '_node_id': g.node.id,
    });
    if (!result.ok && context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('撤销失败，请刷新授权状态。')));
    }
  } else {
    await repo.revokeTenant(g.pod.id, g.tenant.name);
  }
}

// ====================================================================
// 设备表（设备页与仪表盘共用）
// ====================================================================

class NodesTable extends StatelessWidget {
  const NodesTable({
    super.key,
    required this.nodes,
    this.activeId,
    this.onTap,
    this.onMenu,
    this.compact = false,
  });
  final List<MeshNode> nodes;
  final String? activeId;
  final ValueChanged<MeshNode>? onTap;
  final void Function(MeshNode node, Offset at)? onMenu;

  /// 手机：表格只有三列可显示，设备名和路径都会被截成「笔…」「局域网直连 …」。
  /// 改成两行一行：第一行设备名，第二行路径 + CPU，信息不丢也不挤。
  final bool compact;

  @override
  Widget build(BuildContext context) {
    if (compact) {
      return _CompactNodeList(
        nodes: nodes,
        activeId: activeId,
        onTap: onTap,
        onMenu: onMenu,
      );
    }
    final c = context.cet;
    final cols = <TermColumn>[
      const TermColumn('设备', flex: 4),
      const TermColumn('路径', flex: 4),
      const TermColumn('系统', flex: 3, priority: 3),
      const TermColumn('CPU', flex: 3),
      const TermColumn('内存', flex: 3, priority: 2),
      const TermColumn('GPU', flex: 3, priority: 3),
      const TermColumn(
        'Pod',
        width: 44,
        align: Alignment.centerRight,
        priority: 2,
      ),
    ];
    return TermTable<MeshNode>(
      columns: cols,
      rows: nodes,
      rowKey: (n) => n.id,
      activeKey: activeId,
      onTap: onTap,
      onMenu: onMenu,
      cells: (context, n) => [
        NodeCell(n),
        PathCell(n),
        Dim('${osLabel(n.os)} ${n.osVersion.split(' ').last}'),
        n.online ? MiniBar(value: n.cpu) : const Dim('—'),
        n.online ? MiniBar(value: n.mem) : const Dim('—'),
        n.online && n.hasGpu ? MiniBar(value: n.gpu!) : const Dim('—'),
        Text(
          '${n.pods.length}',
          style: context.text.bodyLarge?.copyWith(
            color: n.pods.isEmpty ? c.textMuted : c.textPrimary,
          ),
        ),
      ],
    );
  }
}

/// 手机上的设备行：两行文字替代横向表格。
/// 第一行 = 状态点 + 图标 + 设备名（放得下就带「本机」标签），
/// 第二行 = 连接路径 + CPU 数值；离线设备只显示「离线」。
class _CompactNodeList extends StatelessWidget {
  const _CompactNodeList({
    required this.nodes,
    required this.activeId,
    required this.onTap,
    required this.onMenu,
  });

  final List<MeshNode> nodes;
  final String? activeId;
  final ValueChanged<MeshNode>? onTap;
  final void Function(MeshNode node, Offset at)? onMenu;

  @override
  Widget build(BuildContext context) {
    if (nodes.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 28),
        child: Center(
          child: Text(
            '没有符合条件的设备',
            style: context.text.bodyMedium?.copyWith(
              color: context.cet.textMuted,
            ),
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final n in nodes)
          _CompactNodeRow(
            node: n,
            active: activeId != null && activeId == n.id,
            onTap: onTap == null ? null : () => onTap!(n),
            onMenu: onMenu == null ? null : (at) => onMenu!(n, at),
          ),
      ],
    );
  }
}

class _CompactNodeRow extends StatelessWidget {
  const _CompactNodeRow({
    required this.node,
    required this.active,
    required this.onTap,
    required this.onMenu,
  });

  final MeshNode node;
  final bool active;
  final VoidCallback? onTap;
  final ValueChanged<Offset>? onMenu;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final live = node.online;
    return PressFeedback(
      onTap: onTap,
      onSecondaryTapDown: onMenu == null
          ? null
          : (d) => onMenu!(d.globalPosition),
      pressedScale: 1,
      builder: (context, s) => Container(
        decoration: BoxDecoration(
          color: _rowSurface(
            c,
            s,
            base: active ? c.brandSoft : Colors.transparent,
          ),
          border: Border(
            left: BorderSide(
              color: active || s.focused ? c.brand : Colors.transparent,
              width: 2,
            ),
            bottom: BorderSide(color: c.borderSubtle.withValues(alpha: 0.7)),
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 11, 14, 11),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  StatusDot(
                    color: live ? linkColor(c, node.path.kind) : c.textMuted,
                    ring: !live,
                    size: 8,
                  ),
                  const SizedBox(width: 8),
                  Icon(
                    deviceIcon(node.kind),
                    size: 15,
                    color: live ? c.textSecondary : c.textMuted,
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      node.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.text.titleMedium?.copyWith(
                        color: live ? c.textPrimary : c.textMuted,
                      ),
                    ),
                  ),
                  if (node.isSelf) ...[
                    const SizedBox(width: 6),
                    const Tag('本机'),
                  ],
                ],
              ),
              const SizedBox(height: 6),
              Padding(
                padding: const EdgeInsets.only(left: 16),
                child: Row(
                  children: [
                    Expanded(child: PathCell(node)),
                    const SizedBox(width: 10),
                    if (live)
                      Text(
                        'CPU ${node.cpu.round()}%',
                        style: context.text.labelMedium?.copyWith(
                          color: meterColor(c, node.cpu),
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
