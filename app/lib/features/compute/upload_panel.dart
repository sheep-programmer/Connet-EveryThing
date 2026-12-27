// GUI 侧真实二进制上传：流式读取本机文件、增量计算 BLAKE3、按后端分块大小逐批提交。
// 两遍都只占用当前窗口的内存，因此上限 1 GiB 的文件也不需要整份进内存。
// 后端负责暂存、校验与创建型发布；本组件只负责把字节安全地推过去。

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../core/blake3.dart';
import '../../core/live_operations.dart';
import '../../core/protocol.dart';
import '../../design/tokens.dart';
import '../../design/widgets/term.dart';
import 'transfer_record.dart';

/// 计算 BLAKE3 时的读取块大小：与一个上传窗口同量级，避免为整文件申请缓冲。
const int _digestBytes = 1024 * 1024;

/// 上传源文件的只读句柄。面板顺序读两遍（先算 BLAKE3，再逐批取块），
/// 因此任意大小的文件都不必进内存，只有当前窗口在内存里。
abstract class UploadSource {
  /// 读取至多 [length] 字节；已到文件尾时返回空列表。
  Future<Uint8List> read(int length);

  /// 回到文件开头，供第二遍上传复用同一句柄。
  Future<void> rewind();

  Future<void> close();
}

/// 打开本机文件作为上传源。
Future<UploadSource> openLocalUploadSource(String path) async =>
    _FileUploadSource(await File(path).open());

class _FileUploadSource implements UploadSource {
  _FileUploadSource(this._file);

  final RandomAccessFile _file;
  bool _closed = false;

  @override
  Future<Uint8List> read(int length) => _file.read(length);

  @override
  Future<void> rewind() => _file.setPosition(0);

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _file.close();
  }
}

enum UploadStage { hashing, uploading, completing }

enum UploadStatus { completed, cancelled, failed }

class UploadResult {
  const UploadResult(
    this.status, {
    this.error,
    this.transferId,
    this.failedDuring,
    this.sent = 0,
    this.total = 0,
  });

  final UploadStatus status;
  final String? error, transferId;
  final UploadStage? failedDuring;
  final int sent, total;
  bool get completed => status == UploadStatus.completed;
}

String uploadPodFailure(CmdResult result) => switch (result.errorCode) {
  'forbidden' || 'unauthorized' => '当前凭据无权向该 Pod 上传文件。',
  'unsafe_location' => '目标路径不安全，请使用 Pod 内相对路径。',
  'conflict' => '目标文件已存在，上传不会覆盖。',
  'too_large' => '文件超过单文件上限。',
  'offline' || 'transport' => '节点连接不可用，未完成的部分不会自动重试。',
  _ => result.errorMessage ?? '上传失败。',
};

/// 把本机 [localPath] 上传到 Pod 内 [remotePath]：先流式算 BLAKE3，再按后端
/// 通告的分块与在途窗口逐批写入，最后提交校验。传输页和终端文件面板共用这
/// 一段，界面只负责路径、进度和取消。
Future<UploadResult> uploadPodFile({
  required LiveOperations operations,
  required String podId,
  required String localPath,
  required String remotePath,
  int chunkBytes = 65536,
  int chunksPerRequest = 1,
  int maxFileBytes = 1 << 30,
  int writeAheadBytes = 0,
  int expiresSeconds = 3600,
  bool Function()? cancelled,
  void Function(UploadStage stage, int sent, int total)? onProgress,
  void Function(String transferId)? onStarted,
  Future<UploadSource> Function(String path)? openSource,
  Future<int> Function(String path)? fileSize,
}) async {
  bool stop() => cancelled?.call() ?? false;
  final remote = remotePath.trim();
  if (remote.isEmpty || remote.startsWith('/') || remote.contains('..')) {
    return const UploadResult(
      UploadStatus.failed,
      error: '目标路径必须是 Pod 内相对路径，且不能包含 ..。',
    );
  }
  if (expiresSeconds < 60 || expiresSeconds > 86400) {
    return const UploadResult(
      UploadStatus.failed,
      error: '有效期需在 60–86400 秒之间。',
    );
  }
  final chunk = chunkBytes < 1 ? 65536 : chunkBytes;
  final perRequest = chunksPerRequest < 1 ? 1 : chunksPerRequest;

  int size;
  try {
    size = await (fileSize ?? _localFileSize)(localPath);
  } catch (_) {
    return UploadResult(UploadStatus.failed, error: '无法读取源文件：$localPath');
  }
  if (stop()) return const UploadResult(UploadStatus.cancelled);
  if (size < 0) {
    return const UploadResult(UploadStatus.failed, error: '源路径不是普通文件。');
  }
  if (size > maxFileBytes) {
    return UploadResult(
      UploadStatus.failed,
      error: '文件超过单文件上限 ${transferBytes(maxFileBytes)}。',
    );
  }
  onProgress?.call(UploadStage.hashing, 0, size);

  final UploadSource source;
  try {
    source = await (openSource ?? openLocalUploadSource)(localPath);
  } catch (_) {
    return UploadResult(UploadStatus.failed, error: '无法读取源文件：$localPath');
  }

  try {
    final hasher = Blake3Hasher();
    var hashed = 0;
    try {
      while (hashed < size) {
        final block = await source.read(math.min(_digestBytes, size - hashed));
        if (block.isEmpty) break;
        hashed += block.length;
        hasher.update(block);
      }
      // 多读一个字节：刚读完 size 字节却还有内容，说明文件已经变了。
      final grew = hashed == size && (await source.read(1)).isNotEmpty;
      if (stop()) return const UploadResult(UploadStatus.cancelled);
      if (hashed != size || grew) {
        return const UploadResult(UploadStatus.failed, error: '源文件在上传前发生变化。');
      }
    } catch (_) {
      return const UploadResult(UploadStatus.failed, error: '读取源文件失败。');
    }
    final blake3 = hasher
        .digest()
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();

    CmdResult begin;
    try {
      begin = await operations.execute({
        'type': 'begin_upload',
        'pod_id': podId,
        'path': remote,
        'size_bytes': size,
        'blake3': blake3,
        'expires_s': expiresSeconds,
      });
    } catch (_) {
      return const UploadResult(UploadStatus.failed, error: '开始上传失败，请检查连接。');
    }
    if (stop()) return const UploadResult(UploadStatus.cancelled);
    if (!begin.ok) {
      return UploadResult(UploadStatus.failed, error: uploadPodFailure(begin));
    }
    final transferId = (begin.data as Map)['id'] as String?;
    if (transferId == null || transferId.isEmpty) {
      return const UploadResult(UploadStatus.failed, error: '后端未返回传输 ID。');
    }
    onStarted?.call(transferId);
    onProgress?.call(UploadStage.uploading, 0, size);

    try {
      await source.rewind();
    } catch (_) {
      return UploadResult(
        UploadStatus.failed,
        error: '读取源文件失败。',
        transferId: transferId,
      );
    }

    var offset = 0;
    try {
      // 在途批数由后端通告决定：允许超前写入的对端才收乱序批次，一次发一个
      // 往返窗口的批次；否则退回一次一批、等确认再发的顺序写入。确认值始终是
      // 后端已 fsync 的连续前缀，因此进度只按确认推进，超前部分不算完成。
      final batchBytes = perRequest * chunk;
      final inFlight = writeAheadBytes <= 0
          ? 1
          : (writeAheadBytes ~/ batchBytes).clamp(1, 8);
      var frontier = offset;
      while (offset < size || frontier < size) {
        if (stop()) {
          return UploadResult(UploadStatus.cancelled, transferId: transferId);
        }
        final pending = <Future<CmdResult>>[];
        while (pending.length < inFlight && offset < size) {
          final start = offset;
          final span = math.min(batchBytes, size - offset);
          Uint8List bytes;
          try {
            bytes = await source.read(span);
          } catch (_) {
            return UploadResult(
              UploadStatus.failed,
              error: '读取源文件失败。',
              transferId: transferId,
            );
          }
          if (stop()) {
            return UploadResult(UploadStatus.cancelled, transferId: transferId);
          }
          if (bytes.length != span) {
            return UploadResult(
              UploadStatus.failed,
              error: '源文件在上传前发生变化。',
              transferId: transferId,
            );
          }
          final encoded = <String>[
            for (var at = 0; at < span; at += chunk)
              base64Encode(
                Uint8List.sublistView(bytes, at, math.min(at + chunk, span)),
              ),
          ];
          offset = start + span;
          pending.add(
            operations.execute(
              encoded.length == 1
                  ? {
                      'type': 'write_upload_chunk',
                      'pod_id': podId,
                      'transfer_id': transferId,
                      'offset': start,
                      'data_base64': encoded.single,
                    }
                  : {
                      'type': 'write_upload_chunks',
                      'pod_id': podId,
                      'transfer_id': transferId,
                      'offset': start,
                      'data_base64': encoded,
                    },
            ),
          );
        }
        for (final ack in await Future.wait(pending)) {
          if (stop()) {
            return UploadResult(UploadStatus.cancelled, transferId: transferId);
          }
          if (!ack.ok) {
            return UploadResult(
              UploadStatus.failed,
              error: uploadPodFailure(ack),
              transferId: transferId,
              failedDuring: UploadStage.uploading,
              sent: frontier,
              total: size,
            );
          }
          final received = (ack.data as Map)['received_bytes'];
          if (received is int) frontier = math.max(frontier, received);
        }
        onProgress?.call(UploadStage.uploading, frontier, size);
      }
      offset = frontier;
    } catch (_) {
      return UploadResult(
        UploadStatus.failed,
        error: '上传过程中连接中断',
        transferId: transferId,
        failedDuring: UploadStage.uploading,
        sent: offset,
        total: size,
      );
    }
    if (stop()) {
      return UploadResult(UploadStatus.cancelled, transferId: transferId);
    }
    if (offset != size) {
      return UploadResult(
        UploadStatus.failed,
        error: '上传字节不完整（$offset / $size）。',
        transferId: transferId,
        sent: offset,
        total: size,
      );
    }

    onProgress?.call(UploadStage.completing, size, size);
    CmdResult settle;
    try {
      settle = await operations.execute({
        'type': 'complete_upload',
        'pod_id': podId,
        'transfer_id': transferId,
      });
    } catch (_) {
      return UploadResult(
        UploadStatus.failed,
        error: '提交失败，请检查连接。',
        transferId: transferId,
        sent: size,
        total: size,
      );
    }
    if (stop()) {
      return UploadResult(UploadStatus.cancelled, transferId: transferId);
    }
    if (!settle.ok) {
      return UploadResult(
        UploadStatus.failed,
        error: uploadPodFailure(settle),
        transferId: transferId,
        failedDuring: UploadStage.completing,
        sent: size,
        total: size,
      );
    }
    return UploadResult(
      UploadStatus.completed,
      transferId: transferId,
      sent: size,
      total: size,
    );
  } finally {
    await source.close();
  }
}

Future<int> _localFileSize(String path) async => (await File(path).stat()).size;

class UploadPanel extends StatefulWidget {
  const UploadPanel({
    super.key,
    required this.podId,
    required this.nodeId,
    required this.operations,
    required this.chunkBytes,
    required this.maxFileBytes,
    this.chunksPerRequest = 1,
    this.writeAheadBytes = 0,
    this.online = true,
    this.onCompleted,
    this.openSource,
    this.fileSize,
  });

  final String podId, nodeId;
  final LiveOperations operations;
  final int chunkBytes, maxFileBytes;

  /// 一个请求可携带的分块数，由后端 `transfers` 列表通告；1 表示逐块请求。
  final int chunksPerRequest;

  /// 上传可越过已确认 offset 的字节数（后端通告）。0 表示对端只接受顺序写入，
  /// 于是保持一次一批、等确认再发的旧节奏。
  final int writeAheadBytes;
  final bool online;
  final Future<void> Function()? onCompleted;

  /// 测试注入：打开源文件句柄。默认打开本机文件。
  final Future<UploadSource> Function(String path)? openSource;

  /// 测试注入：返回源文件字节数。默认查询本机文件。
  final Future<int> Function(String path)? fileSize;

  @override
  State<UploadPanel> createState() => _UploadPanelState();
}

class _UploadPanelState extends State<UploadPanel> {
  final _source = TextEditingController();
  final _target = TextEditingController();
  final _expires = TextEditingController(text: '3600');

  bool _expanded = false;
  bool _busy = false;
  String? _stage, _error, _transferId;
  int _sent = 0, _total = 0;
  bool _cancelled = false;

  bool get _permitted =>
      widget.online &&
      widget.operations.accessFor(widget.nodeId).canUsePod(widget.podId);

  @override
  void dispose() {
    _source.dispose();
    _target.dispose();
    _expires.dispose();
    super.dispose();
  }

  Future<void> _cancel() async {
    if (!_busy || _transferId == null) return;
    setState(() => _cancelled = true);
    // 后端取消与当前分块写入可能竞争；结果以服务端返回为准。
    final result = await widget.operations.execute({
      'type': 'abort_upload',
      'pod_id': widget.podId,
      'transfer_id': _transferId,
    });
    if (!mounted) return;
    setState(() {
      _stage = result.ok ? '已取消上传。' : '取消请求未确认，请刷新传输记录。';
    });
  }

  Future<void> _start() async {
    if (_busy || !_permitted) return;
    final sourcePath = _source.text.trim();
    final targetPath = _target.text.trim();
    final expires = int.tryParse(_expires.text.trim());
    setState(() {
      _error = null;
      _stage = null;
      _transferId = null;
      _sent = 0;
      _total = 0;
      _cancelled = false;
    });
    if (sourcePath.isEmpty || targetPath.isEmpty) {
      setState(() => _error = '请填写本机源文件路径与 Pod 内目标路径。');
      return;
    }
    if (expires == null || expires < 60 || expires > 86400) {
      setState(() => _error = '有效期需在 60–86400 秒之间。');
      return;
    }
    if (targetPath.startsWith('/') || targetPath.contains('..')) {
      setState(() => _error = '目标路径必须是 Pod 内相对路径，且不能包含 ..。');
      return;
    }
    setState(() {
      _busy = true;
      _stage = '正在计算 BLAKE3…';
    });

    final generation = ++_generation;
    bool stale() => !mounted || generation != _generation;
    final result = await uploadPodFile(
      operations: widget.operations,
      podId: widget.podId,
      localPath: sourcePath,
      remotePath: targetPath,
      chunkBytes: widget.chunkBytes,
      chunksPerRequest: widget.chunksPerRequest,
      maxFileBytes: widget.maxFileBytes,
      writeAheadBytes: widget.writeAheadBytes,
      expiresSeconds: expires,
      cancelled: () => _cancelled || stale(),
      openSource: widget.openSource,
      fileSize: widget.fileSize,
      onStarted: (id) {
        if (!stale()) setState(() => _transferId = id);
      },
      onProgress: (stage, sent, total) {
        if (stale()) return;
        setState(() {
          _sent = sent;
          _total = total;
          _stage = switch (stage) {
            UploadStage.hashing => '正在计算 BLAKE3…',
            UploadStage.uploading => '正在上传分块…',
            UploadStage.completing => '正在提交校验…',
          };
        });
      },
    );
    if (stale()) return;
    final id = result.transferId;
    setState(() {
      _sent = result.sent;
      _total = result.total;
      switch (result.status) {
        case UploadStatus.completed:
          _busy = false;
          _stage = '上传完成：$targetPath';
          _source.clear();
          _target.clear();
        case UploadStatus.cancelled:
          _busy = false;
          _stage = _cancelled ? '已取消上传。' : null;
        case UploadStatus.failed:
          _busy = false;
          _error = result.error;
          if (id != null && result.failedDuring == UploadStage.completing) {
            _stage = '提交失败；记录 $id 仍有效，可由 CLI 续传。';
          } else if (id != null &&
              result.failedDuring == UploadStage.uploading) {
            _stage = result.error == '上传过程中连接中断'
                ? '上传过程中连接中断；记录 $id 仍有效，可由 CLI 续传。'
                : '上传中断；记录 $id 仍有效，可由 CLI 续传。';
          }
      }
    });
    if (result.completed) {
      await widget.onCompleted?.call();
    }
  }

  int _generation = 0;

  @override
  Widget build(BuildContext context) {
    if (!_permitted) return const SizedBox.shrink();
    if (!_expanded) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Divider(height: 28),
          Align(
            alignment: Alignment.centerLeft,
            child: TermAction(
              '上传文件 · UPLOAD',
              key: const ValueKey('upload-expand'),
              onTap: () => setState(() => _expanded = true),
            ),
          ),
        ],
      );
    }
    final progress = _total == 0 ? 0.0 : _sent / _total;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: 28),
        Row(
          children: [
            Text('上传文件 · UPLOAD', style: context.text.titleSmall),
            const Spacer(),
            if (!_busy)
              TermAction(
                '收起',
                key: const ValueKey('upload-collapse'),
                onTap: () => setState(() => _expanded = false),
              ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          '从本机读取文件并上传到 Pod 内相对路径。单文件上限 ${transferBytes(widget.maxFileBytes)}，'
          '分块 ${transferBytes(widget.chunkBytes)}；目标已存在时不会覆盖。',
          style: context.text.bodySmall,
        ),
        const SizedBox(height: 10),
        TextField(
          key: const ValueKey('upload-source'),
          controller: _source,
          enabled: !_busy,
          decoration: const InputDecoration(
            labelText: '本机源文件绝对路径',
            hintText: '/Users/you/data.bin',
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          key: const ValueKey('upload-target'),
          controller: _target,
          enabled: !_busy,
          decoration: const InputDecoration(
            labelText: 'Pod 内目标相对路径',
            hintText: 'inputs/data.bin',
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          key: const ValueKey('upload-expires'),
          controller: _expires,
          enabled: !_busy,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(
            labelText: '记录有效期（秒）',
            hintText: '3600',
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            TermAction(
              _busy ? '上传中…' : '开始上传',
              key: const ValueKey('upload-start'),
              onTap: _busy ? null : _start,
            ),
            const SizedBox(width: 12),
            if (_busy && _transferId != null)
              TermAction(
                '取消上传',
                key: const ValueKey('upload-cancel'),
                tone: ActionTone.danger,
                onTap: _cancel,
              ),
          ],
        ),
        if (_stage != null) ...[
          const SizedBox(height: 10),
          Text(_stage!, style: context.text.bodySmall),
        ],
        if (_error != null) ...[
          const SizedBox(height: 6),
          Text(_error!, style: TextStyle(color: context.cet.critical)),
        ],
        if (_total > 0 && (_busy || _sent > 0)) ...[
          const SizedBox(height: 8),
          LinearProgressIndicator(
            key: const ValueKey('upload-progress'),
            value: progress.clamp(0.0, 1.0),
            minHeight: 3,
            semanticsLabel: '已上传 $_sent / $_total 字节',
          ),
          const SizedBox(height: 4),
          Text(
            '已上传 ${transferBytes(_sent)} / ${transferBytes(_total)}',
            style: context.text.bodySmall,
          ),
        ],
      ],
    );
  }
}
