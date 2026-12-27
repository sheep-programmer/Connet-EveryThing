import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../design/tokens.dart';
import '../../design/widgets/topology_hero.dart';
import '../../shell/nav.dart';
import '../pairing/add_device_dialog.dart';

/// 全屏网格：把网络拓扑铺满整屏，作为随时可进入的主视图。
///
/// 支持捏合/滚轮缩放与拖动，节点点按后回到上一层并打开对应设备；
/// 数据来自同一个仓库，保持实时。
class MeshTopologyPage extends StatefulWidget {
  const MeshTopologyPage({
    super.key,
    required this.nav,
    this.onlineOnly = false,
    this.selectedId,
  });

  /// 从打开它的页面传入：新路由不在外壳的 NavScope 之下。
  final NavController nav;
  final bool onlineOnly;
  final String? selectedId;

  @override
  State<MeshTopologyPage> createState() => _MeshTopologyPageState();
}

class _MeshTopologyPageState extends State<MeshTopologyPage> {
  final _transform = TransformationController();
  double _scale = 1;

  @override
  void initState() {
    super.initState();
    _transform.addListener(() {
      final s = _transform.value.getMaxScaleOnAxis();
      if ((s - _scale).abs() > 0.02) setState(() => _scale = s);
    });
  }

  @override
  void dispose() {
    _transform.dispose();
    super.dispose();
  }

  void _reset() {
    _transform.value = Matrix4.identity();
    setState(() => _scale = 1);
  }

  void _zoomBy(double factor) {
    final next = (_scale * factor).clamp(0.6, 3.0);
    final size = MediaQuery.sizeOf(context);
    _transform.value = Matrix4.identity()
      ..translateByDouble(size.width / 2, size.height / 2, 0, 1)
      ..scaleByDouble(next, next, 1, 1)
      ..translateByDouble(-size.width / 2, -size.height / 2, 0, 1);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: context.cet.surfaceBase,
      body: SafeArea(
        child: MeshBuilder(
          builder: (context, repo) {
            final online = repo.nodes.where((node) => node.online).toList();
            final nodes = widget.onlineOnly ? online : repo.nodes;
            final nav = widget.nav;
            return Column(
              children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    context.windowClass.isCompact ? 6 : 18,
                    12,
                    24,
                    12,
                  ),
                  child: Row(
                    children: [
                      IconButton(
                        tooltip: '返回',
                        onPressed: () => Navigator.of(context).maybePop(),
                        icon: const Icon(Icons.arrow_back_rounded),
                      ),
                      const SizedBox(width: 2),
                      Expanded(
                        child: Text(
                          widget.onlineOnly ? '网格拓扑 · 仅在线' : '网格拓扑',
                          style: context.text.headlineMedium,
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: context.cet.surfaceRaised,
                          borderRadius: BorderRadius.circular(
                            context.metrics.radiusSm,
                          ),
                          border: Border.all(color: context.cet.borderSubtle),
                        ),
                        child: Text(
                          '${online.length}/${repo.nodes.length} 在线',
                          style: context.text.labelMedium,
                        ),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(10, 4, 10, 12),
                    child: LayoutBuilder(
                      builder: (context, box) => Stack(
                        children: [
                          Positioned.fill(
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(
                                context.metrics.radiusMd,
                              ),
                              child: InteractiveViewer(
                                transformationController: _transform,
                                minScale: 0.6,
                                maxScale: 3,
                                boundaryMargin: const EdgeInsets.all(120),
                                child: SizedBox(
                                  width: box.maxWidth,
                                  height: box.maxHeight,
                                  child: MeshTopologyHero(
                                    nodes: nodes,
                                    height: box.maxHeight,
                                    selectedId:
                                        widget.selectedId ?? nav.selectedNodeId,
                                    onPair:
                                        nodes.isNotEmpty &&
                                            repo.nodes.every(
                                              (node) => node.isSelf,
                                            )
                                        ? () => showAddDeviceDialog(context)
                                        : null,
                                    onSelect: (node) {
                                      Navigator.of(context).maybePop();
                                      nav.selectNode(node.id);
                                    },
                                  ),
                                ),
                              ),
                            ),
                          ),
                          if (nodes.isNotEmpty)
                            Positioned(
                              right: 14,
                              bottom: 14,
                              child: _zoomBar(),
                            ),
                          if (nodes.isEmpty)
                            Positioned.fill(
                              child: repo.nodes.isEmpty
                                  ? const _MeshEmpty()
                                  : const _MeshFilteredEmpty(),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _zoomBar() {
    Widget button(IconData icon, String tip, VoidCallback onTap) => IconButton(
      tooltip: tip,
      onPressed: onTap,
      style: IconButton.styleFrom(
        foregroundColor: context.cet.textPrimary,
        minimumSize: const Size(34, 34),
        padding: EdgeInsets.zero,
      ),
      icon: Icon(icon, size: 18),
    );
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
      decoration: BoxDecoration(
        color: context.cet.surfaceRaised,
        borderRadius: BorderRadius.circular(context.metrics.radiusMd),
        border: Border.all(color: context.cet.borderStrong),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          button(Icons.remove_rounded, '缩小', () => _zoomBy(1 / 1.3)),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Text(
              '${(_scale * 100).round()}%',
              style: context.text.labelMedium,
            ),
          ),
          button(Icons.add_rounded, '放大', () => _zoomBy(1.3)),
          button(Icons.fit_screen_rounded, '适应窗口', _reset),
        ],
      ),
    );
  }
}

class _MeshEmpty extends StatelessWidget {
  const _MeshEmpty();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: _MeshEmptyCard(
        icon: Icons.device_hub_rounded,
        title: '暂无设备',
        subtitle: '添加或配对设备后会在这里显示',
      ),
    );
  }
}

class _MeshFilteredEmpty extends StatelessWidget {
  const _MeshFilteredEmpty();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: _MeshEmptyCard(
        icon: Icons.wifi_off_rounded,
        title: '没有在线设备',
        subtitle: '切换筛选或等待节点恢复连接',
      ),
    );
  }
}

class _MeshEmptyCard extends StatelessWidget {
  const _MeshEmptyCard({
    required this.icon,
    required this.title,
    required this.subtitle,
  });

  final IconData icon;
  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Container(
      constraints: const BoxConstraints(maxWidth: 360),
      padding: const EdgeInsets.fromLTRB(24, 22, 24, 20),
      decoration: BoxDecoration(
        color: c.surfaceRaised,
        borderRadius: BorderRadius.circular(context.metrics.radiusMd),
        border: Border.all(color: c.borderSubtle),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.14),
            blurRadius: 18,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              color: c.textMuted.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(context.metrics.radiusSm),
            ),
            child: Icon(icon, size: 25, color: c.textMuted),
          ),
          const SizedBox(height: 12),
          Text(title, style: context.text.titleMedium),
          const SizedBox(height: 4),
          Text(
            subtitle,
            textAlign: TextAlign.center,
            style: context.text.bodySmall?.copyWith(color: c.textMuted),
          ),
        ],
      ),
    );
  }
}
