// 设备到设备（Pod 到 Pod）的远端复制：源端按段读取，目标端按上传协议写入，
// 全程只经过当前界面进程，不需要两台设备直接互通，也不把整份文件放进内存。
// 目标端仍走 begin/write/complete，因此校验、创建型发布与配额都由后端负责。

import 'dart:convert';
import 'dart:math' as math;

import '../../core/live_operations.dart';
import '../../core/protocol.dart';
import 'transfer_record.dart';
import 'upload_panel.dart' show uploadPodFailure;

enum CopyStatus { completed, cancelled, failed }

class CopyResult {
  const CopyResult(
    this.status, {
    this.error,
    this.transferId,
    this.sent = 0,
    this.total = 0,
  });

  final CopyStatus status;
  final String? error, transferId;
  final int sent, total;

  bool get completed => status == CopyStatus.completed;
}

/// 一台设备上的一个可写 Pod，供「发送到另一台设备」选择目标。
class RemotePodTarget {
  const RemotePodTarget({
    required this.nodeId,
    required this.nodeName,
    required this.podId,
    required this.podName,
  });

  final String nodeId, nodeName, podId, podName;
}

String copyPodFailure(CmdResult result, {required bool source}) {
  if (!source) return uploadPodFailure(result);
  return switch (result.errorCode) {
    'forbidden' || 'unauthorized' => '当前凭据无权读取源文件。',
    'not_found' => '源文件不存在，可能已被删除或移动。',
    'unsafe_location' => '源路径不安全，已拒绝。',
    'offline' || 'transport' => '源设备连接不可用。',
    _ => result.errorMessage ?? '读取源文件失败。',
  };
}

bool _validPath(String path) {
  if (path.isEmpty || path.startsWith('/') || path.endsWith('/')) return false;
  if (path
      .split('/')
      .any((part) => part.isEmpty || part == '.' || part == '..')) {
    return false;
  }
  return true;
}

/// 把一个 Pod 文件复制到另一个 Pod（可以是同一台设备的另一个 Pod）。
/// [targetPath] 必须是目标 Pod 内的相对路径；目标已存在时由后端拒绝。
Future<CopyResult> copyPodFile({
  required LiveOperations operations,
  required String sourcePodId,
  required String sourcePath,
  required String targetPodId,
  required String targetPath,
  int chunkBytes = 65536,
  int chunksPerRequest = 1,
  int maxFileBytes = 1 << 30,
  int expiresSeconds = 3600,
  bool Function()? cancelled,
  void Function(int copied, int total)? onProgress,
  void Function(String transferId)? onStarted,
}) async {
  bool stop() => cancelled?.call() ?? false;
  final source = sourcePath.trim();
  final target = targetPath.trim();
  if (!_validPath(source)) {
    return const CopyResult(
      CopyStatus.failed,
      error: '源路径必须是 Pod 内相对路径，且不能包含 . 或 ..。',
    );
  }
  if (!_validPath(target)) {
    return const CopyResult(
      CopyStatus.failed,
      error: '目标路径必须是 Pod 内相对路径，且不能以 / 结尾。',
    );
  }
  final chunk = chunkBytes < 1 ? 65536 : chunkBytes;
  final perRequest = chunksPerRequest.clamp(1, 4);

  CmdResult info;
  try {
    info = await operations.query({
      'type': 'file_info',
      'pod_id': sourcePodId,
      'path': source,
    });
  } catch (_) {
    return const CopyResult(CopyStatus.failed, error: '读取源文件信息失败，请检查连接。');
  }
  if (stop()) return const CopyResult(CopyStatus.cancelled);
  if (!info.ok) {
    return CopyResult(
      CopyStatus.failed,
      error: copyPodFailure(info, source: true),
    );
  }
  final data = info.data as Map;
  final size = data['size_bytes'];
  final digest = data['blake3'];
  if (size is! int || size < 0 || digest is! String || digest.isEmpty) {
    return const CopyResult(CopyStatus.failed, error: '后端没有返回有效的源文件信息。');
  }
  if (size > maxFileBytes) {
    return CopyResult(
      CopyStatus.failed,
      error: '文件超过单文件上限 ${transferBytes(maxFileBytes)}。',
    );
  }
  onProgress?.call(0, size);

  CmdResult begin;
  try {
    begin = await operations.execute({
      'type': 'begin_upload',
      'pod_id': targetPodId,
      'path': target,
      'size_bytes': size,
      'blake3': digest,
      'expires_s': expiresSeconds,
    });
  } catch (_) {
    return const CopyResult(CopyStatus.failed, error: '无法在目标设备上开始传输。');
  }
  if (stop()) return const CopyResult(CopyStatus.cancelled);
  if (!begin.ok) {
    return CopyResult(CopyStatus.failed, error: uploadPodFailure(begin));
  }
  final transferId = (begin.data as Map)['id'] as String?;
  if (transferId == null || transferId.isEmpty) {
    return const CopyResult(CopyStatus.failed, error: '目标设备未返回传输 ID。');
  }
  onStarted?.call(transferId);

  Future<void> abort() async {
    try {
      await operations.execute({
        'type': 'abort_upload',
        'pod_id': targetPodId,
        'transfer_id': transferId,
      });
    } catch (_) {
      // 清理是尽力而为；失败时后端会按有效期回收。
    }
  }

  var offset = 0;
  try {
    while (offset < size) {
      if (stop()) {
        await abort();
        return CopyResult(
          CopyStatus.cancelled,
          transferId: transferId,
          sent: offset,
          total: size,
        );
      }
      final remaining = size - offset;
      final count = math.min(perRequest, (remaining / chunk).ceil());
      final CmdResult read;
      try {
        read = await operations.query({
          'type': 'read_file_chunks',
          'pod_id': sourcePodId,
          'path': source,
          'offset': offset,
          'limit': chunk,
          'count': count,
        });
      } catch (_) {
        await abort();
        return CopyResult(
          CopyStatus.failed,
          error: '读取源文件时连接中断。',
          transferId: transferId,
          sent: offset,
          total: size,
        );
      }
      if (!read.ok) {
        await abort();
        return CopyResult(
          CopyStatus.failed,
          error: copyPodFailure(read, source: true),
          transferId: transferId,
          sent: offset,
          total: size,
        );
      }
      final span = read.data as Map;
      final encoded = span['data_base64'];
      final List<String> parts = switch (encoded) {
        String value => [value],
        List values => [for (final value in values) '$value'],
        _ => const [],
      };
      if (parts.isEmpty) {
        await abort();
        return CopyResult(
          CopyStatus.failed,
          error: '源文件读取到空分块，已停止复制。',
          transferId: transferId,
          sent: offset,
          total: size,
        );
      }
      final decoded = <String>[];
      var bytes = 0;
      try {
        for (final part in parts) {
          final chunkBytes = base64Decode(part);
          bytes += chunkBytes.length;
          decoded.add(base64Encode(chunkBytes));
        }
      } on FormatException {
        await abort();
        return CopyResult(
          CopyStatus.failed,
          error: '源文件分块无法解码，已停止复制。',
          transferId: transferId,
          sent: offset,
          total: size,
        );
      }
      if (bytes == 0 || offset + bytes > size) {
        await abort();
        return CopyResult(
          CopyStatus.failed,
          error: '源文件在复制期间发生变化。',
          transferId: transferId,
          sent: offset,
          total: size,
        );
      }

      final CmdResult write;
      try {
        write = await operations.execute({
          'type': 'write_upload_chunks',
          'pod_id': targetPodId,
          'transfer_id': transferId,
          'offset': offset,
          'data_base64': decoded,
        });
      } catch (_) {
        await abort();
        return CopyResult(
          CopyStatus.failed,
          error: '写入目标设备时连接中断。',
          transferId: transferId,
          sent: offset,
          total: size,
        );
      }
      if (!write.ok) {
        await abort();
        return CopyResult(
          CopyStatus.failed,
          error: uploadPodFailure(write),
          transferId: transferId,
          sent: offset,
          total: size,
        );
      }
      offset += bytes;
      onProgress?.call(offset, size);
    }

    if (stop()) {
      await abort();
      return CopyResult(
        CopyStatus.cancelled,
        transferId: transferId,
        sent: offset,
        total: size,
      );
    }
    final CmdResult settle;
    try {
      settle = await operations.execute({
        'type': 'complete_upload',
        'pod_id': targetPodId,
        'transfer_id': transferId,
      });
    } catch (_) {
      await abort();
      return CopyResult(
        CopyStatus.failed,
        error: '提交目标文件失败，请检查连接。',
        transferId: transferId,
        sent: offset,
        total: size,
      );
    }
    if (!settle.ok) {
      await abort();
      return CopyResult(
        CopyStatus.failed,
        error: uploadPodFailure(settle),
        transferId: transferId,
        sent: offset,
        total: size,
      );
    }
    return CopyResult(
      CopyStatus.completed,
      transferId: transferId,
      sent: size,
      total: size,
    );
  } catch (_) {
    await abort();
    return CopyResult(
      CopyStatus.failed,
      error: '复制过程中发生未知错误。',
      transferId: transferId,
      sent: offset,
      total: size,
    );
  }
}
