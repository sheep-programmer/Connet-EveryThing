import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/live_operations.dart';
import '../../core/protocol.dart';
import '../../design/tokens.dart';
import '../../design/widgets/context_menu.dart';
import '../../design/widgets/status.dart';
import '../../design/widgets/term.dart';
import 'download_panel.dart';
import 'transfer_record.dart';
import 'upload_panel.dart';

/// Mounted only by the live file workbench. The server filters records for the
/// current credential; the UI never infers tenant visibility from Pod ownership.
class PodTransfers extends StatefulWidget {
  const PodTransfers({
    super.key,
    required this.podId,
    required this.nodeId,
    required this.operations,
    this.online = true,
    this.uploadSource,
    this.uploadSize,
    this.downloadSink,
  });

  final String podId, nodeId;
  final LiveOperations operations;
  final bool online;

  /// 透传给上传面板的测试注入：源文件句柄与大小。
  final Future<UploadSource> Function(String path)? uploadSource;
  final Future<int> Function(String path)? uploadSize;

  /// 透传给下载面板的测试注入：本机接收端。
  final Future<DownloadSink> Function(String target, Map<String, Object?> meta)?
  downloadSink;

  @override
  State<PodTransfers> createState() => _PodTransfersState();
}

class _PodTransfersState extends State<PodTransfers> {
  TransferListing? _listing;
  String? _error, _notice, _busyId;
  bool _loading = false, _needsRefresh = false;
  late bool _available;
  late (String, String?) _access;
  int _generation = 0;

  (String, String?) get _scope {
    final access = widget.operations.accessFor(widget.nodeId);
    return (access.role, access.podId);
  }

  bool get _sameAccess => _access == _scope;
  bool get _permitted =>
      widget.operations.accessFor(widget.nodeId).canUsePod(widget.podId);
  bool get _allowed => widget.online && _permitted;

  @override
  void initState() {
    super.initState();
    _access = _scope;
    _available = _allowed;
    _load();
  }

  @override
  void didUpdateWidget(covariant PodTransfers oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.podId != widget.podId ||
        oldWidget.nodeId != widget.nodeId ||
        oldWidget.operations != widget.operations ||
        !_sameAccess ||
        _available != _allowed) {
      _access = _scope;
      _available = _allowed;
      _busyId = null;
      _load();
    }
  }

  bool _current(int generation) =>
      mounted && generation == _generation && _allowed && _sameAccess;

  Future<void> _load() async {
    final generation = ++_generation;
    setState(() {
      _loading = _allowed;
      _listing = null;
      _error = null;
      _notice = null;
      _needsRefresh = false;
    });
    if (!_allowed) return;
    try {
      final result = await widget.operations.query({
        'type': 'transfers',
        'pod_id': widget.podId,
      });
      if (!_current(generation)) return;
      if (!result.ok) {
        setState(() => _error = _failure(result));
        return;
      }
      final listing = TransferListing.fromJson(
        result.data,
        podId: widget.podId,
      );
      setState(() => _listing = listing);
    } catch (_) {
      if (_current(generation)) {
        setState(() => _error = '无法读取传输记录，请检查节点连接与服务版本后刷新。');
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _loading = false);
      }
    }
  }

  String _failure(CmdResult result) => switch (result.errorCode) {
    'forbidden' || 'unauthorized' => '当前凭据无权访问这些传输记录，请检查 Pod 文件权限。',
    'offline' || 'transport' => '节点连接不可用，请检查连接后刷新。',
    'unsupported' => '当前节点版本不支持传输管理，请升级节点后刷新。',
    _ => result.errorMessage ?? '传输操作失败，请刷新后重试。',
  };

  Future<void> _abort(TransferRecord record) async {
    if (!_allowed ||
        !_sameAccess ||
        _loading ||
        _busyId != null ||
        _needsRefresh ||
        record.status != TransferStatus.uploading) {
      return;
    }
    final generation = _generation;
    final podId = widget.podId;
    final operations = widget.operations;
    setState(() => _busyId = record.id);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('取消此上传？'),
        content: SingleChildScrollView(
          child: Text(
            '文件：${record.path}\nPod：$podId\n传输：${record.id}\n\n'
            '取消后无法继续此传输，需要重新发起上传。最终状态以节点返回为准。',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('保留上传'),
          ),
          FilledButton(
            key: const ValueKey('confirm-abort-upload'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认取消'),
          ),
        ],
      ),
    );
    if (!mounted || generation != _generation) return;
    if (confirmed != true || !_allowed || !_sameAccess) {
      setState(() => _busyId = null);
      return;
    }
    setState(() {
      _error = null;
      _notice = null;
    });
    try {
      final result = await operations.execute({
        'type': 'abort_upload',
        'pod_id': podId,
        'transfer_id': record.id,
      });
      if (!_current(generation)) return;
      if (!result.ok) {
        setState(() {
          _error = _failure(result);
          _needsRefresh = true;
        });
        return;
      }
      final updated = TransferRecord.fromJson(result.data, podId: podId);
      if (updated.id != record.id) {
        throw const FormatException('Unexpected transfer ID');
      }
      setState(() {
        final listing = _listing!;
        _listing = TransferListing(
          [
            for (final item in listing.records)
              if (item.id == record.id) updated else item,
          ],
          listing.chunkBytes,
          listing.maxFileBytes,
          listing.chunksPerRequest,
          listing.writeAheadBytes,
        );
        _notice = switch (updated.status) {
          TransferStatus.aborted => '已取消上传。',
          TransferStatus.completed => '传输已完成，未取消。',
          TransferStatus.expired => '传输已过期。',
          TransferStatus.uploading => '节点仍报告上传中，请刷新记录确认。',
        };
        _needsRefresh = updated.status == TransferStatus.uploading;
      });
    } catch (_) {
      if (_current(generation)) {
        setState(() {
          _error = '未能确认取消结果，请刷新记录后再决定是否重试。';
          _needsRefresh = true;
        });
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _busyId = null);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_permitted || !_sameAccess) return const SizedBox.shrink();
    final listing = _listing;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (listing != null &&
            widget.online &&
            widget.operations.accessFor(widget.nodeId).allows('write'))
          UploadPanel(
            podId: widget.podId,
            nodeId: widget.nodeId,
            operations: widget.operations,
            chunkBytes: listing.chunkBytes,
            maxFileBytes: listing.maxFileBytes,
            chunksPerRequest: listing.chunksPerRequest,
            writeAheadBytes: listing.writeAheadBytes,
            online: widget.online,
            openSource: widget.uploadSource,
            fileSize: widget.uploadSize,
            onCompleted: _load,
          ),
        if (listing != null && widget.online)
          DownloadPanel(
            podId: widget.podId,
            nodeId: widget.nodeId,
            operations: widget.operations,
            chunkBytes: listing.chunkBytes,
            maxFileBytes: listing.maxFileBytes,
            chunksPerRequest: listing.chunksPerRequest,
            online: widget.online,
            openSink: widget.downloadSink,
          ),
        const Divider(height: 28),
        Row(
          children: [
            Icon(Icons.swap_vert_rounded, size: 18, color: context.cet.brand),
            const SizedBox(width: 8),
            Expanded(child: Text('传输中心', style: context.text.titleSmall)),
            if (listing != null)
              Text(
                '${listing.records.length} 条记录',
                style: context.text.labelSmall?.copyWith(
                  color: context.cet.textMuted,
                ),
              ),
          ],
        ),
        const SizedBox(height: 6),
        if (!widget.online)
          const Text('节点离线，传输记录不可用。恢复连接后可刷新。')
        else ...[
          Text(
            '当前凭据可见的上传记录。进度以节点返回为准，点击刷新获取最新状态。',
            style: context.text.bodySmall,
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: TermAction(
              '刷新传输',
              onTap: _loading || _busyId != null ? null : _load,
            ),
          ),
          if (_loading) ...[
            const LinearProgressIndicator(minHeight: 2),
            const Text('正在读取传输记录…'),
          ],
          if (_notice != null) Text(_notice!),
          if (_error != null)
            Text(_error!, style: TextStyle(color: context.cet.critical)),
          if (_needsRefresh) const Text('以下记录尚未刷新；请刷新确认状态后再操作。'),
          if (listing != null) ...[
            Text(
              '单文件上限 ${transferBytes(listing.maxFileBytes)} · 分块 ${transferBytes(listing.chunkBytes)}',
              style: context.text.bodySmall,
            ),
            const SizedBox(height: 8),
            if (listing.records.isEmpty)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: context.cet.surfaceSunken,
                  borderRadius: BorderRadius.circular(context.metrics.radiusSm),
                  border: Border.all(color: context.cet.borderSubtle),
                ),
                child: Row(
                  children: [
                    Icon(Icons.swap_vert_rounded, color: context.cet.textMuted),
                    const SizedBox(width: 10),
                    const Expanded(
                      child: Text(
                        '暂无可见的传输记录。可在上方上传文件，或用 CLI cet upload 创建二进制上传。',
                      ),
                    ),
                  ],
                ),
              )
            else
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 480),
                child: ListView.separated(
                  primary: false,
                  shrinkWrap: true,
                  itemCount: listing.records.length,
                  separatorBuilder: (_, _) => const Divider(height: 20),
                  itemBuilder: (context, index) {
                    final record = listing.records[index];
                    return _TransferTile(
                      key: ValueKey('transfer-${record.id}'),
                      record: record,
                      busy: _busyId == record.id,
                      onAbort: _loading || _busyId != null || _needsRefresh
                          ? null
                          : () => _abort(record),
                    );
                  },
                ),
              ),
          ],
        ],
      ],
    );
  }
}

class _TransferTile extends StatelessWidget {
  const _TransferTile({
    super.key,
    required this.record,
    required this.busy,
    this.onAbort,
  });

  final TransferRecord record;
  final bool busy;
  final VoidCallback? onAbort;

  Future<void> _menu(BuildContext context, Offset at) async {
    final choice = await showCetContextMenu(
      context,
      at,
      [
        const CetMenuItem(
          id: 'path',
          label: '复制文件路径',
          icon: Icons.content_copy_rounded,
        ),
        const CetMenuItem(
          id: 'id',
          label: '复制传输 ID',
          icon: Icons.fingerprint_rounded,
        ),
        const CetMenuItem(
          id: 'digest',
          label: '复制 BLAKE3',
          icon: Icons.tag_rounded,
        ),
        if (record.status == TransferStatus.uploading) ...[
          const CetMenuItem.separator(),
          CetMenuItem(
            id: 'abort',
            label: '取消上传',
            icon: Icons.cancel_rounded,
            tone: CetMenuTone.danger,
            enabled: onAbort != null,
          ),
        ],
      ],
      title: record.path,
      subtitle: record.statusLabel,
    );
    if (choice == null || !context.mounted) return;
    switch (choice) {
      case 'path':
        await Clipboard.setData(ClipboardData(text: record.path));
      case 'id':
        await Clipboard.setData(ClipboardData(text: record.id));
      case 'digest':
        await Clipboard.setData(ClipboardData(text: record.blake3));
      case 'abort':
        onAbort?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final level = switch (record.status) {
      TransferStatus.uploading => StatusLevel.info,
      TransferStatus.completed => StatusLevel.good,
      TransferStatus.aborted => StatusLevel.neutral,
      TransferStatus.expired => StatusLevel.warning,
    };
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onSecondaryTapDown: (details) => _menu(context, details.globalPosition),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SelectableText(record.path, style: context.text.titleSmall),
          const SizedBox(height: 6),
          Wrap(
            spacing: 12,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              StatusChip(
                level: level,
                label: record.statusLabel,
                compact: true,
              ),
              Text(
                '已接收 ${transferBytes(record.receivedBytes)} / ${transferBytes(record.sizeBytes)} · ${(record.progress * 100).floor()}%',
                style: context.text.bodySmall,
              ),
            ],
          ),
          const SizedBox(height: 8),
          LinearProgressIndicator(
            key: ValueKey('transfer-progress-${record.id}'),
            value: record.progress,
            color: level.color(context.cet),
            minHeight: 3,
            semanticsLabel:
                '${record.path}，已接收 ${record.receivedBytes} / ${record.sizeBytes} 字节',
          ),
          const SizedBox(height: 6),
          Text('到期 ${_date(record.expiresAt)}', style: context.text.bodySmall),
          Material(
            type: MaterialType.transparency,
            child: ExpansionTile(
              key: ValueKey('transfer-details-${record.id}'),
              tilePadding: EdgeInsets.zero,
              childrenPadding: EdgeInsets.zero,
              dense: true,
              title: Text('记录详情', style: context.text.bodySmall),
              children: [
                KvLine('传输 ID', record.id),
                KvLine('Pod', record.podId),
                KvLine('创建时间', _date(record.createdAt)),
                KvLine(
                  '已接收字节',
                  '${record.receivedBytes} / ${record.sizeBytes} B',
                ),
                KvLine('BLAKE3', record.blake3),
              ],
            ),
          ),
          if (record.status == TransferStatus.uploading)
            Align(
              alignment: Alignment.centerLeft,
              child: TermAction(
                busy ? '正在处理…' : '取消上传',
                key: ValueKey('abort-upload-${record.id}'),
                tone: ActionTone.danger,
                onTap: onAbort,
              ),
            ),
        ],
      ),
    );
  }
}

String _date(DateTime value) =>
    '${value.toIso8601String().substring(0, 19).replaceFirst('T', ' ')} UTC';
