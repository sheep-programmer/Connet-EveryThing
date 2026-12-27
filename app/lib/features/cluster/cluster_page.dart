import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../core/cluster_operations.dart';
import '../../data/cluster_models.dart';
import '../../data/mesh_repository.dart';
import '../../design/tokens.dart';
import '../../design/widgets/cet_card.dart';
import '../../design/widgets/skeleton.dart';
import '../../design/widgets/layout.dart';
import '../../design/widgets/page_scaffold.dart';
import '../../design/widgets/section.dart';
import '../../design/widgets/term.dart';
import '../../shell/nav.dart';
import '../compute/shares_tabs.dart';
import 'device_picker.dart';
import 'model_import_dialog.dart';
import 'model_picker.dart';
import 'plan_preview.dart';
import 'start_sheet.dart';

/// 集群：选设备 → 选模型 → 预览 → 启动。
/// 路由：`/shares/cluster`，`?device=<节点或设备 id>` 预选设备。
class ClusterPage extends StatelessWidget {
  const ClusterPage({super.key});

  @override
  Widget build(BuildContext context) =>
      MeshBuilder(builder: (context, repo) => _ClusterBody(repo: repo));
}

class _ClusterBody extends StatefulWidget {
  const _ClusterBody({required this.repo});
  final MeshRepository repo;

  @override
  State<_ClusterBody> createState() => _ClusterBodyState();
}

class _ClusterBodyState extends State<_ClusterBody> {
  bool _loading = true;
  String? _error;
  bool _unsupported = false;
  ClusterDevices? _devices;
  List<ClusterModelSummary> _models = const [];
  ClusterSelectionState? _selection;
  bool _preselectApplied = false;

  @override
  void initState() {
    super.initState();
    try {
      _selection = ClusterSelectionState(cluster: widget.repo.cluster);
    } on ClusterError catch (error) {
      _fail(error);
      return;
    }
    _load();
  }

  /// 演示核心没有集群接口，回的是 `unsupported`。那是后端诊断，不是用户
  /// 操作失败：页面该说的是「这个核心不支持集群」，而不是把英文错误码
  /// 下面再配一个没用的「重试」。
  void _fail(ClusterError error) {
    _unsupported = error.unsupported;
    _error = _unsupported ? null : error.message;
    _loading = false;
  }

  @override
  void dispose() {
    _selection?.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final selection = _selection;
    if (selection == null) return;
    setState(() {
      _loading = true;
      _error = null;
      _unsupported = false;
    });
    try {
      final devices = await selection.cluster.devices();
      final models = await selection.cluster.models();
      if (!mounted) return;
      setState(() {
        _devices = devices;
        _models = models;
        _loading = false;
      });
      if (selection.modelId != null &&
          !models.any((model) => model.id == selection.modelId)) {
        selection.clearModel();
      }
      _applyPreselect();
    } on ClusterError catch (error) {
      if (!mounted) return;
      setState(() => _fail(error));
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = '读取集群数据失败：$error';
        _loading = false;
      });
    }
  }

  Future<void> _importModel() async {
    final selection = _selection;
    if (selection == null) return;
    final result = await showModelImportDialog(
      context,
      cluster: selection.cluster,
    );
    if (!mounted || result == null) return;
    final approval = result.approvalId;
    if (approval != null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('导入已提交，等待本机 owner 批准（$approval）')));
      return;
    }
    final id = result.modelId;
    if (id == null) return;
    await _load();
    if (!mounted) return;
    selection.selectModel(id);
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('模型已导入')));
  }

  Future<void> _removeModel(ClusterModelSummary model) async {
    final selection = _selection;
    if (selection == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('移除模型'),
        content: Text(
          '从本机模型库移除「${model.name}」？正在运行的集群会拒绝移除；'
          '已下载的分片对象会按模型库的引用/LRU 规则处理。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('model-remove-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('移除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      final result = await selection.cluster.removeModel(model.id);
      if (!mounted) return;
      final approval = result.approvalId;
      if (approval != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('移除已提交，等待本机 owner 批准（$approval）')),
        );
        return;
      }
    } on ClusterError catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(error.message)));
      return;
    }
    if (!mounted) return;
    if (selection.modelId == model.id) selection.clearModel();
    await _load();
  }

  String _modelName(String id) {
    for (final model in _models) {
      if (model.id == id) return model.name;
    }
    return id;
  }

  /// 从设备详情跳进来时，把该主机上的设备放进手动选择。
  void _applyPreselect() {
    if (_preselectApplied) return;
    _preselectApplied = true;
    final devices = _devices;
    final selection = _selection;
    if (devices == null || selection == null) return;
    final wanted = context.nav.uri.queryParametersAll['device']?.toSet();
    if (wanted == null || wanted.isEmpty) return;
    final matched = devices.devices
        .where(
          (device) =>
              wanted.contains(device.host) || wanted.contains(device.id),
        )
        .map((device) => device.id)
        .toList();
    selection.preselect(matched);
  }

  @override
  Widget build(BuildContext context) {
    final repo = widget.repo;
    return PageScaffold(
      command: 'cet cluster ls',
      title: '集群',
      subtitle: '选择设备和模型，确认预计负载后启动推理',
      actions: [
        if (repo.clusterIsDemo)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: context.cet.brandSoft,
              borderRadius: BorderRadius.circular(9),
              border: Border.all(
                color: context.cet.brand.withValues(alpha: .3),
              ),
            ),
            child: Text(
              '演示',
              style: context.text.labelMedium?.copyWith(
                color: context.cet.brand,
                fontWeight: FontWeight.w700,
              ),
            ),
          )
        else
          Text('数据来源：本机核心', style: context.text.bodySmall),
        if (!_unsupported)
          TermAction(
            '刷新拓扑',
            icon: Icons.refresh_rounded,
            hint: 'r',
            onTap: _load,
          ),
      ],
      children: [
        const SharesTabBar(),
        const VGap(14),
        if (_loading)
          const Padding(
            padding: EdgeInsets.fromLTRB(0, 12, 0, 12),
            child: CetSkeletonList(count: 4),
          )
        else if (_unsupported)
          // 后端没有集群接口时给一句人能读懂的说明，不摆「重试」——那按钮
          // 再点一百次也还是同一个 `unsupported`。
          // 说明里不猜后端是演示还是真实：核心回 unsupported 只说明它没有
          // 这个接口，演示核心和没编进 cluster 的真实核心都会这样回答。
          const EmptyState(
            icon: Icons.hub_rounded,
            title: '此核心不支持集群',
            message:
                '集群需要带 cluster 接口的 Rust 核心。当前连接的核心没有提供这个接口，'
                '所以没法选设备、选模型和启动流水线。',
          )
        else if (_error != null)
          CetCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('读取集群失败', style: context.text.titleSmall),
                const VGap(6),
                Text(_error!, style: context.text.bodyMedium),
                const VGap(12),
                TermAction('重试', tone: ActionTone.primary, onTap: _load),
              ],
            ),
          )
        else
          ListenableBuilder(
            listenable: _selection!,
            builder: (context, _) {
              final selection = _selection!;
              return ResponsiveSplit(
                breakpoint: 1020,
                spacing: 24,
                primaryFlex: 6,
                secondaryFlex: 5,
                primary: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SectionHeader(
                      '1 · 选择设备',
                      subtitle: selection.auto
                          ? '由规划器自动选择设备'
                          : '已选 ${selection.devices.length} 台设备，按选择顺序分段。',
                    ),
                    DevicePicker(
                      devices: _devices!,
                      nodes: repo.nodes,
                      selected: selection.devices.toSet(),
                      auto: selection.auto,
                      onToggle: selection.toggleDevice,
                      onAutoRecommend: selection.autoRecommend,
                    ),
                  ],
                ),
                secondary: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const SectionHeader('2 · 选择模型', subtitle: '从本机已导入的模型中选择。'),
                    ModelPicker(
                      models: _models,
                      selectedId: selection.modelId,
                      onChanged: selection.selectModel,
                      onImport: _importModel,
                      onRemove: _removeModel,
                    ),
                    const VGap(22),
                    const SectionHeader('3 · 方案预览'),
                    PlanPreview(
                      state: selection,
                      kinds: {
                        for (final device in _devices!.devices)
                          device.id: device.kind,
                      },
                    ),
                    if (selection.modelId != null) ...[
                      const VGap(22),
                      StartSheet(
                        cluster: selection.cluster,
                        modelId: selection.modelId!,
                        modelName: _modelName(selection.modelId!),
                        devices: selection.devices.isNotEmpty
                            ? selection.devices
                            : [
                                for (final stage
                                    in selection.preview?.stages ??
                                        const <ClusterStage>[])
                                  stage.device,
                              ],
                        cuts: selection.devices.isNotEmpty
                            ? selection.cuts
                            : null,
                        sensitivity: selection.sensitivity,
                        approve: repo.approve,
                        onOpenRun: (runId) =>
                            context.nav.push('/shares/cluster/$runId'),
                      ),
                    ],
                  ],
                ),
              );
            },
          ),
      ],
    );
  }
}
