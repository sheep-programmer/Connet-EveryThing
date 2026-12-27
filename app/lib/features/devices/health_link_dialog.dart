import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/live_operations.dart';
import '../../data/mesh_repository.dart';
import '../../design/tokens.dart';
import '../../services/health_feed.dart';
import '../../services/temporary_link.dart';

class HealthLinkDialog extends StatefulWidget {
  const HealthLinkDialog({super.key, required this.repo, required this.nodeId});
  final MeshRepository repo;
  final String nodeId;
  @override
  State<HealthLinkDialog> createState() => _HealthLinkDialogState();
}

class _HealthLinkDialogState extends State<HealthLinkDialog> {
  TemporaryLink? link;
  int minutes = 5;
  bool busy = false, revoked = false;
  Timer? tick;
  String? error, copied;

  NodeLoad? _read() {
    final repo = widget.repo;
    final node = repo.nodeById(widget.nodeId);
    if (!mounted ||
        revoked ||
        repo.live == null ||
        !repo.sharingEnabled ||
        node == null ||
        !node.online ||
        !node.isSelf ||
        !repo.manages(node.id)) {
      return null;
    }
    return NodeLoad(node.cpu, node.mem, node.netDownMbps, node.netUpMbps);
  }

  void _check() {
    if (!mounted || revoked) return;
    if (_read() == null) {
      revoked = true;
      unawaited(link?.close());
    }
    setState(() {});
  }

  @override
  void initState() {
    super.initState();
    widget.repo.addListener(_check);
    tick = Timer.periodic(const Duration(seconds: 1), (_) => _check());
  }

  @override
  void dispose() {
    revoked = true;
    tick?.cancel();
    widget.repo.removeListener(_check);
    unawaited(link?.close());
    super.dispose();
  }

  Future<void> _start() async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final opened = await TemporaryLink.open(
        name: 'health',
        data: Uint8List(0),
        lifetime: Duration(minutes: minutes),
        allowed: () async => _read() != null,
        health: _read,
        cancelled: () => revoked || !mounted,
      );
      if (!mounted || revoked) {
        await opened.close();
        return;
      }
      link = opened;
    } on LinkFailure catch (e) {
      error = e.message;
    } catch (_) {
      error = '无法启动临时隧道，请检查 cloudflared 和本机网络。';
    }
    if (mounted) setState(() => busy = false);
  }

  Future<void> _copy(String label) async {
    final active = link;
    if (active == null || active.closed) return;
    final uri = active.link;
    final text = switch (label) {
      'MCP 地址' => uri.resolve('/mcp').toString(),
      '访问令牌' => uri.fragment,
      _ => uri.toString(),
    };
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) setState(() => copied = label);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final active = link;
    final load = _read();
    final available = load != null && !revoked && active?.closed != true;
    final seconds = active?.remaining.inSeconds ?? 0;
    final state = !available
        ? '已关闭'
        : busy
        ? '正在建立隧道'
        : active == null
        ? '尚未公开'
        : '剩余 ${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
    final items = [
      ('CPU', load?.cpu, '%', c.brand),
      ('内存', load?.memory, '%', c.good),
      ('接收', load?.down, 'Mbps', c.series[2]),
      ('发送', load?.up, 'Mbps', c.series[3]),
    ];
    return Dialog(
      insetPadding: const EdgeInsets.all(14),
      backgroundColor: c.surfaceRaised,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 584),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(22),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  CircleAvatar(
                    backgroundColor: c.brandSoft,
                    foregroundColor: c.brand,
                    child: const Icon(Icons.monitor_heart_outlined),
                  ),
                  const SizedBox(width: 12),
                  Expanded(child: Text('临时监控', style: context.text.titleLarge)),
                  Text(
                    state,
                    style: context.text.labelLarge?.copyWith(
                      color: active != null && available
                          ? c.good
                          : c.textSecondary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [c.brandSoft, c.surfaceSunken],
                  ),
                  borderRadius: BorderRadius.circular(18),
                ),
                child: LayoutBuilder(
                  builder: (_, box) {
                    final width = box.maxWidth > 445
                        ? (box.maxWidth - 36) / 4
                        : (box.maxWidth - 12) / 2;
                    return Wrap(
                      spacing: 12,
                      runSpacing: 18,
                      children: [
                        for (final (name, value, unit, color) in items)
                          SizedBox(
                            width: width,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(name, style: context.text.bodySmall),
                                const SizedBox(height: 5),
                                FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(
                                    value == null
                                        ? '—'
                                        : '${value.toStringAsFixed(1)} $unit',
                                    style: context.text.titleLarge?.copyWith(
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                if (unit == '%') ...[
                                  const SizedBox(height: 8),
                                  LinearProgressIndicator(
                                    value: ((value ?? 0) / 100).clamp(0, 1),
                                    color: color,
                                    minHeight: 4,
                                    backgroundColor: c.borderSubtle,
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                ],
                              ],
                            ),
                          ),
                      ],
                    );
                  },
                ),
              ),
              const SizedBox(height: 16),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.shield_outlined, color: c.good, size: 18),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '仅分享以上四项读数。持链接者可通过浏览器或 MCP 的 node_health 工具查看。数据由 Cloudflare 临时隧道转发。关闭窗口或收回共享后立即停止。',
                      style: context.text.bodyMedium?.copyWith(
                        height: 1.55,
                        color: c.textSecondary,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              if (available && active == null && !busy)
                SegmentedButton<int>(
                  segments: [
                    for (final v in [5, 15, 30])
                      ButtonSegment(value: v, label: Text('$v 分钟')),
                  ],
                  selected: {minutes},
                  onSelectionChanged: (set) =>
                      setState(() => minutes = set.single),
                ),
              if (busy) const LinearProgressIndicator(),
              if (available && active != null) ...[
                LinearProgressIndicator(
                  value: seconds / (minutes * 60),
                  borderRadius: BorderRadius.circular(4),
                ),
                const SizedBox(height: 12),
                Text(
                  '${active.link.host}  ·  已读取 ${active.samples} 次',
                  style: context.text.bodySmall,
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final label in ['浏览器链接', 'MCP 地址', '访问令牌'])
                      OutlinedButton.icon(
                        onPressed: () => _copy(label),
                        icon: Icon(
                          copied == label ? Icons.check : Icons.copy,
                          size: 16,
                        ),
                        label: Text(copied == label ? '已复制$label' : label),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  'MCP 客户端使用 Streamable HTTP，令牌填入 Bearer 认证栏。',
                  style: context.text.bodySmall,
                ),
              ],
              if (error != null)
                Text(error!, style: TextStyle(color: c.critical)),
              const SizedBox(height: 20),
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 10,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close, size: 17),
                    label: Text(active != null && available ? '撤销连接' : '关闭'),
                  ),
                  if (available && active == null && !busy)
                    FilledButton.icon(
                      onPressed: _start,
                      icon: const Icon(Icons.link_rounded),
                      label: const Text('生成监控链接'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
