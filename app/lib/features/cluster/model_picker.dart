import 'package:flutter/material.dart';

import '../../data/cluster_models.dart';
import '../../design/tokens.dart';
import '../../design/widgets/cet_card.dart';
import '../../design/widgets/section.dart';

/// 模型大小用十进制 GB/MB，与模型清单里的字节数一致。
String fmtModelBytes(int bytes) {
  if (bytes <= 0) return '大小未知';
  if (bytes >= 1000 * 1000 * 1000) {
    return '${(bytes / (1000 * 1000 * 1000)).toStringAsFixed(1)} GB';
  }
  if (bytes >= 1000 * 1000) {
    return '${(bytes / (1000 * 1000)).toStringAsFixed(0)} MB';
  }
  return '$bytes B';
}

/// 本地模型清单：选中一个模型后才能生成方案。
class ModelPicker extends StatelessWidget {
  const ModelPicker({
    super.key,
    required this.models,
    required this.selectedId,
    required this.onChanged,
    this.onImport,
    this.onRemove,
  });

  final List<ClusterModelSummary> models;
  final String? selectedId;
  final ValueChanged<String> onChanged;

  /// 打开模型导入对话框。
  final VoidCallback? onImport;

  /// 移除一个模型；为 null 时不显示删除入口。
  final ValueChanged<ClusterModelSummary>? onRemove;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    if (models.isEmpty) {
      return EmptyState(
        icon: Icons.inventory_2_rounded,
        title: '还没有可用模型',
        message: '模型清单为空。导入模型并等待清单刷新后，就能在这里选择。',
        actionLabel: '导入模型',
        onAction: onImport,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final model in models) ...[
          CetCard(
            key: ValueKey('cluster-model-${model.id}'),
            selected: model.id == selectedId,
            onTap: () => onChanged(model.id),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: Row(
              children: [
                Icon(
                  model.id == selectedId
                      ? Icons.radio_button_checked_rounded
                      : Icons.radio_button_off_rounded,
                  size: 18,
                  color: model.id == selectedId ? c.brand : c.textMuted,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        model.name,
                        style: context.text.titleSmall?.copyWith(
                          color: c.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        [
                          '${model.layers} 层',
                          fmtModelBytes(model.bytes),
                          if (model.quant.isNotEmpty) model.quant,
                        ].join(' · '),
                        style: context.text.bodySmall,
                      ),
                    ],
                  ),
                ),
                if (onRemove != null)
                  IconButton(
                    key: ValueKey('cluster-model-remove-${model.id}'),
                    tooltip: '移除模型',
                    visualDensity: VisualDensity.compact,
                    icon: Icon(
                      Icons.delete_outline_rounded,
                      size: 18,
                      color: c.textMuted,
                    ),
                    onPressed: () => onRemove!(model),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 8),
        ],
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            key: const ValueKey('cluster-model-import'),
            onPressed: onImport,
            icon: const Icon(Icons.add_rounded, size: 18),
            label: const Text('导入模型'),
          ),
        ),
      ],
    );
  }
}
