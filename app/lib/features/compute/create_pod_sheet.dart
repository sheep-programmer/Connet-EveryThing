import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../core/live_operations.dart';
import '../../data/location_check.dart';
import '../../data/models.dart';
import '../../design/format.dart';
import '../../design/theme.dart';
import '../../design/tokens.dart';
import '../../design/widgets/approval_card.dart';
import '../../design/widgets/risk_badge.dart';
import '../../design/widgets/section.dart';
import '../../design/widgets/status.dart';
import '../../design/widgets/term.dart';
import '../../design/widgets/segmented.dart';
import '../pairing/add_device_dialog.dart';
import 'capsule_dialog.dart';

/// 新建入口（Android FAB）
Future<void> showQuickCreateSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(Icons.hexagon_rounded),
            title: const Text('创建 Pod'),
            subtitle: const Text('划出一块空间和算力'),
            onTap: () {
              Navigator.pop(ctx);
              showCreatePodSheet(context);
            },
          ),
          ListTile(
            leading: const Icon(Icons.devices_other_rounded),
            title: const Text('添加设备'),
            subtitle: Text(
              context.repo.coreInfo.isLive ? '查看公钥配对说明' : '扫码或输入短码',
            ),
            onTap: () {
              Navigator.pop(ctx);
              showAddDeviceDialog(context);
            },
          ),
          if (!context.repo.coreInfo.isLive)
            ListTile(
              leading: const Icon(Icons.qr_code_2_rounded),
              title: const Text('一次性分享舱'),
              subtitle: const Text('给朋友 2 小时、断网的临时 Pod'),
              onTap: () {
                Navigator.pop(ctx);
                showCreatePodSheet(context, ephemeral: true);
              },
            )
          else if (context.repo.live != null)
            ListTile(
              leading: const Icon(Icons.timer_rounded),
              title: const Text('分享舱'),
              subtitle: const Text('给朋友的设备一个会自毁的临时空间'),
              onTap: () {
                Navigator.pop(ctx);
                showCapsuleDialog(context);
              },
            ),
        ],
      ),
    ),
  );
}

Future<void> showCreatePodSheet(
  BuildContext context, {
  bool ephemeral = false,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    constraints: const BoxConstraints(maxWidth: 600),
    builder: (_) => _CreatePod(ephemeral: ephemeral, outer: context),
  );
}

class _CreatePod extends StatefulWidget {
  const _CreatePod({required this.ephemeral, required this.outer});
  final bool ephemeral;
  final BuildContext outer;

  @override
  State<_CreatePod> createState() => _CreatePodState();
}

class _CreatePodState extends State<_CreatePod> {
  late final TextEditingController _name = TextEditingController(
    text: widget.ephemeral ? 'friend-tmp' : 'sandbox',
  );
  late final TextEditingController _path = TextEditingController(
    text: '~/CET-Pods',
  );
  String? _nodeId;
  double _quota = 100;
  IsolationTier _tier = IsolationTier.t2;
  NetPolicy _net = NetPolicy.none;
  String? _submitError;
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    if (widget.ephemeral) {
      _tier = IsolationTier.t3;
      _quota = 50;
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _path.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final repo = context.repo;
    final navigator = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(widget.outer);
    final ok = await confirmWithBiometrics(
      context,
      reason: '创建 Pod 属于 L3 操作，需要你确认',
    );
    if (!ok || !mounted) return;
    setState(() {
      _submitting = true;
      _submitError = null;
    });
    final name = _name.text.trim();
    // 核心（Rust）会再做一次权威校验：位置、隔离级别、重名、配额……
    final err = await repo.createPod(
      nodeId: _nodeId!,
      name: name,
      location: repo.coreInfo.isLive ? 'managed' : _path.text.trim(),
      tier: _tier,
      quotaGb: _quota,
      net: _net,
    );
    if (!mounted) return;
    if (err != null) {
      setState(() {
        _submitting = false;
        _submitError = err;
      });
      return;
    }
    navigator.pop();
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          repo.coreInfo.isLive ? '已提交创建请求，请在审批中心确认' : '已创建 Pod $name',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final repo = context.repo;
    // 哪些设备能当宿主、支持哪些隔离级别，都由核心按平台报告，这里不写死平台判断
    final nodes = repo.nodes
        .where(
          (n) => n.online && repo.manages(n.id) && n.isolationTiers.isNotEmpty,
        )
        .toList();
    if (nodes.isEmpty) {
      return Container(
        margin: const EdgeInsets.all(8),
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: c.surfaceSunken,
          borderRadius: BorderRadius.circular(context.metrics.radiusMd),
          border: Border.all(color: c.borderSubtle),
        ),
        child: Row(
          children: [
            Icon(Icons.dns_rounded, color: c.textMuted, size: 24),
            const SizedBox(width: 12),
            const Expanded(child: Text('没有可管理的在线宿主。创建 Pod 需要本机 owner 权限。')),
          ],
        ),
      );
    }
    _nodeId ??= (nodes.where((n) => n.isSelf).firstOrNull ?? nodes.first).id;
    final node = nodes.firstWhere(
      (n) => n.id == _nodeId,
      orElse: () => nodes.first,
    );
    if (!node.isolationTiers.contains(_tier)) {
      _tier = node.isolationTiers.reversed.first;
    }
    final check = checkPodLocation(_path.text);
    final live = repo.coreInfo.isLive;
    final canCreate = (live || check.ok) && _name.text.trim().isNotEmpty;

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(24, 22, 24, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: context.cet.brandSoft,
                          borderRadius: BorderRadius.circular(13),
                        ),
                        child: Icon(
                          widget.ephemeral
                              ? Icons.timelapse_rounded
                              : Icons.view_in_ar_rounded,
                          color: context.cet.brand,
                          size: 22,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          widget.ephemeral ? '新建一次性分享舱' : '创建 Pod',
                          style: context.text.headlineMedium,
                        ),
                      ),
                      const RiskBadge(Risk.l3, compact: true),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text(
                    live
                        ? '在本机受管目录中新建独立空间。T1 支持无网络的 WASM 计算，文件配额由 API 执行。'
                        : 'CET 会在指定位置新建专用文件夹或磁盘映像，其他文件不会共享。',
                    style: context.text.bodyMedium,
                  ),
                  const SizedBox(height: 20),
                  const Overline('宿主设备'),
                  DropdownButtonFormField<String>(
                    initialValue: _nodeId,
                    // 360 宽的手机上「笔记本 air · macOS」这种组合放不进一行，
                    // 不让它自己收窄就会溢出 17px。省略总比撑破抽屉好。
                    isExpanded: true,
                    items: [
                      for (final n in nodes)
                        DropdownMenuItem(
                          value: n.id,
                          child: Text(
                            '${n.name} · ${osLabel(n.os)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (v) => setState(() {
                      _nodeId = v;
                      _submitError = null;
                    }),
                  ),
                  const SizedBox(height: 16),
                  const Overline('名称'),
                  TextField(
                    controller: _name,
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(
                      prefixIcon: Icon(Icons.view_in_ar_outlined, size: 18),
                      hintText: '例如 ml',
                    ),
                  ),
                  const SizedBox(height: 16),
                  const Overline('放在哪里（父位置）'),
                  if (live)
                    const Tag('本机受管目录 · managed', icon: Icons.folder_outlined)
                  else
                    TextField(
                      controller: _path,
                      onChanged: (_) => setState(() {}),
                      style: monoStyle(context, size: 13),
                      decoration: const InputDecoration(
                        hintText: '/Volumes/Data 或 D:\\',
                      ),
                    ),
                  const SizedBox(height: 8),
                  if (!live)
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final s in const [
                          '~/CET-Pods',
                          '/Volumes/Data',
                          '~',
                          '/etc',
                          '~/.ssh',
                          '~/Library/Mobile Documents',
                        ])
                          TermChip(
                            s,
                            selected: _path.text == s,
                            onTap: () => setState(() => _path.text = s),
                          ),
                      ],
                    ),
                  const SizedBox(height: 10),
                  if (!live) _CheckList(check: check),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(
                        child: Overline(live ? '空间配额（API 限额）' : '空间配额（硬上限）'),
                      ),
                      Text(
                        '${_quota.round()} GB',
                        style: context.text.titleMedium,
                      ),
                    ],
                  ),
                  Slider(
                    value: _quota,
                    min: 10,
                    max: 500,
                    divisions: 49,
                    onChanged: (v) => setState(() => _quota = v),
                  ),
                  const SizedBox(height: 8),
                  const Overline('隔离级别'),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: CetSegmented<IsolationTier>(
                      options: [
                        for (final t in IsolationTier.values)
                          SegOption(
                            t,
                            '${t.code} ${t.label}',
                            // 四个级别连全名写在手机上比抽屉还宽（溢出 185px）；
                            // 缩成短名，码位和完整解释都在下面那行提示里。
                            shortLabel: _tierShort(t),
                            enabled: node.isolationTiers.contains(t),
                            disabledHint: '${node.name} 不支持 ${t.code}',
                          ),
                      ],
                      selected: _tier,
                      onChanged: (t) => setState(() => _tier = t),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(_tierHint(_tier), style: context.text.bodySmall),
                  const SizedBox(height: 16),
                  const Overline('网络'),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final n
                          in (live ? [NetPolicy.none] : NetPolicy.values))
                        TermChip(
                          n.label,
                          selected: _net == n,
                          onTap: () => setState(() => _net = n),
                        ),
                    ],
                  ),
                  if (_net == NetPolicy.full)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        '完全出网是 L2 风险；仍会经代理统计流量，并始终禁止访问局域网网段。',
                        style: context.text.bodySmall?.copyWith(
                          color: c.warning,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (_submitError != null)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(24, 10, 24, 10),
              color: c.critical.withValues(alpha: 0.10),
              child: Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: '✕ ',
                      style: context.text.bodyLarge?.copyWith(
                        color: c.critical,
                      ),
                    ),
                    TextSpan(
                      text: _submitError!,
                      style: context.text.bodyLarge,
                    ),
                  ],
                ),
              ),
            ),
          Container(
            padding: const EdgeInsets.fromLTRB(24, 12, 24, 16),
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: c.borderSubtle)),
            ),
            child: Row(
              children: [
                const Spacer(),
                TermAction('取消', onTap: () => Navigator.of(context).pop()),
                const SizedBox(width: 8),
                TermAction(
                  '创建 Pod',
                  hint: '↵',
                  tone: ActionTone.primary,
                  busy: _submitting,
                  onTap: canCreate ? _submit : null,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 分段控件在窄屏上用的两字标签。
  String _tierShort(IsolationTier t) => switch (t) {
    IsolationTier.t0 => '存储',
    IsolationTier.t1 => 'WASM',
    IsolationTier.t2 => '进程',
    IsolationTier.t3 => '微虚机',
  };

  String _tierHint(IsolationTier t) => switch (t) {
    IsolationTier.t0 => 'T0 存储舱：只能读写文件，不能执行任何代码。适合备份与文件共享。',
    IsolationTier.t1 => 'T1 WASM 舱：语言级沙箱，全平台通用，启动只需毫秒。',
    IsolationTier.t2 => 'T2 原生进程舱：系统沙箱原语组合，可使用 GPU。适合自己的设备。',
    IsolationTier.t3 => 'T3 微虚拟机舱：硬件虚拟化边界，隔离最强；暂不支持 GPU。适合陌生人和 AI 代理。',
  };
}

class _CheckList extends StatelessWidget {
  const _CheckList({required this.check});
  final LocationCheck check;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.surfaceSunken,
        borderRadius: BorderRadius.circular(context.metrics.radiusSm),
        border: Border.all(
          color: check.ok ? c.borderSubtle : c.critical.withValues(alpha: 0.5),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final i in check.items)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    i.ok ? Icons.check_circle_rounded : Icons.cancel_rounded,
                    size: 16,
                    color: i.ok ? c.good : c.critical,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          i.label,
                          style: context.text.bodyMedium?.copyWith(
                            color: i.ok ? c.textSecondary : c.textPrimary,
                            fontWeight: i.ok
                                ? FontWeight.w400
                                : FontWeight.w600,
                          ),
                        ),
                        if (i.hint != null)
                          Text(i.hint!, style: context.text.bodySmall),
                      ],
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
