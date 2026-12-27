// GUI 侧真实二进制下载：按后端协商的分块/批量读取，边读边写 `.part`，
// 校验完整文件的 BLAKE3 后以创建型方式发布到本机目标路径。
// 与上传面板对称：先折叠只留一个入口，展开后填 Pod 内路径与本机目标路径。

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

/// 下载的在途字节预算：一次并发几个请求由它折算，和 CLI 的本地窗口同量级。
const int _windowBytes = 4 * 1024 * 1024;

/// 读回 `.part` 已有前缀（续传重算哈希）时的读取块大小。
const int _digestBytes = 1024 * 1024;

/// 本机接收端：只顺序追加，续传前把已有前缀读回来重新哈希。
abstract class DownloadSink {
  /// 已有 `.part` 的字节数；新下载为 0。
  int get existing;

  Future<Uint8List> readAt(int offset, int length);

  Future<void> append(List<int> bytes);

  /// 校验通过后以创建型方式发布到最终路径；目标已存在时必须拒绝。
  Future<void> publish();

  /// 放弃这次下载：删除 `.part` 与本面板写的元数据。
  Future<void> discard();

  Future<void> close();
}

/// 目标路径本身的问题（已存在、目录缺失、残留 `.part` 属于别的下载）。
/// 消息直接展示给用户，因此写成可读中文。
class DownloadTargetException implements Exception {
  const DownloadTargetException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 打开本机目标文件作为下载接收端；存在同名 `.part` 时按元数据决定是否续传。
Future<DownloadSink> openLocalDownloadSink(
  String target,
  Map<String, Object?> meta,
) async {
  final file = File(target);
  final part = File('$target.part');
  final metaFile = File('$target.part.meta');
  if (target.isEmpty) {
    throw const DownloadTargetException('请填写本机目标绝对路径。');
  }
  if (await file.exists()) {
    throw const DownloadTargetException('目标文件已存在，下载不会覆盖。');
  }
  if (!await file.parent.exists()) {
    throw const DownloadTargetException('目标目录不存在，请先创建它。');
  }
  var existing = 0;
  if (await part.exists()) {
    // 只有元数据完全一致才续传：否则可能把别的文件的残留接在新文件前面。
    Map<Object?, Object?>? recorded;
    try {
      final raw = await metaFile.exists()
          ? await metaFile.readAsString()
          : null;
      final decoded = raw == null ? null : jsonDecode(raw);
      recorded = decoded is Map ? decoded : null;
    } on FormatException {
      recorded = null;
    }
    if (recorded == null || !_sameDownload(recorded, meta)) {
      throw const DownloadTargetException('同名 .part 属于另一次下载；请先删除它，或换一个目标路径。');
    }
    existing = await part.length();
    final size = meta['size_bytes'];
    if (size is int && existing > size) {
      throw const DownloadTargetException('.part 比远端文件还大；请删除它后重试。');
    }
  } else if (await metaFile.exists()) {
    await metaFile.delete();
  }
  await metaFile.writeAsString(jsonEncode(meta), flush: true);
  final handle = await part.open(mode: FileMode.append);
  return _FileSink(file, part, metaFile, existing, handle);
}

bool _sameDownload(Map<Object?, Object?> recorded, Map<String, Object?> meta) {
  for (final key in ['pod_id', 'path', 'size_bytes', 'blake3']) {
    if (recorded[key] != meta[key]) return false;
  }
  return true;
}

class _FileSink implements DownloadSink {
  _FileSink(this._file, this._part, this._meta, this.existing, this._handle);

  final File _file, _part, _meta;
  final RandomAccessFile _handle;
  bool _closed = false;

  @override
  final int existing;

  @override
  Future<Uint8List> readAt(int offset, int length) async {
    final handle = await _part.open();
    try {
      await handle.setPosition(offset);
      return await handle.read(length);
    } finally {
      await handle.close();
    }
  }

  @override
  Future<void> append(List<int> bytes) async {
    await _handle.writeFrom(bytes);
    await _handle.flush();
  }

  Future<void> _close() async {
    if (_closed) return;
    _closed = true;
    await _handle.close();
  }

  @override
  Future<void> close() => _close();

  @override
  Future<void> publish() async {
    await _close();
    // Dart 的 rename 在 Unix 上会静默覆盖，因此先确认目标仍然不存在。
    if (await _file.exists()) {
      throw const DownloadTargetException('目标文件在下载期间被创建，未覆盖。');
    }
    await _part.rename(_file.path);
    if (await _meta.exists()) await _meta.delete();
  }

  @override
  Future<void> discard() async {
    await _close();
    if (await _part.exists()) await _part.delete();
    if (await _meta.exists()) await _meta.delete();
  }
}

/// 下载结果：调用方据此决定提示文案（`.part` 保留位置由调用方拼）。
enum DownloadStatus { completed, cancelled, failed }

class DownloadResult {
  const DownloadResult(this.status, [this.error]);
  final DownloadStatus status;
  final String? error;

  bool get completed => status == DownloadStatus.completed;
}

/// 后端错误码 → 可读文案；传输面板与终端文件管理器共用。
String downloadPodFailure(CmdResult result) => switch (result.errorCode) {
  'forbidden' || 'unauthorized' => '当前凭据无权读取该 Pod 的文件。',
  'not_found' => 'Pod 内没有这个文件，请检查路径。',
  'invalid_argument' => '请求参数超出后端允许范围（偏移或分块大小）。',
  'unsafe_location' => '源路径不安全，请使用 Pod 内相对路径。',
  'too_large' => '文件超过单文件上限。',
  'offline' || 'transport' => '节点连接不可用，未完成的部分保留在 .part。',
  _ => result.errorMessage ?? '下载失败。',
};

/// 把 Pod 内的一个文件下载到本机 [target]：写 `<target>.part`、边写边算
/// BLAKE3、续传只请求剩余字节、校验通过后创建型发布。传输细节都在这里，
/// 界面只负责目标路径、进度与取消，因此传输面板与终端文件管理器行为一致。
Future<DownloadResult> downloadPodFile({
  required LiveOperations operations,
  required String podId,
  required String remotePath,
  required String target,
  int chunkBytes = 65536,
  int chunksPerRequest = 1,
  int maxFileBytes = 1 << 30,
  bool Function()? cancelled,
  void Function(int done, int total)? onProgress,
  Future<DownloadSink> Function(String target, Map<String, Object?> meta)?
  openSink,
}) async {
  bool stop() => cancelled?.call() ?? false;

  CmdResult info;
  try {
    info = await operations.query({
      'type': 'file_info',
      'pod_id': podId,
      'path': remotePath,
    });
  } catch (_) {
    return const DownloadResult(DownloadStatus.failed, '查询文件信息失败，请检查连接。');
  }
  if (stop()) return const DownloadResult(DownloadStatus.cancelled);
  if (!info.ok) {
    return DownloadResult(DownloadStatus.failed, downloadPodFailure(info));
  }
  final remote = info.data as Map;
  final size = remote['size_bytes'];
  final blake3 = remote['blake3'];
  if (size is! int || size < 0 || blake3 is! String || blake3.length != 64) {
    return const DownloadResult(DownloadStatus.failed, '后端返回的文件信息不完整。');
  }
  if (size > maxFileBytes) {
    return DownloadResult(
      DownloadStatus.failed,
      '文件超过单文件上限 ${transferBytes(maxFileBytes)}。',
    );
  }

  final DownloadSink sink;
  try {
    sink = await (openSink ?? openLocalDownloadSink)(target, {
      'pod_id': podId,
      'path': remotePath,
      'size_bytes': size,
      'blake3': blake3,
    });
  } on DownloadTargetException catch (error) {
    return DownloadResult(DownloadStatus.failed, error.message);
  } catch (_) {
    return DownloadResult(DownloadStatus.failed, '无法写入目标文件：$target');
  }

  final hasher = Blake3Hasher();
  try {
    if (stop()) return const DownloadResult(DownloadStatus.cancelled);
    // 续传时把已有前缀读回来重算哈希：整文件校验在最后统一做一次，
    // 因此不必为 `.part` 单独维护哈希状态。
    var done = 0;
    while (done < sink.existing) {
      final block = await sink.readAt(
        done,
        math.min(_digestBytes, sink.existing - done),
      );
      if (block.isEmpty) break;
      done += block.length;
      hasher.update(block);
    }
    if (stop()) return const DownloadResult(DownloadStatus.cancelled);
    if (done != sink.existing) {
      return const DownloadResult(
        DownloadStatus.failed,
        '无法读取已有的 .part，请删除它后重新下载。',
      );
    }
    onProgress?.call(done, size);

    // 分块与批量都来自对端通告；异常值退回保守的单块 64 KiB，避免除零或空请求。
    final chunk = chunkBytes < 1 ? 65536 : chunkBytes;
    final perRequest = chunksPerRequest < 1 ? 1 : chunksPerRequest;
    final window = (_windowBytes ~/ (chunk * perRequest)).clamp(1, 8);

    while (done < size) {
      if (stop()) return const DownloadResult(DownloadStatus.cancelled);
      final requests = <Future<CmdResult>>[];
      final starts = <int>[];
      final counts = <int>[];
      var next = done;
      while (requests.length < window && next < size) {
        final start = next;
        final count = math.min(perRequest, (size - start + chunk - 1) ~/ chunk);
        starts.add(start);
        counts.add(count);
        requests.add(
          operations.query(
            count == 1
                ? {
                    'type': 'read_file_chunk',
                    'pod_id': podId,
                    'path': remotePath,
                    'offset': start,
                    'limit': chunk,
                  }
                : {
                    'type': 'read_file_chunks',
                    'pod_id': podId,
                    'path': remotePath,
                    'offset': start,
                    'limit': chunk,
                    'count': count,
                  },
          ),
        );
        next += math.min(size - start, count * chunk);
      }

      final answers = await Future.wait(requests);
      if (stop()) return const DownloadResult(DownloadStatus.cancelled);
      for (var index = 0; index < answers.length; index++) {
        final answer = answers[index];
        if (!answer.ok) {
          return DownloadResult(
            DownloadStatus.failed,
            downloadPodFailure(answer),
          );
        }
        final reply = answer.data as Map;
        final parts = _parts(reply['data_base64']);
        final start = starts[index];
        final expected = math.min(size - start, counts[index] * chunk);
        final read = parts.fold<int>(0, (sum, part) => sum + part.length);
        if (reply['offset'] != start ||
            reply['size_bytes'] != size ||
            parts.length > counts[index] ||
            parts.any((part) => part.length > chunk) ||
            read != expected ||
            reply['eof'] != (start + read == size)) {
          return const DownloadResult(
            DownloadStatus.failed,
            '后端返回的分块与请求不符，已停止下载。',
          );
        }
        for (final part in parts) {
          hasher.update(part);
          await sink.append(part);
        }
        done = start + read;
      }
      onProgress?.call(done, size);
    }
    if (stop()) return const DownloadResult(DownloadStatus.cancelled);
    if (done != size) {
      return DownloadResult(DownloadStatus.failed, '下载字节不完整（$done / $size）。');
    }

    final digest = hasher
        .digest()
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    if (digest != blake3) {
      await sink.discard();
      return const DownloadResult(
        DownloadStatus.failed,
        '校验失败：内容与远端不一致，已删除 .part。',
      );
    }
    await sink.publish();
    return const DownloadResult(DownloadStatus.completed);
  } on DownloadTargetException catch (error) {
    return DownloadResult(DownloadStatus.failed, error.message);
  } catch (_) {
    return const DownloadResult(DownloadStatus.failed, '下载过程中连接中断');
  } finally {
    await sink.close();
  }
}

class DownloadPanel extends StatefulWidget {
  const DownloadPanel({
    super.key,
    required this.podId,
    required this.nodeId,
    required this.operations,
    required this.chunkBytes,
    required this.maxFileBytes,
    this.chunksPerRequest = 1,
    this.online = true,
    this.onCompleted,
    this.openSink,
  });

  final String podId, nodeId;
  final LiveOperations operations;
  final int chunkBytes, maxFileBytes;

  /// 一个应答可携带的分块数，由后端 `transfers` 列表通告；1 表示逐块请求。
  final int chunksPerRequest;
  final bool online;
  final Future<void> Function()? onCompleted;

  /// 测试注入：打开本机接收端。默认写真实文件并续传 `.part`。
  final Future<DownloadSink> Function(String target, Map<String, Object?> meta)?
  openSink;

  Future<DownloadSink> _open(String target, Map<String, Object?> meta) =>
      openSink?.call(target, meta) ?? openLocalDownloadSink(target, meta);

  @override
  State<DownloadPanel> createState() => _DownloadPanelState();
}

class _DownloadPanelState extends State<DownloadPanel> {
  final _source = TextEditingController();
  final _target = TextEditingController();

  bool _expanded = false;
  bool _busy = false;
  bool _cancelled = false;
  String? _stage, _error;
  int _sent = 0, _total = 0;

  bool get _permitted =>
      widget.online &&
      widget.operations.accessFor(widget.nodeId).canUsePod(widget.podId);

  @override
  void dispose() {
    _source.dispose();
    _target.dispose();
    super.dispose();
  }

  String _partialHint(String target) => '已写入的部分保留在 $target.part，可再次开始续传。';

  Future<void> _start() async {
    if (_busy || !_permitted) return;
    final podPath = _source.text.trim();
    final target = _target.text.trim();
    setState(() {
      _error = null;
      _stage = null;
      _sent = 0;
      _total = 0;
      _cancelled = false;
    });
    if (podPath.isEmpty || target.isEmpty) {
      setState(() => _error = '请填写 Pod 内源文件相对路径与本机目标绝对路径。');
      return;
    }
    if (podPath.startsWith('/') || podPath.contains('..')) {
      setState(() => _error = '源路径必须是 Pod 内相对路径，且不能包含 ..。');
      return;
    }

    // 从这里起的每次 await 之后都要确认本次运行仍然有效：面板可能已换 Pod、
    // 已被收起，或用户已经重新开始了一次下载。
    final generation = ++_generation;
    bool stale() => !mounted || generation != _generation;
    setState(() {
      _busy = true;
      _stage = '正在准备本机目标…';
    });

    final result = await downloadPodFile(
      operations: widget.operations,
      podId: widget.podId,
      remotePath: podPath,
      target: target,
      chunkBytes: widget.chunkBytes,
      chunksPerRequest: widget.chunksPerRequest,
      maxFileBytes: widget.maxFileBytes,
      cancelled: () => _cancelled || stale(),
      openSink: widget._open,
      onProgress: (done, total) {
        if (stale()) return;
        setState(() {
          _sent = done;
          _total = total;
          _stage = done >= total ? '正在校验 BLAKE3…' : '正在下载分块…';
        });
      },
    );
    if (stale()) return;
    setState(() {
      _busy = false;
      switch (result.status) {
        case DownloadStatus.completed:
          _stage = '下载完成：$target';
          _source.clear();
          _target.clear();
          _sent = _total;
        case DownloadStatus.cancelled:
          _stage = '已取消下载；${_partialHint(target)}';
        case DownloadStatus.failed:
          _error = result.error;
          _stage = '下载中断；${_partialHint(target)}';
      }
    });
    if (result.completed) await widget.onCompleted?.call();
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
              '下载文件 · DOWNLOAD',
              key: const ValueKey('download-expand'),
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
            Text('下载文件 · DOWNLOAD', style: context.text.titleSmall),
            const Spacer(),
            if (!_busy)
              TermAction(
                '收起',
                key: const ValueKey('download-collapse'),
                onTap: () => setState(() => _expanded = false),
              ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          '从 Pod 读取文件写到本机绝对路径。边下边写 .part，完整校验 BLAKE3 后才发布，'
          '目标已存在时不会覆盖；中断或取消后再次开始会从 .part 续传。',
          style: context.text.bodySmall,
        ),
        const SizedBox(height: 10),
        TextField(
          key: const ValueKey('download-source'),
          controller: _source,
          enabled: !_busy,
          decoration: const InputDecoration(
            labelText: 'Pod 内源文件相对路径',
            hintText: 'outputs/result.bin',
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          key: const ValueKey('download-target'),
          controller: _target,
          enabled: !_busy,
          decoration: const InputDecoration(
            labelText: '本机目标文件绝对路径',
            hintText: '/Users/you/Downloads/result.bin',
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            TermAction(
              _busy ? '下载中…' : '开始下载',
              key: const ValueKey('download-start'),
              onTap: _busy ? null : _start,
            ),
            const SizedBox(width: 12),
            if (_busy)
              TermAction(
                '取消下载',
                key: const ValueKey('download-cancel'),
                tone: ActionTone.danger,
                onTap: () => setState(() => _cancelled = true),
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
            key: const ValueKey('download-progress'),
            value: progress.clamp(0.0, 1.0),
            minHeight: 3,
            semanticsLabel: '已下载 $_sent / $_total 字节',
          ),
          const SizedBox(height: 4),
          Text(
            '已下载 ${transferBytes(_sent)} / ${transferBytes(_total)}',
            style: context.text.bodySmall,
          ),
        ],
      ],
    );
  }
}

/// 应答里的分块既可能是数组（`read_file_chunks`），也可能是单个 Base64
/// （`read_file_chunk`，旧对端只有这种）。
List<Uint8List> _parts(Object? value) {
  if (value is String) return [base64Decode(value)];
  if (value is List) {
    return [
      for (final item in value)
        if (item is String) base64Decode(item),
    ];
  }
  return const [];
}
