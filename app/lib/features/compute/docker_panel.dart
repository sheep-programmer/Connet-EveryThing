import 'dart:async';

import 'package:flutter/material.dart';

import '../../design/tokens.dart';
import '../../services/docker_host.dart';
import 'docker_job_dialog.dart';

class DockerPanel extends StatefulWidget {
  const DockerPanel({super.key});
  @override
  State<DockerPanel> createState() => _DockerPanelState();
}

class _DockerPanelState extends State<DockerPanel> {
  DockerHost? host;
  DockerSnapshot? snapshot;
  String? error, notice, working;
  bool loading = false, large = false;
  final verified = <String>{};
  Timer? timer;

  @override
  void initState() {
    super.initState();
    _refresh();
    timer = Timer.periodic(const Duration(seconds: 8), (_) {
      if (mounted &&
          ModalRoute.of(context)?.isCurrent == true &&
          snapshot?.containers.isNotEmpty == true &&
          error == null) {
        _refresh();
      }
    });
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh({
    String? task,
    Future<void> Function(DockerHost host)? run,
  }) async {
    if (loading) return;
    setState(() {
      loading = true;
      working = task;
      error = null;
      if (run != null) notice = null;
    });
    try {
      final engine = host ??= await DockerHost.connect();
      if (!mounted) return;
      if (run != null) await run(engine);
      if (!mounted) return;
      snapshot = await engine.snapshot();
      verified.removeWhere(
        (id) => !snapshot!.containers.any((s) => s.id == id),
      );
    } on DockerFailure catch (e) {
      error = e.message;
      host = null;
    } catch (_) {
      error = '无法读取 Docker 状态，请检查引擎、上下文和当前用户权限。';
      host = null;
    } finally {
      if (mounted) {
        setState(() {
          loading = false;
          working = null;
        });
      }
    }
  }

  Future<void> _stop(SandboxSample s) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('结束沙箱？'),
        content: Text('结束 ${s.shortId} 将移除容器与临时文件，无法恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('结束并移除'),
          ),
        ],
      ),
    );
    if (yes == true && mounted) {
      await _refresh(
        task: '正在结束沙箱',
        run: (engine) async {
          await engine.stop(s.id);
          notice = '沙箱已结束';
        },
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final snap = snapshot;
    final running = snap?.containers.where((s) => s.running).length;
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 20),
      backgroundColor: c.surfaceBase,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 890, maxHeight: 760),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 10, 10),
              child: Row(
                children: [
                  Icon(Icons.layers_rounded, color: c.brand),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'Docker 沙箱',
                      style: context.text.titleLarge,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    tooltip: '刷新容器',
                    onPressed: loading ? null : () => _refresh(),
                    icon: const Icon(Icons.refresh_rounded),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
            ),
            if (loading)
              const LinearProgressIndicator(minHeight: 2)
            else
              const SizedBox(height: 2),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Container(
                      clipBehavior: Clip.antiAlias,
                      decoration: BoxDecoration(
                        color: c.brandSoft,
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: LayoutBuilder(
                        builder: (_, box) => Stack(
                          children: [
                            Padding(
                              padding: const EdgeInsets.all(18),
                              child: SizedBox(
                                width: box.maxWidth * .6,
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Container(
                                          width: 7,
                                          height: 7,
                                          decoration: BoxDecoration(
                                            shape: BoxShape.circle,
                                            color: error != null
                                                ? const Color(0xffffb97b)
                                                : snap == null
                                                ? Colors.white60
                                                : const Color(0xff4ce3bc),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Flexible(
                                          child: Text(
                                            snap == null
                                                ? '本机引擎'
                                                : 'DOCKER  /  ${snap.version}',
                                            style: context.text.labelMedium
                                                ?.copyWith(
                                                  color: c.textSecondary,
                                                  letterSpacing: 1.2,
                                                ),
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 15),
                                    Text(
                                      running == null ? '—' : '$running',
                                      style: TextStyle(
                                        fontSize: 46,
                                        color: c.textPrimary,
                                        fontWeight: FontWeight.w600,
                                        height: 1.05,
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      error != null
                                          ? '上次读取 · 数据已暂停'
                                          : '正在运行的 CET 沙箱',
                                      style: context.text.bodyMedium?.copyWith(
                                        color: c.textSecondary,
                                      ),
                                    ),
                                    const SizedBox(height: 8),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: c.surfaceRaised,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: c.borderSubtle),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(
                                Icons.shield_outlined,
                                color: c.good,
                                size: 19,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  '临时隔离环境',
                                  style: context.text.titleMedium,
                                ),
                              ),
                              Text(
                                DockerHost.image,
                                style: context.text.bodySmall,
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Text(
                            '无网络，根目录只读。临时目录 16 MiB，最多 32 个进程。脚本在独立容器执行，常驻沙箱 15 分钟后自动移除。',
                            style: context.text.bodyMedium?.copyWith(
                              color: c.textSecondary,
                              height: 1.5,
                            ),
                          ),
                          const SizedBox(height: 12),
                          Wrap(
                            crossAxisAlignment: WrapCrossAlignment.center,
                            spacing: 9,
                            runSpacing: 8,
                            children: [
                              for (final v in [false, true])
                                ChoiceChip(
                                  label: Text(
                                    v ? '1 核 · 256 MiB' : '0.5 核 · 64 MiB',
                                  ),
                                  selected: large == v,
                                  onSelected: loading
                                      ? null
                                      : (_) => setState(() => large = v),
                                ),
                              FilledButton.icon(
                                key: const ValueKey('docker-job'),
                                icon: const Icon(
                                  Icons.terminal_rounded,
                                  size: 18,
                                ),
                                label: const Text('运行脚本'),
                                onPressed:
                                    loading || host == null || snap == null
                                    ? null
                                    : () => showDialog<void>(
                                        context: context,
                                        barrierDismissible: false,
                                        builder: (_) => DockerJobDialog(
                                          host: host!,
                                          large: large,
                                        ),
                                      ),
                              ),
                              OutlinedButton.icon(
                                key: const ValueKey('docker-start'),
                                icon: const Icon(
                                  Icons.play_arrow_rounded,
                                  size: 19,
                                ),
                                label: const Text('启动沙箱'),
                                onPressed: loading || snap == null
                                    ? null
                                    : () => _refresh(
                                        task: '正在启动沙箱',
                                        run: (engine) async {
                                          await engine.launch(large: large);
                                          notice = '已启动 · 关闭面板后沙箱仍按时限运行';
                                        },
                                      ),
                              ),
                              OutlinedButton.icon(
                                icon: const Icon(
                                  Icons.download_outlined,
                                  size: 17,
                                ),
                                label: const Text('拉取镜像'),
                                onPressed: loading || snap == null
                                    ? null
                                    : () => _refresh(
                                        task: '正在拉取镜像',
                                        run: (engine) async {
                                          await engine.pull();
                                          notice = '本机镜像已就绪';
                                        },
                                      ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    if (error != null ||
                        notice != null ||
                        working != null ||
                        snap?.statsAvailable == false)
                      Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: Row(
                          children: [
                            Icon(
                              error != null
                                  ? Icons.warning_amber_rounded
                                  : Icons.info_outline_rounded,
                              size: 18,
                              color: error != null ? c.warning : c.brand,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                error ??
                                    working ??
                                    (snap?.statsAvailable == false
                                        ? '部分资源读数暂不可用'
                                        : notice ?? ''),
                                style: context.text.bodyMedium,
                              ),
                            ),
                          ],
                        ),
                      ),
                    if (snap != null && snap.containers.isEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(4, 20, 4, 6),
                        child: Row(
                          children: [
                            Icon(
                              Icons.inventory_2_outlined,
                              color: c.textMuted,
                              size: 20,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                '没有正在运行的沙箱。这里只列出带 CET 隔离标签的本机容器。',
                                style: context.text.bodySmall,
                              ),
                            ),
                          ],
                        ),
                      ),
                    for (final s
                        in snap?.containers ?? const <SandboxSample>[]) ...[
                      const SizedBox(height: 12),
                      _Instance(
                        sample: s,
                        verified: verified.contains(s.id),
                        onStop: loading ? null : () => _stop(s),
                        onVerify: loading || !s.isolated || !s.running
                            ? null
                            : () => _refresh(
                                task: '正在检查隔离和临时目录',
                                run: (engine) async {
                                  await engine.verify(s.id);
                                  verified.add(s.id);
                                  notice =
                                      '自检通过 · 无外网接口，根目录只读，已写入并清理 1 MiB 临时文件';
                                },
                              ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Instance extends StatelessWidget {
  const _Instance({
    required this.sample,
    required this.verified,
    this.onStop,
    this.onVerify,
  });
  final SandboxSample sample;
  final bool verified;
  final VoidCallback? onStop, onVerify;
  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final s = sample;
    final tone = s.isolated ? c.good : c.warning;
    final cpu = s.cpuLimit <= 0 ? null : s.cpu;
    final ram = s.memoryLimit / (1 << 20);
    final values = [
      (
        'CPU',
        cpu == null
            ? '—'
            : '${(cpu / 100).toStringAsFixed(2)} / ${s.cpuLimit} 核',
        cpu == null ? null : cpu / 100 / s.cpuLimit,
        c.brand,
      ),
      (
        '内存',
        s.memory == null
            ? '—'
            : '${(s.memory! * ram / 100).toStringAsFixed(1)} / ${ram.round()} MiB',
        s.memory == null ? null : s.memory! / 100,
        c.good,
      ),
      (
        '进程',
        s.pids == null ? '—' : '${s.pids} / ${s.pidsLimit}',
        s.pids == null || s.pidsLimit <= 0 ? null : s.pids! / s.pidsLimit,
        c.series[3],
      ),
    ];
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: c.surfaceRaised,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 10,
            runSpacing: 8,
            children: [
              Icon(Icons.view_in_ar_rounded, color: c.brand),
              Text(s.shortId, style: context.text.titleMedium),
              Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  color: tone.withValues(alpha: .12),
                ),
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                child: Text(
                  s.isolated ? (verified ? '自检通过' : '隔离已配置') : '请核查隔离',
                  style: context.text.labelMedium?.copyWith(color: tone),
                ),
              ),
              Text(s.running ? '运行中' : '已停止', style: context.text.bodySmall),
            ],
          ),
          const SizedBox(height: 14),
          LayoutBuilder(
            builder: (_, box) {
              final w = box.maxWidth < 530
                  ? box.maxWidth
                  : (box.maxWidth - 28) / 3;
              return Wrap(
                spacing: 14,
                runSpacing: 10,
                children: [
                  for (final (title, value, fraction, color) in values)
                    SizedBox(
                      width: w,
                      child: Column(
                        children: [
                          Row(
                            children: [
                              Text(title, style: context.text.bodySmall),
                              const Spacer(),
                              Text(value, style: context.text.labelLarge),
                            ],
                          ),
                          const SizedBox(height: 6),
                          LinearProgressIndicator(
                            value: fraction?.clamp(0.0, 1.0) ?? 0,
                            minHeight: 5,
                            color: color,
                            backgroundColor: c.borderSubtle,
                            borderRadius: BorderRadius.circular(6),
                          ),
                        ],
                      ),
                    ),
                ],
              );
            },
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              OutlinedButton.icon(
                onPressed: onVerify,
                icon: const Icon(Icons.fact_check_outlined, size: 17),
                label: const Text('隔离自检'),
              ),
              TextButton.icon(
                onPressed: onStop,
                icon: const Icon(Icons.stop_circle_outlined, size: 17),
                label: const Text('结束沙箱'),
                style: TextButton.styleFrom(foregroundColor: c.critical),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
