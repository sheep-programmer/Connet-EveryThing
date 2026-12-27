import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../core/core_repository.dart';
import '../../core/live_operations.dart';
import '../../core/protocol.dart';
import '../../design/format.dart';
import '../../design/tokens.dart';
import '../../design/widgets/status.dart';
import '../../design/widgets/term.dart';

/// 告警规则与最近触发。规则存在本机状态里、随指标帧在宿主本地求值；
/// owner 可增删，viewer 只读。查询失败（旧后端、无权限路由）时静默收起，
/// 不在其他功能正常的页面上报错。
class AlertsPanel extends StatefulWidget {
  const AlertsPanel({
    super.key,
    required this.nodeId,
    this.collapsible = false,
    this.gapAfter = 0,
  });

  /// 规则是每个节点自己的（写在它的核心状态里）；本地 owner 看到的是本机的。
  final String nodeId;

  /// 手机上默认收起：规则是配置项，不是每天要看的流水。
  final bool collapsible;

  /// 面板画出来时，下面留多少空隙。
  ///
  /// 面板可能整块不画（后端没有告警接口），空隙必须跟着一起消失，
  /// 否则页面上会留一个来历不明的空洞。
  final double gapAfter;

  @override
  State<AlertsPanel> createState() => _AlertsPanelState();
}

class _AlertsPanelState extends State<AlertsPanel> {
  AlertView? _view;
  String? _error;
  bool _loading = true, _busy = false;
  int _generation = 0;

  /// 后端根本没有告警接口（例如 Rust 演示核心）。这不是错误，只是没有这块功能。
  bool _unsupported = false;

  bool get _owner {
    final repo = context.repo;
    return repo is! CoreRepository || repo.accessFor(widget.nodeId).owner;
  }

  bool _initialized = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_initialized) {
      _initialized = true;
      _load();
    }
  }

  @override
  void didUpdateWidget(covariant AlertsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.nodeId != widget.nodeId) _load();
  }

  Future<void> _load() async {
    final generation = ++_generation;
    final operations = context.repo.alertOperations;
    setState(() {
      _loading = true;
      _error = null;
      _unsupported = false;
    });
    // 演示后端没有告警操作；不显示面板内容，也不算错误。
    if (operations == null) {
      if (mounted && generation == _generation) {
        setState(() {
          _loading = false;
          _view = null;
        });
      }
      return;
    }
    try {
      final view = await operations.alerts();
      if (!mounted || generation != _generation) return;
      setState(() {
        _view = view;
        _loading = false;
      });
    } on AlertError catch (error) {
      if (mounted && generation == _generation) {
        setState(() {
          // 演示核心用 unsupported 回答 alert_list；那和「演示仓库没有这些
          // 操作」是同一种情况，整块不画，别把后端诊断当成页面内容。
          _unsupported = error.code == 'unsupported';
          _error = _unsupported ? null : error.message;
          _loading = false;
        });
      }
    } catch (_) {
      if (mounted && generation == _generation) {
        setState(() {
          _error = '无法读取告警规则，请检查节点连接与服务版本。';
          _loading = false;
        });
      }
    }
  }

  Future<void> _remove(AlertRule rule) async {
    if (_busy) return;
    final operations = context.repo.alertOperations;
    if (operations == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除告警规则？'),
        content: Text('「${rule.name}」将不再评估；已有的触发记录会留在审计日志里。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    setState(() => _busy = true);
    final error = await operations.removeAlert(rule.id);
    if (!mounted) return;
    if (error != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(error)));
      return;
    }
    await _load();
  }

  Future<void> _edit([AlertRule? existing]) async {
    if (_busy) return;
    final operations = context.repo.alertOperations;
    if (operations == null) return;
    final messenger = ScaffoldMessenger.of(context);
    final saved = await showAlertDialog(context, existing: existing);
    if (saved == null) return;
    setState(() => _busy = true);
    final error = await operations.setAlert(saved);
    if (!mounted) return;
    setState(() => _busy = false);
    if (error != null) {
      messenger.showSnackBar(SnackBar(content: Text(error)));
      return;
    }
    await _load();
  }

  /// 收起时标题下面那行摘要：规则是干什么的、最近一次什么时候响过。
  String _hint(AlertView? view) {
    if (_error != null) return _error!;
    if (view == null) return '正在读取告警规则…';
    if (view.rules.isEmpty) return '还没有规则。';
    final names = view.rules.take(2).map((r) => r.name).join('、');
    final more = view.rules.length > 2 ? ' 等 ${view.rules.length} 条' : '';
    final fired = view.fired.isEmpty
        ? '暂无触发'
        : '最近触发 ${fmtHm(view.fired.first.at.toLocal())}';
    return '$names$more · $fired';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final view = _view;
    if (_unsupported) {
      // 演示后端 / 旧核心：什么都不显示，避免把演示数据当成真实告警。
      return const SizedBox.shrink();
    }
    if (!_loading && view == null && _error == null) {
      // 演示后端：什么都不显示，避免把演示数据当成真实告警。
      return const SizedBox.shrink();
    }
    return Padding(
      padding: EdgeInsets.only(bottom: widget.gapAfter),
      child: TermPanel(
        title: 'ALERT RULES',
        zh: '告警规则',
        count: view?.rules.length,
        accent: view != null && view.fired.isNotEmpty ? c.warning : null,
        collapsible: widget.collapsible,
        initiallyExpanded: !widget.collapsible,
        collapsedHint: _hint(view),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                if (_owner)
                  TermAction(
                    '添加规则',
                    key: const ValueKey('alert-add'),
                    busy: _busy,
                    tone: ActionTone.primary,
                    onTap: () => _edit(),
                  ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '规则在本机随每秒指标求值，只有实测读数参与判定；'
                    '触发会写入审计日志。',
                    style: context.text.bodySmall?.copyWith(color: c.textMuted),
                  ),
                ),
              ],
            ),
            if (_loading)
              const Padding(
                padding: EdgeInsets.only(top: 12),
                child: Row(
                  children: [
                    SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    SizedBox(width: 10),
                    Text('正在读取告警规则…'),
                  ],
                ),
              ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(_error!, style: TextStyle(color: c.critical)),
              ),
            if (view != null) ...[
              const SizedBox(height: 10),
              if (view.rules.isEmpty)
                Text(
                  '还没有规则。添加一条，例如「内存超过 90% 持续 5 分钟」。',
                  style: context.text.bodyMedium?.copyWith(color: c.textMuted),
                ),
              for (final rule in view.rules) ...[
                const Divider(height: 20),
                _RuleRow(
                  rule: rule,
                  busy: _busy,
                  owner: _owner,
                  onEdit: () => _edit(rule),
                  onRemove: () => _remove(rule),
                ),
              ],
              if (view.fired.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text('最近触发', style: context.text.titleSmall),
                const SizedBox(height: 6),
                for (final fired in view.fired.take(10))
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: 86,
                          child: Text(
                            fmtHm(fired.at.toLocal()),
                            style: context.text.bodySmall?.copyWith(
                              color: c.textMuted,
                            ),
                          ),
                        ),
                        const Icon(Icons.warning_amber_rounded, size: 14),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '${fired.name}：${fired.target ?? ''} '
                            '${fired.value.toStringAsFixed(fired.value % 1 == 0 ? 0 : 1)}'
                            '${fired.metric.unit} > '
                            '${fired.threshold.toStringAsFixed(fired.threshold % 1 == 0 ? 0 : 1)}'
                            '${fired.metric.unit}',
                            style: context.text.bodyMedium,
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class _RuleRow extends StatelessWidget {
  const _RuleRow({
    required this.rule,
    required this.busy,
    required this.owner,
    required this.onEdit,
    required this.onRemove,
  });

  final AlertRule rule;
  final bool busy;
  final bool owner;
  final VoidCallback onEdit;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(rule.name, style: context.text.titleMedium),
                  StatusChip(
                    level: rule.enabled
                        ? StatusLevel.good
                        : StatusLevel.neutral,
                    label: rule.enabled ? '启用' : '停用',
                    compact: true,
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                rule.describe(rule.target),
                style: context.text.bodyMedium?.copyWith(
                  color: c.textSecondary,
                ),
              ),
              Text(
                '冷却 ${fmtShortDurationS(rule.cooldownS)} · ID ${rule.id}',
                style: context.text.bodySmall?.copyWith(color: c.textMuted),
              ),
            ],
          ),
        ),
        if (owner) ...[
          const SizedBox(width: 8),
          TermAction('编辑', dense: true, busy: busy, onTap: onEdit),
          const SizedBox(width: 6),
          TermAction(
            '删除',
            key: ValueKey('alert-remove-${rule.id}'),
            dense: true,
            tone: ActionTone.danger,
            busy: busy,
            onTap: onRemove,
          ),
        ],
      ],
    );
  }
}

/// 规则编辑对话框。返回 null 表示取消；否则返回待写入的规则。
Future<AlertRule?> showAlertDialog(
  BuildContext context, {
  AlertRule? existing,
}) {
  return showDialog<AlertRule>(
    context: context,
    builder: (_) => _AlertDialog(existing: existing),
  );
}

class _AlertDialog extends StatefulWidget {
  const _AlertDialog({this.existing});

  final AlertRule? existing;

  @override
  State<_AlertDialog> createState() => _AlertDialogState();
}

class _AlertDialogState extends State<_AlertDialog> {
  late final TextEditingController _id = TextEditingController(
    text: widget.existing?.id ?? '',
  );
  late final TextEditingController _name = TextEditingController(
    text: widget.existing?.name ?? '',
  );
  late final TextEditingController _target = TextEditingController(
    text: widget.existing?.target ?? '',
  );
  late final TextEditingController _threshold = TextEditingController(
    text: widget.existing == null
        ? ''
        : widget.existing!.threshold.toStringAsFixed(
            widget.existing!.threshold % 1 == 0 ? 0 : 1,
          ),
  );
  late AlertMetric _metric = widget.existing?.metric ?? AlertMetric.nodeMemPct;
  late int _forS = widget.existing?.forS ?? 0;
  late int _cooldownS = widget.existing?.cooldownS ?? 300;
  late bool _enabled = widget.existing?.enabled ?? true;
  String? _error;

  static const _forChoices = <(String, int)>[
    ('立即', 0),
    ('1 分钟', 60),
    ('5 分钟', 300),
    ('30 分钟', 1800),
  ];

  static const _cooldownChoices = <(String, int)>[
    ('5 分钟', 300),
    ('30 分钟', 1800),
    ('1 小时', 3600),
    ('24 小时', 86400),
  ];

  bool get _editing => widget.existing != null;

  @override
  void dispose() {
    _id.dispose();
    _name.dispose();
    _target.dispose();
    _threshold.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final id = _id.text.trim();
    final name = _name.text.trim();
    final target = _target.text.trim();
    final threshold = double.tryParse(_threshold.text.trim());
    if (id.isEmpty ||
        !RegExp(r'^[a-z0-9_-]+$').hasMatch(id) ||
        id.length > 48) {
      setState(() => _error = 'ID 只能包含小写字母、数字、- 和 _，最长 48 个字符。');
      return;
    }
    if (name.isEmpty || name.length > 120) {
      setState(() => _error = '名称不能为空，最长 120 个字符。');
      return;
    }
    if (threshold == null || threshold < 0 || threshold.isInfinite) {
      setState(() => _error = '阈值必须是不小于 0 的数字。');
      return;
    }
    Navigator.pop(
      context,
      AlertRule(
        id: id,
        name: name,
        metric: _metric,
        target: target.isEmpty ? null : target,
        threshold: threshold,
        forS: _forS,
        cooldownS: _cooldownS,
        enabled: _enabled,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(_editing ? '编辑告警规则' : '添加告警规则'),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                key: const ValueKey('alert-id'),
                controller: _id,
                enabled: !_editing,
                decoration: InputDecoration(
                  labelText: 'ID',
                  hintText: '小写字母、数字、- 和 _；同一 ID 再次保存即替换',
                  helperText: _editing ? '已有规则的 ID 不能修改' : null,
                ),
              ),
              TextField(
                key: const ValueKey('alert-name'),
                controller: _name,
                decoration: const InputDecoration(labelText: '名称'),
              ),
              const SizedBox(height: 12),
              const Text('指标'),
              Wrap(
                spacing: 8,
                children: [
                  for (final m in AlertMetric.values)
                    ChoiceChip(
                      key: ValueKey('alert-metric-${m.wire}'),
                      label: Text(m.label),
                      selected: _metric == m,
                      onSelected: (_) => setState(() => _metric = m),
                    ),
                ],
              ),
              TextField(
                key: const ValueKey('alert-target'),
                controller: _target,
                decoration: InputDecoration(
                  labelText: '目标（可选）',
                  hintText:
                      _metric == AlertMetric.podCpuPct ||
                          _metric == AlertMetric.podMemGb
                      ? 'Pod ID；留空表示所有 Pod'
                      : '节点 ID；留空表示本机',
                ),
              ),
              TextField(
                key: const ValueKey('alert-threshold'),
                controller: _threshold,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: InputDecoration(
                  labelText: '阈值（${_metric.unit}）',
                  hintText: _metric.hint(_target.text),
                ),
              ),
              const SizedBox(height: 12),
              const Text('持续超限'),
              Wrap(
                spacing: 8,
                children: [
                  for (final (label, seconds) in _forChoices)
                    ChoiceChip(
                      key: ValueKey('alert-for-$seconds'),
                      label: Text(label),
                      selected: _forS == seconds,
                      onSelected: (_) => setState(() => _forS = seconds),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              const Text('再次触发间隔（冷却）'),
              Wrap(
                spacing: 8,
                children: [
                  for (final (label, seconds) in _cooldownChoices)
                    ChoiceChip(
                      key: ValueKey('alert-cooldown-$seconds'),
                      label: Text(label),
                      selected: _cooldownS == seconds,
                      onSelected: (_) => setState(() => _cooldownS = seconds),
                    ),
                ],
              ),
              SwitchListTile(
                key: const ValueKey('alert-enabled'),
                title: const Text('启用'),
                contentPadding: EdgeInsets.zero,
                value: _enabled,
                onChanged: (v) => setState(() => _enabled = v),
              ),
              if (_error != null)
                Text(_error!, style: TextStyle(color: context.cet.critical)),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        TextButton(
          key: const ValueKey('alert-save'),
          onPressed: _save,
          child: Text(_editing ? '保存' : '添加'),
        ),
      ],
    );
  }
}
