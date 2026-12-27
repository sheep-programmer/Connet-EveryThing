import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../core/live_operations.dart';
import '../../data/mesh_repository.dart';
import '../../data/models.dart';
import '../../design/tokens.dart';
import '../../design/widgets/layout.dart';
import '../../design/widgets/page_scaffold.dart';
import '../../design/widgets/term.dart';
import '../../shell/nav.dart';
import '../../core/cluster_operations.dart';
import '../cluster/cluster_page.dart';
import '../cluster/run_view.dart';
import '../cluster/test_dialog.dart';
import 'capsule_dialog.dart';
import 'create_pod_sheet.dart';
import 'shares_tabs.dart';
import 'pod_detail.dart';
import 'tables.dart';
import 'share_file.dart' show desktopHost;
import 'docker_panel.dart';

/// 共享算力：全网格所有共享出去的 Pod / 任务 / 推理端点 / 授权，集中查看与管理。
/// 路由：`/shares/{pods|jobs|inference|grants}`，`/shares/pods/:node/:pod` 是 Pod 详情。

/// Shell lines for the loopback gateway. The port is the daemon's default
/// (`--gateway-listen`); the key is a placeholder for a scoped credential.
const gatewayEnvExample =
    'export OPENAI_BASE_URL=http://127.0.0.1:4788/v1\n'
    'export OPENAI_API_KEY=<scoped-token>';

class ComputePage extends StatelessWidget {
  const ComputePage({super.key});

  @override
  Widget build(BuildContext context) {
    final nav = context.nav;
    return MeshBuilder(
      builder: (context, repo) {
        final podId = nav.selectedPodId;
        final pod = podId == null ? null : repo.podById(podId);
        if (podId != null) {
          return PodDetailPage(
            podId: podId,
            pod: pod,
            onBack: () => nav.setSharesTab(SharesTab.pods),
          );
        }
        if (nav.sharesTab == SharesTab.cluster) {
          final runId = nav.selectedClusterRunId;
          if (runId != null) {
            try {
              return RunView(
                cluster: repo.cluster,
                runId: runId,
                approve: repo.approve,
                testSupportFor: (modelId) =>
                    clusterTestSupportFor(repo, modelId: modelId),
              );
            } on ClusterError catch (error) {
              return _ClusterUnavailable(message: error.message);
            }
          }
          return const ClusterPage();
        }
        return _Shares(
          repo: repo,
          tab: nav.sharesTab,
          nodeFilter: nav.query['node'],
        );
      },
    );
  }
}

class _Shares extends StatefulWidget {
  const _Shares({required this.repo, required this.tab, this.nodeFilter});
  final MeshRepository repo;
  final SharesTab tab;
  final String? nodeFilter;

  @override
  State<_Shares> createState() => _SharesState();
}

class _SharesState extends State<_Shares> {
  final _filterCtl = TextEditingController();
  PodState? _state;
  IsolationTier? _tier;
  bool _jobsActiveOnly = true;
  PodSort _sort = PodSort.name;
  bool _asc = true;
  final Set<String> _selected = {};

  @override
  void dispose() {
    _filterCtl.dispose();
    super.dispose();
  }

  List<Pod> _filteredPods() {
    final q = _filterCtl.text.trim().toLowerCase();
    final repo = widget.repo;
    final list = repo.allPods.where((p) {
      if (widget.nodeFilter != null && p.nodeId != widget.nodeFilter) {
        return false;
      }
      if (_state != null && p.state != _state) return false;
      if (_tier != null && p.tier != _tier) return false;
      if (q.isEmpty) return true;
      final node = repo.nodeById(p.nodeId)?.name.toLowerCase() ?? '';
      return p.name.toLowerCase().contains(q) ||
          node.contains(q) ||
          (p.template ?? '').toLowerCase().contains(q) ||
          p.tenants.any((t) => t.name.toLowerCase().contains(q));
    }).toList();
    int cmp(Pod a, Pod b) => switch (_sort) {
      PodSort.name => a.name.compareTo(b.name),
      PodSort.node => (repo.nodeById(a.nodeId)?.name ?? '').compareTo(
        repo.nodeById(b.nodeId)?.name ?? '',
      ),
      PodSort.state => a.state.index.compareTo(b.state.index),
      PodSort.disk => a.usedFraction.compareTo(b.usedFraction),
      PodSort.tenants => a.tenants.length.compareTo(b.tenants.length),
    };
    list.sort((a, b) => _asc ? cmp(a, b) : cmp(b, a));
    return list;
  }

  void _bulk(void Function(Pod p) f) {
    for (final id in _selected.toList()) {
      final p = widget.repo.podById(id);
      if (p != null && widget.repo.manages(p.nodeId)) f(p);
    }
  }

  @override
  Widget build(BuildContext context) {
    final repo = widget.repo;
    final pods = repo.allPods;
    final busy = pods.where((p) => p.state == PodState.busy).length;
    final used = pods.fold<double>(0, (a, p) => a + p.usedGb);
    final quota = pods.fold<double>(0, (a, p) => a + p.quotaGb);
    final gpuPods = pods.where((p) => p.hasGpu).toList();
    final gpuUsed = gpuPods.fold<double>(0, (a, p) => a + p.gpuMemGb);
    final gpuQuota = gpuPods.fold<double>(0, (a, p) => a + p.gpuMemQuotaGb!);
    final grants = allGrants(repo);
    final activeJobs = repo.jobs.where((j) => j.state.isActive).length;
    final throttled = pods
        .where(
          (p) => p.state == PodState.throttled || p.state == PodState.paused,
        )
        .length;

    final command = switch (widget.tab) {
      SharesTab.pods =>
        'cet shares ls${widget.nodeFilter != null ? ' --node ${widget.nodeFilter}' : ''}',
      SharesTab.jobs => 'cet jobs ls',
      SharesTab.inference => 'cet inference ls',
      SharesTab.cluster => 'cet cluster ls',
      SharesTab.grants => 'cet grants ls',
    };

    return PageScaffold(
      command: command,
      title: '共享算力',
      subtitle: '管理网格内的 Pod、任务与访问授权',
      actions: [
        if (desktopHost &&
            repo.live != null &&
            repo.nodes.any((n) => n.isSelf && n.online && repo.manages(n.id)))
          TermAction(
            'Docker 沙箱',
            key: const ValueKey('docker-open'),
            icon: Icons.layers_outlined,
            onTap: () => showDialog<void>(
              context: context,
              builder: (_) => const DockerPanel(),
            ),
          ),
        TermAction(
          '创建 Pod',
          icon: Icons.add_rounded,
          hint: 'n',
          tone: ActionTone.primary,
          onTap: () => showCreatePodSheet(context),
        ),
        if (!repo.coreInfo.isLive)
          TermAction(
            '一次性分享舱',
            icon: Icons.timelapse_rounded,
            onTap: () => showCreatePodSheet(context, ephemeral: true),
          )
        else if (repo.live != null &&
            repo.nodes.any((node) => repo.manages(node.id)))
          TermAction(
            '分享舱',
            icon: Icons.ios_share_rounded,
            key: const ValueKey('capsule-open'),
            onTap: () => showCapsuleDialog(context),
          ),
      ],
      children: [
        KpiStrip(
          items: [
            Kpi(
              'PODS',
              zh: 'Pod',
              '${pods.length}',
              sub: '$busy 运行 · $throttled 暂停/礼让',
              icon: Icons.inventory_2_rounded,
            ),
            Kpi(
              'DISK',
              zh: '磁盘',
              // 没有 Pod 时不显示「0 / 0G」：分母为 0 的比值没有意义。
              quota > 0 ? used.toStringAsFixed(0) : '—',
              unit: quota > 0 ? '/ ${quota.toStringAsFixed(0)}G' : '',
              sub: quota > 0 ? '${(used / quota * 100).round()}% 已使用' : '尚未分配',
              icon: Icons.storage_rounded,
            ),
            Kpi(
              'GPU MEM',
              zh: '显存',
              // 同理：没有 GPU Pod 时「0.0 / 0G」会被误读成测量值。
              gpuQuota > 0 ? gpuUsed.toStringAsFixed(1) : '—',
              unit: gpuQuota > 0 ? '/ ${gpuQuota.toStringAsFixed(0)}G' : '',
              sub: '${gpuPods.length} 个带 GPU 的 Pod',
              icon: Icons.memory_rounded,
            ),
            Kpi(
              'JOBS',
              zh: '任务',
              '$activeJobs',
              unit: '活动',
              sub: '共 ${repo.jobs.length} 条',
              icon: Icons.play_circle_outline_rounded,
            ),
            Kpi(
              'GRANTS',
              zh: '授权',
              '${grants.length}',
              sub: '${grants.map((g) => g.tenant.name).toSet().length} 个租户',
              icon: Icons.key_rounded,
            ),
          ],
        ),
        const VGap(20),
        SharesTabBar(
          counts: {
            SharesTab.pods: pods.length,
            SharesTab.jobs: repo.jobs.length,
            SharesTab.inference: repo.endpoints.length,
            SharesTab.cluster: 0,
            SharesTab.grants: grants.length,
          },
        ),
        const VGap(14),
        switch (widget.tab) {
          SharesTab.pods => _podsTab(context),
          SharesTab.jobs => _jobsTab(context),
          SharesTab.inference => _inferenceTab(context),
          SharesTab.cluster => const SizedBox.shrink(),
          SharesTab.grants => _grantsTab(context, grants),
        },
      ],
    );
  }

  // ------------------------------------------------------------ pods

  Widget _podsTab(BuildContext context) {
    final c = context.cet;
    final repo = widget.repo;
    final pods = _filteredPods();
    final nav = context.nav;

    final compact = context.windowClass.isCompact;
    final searchField = TextField(
      controller: _filterCtl,
      onChanged: (_) => setState(() {}),
      style: context.text.bodyLarge,
      decoration: InputDecoration(
        hintText: '搜索 Pod、设备或租户',
        prefixIcon: Icon(Icons.search_rounded, size: 18),
      ),
    );
    final filterChips = [
      if (widget.nodeFilter != null)
        TermChip(
          '设备 ${widget.nodeFilter}  ✕',
          selected: true,
          onTap: () => nav.setSharesTab(SharesTab.pods),
        ),
      TermChip(
        '全部状态',
        selected: _state == null,
        onTap: () => setState(() => _state = null),
      ),
      for (final s in const [
        PodState.busy,
        PodState.ready,
        PodState.throttled,
        PodState.paused,
      ])
        TermChip(
          s.label,
          selected: _state == s,
          onTap: () => setState(() => _state = _state == s ? null : s),
        ),
      for (final t in IsolationTier.values)
        TermChip(
          t.code,
          selected: _tier == t,
          onTap: () => setState(() => _tier = _tier == t ? null : t),
        ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 手机：搜索框独占一行，筛选芯片横向滑动成一条。原来它们挤在一个
        // Wrap 里，折成三行，表格被推到屏幕外。
        if (compact) ...[
          searchField,
          const VGap(8),
          ScrollFade(
            child: Row(
              children: [
                for (var i = 0; i < filterChips.length; i++) ...[
                  if (i > 0) const SizedBox(width: 6),
                  filterChips[i],
                ],
              ],
            ),
          ),
        ] else
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              SizedBox(width: 254, child: searchField),
              ...filterChips,
            ],
          ),
        const VGap(12),
        if (_selected.isNotEmpty)
          Container(
            margin: const EdgeInsets.only(bottom: 12),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            decoration: BoxDecoration(
              color: c.brandSoft,
              borderRadius: BorderRadius.circular(context.metrics.radiusMd),
              border: Border.all(color: c.brand.withValues(alpha: 0.35)),
            ),
            child: Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 6,
              children: [
                Text(
                  '已选 ${_selected.length} 个',
                  style: context.text.titleSmall?.copyWith(color: c.brand),
                ),
                TermAction(
                  '暂停',
                  icon: Icons.pause_rounded,
                  onTap: () => setState(
                    () => _bulk((p) => repo.setPodPaused(p.id, true)),
                  ),
                ),
                TermAction(
                  '继续',
                  icon: Icons.play_arrow_rounded,
                  onTap: () => setState(
                    () => _bulk((p) => repo.setPodPaused(p.id, false)),
                  ),
                ),
                if (!repo.coreInfo.isLive)
                  TermAction(
                    '快照',
                    onTap: () => _bulk((p) => repo.snapshotPod(p.id)),
                  ),
                TermAction(
                  '清除选择',
                  icon: Icons.close_rounded,
                  onTap: () => setState(_selected.clear),
                ),
              ],
            ),
          ),
        TermPanel(
          title: 'SHARED PODS',
          zh: '共享 Pod',
          count: pods.length,
          flush: true,
          child: PodsTable(
            repo: repo,
            pods: pods,
            selected: _selected,
            onToggle: (p, v) => setState(
              () => v && repo.manages(p.nodeId)
                  ? _selected.add(p.id)
                  : _selected.remove(p.id),
            ),
            onToggleAll: (v) => setState(() {
              if (v) {
                _selected.addAll(
                  pods.where((p) => repo.manages(p.nodeId)).map((p) => p.id),
                );
              } else {
                _selected.clear();
              }
            }),
            sort: _sort,
            sortAscending: _asc,
            onSort: (s) => setState(() {
              if (_sort == s) {
                _asc = !_asc;
              } else {
                _sort = s;
                _asc = true;
              }
            }),
          ),
        ),
      ],
    );
  }

  // ------------------------------------------------------------ jobs

  Widget _jobsTab(BuildContext context) {
    final repo = widget.repo;
    final jobs = repo.jobs
        .where((j) => !_jobsActiveOnly || j.state.isActive)
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 6,
          children: [
            TermChip(
              '进行中',
              selected: _jobsActiveOnly,
              onTap: () => setState(() => _jobsActiveOnly = true),
            ),
            TermChip(
              '全部',
              selected: !_jobsActiveOnly,
              onTap: () => setState(() => _jobsActiveOnly = false),
            ),
          ],
        ),
        const VGap(12),
        TermPanel(
          title: 'JOBS',
          zh: '任务',
          count: jobs.length,
          flush: true,
          child: JobsTable(repo: repo, jobs: jobs),
        ),
      ],
    );
  }

  // ------------------------------------------------------------ inference

  Widget _inferenceTab(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TermPanel(
          title: 'UNIFIED ENDPOINT',
          zh: '统一入口',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '本机 127.0.0.1 上的一个 OpenAI / Anthropic 兼容端点，请求自动路由到网格里最合适的设备。',
                style: context.text.bodyMedium,
              ),
              const VGap(10),
              const CodeBlock(gatewayEnvExample),
            ],
          ),
        ),
        const VGap(18),
        TermPanel(
          title: 'ENDPOINTS',
          zh: '推理端点',
          count: widget.repo.endpoints.length,
          flush: true,
          child: EndpointsTable(repo: widget.repo),
        ),
      ],
    );
  }

  // ------------------------------------------------------------ grants

  Widget _grantsTab(BuildContext context, List<Grant> grants) {
    return TermPanel(
      title: 'GRANTS',
      zh: '授权',
      count: grants.length,
      flush: true,
      child: GrantsTable(repo: widget.repo, grants: grants),
    );
  }
}

class _ClusterUnavailable extends StatelessWidget {
  const _ClusterUnavailable({required this.message});
  final String message;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return PageScaffold(
      title: '集群运行',
      children: [
        TermPanel(
          title: 'CLUSTER RUN',
          zh: '集群运行暂不可用',
          accent: c.warning,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: c.warning.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(context.metrics.radiusSm),
                ),
                child: Icon(Icons.cloud_off_rounded, color: c.warning),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('运行数据暂时不可用', style: context.text.titleSmall),
                    const SizedBox(height: 4),
                    Text(message, style: context.text.bodyMedium),
                    const VGap(12),
                    TermAction(
                      '返回集群',
                      icon: Icons.arrow_back_rounded,
                      tone: ActionTone.primary,
                      onTap: () => context.nav.push('/shares/cluster'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
