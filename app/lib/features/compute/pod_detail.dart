import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../core/live_operations.dart';
import '../../data/models.dart';
import '../../design/format.dart';
import '../../design/theme.dart';
import '../../design/tokens.dart';
import '../../design/widgets/approval_card.dart';
import '../../design/widgets/cells.dart';
import '../../design/widgets/device_visuals.dart';
import '../../design/widgets/layout.dart';
import '../../design/widgets/page_scaffold.dart';
import '../../design/widgets/press_feedback.dart';
import '../../design/widgets/risk_badge.dart';
import '../../design/widgets/status.dart';
import '../../design/widgets/term.dart';
import '../../shell/nav.dart';
import 'tables.dart';
import 'pod_workbench.dart';

/// Pod 详情：`/shares/pods/:node/:pod`
class PodDetailPage extends StatelessWidget {
  const PodDetailPage({
    super.key,
    required this.podId,
    required this.pod,
    required this.onBack,
  });
  final String podId;
  final Pod? pod;
  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) {
    final p = pod;
    if (p == null) {
      return PageScaffold(
        command: 'cet pods show $podId',
        title: podId,
        subtitle: '找不到这个 Pod，它可能已经被销毁。',
        children: const [],
      );
    }
    final repo = context.repo;
    final node = repo.nodeById(p.nodeId);
    final jobs = repo.jobs.where((j) => j.podId == p.id).toList();
    final grants = allGrants(repo).where((g) => g.pod.id == p.id).toList();
    final paused = p.state == PodState.paused;

    return PageScaffold(
      command: 'cet pods show ${p.id}',
      title: '${node?.name ?? p.nodeId} / ${p.name}',
      subtitle:
          '${p.tier.code} ${p.tier.label}${p.template != null ? ' · 模板 ${p.template}' : ''}',
      children: [
        TermPanel(
          title: 'STATUS',
          zh: '状态',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 14,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  PodStateChip(p.state, bare: false),
                  TierBadge(p.tier, showLabel: true),
                  if (node != null)
                    PressFeedback(
                      onTap: () => context.nav.selectNode(node.id),
                      pressedScale: 0.97,
                      builder: (context, s) => Container(
                        decoration: BoxDecoration(
                          color: s.pressed
                              ? context.cet.textPrimary.withValues(alpha: 0.1)
                              : (s.hovered || s.focused
                                    ? context.cet.textPrimary.withValues(
                                        alpha: 0.05,
                                      )
                                    : context.cet.brandSoft),
                          borderRadius: BorderRadius.circular(9),
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 5,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              deviceIcon(node.kind),
                              size: 14,
                              color: context.cet.textSecondary,
                            ),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                node.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: context.text.bodyLarge?.copyWith(
                                  color: context.cet.brand,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (p.throttleReason != null)
                    StatusChip(
                      level: StatusLevel.warning,
                      label: p.throttleReason!,
                      compact: true,
                    ),
                ],
              ),
              const VGap(10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (repo.manages(p.nodeId))
                    TermAction(
                      paused ? '恢复' : '暂停',
                      hint: 'p',
                      icon: paused
                          ? Icons.play_arrow_rounded
                          : Icons.pause_rounded,
                      onTap: () => repo.setPodPaused(p.id, !paused),
                    ),
                  if (!repo.coreInfo.isLive)
                    TermAction(
                      '快照',
                      hint: 's',
                      icon: Icons.camera_outlined,
                      onTap: () {
                        repo.snapshotPod(p.id);
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text('已为 ${p.name} 创建快照 #${p.snapshots}'),
                          ),
                        );
                      },
                    ),
                  if (repo.manages(p.nodeId))
                    TermAction(
                      '调整配额',
                      hint: 'z',
                      icon: Icons.tune_rounded,
                      onTap: () => _resize(context, p),
                    ),
                  if (!repo.coreInfo.isLive)
                    TermAction(
                      '分享',
                      hint: 'g',
                      icon: Icons.ios_share_rounded,
                      onTap: () => ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('生成一次性分享链接（演示）')),
                      ),
                    ),
                  if (repo.manages(p.nodeId))
                    TermAction(
                      '销毁…',
                      icon: Icons.delete_outline_rounded,
                      tone: ActionTone.danger,
                      onTap: () => _destroy(context, p, onBack),
                    ),
                ],
              ),
            ],
          ),
        ),
        const VGap(18),
        ResponsiveSplit(
          breakpoint: 900,
          primaryFlex: 1,
          secondaryFlex: 1,
          primary: _Storage(pod: p),
          secondary: _Resources(pod: p),
        ),
        const VGap(18),
        if (repo.live != null && repo.usesPod(p.id)) ...[
          PodWorkbench(
            key: ValueKey(p.id),
            pod: p,
            operations: repo.live!,
            online: node?.online ?? false,
          ),
          const VGap(18),
        ],
        TermPanel(
          title: 'JOBS',
          zh: '任务',
          count: jobs.length,
          flush: true,
          child: JobsTable(repo: repo, jobs: jobs, showPod: false),
        ),
        const VGap(18),
        TermPanel(
          title: 'GRANTS',
          zh: '授权',
          count: grants.length,
          flush: true,
          child: GrantsTable(repo: repo, grants: grants),
        ),
        const VGap(18),
        if (repo.coreInfo.isLive)
          _Security(pod: p)
        else
          ResponsiveSplit(
            breakpoint: 900,
            primaryFlex: 1,
            secondaryFlex: 1,
            primary: _Security(pod: p),
            secondary: _Snapshots(pod: p),
          ),
      ],
    );
  }

  Future<void> _resize(BuildContext context, Pod p) async {
    final repo = context.repo;
    final navigator = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);
    var value = p.quotaGb;
    final min = p.usedGb.ceilToDouble().clamp(10, 4000).toDouble();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setState) => Dialog(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  CommandLine(
                    'cet pods resize ${p.id} --quota ${value.round()}G',
                  ),
                  const VGap(12),
                  Row(
                    children: [
                      Expanded(
                        child: Text('调整空间配额', style: ctx.text.titleLarge),
                      ),
                      const RiskBadge(Risk.l3, compact: true),
                    ],
                  ),
                  const VGap(4),
                  Text(
                    p.volumeMode == 'dir'
                        ? '目录模式通过 API 限制写入；本机直接写入不受此限额约束。不能小于已用的 ${fmtGb(p.usedGb)}。'
                        : '配额是硬上限：写满只会让 Pod 里的写入失败，不会挤占宿主空间。不能小于已用的 ${fmtGb(p.usedGb)}。',
                    style: ctx.text.bodyMedium,
                  ),
                  const VGap(10),
                  Row(
                    children: [
                      Text('${min.round()}G', style: ctx.text.bodySmall),
                      Expanded(
                        child: Slider(
                          value: value.clamp(min, 1000).toDouble(),
                          min: min,
                          max: 1000,
                          onChanged: (v) => setState(() => value = v),
                        ),
                      ),
                      SizedBox(
                        width: 56,
                        child: Text(
                          '${value.round()}G',
                          textAlign: TextAlign.right,
                          style: ctx.text.titleMedium,
                        ),
                      ),
                    ],
                  ),
                  const VGap(10),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      TermAction('取消', onTap: () => Navigator.pop(ctx, false)),
                      const SizedBox(width: 8),
                      TermAction(
                        '应用',
                        tone: ActionTone.primary,
                        onTap: () => Navigator.pop(ctx, true),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    if (ok != true) return;
    if (!navigator.mounted) return;
    final auth = await confirmWithBiometrics(
      navigator.context,
      reason: '调整配额属于 L3 操作，需要你确认',
    );
    if (!auth) return;
    final error = await repo.resizePod(p.id, value);
    if (error != null) return;
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          repo.coreInfo.isLive
              ? '配额调整已提交，请在审批中心确认'
              : '配额已调整为 ${value.round()} GB',
        ),
      ),
    );
  }

  Future<void> _destroy(
    BuildContext context,
    Pod p,
    VoidCallback onBack,
  ) async {
    final repo = context.repo;
    final navigator = Navigator.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => _DestroyDialog(pod: p),
    );
    if (ok != true || !navigator.mounted) return;
    final auth = await confirmWithBiometrics(
      navigator.context,
      reason: '销毁 Pod 是不可逆的 L4 操作，请长按确认',
      longPress: true,
    );
    if (!auth) return;
    final error = await repo.destroyPod(p.id);
    if (!context.mounted || error != null) return;
    if (repo.coreInfo.isLive) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('销毁请求已提交，请在审批面板确认')));
    } else {
      onBack();
    }
  }
}

/// 销毁确认：必须输入 Pod 名称。控制器由对话框自己持有，随对话框一起释放。
class _DestroyDialog extends StatefulWidget {
  const _DestroyDialog({required this.pod});
  final Pod pod;

  @override
  State<_DestroyDialog> createState() => _DestroyDialogState();
}

class _DestroyDialogState extends State<_DestroyDialog> {
  final _ctl = TextEditingController();

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.pod;
    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              CommandLine('cet pods destroy ${p.id}'),
              const VGap(12),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '销毁 Pod ${p.name} 和其中的 ${fmtGb(p.usedGb)} 数据',
                      style: context.text.titleLarge,
                    ),
                  ),
                  const SizedBox(width: 8),
                  const RiskBadge(Risk.l4, compact: true),
                ],
              ),
              const VGap(6),
              Text(
                '不可恢复。所有租户的授权会被撤销，运行中的任务会被终止，磁盘镜像会被安全擦除。',
                style: context.text.bodyMedium,
              ),
              const VGap(12),
              Text('输入 Pod 名称 ${p.name} 以确认：', style: context.text.bodySmall),
              const VGap(6),
              TextField(
                controller: _ctl,
                autofocus: true,
                onChanged: (_) => setState(() {}),
                style: monoStyle(context, size: 13),
              ),
              const VGap(14),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TermAction('取消', onTap: () => Navigator.pop(context, false)),
                  const SizedBox(width: 8),
                  TermAction(
                    '销毁',
                    tone: ActionTone.danger,
                    onTap: _ctl.text == p.name
                        ? () => Navigator.pop(context, true)
                        : null,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A share capsule deletes itself; say so where the owner is looking.
class _CapsuleCountdown extends StatelessWidget {
  const _CapsuleCountdown({required this.until});
  final DateTime until;

  @override
  Widget build(BuildContext context) {
    final left = until.difference(DateTime.now());
    return KvLine(
      '自动销毁',
      left.isNegative ? '已到期，正在清理' : '${fmtDuration(left)} 后，舱内文件和对方的访问一并删除',
      valueColor: left.inMinutes < 10 ? context.cet.warning : null,
    );
  }
}

class _Storage extends StatelessWidget {
  const _Storage({required this.pod});
  final Pod pod;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return TermPanel(
      title: 'STORAGE',
      zh: '存储',
      trailing: Tag(
        pod.volumeMode == 'image' ? '磁盘映像 · 硬配额' : '目录',
        icon: pod.volumeMode == 'image'
            ? Icons.disc_full_outlined
            : Icons.folder_outlined,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MeterRow(
            label: '磁盘',
            value: pod.usedFraction * 100,
            text: '${fmtShortGb(pod.usedGb)}/${fmtShortGb(pod.quotaGb)}',
            textWidth: 96,
          ),
          const VGap(8),
          KvLine(
            '已用',
            '${(pod.usedFraction * 100).toStringAsFixed(1)}%  ·  ${pod.fileCount} 个文件',
          ),
          KvLine('快照', '${pod.snapshots} 个'),
          if (pod.expiresAt != null) _CapsuleCountdown(until: pod.expiresAt!),
          if (pod.usedFraction >= 0.8)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: StatusChip(
                level: pod.usedFraction >= 0.95
                    ? StatusLevel.serious
                    : StatusLevel.warning,
                label: pod.usedFraction >= 0.95 ? '接近写满，已拒绝新任务' : '空间紧张',
                compact: true,
              ),
            ),
          if (pod.biggest.isNotEmpty) ...[
            const VGap(12),
            Text('最大的文件', style: context.text.bodySmall),
            const VGap(4),
            for (var i = 0; i < pod.biggest.length; i++)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      color: c.series[i % c.series.length],
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        pod.biggest[i].path,
                        style: context.text.bodyLarge,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Text(
                      fmtGb(pod.biggest[i].gb),
                      style: context.text.bodySmall,
                    ),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }
}

class _Resources extends StatelessWidget {
  const _Resources({required this.pod});
  final Pod pod;

  @override
  Widget build(BuildContext context) {
    return TermPanel(
      title: 'RESOURCES',
      zh: '资源',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MeterRow(
            label: 'CPU',
            value: pod.measured && pod.cpuCores > 0
                ? pod.cpuPct / pod.cpuCores
                : 0,
            text: pod.measured
                ? '${pod.cpuPct.round()}%/${pod.cpuCores * 100}%'
                : '未测量',
            textWidth: 92,
          ),
          const VGap(6),
          MeterRow(
            label: 'MEM',
            value: pod.measured && pod.memQuotaGb > 0
                ? pod.memGb / pod.memQuotaGb * 100
                : 0,
            text: pod.measured
                ? '${fmtShortGb(pod.memGb)}/${fmtShortGb(pod.memQuotaGb)}'
                : '未测量',
            textWidth: 92,
          ),
          if (pod.hasGpu) ...[
            const VGap(6),
            MeterRow(
              label: '显存',
              value: pod.gpuMemGb / pod.gpuMemQuotaGb! * 100,
              text:
                  '${fmtShortGb(pod.gpuMemGb)}/${fmtShortGb(pod.gpuMemQuotaGb!)}',
              textWidth: 92,
            ),
          ],
          const VGap(10),
          KvLine('网络策略', pod.net.label),
          if (context.repo.coreInfo.isLive)
            const KvLine('资源限制', 'API 配额 / WASM Fuel 与线性内存上限')
          else
            const KvLine('礼让策略', '空闲且接电时满额'),
          if (pod.template != null) KvLine('模板', pod.template!),
        ],
      ),
    );
  }
}

class _Security extends StatelessWidget {
  const _Security({required this.pod});
  final Pod pod;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final node = context.repo.nodeById(pod.nodeId);
    final mech = context.repo.coreInfo.isLive
        ? (pod.tier == IsolationTier.t1
              ? 'wasmi · 无宿主导入 · Fuel 限制'
              : 'cap-std · 专用目录 · API 软配额')
        : switch (node?.os) {
            OsKind.linux => 'Landlock ABI 7 · seccomp · cgroups v2',
            OsKind.windows => '受限令牌 · Job Object · WFP',
            OsKind.macos => 'Seatbelt · rlimit',
            _ => '—',
          };
    return TermPanel(
      title: 'SECURITY',
      zh: '安全',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          KvLine('隔离', '${pod.tier.code} ${pod.tier.label}'),
          KvLine('机制', mech),
          KvLine('出网', pod.net.label),
          const VGap(8),
          if (pod.degraded.isEmpty)
            const Align(
              alignment: Alignment.centerLeft,
              child: StatusChip(
                level: StatusLevel.good,
                label: '无降级项',
                compact: true,
              ),
            )
          else
            for (final d in pod.degraded)
              StatusChip(level: StatusLevel.warning, label: d, compact: true),
          const VGap(8),
          Text(
            '隔离不足时不会静默降级，而是在这里明确列出。',
            style: context.text.bodySmall?.copyWith(color: c.textMuted),
          ),
        ],
      ),
    );
  }
}

class _Snapshots extends StatelessWidget {
  const _Snapshots({required this.pod});
  final Pod pod;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final shown = pod.snapshots.clamp(0, 5);
    return TermPanel(
      title: 'SNAPSHOTS',
      zh: '快照',
      count: pod.snapshots,
      child: pod.snapshots == 0
          ? Row(
              children: [
                Icon(Icons.photo_library_outlined, color: c.textMuted),
                const SizedBox(width: 10),
                Text('还没有快照。', style: context.text.bodyMedium),
              ],
            )
          : Column(
              children: [
                for (var i = 0; i < shown; i++)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Row(
                      children: [
                        Text(
                          '#${pod.snapshots - i}',
                          style: context.text.bodyLarge?.copyWith(
                            color: c.brand,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            i == 0 ? '刚刚' : '${i * 6} 小时前',
                            style: context.text.bodyLarge,
                          ),
                        ),
                        Text(
                          i == 0 ? '自动 · 任务开始前' : '手动',
                          style: context.text.bodySmall,
                        ),
                        const SizedBox(width: 8),
                        TermAction(
                          '恢复',
                          dense: true,
                          tone: ActionTone.danger,
                          onTap: () => ScaffoldMessenger.of(context)
                              .showSnackBar(
                                const SnackBar(content: Text('回滚属于 L2 操作（演示）')),
                              ),
                        ),
                      ],
                    ),
                  ),
                if (pod.snapshots > shown)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      '… 另有 ${pod.snapshots - shown} 个更早的快照',
                      style: context.text.bodySmall,
                    ),
                  ),
              ],
            ),
    );
  }
}
