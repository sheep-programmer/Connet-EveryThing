import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/app_state.dart';
import '../../core/bundled_cli.dart';
import '../../core/live_operations.dart';
import '../../core/pair_join.dart';
import '../../core/pair_qr.dart';
import '../../design/theme.dart';
import '../../design/tokens.dart';
import '../../design/widgets/term.dart';
import 'pair_qr_view.dart';

/// Explicit CET_BIN or the CLI shipped beside the packaged Mac app.
final _defaultCli = defaultCetCliPath();

/// Joins a node with a one-time short code. Everything security-relevant runs
/// in Rust (in process on mobile, CLI on desktop).
Future<void> showJoinWithCodeDialog(
  BuildContext context, {
  PairJoinService? service,
  bool? supported,
  ConnectionJoiner? joiner,
  bool scanFirst = false,
  String initialCode = '',
}) => showDialog<void>(
  context: context,
  builder: (_) => JoinWithCodeDialog(
    service: service ?? PairJoinService(),
    supported: supported ?? true,
    joiner: joiner ?? _joinerFrom(context),
    scanFirst: scanFirst,
    initialCode: initialCode,
  ),
);

/// Absent scope or a core that cannot add connections both mean "restart".
ConnectionJoiner? _joinerFrom(BuildContext context) {
  final repo = context.dependOnInheritedWidgetOfExactType<CetScope>()?.repo;
  return repo is ConnectionJoiner ? repo as ConnectionJoiner : null;
}

class JoinWithCodeDialog extends StatefulWidget {
  const JoinWithCodeDialog({
    super.key,
    required this.service,
    this.supported = true,
    this.joiner,
    this.scanFirst = false,
    this.initialCode = '',
  });
  final PairJoinService service;
  final bool supported;
  final bool scanFirst;
  final String initialCode;

  /// Present when the running core can take the new connection without a restart.
  final ConnectionJoiner? joiner;

  @override
  State<JoinWithCodeDialog> createState() => _JoinWithCodeDialogState();
}

class _JoinWithCodeDialogState extends State<JoinWithCodeDialog> {
  final _cli = TextEditingController(text: _defaultCli);
  final _key = TextEditingController();
  final _peer = TextEditingController();
  final _output = TextEditingController();
  final _relay = TextEditingController();
  late final _code = TextEditingController(text: widget.initialCode);
  final _label = TextEditingController();
  bool _busy = false;
  bool _loaded = false;
  String? _loadError;
  String? _publicKey;
  JoinOutcome? _outcome;
  String? _privateDirectoryError;
  String? _outputRoot;
  late bool _qrMode;
  PairQrInvite? _invitation;

  @override
  void initState() {
    super.initState();
    _qrMode = widget.scanFirst && widget.service.isMobile && widget.supported;
    if (widget.service.isMobile) _initializePrivatePaths();
  }

  Future<void> _initializePrivatePaths() async {
    try {
      final paths = await widget.service.privatePaths();
      if (!mounted) return;
      setState(() {
        _key.text = paths.keyFile;
        _outputRoot = paths.outputRoot;
      });
      if (_qrMode) await _generate();
    } catch (_) {
      if (mounted) setState(() => _privateDirectoryError = '应用私有目录不可用，请关闭后重试');
    }
  }

  @override
  void dispose() {
    for (final c in [_cli, _key, _peer, _output, _relay, _code, _label]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _generate() async {
    setState(() {
      _busy = true;
      _outcome = null;
    });
    final result = await widget.service.generateKey(
      executable: _cli.text,
      keyFile: _key.text,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _publicKey = result.publicKey;
      _outcome = result.ok ? null : result;
    });
  }

  Future<void> _join() async {
    setState(() {
      _busy = true;
      _outcome = null;
    });
    final result = await widget.service.join(
      executable: _cli.text,
      code: _code.text,
      peerFile: widget.service.isMobile ? '' : _peer.text,
      peerJson: widget.service.isMobile ? _peer.text : null,
      keyFile: _key.text,
      outputDir: _output.text,
      relayUrl: _relay.text,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _outcome = result;
      // A redeemed code is spent; never keep it around in the UI.
      if (result.ok) _code.clear();
    });
    if (_qrMode &&
        result.ok &&
        result.connectionsPath != null &&
        widget.joiner?.canJoinConnections == true) {
      await _load(result.connectionsPath!);
    }
  }

  Future<void> _scanInvite() async {
    final peer = _publicKey;
    if (peer == null) return;
    final invite = await scanPairQr(
      context,
      '扫描 Mac 邀请码',
      (raw) => PairQrInvite.decode(raw, recipient: peer),
    );
    if (!mounted || invite == null) return;
    setState(() {
      _invitation = invite;
      _code.text = invite.code;
      _peer.text = jsonEncode(invite.address);
      _relay.text = invite.relay ?? '';
      _outcome = null;
    });
  }

  Future<void> _toggleQr() async {
    setState(() {
      _qrMode = !_qrMode;
      _invitation = null;
      _outcome = null;
    });
    if (_qrMode && _publicKey == null && _outputRoot != null) await _generate();
  }

  Future<void> _load(String configPath) async {
    final joiner = widget.joiner;
    if (joiner == null) return;
    setState(() {
      _busy = true;
      _loadError = null;
    });
    String? error;
    try {
      await joiner.joinConnections(configPath, label: _label.text);
    } on FormatException catch (e) {
      error = e.message;
    } on StateError catch (e) {
      error = e.message;
    } on Object {
      // Never echo arbitrary exception text: it can contain local paths.
      error = '无法加载新连接，请检查节点是否在线后重试';
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _loaded = error == null;
      _loadError = error;
    });
  }

  Widget _field(
    String key,
    TextEditingController controller,
    String label, {
    String? hint,
    int maxLines = 1,
    List<TextInputFormatter>? formatters,
    VoidCallback? onChanged,
  }) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: TextField(
      key: ValueKey(key),
      controller: controller,
      enabled: !_busy,
      maxLines: maxLines,
      inputFormatters: formatters,
      onChanged: onChanged == null ? null : (_) => onChanged(),
      decoration: InputDecoration(labelText: label, hintText: hint),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final outcome = _outcome;
    final mobile = widget.service.isMobile;
    final ready = !mobile || _outputRoot != null;
    return AlertDialog(
      insetPadding: EdgeInsets.symmetric(
        horizontal: context.windowClass.isCompact ? 16 : 40,
        vertical: 22,
      ),
      title: Text(_qrMode ? '扫码连接电脑' : '用短码加入网格'),
      content: SizedBox(
        width: 520,
        child: !widget.supported
            ? const Text('当前平台暂不支持原生配对，无法启动本地 QUIC 端点进程。请在受支持设备上完成配对。')
            : SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_qrMode) ...[
                      PairSteps(
                        step: outcome?.ok == true
                            ? 2
                            : _invitation == null
                            ? 0
                            : 1,
                        labels: const ['出示身份码', '确认邀请', '已配对'],
                      ),
                      if (outcome?.ok != true) ...[
                        if (_invitation == null) ...[
                          const Text(
                            '在 Mac 的 CET 里点「添加设备 → 开启连接并扫描手机身份码」，对准下方二维码。',
                          ),
                          if (_publicKey != null)
                            PairQrImage(
                              identityQr(_publicKey!),
                              label: '本机身份二维码',
                            )
                          else if (_privateDirectoryError != null)
                            Text(_privateDirectoryError!)
                          else if (!ready || _busy)
                            const Text('正在读取本机身份…')
                          else
                            TextButton(
                              onPressed: _generate,
                              child: const Text('重试读取身份'),
                            ),
                        ] else ...[
                          const Text('邀请已识别。确认连接这台 Mac？'),
                          SelectableText(
                            _invitation!.hostId,
                            style: monoStyle(context),
                          ),
                          if (_invitation!.relay != null)
                            Text('中继 ${_invitation!.relay}'),
                        ],
                        FilledButton.icon(
                          key: const ValueKey('join-scan-invite'),
                          onPressed: _busy || _publicKey == null
                              ? null
                              : _scanInvite,
                          icon: const Icon(Icons.qr_code_scanner),
                          label: Text(
                            _invitation == null ? '扫描 Mac 邀请码' : '重新扫码',
                          ),
                        ),
                        TextButton(
                          onPressed: _busy ? null : _toggleQr,
                          child: const Text('手动输入短码'),
                        ),
                      ],
                    ] else ...[
                      if (mobile && outcome?.ok != true)
                        TextButton.icon(
                          onPressed: _busy ? null : _toggleQr,
                          icon: const Icon(Icons.qr_code_scanner),
                          label: const Text('改用扫码配对'),
                        ),
                      const Text(
                        '1 · 生成本机密钥，把公钥告诉节点所有者；私钥只留在本机。'
                        '2 · 所有者批准邀请后把一次性短码和节点地址文件交给你。'
                        '3 · 填写下面的信息并加入。',
                      ),
                      if (mobile) ...[
                        const SizedBox(height: 8),
                        if (_privateDirectoryError != null)
                          Text(
                            _privateDirectoryError!,
                            style: TextStyle(color: c.critical),
                          )
                        else if (!ready)
                          const Text('正在读取应用私有目录…')
                        else ...[
                          Text('本机私钥：${_key.text}'),
                          Text('凭据目录：$_outputRoot/节点公钥'),
                        ],
                      ] else ...[
                        _field('join-cli', _cli, 'cet 可执行文件绝对路径'),
                        _field('join-key', _key, '本机私钥文件绝对路径（生成时必须尚不存在）'),
                      ],
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: TermAction(
                            '生成密钥并显示公钥',
                            key: const ValueKey('join-keygen'),
                            onTap: _busy || !ready ? null : _generate,
                          ),
                        ),
                      ),
                      if (_publicKey != null) ...[
                        const SizedBox(height: 6),
                        const Text('本机公钥（点击复制，交给节点所有者）'),
                        CopyText(
                          _publicKey!,
                          style: monoStyle(context, size: 12),
                        ),
                      ],
                      _field(
                        'join-peer',
                        _peer,
                        mobile ? '节点 EndpointAddr JSON' : '节点地址文件绝对路径',
                        hint: mobile
                            ? '粘贴所有者提供的 mesh-address.json 内容'
                            : '所有者的 mesh-address.json',
                        maxLines: mobile ? 4 : 1,
                      ),
                      if (!mobile)
                        _field('join-output', _output, '凭据输出目录绝对路径（新目录）'),
                      _field('join-relay', _relay, '中继 URL（可选）'),
                      _field(
                        'join-code',
                        _code,
                        '一次性短码',
                        hint: 'ABCD-EFGH',
                        formatters: [
                          FilteringTextInputFormatter.allow(
                            RegExp(r'[A-Za-z0-9\- ]'),
                          ),
                          LengthLimitingTextInputFormatter(12),
                        ],
                      ),
                    ],
                    if (outcome != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        key: const ValueKey('join-result'),
                        '${outcome.ok ? '✓' : '✕'} ${outcome.message}',
                        style: TextStyle(
                          color: outcome.ok ? c.good : c.critical,
                        ),
                      ),
                      if (outcome.ok &&
                          outcome.connectionsPath != null &&
                          widget.joiner?.canJoinConnections == true) ...[
                        if (_loaded)
                          Text(
                            key: const ValueKey('join-loaded'),
                            '✓ 已加载，节点已出现在设备列表。',
                            style: TextStyle(color: c.good),
                          )
                        else ...[
                          _field('join-label', _label, '节点名称（可选）'),
                          const SizedBox(height: 8),
                          Align(
                            alignment: Alignment.centerLeft,
                            child: TermAction(
                              '立即加载，无需重启',
                              key: const ValueKey('join-load'),
                              onTap: _busy
                                  ? null
                                  : () => _load(outcome.connectionsPath!),
                            ),
                          ),
                          if (_loadError != null)
                            Padding(
                              padding: const EdgeInsets.only(top: 6),
                              child: Text(
                                key: const ValueKey('join-load-error'),
                                '✕ $_loadError',
                                style: TextStyle(color: c.critical),
                              ),
                            ),
                        ],
                      ],
                      if (outcome.connectionsPath != null && !_loaded) ...[
                        const SizedBox(height: 6),
                        if (mobile) ...[
                          if (widget.joiner?.canJoinConnections != true)
                            const Text(
                              '当前本地核心不能运行中添加远程连接；仅重启当前应用不会自动加载此配置。'
                              '需使用启动时加载以下配置的网格客户端版本，凭据已保存，无需再次兑换短码。',
                            ),
                          const Text('已保存的连接配置（可复制）：'),
                          SelectableText(
                            outcome.connectionsPath!,
                            style: monoStyle(context, size: 12),
                          ),
                          if (widget.joiner?.canJoinConnections != true)
                            const Text(
                              '启动加载参数：CET_CORE=mesh，CET_CONNECTIONS=上述配置路径。',
                            ),
                        ] else ...[
                          const Text('或用下面的配置重新启动桌面客户端：'),
                          SelectableText(
                            'flutter run --dart-define=CET_CORE=mesh '
                            '--dart-define=CET_CONNECTIONS=${outcome.connectionsPath}',
                            style: monoStyle(context, size: 12),
                          ),
                        ],
                      ],
                    ],
                    if (_busy)
                      const Padding(
                        padding: EdgeInsets.only(top: 12),
                        child: LinearProgressIndicator(),
                      ),
                  ],
                ),
              ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
        if (widget.supported)
          FilledButton(
            key: const ValueKey('join-submit'),
            onPressed:
                _busy ||
                    !ready ||
                    (_qrMode && _invitation == null) ||
                    (mobile && outcome?.ok == true)
                ? null
                : _join,
            child: const Text('加入'),
          ),
      ],
    );
  }
}
