// 终端页右侧的远端文件面板：直接浏览当前终端那台机器上的 Pod 文件。
// 目录导航、文本预览、复制相对路径与「下载到本机」都在这里；下载复用
// 传输面板的引擎（`.part` 续传 + 整文件 BLAKE3 + 创建型发布）。

import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/live_operations.dart';
import '../../core/protocol.dart';
import '../../data/models.dart';
import '../../design/theme.dart' show monoFamily, monoFamilyFallback;
import '../../design/tokens.dart';
import '../../design/widgets/context_menu.dart';
import '../../design/widgets/press_feedback.dart';
import '../../design/widgets/term.dart';
import '../compute/copy_pod_file.dart';
import '../compute/download_panel.dart';
import '../compute/transfer_record.dart';
import '../compute/upload_panel.dart'
    show UploadResult, UploadSource, UploadStatus, uploadPodFile;

class TerminalFilesPanel extends StatefulWidget {
  const TerminalFilesPanel({
    super.key,
    required this.nodeId,
    required this.nodeName,
    required this.operations,
    required this.pods,
    this.onClose,
    this.openSink,
    this.defaultTarget,
    this.openSource,
    this.fileSize,
    this.remoteTargets = const [],
    this.enableDrop = true,
  });

  final String nodeId, nodeName;
  final LiveOperations operations;

  /// 这台设备上的 Pod；文件浏览被限制在 Pod 内，和计算页一致。
  final List<Pod> pods;

  /// 网格里其他可写的 Pod，用于「发送到另一台设备」。
  final List<RemotePodTarget> remoteTargets;
  final VoidCallback? onClose;

  /// 测试注入：下载时的本机接收端。
  final Future<DownloadSink> Function(String target, Map<String, Object?> meta)?
  openSink;

  /// 测试注入：下载对话框的默认目标路径。
  final String Function(String name)? defaultTarget;

  /// 测试注入：上传时打开的本机源文件句柄。
  final Future<UploadSource> Function(String path)? openSource;

  /// 测试注入：上传时返回本机源文件字节数。
  final Future<int> Function(String path)? fileSize;

  /// 系统拖放需要原生库；widget 测试里关掉，避免在无宿主进程时查找符号。
  final bool enableDrop;

  @override
  State<TerminalFilesPanel> createState() => _TerminalFilesPanelState();
}

class _TerminalFilesPanelState extends State<TerminalFilesPanel> {
  int _podIndex = 0;
  String _path = '';
  List<Map<String, dynamic>> _entries = [];
  bool _loading = false;
  String? _error, _notice;
  int _generation = 0;

  int _chunkBytes = 65536, _chunksPerRequest = 1, _maxFileBytes = 1 << 30;
  bool _limitsAsked = false;

  String? _downloading;
  int _done = 0, _total = 0;
  bool _cancel = false;

  String? _uploading;
  int _upDone = 0, _upTotal = 0;
  bool _upCancel = false;
  String? _upTransfer;
  bool _dragOver = false;

  String? _sending;
  int _sendDone = 0, _sendTotal = 0;
  bool _sendCancel = false;

  bool get _busy =>
      _downloading != null || _uploading != null || _sending != null;

  /// 当前 Pod 之外、凭据可写的 Pod。
  List<RemotePodTarget> get _sendTargets => [
    for (final target in widget.remoteTargets)
      if (target.podId != _pod?.id &&
          widget.operations.accessFor(target.nodeId).canUsePod(target.podId))
        target,
  ];

  Pod? get _pod => widget.pods.isEmpty
      ? null
      : widget.pods[_podIndex.clamp(0, widget.pods.length - 1)];

  bool get _permitted {
    final pod = _pod;
    return pod != null &&
        widget.operations.accessFor(widget.nodeId).canUsePod(pod.id);
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant TerminalFilesPanel old) {
    super.didUpdateWidget(old);
    final sameNode = old.nodeId == widget.nodeId;
    final samePods =
        old.pods.map((p) => p.id).join() == widget.pods.map((p) => p.id).join();
    if (sameNode && samePods) return;
    // 换了设备就回到根目录；同一设备上 Pod 列表变了，只要选中的那个还在就
    // 留在原地，否则也退回第一个 Pod 的根目录。
    final before = old.pods.isEmpty
        ? null
        : old.pods[_podIndex.clamp(0, old.pods.length - 1)].id;
    if (!sameNode || before != _pod?.id) {
      _podIndex = 0;
      _path = '';
    }
    _entries = [];
    _load();
  }

  Future<void> _load() async {
    final generation = ++_generation;
    final pod = _pod;
    setState(() {
      _loading = true;
      _error = null;
      _notice = null;
    });
    if (pod == null || !_permitted) {
      setState(() {
        _loading = false;
        _entries = [];
      });
      return;
    }
    if (!_limitsAsked) {
      _limitsAsked = true;
      _readLimits(pod.id);
    }
    try {
      final result = await widget.operations.query({
        'type': 'files',
        'pod_id': pod.id,
        'path': _path,
      });
      if (!mounted || generation != _generation) return;
      setState(() {
        _loading = false;
        if (result.ok) {
          _entries = [
            for (final entry in (result.data as Map)['entries'] as List)
              (entry as Map).cast<String, dynamic>(),
          ];
          _entries.sort((a, b) {
            final folder =
                (b['directory'] == true ? 1 : 0) -
                (a['directory'] == true ? 1 : 0);
            return folder != 0
                ? folder
                : '${a['name']}'.compareTo('${b['name']}');
          });
        } else {
          _entries = [];
          _error = _failure(result);
        }
      });
    } catch (_) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _loading = false;
        _entries = [];
        _error = '无法读取目录，请检查节点连接。';
      });
    }
  }

  /// 分块与单文件上限由后端通告；读不到就保持保守默认值。
  Future<void> _readLimits(String podId) async {
    try {
      final result = await widget.operations.query({
        'type': 'transfers',
        'pod_id': podId,
      });
      if (!result.ok) return;
      final data = result.data as Map;
      final chunk = data['chunk_bytes'];
      final per = data['chunks_per_request'];
      final max = data['max_file_bytes'];
      if (!mounted) return;
      setState(() {
        if (chunk is int && chunk > 0) _chunkBytes = chunk;
        if (per is int && per > 0) _chunksPerRequest = per;
        if (max is int && max > 0) _maxFileBytes = max;
      });
    } catch (_) {
      // 用默认值继续：下载仍会在后端自己的上限处失败并给出原因。
    }
  }

  String _failure(CmdResult result) => switch (result.errorCode) {
    'forbidden' || 'unauthorized' => '当前凭据无权读取这个 Pod 的文件。',
    'not_found' => '目录不存在，可能已被删除。',
    'unsafe_location' => '路径不安全，已拒绝。',
    'offline' || 'transport' => '节点连接不可用。',
    _ => result.errorMessage ?? '读取失败。',
  };

  String _child(String name) => _path.isEmpty ? name : '$_path/$name';

  Future<void> _enter(String name) async {
    setState(() => _path = _child(name));
    await _load();
  }

  Future<void> _up() async {
    final parts = _path.split('/');
    if (parts.isEmpty) return;
    setState(
      () => _path = parts.length <= 1
          ? ''
          : parts.sublist(0, parts.length - 1).join('/'),
    );
    await _load();
  }

  Future<void> _jump(String path) async {
    setState(() => _path = path);
    await _load();
  }

  Future<void> _open(Map<String, dynamic> entry) async {
    final name = entry['name'] as String;
    if (entry['directory'] == true) return _enter(name);
    if (_busy) return;
    await _preview(name);
  }

  Future<void> _preview(String name) async {
    final pod = _pod;
    if (pod == null) return;
    final result = await widget.operations.query({
      'type': 'read_file',
      'pod_id': pod.id,
      'path': _child(name),
    });
    if (!mounted) return;
    if (!result.ok) {
      setState(() => _error = _failure(result));
      return;
    }
    final content = (result.data as Map)['content'];
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(name),
        content: SizedBox(
          width: 680,
          height: 380,
          child: SingleChildScrollView(
            child: SelectableText(
              content is String ? content : '',
              key: const ValueKey('terminal-files-preview'),
              style: const TextStyle(
                fontFamily: monoFamily,
                fontFamilyFallback: monoFamilyFallback,
                fontSize: 12,
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> _copyPath(String name) async {
    await Clipboard.setData(ClipboardData(text: _child(name)));
    if (!mounted) return;
    setState(() => _notice = '已复制相对路径：${_child(name)}');
  }

  bool _validName(String name) =>
      name.isNotEmpty &&
      name != '.' &&
      name != '..' &&
      !name.contains('/') &&
      !name.contains('\\');

  String _mutationFailure(CmdResult result) => switch (result.errorCode) {
    'forbidden' || 'unauthorized' => '当前凭据无权修改这个 Pod 的文件。',
    'conflict' => '同名文件或目录已存在。',
    'not_found' => '文件或目录不存在，可能已被移动。',
    'unsafe_location' => '路径不安全，已拒绝。',
    'offline' || 'transport' => '节点连接不可用，操作未完成。',
    _ => result.errorMessage ?? '操作失败。',
  };

  /// 文件类命令统一走这里：成功后刷新目录，再展示结果。
  Future<void> _mutate(Map<String, Object?> command, String success) async {
    if (_busy) return;
    CmdResult result;
    try {
      result = await widget.operations.execute(command);
    } catch (_) {
      if (mounted) setState(() => _error = '节点连接不可用，操作未完成。');
      return;
    }
    if (!mounted) return;
    if (!result.ok) {
      setState(() => _error = _mutationFailure(result));
      return;
    }
    await _load();
    if (!mounted) return;
    setState(() => _notice = success);
  }

  Future<void> _createFolder() async {
    final pod = _pod;
    if (pod == null) return;
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _TextInputDialog(
        title: '新建文件夹',
        label: '文件夹名称',
        confirm: '创建',
        prefix: 'terminal-files-folder',
      ),
    );
    final trimmed = name?.trim() ?? '';
    if (trimmed.isEmpty || !mounted) return;
    if (!_validName(trimmed)) {
      setState(() => _error = '名称不能包含 / 或 \\，也不能是 . 或 ..。');
      return;
    }
    await _mutate({
      'type': 'create_directory',
      'pod_id': pod.id,
      'path': _child(trimmed),
    }, '已创建目录 ${_child(trimmed)}');
  }

  Future<void> _createFile() async {
    final pod = _pod;
    if (pod == null) return;
    final content = await showDialog<({String name, String text})>(
      context: context,
      builder: (_) => const _NewFileDialog(),
    );
    if (content == null || !mounted) return;
    final name = content.name.trim();
    if (!_validName(name)) {
      setState(() => _error = '文件名不能包含 / 或 \\，也不能是 . 或 ..。');
      return;
    }
    if (content.text.length > 256 * 1024) {
      setState(() => _error = '文本文件上限 256 KiB。');
      return;
    }
    await _mutate({
      'type': 'write_file',
      'pod_id': pod.id,
      'path': _child(name),
      'content': content.text,
    }, '已创建文件 ${_child(name)}');
  }

  Future<void> _renameEntry(String name) async {
    final pod = _pod;
    if (pod == null) return;
    final next = await showDialog<String>(
      context: context,
      builder: (_) => _TextInputDialog(
        title: '重命名「$name」',
        label: '新名称',
        initial: name,
        confirm: '重命名',
        prefix: 'terminal-files-rename',
      ),
    );
    final trimmed = next?.trim() ?? '';
    if (trimmed.isEmpty || !mounted) return;
    if (trimmed == name) return;
    if (!_validName(trimmed)) {
      setState(() => _error = '名称不能包含 / 或 \\，也不能是 . 或 ..。');
      return;
    }
    await _mutate({
      'type': 'rename_file',
      'pod_id': pod.id,
      'from': _child(name),
      'to': _child(trimmed),
    }, '已重命名为 ${_child(trimmed)}');
  }

  Future<void> _deleteEntry(String name, {required bool folder}) async {
    final pod = _pod;
    if (pod == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除「$name」？'),
        content: Text(
          folder ? '只会删除空目录；目录里还有内容时后端会拒绝。删除后无法恢复。' : '文件会从 Pod 中删除，无法恢复。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          TextButton(
            key: const ValueKey('terminal-files-delete-confirm'),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('删除', style: TextStyle(color: context.cet.critical)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _mutate({
      'type': 'delete_file',
      'pod_id': pod.id,
      'path': _child(name),
    }, folder ? '已删除空目录 ${_child(name)}' : '已删除 ${_child(name)}');
  }

  /// 一行文件的右键菜单：文件操作与「发送到另一台设备」都在这里。
  Future<void> _rowMenu(Offset at, Map<String, dynamic> entry) async {
    final name = entry['name'] as String;
    final folder = entry['directory'] == true;
    final targets = _sendTargets;
    final choice = await showCetContextMenu(
      context,
      at,
      [
        if (folder)
          CetMenuItem(
            id: 'open',
            label: '打开目录',
            icon: Icons.folder_open_rounded,
            enabled: !_busy,
          )
        else
          CetMenuItem(
            id: 'preview',
            label: '预览内容',
            icon: Icons.visibility_rounded,
            enabled: !_busy,
          ),
        const CetMenuItem.separator(),
        if (folder)
          CetMenuItem(
            id: 'upload',
            label: '上传到此目录…',
            icon: Icons.upload_rounded,
            enabled: !_busy,
          )
        else ...[
          CetMenuItem(
            id: 'download',
            label: '下载到本机…',
            icon: Icons.download_rounded,
            enabled: !_busy,
          ),
          CetMenuItem(
            id: 'send',
            label: '发送到另一台设备…',
            icon: Icons.send_rounded,
            enabled: !_busy && targets.isNotEmpty,
            hint: targets.isEmpty ? '无可用目标' : null,
          ),
        ],
        const CetMenuItem.separator(),
        CetMenuItem(
          id: 'copy',
          label: '复制相对路径',
          icon: Icons.content_copy_rounded,
        ),
        const CetMenuItem.separator(),
        CetMenuItem(
          id: 'rename',
          label: '重命名…',
          icon: Icons.drive_file_rename_outline,
          enabled: !_busy,
        ),
        CetMenuItem(
          id: 'delete',
          label: folder ? '删除空目录…' : '删除文件…',
          icon: Icons.delete_outline_rounded,
          tone: CetMenuTone.danger,
          enabled: !_busy,
        ),
        const CetMenuItem.separator(),
        CetMenuItem(
          id: 'refresh',
          label: '刷新',
          icon: Icons.refresh_rounded,
          hint: 'F5',
        ),
      ],
      title: name,
      subtitle: _child(name),
    );
    if (choice == null || !mounted) return;
    switch (choice) {
      case 'open':
        await _enter(name);
      case 'preview':
        await _preview(name);
      case 'download':
        await _askTarget(name);
      case 'upload':
        await _askUpload(dir: _child(name));
      case 'send':
        await _askSend(name);
      case 'copy':
        await _copyPath(name);
      case 'rename':
        await _renameEntry(name);
      case 'delete':
        await _deleteEntry(name, folder: folder);
      case 'refresh':
        await _load();
    }
  }

  /// 目录空白处的右键菜单：在当前目录里新建、上传或刷新。
  Future<void> _blankMenu(Offset at) async {
    final pod = _pod;
    if (pod == null || !_permitted) return;
    final where = _path.isEmpty ? 'Pod 根目录' : _path;
    final choice = await showCetContextMenu(
      context,
      at,
      [
        CetMenuItem(
          id: 'upload',
          label: '上传到此目录…',
          icon: Icons.upload_rounded,
          enabled: !_busy,
        ),
        const CetMenuItem.separator(),
        CetMenuItem(
          id: 'folder',
          label: '新建文件夹…',
          icon: Icons.create_new_folder_rounded,
          enabled: !_busy,
        ),
        CetMenuItem(
          id: 'file',
          label: '新建文本文件…',
          icon: Icons.note_add_rounded,
          enabled: !_busy,
        ),
        const CetMenuItem.separator(),
        CetMenuItem(
          id: 'copy',
          label: '复制当前相对路径',
          icon: Icons.content_copy_rounded,
          enabled: _path.isNotEmpty,
        ),
        CetMenuItem(id: 'refresh', label: '刷新', icon: Icons.refresh_rounded),
      ],
      title: where,
      subtitle: '${pod.name} · ${widget.nodeName}',
    );
    if (choice == null || !mounted) return;
    switch (choice) {
      case 'upload':
        await _askUpload();
      case 'folder':
        await _createFolder();
      case 'file':
        await _createFile();
      case 'copy':
        await Clipboard.setData(ClipboardData(text: _path));
        if (!mounted) return;
        setState(() => _notice = '已复制相对路径：$_path');
      case 'refresh':
        await _load();
    }
  }

  String _defaultTarget(String name) {
    final injected = widget.defaultTarget?.call(name);
    if (injected != null) return injected;
    final home =
        Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    return home == null ? name : '$home/Downloads/$name';
  }

  Future<void> _askTarget(String name) async {
    final target = await showDialog<String>(
      context: context,
      builder: (_) => _TargetDialog(name: name, initial: _defaultTarget(name)),
    );
    if (target == null || target.isEmpty || !mounted) return;
    await _download(name, target);
  }

  Future<void> _download(String name, String target) async {
    final pod = _pod;
    if (pod == null) return;
    setState(() {
      _downloading = name;
      _done = 0;
      _total = 0;
      _cancel = false;
      _error = null;
      _notice = null;
    });
    final partial = '$target.part';
    final result = await downloadPodFile(
      operations: widget.operations,
      podId: pod.id,
      remotePath: _child(name),
      target: target,
      chunkBytes: _chunkBytes,
      chunksPerRequest: _chunksPerRequest,
      maxFileBytes: _maxFileBytes,
      cancelled: () => _cancel || !mounted,
      openSink: widget.openSink,
      onProgress: (done, total) {
        if (!mounted) return;
        setState(() {
          _done = done;
          _total = total;
        });
      },
    );
    if (!mounted) return;
    final wrote = _done > 0;
    setState(() {
      _downloading = null;
      switch (result.status) {
        case DownloadStatus.completed:
          _notice = '已下载到 $target';
        case DownloadStatus.cancelled:
          _notice = '已取消下载${wrote ? '；未完成部分保留在 $partial' : ''}';
        case DownloadStatus.failed:
          _error = '${result.error}${wrote ? '；未完成部分保留在 $partial' : ''}';
      }
    });
  }

  Future<void> _askSend(String name) async {
    final targets = _sendTargets;
    if (targets.isEmpty) {
      setState(() => _notice = '网格里没有其他可写的 Pod。');
      return;
    }
    final request = await showDialog<({RemotePodTarget target, String path})>(
      context: context,
      builder: (_) =>
          _SendDialog(name: name, sourcePath: _child(name), targets: targets),
    );
    if (request == null || !mounted) return;
    await _send(name, request.target, request.path);
  }

  /// 设备间复制：源 Pod 读、目标 Pod 写，两边都走各自后端的校验。
  Future<void> _send(String name, RemotePodTarget target, String path) async {
    final pod = _pod;
    if (pod == null) return;
    setState(() {
      _sending = '$name → ${target.nodeName}/${target.podName}';
      _sendDone = 0;
      _sendTotal = 0;
      _sendCancel = false;
      _error = null;
      _notice = null;
    });
    final result = await copyPodFile(
      operations: widget.operations,
      sourcePodId: pod.id,
      sourcePath: _child(name),
      targetPodId: target.podId,
      targetPath: path,
      chunkBytes: _chunkBytes,
      chunksPerRequest: _chunksPerRequest,
      maxFileBytes: _maxFileBytes,
      cancelled: () => _sendCancel || !mounted,
      onProgress: (copied, total) {
        if (!mounted) return;
        setState(() {
          _sendDone = copied;
          _sendTotal = total;
        });
      },
    );
    if (!mounted) return;
    setState(() {
      _sending = null;
      _sendDone = result.sent;
      _sendTotal = result.total;
      switch (result.status) {
        case CopyStatus.completed:
          _notice = '已发送 $name 到 ${target.nodeName} · ${target.podName}：$path';
        case CopyStatus.cancelled:
          _notice = '已取消发送，目标端的未完成传输已清理。';
        case CopyStatus.failed:
          _error = result.error ?? '发送失败。';
      }
    });
  }

  void _cancelSend() {
    if (_sending == null) return;
    setState(() => _sendCancel = true);
  }

  /// 把拖进来的文件按顺序传进 [dir]（空串表示 Pod 根目录）。一个失败不
  /// 影响后面的文件，结束时刷新目录并汇总结果。
  Future<void> _uploadFiles(
    List<({String name, String localPath})> files,
    String dir,
  ) async {
    final pod = _pod;
    if (pod == null || files.isEmpty) return;
    if (_busy) {
      setState(() => _notice = '已有传输在进行，等它结束再试。');
      return;
    }
    final sent = <String>[];
    final failed = <String>[];
    var cancelled = false;
    for (final file in files) {
      if (!mounted) return;
      final result = await _uploadOne(pod, file.name, file.localPath, dir);
      if (result == null) return;
      switch (result.status) {
        case UploadStatus.completed:
          sent.add(file.name);
        case UploadStatus.cancelled:
          cancelled = true;
        case UploadStatus.failed:
          failed.add('${file.name}：${result.error}');
      }
      if (cancelled) break;
    }
    if (!mounted) return;
    await _load();
    if (!mounted) return;
    final where = dir.isEmpty ? '根目录' : dir;
    setState(() {
      if (sent.isNotEmpty) {
        _notice = sent.length == 1
            ? '已上传 ${sent.single} 到 $where'
            : '已上传 ${sent.length} 个文件到 $where';
      }
      if (failed.isNotEmpty) _error = failed.join('；');
      if (cancelled && sent.isEmpty && failed.isEmpty) _notice = '已取消上传。';
    });
  }

  Future<UploadResult?> _uploadOne(
    Pod pod,
    String name,
    String localPath,
    String dir,
  ) async {
    final remote = dir.isEmpty ? name : '$dir/$name';
    setState(() {
      _uploading = name;
      _upDone = 0;
      _upTotal = 0;
      _upCancel = false;
      _upTransfer = null;
      _dragOver = false;
      _error = null;
      _notice = null;
    });
    final result = await uploadPodFile(
      operations: widget.operations,
      podId: pod.id,
      localPath: localPath,
      remotePath: remote,
      chunkBytes: _chunkBytes,
      chunksPerRequest: _chunksPerRequest,
      maxFileBytes: _maxFileBytes,
      cancelled: () => _upCancel || !mounted,
      openSource: widget.openSource,
      fileSize: widget.fileSize,
      onStarted: (id) {
        if (mounted) setState(() => _upTransfer = id);
      },
      onProgress: (stage, sent, total) {
        if (!mounted) return;
        setState(() {
          _upDone = sent;
          _upTotal = total;
        });
      },
    );
    if (!mounted) return null;
    setState(() {
      _uploading = null;
      _upTransfer = null;
      _upDone = result.sent;
      _upTotal = result.total;
    });
    return result;
  }

  void _cancelUpload() {
    if (_uploading == null) return;
    setState(() => _upCancel = true);
    final pod = _pod;
    final id = _upTransfer;
    if (pod == null || id == null) return;
    // 后端取消与在途分块可能竞争；界面按引擎返回的状态收尾。
    widget.operations.execute({
      'type': 'abort_upload',
      'pod_id': pod.id,
      'transfer_id': id,
    });
  }

  List<({String name, String localPath})> _dropped(DropDetails details) {
    final files = <({String name, String localPath})>[];
    for (final item in details.items) {
      if (item is! DropFileItem) continue;
      final path = item.localPath;
      if (path == null || path.isEmpty) continue;
      final base = path.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty);
      final name = item.name.isNotEmpty
          ? item.name
          : (base.isEmpty ? path : base.last);
      files.add((name: name, localPath: path));
    }
    return files;
  }

  Future<void> _onDrop(DropDetails details) async {
    if (mounted) setState(() => _dragOver = false);
    final files = _dropped(details);
    if (files.isEmpty) {
      setState(() => _error = '只接收本机文件；文件夹或纯文本不会被上传。');
      return;
    }
    await _uploadFiles(files, _path);
  }

  Future<void> _onDropInto(DropDetails details, String dir) async {
    if (mounted) setState(() => _dragOver = false);
    final files = _dropped(details);
    if (files.isEmpty) {
      setState(() => _error = '只接收本机文件；文件夹或纯文本不会被上传。');
      return;
    }
    await _uploadFiles(files, dir);
  }

  Future<void> _askUpload({String? dir}) async {
    final into = dir ?? _path;
    final where = into.isEmpty ? '根目录' : into;
    final path = await showDialog<String>(
      context: context,
      builder: (_) => _UploadDialog(where: where),
    );
    final trimmed = path?.trim() ?? '';
    if (trimmed.isEmpty || !mounted) return;
    final base = trimmed.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty);
    await _uploadFiles([
      (name: base.isEmpty ? trimmed : base.last, localPath: trimmed),
    ], into);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final pod = _pod;
    final permitted = _permitted;
    final downloading = _downloading;
    final content = Container(
      key: const ValueKey('terminal-files-panel'),
      decoration: BoxDecoration(
        color: c.surfaceSunken,
        border: Border(left: BorderSide(color: c.borderSubtle)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 6, 4),
            child: Row(
              children: [
                Icon(Icons.folder_open_rounded, size: 16, color: c.brand),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '远端文件',
                    style: context.text.titleMedium,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                IconButton(
                  key: const ValueKey('terminal-files-upload'),
                  tooltip: '上传本机文件…',
                  iconSize: 16,
                  visualDensity: VisualDensity.compact,
                  onPressed: pod == null || !permitted || _busy
                      ? null
                      : _askUpload,
                  icon: Icon(
                    Icons.upload_rounded,
                    color: _busy ? c.textMuted : c.textSecondary,
                  ),
                ),
                if (widget.onClose != null)
                  IconButton(
                    key: const ValueKey('terminal-files-close'),
                    tooltip: '收起文件面板',
                    iconSize: 16,
                    visualDensity: VisualDensity.compact,
                    onPressed: widget.onClose,
                    icon: Icon(Icons.close_rounded, color: c.textMuted),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 2),
            child: Row(
              children: [
                Icon(Icons.computer_outlined, size: 14, color: c.textMuted),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    widget.nodeName,
                    style: context.text.bodySmall,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (pod != null)
                  Text(
                    '${_entries.length} 项',
                    style: context.text.labelSmall?.copyWith(
                      color: c.textMuted,
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          if (pod == null)
            Padding(
              padding: const EdgeInsets.all(14),
              child: Text(
                '这台设备还没有 Pod。文件浏览被限制在 Pod 内，请先在计算页创建一个。',
                key: const ValueKey('terminal-files-no-pods'),
                style: context.text.bodySmall,
              ),
            )
          else if (!permitted)
            Padding(
              padding: const EdgeInsets.all(14),
              child: Text(
                '当前凭据无权读取这台设备的 Pod 文件。',
                key: const ValueKey('terminal-files-forbidden'),
                style: context.text.bodySmall?.copyWith(color: c.warning),
              ),
            )
          else ...[
            if (widget.pods.length > 1)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: PopupMenuButton<int>(
                  tooltip: '切换 Pod',
                  initialValue: _podIndex,
                  onSelected: (index) {
                    setState(() {
                      _podIndex = index;
                      _path = '';
                    });
                    _load();
                  },
                  itemBuilder: (_) => [
                    for (var i = 0; i < widget.pods.length; i++)
                      PopupMenuItem(value: i, child: Text(widget.pods[i].name)),
                  ],
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 7,
                    ),
                    decoration: BoxDecoration(
                      color: c.surfaceRaised,
                      borderRadius: BorderRadius.circular(
                        context.metrics.radiusSm,
                      ),
                      border: Border.all(color: c.borderSubtle),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            pod.name,
                            style: context.text.bodySmall,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        Icon(
                          Icons.expand_more_rounded,
                          size: 16,
                          color: c.textMuted,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            _Breadcrumb(
              path: _path,
              busy: _loading,
              onJump: _busy ? null : _jump,
              onUp: _path.isEmpty || _busy ? null : _up,
              onRefresh: _load,
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 4, 14, 4),
                child: Text(
                  _error!,
                  key: const ValueKey('terminal-files-error'),
                  style: context.text.bodySmall?.copyWith(color: c.critical),
                ),
              ),
            if (_notice != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 4, 14, 4),
                child: Text(
                  _notice!,
                  key: const ValueKey('terminal-files-notice'),
                  style: context.text.bodySmall?.copyWith(color: c.good),
                ),
              ),
            if (_loading) const LinearProgressIndicator(minHeight: 2),
            Expanded(
              // 空白处右键打开目录菜单；列表行自己的右键会先接管事件。
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onSecondaryTapDown: (details) =>
                    _blankMenu(details.globalPosition),
                child: _entries.isEmpty && !_loading
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(20),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.folder_open_outlined,
                                size: 30,
                                color: c.textMuted,
                              ),
                              const SizedBox(height: 8),
                              Text(
                                _path.isEmpty ? '这个 Pod 还是空的' : '目录是空的',
                                key: const ValueKey('terminal-files-empty'),
                                style: context.text.bodyMedium,
                              ),
                              const SizedBox(height: 4),
                              Text(
                                '可以上传本机文件，或把文件拖到此处。',
                                style: context.text.bodySmall?.copyWith(
                                  color: c.textMuted,
                                ),
                                textAlign: TextAlign.center,
                              ),
                            ],
                          ),
                        ),
                      )
                    : ListView.builder(
                        primary: false,
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        itemCount: _entries.length,
                        itemBuilder: (context, index) {
                          final entry = _entries[index];
                          return _FileRow(
                            key: ValueKey('terminal-file-${entry['name']}'),
                            entry: entry,
                            busy: _busy,
                            onOpen: () => _open(entry),
                            onMenu: (at) => _rowMenu(at, entry),
                            onDropFiles:
                                widget.enableDrop &&
                                    entry['directory'] == true &&
                                    !_busy
                                ? (details) => _onDropInto(
                                    details,
                                    _child(entry['name'] as String),
                                  )
                                : null,
                          );
                        },
                      ),
              ),
            ),
            if (_uploading != null)
              _UploadBar(
                name: _uploading!,
                done: _upDone,
                total: _upTotal,
                onCancel: _cancelUpload,
              ),
            if (_sending != null)
              _SendBar(
                name: _sending!,
                done: _sendDone,
                total: _sendTotal,
                onCancel: _cancelSend,
              ),
            if (downloading != null)
              _DownloadBar(
                name: downloading,
                done: _done,
                total: _total,
                onCancel: () => setState(() => _cancel = true),
              ),
          ],
        ],
      ),
    );
    if (!widget.enableDrop) return content;
    return DropTarget(
      key: const ValueKey('terminal-files-drop'),
      acceptedKinds: const {DropItemKind.file},
      enabled: pod != null && permitted && !_busy,
      onWillAccept: (_) => !_busy,
      onEnter: (_) => setState(() => _dragOver = true),
      onLeave: () => setState(() => _dragOver = false),
      onDrop: _onDrop,
      child: Stack(
        children: [
          content,
          if (_dragOver)
            Positioned.fill(
              child: IgnorePointer(
                child: _DropHint(where: _path.isEmpty ? '根目录' : _path),
              ),
            ),
        ],
      ),
    );
  }
}

class _Breadcrumb extends StatelessWidget {
  const _Breadcrumb({
    required this.path,
    required this.busy,
    required this.onJump,
    required this.onUp,
    required this.onRefresh,
  });

  final String path;
  final bool busy;
  final ValueChanged<String>? onJump;
  final Future<void> Function()? onUp;
  final Future<void> Function() onRefresh;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final parts = path.isEmpty ? const <String>[] : path.split('/');
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 6, 6, 2),
      child: Row(
        children: [
          IconButton(
            key: const ValueKey('terminal-files-up'),
            tooltip: '上一级',
            iconSize: 16,
            visualDensity: VisualDensity.compact,
            onPressed: onUp,
            icon: Icon(Icons.arrow_upward_rounded, color: c.textSecondary),
          ),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              reverse: true,
              child: Row(
                children: [
                  _crumb(context, '根目录', '', parts.isEmpty ? null : onJump),
                  for (var i = 0; i < parts.length; i++) ...[
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 14,
                      color: c.textMuted,
                    ),
                    _crumb(
                      context,
                      parts[i],
                      parts.sublist(0, i + 1).join('/'),
                      i == parts.length - 1 ? null : onJump,
                    ),
                  ],
                ],
              ),
            ),
          ),
          IconButton(
            key: const ValueKey('terminal-files-refresh'),
            tooltip: '刷新',
            iconSize: 16,
            visualDensity: VisualDensity.compact,
            onPressed: busy ? null : onRefresh,
            icon: Icon(Icons.refresh_rounded, color: c.textSecondary),
          ),
        ],
      ),
    );
  }

  Widget _crumb(
    BuildContext context,
    String label,
    String path,
    ValueChanged<String>? onJump,
  ) => PressFeedback(
    onTap: onJump == null ? null : () => onJump(path),
    pressedScale: 1,
    builder: (context, s) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
      decoration: BoxDecoration(
        color: s.pressed
            ? context.cet.textPrimary.withValues(alpha: 0.1)
            : (s.hovered || s.focused
                  ? context.cet.textPrimary.withValues(alpha: 0.05)
                  : Colors.transparent),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: context.text.bodySmall?.copyWith(
          color: onJump == null ? context.cet.textPrimary : context.cet.brand,
        ),
      ),
    ),
  );
}

class _FileRow extends StatelessWidget {
  const _FileRow({
    super.key,
    required this.entry,
    required this.busy,
    required this.onOpen,
    required this.onMenu,
    this.onDropFiles,
  });

  final Map<String, dynamic> entry;
  final bool busy;
  final VoidCallback onOpen;
  final ValueChanged<Offset> onMenu;

  /// 目录行本身也是投放点：拖到文件夹上就传进那个目录。
  final Future<void> Function(DropDetails details)? onDropFiles;

  void _openMenuFromButton(BuildContext context) {
    final box = context.findRenderObject() as RenderBox?;
    final origin = box == null
        ? Offset.zero
        : box.localToGlobal(Offset(box.size.width, box.size.height));
    onMenu(origin);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final folder = entry['directory'] == true;
    final bytes = entry['bytes'];
    final name = '${entry['name']}';
    final row = PressFeedback(
      onTap: busy ? null : onOpen,
      onSecondaryTapDown: (details) => onMenu(details.globalPosition),
      pressedScale: 1,
      builder: (context, s) => Container(
        decoration: BoxDecoration(
          color: s.pressed
              ? c.textPrimary.withValues(alpha: 0.1)
              : (s.hovered || s.focused
                    ? c.textPrimary.withValues(alpha: 0.05)
                    : Colors.transparent),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
          child: Row(
            children: [
              Icon(
                folder ? Icons.folder_rounded : Icons.description_rounded,
                size: 16,
                color: folder ? c.brand : c.textMuted,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  name,
                  style: context.text.bodySmall?.copyWith(color: c.textPrimary),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (!folder && bytes is int)
                Text(transferBytes(bytes), style: context.text.bodySmall),
              Builder(
                builder: (buttonContext) => IconButton(
                  key: ValueKey('terminal-file-menu-$name'),
                  tooltip: '文件操作',
                  padding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  onPressed: () => _openMenuFromButton(buttonContext),
                  icon: Icon(Icons.more_horiz_rounded, color: c.textMuted),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (onDropFiles == null) return row;
    return DropTarget(
      acceptedKinds: const {DropItemKind.file},
      onDrop: onDropFiles!,
      child: row,
    );
  }
}

class _DownloadBar extends StatelessWidget {
  const _DownloadBar({
    required this.name,
    required this.done,
    required this.total,
    required this.onCancel,
  });

  final String name;
  final int done, total;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final progress = total <= 0 ? null : (done / total).clamp(0.0, 1.0);
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        color: c.surfaceRaised,
        border: Border(top: BorderSide(color: c.borderSubtle)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '正在下载 $name',
                  style: context.text.bodySmall,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              TermAction(
                '取消',
                key: const ValueKey('terminal-files-cancel'),
                tone: ActionTone.danger,
                onTap: onCancel,
              ),
            ],
          ),
          const SizedBox(height: 6),
          LinearProgressIndicator(
            key: const ValueKey('terminal-files-progress'),
            value: progress,
            minHeight: 3,
          ),
          const SizedBox(height: 4),
          Text(
            total <= 0
                ? '正在读取文件信息…'
                : '已下载 ${transferBytes(done)} / ${transferBytes(total)}',
            style: context.text.bodySmall,
          ),
        ],
      ),
    );
  }
}

class _UploadBar extends StatelessWidget {
  const _UploadBar({
    required this.name,
    required this.done,
    required this.total,
    required this.onCancel,
  });

  final String name;
  final int done, total;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final progress = total <= 0 ? null : (done / total).clamp(0.0, 1.0);
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        color: c.surfaceRaised,
        border: Border(top: BorderSide(color: c.borderSubtle)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.upload_rounded, size: 14, color: c.brand),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '正在上传 $name',
                  style: context.text.bodySmall,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              TermAction(
                '取消',
                key: const ValueKey('terminal-files-upload-cancel'),
                tone: ActionTone.danger,
                onTap: onCancel,
              ),
            ],
          ),
          const SizedBox(height: 6),
          LinearProgressIndicator(
            key: const ValueKey('terminal-files-upload-progress'),
            value: progress,
            minHeight: 3,
          ),
          const SizedBox(height: 4),
          Text(
            total <= 0
                ? '正在读取源文件…'
                : '已上传 ${transferBytes(done)} / ${transferBytes(total)}',
            style: context.text.bodySmall,
          ),
        ],
      ),
    );
  }
}

/// 设备间复制的进度条。取消时引擎会同时清理目标端的未完成传输。
class _SendBar extends StatelessWidget {
  const _SendBar({
    required this.name,
    required this.done,
    required this.total,
    required this.onCancel,
  });

  final String name;
  final int done, total;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final progress = total <= 0 ? null : (done / total).clamp(0.0, 1.0);
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        color: c.surfaceRaised,
        border: Border(top: BorderSide(color: c.borderSubtle)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.send_rounded, size: 14, color: c.brand),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '正在发送 $name',
                  style: context.text.bodySmall,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              TermAction(
                '取消',
                key: const ValueKey('terminal-files-send-cancel'),
                tone: ActionTone.danger,
                onTap: onCancel,
              ),
            ],
          ),
          const SizedBox(height: 6),
          LinearProgressIndicator(
            key: const ValueKey('terminal-files-send-progress'),
            value: progress,
            minHeight: 3,
          ),
          const SizedBox(height: 4),
          Text(
            total <= 0
                ? '正在读取源文件信息…'
                : '已复制 ${transferBytes(done)} / ${transferBytes(total)}',
            style: context.text.bodySmall,
          ),
        ],
      ),
    );
  }
}

/// 拖动文件悬停在面板上时的提示层。
class _DropHint extends StatelessWidget {
  const _DropHint({required this.where});

  final String where;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final radius = BorderRadius.circular(context.metrics.radiusMd);
    return Container(
      key: const ValueKey('terminal-files-drop-hint'),
      margin: const EdgeInsets.all(7),
      decoration: BoxDecoration(
        color: c.brandSoft,
        borderRadius: radius,
        border: Border.all(color: c.brand.withValues(alpha: 0.55), width: 1.5),
      ),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.cloud_upload_rounded, size: 30, color: c.brand),
              const SizedBox(height: 10),
              Text(
                '松开上传到 $where',
                textAlign: TextAlign.center,
                style: context.text.labelMedium?.copyWith(color: c.textPrimary),
              ),
              const SizedBox(height: 4),
              Text(
                '文件会传进当前 Pod 目录；同名文件不会被覆盖。',
                textAlign: TextAlign.center,
                style: context.text.bodySmall,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 目标路径对话框。控制器跟着对话框自己的 State 走：弹层退场动画结束前
/// 不能被提前释放。
class _TargetDialog extends StatefulWidget {
  const _TargetDialog({required this.name, required this.initial});

  final String name, initial;

  @override
  State<_TargetDialog> createState() => _TargetDialogState();
}

class _TargetDialogState extends State<_TargetDialog> {
  late final _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('下载「${widget.name}」'),
    content: SizedBox(
      width: 480,
      child: TextField(
        key: const ValueKey('terminal-files-target'),
        controller: _controller,
        autofocus: true,
        decoration: const InputDecoration(
          labelText: '本机目标绝对路径',
          helperText: '目标目录需已存在；同名文件不会被覆盖；未完成的部分保留在 .part。',
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const ValueKey('terminal-files-confirm'),
        onPressed: () => Navigator.pop(context, _controller.text.trim()),
        child: const Text('开始下载'),
      ),
    ],
  );
}

/// 单行名称输入：新建文件夹与重命名共用。
class _TextInputDialog extends StatefulWidget {
  const _TextInputDialog({
    required this.title,
    required this.label,
    required this.confirm,
    required this.prefix,
    this.initial = '',
  });

  final String title, label, confirm, prefix, initial;

  @override
  State<_TextInputDialog> createState() => _TextInputDialogState();
}

class _TextInputDialogState extends State<_TextInputDialog> {
  late final _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final value = _controller.text.trim();
    if (value.isNotEmpty) Navigator.pop(context, value);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: SizedBox(
      width: 420,
      child: TextField(
        key: ValueKey('${widget.prefix}-name'),
        controller: _controller,
        autofocus: true,
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(
          labelText: widget.label,
          helperText: '名称只能在同一层目录内，不能包含 /。',
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        key: ValueKey('${widget.prefix}-confirm'),
        onPressed: _submit,
        child: Text(widget.confirm),
      ),
    ],
  );
}

/// 新建一个 UTF-8 文本文件（后端上限 256 KiB，创建型不会覆盖）。
class _NewFileDialog extends StatefulWidget {
  const _NewFileDialog();

  @override
  State<_NewFileDialog> createState() => _NewFileDialogState();
}

class _NewFileDialogState extends State<_NewFileDialog> {
  final _name = TextEditingController();
  final _text = TextEditingController();

  @override
  void dispose() {
    _name.dispose();
    _text.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _name.text.trim();
    if (name.isEmpty) return;
    Navigator.pop(context, (name: name, text: _text.text));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('新建文本文件'),
    content: SizedBox(
      width: 560,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            key: const ValueKey('terminal-files-newfile-name'),
            controller: _name,
            autofocus: true,
            decoration: const InputDecoration(
              labelText: '文件名',
              helperText: '例如 notes.txt',
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const ValueKey('terminal-files-newfile-content'),
            controller: _text,
            minLines: 6,
            maxLines: 10,
            style: const TextStyle(
              fontFamily: monoFamily,
              fontFamilyFallback: monoFamilyFallback,
              fontSize: 12,
            ),
            decoration: const InputDecoration(
              labelText: '内容',
              alignLabelWithHint: true,
              helperText: '上限 256 KiB；不会覆盖同名文件。',
            ),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const ValueKey('terminal-files-newfile-confirm'),
        onPressed: _submit,
        child: const Text('创建'),
      ),
    ],
  );
}

/// 选择目标设备上的 Pod 与目标相对路径。
class _SendDialog extends StatefulWidget {
  const _SendDialog({
    required this.name,
    required this.sourcePath,
    required this.targets,
  });

  final String name, sourcePath;
  final List<RemotePodTarget> targets;

  @override
  State<_SendDialog> createState() => _SendDialogState();
}

class _SendDialogState extends State<_SendDialog> {
  var _index = 0;
  late final _path = TextEditingController(text: widget.name);

  @override
  void dispose() {
    _path.dispose();
    super.dispose();
  }

  void _submit() {
    final path = _path.text.trim();
    if (path.isEmpty) return;
    Navigator.pop(context, (target: widget.targets[_index], path: path));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('发送「${widget.name}」'),
    content: SizedBox(
      width: 520,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('源路径：${widget.sourcePath}', style: context.text.bodySmall),
          const SizedBox(height: 12),
          DropdownButtonFormField<int>(
            key: const ValueKey('terminal-files-send-target'),
            initialValue: _index,
            decoration: const InputDecoration(labelText: '目标设备 / Pod'),
            items: [
              for (var i = 0; i < widget.targets.length; i++)
                DropdownMenuItem(
                  value: i,
                  child: Text(
                    '${widget.targets[i].nodeName} · ${widget.targets[i].podName}',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: (value) => setState(() => _index = value ?? 0),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const ValueKey('terminal-files-send-path'),
            controller: _path,
            onSubmitted: (_) => _submit(),
            decoration: const InputDecoration(
              labelText: '目标 Pod 内的相对路径',
              helperText: '同名文件不会被覆盖；目录结构需已存在。',
            ),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const ValueKey('terminal-files-send-confirm'),
        onPressed: _submit,
        child: const Text('开始发送'),
      ),
    ],
  );
}

class _UploadDialog extends StatefulWidget {
  const _UploadDialog({required this.where});

  final String where;

  @override
  State<_UploadDialog> createState() => _UploadDialogState();
}

class _UploadDialogState extends State<_UploadDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() => Navigator.pop(context, _controller.text.trim());

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('上传到「${widget.where}」'),
    content: SizedBox(
      width: 480,
      child: TextField(
        key: const ValueKey('terminal-files-upload-path'),
        controller: _controller,
        autofocus: true,
        onSubmitted: (_) => _submit(),
        decoration: const InputDecoration(
          labelText: '本机源文件绝对路径',
          helperText: '也可以直接把文件拖进文件面板；上传不会覆盖同名文件。',
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const ValueKey('terminal-files-upload-confirm'),
        onPressed: _submit,
        child: const Text('开始上传'),
      ),
    ],
  );
}
