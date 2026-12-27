import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as path;

import '../../../design/tokens.dart';
import 'direct_backend.dart';
import 'profiles.dart';
import 'documents.dart';
import 'panels.dart';
import 'sftp_io.dart';
import 'bundle.dart';
import 'transfer_panel.dart';

class FileDesk extends StatefulWidget {
  const FileDesk(this.link, this.label, {super.key});
  final SecureLink link;
  final String label;
  @override
  State<FileDesk> createState() => _FileDeskState();
}

typedef _Item = ({String name, bool folder, bool regular, int size});

class _FileDeskState extends State<FileDesk> {
  SftpClient? sftp;
  String local = mobileDocuments ? transferDirectory().path : homePath(),
      remote = '.';
  List<_Item> left = [], right = [];
  bool busy = false, showRemote = true, dragging = false;
  String message = '';
  Transfer? job;
  FolderJob? folderJob;
  String activeFile = '';
  bool publishing = false, resumable = false;
  bool streaming = false;
  int completedItems = 0;
  TransferControl? get gate =>
      job?.control ?? (streaming ? folderJob?.control : null);
  TransferSample sample() {
    final batch = folderJob;
    return (
      title: batch == null
          ? activeFile
          : batch.totalItems == 0
          ? '正在核对清单'
          : '$completedItems/${batch.totalItems} · ${batch.current}',
      bytes: count,
      total: batch?.totalBytes ?? total,
      finishing: publishing,
      resumable: resumable,
    );
  }

  final selection = <String>{};
  bool selecting = false;
  Future<void> groupAction(String mode, [String? only]) async {
    final names = only == null ? selection.toList() : [only];
    if (names.isEmpty || sftp == null) return;
    final packing = mode == 'archive';
    final expand = mode == 'extract';
    String? name;
    if (packing) {
      name = await inputValue(
        context,
        '创建远端归档',
        value: 'bundle.zip',
        hint: '支持 .zip 和 .tar.gz',
        action: '创建',
      );
      if (name == null || !mounted) return;
      checkedName(name);
      if (!name.endsWith('.zip') && !name.endsWith('.tar.gz')) {
        throw StateError('请使用 .zip 或 .tar.gz');
      }
    } else if (!await approveAction(
          context,
          expand ? '下载并解包？' : '下载所选内容？',
          '${names.length} 项 → ${localLabel(local)}\n将在新目录中保存。'
          '${expand ? '解包最多 1,024 项、32 MiB。' : '分块下载，最多 4,096 项、16 GiB。'}',
          action: '下载',
        ) ||
        !mounted) {
      return;
    }
    streaming = !packing && !expand;
    final batch = folderJob = FolderJob(
      sftp!,
      progress: (n, b) {
        if (streaming) {
          completedItems = n;
          count = b;
          return;
        }
        if (mounted) {
          setState(
            () => message = '$n 项 · ${(b / 1048576).toStringAsFixed(1)} MiB',
          );
        }
      },
    );
    setState(() {});
    try {
      if (packing) {
        await batch.archive(remote, names, name!);
        if (!mounted) return;
        await browse(true, remote);
        message = '远端归档已创建 · $name';
      } else {
        final dest = await batch.download(
          remote,
          names,
          Directory(local),
          extract: expand,
        );
        if (!mounted) return;
        await browse(false, dest.path);
        showRemote = false;
        message = '已保存到 ${path.basename(dest.path)}';
      }
      selection.clear();
      selecting = false;
    } finally {
      folderJob = null;
    }
  }

  int count = 0, total = 0;
  @override
  void initState() {
    super.initState();
    unawaited(run(refresh));
  }

  @override
  void dispose() {
    job?.cancelled = true;
    folderJob?.cancelled = true;
    sftp?.close().ignore();
    super.dispose();
  }

  Future<void> run(Future<void> Function() action) async {
    if (busy) return;
    setState(() {
      busy = true;
      message = '';
      count = 0;
      total = 0;
      completedItems = 0;
      activeFile = '';
      publishing = false;
      streaming = false;
      resumable = false;
    });
    try {
      await action();
    } catch (e) {
      message = safeError(e);
    } finally {
      job = null;
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> refresh() async {
    if (sftp == null) {
      final channel = await widget.link.client.sftp().timeout(
        const Duration(seconds: 15),
      );
      if (!mounted) {
        await channel.close();
        return;
      }
      sftp = channel;
    }
    await browse(true, remote);
    await browse(false, local);
  }

  Future<void> browse(bool far, String folder) async {
    final items = <_Item>[];
    if (far) {
      final real = await sftp!.absolute(folder);
      for (final file in await sftp!.listdir(real)) {
        final name = file.filename;
        if (name == '.' ||
            name == '..' ||
            name.contains('/') ||
            name.contains('\x00')) {
          continue;
        }
        final a = file.attr;
        items.add((
          name: name,
          folder: a.isDirectory,
          regular: a.isFile,
          size: a.size ?? 0,
        ));
      }
      if (remote != real) selection.clear();
      selection.removeWhere((s) => !items.any((e) => e.name == s));
      remote = real;
      right = items;
    } else {
      final dir = Directory(folder).absolute;
      if (mobileDocuments) {
        final root = await transferDirectory().resolveSymbolicLinks();
        final resolved = await dir.resolveSymbolicLinks();
        if (resolved != root && !path.isWithin(root, resolved)) {
          throw StateError('仅能浏览应用的传输目录');
        }
      }
      await for (final entity in dir.list(followLinks: false)) {
        if (!mounted) return;
        items.add((
          name: path.basename(entity.path),
          folder: entity is Directory,
          regular: entity is File,
          size: 0,
        ));
      }
      local = dir.path;
      left = items;
    }
    items.sort(
      (a, b) => a.folder == b.folder
          ? a.name.toLowerCase().compareTo(b.name.toLowerCase())
          : a.folder
          ? -1
          : 1,
    );
  }

  String localLabel(String folder) {
    if (!mobileDocuments) return folder;
    final sub = path.relative(folder, from: transferDirectory().path);
    return sub == '.' ? '传输目录' : '传输目录 / $sub';
  }

  Future<void> uploadDocument() => withUploadDocument((file, name) async {
    if (!mounted) return;
    await transfer(false, (
      name: name,
      folder: false,
      regular: true,
      size: await file.length(),
    ), selected: file);
  });

  Future<void> transfer(bool far, _Item item, {File? selected}) async {
    if (!mounted) return;
    final file = checkedName(item.name);
    final dest = far ? local : remote;
    if (!await approveAction(
          context,
          far ? '下载文件' : '上传文件',
          '$file\n→ ${far ? localLabel(dest) : dest}\n同名文件不会被覆盖。',
          action: far ? '下载' : '上传',
        ) ||
        !mounted) {
      return;
    }
    if (far) {
      final task = await DownloadTicket.create(
        sftp!,
        widget.link.origin,
        path.posix.join(remote, file),
        Directory(local),
      );
      if (!mounted) {
        await task.discard();
        return;
      }
      return _download(task);
    }
    activeFile = '上传 · $file';
    final tx = job = Transfer(
      sftp!,
      onProgress: (n, size) {
        count = n;
        total = size;
      },
    );
    setState(() {});
    await tx.upload(
      selected ?? File(path.join(local, file)),
      remote,
      name: file,
    );
    if (!mounted) return;
    await browse(true, dest);
    message = '$file 已传输 · ${byteLabel(count)}';
  }

  Future<void> _download(DownloadTicket task) async {
    if (mobileDocuments) {
      final root = await transferDirectory().resolveSymbolicLinks();
      final target = await task.target.parent.resolveSymbolicLinks();
      if (root != target && !path.isWithin(root, target)) {
        await task.discard();
        throw StateError('目标位置不在传输目录中');
      }
    }
    if (!mounted) {
      await task.discard();
      return;
    }
    final file = path.basename(task.target.path);
    activeFile = '下载 · $file';
    count = task.done;
    total = task.expected.size;
    resumable = task.expected.modified != null;
    final tx = job = Transfer(
      sftp!,
      disconnected: () => widget.link.closed,
      onProgress: (n, size) {
        count = n;
        total = size;
      },
    );
    setState(() {});
    final digest = await task.run(
      tx,
      widget.link.origin,
      publishing: () {
        publishing = true;
      },
    );
    if (!mounted) return;
    await browse(false, task.target.parent.path);
    message =
        '$file 已传输 · ${byteLabel(count)} · SHA-256 ${digest.toString().substring(0, 12)}…';
  }

  Future<void> _pending(DownloadTicket task, bool resume) async {
    if (!await approveAction(
          context,
          resume ? '继续下载？' : '清除下载断点？',
          '${task.remote}\n→ ${localLabel(task.target.parent.path)}\n已保存 ${byteLabel(task.done)}。'
          '${resume ? '将核对本机摘要与远端文件信息。' : '将删除本机临时数据。'}',
          action: resume ? '继续下载' : '清除',
        ) ||
        !mounted) {
      return;
    }
    if (resume) {
      await _download(task);
    } else {
      await task.discard();
      message = '已清除断点';
    }
  }

  Future<void> operation(String key, _Item item) async {
    if (['archive', 'extract', 'folder'].contains(key)) {
      await groupAction(key, item.name);
      return;
    }
    final source = path.posix.join(remote, item.name);
    if (key == 'edit') {
      final tx = Transfer(sftp!);
      final text = await tx.readText(source);
      if (!mounted) return;
      final changed = await inputValue(
        context,
        item.name,
        value: text,
        lines: 16,
        action: '检查并保存',
      );
      if (changed == null || changed == text || !mounted) return;
      if (!await approveAction(
        context,
        '保存远端修改？',
        '将覆盖 $source。若文件已在其他位置变更会停止保存。',
        action: '保存',
      )) {
        return;
      }
      await tx.saveText(source, text, changed);
    } else if (key == 'rename') {
      final name = await inputValue(context, '重命名', value: item.name);
      if (name == null || name == item.name) return;
      final dest = path.posix.join(remote, checkedName(name));
      try {
        await sftp!.stat(dest, followLink: false);
        throw StateError('目标文件已存在');
      } on SftpStatusError catch (e) {
        if (e.code != SftpStatusCode.noSuchFile) rethrow;
      }
      await sftp!.rename(source, dest);
    } else if (key == 'delete') {
      if (!await approveAction(
        context,
        '删除远端项目？',
        '将直接删除 $source，无法撤销。只允许删除文件或空目录。',
        action: '删除',
      )) {
        return;
      }
      if (item.folder) {
        await sftp!.rmdir(source);
      } else {
        await sftp!.remove(source);
      }
    }
    await browse(true, remote);
  }

  Future<void> dropFiles(DropDetails details) async {
    if (!mounted) return;
    setState(() => dragging = false);
    if (busy || mobileDocuments || sftp == null) return;
    await run(() async {
      final files = <String, File>{};
      var bytes = 0;
      for (final item in details.items) {
        final source = item is DropFileItem ? item.localPath : null;
        if (source == null ||
            !path.isAbsolute(source) ||
            await FileSystemEntity.type(source, followLinks: false) !=
                FileSystemEntityType.file) {
          throw StateError('请拖入本机普通文件，暂不接收目录、链接或虚拟文件');
        }
        final name = checkedName(path.basename(source));
        if (files.containsKey(name) ||
            right.any((entry) => entry.name == name)) {
          throw StateError('存在同名文件「$name」，本批未上传');
        }
        final file = files[name] = File(source);
        bytes += await file.length();
      }
      if (files.isEmpty || !mounted) return;
      final names = files.keys.take(8).join('\n');
      final more = files.length > 8 ? '\n另有 ${files.length - 8} 个文件' : '';
      if (!await approveAction(
            context,
            '上传 ${files.length} 个文件？',
            '$names$more\n\n共 $bytes B\n→ ${widget.label} · $remote\n遇到冲突时停止，不会覆盖已有文件。',
            action: '上传',
          ) ||
          !mounted) {
        return;
      }
      var finished = 0, sent = 0;
      total = bytes;
      final tx = job = Transfer(
        sftp!,
        onProgress: (n, _) {
          count = sent + n;
        },
      );
      try {
        for (final entry in files.entries) {
          if (!mounted) return;
          tx.check();
          activeFile = '上传 ${finished + 1}/${files.length} · ${entry.key}';
          setState(() {});
          if (await FileSystemEntity.type(
                entry.value.path,
                followLinks: false,
              ) !=
              FileSystemEntityType.file) {
            throw StateError('源文件已变更');
          }
          await tx.upload(entry.value, remote);
          sent = count;
          finished++;
        }
        message = '已上传 $finished 个文件 · $sent B';
      } catch (e) {
        message = '已完成 $finished/${files.length} · ${safeError(e)}';
      } finally {
        if (mounted) await browse(true, remote);
      }
    });
  }

  Widget remotePane() {
    if (mobileDocuments) return pane(true);
    return DropTarget(
      key: const ValueKey('direct-sftp-drop'),
      acceptedKinds: const {DropItemKind.file},
      enabled: !busy && sftp != null,
      onWillAccept: (_) => !busy && sftp != null,
      onEnter: (_) => setState(() => dragging = true),
      onLeave: () => setState(() => dragging = false),
      onDrop: dropFiles,
      child: Column(
        children: [
          Expanded(child: pane(true)),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            color: dragging
                ? context.cet.brand.withValues(alpha: .14)
                : context.cet.surfaceBase,
            child: Row(
              children: [
                Icon(
                  Icons.cloud_upload_outlined,
                  size: 18,
                  color: context.cet.brand,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    dragging ? '松开后核对上传清单' : '拖入文件可批量上传到当前目录',
                    style: context.text.bodySmall,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget pane(bool far) {
    final c = context.cet;
    final folder = far ? remote : local;
    final p = far ? path.posix : path.context;
    final items = far ? right : left;
    final phoneLocal = !far && mobileDocuments;
    final root = phoneLocal && path.equals(folder, transferDirectory().path);
    return Column(
      children: [
        Container(
          color: c.surfaceBase,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          child: Row(
            children: [
              IconButton(
                tooltip: '上级目录',
                onPressed: busy || root
                    ? null
                    : () => run(() => browse(far, p.dirname(folder))),
                icon: const Icon(Icons.arrow_upward_rounded, size: 17),
              ),
              Expanded(
                child: InkWell(
                  onTap: busy || phoneLocal
                      ? null
                      : () => run(() async {
                          final input = await inputValue(
                            context,
                            '跳转到目录',
                            value: folder,
                          );
                          if (input != null && input.trim().isNotEmpty) {
                            await browse(far, input.trim());
                          }
                        }),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        far ? '远端 · ${widget.label}' : '本机',
                        style: context.text.titleSmall,
                        overflow: TextOverflow.ellipsis,
                      ),
                      Text(
                        far ? folder : localLabel(folder),
                        style: context.text.bodySmall,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textDirection: TextDirection.ltr,
                      ),
                      Text(
                        '${items.length} 项',
                        style: context.text.labelSmall?.copyWith(
                          color: c.textMuted,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              IconButton(
                tooltip: '新建文件夹',
                onPressed: busy
                    ? null
                    : () => run(() async {
                        final input = await inputValue(context, '新建文件夹');
                        if (input == null) return;
                        final dest = p.join(folder, checkedName(input.trim()));
                        if (far) {
                          await sftp!.mkdir(dest);
                        } else {
                          await Directory(dest).create();
                        }
                        await browse(far, folder);
                      }),
                icon: const Icon(Icons.create_new_folder_outlined, size: 19),
              ),
            ],
          ),
        ),
        Expanded(
          child: items.isEmpty
              ? Center(child: Text(busy ? '正在读取…' : '目录为空'))
              : ListView.builder(
                  itemCount: items.length,
                  itemBuilder: (_, i) {
                    final item = items[i];
                    return InkWell(
                      onTap: busy
                          ? null
                          : item.folder
                          ? () => run(
                              () => browse(far, p.join(folder, item.name)),
                            )
                          : null,
                      child: Padding(
                        padding: const EdgeInsets.only(left: 14, right: 3),
                        child: SizedBox(
                          height: 46,
                          child: Row(
                            children: [
                              if (far &&
                                  selecting &&
                                  (item.regular || item.folder))
                                Checkbox(
                                  key: ValueKey('sftp-select-${item.name}'),
                                  value: selection.contains(item.name),
                                  onChanged: busy
                                      ? null
                                      : (v) => setState(() {
                                          if (v == true) {
                                            selection.add(item.name);
                                          } else {
                                            selection.remove(item.name);
                                          }
                                        }),
                                )
                              else
                                Icon(
                                  item.folder
                                      ? Icons.folder_rounded
                                      : item.regular
                                      ? Icons.insert_drive_file_outlined
                                      : Icons.link_rounded,
                                  size: 20,
                                  color: item.folder
                                      ? c.brand
                                      : c.textSecondary,
                                ),
                              const SizedBox(width: 9),
                              Expanded(
                                child: Tooltip(
                                  message: item.name,
                                  child: Text(
                                    item.name,
                                    style: context.text.bodyMedium,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ),
                              if (!far && mobileDocuments && item.regular)
                                IconButton(
                                  tooltip: '存到系统文件',
                                  icon: const Icon(Icons.ios_share, size: 18),
                                  onPressed: busy
                                      ? null
                                      : () => run(() async {
                                          if (await exportDocument(
                                            File(path.join(local, item.name)),
                                          )) {
                                            message = '已导出到系统文件';
                                          }
                                        }),
                                ),
                              if (item.regular)
                                IconButton(
                                  key: ValueKey(
                                    'sftp-${far ? 'download' : 'upload'}-${item.name}',
                                  ),
                                  tooltip: far ? '下载到本机' : '上传到远端',
                                  onPressed: busy
                                      ? null
                                      : () => run(() => transfer(far, item)),
                                  icon: Icon(
                                    far
                                        ? Icons.download_rounded
                                        : Icons.upload_rounded,
                                    size: 18,
                                  ),
                                ),
                              if (far)
                                PopupMenuButton<String>(
                                  enabled: !busy,
                                  tooltip: '远端操作',
                                  onSelected: (k) =>
                                      run(() => operation(k, item)),
                                  itemBuilder: (_) => [
                                    if (item.folder)
                                      const PopupMenuItem(
                                        value: 'folder',
                                        child: Text('下载整个目录'),
                                      ),
                                    if (item.regular || item.folder)
                                      const PopupMenuItem(
                                        value: 'archive',
                                        child: Text('创建远端归档'),
                                      ),
                                    if (item.regular &&
                                        RegExp(
                                          r'\.(zip|tar|tar\.gz|tgz)$',
                                          caseSensitive: false,
                                        ).hasMatch(item.name))
                                      const PopupMenuItem(
                                        value: 'extract',
                                        child: Text('下载并解包'),
                                      ),
                                    if (item.regular &&
                                        item.size <= Transfer.maxText)
                                      const PopupMenuItem(
                                        value: 'edit',
                                        child: Text('编辑文本'),
                                      ),
                                    const PopupMenuItem(
                                      value: 'rename',
                                      child: Text('重命名'),
                                    ),
                                    const PopupMenuItem(
                                      value: 'delete',
                                      child: Text('删除'),
                                    ),
                                  ],
                                ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => DeskDialog(
    title: 'SFTP 文件',
    subtitle: widget.label,
    icon: Icons.folder_copy_rounded,
    width: 1040,
    height: 680,
    actions: [
      IconButton(
        tooltip: selecting ? '退出多选' : '多选远端文件',
        onPressed: busy
            ? null
            : () => setState(() {
                selecting = !selecting;
                selection.clear();
                showRemote = true;
              }),
        icon: Icon(
          selecting ? Icons.check_box_rounded : Icons.checklist_rounded,
        ),
      ),
      IconButton(
        tooltip: '刷新',
        onPressed: busy ? null : () => run(refresh),
        icon: const Icon(Icons.refresh_rounded),
      ),
    ],
    child: Column(
      children: [
        if (selecting)
          Padding(
            padding: const EdgeInsets.all(8),
            child: Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.folder_zip_outlined, size: 17),
                  label: Text('归档 · ${selection.length}'),
                  onPressed: busy || selection.isEmpty
                      ? null
                      : () => run(() => groupAction('archive')),
                ),
                FilledButton.icon(
                  icon: const Icon(Icons.download_rounded, size: 17),
                  label: const Text('批量下载'),
                  onPressed: busy || selection.isEmpty
                      ? null
                      : () => run(() => groupAction('folder')),
                ),
              ],
            ),
          ),
        if (folderJob != null && !streaming)
          TextButton.icon(
            onPressed: () => folderJob?.cancelled = true,
            icon: const Icon(Icons.cancel_outlined),
            label: const Text('取消归档或传输'),
          ),
        if (mobileDocuments && !selecting)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 4),
            child: SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: busy || sftp == null
                    ? null
                    : () => run(uploadDocument),
                icon: const Icon(Icons.upload_file_rounded, size: 18),
                label: const Text('从系统文件上传 · 最大 256 MB'),
              ),
            ),
          ),
        if (gate case final control?)
          TransferPanel(
            key: ObjectKey(control),
            control: control,
            sample: sample,
          )
        else if (busy)
          LinearProgressIndicator(
            value: total == 0 ? null : (count / total).clamp(0, 1),
          ),
        if (!busy &&
            sftp != null &&
            DownloadTicket.pending(widget.link.origin).isNotEmpty)
          PendingDownloads(
            items: DownloadTicket.pending(widget.link.origin),
            onResume: (t) => run(() => _pending(t, true)),
            onDelete: (t) => run(() => _pending(t, false)),
          ),
        if (message.isNotEmpty) InlineAlert(message),
        Expanded(
          child: LayoutBuilder(
            builder: (_, box) => box.maxWidth < 620
                ? Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.all(8),
                        child: SegmentedButton<bool>(
                          segments: const [
                            ButtonSegment(value: false, label: Text('本机')),
                            ButtonSegment(value: true, label: Text('远端')),
                          ],
                          selected: {showRemote},
                          onSelectionChanged: (s) =>
                              setState(() => showRemote = s.single),
                        ),
                      ),
                      Expanded(child: showRemote ? remotePane() : pane(false)),
                    ],
                  )
                : Row(
                    children: [
                      Expanded(child: pane(false)),
                      const VerticalDivider(width: 1),
                      Expanded(child: remotePane()),
                    ],
                  ),
          ),
        ),
      ],
    ),
  );
}
