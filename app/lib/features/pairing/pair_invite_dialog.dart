import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/app_state.dart';
import '../../core/live_operations.dart';
import '../../core/pair_qr.dart';
import '../../design/theme.dart';
import '../../design/tokens.dart';
import '../../design/widgets/approval_card.dart';
import '../../platform/platform_host.dart';
import '../../platform/start_app_host.dart';
import 'join_with_code_dialog.dart';
import 'pair_qr_view.dart';

/// Issue a one-time pairing invitation from the desktop console.
///
/// The invite secret and short code are returned only by the approving call, so
/// this dialog owns the whole create → approve → show-once flow. The generic
/// approval button stays disabled for these requests to avoid losing the code.
Future<void> showPairInviteDialog(
  BuildContext context, {
  String? approvalId,
  String? nodeId,
}) {
  final live = context.repo.live;
  if (live == null) return Future.value();
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => PairInviteDialog(
      operations: live,
      approvalId: approvalId,
      nodeId: nodeId,
    ),
  );
}

class PairInviteDialog extends StatefulWidget {
  const PairInviteDialog({
    super.key,
    required this.operations,
    this.approvalId,
    this.nodeId,
  });

  final LiveOperations operations;
  final String? approvalId;
  final String? nodeId;

  @override
  State<PairInviteDialog> createState() => _PairInviteDialogState();
}

enum _Stage { form, pending, done }

class _PairInviteDialogState extends State<PairInviteDialog> {
  static final _hexKey = RegExp(r'^[0-9a-f]{64}$');
  static final _name = RegExp(r'^[A-Za-z0-9_-]{1,40}$');

  // 邀请本身最多 600 秒；兑换后授权最长 7 天（与核心一致）。
  static const _inviteDurations = <(String, int)>[
    ('1 分钟', 60),
    ('5 分钟', 300),
    ('10 分钟', 600),
  ];
  static const _grantDurations = <(String, int)>[
    ('1 小时', 3600),
    ('24 小时', 86400),
    ('7 天', 604800),
  ];

  final _device = TextEditingController(text: 'new-device');
  final _peer = TextEditingController();
  final _pod = TextEditingController();
  int _expires = 300;
  int _grant = 3600;
  _Stage _stage = _Stage.form;
  String? _approvalId;
  String? _nodeId;
  String? _error;
  bool _busy = false;
  String? _code;
  String? _recipient;
  int? _expiresAt;
  String? _qr;
  String? _qrError;
  bool get _mac => !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  bool get _localInvite {
    final repo = context.repo;
    final connections = widget.operations.connections;
    final target = _nodeId ?? _ownedNode();
    return _mac &&
        repo.nodeById(target ?? '')?.isSelf == true &&
        (connections.isEmpty ||
            connections.any(
              (c) => c.nodeId == target && c.transport == 'local',
            ));
  }

  Future<void> _scanIdentity() async {
    final host = createPlatformHost();
    final relay = context.settings.relayUrl;
    setState(() {
      _busy = true;
      _error = null;
    });
    var status = await host.status();
    if (!mounted) return;
    if (!status.isRunning && status.canStart) {
      status = await startAppHost(host, relay: relay);
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
    });
    if (!status.isRunning) {
      setState(() => _error = '无法启动本机宿主，请在设置中检查宿主状态');
      return;
    }
    final peer = await scanPairQr(context, '扫描手机身份码', readIdentityQr);
    if (mounted && peer != null) {
      setState(() {
        _peer.text = peer;
        _error = null;
      });
    }
  }

  Future<void> _refreshQr() async {
    setState(() {
      _qr = null;
      _qrError = null;
    });
    final status = await createPlatformHost().status();
    if (!mounted) return;
    final address = status.details['address'];
    final hostId = status.details['peerId'];
    if (!status.isRunning ||
        address is! String ||
        address.isEmpty ||
        hostId is! String) {
      setState(() => _qrError = '请先在「设置 → Mac 宿主」启动宿主，再签发扫码邀请。');
      return;
    }
    try {
      final qr = PairQrInvite.encode(
        code: _code!,
        recipient: _recipient ?? '',
        expiresAtMs: _expiresAt ?? 0,
        addressJson: address,
        hostId: hostId,
      );
      setState(() => _qr = qr);
    } on FormatException catch (error) {
      setState(
        () => _qrError = error.source == null ? error.message : '宿主地址无效，请刷新后重试',
      );
    }
  }

  @override
  void initState() {
    super.initState();
    _approvalId = widget.approvalId;
    _nodeId = widget.nodeId;
    if (_approvalId != null) _stage = _Stage.pending;
  }

  @override
  void dispose() {
    _device.dispose();
    _peer.dispose();
    _pod.dispose();
    super.dispose();
  }

  dynamic _requestFor(String id) {
    for (final request in context.repo.approvals) {
      if (request.id == id) return request;
    }
    return null;
  }

  String? _ownedNode() {
    final repo = context.repo;
    for (final node in repo.nodes) {
      if (repo.manages(node.id)) return node.id;
    }
    return null;
  }

  Map<String, Object?> _routed(Map<String, Object?> value) {
    final id = _approvalId;
    _nodeId ??=
        (id == null ? null : _requestFor(id)?.targetNode) ??
        widget.nodeId ??
        _ownedNode();
    return {'_node_id': _nodeId, ...value};
  }

  String? _validate() {
    if (!_name.hasMatch(_device.text.trim())) {
      return '设备名只能用字母、数字、- 和 _，最长 40 个字符';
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
    final node = widget.nodeId ?? _ownedNode();
    if (node == null) {
      setState(() => _error = '没有可管理的本机节点');
      return;
    }
    _nodeId = node;
    final pod = _pod.text.trim();
    setState(() {
      _busy = true;
      _error = null;
    });
    final result = await widget.operations.execute(
      _routed({
        'type': 'create_pair_invite',
        'name': _device.text.trim(),
        'peer_id': _peer.text.trim(),
        if (pod.isNotEmpty) 'pod_id': pod,
        'expires_s': _expires,
        'grant_expires_s': _grant,
      }),
    );
    if (!mounted) return;
    final data = result.data;
    final id = data is Map ? data['approval_id'] : null;
    setState(() {
      _busy = false;
      if (!result.ok) {
        _error = result.errorMessage ?? '签发邀请失败';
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
      reason: '邀请会把一次性短码绑定到对方设备公钥，需要你确认',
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
    // Only the short code is retained for display; the invite secret is never
    // rendered or copied. It stays inside the one-time approval response.
    final code = data is Map ? data['short_code'] : null;
    setState(() {
      _busy = false;
      if (result.ok && code is String && code.isNotEmpty) {
        final invitation = (data as Map)['invitation'];
        _code = code;
        if (invitation is Map) {
          _recipient = invitation['peer_id'] as String?;
          _expiresAt = invitation['expires_at_ms'] as int?;
        }
        _stage = _Stage.done;
      } else {
        _error = result.errorMessage ?? '批准失败';
      }
    });
    if (_stage == _Stage.done && _localInvite) await _refreshQr();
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
      title: const Text('邀请新设备'),
      content: SizedBox(
        width: 540,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              PairSteps(
                step: _stage.index,
                labels: const ['设备身份', '核对权限', '签发完成'],
              ),
              _body(context),
            ],
          ),
        ),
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
            if (_localInvite) ...[
              FilledButton.icon(
                onPressed: _busy ? null : _scanIdentity,
                icon: const Icon(Icons.qr_code_scanner),
                label: const Text('开启连接并扫描手机身份码'),
              ),
              const SizedBox(height: 6),
              Text(
                '在手机 CET 首页点「添加设备」，把身份码对准 Mac 摄像头。',
                style: context.text.bodySmall,
              ),
              const SizedBox(height: 16),
              const Divider(),
              const SizedBox(height: 12),
            ],
            Text(
              '邀请绑定对方设备的公钥，只能兑换一次。不指定 Pod 时授予观察者权限；指定 Pod 时只授予该 Pod 的租户权限，不会授予所有者权限。',
              style: context.text.bodyMedium,
            ),
            const SizedBox(height: 14),
            TextField(
              key: const ValueKey('pair-invite-name'),
              controller: _device,
              decoration: const InputDecoration(labelText: '设备名'),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('pair-invite-peer'),
              controller: _peer,
              decoration: const InputDecoration(
                labelText: '对方设备公钥',
                hintText: '对方运行 cet keygen 得到的 64 位十六进制',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('pair-invite-pod'),
              controller: _pod,
              decoration: const InputDecoration(
                labelText: 'Pod（可选）',
                hintText: '留空则只授予观察者权限',
              ),
            ),
            const SizedBox(height: 12),
            const Text('邀请有效期'),
            Wrap(
              spacing: 8,
              children: [
                for (final (label, seconds) in _inviteDurations)
                  ChoiceChip(
                    key: ValueKey('pair-invite-expiry-$seconds'),
                    label: Text(label),
                    selected: _expires == seconds,
                    onSelected: (_) => setState(() => _expires = seconds),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            const Text('兑换后授权有效期'),
            Wrap(
              spacing: 8,
              children: [
                for (final (label, seconds) in _grantDurations)
                  ChoiceChip(
                    key: ValueKey('pair-invite-grant-$seconds'),
                    label: Text(label),
                    selected: _grant == seconds,
                    onSelected: (_) => setState(() => _grant = seconds),
                  ),
              ],
            ),
            _errorText(c),
          ],
        );
      case _Stage.pending:
        return MeshBuilder(
          builder: (context, _) {
            final request = _approvalId == null
                ? null
                : _requestFor(_approvalId!);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('请核对即将授予的权限，批准后才会生成一次性短码。'),
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(10),
                  color: c.surfaceSunken,
                  child: Text(
                    key: const ValueKey('pair-invite-impact'),
                    request?.impact ?? '审批请求 $_approvalId',
                  ),
                ),
                _errorText(c),
              ],
            );
          },
        );
      case _Stage.done:
        final code = _code!;
        final expires = _expiresAt == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(_expiresAt!);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_localInvite) ...[
              if (_qr != null) ...[
                const Text('用刚才那台手机扫描邀请，确认后即可加入。'),
                PairQrImage(_qr!, label: '限时配对邀请二维码'),
              ] else if (_qrError != null) ...[
                Text(_qrError!),
                TextButton(onPressed: _refreshQr, child: const Text('刷新邀请二维码')),
              ] else
                const LinearProgressIndicator(),
            ],
            const Text('邀请已签发。把下面的一次性短码交给对方，它只显示这一次。'),
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(vertical: 14),
              color: c.surfaceSunken,
              alignment: Alignment.center,
              child: SelectableText(
                code,
                key: const ValueKey('pair-invite-code'),
                style: monoStyle(context, size: 28),
              ),
            ),
            const SizedBox(height: 8),
            if (expires != null)
              Text('邀请到期：${expires.toLocal().toString().split('.').first}'),
            const SizedBox(height: 8),
            Text(
              '对方运行：\ncet pair --code $code --peer <你的节点地址文件> --key <对方私钥> --output <目录>',
              style: monoStyle(context, size: 12),
            ),
            const SizedBox(height: 8),
            Text(
              '短码绑定对方公钥、只能兑换一次；不要在聊天、日志或截图中公开。',
              style: context.text.bodySmall?.copyWith(color: c.textMuted),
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
            key: const ValueKey('pair-invite-error'),
            style: TextStyle(color: c.critical),
          ),
        );

  List<Widget> _actions() {
    switch (_stage) {
      case _Stage.form:
        return [
          if (widget.approvalId == null)
            TextButton(
              key: const ValueKey('pair-invite-join'),
              onPressed: _busy
                  ? null
                  : () {
                      final navigator = Navigator.of(context);
                      navigator.pop();
                      showJoinWithCodeDialog(navigator.context);
                    },
              child: const Text('用短码加入网格'),
            ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('pair-invite-create'),
            onPressed: _busy ? null : _create,
            child: const Text('签发邀请'),
          ),
        ];
      case _Stage.pending:
        return [
          TextButton(
            key: const ValueKey('pair-invite-reject'),
            onPressed: _busy ? null : _reject,
            child: const Text('拒绝'),
          ),
          FilledButton(
            key: const ValueKey('pair-invite-approve'),
            onPressed: _busy ? null : _approve,
            child: const Text('批准并显示短码'),
          ),
        ];
      case _Stage.done:
        return [
          TextButton(
            key: const ValueKey('pair-invite-copy'),
            onPressed: () => Clipboard.setData(ClipboardData(text: _code!)),
            child: const Text('复制短码'),
          ),
          FilledButton(
            key: const ValueKey('pair-invite-done'),
            onPressed: () => Navigator.pop(context),
            child: const Text('完成'),
          ),
        ];
    }
  }
}
