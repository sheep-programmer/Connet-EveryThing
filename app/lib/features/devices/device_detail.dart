import 'package:flutter/material.dart';

import '../../shell/nav.dart';
import '../../app/app_state.dart';
import '../../core/app_operations.dart';
import '../../core/cet_core.dart';
import '../../core/cluster_operations.dart';
import '../../core/core_repository.dart';
import '../../core/live_operations.dart';
import '../../data/cluster_models.dart';
import '../../data/mesh_repository.dart';
import '../../data/models.dart';
import '../../design/format.dart';
import '../../design/tokens.dart';
import '../../design/widgets/device_visuals.dart';
import '../../design/widgets/layout.dart';
import '../../design/widgets/link_line.dart';
import '../../design/widgets/status.dart';
import '../../design/widgets/term.dart';
import '../compute/tables.dart';
import 'device_apps.dart';
import '../compute/share_file.dart' show desktopHost;
import 'health_link_dialog.dart';
import '../pairing/pairings_panel.dart';
import '../session/remote_session_page.dart';

/// 设备详情：头部信息 + 指标 + 连接路径 + 这台设备上的 Pod + 硬件信息。
class DeviceDetailView extends StatelessWidget {
  const DeviceDetailView({super.key, required this.node});
  final MeshNode node;

  @override
  Widget build(BuildContext context) {
    final repo = context.repo;
    // 集群基准与应用列表都需要 owner 才能查；只读、租户与观察者看不到这些块，
    // 也就不会向核心发出无权查询。离线设备没有可用的拓扑与应用读数。
    final ownerOnline =
        node.online &&
        (repo is! CoreRepository || repo.accessFor(node.id).owner);
    final apps = repo.appOperations;
    final inventory = <Widget>[
      if (ownerOnline && apps != null) ...[
        DeviceAppsPanel(
          nodeId: node.id,
          operations: apps,
          demo: !repo.coreInfo.isRust,
        ),
        const VGap(18),
      ],
      if (repo.live case final operations?) ...[
        PairingsPanel(
          nodeId: node.id,
          online: node.online,
          operations: operations,
        ),
        const VGap(18),
      ],
    ];
    final info = <Widget>[
      if (ownerOnline) ...[
        _ClusterPanel(node: node, repo: repo),
        const VGap(18),
      ],
      if (node.pods.isNotEmpty) ...[
        TermPanel(
          title: 'PODS ON ${node.id.toUpperCase()}',
          zh: '此设备上的 Pod',
          leadingIcon: Icons.view_in_ar_outlined,
          count: node.pods.length,
          flush: true,
          child: PodsTable(repo: repo, pods: node.pods, compact: true),
        ),
        const VGap(18),
      ],
      _HardwarePanel(node: node),
    ];
    Widget stack(List<Widget> blocks) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: blocks,
    );
    return LayoutBuilder(
      builder: (context, box) {
        final header = _Header(node: node);
        final status = node.online
            ? _MetricsPanel(node: node)
            : _OfflinePanel(node: node);
        if (box.maxWidth < 1030) {
          return stack([
            header,
            const VGap(18),
            ...inventory,
            if (node.online)
              ResponsiveSplit(
                breakpoint: 760,
                primaryFlex: 1,
                secondaryFlex: 1,
                primary: status,
                secondary: _PathPanel(node: node),
              )
            else
              status,
            const VGap(18),
            ...info,
          ]);
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              flex: 5,
              child: stack([
                header,
                const VGap(18),
                status,
                if (node.online) ...[const VGap(18), _PathPanel(node: node)],
              ]),
            ),
            const SizedBox(width: 20),
            Expanded(flex: 6, child: stack([...inventory, ...info])),
          ],
        );
      },
    );
  }
}

class DeviceActions extends StatelessWidget {
  const DeviceActions({super.key, required this.node, this.compact = false});
  final MeshNode node;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final repo = context.repo;
    final live = repo.live;
    final capabilities = repo.capabilitiesFor(node.id);
    final canView =
        node.online &&
        !node.isSelf &&
        (live == null ||
            (live.accessFor(node.id).allows('screen') &&
                capabilities.screenCapture));
    final canTerminal = node.online && repo.canUseTerminal(node.id);
    final canControlNow =
        node.canBeControlled &&
        (live == null ||
            (live.accessFor(node.id).allows('input') &&
                capabilities.inputInjection));
    final canMonitor =
        desktopHost &&
        live != null &&
        node.isSelf &&
        node.online &&
        live.accessFor(node.id).owner &&
        repo.sharingEnabled;
    if (!canView && !canTerminal && !canMonitor) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!compact) const SizedBox(height: 12),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            if (canMonitor)
              TermAction(
                '临时监控',
                key: const ValueKey('health-link'),
                icon: Icons.monitor_heart_outlined,
                onTap: () => showDialog<void>(
                  context: context,
                  builder: (_) => HealthLinkDialog(repo: repo, nodeId: node.id),
                ),
              ),
            if (canView)
              TermAction(
                canControlNow ? '远程桌面' : '查看屏幕',
                hint: 'r',
                icon: Icons.desktop_windows_outlined,
                tone: ActionTone.primary,
                onTap: () => Navigator.of(context, rootNavigator: true).push(
                  MaterialPageRoute<void>(
                    fullscreenDialog: true,
                    builder: (_) => RemoteSessionPage(
                      nodeId: node.id,
                      mode: canControlNow
                          ? SessionMode.control
                          : SessionMode.view,
                    ),
                  ),
                ),
              ),
            if (canTerminal)
              TermAction(
                '打开终端',
                hint: 't',
                icon: Icons.terminal_rounded,
                tone: canView ? ActionTone.normal : ActionTone.primary,
                onTap: () => context.nav.go(Dest.terminal, nodeId: node.id),
              ),
            if (!compact && !node.isSelf && live == null)
              TermAction(
                '通知',
                icon: Icons.notifications_outlined,
                onTap: () => ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('已向 ${node.name} 发送通知（演示）')),
                ),
              ),
          ],
        ),
        if (!compact && canView && !canControlNow)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(
              !node.canBeControlled
                  ? '这台设备只能查看屏幕，不能被远程控制。'
                  : '当前只能查看屏幕。请在被控设备上检查输入控制权限。',
              style: context.text.bodySmall?.copyWith(
                color: context.cet.warning,
              ),
            ),
          ),
      ],
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.node});
  final MeshNode node;

  @override
  Widget build(BuildContext context) {
    return TermPanel(
      title: 'NODE',
      zh: '设备',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              DevicePortrait(node: node, size: 52),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(node.name, style: context.text.headlineMedium),
                        if (node.isSelf) const Tag('本机'),
                        StatusChip(
                          level: node.online
                              ? StatusLevel.good
                              : StatusLevel.neutral,
                          label: node.online ? '在线' : '离线',
                          compact: true,
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '${osText(node.os, node.osVersion)} · ${node.hardware}',
                      style: context.text.bodyMedium,
                    ),
                    const SizedBox(height: 6),
                    if (node.online && !node.isSelf) PathBadge(path: node.path),
                  ],
                ),
              ),
            ],
          ),
          DeviceActions(node: node),
        ],
      ),
    );
  }
}

class _MetricsPanel extends StatelessWidget {
  const _MetricsPanel({required this.node});
  final MeshNode node;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return TermPanel(
      title: 'METRICS',
      zh: '实时指标',
      trailing: Text('1Hz · 60s', style: context.text.bodySmall),
      child: Column(
        children: [
          MetricBlock(
            label: 'CPU',
            value: fmtPct(node.cpu),
            caption: node.cpuModel,
            source: node.cpuHistory,
            color: c.series[0],
            percent: node.cpu,
          ),
          const VGap(12),
          MetricBlock(
            label: '内存',
            value: fmtPct(node.mem),
            caption: node.memTotalGb != null
                ? '共 ${fmtGb(node.memTotalGb!)}'
                : null,
            source: node.memHistory,
            color: c.series[1],
            percent: node.mem,
          ),
          if (node.hasGpu) ...[
            const VGap(12),
            MetricBlock(
              label: 'GPU',
              value: fmtPct(node.gpu!),
              caption:
                  '显存 ${fmtGb(node.gpuMemUsedGb ?? 0)} / ${fmtGb(node.gpuMemTotalGb ?? 0)}'
                  '${node.tempC != null ? ' · ${node.tempC!.round()}°C' : ''}',
              source: node.gpuHistory,
              color: c.series[2],
              percent: node.gpu,
            ),
          ],
          const VGap(12),
          MetricBlock(
            label: '网络',
            value: fmtMbps(node.netDownMbps + node.netUpMbps),
            caption:
                '↓ ${node.netDownMbps.toStringAsFixed(1)}  ↑ ${node.netUpMbps.toStringAsFixed(1)} Mbps',
            source: node.netHistory,
            color: c.series[6],
            max: 60,
          ),
        ],
      ),
    );
  }
}

class _PathPanel extends StatelessWidget {
  const _PathPanel({required this.node});
  final MeshNode node;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final p = node.path;
    final live = _liveConnection(context.repo, node.id);
    return TermPanel(
      title: 'LINK',
      zh: '连接路径',
      trailing: switch (p.kind) {
        final k when k.isDirect => const StatusChip(
          level: StatusLevel.good,
          label: '最佳路径',
          compact: true,
          bare: true,
        ),
        final k when k.isRelayed => const StatusChip(
          level: StatusLevel.warning,
          label: '经中继',
          compact: true,
          bare: true,
        ),
        final k when k == PathKind.offline => const StatusChip(
          level: StatusLevel.neutral,
          label: '离线',
          compact: true,
          bare: true,
        ),
        _ => const StatusChip(
          level: StatusLevel.neutral,
          label: '未测量',
          compact: true,
          bare: true,
        ),
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PathBadge(path: p),
          if (live != null) ...[
            const VGap(10),
            _ConnectionTelemetry(connection: live),
          ],
          const VGap(8),
          // 没有对端链路时不要显示 0 ms / 0.0%：那是未测量，不是真实读数。
          KvLine('延迟', p.rttMs != null ? '${p.rttMs} ms' : '未测量'),
          KvLine(
            '丢包',
            p.kind == PathKind.pending
                ? '未测量'
                : '${p.lossPct.toStringAsFixed(1)}%',
          ),
          if (p.bandwidthMbps != null) KvLine('带宽', fmtMbps(p.bandwidthMbps!)),
          if (p.kind != PathKind.pending)
            KvLine('NAT', '${p.natSelf}  ↔  ${p.natPeer}'),
          if (p.kind != PathKind.pending)
            KvLine('近 1 小时切换', '${p.switchesLastHour} 次', keyWidth: 118),
          if (p.standby.isNotEmpty) ...[
            const VGap(8),
            Text('备用路径', style: context.text.bodySmall),
            const VGap(4),
            for (final s in p.standby)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: PathBadge(
                  path: PathInfo(kind: s.kind, rttMs: s.rttMs, via: s.via),
                ),
              ),
          ],
          if (p.whyNotDirect != null) ...[
            const VGap(12),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                border: Border(left: BorderSide(color: c.warning, width: 2)),
                color: c.warning.withValues(alpha: 0.06),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '▲ 为什么没有直连？',
                    style: context.text.titleSmall?.copyWith(color: c.warning),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    p.whyNotDirect!,
                    style: context.text.bodyMedium?.copyWith(
                      color: c.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 6),
                  TermAction(
                    '运行网络诊断',
                    onTap: () => ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('正在运行网络诊断…（演示）')),
                    ),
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

CoreConnection? _liveConnection(MeshRepository repo, String nodeId) {
  final connections = repo.live?.connections;
  if (connections == null) return null;
  for (final connection in connections) {
    if (connection.nodeId == nodeId) return connection;
  }
  return null;
}

/// Device detail only gets a fast, truthful channel snapshot. The overview
/// panel owns the live retry countdown; this strip explains the same state in
/// the context of one device without inventing link RTT or NAT data.
class _ConnectionTelemetry extends StatelessWidget {
  const _ConnectionTelemetry({required this.connection});

  final CoreConnection connection;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final online = connection.online;
    final tone = online ? c.good : c.critical;
    final latency = connection.latency;
    final retry = connection.nextRetry;
    return Container(
      padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
      decoration: BoxDecoration(
        color: c.surfaceSunken.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(context.metrics.radiusSm),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              StatusDot(color: tone, size: 7),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  online
                      ? '客户端通道在线 · ${_transportLabel(connection.transport)}'
                      : '客户端通道离线 · ${_transportLabel(connection.transport)}',
                  style: context.text.bodySmall?.copyWith(
                    color: c.textPrimary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          if (latency != null || !online) ...[
            const SizedBox(height: 7),
            Wrap(
              spacing: 6,
              runSpacing: 5,
              children: [
                if (latency != null)
                  Tag(
                    '${online ? '快照' : '上次快照'} ${_ms(latency)}',
                    color: _latencyTone(context, latency),
                  ),
                if (!online && connection.failures > 0)
                  Tag('失败 ${connection.failures} 次', color: c.warning),
                if (!online && retry != null)
                  Tag(
                    retry == Duration.zero ? '即将重试' : '${_seconds(retry)}s 后重试',
                    color: retry == Duration.zero ? c.warning : c.textSecondary,
                  ),
              ],
            ),
          ],
          if (connection.error != null) ...[
            const SizedBox(height: 6),
            Text(
              connection.error!,
              style: context.text.bodySmall?.copyWith(color: c.critical),
            ),
          ],
        ],
      ),
    );
  }
}

String _transportLabel(String transport) => switch (transport) {
  'quic' => '加密 QUIC',
  'local' => '本机核心',
  'daemon' => '本机 daemon',
  _ => transport,
};

String _ms(Duration value) =>
    value.inMilliseconds < 1 ? '<1 ms' : '${value.inMilliseconds} ms';

int _seconds(Duration value) =>
    (value.inMilliseconds / Duration.millisecondsPerSecond).ceil();

Color _latencyTone(BuildContext context, Duration value) {
  final c = context.cet;
  if (value <= const Duration(milliseconds: 80)) return c.good;
  if (value <= const Duration(milliseconds: 200)) return c.warning;
  return c.critical;
}

class _OfflinePanel extends StatelessWidget {
  const _OfflinePanel({required this.node});
  final MeshNode node;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return TermPanel(
      title: 'OFFLINE',
      zh: '离线',
      accent: c.borderStrong,
      child: Row(
        children: [
          Expanded(
            child: Text(
              '这台设备已离线 ${node.lastSeen != null ? fmtAgoDuration(node.lastSeen!) : ''}。'
              '如果同一局域网内有另一台设备在线，可以尝试网络唤醒。',
              style: context.text.bodyLarge,
            ),
          ),
          TermAction(
            '网络唤醒',
            tone: ActionTone.primary,
            onTap: () => ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('已通过局域网内的 笔记本 air 向 ${node.name} 发送唤醒包')),
            ),
          ),
        ],
      ),
    );
  }
}

class _HardwarePanel extends StatelessWidget {
  const _HardwarePanel({required this.node});
  final MeshNode node;

  @override
  Widget build(BuildContext context) {
    final nodeId = node.id;
    return TermPanel(
      title: 'HARDWARE',
      zh: '硬件信息',
      child: Column(
        children: [
          KvLine('系统', osText(node.os, node.osVersion)),
          if (node.cpuModel != null) KvLine('处理器', node.cpuModel!),
          if (node.memTotalGb != null) KvLine('内存', fmtGb(node.memTotalGb!)),
          KvLine('硬件', node.hardware),
          if (node.battery != null)
            KvLine(
              '电量',
              '${(node.battery! * 100).round()}%${node.charging == true ? ' · 充电中' : ''}',
            ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Row(
              children: [
                SizedBox(
                  width: 92,
                  child: Text(
                    '节点 ID',
                    style: context.text.bodySmall?.copyWith(
                      color: context.cet.textMuted,
                    ),
                  ),
                ),
                Expanded(
                  child: CopyText(
                    nodeId,
                    display: ellipsizeMiddle(nodeId, head: 10, tail: 8),
                    style: context.text.bodyLarge,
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

/// 集群入口与该设备的基准测试结果；读数来自核心的设备画像与链路探测，
/// 没测到的读取速度显示「未测量」，不退化成编造数字。
class _ClusterPanel extends StatefulWidget {
  const _ClusterPanel({required this.node, required this.repo});
  final MeshNode node;
  final MeshRepository repo;

  @override
  State<_ClusterPanel> createState() => _ClusterPanelState();
}

class _ClusterPanelState extends State<_ClusterPanel> {
  bool _started = false;
  bool _loading = true;
  String? _error;
  bool _unsupported = false;
  List<ClusterDevice> _devices = const [];
  String? _unavailable;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    _load();
  }

  Future<void> _load() async {
    try {
      final devices = await widget.repo.cluster.devices();
      if (!mounted) return;
      setState(() {
        _devices = devices.devices
            .where((device) => device.host == widget.node.id)
            .toList();
        _unavailable = devices.unavailable
            .where((entry) => entry.host == widget.node.id)
            .map((entry) => entry.reason)
            .firstOrNull;
        _loading = false;
      });
    } on ClusterError catch (error) {
      if (!mounted) return;
      setState(() {
        // 演示核心用 unsupported 回答 cluster_devices；这是后端诊断，不是
        // 读取失败，不该拿红字摆出来。整块说明「不支持」即可。
        _unsupported = error.unsupported;
        _error = _unsupported ? null : error.message;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = '读取集群基准失败：$error';
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return TermPanel(
      title: 'CLUSTER',
      zh: '集群',
      trailing: _unsupported
          ? null
          : TermAction(
              '加入集群',
              tone: ActionTone.primary,
              onTap: () => context.nav.push(
                '/shares/cluster?device=${Uri.encodeQueryComponent(widget.node.id)}',
              ),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_loading)
            Text('正在读取基准…', style: context.text.bodySmall)
          else if (_unsupported)
            // 后端没有集群接口时，「加入集群」点进去也是同一句「不支持」，
            // 所以入口一并收掉，只留一句说明。
            Text('当前核心不支持集群，无法借出这台设备的算力。', style: context.text.bodySmall)
          else if (_error != null)
            Text(
              _error!,
              style: context.text.bodySmall?.copyWith(color: c.critical),
            )
          else if (_unavailable != null)
            Text('这台设备当前不能加入集群：$_unavailable', style: context.text.bodySmall)
          else if (_devices.isEmpty)
            Text('核心没有为这台设备报告可借出的算力，基准未测量。', style: context.text.bodySmall)
          else
            for (final device in _devices)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Wrap(
                  spacing: 12,
                  runSpacing: 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          device.kind == 'gpu'
                              ? Icons.memory_rounded
                              : Icons.developer_board_rounded,
                          size: 16,
                          color: c.textMuted,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          device.kind == 'gpu' ? 'GPU' : 'CPU',
                          style: context.text.bodyMedium,
                        ),
                      ],
                    ),
                    Text(
                      '可借出 ${(device.budgetBytes / 1e9).toStringAsFixed(0)} GB',
                      style: context.text.bodySmall,
                    ),
                    Text(
                      device.readGbps == null
                          ? '读取速度 未测量'
                          : '读取速度 ${device.readGbps!.toStringAsFixed(1)} Gbps',
                      style: context.text.bodySmall,
                    ),
                  ],
                ),
              ),
        ],
      ),
    );
  }
}
