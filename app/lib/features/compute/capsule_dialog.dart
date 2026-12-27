import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/app_state.dart';
import '../../core/live_operations.dart';
import '../../design/theme.dart';
import '../../design/tokens.dart';
import '../../design/widgets/approval_card.dart';

/// A share capsule: a time-limited, WASM-only Pod plus a one-time code bound to
/// the friend's device key. The code appears exactly once, in this dialog, when
/// the owner approves; that is why the generic approval button is disabled for
/// these requests.
Future<void> showCapsuleDialog(BuildContext context, {String? approvalId}) {
  final live = context.repo.live;
  if (live == null) return Future.value();
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => CapsuleDialog(operations: live, approvalId: approvalId),
  );
}

class CapsuleDialog extends StatefulWidget {
  const CapsuleDialog({super.key, required this.operations, this.approvalId});
  final LiveOperations operations;
  final String? approvalId;

  @override
  State<CapsuleDialog> createState() => _CapsuleDialogState();
}

enum _Stage { form, pending, done }

class _CapsuleDialogState extends State<CapsuleDialog> {
  static final _hexKey = RegExp(r'^[0-9a-f]{64}$');
  static const _durations = <(String, int)>[
    ('30 分钟', 1800),
    ('2 小时', 7200),
    ('1 天', 86400),
    ('7 天', 604800),
  ];
  static const _quotas = <double>[1, 5, 10, 50];

  final _name = TextEditingController(text: 'friend-tmp');
  final _peer = TextEditingController();
  int _ttl = 7200;
  double _quota = 1;
  _Stage _stage = _Stage.form;
  String? _approvalId;
  String? _nodeId;
  String? _error;
  bool _busy = false;
  Map<String, dynamic>? _result;

  @override
  void initState() {
    super.initState();
    _approvalId = widget.approvalId;
    if (_approvalId != null) _stage = _Stage.pending;
  }

  @override
  void dispose() {
    _name.dispose();
    _peer.dispose();
    super.dispose();
  }

  dynamic _requestFor(String id) {
    for (final request in context.repo.approvals) {
      if (request.id == id) return request;
    }
    return null;
  }

  /// The node this app manages as owner; capsules are made on a node you own.
  String? _ownedNode() {
    final repo = context.repo;
    for (final node in repo.nodes) {
      if (repo.manages(node.id)) return node.id;
    }
    return null;
  }

  /// Resolved when first needed, not in initState: it reads inherited widgets.
  Map<String, Object?> _routed(Map<String, Object?> value) {
    final id = _approvalId;
    _nodeId ??=
        (id == null ? null : _requestFor(id)?.targetNode) ?? _ownedNode();
    return {'_node_id': _nodeId, ...value};
  }

  String? _validate() {
    final name = _name.text.trim();
    if (!RegExp(r'^[A-Za-z0-9_-]{1,40}$').hasMatch(name)) {
      return '名称只能用字母、数字、- 和 _，最长 40 个字符';
    }
    if (!_hexKey.hasMatch(_peer.text.trim())) {
      return '对方公钥应为 64 位小写十六进制（对方运行 cet keygen 得到）';
    }
    return null;
  }

  Future<void> _create() async {
    final problem = _validate();
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    final node = _ownedNode();
    if (node == null) {
      setState(() => _error = '没有可管理的本机节点');
      return;
    }
    _nodeId = node;
    setState(() {
      _busy = true;
      _error = null;
    });
    final result = await widget.operations.execute(
      _routed({
        'type': 'create_capsule',
        'name': _name.text.trim(),
        'peer_id': _peer.text.trim(),
        'ttl_s': _ttl,
        'quota_gb': _quota,
      }),
    );
    if (!mounted) return;
    final data = result.data;
    final id = data is Map ? data['approval_id'] : null;
    setState(() {
      _busy = false;
      if (!result.ok) {
        _error = result.errorMessage ?? '创建失败';
      } else if (id is String) {
        _approvalId = id;
        _stage = _Stage.pending;
      } else {
        _error = '核心没有返回审批标识';
      }
    });
  }

  Future<void> _approve() async {
    final id = _approvalId;
    if (id == null) return;
    final confirmed = await confirmWithBiometrics(
      context,
      reason: '分享舱会向对方开放一个临时 Pod，需要你确认',
    );
    if (!confirmed || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final result = await widget.operations.execute(
      _routed({'type': 'approve', 'id': id}),
    );
    if (!mounted) return;
    final data = result.data;
    setState(() {
      _busy = false;
      if (result.ok && data is Map && data['short_code'] is String) {
        _result = data.cast<String, dynamic>();
        _stage = _Stage.done;
      } else {
        _error = result.errorMessage ?? '批准失败';
      }
    });
  }

  Future<void> _reject() async {
    final id = _approvalId;
    final navigator = Navigator.of(context);
    if (id != null) {
      await widget.operations.execute(_routed({'type': 'reject', 'id': id}));
    }
    if (mounted) navigator.pop();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('分享舱'),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(child: _body(context)),
      ),
      actions: _actions(),
    );
  }

  Widget _body(BuildContext context) {
    final c = context.cet;
    switch (_stage) {
      case _Stage.form:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('给朋友的设备一个会自毁的临时空间：仅 WASM、无网络；到期后舱内全部文件和对方的访问一并删除。'),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('capsule-name'),
              controller: _name,
              decoration: const InputDecoration(labelText: '名称'),
            ),
            TextField(
              key: const ValueKey('capsule-peer'),
              controller: _peer,
              decoration: const InputDecoration(
                labelText: '对方设备公钥',
                hintText: '对方运行 cet keygen 得到的 64 位十六进制',
              ),
            ),
            const SizedBox(height: 12),
            const Text('有效期'),
            Wrap(
              spacing: 8,
              children: [
                for (final (label, seconds) in _durations)
                  ChoiceChip(
                    key: ValueKey('capsule-ttl-$seconds'),
                    label: Text(label),
                    selected: _ttl == seconds,
                    onSelected: (_) => setState(() => _ttl = seconds),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            const Text('空间上限'),
            Wrap(
              spacing: 8,
              children: [
                for (final gb in _quotas)
                  ChoiceChip(
                    key: ValueKey('capsule-quota-${gb.toInt()}'),
                    label: Text('${gb.toInt()} GB'),
                    selected: _quota == gb,
                    onSelected: (_) => setState(() => _quota = gb),
                  ),
              ],
            ),
            _errorText(c),
          ],
        );
      case _Stage.pending:
        // The approval text comes from the repository and may arrive a moment
        // after this step is shown, so follow it rather than read it once.
        return MeshBuilder(
          builder: (context, _) {
            final request = _approvalId == null
                ? null
                : _requestFor(_approvalId!);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('请核对即将授予的内容，批准后才会创建分享舱。'),
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(10),
                  color: c.surfaceSunken,
                  child: Text(
                    key: const ValueKey('capsule-impact'),
                    request?.impact ?? '审批请求 $_approvalId',
                  ),
                ),
                _errorText(c),
              ],
            );
          },
        );
      case _Stage.done:
        final data = _result!;
        final code = data['short_code'] as String;
        final expires = data['expires_at_ms'] is num
            ? DateTime.fromMillisecondsSinceEpoch(
                (data['expires_at_ms'] as num).toInt(),
              )
            : null;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('分享舱已创建。把下面的一次性短码交给对方，它只显示这一次。'),
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(vertical: 14),
              color: c.surfaceSunken,
              alignment: Alignment.center,
              child: SelectableText(
                code,
                key: const ValueKey('capsule-code'),
                style: monoStyle(context, size: 28),
              ),
            ),
            const SizedBox(height: 8),
            if (expires != null)
              Text('到期自动销毁：${expires.toLocal().toString().split('.').first}'),
            const SizedBox(height: 8),
            Text(
              '对方在 10 分钟内运行：\ncet pair --code $code --peer <你的节点地址文件> --key <对方私钥> --output <目录>',
              style: monoStyle(context, size: 12),
            ),
          ],
        );
    }
  }

  Widget _errorText(CetPalette c) => _error == null
      ? const SizedBox.shrink()
      : Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Text(
            _error!,
            key: const ValueKey('capsule-error'),
            style: TextStyle(color: c.critical),
          ),
        );

  List<Widget> _actions() {
    switch (_stage) {
      case _Stage.form:
        return [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('capsule-create'),
            onPressed: _busy ? null : _create,
            child: const Text('创建'),
          ),
        ];
      case _Stage.pending:
        return [
          TextButton(
            key: const ValueKey('capsule-reject'),
            onPressed: _busy ? null : _reject,
            child: const Text('拒绝'),
          ),
          FilledButton(
            key: const ValueKey('capsule-approve'),
            onPressed: _busy ? null : _approve,
            child: const Text('批准并显示短码'),
          ),
        ];
      case _Stage.done:
        return [
          TextButton(
            key: const ValueKey('capsule-copy'),
            onPressed: () => Clipboard.setData(
              ClipboardData(text: _result!['short_code'] as String),
            ),
            child: const Text('复制短码'),
          ),
          FilledButton(
            key: const ValueKey('capsule-done'),
            onPressed: () => Navigator.pop(context),
            child: const Text('完成'),
          ),
        ];
    }
  }
}
