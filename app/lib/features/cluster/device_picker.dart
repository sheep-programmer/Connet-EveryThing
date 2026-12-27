import 'package:flutter/material.dart';

import '../../data/cluster_models.dart';
import '../../data/models.dart';
import '../../design/tokens.dart';
import '../../design/widgets/cet_card.dart';
import '../../design/widgets/device_visuals.dart';
import '../../design/widgets/status.dart';
import '../../design/widgets/layout.dart';
import '../../design/widgets/section.dart';
import '../../design/widgets/term.dart';

String _fmtBudget(int bytes) {
  if (bytes <= 0) return '0 GB';
  return '${(bytes / (1000 * 1000 * 1000)).toStringAsFixed(1)} GB';
}

String _kindLabel(String kind) => switch (kind) {
  'cpu' => 'CPU',
  'gpu' => 'GPU',
  _ => kind,
};

String _trustLabel(String trust) => switch (trust) {
  'own' => '本机',
  'paired' => '已配对',
  'trusted' => '已信任',
  _ => trust,
};

/// 设备选择：手动选中的集合由页面持有；「自动推荐」清空手动集合。
/// 离线主机不会从列表消失，而是保留并写明原因。
class DevicePicker extends StatelessWidget {
  const DevicePicker({
    super.key,
    required this.devices,
    required this.nodes,
    required this.selected,
    required this.auto,
    required this.onToggle,
    required this.onAutoRecommend,
  });

  final ClusterDevices devices;
  final List<MeshNode> nodes;
  final Set<String> selected;

  /// true 表示由规划器自动选择，手动集合为空。
  final bool auto;
  final ValueChanged<String> onToggle;
  final VoidCallback onAutoRecommend;

  MeshNode? _node(String id) {
    for (final node in nodes) {
      if (node.id == id) return node;
    }
    return null;
  }

  ClusterLink? _bestLink(String host) {
    for (final link in devices.links) {
      if (link.a == host || link.b == host) return link;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        CetCard(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              Icon(Icons.auto_awesome_rounded, size: 18, color: c.brand),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '自动分配算力',
                      style: context.text.titleSmall?.copyWith(
                        color: c.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '按可用资源和链路质量推荐设备，也可从下方手动选择。',
                      style: context.text.bodySmall,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              TermAction(
                '自动推荐',
                dense: true,
                tone: ActionTone.primary,
                onTap: onAutoRecommend,
              ),
            ],
          ),
        ),
        const VGap(12),
        for (final device in devices.devices) ...[
          _DeviceCard(
            device: device,
            node: _node(device.host),
            link: _bestLink(device.host),
            selected: !auto && selected.contains(device.id),
            onTap: () => onToggle(device.id),
          ),
          const SizedBox(height: 8),
        ],
        if (devices.unavailable.isNotEmpty) ...[
          const VGap(4),
          const SectionHeader('不可用主机', subtitle: '仍保留在拓扑里，恢复后会自动重新参与'),
          for (final entry in devices.unavailable) ...[
            CetCard(
              dim: true,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: Row(
                children: [
                  Icon(
                    Icons.portable_wifi_off_rounded,
                    size: 18,
                    color: c.textMuted,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      _node(entry.host)?.name ?? entry.host,
                      style: context.text.bodyMedium,
                    ),
                  ),
                  Text(
                    entry.reason,
                    style: context.text.bodySmall?.copyWith(color: c.textMuted),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
          ],
        ],
      ],
    );
  }
}

class _DeviceCard extends StatelessWidget {
  const _DeviceCard({
    required this.device,
    required this.node,
    required this.link,
    required this.selected,
    required this.onTap,
  });

  final ClusterDevice device;
  final MeshNode? node;
  final ClusterLink? link;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final node = this.node;
    final link = this.link;
    return CetCard(
      key: ValueKey('cluster-device-${device.id}'),
      selected: selected,
      onTap: onTap,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            selected
                ? Icons.check_box_rounded
                : Icons.check_box_outline_blank_rounded,
            size: 18,
            color: selected ? c.brand : c.textMuted,
          ),
          const SizedBox(width: 12),
          if (node != null && context.windowClass.atLeastExpanded) ...[
            DevicePortrait(node: node, size: 42),
            const SizedBox(width: 12),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        node?.name ?? device.host,
                        style: context.text.titleSmall?.copyWith(
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Tag(_kindLabel(device.kind), color: c.brand),
                    const SizedBox(width: 6),
                    Text(
                      _trustLabel(device.trust),
                      style: context.text.labelSmall,
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  [
                    if (node != null) 'CPU ${node.cpu.toStringAsFixed(0)}%',
                    if (node != null && node.memTotalGb != null)
                      '内存 ${node.mem.toStringAsFixed(0)}% / '
                          '${node.memTotalGb!.toStringAsFixed(0)} GB',
                    if (node?.gpuMemTotalGb != null)
                      '显存 ${(node!.gpuMemUsedGb ?? 0).toStringAsFixed(1)} / '
                          '${node.gpuMemTotalGb!.toStringAsFixed(0)} GB',
                    '可借出 ${_fmtBudget(device.budgetBytes)}',
                    if (device.readGbps == null)
                      '读取速度 未测量'
                    else
                      '读取 ${device.readGbps!.toStringAsFixed(0)} Gbps',
                  ].join(' · '),
                  style: context.text.bodySmall,
                ),
                const SizedBox(height: 2),
                Row(
                  children: [
                    Icon(
                      link == null
                          ? Icons.help_outline_rounded
                          : Icons.hub_rounded,
                      size: 13,
                      color: c.textMuted,
                    ),
                    const SizedBox(width: 4),
                    // 手机上这一行只有 294 宽，`直连 · 1 ms · 2.4 Gbps` 加图标
                    // 会超出几个像素，debug 版直接画成黄黑条纹。让它自己收窄
                    // 并省略，链路信息宁可截断也不该把整块撑破。
                    Flexible(
                      child: Text(
                        link == null
                            ? '链路 未测量'
                            : '${link.relayed ? '中继' : '直连'} · '
                                  '${link.rttMs.toStringAsFixed(0)} ms · '
                                  '${link.gbps.toStringAsFixed(1)} Gbps',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.text.bodySmall?.copyWith(
                          color: c.textMuted,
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
  }
}
