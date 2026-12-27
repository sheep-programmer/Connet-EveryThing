import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/live_operations.dart';
import '../../data/mesh_repository.dart';
import '../../data/models.dart';
import '../../design/tokens.dart';
import '../../services/temporary_link.dart';
import 'download_panel.dart';
import 'transfer_record.dart';

bool get desktopHost =>
    Platform.isMacOS || Platform.isWindows || Platform.isLinux;

class _Buffer implements DownloadSink {
  final bytes = BytesBuilder(copy: false);
  @override
  int get existing => 0;
  @override
  Future<Uint8List> readAt(int offset, int length) => throw StateError('无断点');
  @override
  Future<void> append(List<int> part) async {
    if (bytes.length + part.length > TemporaryLink.maxBytes) {
      throw const LinkFailure('文件超过 8 MiB。');
    }
    bytes.add(part);
  }

  @override
  Future<void> publish() async {}
  @override
  Future<void> discard() async => bytes.clear();
  @override
  Future<void> close() async {}
}

bool canPublish(MeshRepository repo, Pod pod) {
  final node = repo.nodeById(pod.nodeId);
  final current = repo.podById(pod.id);
  return desktopHost &&
      repo.live != null &&
      repo.sharingEnabled &&
      node != null &&
      node.online &&
      node.isSelf &&
      repo.manages(node.id) &&
      current != null &&
      current.state != PodState.paused;
}

/// Reuse the Pod downloader's chunk, length and digest checks. No arbitrary
/// paths from HTTP, no writable temporary file, no sharing of a remote tenant.
Future<TemporaryLink> sharePodFile(
  MeshRepository repo,
  Pod pod,
  String path,
  Duration ttl, {
  required bool Function() cancelled,
  bool public = true,
}) async {
  if (!canPublish(repo, pod)) throw const LinkFailure('仅限本机所有者在共享开启时使用。');
  final ops = repo.live!;
  final buffer = _Buffer();
  String? digest;
  final result = await downloadPodFile(
    operations: ops,
    podId: pod.id,
    remotePath: path,
    target: 'memory',
    cancelled: cancelled,
    maxFileBytes: TemporaryLink.maxBytes,
    openSink: (_, meta) async {
      digest = meta['blake3'] as String;
      return buffer;
    },
  );
  if (!result.completed || cancelled()) {
    throw LinkFailure(result.error ?? '已取消。');
  }
  final data = buffer.bytes.takeBytes();
  Future<bool> check() async {
    if (cancelled() || !canPublish(repo, pod)) return false;
    final meta = await ops.query({
      'type': 'file_info',
      'path': path,
      'pod_id': pod.id,
    });
    return meta.ok &&
        meta.data is Map &&
        (meta.data as Map)['blake3'] == digest &&
        (meta.data as Map)['size_bytes'] == data.length &&
        canPublish(repo, pod) &&
        !cancelled();
  }

  return TemporaryLink.open(
    data: data,
    name: path.split('/').last,
    lifetime: ttl,
    allowed: check,
    cancelled: cancelled,
    public: public,
  );
}

class ShareFileDialog extends StatefulWidget {
  const ShareFileDialog({
    super.key,
    required this.repo,
    required this.pod,
    required this.path,
    required this.size,
  });
  final MeshRepository repo;
  final Pod pod;
  final String path;
  final int size;
  @override
  State<ShareFileDialog> createState() => _ShareFileDialogState();
}

class _ShareFileDialogState extends State<ShareFileDialog> {
  int minutes = 5;
  bool busy = false, copied = false, revoked = false;
  String? error;
  TemporaryLink? link;
  Timer? tick;
  @override
  void initState() {
    super.initState();
    widget.repo.addListener(_check);
  }

  void _check() {
    if (!revoked && !canPublish(widget.repo, widget.pod)) {
      revoked = true;
      unawaited(link?.close());
      if (mounted) setState(() {});
    }
  }

  @override
  void dispose() {
    revoked = true;
    widget.repo.removeListener(_check);
    tick?.cancel();
    unawaited(link?.close());
    super.dispose();
  }

  Future<void> create() async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final active = await sharePodFile(
        widget.repo,
        widget.pod,
        widget.path,
        Duration(minutes: minutes),
        cancelled: () => revoked || !mounted,
      );
      if (revoked || !mounted) {
        await active.close();
        return;
      }
      link = active;
      tick = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (active.closed) timer.cancel();
        if (mounted) setState(() {});
      });
    } on LinkFailure catch (e) {
      error = e.message;
    } catch (_) {
      error = '分享失败，请检查本机文件、隧道程序和网络。';
    }
    if (mounted) setState(() => busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final active = link;
    final done = active?.claimed == true;
    final closed = revoked || active?.closed == true;
    final seconds = active?.remaining.inSeconds ?? 0;
    final state = done
        ? '领取已锁定'
        : closed
        ? '链接已关闭'
        : busy
        ? '正在校验文件并连接…'
        : active == null
        ? '一次性公网链接'
        : '等待领取';
    final filename = widget.path.split('/').last;
    return Dialog(
      insetPadding: const EdgeInsets.all(14),
      backgroundColor: c.surfaceRaised,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 490),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(22),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  CircleAvatar(
                    foregroundColor: c.brand,
                    backgroundColor: c.brandSoft,
                    child: Icon(done ? Icons.check : Icons.link_rounded),
                  ),
                  const SizedBox(width: 12),
                  Expanded(child: Text(state, style: context.text.titleLarge)),
                ],
              ),
              const SizedBox(height: 18),
              DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(15),
                  color: c.surfaceSunken,
                  border: Border.all(color: c.borderSubtle),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Row(
                    children: [
                      Icon(
                        Icons.description_outlined,
                        size: 28,
                        color: c.brand,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              filename,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: context.text.titleMedium,
                            ),
                            Text(
                              '${transferBytes(widget.size)}  ·  ${widget.pod.name}',
                              style: context.text.bodySmall,
                            ),
                          ],
                        ),
                      ),
                      Icon(Icons.lock_outline_rounded, color: c.good, size: 18),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
              if (active == null && !busy && !closed)
                SegmentedButton<int>(
                  segments: [
                    for (final n in [5, 15, 30])
                      ButtonSegment(value: n, label: Text('$n 分钟')),
                  ],
                  selected: {minutes},
                  onSelectionChanged: (v) => setState(() => minutes = v.single),
                ),
              if (busy) const LinearProgressIndicator(),
              if (active != null && !closed && !done) ...[
                LinearProgressIndicator(
                  value: seconds / (minutes * 60),
                  borderRadius: BorderRadius.circular(10),
                  minHeight: 6,
                ),
                const SizedBox(height: 10),
                Text(
                  '${active.link.host}  ·  ${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}',
                  style: context.text.bodySmall,
                ),
              ],
              const SizedBox(height: 14),
              Text(
                done
                    ? '已收到有效领取请求。接收方请检查文件是否下载完整。'
                    : closed
                    ? '如需再次分享，请重新生成链接。'
                    : '文件经 Cloudflare 临时隧道传输。任何持有完整链接的人均可领取一次，限 8 MiB。关闭窗口、暂停 Pod 或收回共享会终止链接。',
                style: context.text.bodyMedium?.copyWith(
                  color: c.textSecondary,
                  height: 1.6,
                ),
              ),
              if (error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Text(error!, style: TextStyle(color: c.critical)),
                ),
              const SizedBox(height: 20),
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    icon: const Icon(Icons.close, size: 18),
                    label: Text(
                      active == null || closed || done ? '关闭' : '撤销链接',
                    ),
                    onPressed: () => Navigator.pop(context),
                  ),
                  if (!busy && !closed && !done)
                    FilledButton.icon(
                      onPressed: active == null
                          ? create
                          : () async {
                              if (active.closed || active.claimed) return;
                              await Clipboard.setData(
                                ClipboardData(text: active.link.toString()),
                              );
                              if (mounted) setState(() => copied = true);
                            },
                      icon: Icon(
                        active == null
                            ? Icons.public
                            : copied
                            ? Icons.check_rounded
                            : Icons.copy_rounded,
                        size: 18,
                      ),
                      label: Text(
                        active == null
                            ? '生成临时链接'
                            : copied
                            ? '已复制'
                            : '复制链接',
                      ),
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
