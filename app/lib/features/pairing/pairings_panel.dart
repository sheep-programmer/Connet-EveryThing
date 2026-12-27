import 'package:flutter/material.dart';

import '../../core/live_operations.dart';
import '../../core/pairing.dart';
import '../../core/protocol.dart';
import '../../design/tokens.dart';
import '../../design/widgets/status.dart';
import '../../design/widgets/term.dart';
import 'pair_invite_dialog.dart';

/// One node's owner-only metadata. A node target is mandatory in mesh mode.
class PairingsPanel extends StatefulWidget {
  const PairingsPanel({
    super.key,
    required this.nodeId,
    required this.online,
    required this.operations,
  });

  final String nodeId;
  final bool online;
  final LiveOperations operations;

  @override
  State<PairingsPanel> createState() => _PairingsPanelState();
}

class _PairingsPanelState extends State<PairingsPanel> {
  List<PairingEntry> _entries = [];
  String? _error, _notice;
  bool _loading = false, _revoking = false;
  late bool _owner;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _owner = widget.operations.accessFor(widget.nodeId).owner;
    _load();
  }

  @override
  void didUpdateWidget(covariant PairingsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    final owner = widget.operations.accessFor(widget.nodeId).owner;
    if (oldWidget.nodeId != widget.nodeId ||
        oldWidget.operations != widget.operations ||
        oldWidget.online != widget.online ||
        _owner != owner) {
      _owner = owner;
      _entries = [];
      _notice = null;
      _revoking = false;
      _load();
    }
  }

  bool get _allowed =>
      widget.online && widget.operations.accessFor(widget.nodeId).owner;

  Future<void> _load() async {
    final generation = ++_generation;
    setState(() {
      _loading = _allowed;
      _error = null;
      _entries = [];
    });
    if (!_allowed) return;
    try {
      final result = await widget.operations.query({
        'type': 'pairings',
        '_node_id': widget.nodeId,
      });
      if (!mounted || generation != _generation || !_allowed) return;
      if (!result.ok) {
        setState(() => _error = _failure(result));
        return;
      }
      final entries = [
        for (final entry in (result.data as Map)['invitations'] as List)
          PairingEntry.fromJson(entry as Map),
      ];
      setState(() => _entries = entries);
    } catch (_) {
      if (mounted && generation == _generation) {
        setState(() => _error = '无法读取配对记录，请检查节点连接与服务版本后重试。');
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _loading = false);
      }
    }
  }

  String _failure(CmdResult result) => switch (result.errorCode) {
    'forbidden' || 'unauthorized' => '无权管理此节点的配对。请使用该节点的所有者连接。',
    'offline' || 'transport' => '节点连接不可用，请检查连接后刷新。',
    'unsupported' => '当前节点版本不支持配对管理，请升级节点后刷新。',
    _ => result.errorMessage ?? '操作失败，请刷新后重试。',
  };

  Future<void> _revoke(PairingEntry entry) async {
    if (!_allowed || _loading || _revoking || entry.revoked) return;
    final generation = _generation;
    final nodeId = widget.nodeId;
    final operations = widget.operations;
    setState(() => _revoking = true);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('撤销设备配对？'),
        content: SingleChildScrollView(
          child: Text(
            '设备：${entry.name}\n节点：$nodeId\n邀请：${entry.id}\n\n'
            '此操作立即使邀请失效，同时撤销由此邀请签发的设备授权，并取消该授权的活动任务。重新连接需要新的邀请。',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('confirm-revoke-pairing'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认撤销'),
          ),
        ],
      ),
    );
    if (!mounted || generation != _generation) return;
    if (confirmed != true || !_allowed) {
      setState(() => _revoking = false);
      return;
    }
    setState(() {
      _error = null;
      _notice = null;
    });
    try {
      final result = await operations.execute({
        'type': 'revoke_pair_invite',
        '_node_id': nodeId,
        'id': entry.id,
      });
      if (!mounted || generation != _generation) return;
      if (!result.ok) {
        setState(() => _error = _failure(result));
      } else {
        setState(() => _notice = '已撤销「${entry.name}」的邀请及关联授权。');
        await _load();
      }
    } catch (_) {
      if (mounted && generation == _generation) {
        setState(() => _error = '未能确认撤销结果，请刷新记录后再决定是否重试。');
      }
    } finally {
      if (mounted &&
          widget.nodeId == nodeId &&
          widget.operations == operations) {
        setState(() => _revoking = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final owner = widget.operations.accessFor(widget.nodeId).owner;
    return TermPanel(
      title: 'PAIRINGS',
      zh: '设备配对',
      count: _allowed && !_loading && _error == null ? _entries.length : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!widget.online)
            const Text('节点离线，配对状态不可用。恢复连接后可刷新。')
          else if (!owner)
            const Text('仅节点所有者可查看和撤销设备配对。当前连接为只读或受限租户，不提供配对记录。')
          else ...[
            Text(
              '此节点的邀请与已配对设备。有效表示授权有效，不代表设备在线。',
              style: context.text.bodySmall,
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                TermAction('刷新配对', onTap: _loading || _revoking ? null : _load),
                TermAction(
                  '签发邀请',
                  onTap: () =>
                      showPairInviteDialog(context, nodeId: widget.nodeId),
                ),
              ],
            ),
            if (_loading) ...[
              const SizedBox(height: 8),
              const LinearProgressIndicator(),
              const Text('正在读取配对记录…'),
            ],
            if (_notice != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _notice!,
                  style: TextStyle(color: context.cet.good),
                ),
              ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _error!,
                  style: TextStyle(color: context.cet.critical),
                ),
              ),
            if (!_loading && _error == null && _entries.isEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: context.cet.surfaceSunken,
                    borderRadius: BorderRadius.circular(
                      context.metrics.radiusSm,
                    ),
                    border: Border.all(color: context.cet.borderSubtle),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.link_off_rounded,
                        color: context.cet.textMuted,
                      ),
                      const SizedBox(width: 10),
                      const Expanded(
                        child: Text('暂无邀请或已配对设备。点击「签发邀请」生成一次性短码。'),
                      ),
                    ],
                  ),
                ),
              ),
            for (final entry in _entries) ...[
              const Divider(height: 24),
              Wrap(
                spacing: 10,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(entry.name, style: context.text.titleMedium),
                  StatusChip(
                    level: entry.revoked
                        ? StatusLevel.neutral
                        : entry.status == '有效'
                        ? StatusLevel.good
                        : StatusLevel.warning,
                    label: entry.status,
                    compact: true,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              KvLine(
                '作用域',
                entry.podId == null ? '观察者 · 只读' : '租户 · Pod ${entry.podId}',
              ),
              KvLine('设备公钥', entry.peerId),
              KvLine('邀请 ID', entry.id),
              KvLine('邀请到期', _date(entry.expiresAt)),
              KvLine(
                '授权到期',
                entry.grantExpiresAt == null
                    ? '尚未兑换'
                    : _date(entry.grantExpiresAt!),
              ),
              if (entry.grantId != null) KvLine('授权 ID', entry.grantId!),
              Align(
                alignment: Alignment.centerLeft,
                child: TermAction(
                  '撤销配对',
                  key: ValueKey('revoke-pairing-${entry.id}'),
                  tone: ActionTone.danger,
                  onTap: entry.revoked || _loading || _revoking
                      ? null
                      : () => _revoke(entry),
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }
}

String _date(DateTime value) =>
    '${value.toIso8601String().substring(0, 19).replaceFirst('T', ' ')} UTC';
