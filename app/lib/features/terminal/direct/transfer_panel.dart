import 'dart:async';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../../../design/tokens.dart';
import 'sftp_io.dart';

String byteLabel(int n) {
  if (n < 1024) return '$n B';
  if (n < 1048576) return '${(n / 1024).toStringAsFixed(1)} KiB';
  if (n < 1073741824) return '${(n / 1048576).toStringAsFixed(1)} MiB';
  return '${(n / 1073741824).toStringAsFixed(2)} GiB';
}

typedef TransferSample = ({
  String title,
  int bytes,
  int total,
  bool finishing,
  bool resumable,
});

/// Sample only this strip. The two file panes should not rebuild for each packet.
class TransferPanel extends StatefulWidget {
  const TransferPanel({super.key, required this.control, required this.sample});
  final TransferControl control;
  final TransferSample Function() sample;
  @override
  State<TransferPanel> createState() => _TransferPanelState();
}

class _TransferPanelState extends State<TransferPanel> {
  late final Timer timer;
  final watch = Stopwatch();
  int previous = 0, rate = 0;
  bool collapsed = false;
  @override
  void initState() {
    super.initState();
    previous = widget.sample().bytes;
    watch.start();
    timer = Timer.periodic(const Duration(milliseconds: 200), (_) {
      if (!mounted) return;
      final now = widget.sample().bytes;
      if (watch.elapsedMilliseconds >= 600 || widget.control.paused) {
        rate = widget.control.paused
            ? 0
            : ((now - previous) * 1000 ~/ watch.elapsedMilliseconds);
        previous = now;
        watch.reset();
      }
      setState(() {});
    });
  }

  @override
  void dispose() {
    timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet, g = widget.control, s = widget.sample();
    final ratio = s.total == 0 ? null : (s.bytes / s.total).clamp(0.0, 1.0);
    final left = rate <= 0 ? 0 : ((s.total - s.bytes) / rate).ceil();
    final time = left >= 60 ? '${left ~/ 60} 分 ${left % 60} 秒' : '$left 秒';
    final state = g.cancelled
        ? (g.keeping ? '正在保存断点' : '正在取消')
        : s.finishing
        ? '正在核对并保存'
        : g.paused
        ? '已暂停'
        : rate > 0
        ? '${byteLabel(rate)}/s'
        : '正在传输';
    return Container(
      key: const ValueKey('sftp-progress'),
      color: c.surfaceSunken,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(
                s.finishing
                    ? Icons.fact_check_outlined
                    : g.paused
                    ? Icons.pause_circle_outline
                    : Icons.swap_vert_rounded,
                size: 20,
                color: c.brand,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  s.title,
                  style: context.text.titleSmall,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              IconButton(
                tooltip: collapsed ? '展开传输详情' : '收起传输详情',
                icon: Icon(
                  collapsed
                      ? Icons.keyboard_arrow_down_rounded
                      : Icons.keyboard_arrow_up_rounded,
                ),
                onPressed: () => setState(() => collapsed = !collapsed),
              ),
              if (!s.finishing) ...[
                if (s.resumable && s.bytes > 0)
                  IconButton(
                    key: const ValueKey('sftp-keep'),
                    tooltip: '保存断点并停止',
                    icon: const Icon(Icons.bookmark_add_outlined),
                    onPressed: g.cancelled
                        ? null
                        : () => setState(() => g.cancel(keep: true)),
                  ),
                IconButton(
                  key: const ValueKey('sftp-pause'),
                  tooltip: g.paused ? '继续传输' : '暂停传输',
                  icon: Icon(
                    g.paused
                        ? Icons.play_circle_outline_rounded
                        : Icons.pause_circle_outline_rounded,
                  ),
                  onPressed: g.cancelled
                      ? null
                      : () => setState(() {
                          if (g.paused) {
                            g.resume();
                          } else {
                            g.pause();
                          }
                          previous = s.bytes;
                          rate = 0;
                          watch.reset();
                        }),
                ),
              ],
              IconButton(
                tooltip: '取消传输',
                icon: const Icon(Icons.cancel_outlined),
                onPressed: g.cancelled
                    ? null
                    : () => setState(() => g.cancel()),
              ),
            ],
          ),
          if (!collapsed) ...[
            LinearProgressIndicator(
              value: ratio,
              minHeight: 5,
              borderRadius: BorderRadius.circular(6),
              color: g.paused ? c.warning : c.brand,
              backgroundColor: c.borderSubtle,
            ),
            const SizedBox(height: 7),
            Row(
              children: [
                if (ratio != null)
                  Text(
                    '${(ratio * 100).floor()}%',
                    style: context.text.labelLarge?.copyWith(color: c.brand),
                  ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    '${byteLabel(s.bytes)} / ${byteLabel(s.total)}',
                    style: context.text.bodySmall,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Flexible(
                  child: Text(
                    !g.paused && !g.cancelled && !s.finishing && left > 0
                        ? '$state · 约 $time'
                        : state,
                    style: context.text.bodySmall?.copyWith(
                      color: c.textSecondary,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class PendingDownloads extends StatelessWidget {
  const PendingDownloads({
    super.key,
    required this.items,
    required this.onResume,
    required this.onDelete,
  });
  final List<DownloadTicket> items;
  final ValueChanged<DownloadTicket> onResume, onDelete;
  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return SizedBox(
      height: 76,
      child: ListView.builder(
        itemCount: items.length,
        itemExtent: 76,
        itemBuilder: (_, i) {
          final item = items[i];
          return Container(
            color: c.brandSoft,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              children: [
                Icon(Icons.bookmark_rounded, color: c.brand, size: 19),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '下载断点 ${i + 1}/${items.length} · ${p.basename(item.target.path)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.text.titleSmall,
                      ),
                      Text(
                        '${byteLabel(item.done)} / ${byteLabel(item.expected.size)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.text.bodySmall,
                      ),
                    ],
                  ),
                ),
                FilledButton(
                  onPressed: () => onResume(item),
                  child: const Text('续传'),
                ),
                IconButton(
                  onPressed: () => onDelete(item),
                  tooltip: '清除断点',
                  icon: const Icon(Icons.delete_outline_rounded),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}
