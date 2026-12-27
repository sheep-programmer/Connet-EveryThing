import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/cet_core.dart';
import '../../core/live_operations.dart';
import '../../core/remote_core.dart';
import '../../data/mesh_repository.dart';
import '../format.dart';
import '../tokens.dart';
import 'term.dart';
import 'status.dart';

/// 连接与权限：每个已配对节点一行，展示真实在线状态、权限、最近一次
/// 快照往返耗时和自动重连倒计时。离线时间来自客户端自己的退避计时器，
/// 不是猜测的网络状态。
class ConnectionPanel extends StatefulWidget {
  const ConnectionPanel({super.key, required this.repo});
  final MeshRepository repo;

  @override
  State<ConnectionPanel> createState() => _ConnectionPanelState();
}

class _ConnectionPanelState extends State<ConnectionPanel> {
  bool _retrying = false;
  Timer? _ticker;

  ConnectionRetrier? get _retrier {
    final repo = widget.repo;
    if (repo is! ConnectionRetrier) return null;
    final retrier = repo as ConnectionRetrier;
    return retrier.canRetryConnections ? retrier : null;
  }

  @override
  void initState() {
    super.initState();
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant ConnectionPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.repo != widget.repo) {
      _ticker?.cancel();
      _ticker = null;
    }
    _syncTicker();
  }

  /// 只有确实有「等待自动重试」的连接时才需要每秒重画。倒计时来自核心每次
  /// 重新计算的 nextRetry，没有倒计时就立刻停掉定时器，空闲时不产生帧。
  void _syncTicker() {
    final needsTick = (widget.repo.live?.connections ?? const []).any(
      (c) => !c.online && c.nextRetry != null,
    );
    if (needsTick && _ticker == null) {
      _ticker = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (!mounted) {
          timer.cancel();
          return;
        }
        final stillOffline = (widget.repo.live?.connections ?? const []).any(
          (c) => !c.online && c.nextRetry != null,
        );
        if (!stillOffline) {
          timer.cancel();
          _ticker = null;
        }
        setState(() {});
      });
    } else if (!needsTick) {
      _ticker?.cancel();
      _ticker = null;
    }
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  Future<void> _retry() async {
    final retrier = _retrier;
    if (retrier == null || _retrying) return;
    setState(() => _retrying = true);
    String message;
    try {
      final offline = await retrier.retryConnections();
      message = offline.isEmpty
          ? '所有连接已恢复。'
          : '仍有 ${offline.length} 个节点离线：${offline.join('、')}';
    } catch (error) {
      message = '重连失败：$error';
    }
    if (!mounted) return;
    setState(() => _retrying = false);
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final connections = widget.repo.live?.connections ?? const [];
    if (connections.isEmpty) return const SizedBox.shrink();
    final retry = _retrier;
    final online = connections.where((c) => c.online).length;
    final latencies = [
      for (final c in connections)
        if (c.latency != null) c.latency!,
    ]..sort();
    final fastest = latencies.isEmpty ? null : latencies.first;

    return TermPanel(
      title: 'CONNECTIONS',
      zh: '连接与权限',
      count: connections.length,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Tag(
            '$online/${connections.length} 在线',
            color: online == connections.length
                ? context.cet.good
                : context.cet.warning,
          ),
          if (retry != null) ...[
            const SizedBox(width: 8),
            TermAction(
              _retrying ? '重连中…' : '重连',
              dense: true,
              onTap: _retrying ? null : _retry,
            ),
          ],
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (fastest != null) ...[
            Align(
              alignment: Alignment.centerLeft,
              child: Tag(
                '最快快照 ${_ms(fastest)}',
                color: _latencyTone(context, fastest),
                icon: Icons.speed,
              ),
            ),
            const SizedBox(height: 4),
          ],
          for (var i = 0; i < connections.length; i++) ...[
            if (i > 0)
              Divider(height: 1, color: context.cet.borderSubtle, thickness: 1),
            _ConnectionRow(connection: connections[i]),
          ],
          const SizedBox(height: 12),
          Text(
            '直连优先，读失败后按 2–30 秒退避自动重连；写操作不会自动重试，'
            '离线侧保留上次读数供排查。',
            style: context.text.bodySmall,
          ),
        ],
      ),
    );
  }
}

class _ConnectionRow extends StatelessWidget {
  const _ConnectionRow({required this.connection});
  final CoreConnection connection;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final tone = connection.online ? c.good : c.critical;
    final latency = connection.latency;
    final retryIn = connection.nextRetry;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 5),
            child: Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                color: tone,
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                    color: tone.withValues(alpha: 0.45),
                    blurRadius: 6,
                    spreadRadius: 1,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(connection.label, style: context.text.titleSmall),
                    Tag(
                      connection.online ? 'ONLINE' : 'OFFLINE',
                      color: tone,
                      filled: connection.online,
                    ),
                    Tag(_roleLabel(connection.role)),
                    Tag(
                      switch (connection.transport) {
                        'quic' => '加密 QUIC',
                        'local' => '本机核心',
                        _ => '本机 daemon',
                      },
                      icon: connection.transport == 'quic' ? Icons.lock : null,
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (latency != null)
                      Tag(
                        '${connection.online ? '快照往返' : '上次往返'} '
                        '${_ms(latency)}',
                        color: _latencyTone(context, latency),
                        icon: Icons.speed,
                      )
                    else if (connection.online)
                      Tag('往返测量中', color: c.textSecondary),
                    if (!connection.online && connection.failures > 0)
                      Tag('连续失败 ${connection.failures} 次', color: c.warning),
                    if (!connection.online && retryIn != null)
                      Tag(
                        _retryLabel(retryIn),
                        color: retryIn == Duration.zero
                            ? c.warning
                            : c.textSecondary,
                        icon: Icons.schedule,
                      ),
                    if (connection.lastSeen != null)
                      Tag(
                        '同步 ${_clock(connection.lastSeen!)}',
                        color: c.textSecondary,
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                SelectableText(
                  connection.nodeId,
                  style: context.text.bodySmall?.copyWith(
                    color: c.textSecondary,
                    letterSpacing: 0.2,
                  ),
                ),
                if (connection.error != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    connection.error!,
                    style: context.text.bodySmall?.copyWith(color: c.critical),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

String _roleLabel(String role) => switch (role) {
  'owner' => 'OWNER · 管理员',
  'tenant' => 'TENANT · Pod 租户',
  'viewer' => 'VIEWER · 只读',
  _ => '权限不可用',
};

String _ms(Duration value) =>
    value.inMilliseconds < 1 ? '<1 ms' : '${value.inMilliseconds} ms';

Color _latencyTone(BuildContext context, Duration value) {
  final c = context.cet;
  if (value <= const Duration(milliseconds: 80)) return c.good;
  if (value <= const Duration(milliseconds: 200)) return c.warning;
  return c.critical;
}

String _retryLabel(Duration wait) {
  final seconds = math.max(0, (wait.inMilliseconds / 1000).ceil());
  return seconds == 0 ? '正在重试…' : '${seconds}s 后自动重试';
}

String _clock(DateTime time) => fmtAgo(time);
