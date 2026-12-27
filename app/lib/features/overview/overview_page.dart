import 'package:flutter/material.dart';

import 'dart:async';

import '../../app/app_state.dart';
import '../../core/cluster_operations.dart';
import '../../core/live_operations.dart';
import '../../data/cluster_models.dart';
import '../../design/widgets/connection_panel.dart';
import '../../data/mesh_repository.dart';
import '../../data/models.dart';
import '../../design/format.dart';
import '../../design/tokens.dart';
import '../../design/widgets/approval_card.dart';
import '../../design/widgets/event_tile.dart';
import '../../design/widgets/layout.dart';
import '../../design/widgets/link_line.dart';
import '../../design/widgets/page_scaffold.dart';
import '../../design/widgets/press_feedback.dart';
import '../../design/widgets/status.dart';
import '../../design/widgets/term.dart';
import '../../shell/nav.dart';
import '../compute/tables.dart';
import 'mesh_topology_page.dart';
import '../pairing/add_device_dialog.dart';

/// 总览 = 控制面板：一排关键指标 + 设备 / 共享算力 / 任务 / 审批 / 推理 / 拓扑 / 日志。
class OverviewPage extends StatelessWidget {
  const OverviewPage({super.key});

  @override
  Widget build(BuildContext context) {
    return MeshBuilder(
      builder: (context, repo) {
        final compact = context.windowClass.isCompact;
        // 只把需要动作的 Pod 放进待处理：手动暂停是用户意图，不算告警；
        // 带 throttle_reason 的暂停才是配额或卷完整性触发的强制暂停。
        final alerts = [
          for (final p in repo.allPods)
            if (p.state == PodState.paused && p.throttleReason != null)
              (pod: p, message: '已强制暂停：${p.throttleReason} — 需要所有者检查')
            else if (p.state != PodState.paused && p.usedFraction >= 0.8)
              (
                pod: p,
                message:
                    '磁盘 ${(p.usedFraction * 100).round()}% — 接近 95% 将拒绝新任务',
              ),
        ];
        // 告警引擎的触发记录（核心推成 alert 事件）也进入待处理：
        // 只取最近 30 分钟并按内容去重，避免冷却窗口里同一条刷屏。
        final now = DateTime.now();
        final firedAlerts = <String, ActivityEvent>{
          for (final e in repo.events)
            if (e.kind == EventKind.alert &&
                now.difference(e.time).inMinutes < 30)
              e.title: e,
        };
        final attention =
            repo.approvals.length + alerts.length + firedAlerts.length;

        return PageScaffold(
          command: 'cet status',
          title: '总览',
          subtitle: attention == 0 ? '一切正常。' : '有 $attention 件事需要处理。',
          actions: [
            TermAction(
              '打开终端',
              hint: 't',
              icon: Icons.terminal_rounded,
              onTap: () => context.nav.go(Dest.terminal),
            ),
            if (!compact)
              TermAction(
                '添加设备',
                hint: 'a',
                icon: Icons.qr_code_scanner_rounded,
                tone: ActionTone.primary,
                onTap: () => showAddDeviceDialog(context),
              ),
          ],
          children: [
            _Kpis(repo: repo),
            _ClusterOverview(repo: repo),
            const VGap(18),
            if (repo.live?.connections.isNotEmpty == true) ...[
              ConnectionPanel(repo: repo),
              const VGap(18),
            ],
            LayoutBuilder(
              builder: (context, box) {
                final nodes = _NodesPanel(repo: repo);
                final pods = _PodsPanel(repo: repo);
                final jobs = _JobsPanel(repo: repo);
                final attention = _AttentionPanel(
                  repo: repo,
                  alerts: alerts,
                  firedAlerts: firedAlerts.values.toList(),
                );
                final inference = _InferencePanel(repo: repo);
                final topology = _TopologyPanel(repo: repo);
                final log = _LogPanel(repo: repo);
                const gap = VGap(18);

                // 窄屏优先审批，拓扑紧随其后。
                if (box.maxWidth < 1000) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      attention,
                      gap,
                      topology,
                      gap,
                      nodes,
                      gap,
                      pods,
                      gap,
                      jobs,
                      gap,
                      inference,
                      gap,
                      log,
                    ],
                  );
                }
                // 拓扑与待处理事件并排，设备和任务明细排在下一行。
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      flex: 7,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          topology,
                          gap,
                          nodes,
                          gap,
                          pods,
                          gap,
                          inference,
                        ],
                      ),
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      flex: 5,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [attention, gap, jobs, gap, log],
                      ),
                    ),
                  ],
                );
              },
            ),
          ],
        );
      },
    );
  }
}

// ---------------------------------------------------------------- 指标条

class _Kpis extends StatelessWidget {
  const _Kpis({required this.repo});
  final MeshRepository repo;

  @override
  Widget build(BuildContext context) {
    final online = repo.nodes.where((n) => n.online).length;
    // 本机没有对端链路，不能计入「直连/中继」台数。
    final direct = repo.nodes
        .where((n) => n.online && !n.isSelf && n.path.kind.isDirect)
        .length;
    final relay = repo.nodes
        .where((n) => n.online && !n.isSelf && n.path.kind.isRelayed)
        .length;
    final pods = repo.allPods;
    final busy = pods.where((p) => p.state == PodState.busy).length;
    final running = repo.jobs.where((j) => j.state == JobState.running).length;
    final queued = repo.jobs.where((j) => j.state == JobState.queued).length;
    final used = pods.fold<double>(0, (a, p) => a + p.usedGb);
    final quota = pods.fold<double>(0, (a, p) => a + p.quotaGb);
    final tenants = pods
        .expand((p) => p.tenants)
        .map((t) => t.name)
        .toSet()
        .length;
    return KpiStrip(
      items: [
        Kpi(
          'NODES',
          zh: '设备',
          '$online/${repo.nodes.length}',
          icon: Icons.devices_rounded,
          sub: online == repo.nodes.length
              ? '全部在线'
              : '${repo.nodes.length - online} 台离线',
          level: online == repo.nodes.length
              ? StatusLevel.good
              : StatusLevel.warning,
        ),
        Kpi(
          'LINKS',
          zh: '连接',
          repo.coreInfo.isLive ? '$online' : '$direct',
          icon: Icons.account_tree_rounded,
          unit: repo.coreInfo.isLive ? '在线' : '直连',
          sub: repo.coreInfo.isLive ? '路径质量未测量' : '$relay 走中继',
          level: repo.coreInfo.isLive || relay > 0 ? null : StatusLevel.good,
        ),
        Kpi(
          'SHARED PODS',
          zh: '共享 Pod',
          '${pods.length}',
          icon: Icons.inventory_2_rounded,
          sub: '$busy 运行中',
        ),
        // 没有 Pod 时不显示 `0 / 0G`：分母是 0 的比值没有意义，
        // 而且「0 / 0G」看起来像测量值而不是「还没有分配」。
        Kpi(
          'DISK',
          zh: '磁盘',
          quota > 0 ? used.toStringAsFixed(0) : '—',
          icon: Icons.storage_rounded,
          unit: quota > 0 ? '/ ${quota.toStringAsFixed(0)}G' : '',
          sub: quota > 0 ? '${(used / quota * 100).round()}% 已使用' : '尚未分配',
        ),
        Kpi(
          'JOBS',
          zh: '任务',
          '$running',
          icon: Icons.play_circle_outline_rounded,
          unit: '运行',
          sub: '$queued 排队',
        ),
        Kpi(
          'TENANTS',
          zh: '租户',
          '$tenants',
          icon: Icons.group_outlined,
          sub: '含 AI 代理',
        ),
        Kpi(
          'APPROVALS',
          zh: '待审批',
          '${repo.approvals.length}',
          icon: Icons.fact_check_outlined,
          sub: repo.approvals.isEmpty ? '无待审批' : '等待你确认',
          level: repo.approvals.isEmpty ? null : StatusLevel.warning,
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------- 面板

class _NodesPanel extends StatelessWidget {
  const _NodesPanel({required this.repo});
  final MeshRepository repo;

  @override
  Widget build(BuildContext context) {
    return TermPanel(
      title: 'NODES',
      zh: '设备',
      count: repo.nodes.length,
      flush: true,
      trailing: TermAction(
        '查看全部',
        icon: Icons.arrow_forward_rounded,
        dense: true,
        onTap: () => context.nav.go(Dest.devices),
      ),
      child: NodesTable(
        nodes: repo.nodes,
        // 总览在手机上只有一列宽，三列式表格会把设备名截成「笔…」。
        // 用和设备页同一套两行行式列表。
        compact: context.windowClass.isCompact,
        onTap: (n) => context.nav.selectNode(n.id),
      ),
    );
  }
}

class _AttentionPanel extends StatelessWidget {
  const _AttentionPanel({
    required this.repo,
    required this.alerts,
    required this.firedAlerts,
  });
  final MeshRepository repo;
  final List<({Pod pod, String message})> alerts;

  /// 最近 30 分钟的告警引擎触发（按时间倒序的事件）。
  final List<ActivityEvent> firedAlerts;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final total = repo.approvals.length + alerts.length + firedAlerts.length;
    return TermPanel(
      title: 'ATTENTION',
      zh: '待处理',
      count: total,
      accent: total == 0 ? null : c.warning,
      trailing: TermAction(
        '打开审计',
        icon: Icons.arrow_forward_rounded,
        dense: true,
        onTap: () => context.nav.go(Dest.activity),
      ),
      child: total == 0
          ? Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                children: [
                  Icon(Icons.check_circle_rounded, color: c.good, size: 19),
                  const SizedBox(width: 8),
                  Text(
                    '没有待处理的审批或告警。',
                    style: context.text.bodyLarge?.copyWith(color: c.good),
                  ),
                ],
              ),
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final a in repo.approvals)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: ApprovalCard(
                      request: a,
                      compact: true,
                      onApprove: () => repo.approve(a.id),
                      onReject: () => repo.reject(a.id),
                    ),
                  ),
                for (final a in alerts)
                  PressFeedback(
                    onTap: () => context.nav.selectPod(a.pod.id),
                    pressedScale: 1,
                    builder: (context, s) => Container(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      decoration: BoxDecoration(
                        color: s.pressed
                            ? c.textPrimary.withValues(alpha: 0.09)
                            : (s.hovered || s.focused
                                  ? c.textPrimary.withValues(alpha: 0.05)
                                  : Colors.transparent),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.warning_amber_rounded,
                            size: 17,
                            color: c.warning,
                          ),
                          const SizedBox(width: 7),
                          Expanded(
                            child: Text(
                              '${repo.nodeById(a.pod.nodeId)?.name}/${a.pod.name} ${a.message}',
                              style: context.text.bodyLarge,
                            ),
                          ),
                          Icon(
                            Icons.chevron_right_rounded,
                            size: 18,
                            color: c.textMuted,
                          ),
                        ],
                      ),
                    ),
                  ),
                for (final fired in firedAlerts)
                  PressFeedback(
                    onTap: () => context.nav.go(Dest.activity),
                    pressedScale: 1,
                    builder: (context, s) => Container(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      decoration: BoxDecoration(
                        color: s.pressed
                            ? c.textPrimary.withValues(alpha: 0.09)
                            : (s.hovered || s.focused
                                  ? c.textPrimary.withValues(alpha: 0.05)
                                  : Colors.transparent),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.warning_amber_rounded,
                            size: 17,
                            color: c.warning,
                          ),
                          const SizedBox(width: 7),
                          Expanded(
                            child: Text(
                              '${fired.title}'
                              '${fired.subtitle == null ? '' : ' — ${fired.subtitle}'}'
                              '（${fmtAgo(fired.time)}）',
                              style: context.text.bodyLarge,
                            ),
                          ),
                          Icon(
                            Icons.chevron_right_rounded,
                            size: 18,
                            color: c.textMuted,
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
    );
  }
}

class _PodsPanel extends StatelessWidget {
  const _PodsPanel({required this.repo});
  final MeshRepository repo;

  @override
  Widget build(BuildContext context) {
    return TermPanel(
      title: 'SHARED COMPUTE',
      zh: '共享算力',
      count: repo.allPods.length,
      flush: true,
      trailing: TermAction(
        '管理 Pod',
        icon: Icons.arrow_forward_rounded,
        dense: true,
        tone: ActionTone.primary,
        onTap: () => context.nav.go(Dest.compute),
      ),
      child: PodsTable(repo: repo, pods: repo.allPods, compact: true),
    );
  }
}

class _JobsPanel extends StatelessWidget {
  const _JobsPanel({required this.repo});
  final MeshRepository repo;

  @override
  Widget build(BuildContext context) {
    final active = repo.jobs.where((j) => j.state.isActive).toList();
    return TermPanel(
      title: 'JOBS',
      zh: '任务',
      count: active.length,
      flush: true,
      trailing: TermAction(
        '查看全部',
        icon: Icons.arrow_forward_rounded,
        dense: true,
        onTap: () => context.nav.go(Dest.compute, computeTab: 1),
      ),
      child: JobsTable(repo: repo, jobs: active, compact: true),
    );
  }
}

class _InferencePanel extends StatelessWidget {
  const _InferencePanel({required this.repo});
  final MeshRepository repo;

  @override
  Widget build(BuildContext context) {
    return TermPanel(
      title: 'INFERENCE POOL',
      zh: '推理池',
      count: repo.endpoints.length,
      flush: true,
      trailing: TermAction(
        '查看端点',
        icon: Icons.arrow_forward_rounded,
        dense: true,
        onTap: () => context.nav.go(Dest.compute, computeTab: 2),
      ),
      child: EndpointsTable(repo: repo, compact: true),
    );
  }
}

class _TopologyPanel extends StatelessWidget {
  const _TopologyPanel({required this.repo});
  final MeshRepository repo;

  @override
  Widget build(BuildContext context) {
    final nav = context.nav;
    return TermPanel(
      title: 'TOPOLOGY',
      zh: '网络拓扑',
      trailing: TermAction(
        '网格全景',
        icon: Icons.open_in_full_rounded,
        dense: true,
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) =>
                MeshTopologyPage(nav: nav, selectedId: nav.selectedNodeId),
          ),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MeshTopology(
            nodes: repo.nodes,
            height: context.windowClass.isCompact ? 310 : 328,
            onSelect: (n) => context.nav.selectNode(n.id),
          ),
          const SizedBox(height: 12),
          const Center(child: TopologyLegend()),
        ],
      ),
    );
  }
}

class _LogPanel extends StatelessWidget {
  const _LogPanel({required this.repo});
  final MeshRepository repo;

  @override
  Widget build(BuildContext context) {
    final items = repo.events.take(8).toList();
    return TermPanel(
      title: 'EVENT LOG',
      zh: '事件日志',
      trailing: TermAction(
        '查看日志',
        icon: Icons.arrow_forward_rounded,
        dense: true,
        onTap: () => context.nav.go(Dest.activity),
      ),
      child: Column(
        children: [
          for (final e in items)
            EventLine(
              e,
              dense: true,
              showSubtitle: false,
              onTap: e.nodeId == null
                  ? null
                  : () => context.nav.selectNode(e.nodeId),
            ),
        ],
      ),
    );
  }
}

/// 总览只在存在 Serving 集群运行时显示状态卡；没有运行时不占位置。
class _ClusterOverview extends StatefulWidget {
  const _ClusterOverview({required this.repo});
  final MeshRepository repo;

  @override
  State<_ClusterOverview> createState() => _ClusterOverviewState();
}

class _ClusterOverviewState extends State<_ClusterOverview> {
  Timer? _poll;
  bool _loading = false;
  bool _busy = false;
  ClusterRun? _run;
  ClusterRunMetrics? _metrics;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
    _poll = Timer.periodic(const Duration(seconds: 2), (_) {
      // 页面被其它路由盖住时不做无意义的轮询；回来后的下一拍自动恢复。
      if (!mounted) return;
      if (ModalRoute.of(context)?.isCurrent == false) return;
      unawaited(_load());
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    if (_loading) return;
    _loading = true;
    try {
      final cluster = widget.repo.cluster;
      final run = await cluster.run(null);
      if (!mounted) return;
      if (run == null || run.state != 'serving') {
        setState(() {
          _run = null;
          _metrics = null;
        });
        return;
      }
      ClusterRunMetrics? metrics;
      try {
        metrics = await cluster.metrics(run.runId);
      } on ClusterError {
        metrics = null;
      }
      if (!mounted) return;
      setState(() {
        _run = run;
        _metrics = metrics;
      });
    } on ClusterError {
      // 没有集群能力或读取失败时总览不显示卡片，也不编造状态。
      if (!mounted) return;
      setState(() {
        _run = null;
        _metrics = null;
      });
    } finally {
      _loading = false;
    }
  }

  Future<void> _stop() async {
    final run = _run;
    if (run == null || _busy) return;
    setState(() => _busy = true);
    try {
      await widget.repo.cluster.stop(run.runId);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _run = null;
        _metrics = null;
      });
    } on ClusterError catch (error) {
      if (!mounted) return;
      setState(() => _busy = false);
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(error.message)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final run = _run;
    if (run == null) return const SizedBox.shrink();
    final metrics = _metrics;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TermPanel(
          title: 'CLUSTER RUN',
          zh: '集群运行',
          trailing: TermAction(
            '停止',
            tone: ActionTone.danger,
            onTap: _busy ? null : _stop,
          ),
          child: Wrap(
            spacing: 22,
            runSpacing: 8,
            children: [
              Text('模型 ${run.modelId}', style: context.text.bodyMedium),
              Text(
                '实测 ${metrics == null ? '—' : metrics.tokensPerSecond.toStringAsFixed(1)} token/s',
                style: context.text.bodyMedium,
              ),
              Text(
                '队列 ${metrics?.queued ?? '—'}',
                style: context.text.bodyMedium,
              ),
              Text('运行 ${run.runId}', style: context.text.bodySmall),
            ],
          ),
        ),
        const VGap(18),
      ],
    );
  }
}
