import 'dart:convert';

import 'package:cet_app/core/blake3.dart';
import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/live_operations.dart';
import 'package:cet_app/core/protocol.dart';
import 'package:cet_app/data/models.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/features/compute/copy_pod_file.dart';
import 'package:cet_app/features/compute/download_panel.dart';
import 'package:cet_app/features/compute/upload_panel.dart';
import 'package:cet_app/features/terminal/terminal_files.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _nodeId = 'host-a';
const _podId = 'host-a/files';

Pod _pod({String id = _podId, String name = 'files'}) => Pod(
  id: id,
  nodeId: _nodeId,
  name: name,
  tier: IsolationTier.t1,
  state: PodState.ready,
  usedGb: 0,
  quotaGb: 4,
  cpuCores: 1,
  memQuotaGb: 1,
);

class _FilesCore implements LiveOperations {
  CoreAccess access = const CoreAccess('owner');
  bool failListing = false;
  final queries = <Map<String, Object?>>[];
  final commands = <Map<String, Object?>>[];
  final uploads = <String, List<int>>{};
  final finished = <String, List<int>>{};
  final completed = <String>[];

  /// 本机可上传的文件；键是绝对路径。
  final localFiles = <String, List<int>>{
    '/tmp/report.txt': utf8.encode('uploaded!'),
  };

  final tree = <String, List<Map<String, Object?>>>{
    '': [
      {'name': 'logs', 'directory': true, 'bytes': 0},
      {'name': 'notes.txt', 'directory': false, 'bytes': 11},
    ],
    'logs': [
      {'name': 'run.log', 'directory': false, 'bytes': 7},
    ],
  };

  final contents = <String, String>{
    'notes.txt': 'hello files',
    'logs/run.log': 'boot ok',
  };

  Uint8List _bytes(String path) =>
      Uint8List.fromList(utf8.encode(contents[path] ?? ''));

  @override
  CoreAccess accessFor(String nodeId) => access;

  @override
  Capabilities capabilitiesFor(String nodeId) => const Capabilities(
    screenCapture: false,
    inputInjection: false,
    isolationTiers: [],
    gpu: false,
    pty: true,
  );

  @override
  List<CoreConnection> get connections => const [];

  @override
  Future<CmdResult> execute(Map<String, Object?> command) async {
    commands.add(Map.of(command));
    final path = command['path'] as String?;
    switch (command['type']) {
      case 'begin_upload':
        if (_exists(path!)) {
          return const CmdResult(ok: false, errorCode: 'conflict');
        }
        uploads[path] = List<int>.filled(
          (command['size_bytes'] as num).toInt(),
          0,
        );
        return CmdResult(ok: true, data: {'id': 'tx-$path'});
      case 'write_upload_chunk' || 'write_upload_chunks':
        final remote = (command['transfer_id'] as String).substring(3);
        final chunks = command['type'] == 'write_upload_chunk'
            ? [command['data_base64'] as String]
            : (command['data_base64'] as List).cast<String>();
        _write(remote, (command['offset'] as num).toInt(), chunks);
        return CmdResult(
          ok: true,
          data: {'received_bytes': uploads[remote]!.length},
        );
      case 'complete_upload':
        final remote = (command['transfer_id'] as String).substring(3);
        completed.add(remote);
        final bytes = uploads.remove(remote)!;
        finished[remote] = List<int>.of(bytes);
        final parts = remote.split('/');
        final dir = parts.length <= 1
            ? ''
            : parts.sublist(0, parts.length - 1).join('/');
        tree.putIfAbsent(dir, () => []).add({
          'name': parts.last,
          'directory': false,
          'bytes': bytes.length,
        });
        return const CmdResult(ok: true);
      case 'abort_upload':
        return const CmdResult(ok: true);
      case 'create_directory':
        final path = command['path'] as String;
        if (_exists(path) || !_parentExists(path)) {
          return const CmdResult(ok: false, errorCode: 'conflict');
        }
        _add(path, directory: true);
        return const CmdResult(ok: true);
      case 'write_file':
        final path = command['path'] as String;
        if (_exists(path) || !_parentExists(path)) {
          return const CmdResult(ok: false, errorCode: 'conflict');
        }
        contents[path] = command['content'] as String;
        _add(path, directory: false, bytes: contents[path]!.length);
        return const CmdResult(ok: true);
      case 'rename_file':
        final from = command['from'] as String;
        final to = command['to'] as String;
        if (!_exists(from)) {
          return const CmdResult(ok: false, errorCode: 'not_found');
        }
        if (_exists(to) || !_parentExists(to)) {
          return const CmdResult(ok: false, errorCode: 'conflict');
        }
        final entry = _take(from);
        _add(
          to,
          directory: entry['directory'] == true,
          bytes: entry['bytes'] as int? ?? 0,
        );
        final content = contents.remove(from);
        if (content != null) contents[to] = content;
        return const CmdResult(ok: true);
      case 'delete_file':
        final path = command['path'] as String;
        if (!_exists(path)) {
          return const CmdResult(ok: false, errorCode: 'not_found');
        }
        _take(path);
        contents.remove(path);
        return const CmdResult(ok: true);
    }
    throw StateError('Unexpected command: $command');
  }

  bool _parentExists(String path) {
    final parts = path.split('/');
    if (parts.length <= 1) return true;
    final dir = parts.sublist(0, parts.length - 1).join('/');
    return tree.containsKey(dir);
  }

  bool _exists(String path) {
    final parts = path.split('/');
    final dir = parts.length <= 1
        ? ''
        : parts.sublist(0, parts.length - 1).join('/');
    return (tree[dir] ?? const []).any((e) => e['name'] == parts.last);
  }

  void _add(String path, {required bool directory, int bytes = 0}) {
    final parts = path.split('/');
    final dir = parts.length <= 1
        ? ''
        : parts.sublist(0, parts.length - 1).join('/');
    tree.putIfAbsent(dir, () => []).add({
      'name': parts.last,
      'directory': directory,
      'bytes': bytes,
    });
  }

  Map<String, Object?> _take(String path) {
    final parts = path.split('/');
    final dir = parts.length <= 1
        ? ''
        : parts.sublist(0, parts.length - 1).join('/');
    final list = tree[dir]!;
    final index = list.indexWhere((e) => e['name'] == parts.last);
    return list.removeAt(index).cast<String, Object?>();
  }

  void _write(String path, int offset, List<String> chunks) {
    final target = uploads[path]!;
    var at = offset;
    for (final chunk in chunks) {
      final bytes = base64Decode(chunk);
      target.setRange(at, at + bytes.length, bytes);
      at += bytes.length;
    }
  }

  @override
  Future<CmdResult> query(Map<String, Object?> query) async {
    queries.add(Map.of(query));
    if (query['type'] == 'files') {
      if (failListing) {
        return const CmdResult(ok: false, errorCode: 'forbidden');
      }
      return CmdResult(
        ok: true,
        data: {'entries': tree[query['path']] ?? const []},
      );
    }
    if (query['type'] == 'transfers') {
      return const CmdResult(
        ok: true,
        data: {
          'transfers': <Object?>[],
          'chunk_bytes': 65536,
          'chunks_per_request': 1,
          'max_file_bytes': 1 << 20,
        },
      );
    }
    if (query['type'] == 'read_file') {
      final content = contents[query['path']];
      if (content == null) {
        return const CmdResult(ok: false, errorCode: 'not_found');
      }
      return CmdResult(ok: true, data: {'content': content});
    }
    if (query['type'] == 'file_info') {
      final bytes = _bytes(query['path'] as String);
      return CmdResult(
        ok: true,
        data: {
          'path': query['path'],
          'size_bytes': bytes.length,
          'blake3': blake3Hex(bytes),
        },
      );
    }
    if (query['type'] == 'read_file_chunk' ||
        query['type'] == 'read_file_chunks') {
      final bytes = _bytes(query['path'] as String);
      final offset = (query['offset'] as num).toInt();
      final limit = (query['limit'] as num).toInt();
      final count = query['type'] == 'read_file_chunk'
          ? 1
          : (query['count'] as num?)?.toInt() ?? 1;
      final parts = <String>[];
      var at = offset;
      for (var i = 0; i < count && at < bytes.length; i++) {
        final end = (at + limit).clamp(0, bytes.length);
        parts.add(base64Encode(bytes.sublist(at, end)));
        at = end;
      }
      return CmdResult(
        ok: true,
        data: {
          'offset': offset,
          'size_bytes': bytes.length,
          'eof': at == bytes.length,
          'data_base64': query['type'] == 'read_file_chunk'
              ? (parts.isEmpty ? '' : parts.first)
              : parts,
        },
      );
    }
    throw StateError('Unexpected query: $query');
  }
}

class _MemorySource implements UploadSource {
  _MemorySource(this.bytes);

  final List<int> bytes;
  int _at = 0;
  bool closed = false;

  @override
  Future<Uint8List> read(int length) async {
    final end = (_at + length).clamp(0, bytes.length);
    final slice = Uint8List.fromList(bytes.sublist(_at, end));
    _at = end;
    return slice;
  }

  @override
  Future<void> rewind() async => _at = 0;

  @override
  Future<void> close() async => closed = true;
}

class _Sink implements DownloadSink {
  final bytes = <int>[];
  bool published = false, discarded = false, closed = false;

  @override
  int get existing => bytes.length;

  @override
  Future<Uint8List> readAt(int offset, int length) async =>
      Uint8List.fromList(bytes.sublist(offset, bytes.length));

  @override
  Future<void> append(List<int> chunk) async => bytes.addAll(chunk);

  @override
  Future<void> publish() async => published = true;

  @override
  Future<void> discard() async => discarded = true;

  @override
  Future<void> close() async => closed = true;
}

Future<_Sink> _panel(
  WidgetTester tester,
  _FilesCore core, {
  List<Pod>? pods,
  _Sink? sink,
  List<RemotePodTarget> remoteTargets = const [],
}) async {
  final opened = sink ?? _Sink();
  tester.view.physicalSize = const Size(900, 700);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(
        body: SizedBox(
          width: 360,
          height: 660,
          child: TerminalFilesPanel(
            nodeId: _nodeId,
            nodeName: 'Studio Mac',
            operations: core,
            pods: pods ?? [_pod()],
            remoteTargets: remoteTargets,
            enableDrop: false,
            openSink: (target, meta) async => opened,
            defaultTarget: (name) => '/tmp/$name',
            openSource: (path) async =>
                _MemorySource(core.localFiles[path] ?? const []),
            fileSize: (path) async {
              final bytes = core.localFiles[path];
              if (bytes == null) throw StateError('missing $path');
              return bytes.length;
            },
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return opened;
}

Finder _row(String name) => find.byKey(ValueKey('terminal-file-$name'));

Future<void> _openMenu(WidgetTester tester, String name, String choice) async {
  await tester.tap(find.byKey(ValueKey('terminal-file-menu-$name')));
  await tester.pumpAndSettle();
  await tester.tap(find.text(choice));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('按目录浏览：文件夹在前，可以进子目录再回到根目录', (tester) async {
    final core = _FilesCore();
    await _panel(tester, core);

    expect(find.byKey(const ValueKey('terminal-files-panel')), findsOneWidget);
    expect(find.text('Studio Mac'), findsOneWidget);
    expect(_row('logs'), findsOneWidget);
    expect(_row('notes.txt'), findsOneWidget);
    expect(
      tester.getTopLeft(_row('logs')).dy,
      lessThan(tester.getTopLeft(_row('notes.txt')).dy),
      reason: '文件夹排在文件前面',
    );
    expect(core.queries.where((q) => q['type'] == 'files').first, {
      'type': 'files',
      'pod_id': _podId,
      'path': '',
    });

    await tester.tap(_row('logs'));
    await tester.pumpAndSettle();
    expect(_row('run.log'), findsOneWidget);
    expect(_row('notes.txt'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('terminal-files-up')));
    await tester.pumpAndSettle();
    expect(_row('notes.txt'), findsOneWidget);
    expect(core.queries.where((q) => q['type'] == 'files').last['path'], '');
  });

  testWidgets('点文件预览文本，菜单可以复制相对路径', (tester) async {
    final core = _FilesCore();
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await _panel(tester, core);

    await tester.tap(_row('notes.txt'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('terminal-files-preview')),
      findsOneWidget,
    );
    expect(find.text('hello files'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('terminal-files-preview')), findsNothing);

    await _openMenu(tester, 'notes.txt', '复制相对路径');
    // 剪贴板写入经过平台通道，回到界面还要一帧。
    await tester.pump(const Duration(milliseconds: 50));
    expect(copied, 'notes.txt');
    expect(find.textContaining('已复制相对路径：notes.txt'), findsOneWidget);
  });

  testWidgets('下载到本机：分块取回、校验后发布，并给出完成提示', (tester) async {
    final core = _FilesCore();
    final sink = await _panel(tester, core);

    await _openMenu(tester, 'notes.txt', '下载到本机…');
    final field = tester.widget<TextField>(
      find.byKey(const ValueKey('terminal-files-target')),
    );
    expect(field.controller!.text, '/tmp/notes.txt');

    await tester.tap(find.byKey(const ValueKey('terminal-files-confirm')));
    await tester.pumpAndSettle();

    expect(find.text('已下载到 /tmp/notes.txt'), findsOneWidget);
    expect(utf8.decode(sink.bytes), 'hello files');
    expect(sink.published, isTrue);
    expect(sink.discarded, isFalse);
    expect(sink.closed, isTrue);
    expect(
      core.queries.where((q) => q['type'] == 'file_info').single['path'],
      'notes.txt',
    );
  });

  testWidgets('面板提供上传入口，传输期间不会发命令', (tester) async {
    final core = _FilesCore();
    await _panel(tester, core);

    expect(find.byKey(const ValueKey('terminal-files-upload')), findsOneWidget);
    expect(core.commands, isEmpty);
  });

  testWidgets('上传本机文件到当前目录，完成后刷新列表', (tester) async {
    final core = _FilesCore();
    await _panel(tester, core);

    await tester.tap(find.byKey(const ValueKey('terminal-files-upload')));
    await tester.pumpAndSettle();
    expect(find.text('上传到「根目录」'), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('terminal-files-upload-path')),
      '/tmp/report.txt',
    );
    await tester.tap(
      find.byKey(const ValueKey('terminal-files-upload-confirm')),
    );
    await tester.pumpAndSettle();

    expect(find.text('已上传 report.txt 到 根目录'), findsOneWidget);
    expect(_row('report.txt'), findsOneWidget);
    expect(utf8.decode(core.finished['report.txt'] ?? const []), 'uploaded!');
    expect(core.completed, ['report.txt']);
    expect(core.commands.first['type'], 'begin_upload');
    expect(core.commands.first['path'], 'report.txt');
    expect(core.commands.last['type'], 'complete_upload');
  });

  testWidgets('上传到当前打开的目录，而不是 Pod 根目录', (tester) async {
    final core = _FilesCore();
    await _panel(tester, core);

    await tester.tap(_row('logs'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('terminal-files-upload')));
    await tester.pumpAndSettle();
    expect(find.text('上传到「logs」'), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('terminal-files-upload-path')),
      '/tmp/report.txt',
    );
    await tester.tap(
      find.byKey(const ValueKey('terminal-files-upload-confirm')),
    );
    await tester.pumpAndSettle();

    expect(find.text('已上传 report.txt 到 logs'), findsOneWidget);
    expect(core.completed, ['logs/report.txt']);
    expect(_row('report.txt'), findsOneWidget);
  });

  testWidgets('同名文件不会被覆盖，并说明原因', (tester) async {
    final core = _FilesCore()
      ..localFiles['/tmp/notes.txt'] = utf8.encode('replacement');
    await _panel(tester, core);

    await tester.tap(find.byKey(const ValueKey('terminal-files-upload')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('terminal-files-upload-path')),
      '/tmp/notes.txt',
    );
    await tester.tap(
      find.byKey(const ValueKey('terminal-files-upload-confirm')),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('目标文件已存在，上传不会覆盖。'), findsOneWidget);
    expect(core.completed, isEmpty);
    expect(_contentsOf(core, 'notes.txt'), 'hello files');
  });

  testWidgets('没有读权限时直接说明，不发起文件查询', (tester) async {
    final core = _FilesCore()..access = const CoreAccess('readonly');
    await _panel(tester, core);

    expect(
      find.byKey(const ValueKey('terminal-files-forbidden')),
      findsOneWidget,
    );
    expect(_row('notes.txt'), findsNothing);
    expect(core.queries.where((q) => q['type'] == 'files'), isEmpty);
  });

  testWidgets('设备没有 Pod 时提示先创建', (tester) async {
    final core = _FilesCore();
    await _panel(tester, core, pods: []);

    expect(
      find.byKey(const ValueKey('terminal-files-no-pods')),
      findsOneWidget,
    );
    expect(core.queries, isEmpty);
  });

  testWidgets('读取目录失败时显示原因并可重试', (tester) async {
    final core = _FilesCore()..failListing = true;
    await _panel(tester, core);

    expect(find.byKey(const ValueKey('terminal-files-error')), findsOneWidget);
    expect(find.text('当前凭据无权读取这个 Pod 的文件。'), findsOneWidget);

    core.failListing = false;
    await tester.tap(find.byKey(const ValueKey('terminal-files-refresh')));
    await tester.pumpAndSettle();
    expect(_row('notes.txt'), findsOneWidget);
  });

  testWidgets('右键文件行接管菜单，列出预览、下载、发送与删除', (tester) async {
    final core = _FilesCore();
    await _panel(tester, core);

    await tester.tapAt(
      tester.getCenter(_row('notes.txt')),
      buttons: kSecondaryButton,
    );
    await tester.pumpAndSettle();

    expect(find.text('预览内容'), findsOneWidget);
    expect(find.text('下载到本机…'), findsOneWidget);
    expect(find.text('发送到另一台设备…'), findsOneWidget);
    expect(find.text('复制相对路径'), findsOneWidget);
    expect(find.text('重命名…'), findsOneWidget);
    expect(find.text('删除文件…'), findsOneWidget);
    expect(find.text('刷新'), findsOneWidget);
    expect(find.byKey(const ValueKey('context-menu-title')), findsOneWidget);
  });

  testWidgets('右键空白处可以新建文件夹与文本文件', (tester) async {
    final core = _FilesCore();
    await _panel(tester, core);

    await tester.tapAt(const Offset(180, 520), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('新建文件夹…'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('terminal-files-folder-name')),
      'docs',
    );
    await tester.tap(
      find.byKey(const ValueKey('terminal-files-folder-confirm')),
    );
    await tester.pumpAndSettle();

    expect(core.commands.last, {
      'type': 'create_directory',
      'pod_id': _podId,
      'path': 'docs',
    });
    expect(find.text('已创建目录 docs'), findsOneWidget);
    expect(_row('docs'), findsOneWidget);

    await tester.tapAt(const Offset(180, 520), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('新建文本文件…'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('terminal-files-newfile-name')),
      'todo.txt',
    );
    await tester.enterText(
      find.byKey(const ValueKey('terminal-files-newfile-content')),
      '- ship it',
    );
    await tester.tap(
      find.byKey(const ValueKey('terminal-files-newfile-confirm')),
    );
    await tester.pumpAndSettle();

    expect(core.contents['todo.txt'], '- ship it');
    expect(core.commands.last['type'], 'write_file');
    expect(find.text('已创建文件 todo.txt'), findsOneWidget);
  });

  testWidgets('右键重命名与删除都发真实命令并刷新列表', (tester) async {
    final core = _FilesCore();
    await _panel(tester, core);

    await _openMenu(tester, 'notes.txt', '重命名…');
    await tester.enterText(
      find.byKey(const ValueKey('terminal-files-rename-name')),
      'readme.txt',
    );
    await tester.tap(
      find.byKey(const ValueKey('terminal-files-rename-confirm')),
    );
    await tester.pumpAndSettle();

    expect(core.commands.last, {
      'type': 'rename_file',
      'pod_id': _podId,
      'from': 'notes.txt',
      'to': 'readme.txt',
    });
    expect(_row('readme.txt'), findsOneWidget);
    expect(_row('notes.txt'), findsNothing);

    await _openMenu(tester, 'readme.txt', '删除文件…');
    await tester.tap(
      find.byKey(const ValueKey('terminal-files-delete-confirm')),
    );
    await tester.pumpAndSettle();

    expect(core.commands.last, {
      'type': 'delete_file',
      'pod_id': _podId,
      'path': 'readme.txt',
    });
    expect(_row('readme.txt'), findsNothing);
    expect(find.text('已删除 readme.txt'), findsOneWidget);
  });

  testWidgets('发送到另一台设备：读源 Pod、写目标 Pod，完成后提示路径', (tester) async {
    final core = _FilesCore();
    await _panel(
      tester,
      core,
      remoteTargets: const [
        RemotePodTarget(
          nodeId: 'host-b',
          nodeName: 'Remote',
          podId: 'host-b/drop',
          podName: 'drop',
        ),
      ],
    );

    await _openMenu(tester, 'notes.txt', '发送到另一台设备…');
    expect(find.text('源路径：notes.txt'), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('terminal-files-send-path')),
      'incoming.txt',
    );
    await tester.tap(find.byKey(const ValueKey('terminal-files-send-confirm')));
    await tester.pumpAndSettle();

    expect(
      find.text('已发送 notes.txt 到 Remote · drop：incoming.txt'),
      findsOneWidget,
    );
    expect(
      utf8.decode(core.finished['incoming.txt'] ?? const []),
      'hello files',
    );
    final begin = core.commands.firstWhere((c) => c['type'] == 'begin_upload');
    expect(begin['pod_id'], 'host-b/drop');
    expect(begin['path'], 'incoming.txt');
    expect(core.completed, contains('incoming.txt'));
  });

  testWidgets('目标路径指向已存在文件时不会覆盖，并说明原因', (tester) async {
    final core = _FilesCore();
    await _panel(
      tester,
      core,
      remoteTargets: const [
        RemotePodTarget(
          nodeId: 'host-b',
          nodeName: 'Remote',
          podId: 'host-b/drop',
          podName: 'drop',
        ),
      ],
    );

    await _openMenu(tester, 'notes.txt', '发送到另一台设备…');
    await tester.enterText(
      find.byKey(const ValueKey('terminal-files-send-path')),
      'notes.txt',
    );
    await tester.tap(find.byKey(const ValueKey('terminal-files-send-confirm')));
    await tester.pumpAndSettle();

    expect(find.textContaining('目标文件已存在，上传不会覆盖。'), findsOneWidget);
    expect(core.completed, isEmpty);
    expect(_contentsOf(core, 'notes.txt'), 'hello files');
  });
}

String _contentsOf(_FilesCore core, String path) => core.contents[path] ?? '';
