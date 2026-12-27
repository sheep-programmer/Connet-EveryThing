import 'package:flutter/material.dart';

import '../../core/app_operations.dart';
import '../../data/app_models.dart';
import '../../design/theme.dart' show monoStyle;
import '../../design/tokens.dart';
import '../../design/widgets/ai_empty_state.dart';
import '../../design/widgets/term.dart';

/// 「AI 视图」：读取远端设备上某个应用的真实界面结构，AI 看到的也是这份数据。
/// 没有连接真实核心时直接说明，不显示任何样本数据。
class AiViewPanel extends StatefulWidget {
  const AiViewPanel({
    super.key,
    required this.nodeId,
    required this.operations,
    required this.onClose,
  });

  final String nodeId;

  /// 真实核心的应用接入；演示模式下为 null 之外的演示实现，界面会标明是样本。
  final AppOperations? operations;
  final VoidCallback onClose;

  @override
  State<AiViewPanel> createState() => _AiViewPanelState();
}

class _AiViewPanelState extends State<AiViewPanel> {
  Future<AppInventory>? _apps;
  String? _bundle;
  Future<UiTree>? _tree;

  @override
  void initState() {
    super.initState();
    final apps = widget.operations?.apps(widget.nodeId);
    apps?.then<void>((_) {}, onError: (Object _) {});
    _apps = apps;
  }

  void _choose(String bundleId) {
    final ops = widget.operations;
    if (ops == null) return;
    final tree = ops.uiTree(widget.nodeId, bundleId);
    // 错误由 FutureBuilder 显示；先挂一个监听，免得它在构建前成了未处理的异常。
    tree.then<void>((_) {}, onError: (Object _) {});
    setState(() {
      _bundle = bundleId;
      _tree = tree;
    });
  }

  void _refresh() {
    final bundle = _bundle;
    if (bundle != null) _choose(bundle);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Material(
      color: c.surfaceRaised,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Row(
            children: [
              Icon(Icons.auto_awesome_rounded, size: 18, color: c.brand),
              const SizedBox(width: 8),
              Expanded(child: Text('AI 视图', style: context.text.titleLarge)),
              if (_bundle != null)
                IconButton(
                  tooltip: '刷新界面',
                  onPressed: _refresh,
                  icon: const Icon(Icons.refresh_rounded),
                ),
              IconButton(
                tooltip: '关闭',
                onPressed: widget.onClose,
                icon: const Icon(Icons.close_rounded),
              ),
            ],
          ),
          Text(
            'AI 看到的是结构化的界面元素，而不是截图。密码框的值永远不会返回。',
            style: context.text.bodySmall,
          ),
          const SizedBox(height: 12),
          if (widget.operations == null)
            const AiEmptyState(
              icon: Icons.link_off_rounded,
              title: '未连接设备核心',
              message: '没有连接真实的设备核心，无法读取界面。这里不显示样本数据。',
            )
          else
            ..._body(context),
        ],
      ),
    );
  }

  List<Widget> _body(BuildContext context) {
    final c = context.cet;
    return [
      // 还没选应用时，先告诉用户接下来做什么。
      if (_tree == null)
        const AiEmptyState(
          icon: Icons.apps_rounded,
          title: '选一个应用',
          message: '选中后，会读取它窗口里的按钮、文本框等元素，AI 看到的就是这些。',
        ),
      FutureBuilder<AppInventory>(
        future: _apps,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const _Notice('正在读取应用列表…');
          }
          if (snapshot.hasError) {
            return _Notice(_message(snapshot.error), color: c.critical);
          }
          final inventory = snapshot.data!;
          if (!inventory.supported) {
            return _Notice(inventory.reason, color: c.warning);
          }
          if (inventory.apps.isEmpty) {
            return const AiEmptyState(
              icon: Icons.inventory_2_rounded,
              title: '没有可读取的应用',
              message: '这台设备上没有可以读取界面的应用。',
            );
          }
          return Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final app in inventory.apps)
                TermChip(
                  app.name,
                  selected: app.bundleId == _bundle,
                  onTap: () => _choose(app.bundleId),
                ),
            ],
          );
        },
      ),
      if (_tree != null) ...[
        const SizedBox(height: 12),
        FutureBuilder<UiTree>(
          future: _tree,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const _Notice('正在读取界面…');
            }
            if (snapshot.hasError) {
              return _Notice(_message(snapshot.error), color: c.critical);
            }
            final tree = snapshot.data!;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (tree.window != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Text(
                      '窗口：${tree.window}',
                      style: context.text.labelMedium?.copyWith(
                        color: c.textMuted,
                      ),
                    ),
                  ),
                for (final e in tree.elements) _ElementTile(element: e),
                if (tree.truncated) const _Notice('界面元素太多，只显示了前面一部分。'),
                if (tree.elements.isEmpty) const _Notice('这个窗口里没有可读的元素。'),
              ],
            );
          },
        ),
      ],
    ];
  }

  static String _message(Object? error) =>
      error is AppError ? error.message : '读取失败：$error';
}

class _ElementTile extends StatelessWidget {
  const _ElementTile({required this.element});

  final UiElement element;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final value = element.secure ? '（密码，已隐藏）' : element.value;
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: c.surfaceSunken,
        borderRadius: BorderRadius.circular(context.metrics.radiusSm),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 44,
            child: Text(
              element.id,
              style: monoStyle(context, size: 11, color: c.textMuted),
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  element.name ?? element.role,
                  style: context.text.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  [element.role, ?value].join(' · '),
                  style: context.text.bodySmall?.copyWith(
                    color: c.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          if (element.actions.isNotEmpty)
            Text(
              element.actions.join(' '),
              style: monoStyle(context, size: 10, color: c.textMuted),
            ),
        ],
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice(this.text, {this.color});

  final String text;
  final Color? color;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Text(
      text,
      style: context.text.bodyMedium?.copyWith(
        color: color ?? context.cet.textSecondary,
      ),
    ),
  );
}
