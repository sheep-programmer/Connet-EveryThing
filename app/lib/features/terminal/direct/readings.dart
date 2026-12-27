import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';

import '../../../design/tokens.dart';
import 'direct_backend.dart';
import 'panels.dart';

class Readings {
  const Readings(this.cpu, this.memory, this.rx, this.tx, this.disk);
  final double cpu, memory, rx, tx;
  final double? disk;
  static Future<Readings> sample(SftpClient fs) async {
    Future<String> text(String file) async {
      final fd = await fs.open('/proc/$file');
      try {
        return utf8.decode(
          await fd.readBytes(length: 32768),
          allowMalformed: true,
        );
      } finally {
        await fd.close();
      }
    }

    Future<List<int>> counters() async {
      final cpu = (await text('stat'))
          .split('\n')
          .first
          .trim()
          .split(RegExp(r'\s+'))
          .skip(1)
          .take(8)
          .map(int.parse)
          .toList();
      int rx = 0, tx = 0;
      for (final row in (await text('net/dev')).split('\n')) {
        if (!row.contains(':') || row.split(':').first.trim() == 'lo') continue;
        final fields = row.split(':').last.trim().split(RegExp(r'\s+'));
        if (fields.length > 8) {
          rx += int.parse(fields[0]);
          tx += int.parse(fields[8]);
        }
      }
      return [cpu.fold<int>(0, (a, b) => a + b), cpu[3] + cpu[4], rx, tx];
    }

    final first = await counters();
    final watch = Stopwatch()..start();
    final mem = await text('meminfo');
    double entry(String name) => double.parse(
      RegExp(
        '$name:'
        r'\s+(\d+)',
      ).firstMatch(mem)!.group(1)!,
    );
    double? disk;
    try {
      final stat = await fs.statvfs('.');
      if (stat.totalBlocks > 0) disk = 1 - stat.freeBlocks / stat.totalBlocks;
    } catch (_) {}
    await Future<void>.delayed(const Duration(milliseconds: 700));
    final last = await counters();
    final seconds = watch.elapsedMicroseconds / 1000000;
    final delta = last[0] - first[0];
    if (delta <= 0) throw StateError('暂时没有更新的读数');
    return Readings(
      1 - (last[1] - first[1]) / delta,
      1 - entry('MemAvailable') / entry('MemTotal'),
      (last[2] - first[2]) / seconds,
      (last[3] - first[3]) / seconds,
      disk,
    );
  }
}

class StatusPanel extends StatefulWidget {
  const StatusPanel(this.ssh, {super.key});
  final SecureLink? ssh;
  @override
  State<StatusPanel> createState() => _Status();
}

class _Status extends State<StatusPanel> {
  Readings? values;
  SftpClient? fs;
  String? error;
  Timer? timer;
  bool busy = false, auto = false;
  Future<void> refresh() async {
    final link = widget.ssh;
    if (link == null || link.closed || busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      fs ??= await link.client.sftp().timeout(const Duration(seconds: 12));
      if (!mounted) {
        fs?.close().ignore();
        return;
      }
      values = await Readings.sample(fs!).timeout(const Duration(seconds: 12));
    } catch (_) {
      error = '读取失败，请确认远端为 Linux 并允许 SFTP 访问 /proc。';
      auto = false;
      fs?.close().ignore();
      fs = null;
    } finally {
      if (mounted) {
        setState(() => busy = false);
        if (auto) timer = Timer(const Duration(seconds: 3), refresh);
      }
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    fs?.close().ignore();
    super.dispose();
  }

  Widget metric(String title, double val, Color color) {
    final fraction = val.clamp(0.0, 1.0);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 9),
      child: Column(
        children: [
          Row(
            children: [
              Text(title, style: context.text.titleMedium),
              const Spacer(),
              Text(
                '${(fraction * 100).toStringAsFixed(1)} %',
                style: context.text.titleSmall?.copyWith(color: color),
              ),
            ],
          ),
          const SizedBox(height: 8),
          LinearProgressIndicator(
            value: fraction,
            color: color,
            minHeight: 7,
            borderRadius: BorderRadius.circular(10),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final v = values;
    final c = context.cet;
    if (widget.ssh == null || widget.ssh!.closed) {
      return const InlineAlert('先连接一台 Linux SSH 主机。');
    }
    return ListView(
      children: [
        const InlineAlert('通过 SFTP 读取 Linux /proc 与当前文件系统。离开面板即停止刷新。'),
        Wrap(
          spacing: 10,
          children: [
            FilledButton.icon(
              onPressed: busy || auto ? null : refresh,
              icon: const Icon(Icons.refresh_rounded, size: 16),
              label: Text(busy ? '采样中' : '立即采样'),
            ),
            FilterChip(
              selected: auto,
              label: const Text('自动刷新'),
              onSelected: (v) {
                setState(() => auto = v);
                timer?.cancel();
                if (v) refresh();
              },
            ),
          ],
        ),
        if (error != null) InlineAlert(error!),
        if (v != null) ...[
          metric('CPU', v.cpu, c.brand),
          metric('内存', v.memory, c.series[1]),
          if (v.disk != null) metric('磁盘', v.disk!, c.good),
          DetailTile(
            '接收 · ${(v.rx / 1024).toStringAsFixed(1)} KiB/s',
            '发送 · ${(v.tx / 1024).toStringAsFixed(1)} KiB/s',
            Icons.swap_vert_rounded,
          ),
        ],
      ],
    );
  }
}
