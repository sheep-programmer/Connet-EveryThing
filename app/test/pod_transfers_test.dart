import 'dart:async';
import 'dart:typed_data';
import 'dart:convert';

import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/core/blake3.dart';
import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/core_repository.dart';
import 'package:cet_app/core/protocol.dart';
import 'package:cet_app/data/models.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/design/widgets/term.dart';
import 'package:cet_app/features/compute/download_panel.dart';
import 'package:cet_app/features/compute/pod_transfers.dart';
import 'package:cet_app/features/compute/pod_workbench.dart';
import 'package:cet_app/features/compute/upload_panel.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _podId = 'host-a/files';
const _otherPod = 'host-a/other';
const _path = 'datasets/真实二进制数据.bin';
const _created = 1793088000000;
const _expires = 1793091600000;

Map<String, Object?> _transfer({
  String id = 'upload-1',
  String podId = _podId,
  String path = _path,
  String status = 'uploading',
  int size = 131072,
  int received = 65536,
}) => {
  'id': id,
  'pod_id': podId,
  'path': path,
  'status': status,
  'size_bytes': size,
  'received_bytes': received,
  'blake3': List.filled(64, 'a').join(),
  'created_at_ms': _created,
  'expires_at_ms': _expires,
};

CmdResult _listing(List<Map<String, Object?>> entries, {int? writeAhead}) =>
    CmdResult(
      ok: true,
      data: {
        'transfers': entries,
        'chunk_bytes': 65536,
        'chunks_per_request': 4,
        'max_file_bytes': 1073741824,
        // ignore: use_null_aware_elements
        if (writeAhead != null) 'write_ahead_bytes': writeAhead,
      },
    );

class _TransferCore implements JsonCore {
  CoreAccess access = const CoreAccess('owner');
  bool demo = false, online = true;

  /// 模拟后端是否通告写入窗口；null 表示不返回该字段（旧后端）。
  int? writeAhead = 4 * 65536;
  final queries = <Map<String, Object?>>[];
  final commands = <Map<String, Object?>>[];
  List<Map<String, Object?>> records = [_transfer()];
  CmdResult? queryFailure, abortResult;
  Object? queryException, abortException;
  // 上传链路：记录收到的分块并累计字节，用于校验真实上传流程。
  final uploadChunks = <({String transferId, int offset, List<int> bytes})>[];
  int uploadSize = 0;
  String uploadPath = _path;
  bool uploadCompleteCalled = false;
  int beginCalls = 0;
  CmdResult? beginFailure, chunkFailure, completeFailure;
  Completer<CmdResult>? deferredQuery, deferredAbort;
  final controller = StreamController<CoreEvent>.broadcast(sync: true);
  // 下载链路：远端文件内容与读请求记录。
  final remote = <String, Uint8List>{};
  final readRequests = <Map<String, Object?>>[];
  CmdResult? infoFailure, readFailure;

  /// 把某个远端文件读坏，用于驱动哈希校验失败的路径。
  bool corruptReads = false;

  @override
  CoreInfo get info => CoreInfo.fromJson({
    'mode': demo ? 'demo' : 'local',
    'name': 'transfer-test',
    'backend': 'rust',
    'protocol_version': 1,
    'abi_version': 1,
  });
  @override
  CoreAccess accessFor(String nodeId) => access;
  @override
  List<CoreConnection> get connections => [];
  @override
  Stream<CoreEvent> get events => controller.stream;
  @override
  Future<MeshSnapshot> snapshot() async => MeshSnapshot(
    sharingEnabled: true,
    nodes: [
      MeshNode(
        id: 'host-a',
        name: 'File host',
        os: OsKind.linux,
        osVersion: 'Linux',
        kind: DeviceKind.server,
        online: online,
        path: PathInfo(kind: online ? PathKind.direct : PathKind.offline),
        hardware: 'test host',
        isSelf: true,
        pods: [
          for (final id in [_podId, _otherPod])
            Pod(
              id: id,
              nodeId: 'host-a',
              name: id.split('/').last,
              tier: IsolationTier.t1,
              state: PodState.ready,
              usedGb: 0,
              quotaGb: 4,
              cpuCores: 1,
              memQuotaGb: 1,
            ),
        ],
      ),
    ],
    jobs: [],
    approvals: [],
    events: [],
    endpoints: [],
  );

  @override
  Future<CmdResult> query(Map<String, Object?> query) async {
    // 启动时仓库预取历史曲线，与传输面板无关，也不应落入下面的传输分支。
    if (query['type'] == 'metrics') {
      return const CmdResult(ok: true, data: []);
    }
    queries.add(Map.of(query));
    if (query['type'] == 'files') {
      return const CmdResult(ok: true, data: {'entries': []});
    }
    if (query['type'] == 'file_info') {
      if (infoFailure case final failure?) return failure;
      final bytes = remote[query['path']];
      if (bytes == null) {
        return const CmdResult(ok: false, errorCode: 'not_found');
      }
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
      readRequests.add(Map.of(query));
      if (readFailure case final failure?) return failure;
      final bytes = remote[query['path']];
      if (bytes == null) {
        return const CmdResult(ok: false, errorCode: 'not_found');
      }
      final offset = (query['offset'] as num).toInt();
      final limit = (query['limit'] as num).toInt();
      final count = query['type'] == 'read_file_chunk'
          ? 1
          : (query['count'] as num?)?.toInt() ?? 1;
      final parts = <String>[];
      var at = offset;
      for (var i = 0; i < count && at < bytes.length; i++) {
        final end = (at + limit).clamp(0, bytes.length);
        final part = bytes.sublist(at, end);
        parts.add(base64Encode(corruptReads ? Uint8List(part.length) : part));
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
    if (query['type'] != 'transfers') {
      throw StateError('Unexpected query: $query');
    }
    if (queryException != null) throw queryException!;
    if (deferredQuery case final deferred?) return deferred.future;
    return queryFailure ??
        _listing([
          for (final record in records)
            if (record['pod_id'] == query['pod_id']) record,
        ], writeAhead: writeAhead);
  }

  @override
  Future<CmdResult> dispatch(Command command) => dispatchJson(command.toJson());
  @override
  Future<CmdResult> dispatchJson(Map<String, Object?> command) async {
    commands.add(Map.of(command));
    if (command['type'] == 'begin_upload') {
      beginCalls++;
      if (beginFailure case final failure?) return failure;
      uploadSize = (command['size_bytes'] as num?)?.toInt() ?? 0;
      uploadPath = command['path'] as String;
      uploadChunks.clear();
      uploadCompleteCalled = false;
      return CmdResult(
        ok: true,
        data: _transfer(
          id: 'upload-new',
          path: command['path'] as String,
          size: uploadSize,
          received: 0,
        ),
      );
    }
    if (command['type'] == 'write_upload_chunk' ||
        command['type'] == 'write_upload_chunks') {
      if (chunkFailure case final failure?) return failure;
      final encoded = command['type'] == 'write_upload_chunk'
          ? [command['data_base64'] as String]
          : (command['data_base64'] as List).cast<String>();
      var offset = (command['offset'] as num).toInt();
      for (final chunk in encoded) {
        final bytes = base64Decode(chunk);
        uploadChunks.add((
          transferId: command['transfer_id'] as String,
          offset: offset,
          bytes: bytes,
        ));
        offset += bytes.length;
      }
      // 像真实后端一样，确认值是连续前缀：逐字节标出已写的区间，缺口之后不计。
      var frontier = 0;
      final written = List<bool>.filled(uploadSize, false);
      for (final chunk in uploadChunks) {
        for (var i = 0; i < chunk.bytes.length; i++) {
          written[chunk.offset + i] = true;
        }
      }
      while (frontier < written.length && written[frontier]) {
        frontier++;
      }
      return CmdResult(
        ok: true,
        data: _transfer(
          id: 'upload-new',
          path: uploadPath,
          size: uploadSize,
          received: frontier,
        ),
      );
    }
    if (command['type'] == 'complete_upload') {
      if (completeFailure case final failure?) return failure;
      uploadCompleteCalled = true;
      return CmdResult(
        ok: true,
        data: _transfer(
          id: 'upload-new',
          status: 'completed',
          size: uploadSize,
          received: uploadSize,
        ),
      );
    }
    if (command['type'] != 'abort_upload') {
      throw StateError('Unexpected command: $command');
    }
    if (abortException != null) throw abortException!;
    if (deferredAbort case final deferred?) return deferred.future;
    if (abortResult case final result?) return result;
    final updated = {
      ...records.singleWhere((r) => r['id'] == command['transfer_id']),
      'status': 'aborted',
    };
    records = [
      for (final record in records)
        if (record['id'] == command['transfer_id']) updated else record,
    ];
    return CmdResult(ok: true, data: updated);
  }

  @override
  void pump() {}
  @override
  Future<void> dispose() => controller.close();
}

Future<CoreRepository> _repository(_TransferCore core) async {
  final repo = await CoreRepository.open(core);
  addTearDown(() async {
    repo.dispose();
    await core.dispose();
  });
  return repo;
}

/// 内存源文件句柄：与真实文件一样顺序读取，用于在没有磁盘的情况下驱动面板。
class _Source implements UploadSource {
  _Source(this.bytes);

  final Uint8List bytes;
  int _offset = 0;
  int reads = 0;
  int maxRead = 0;
  bool closed = false;

  @override
  Future<Uint8List> read(int length) async {
    reads++;
    if (length > maxRead) maxRead = length;
    final end = (_offset + length).clamp(0, bytes.length);
    final part = Uint8List.sublistView(bytes, _offset, end);
    _offset = end;
    return part;
  }

  @override
  Future<void> rewind() async => _offset = 0;

  @override
  Future<void> close() async => closed = true;
}

/// 内存接收端：`existing` 之前的字节视作上次留下的 `.part`。
class _Sink implements DownloadSink {
  _Sink({List<int> prefix = const []}) : bytes = [...prefix];

  final List<int> bytes;
  bool published = false, discarded = false, closed = false;
  int reads = 0;

  @override
  int get existing => bytes.length;

  @override
  Future<Uint8List> readAt(int offset, int length) async {
    reads++;
    final end = (offset + length).clamp(0, bytes.length);
    return Uint8List.fromList(bytes.sublist(offset, end));
  }

  @override
  Future<void> append(List<int> incoming) async => bytes.addAll(incoming);

  @override
  Future<void> publish() async => published = true;

  @override
  Future<void> discard() async {
    discarded = true;
    bytes.clear();
  }

  @override
  Future<void> close() async => closed = true;
}

Future<void> _panel(
  WidgetTester tester,
  CoreRepository repo, {
  String podId = _podId,
  bool online = true,
  Future<UploadSource> Function(String path)? openSource,
  Future<int> Function(String path)? fileSize,
  Future<DownloadSink> Function(String target, Map<String, Object?> meta)?
  openSink,
}) => tester.pumpWidget(
  MaterialApp(
    theme: buildTheme(Brightness.dark),
    home: Scaffold(
      body: SingleChildScrollView(
        child: PodTransfers(
          podId: podId,
          nodeId: 'host-a',
          operations: repo,
          online: online,
          uploadSource: openSource,
          uploadSize: fileSize,
          downloadSink: openSink,
        ),
      ),
    ),
  ),
);

Finder _action(String label) => find.byWidgetPredicate(
  (widget) => widget is TermAction && widget.label == label,
);
Finder get _abort => find.byKey(const ValueKey('abort-upload-upload-1'));
Finder get _confirm => find.byKey(const ValueKey('confirm-abort-upload'));

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  for (final size in [const Size(360, 800), const Size(1440, 1000)]) {
    testWidgets('live file panel renders real progress in dark $size', (
      tester,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final core = _TransferCore();
      final repo = await _repository(core);
      await tester.pumpWidget(
        CetApp(
          repo: repo,
          initialPath: '/shares/pods/$_podId',
          platformOverride: size.width < 600
              ? TargetPlatform.android
              : TargetPlatform.macOS,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(PodWorkbench), findsOneWidget);
      expect(find.byType(PodTransfers), findsOneWidget);
      expect(
        Theme.of(tester.element(find.byType(PodTransfers))).brightness,
        Brightness.dark,
      );
      await tester.ensureVisible(find.byType(PodTransfers));
      expect(find.text(_path), findsOneWidget);
      expect(find.text('上传中'), findsOneWidget);
      expect(find.text('已接收 64 KiB / 128 KiB · 50%'), findsOneWidget);
      expect(find.text('单文件上限 1 GiB · 分块 64 KiB'), findsOneWidget);
      final progress = tester.widget<LinearProgressIndicator>(
        find.byKey(const ValueKey('transfer-progress-upload-1')),
      );
      expect(progress.value, 0.5);
      expect(core.queries.where((q) => q['type'] == 'transfers'), [
        {'type': 'transfers', 'pod_id': _podId},
      ]);
      await _tap(
        tester,
        find.byKey(const ValueKey('transfer-details-upload-1')),
      );
      expect(find.text(_podId), findsWidgets);
      expect(find.text(List.filled(64, 'a').join()), findsOneWidget);
      expect(find.text('65536 / 131072 B'), findsOneWidget);
      expect(find.textContaining(' UTC'), findsWidgets);
      expect(_action('上传文件 · UPLOAD'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }

  for (final access in [
    const CoreAccess('readonly'),
    const CoreAccess('observer'),
    const CoreAccess('tenant', podId: _otherPod),
  ]) {
    testWidgets('${access.role}/${access.podId} has no transfer controls', (
      tester,
    ) async {
      final core = _TransferCore()..access = access;
      final repo = await _repository(core);
      await tester.pumpWidget(
        CetApp(repo: repo, initialPath: '/shares/pods/$_podId'),
      );
      await tester.pumpAndSettle();
      expect(find.byType(PodTransfers), findsNothing);
      expect(core.queries.where((q) => q['type'] == 'transfers'), isEmpty);
      expect(core.commands, isEmpty);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('Web DEMO file route never requests live transfer data', (
    tester,
  ) async {
    final core = _TransferCore()..demo = true;
    final repo = await _repository(core);
    await tester.pumpWidget(
      CetApp(repo: repo, initialPath: '/shares/pods/$_podId'),
    );
    await tester.pumpAndSettle();
    expect(find.byType(PodWorkbench), findsNothing);
    expect(find.byType(PodTransfers), findsNothing);
    expect(core.queries, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'scoped tenant cancels only a returned record after confirmation',
    (tester) async {
      final core = _TransferCore()
        ..access = const CoreAccess('tenant', podId: _podId);
      final repo = await _repository(core);
      await _panel(tester, repo);
      await tester.pumpAndSettle();
      await _tap(tester, _abort);
      expect(find.text('取消此上传？'), findsOneWidget);
      expect(core.commands, isEmpty);
      await _tap(tester, find.text('保留上传'));
      expect(core.commands, isEmpty);
      expect(find.text('上传中'), findsOneWidget);
      await _tap(tester, _abort);
      await _tap(tester, _confirm);
      expect(core.commands, [
        {'type': 'abort_upload', 'pod_id': _podId, 'transfer_id': 'upload-1'},
      ]);
      expect(core.records.single['status'], 'aborted');
      expect(find.text('已取消'), findsOneWidget);
      expect(find.text('已取消上传。'), findsOneWidget);
      expect(_abort, findsNothing);
      await _tap(tester, _action('刷新传输'));
      expect(find.text('已取消'), findsOneWidget);
    },
  );

  for (final status in ['completed', 'aborted', 'expired']) {
    testWidgets('$status remains explicit and cannot be cancelled', (
      tester,
    ) async {
      final core = _TransferCore()
        ..records = [_transfer(status: status, received: 131072)];
      final repo = await _repository(core);
      await _panel(tester, repo);
      await tester.pumpAndSettle();
      expect(
        find.text(
          {'completed': '已完成', 'aborted': '已取消', 'expired': '已过期'}[status]!,
        ),
        findsOneWidget,
      );
      expect(_abort, findsNothing);
      expect(core.commands, isEmpty);
    });
  }

  testWidgets(
    'refresh reads backend progress and status, never invents completion',
    (tester) async {
      final core = _TransferCore();
      final repo = await _repository(core);
      await _panel(tester, repo);
      await tester.pumpAndSettle();
      core.records = [_transfer(received: 131072)];
      await _tap(tester, _action('刷新传输'));
      expect(find.text('已接收 128 KiB / 128 KiB · 100%'), findsOneWidget);
      expect(find.text('上传中'), findsOneWidget);
      expect(find.text('已完成'), findsNothing);
      core.records = [_transfer(status: 'completed', size: 0, received: 0)];
      await _tap(tester, _action('刷新传输'));
      expect(find.text('已接收 0 B / 0 B · 100%'), findsOneWidget);
      expect(find.text('已完成'), findsOneWidget);
    },
  );

  testWidgets('right-clicking a transfer record offers copy and cancel', (
    tester,
  ) async {
    final core = _TransferCore();
    final repo = await _repository(core);
    await _panel(tester, repo);
    await tester.pumpAndSettle();
    final gesture = await tester.startGesture(
      tester.getCenter(find.byKey(const ValueKey('transfer-upload-1'))),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryButton,
    );
    await gesture.up();
    await tester.pumpAndSettle();

    expect(find.text('复制文件路径'), findsOneWidget);
    expect(find.text('复制传输 ID'), findsOneWidget);
    expect(find.text('复制 BLAKE3'), findsOneWidget);
    expect(find.byKey(const ValueKey('context-menu-abort')), findsOneWidget);
  });

  testWidgets('empty scope explains CLI upload and has no upload button', (
    tester,
  ) async {
    final core = _TransferCore()..records = [];
    final repo = await _repository(core);
    await _panel(tester, repo);
    await tester.pumpAndSettle();
    expect(find.textContaining('cet upload'), findsOneWidget);
    expect(_action('上传文件 · UPLOAD'), findsOneWidget);
    expect(_abort, findsNothing);
  });

  testWidgets('offline node hides previous records and reloads on reconnect', (
    tester,
  ) async {
    final core = _TransferCore();
    final repo = await _repository(core);
    await _panel(tester, repo);
    await tester.pumpAndSettle();
    await _panel(tester, repo, online: false);
    await tester.pumpAndSettle();
    expect(find.text(_path), findsNothing);
    expect(find.textContaining('节点离线'), findsOneWidget);
    expect(core.queries, hasLength(1));
    await _panel(tester, repo);
    await tester.pumpAndSettle();
    expect(core.queries, hasLength(2));
    expect(find.text(_path), findsOneWidget);
  });

  testWidgets(
    'query failure is visible and refresh recovers without fake records',
    (tester) async {
      final core = _TransferCore()
        ..queryFailure = const CmdResult(ok: false, errorCode: 'forbidden');
      final repo = await _repository(core);
      await _panel(tester, repo);
      await tester.pumpAndSettle();
      expect(find.textContaining('文件权限'), findsOneWidget);
      expect(find.textContaining('暂无可见'), findsNothing);
      expect(find.text(_path), findsNothing);
      core.queryFailure = null;
      await _tap(tester, _action('刷新传输'));
      expect(find.text(_path), findsOneWidget);
      core.queryException = StateError('connection lost');
      await _tap(tester, _action('刷新传输'));
      expect(find.textContaining('无法读取传输记录'), findsOneWidget);
      expect(find.text(_path), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  for (final invalid in [
    _transfer(received: 131073),
    _transfer(podId: _otherPod),
    _transfer(status: 'new-unknown-status'),
  ]) {
    testWidgets('invalid transfer is not displayed: $invalid', (tester) async {
      final core = _TransferCore()..queryFailure = _listing([invalid]);
      final repo = await _repository(core);
      await _panel(tester, repo);
      await tester.pumpAndSettle();
      expect(find.textContaining('无法读取传输记录'), findsOneWidget);
      expect(find.text(_path), findsNothing);
      expect(_abort, findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('failed abort preserves last status and requires refresh', (
    tester,
  ) async {
    final core = _TransferCore()
      ..abortResult = const CmdResult(
        ok: false,
        errorCode: 'conflict',
        errorMessage: 'transfer is already completed',
      );
    final repo = await _repository(core);
    await _panel(tester, repo);
    await tester.pumpAndSettle();
    await _tap(tester, _abort);
    await _tap(tester, _confirm);
    expect(find.text('transfer is already completed'), findsOneWidget);
    expect(find.textContaining('记录尚未刷新'), findsOneWidget);
    expect(find.text('已取消'), findsNothing);
    expect(tester.widget<TermAction>(_abort).onTap, isNull);
    core.records = [_transfer(status: 'completed', received: 131072)];
    await _tap(tester, _action('刷新传输'));
    expect(find.text('已完成'), findsOneWidget);
    expect(find.textContaining('记录尚未刷新'), findsNothing);
  });

  testWidgets('abort reports actual completion race instead of success', (
    tester,
  ) async {
    final core = _TransferCore()
      ..abortResult = CmdResult(
        ok: true,
        data: _transfer(status: 'completed', received: 131072),
      );
    final repo = await _repository(core);
    await _panel(tester, repo);
    await tester.pumpAndSettle();
    await _tap(tester, _abort);
    await _tap(tester, _confirm);
    expect(find.text('传输已完成，未取消。'), findsOneWidget);
    expect(find.text('已完成'), findsOneWidget);
    expect(find.text('已取消'), findsNothing);
    expect(_abort, findsNothing);
  });

  for (final malformed in [false, true]) {
    testWidgets(
      'uncertain abort result requires refresh (malformed=$malformed)',
      (tester) async {
        final core = _TransferCore();
        if (malformed) {
          core.abortResult = CmdResult(
            ok: true,
            data: _transfer(id: 'another-upload', status: 'aborted'),
          );
        } else {
          core.abortException = StateError('transport closed after dispatch');
        }
        final repo = await _repository(core);
        await _panel(tester, repo);
        await tester.pumpAndSettle();
        await _tap(tester, _abort);
        await _tap(tester, _confirm);
        expect(find.textContaining('未能确认取消结果'), findsOneWidget);
        expect(find.text('已取消'), findsNothing);
        expect(tester.widget<TermAction>(_abort).onTap, isNull);
        await _tap(tester, _action('刷新传输'));
        expect(tester.widget<TermAction>(_abort).onTap, isNotNull);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('pending abort cannot be submitted twice or refreshed over', (
    tester,
  ) async {
    final pending = Completer<CmdResult>();
    final core = _TransferCore()..deferredAbort = pending;
    final repo = await _repository(core);
    await _panel(tester, repo);
    await tester.pumpAndSettle();
    await _tap(tester, _abort);
    await _tap(tester, _confirm);
    expect(core.commands, hasLength(1));
    expect(tester.widget<TermAction>(_abort).onTap, isNull);
    expect(tester.widget<TermAction>(_action('刷新传输')).onTap, isNull);
    pending.complete(CmdResult(ok: true, data: _transfer(status: 'aborted')));
    await tester.pumpAndSettle();
    expect(find.text('已取消'), findsOneWidget);
  });

  testWidgets(
    'Pod change discards late query and does not expose old records',
    (tester) async {
      final pending = Completer<CmdResult>();
      final core = _TransferCore()..deferredQuery = pending;
      final repo = await _repository(core);
      await _panel(tester, repo);
      await tester.pump();
      expect(find.text('正在读取传输记录…'), findsOneWidget);
      core.deferredQuery = null;
      core.records = [_transfer(podId: _otherPod, path: 'other.bin')];
      await _panel(tester, repo, podId: _otherPod);
      await tester.pumpAndSettle();
      pending.complete(_listing([_transfer()]));
      await tester.pumpAndSettle();
      expect(find.text('other.bin'), findsOneWidget);
      expect(find.text(_path), findsNothing);
      expect(core.queries.last['pod_id'], _otherPod);
    },
  );

  for (final targetChanged in [false, true]) {
    testWidgets('confirmation rechecks target and permission: $targetChanged', (
      tester,
    ) async {
      final core = _TransferCore();
      final repo = await _repository(core);
      await _panel(tester, repo);
      await tester.pumpAndSettle();
      await _tap(tester, _abort);
      if (targetChanged) {
        await _panel(tester, repo, podId: _otherPod);
        await tester.pumpAndSettle();
      } else {
        // No rebuild: the confirmation itself must check current access.
        core.access = const CoreAccess('observer');
      }
      await _tap(tester, _confirm);
      expect(core.commands, isEmpty);
      expect(find.text(_path), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'owner to tenant transition reloads credential-filtered records',
    (tester) async {
      final core = _TransferCore();
      final repo = await _repository(core);
      await _panel(tester, repo);
      await tester.pumpAndSettle();
      core.access = const CoreAccess('tenant', podId: _podId);
      core.records = [];
      await _panel(tester, repo);
      await tester.pumpAndSettle();
      expect(core.queries, hasLength(2));
      expect(find.text(_path), findsNothing);
      expect(find.textContaining('暂无可见'), findsOneWidget);
    },
  );

  group('上传文件面板', () {
    late Map<String, Uint8List> files;
    late Map<String, int> sizes;

    setUp(() {
      files = {};
      sizes = {};
    });

    Future<void> expand(WidgetTester tester) async {
      await _tap(tester, find.byKey(const ValueKey('upload-expand')));
      await tester.pumpAndSettle();
    }

    Future<void> fillForm(
      WidgetTester tester, {
      required String source,
      required String target,
      String expires = '3600',
    }) async {
      if (find.byKey(const ValueKey('upload-expand')).evaluate().isNotEmpty) {
        await expand(tester);
      }
      await tester.enterText(
        find.byKey(const ValueKey('upload-source')),
        source,
      );
      await tester.enterText(
        find.byKey(const ValueKey('upload-target')),
        target,
      );
      await tester.enterText(
        find.byKey(const ValueKey('upload-expires')),
        expires,
      );
      await tester.pump();
    }

    Future<CoreRepository> panel(
      WidgetTester tester,
      _TransferCore core, {
      bool online = true,
    }) async {
      final repo = await _repository(core);
      await _panel(
        tester,
        repo,
        online: online,
        openSource: (path) async {
          final bytes = files[path];
          if (bytes == null) throw StateError('missing $path');
          return _Source(bytes);
        },
        fileSize: (path) async {
          final size = sizes[path];
          if (size == null) throw StateError('missing $path');
          return size;
        },
      );
      await tester.pumpAndSettle();
      return repo;
    }

    testWidgets('真实分块上传并校验字节与顺序', (tester) async {
      tester.view.physicalSize = const Size(1440, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final bytes = Uint8List.fromList(
        List<int>.generate(150000, (i) => i % 251),
      );
      files['/virtual/blob.bin'] = bytes;
      sizes['/virtual/blob.bin'] = bytes.length;
      final core = _TransferCore()..records = [];
      await panel(tester, core);

      await fillForm(
        tester,
        source: '/virtual/blob.bin',
        target: 'inputs/blob.bin',
      );
      await _tap(tester, find.byKey(const ValueKey('upload-start')));
      await tester.pumpAndSettle();

      expect(core.commands, isNotEmpty, reason: '点击后应至少发出 begin_upload');
      expect(core.commands.first['type'], 'begin_upload');
      expect(core.commands.first['size_bytes'], bytes.length);
      expect(core.commands.first['path'], 'inputs/blob.bin');
      final rebuilt = <int>[];
      var expectedOffset = 0;
      for (final chunk in core.uploadChunks) {
        expect(chunk.offset, expectedOffset);
        expect(chunk.transferId, 'upload-new');
        rebuilt.addAll(chunk.bytes);
        expectedOffset += chunk.bytes.length;
      }
      expect(rebuilt, bytes);
      expect(core.uploadChunks.length, 3);
      expect(
        core.commands.where((c) => c['type'] == 'write_upload_chunks').length,
        1,
        reason: '整批分块应在一次请求内送达',
      );
      expect(core.uploadCompleteCalled, isTrue);
      expect(find.textContaining('上传完成'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('通告写入窗口时在途多批，确认只按连续前缀推进', (tester) async {
      tester.view.physicalSize = const Size(1440, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      // 五个 64 KiB 块，比一个批次（4 块）多，这样至少有一轮带两个在途请求。
      final bytes = Uint8List.fromList(
        List<int>.generate(5 * 65536, (i) => i % 253),
      );
      files['/virtual/pipe.bin'] = bytes;
      sizes['/virtual/pipe.bin'] = bytes.length;
      final core = _TransferCore()..records = [];
      await panel(tester, core);

      await fillForm(
        tester,
        source: '/virtual/pipe.bin',
        target: 'inputs/pipe.bin',
      );
      await _tap(tester, find.byKey(const ValueKey('upload-start')));

      expect(core.uploadCompleteCalled, isTrue);
      final rebuilt = <int>[];
      var expectedOffset = 0;
      for (final chunk in core.uploadChunks) {
        expect(chunk.offset, expectedOffset);
        rebuilt.addAll(chunk.bytes);
        expectedOffset += chunk.bytes.length;
      }
      expect(rebuilt, bytes);
      // 五个 64 KiB 块分成两批（4+1）；第二批整批共 1 块时退化为单块命令，
      // 因此恰好一次 write_upload_chunks（带 4 块）加一次 write_upload_chunk。
      final batchCounts = [
        for (final c in core.commands)
          if (c['type'] == 'write_upload_chunks')
            (c['data_base64'] as List).length,
      ];
      expect(batchCounts, [4]);
      expect(
        core.commands.where((c) => c['type'] == 'write_upload_chunk'),
        isNotEmpty,
        reason: '最后一批只有一块，应以单块命令发送',
      );
      expect(find.textContaining('上传完成'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('不通告写入窗口的旧后端保持一次一批等确认', (tester) async {
      tester.view.physicalSize = const Size(1440, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final bytes = Uint8List.fromList(
        List<int>.generate(5 * 65536, (i) => i % 249),
      );
      files['/virtual/legacy.bin'] = bytes;
      sizes['/virtual/legacy.bin'] = bytes.length;
      final core = _TransferCore()
        ..records = []
        ..writeAhead = null;
      await panel(tester, core);

      await fillForm(
        tester,
        source: '/virtual/legacy.bin',
        target: 'inputs/legacy.bin',
      );
      await _tap(tester, find.byKey(const ValueKey('upload-start')));

      expect(core.uploadCompleteCalled, isTrue);
      final rebuilt = <int>[];
      var expectedOffset = 0;
      for (final chunk in core.uploadChunks) {
        expect(chunk.offset, expectedOffset);
        rebuilt.addAll(chunk.bytes);
        expectedOffset += chunk.bytes.length;
      }
      expect(rebuilt, bytes);
      expect(find.textContaining('上传完成'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('拒绝绝对路径与越界有效期，不发请求', (tester) async {
      final bytes = Uint8List.fromList([1, 2, 3]);
      files['/virtual/small.bin'] = bytes;
      sizes['/virtual/small.bin'] = bytes.length;
      final core = _TransferCore();
      await panel(tester, core);

      await fillForm(
        tester,
        source: '/virtual/small.bin',
        target: '/etc/passwd',
      );
      await tester.tap(find.byKey(const ValueKey('upload-start')));
      await tester.pumpAndSettle();
      expect(find.textContaining('必须是 Pod 内相对路径'), findsOneWidget);

      await fillForm(
        tester,
        source: '/virtual/small.bin',
        target: 'ok.bin',
        expires: '10',
      );
      await tester.tap(find.byKey(const ValueKey('upload-start')));
      await tester.pumpAndSettle();
      expect(find.textContaining('60–86400'), findsOneWidget);
      expect(core.commands, isEmpty);
    });

    testWidgets('开始上传失败会显示后端错误码文案', (tester) async {
      final bytes = Uint8List.fromList([1, 2, 3]);
      files['/virtual/x.bin'] = bytes;
      sizes['/virtual/x.bin'] = bytes.length;
      final core = _TransferCore()
        ..beginFailure = const CmdResult(ok: false, errorCode: 'conflict');
      await panel(tester, core);

      await fillForm(tester, source: '/virtual/x.bin', target: 'dup.bin');
      await tester.tap(find.byKey(const ValueKey('upload-start')));
      await tester.pumpAndSettle();
      expect(find.textContaining('目标文件已存在，上传不会覆盖'), findsOneWidget);
      expect(core.uploadChunks, isEmpty);
    });

    testWidgets('源文件不存在时不发出任何请求', (tester) async {
      final core = _TransferCore();
      await panel(tester, core);

      await fillForm(tester, source: '/virtual/missing.bin', target: 'x.bin');
      await tester.tap(find.byKey(const ValueKey('upload-start')));
      await tester.pumpAndSettle();
      expect(find.textContaining('无法读取源文件'), findsOneWidget);
      expect(core.commands, isEmpty);
    });

    testWidgets('分块失败会停止并保留续传提示', (tester) async {
      final bytes = Uint8List.fromList(
        List<int>.generate(150000, (i) => i % 13),
      );
      files['/virtual/big.bin'] = bytes;
      sizes['/virtual/big.bin'] = bytes.length;
      final core = _TransferCore()
        ..records = []
        ..chunkFailure = const CmdResult(ok: false, errorCode: 'offline');
      await panel(tester, core);

      await fillForm(tester, source: '/virtual/big.bin', target: 'b.bin');
      await tester.tap(find.byKey(const ValueKey('upload-start')));
      await tester.pumpAndSettle();
      expect(core.uploadCompleteCalled, isFalse);
      expect(find.textContaining('连接不可用'), findsOneWidget);
      expect(find.textContaining('CLI 续传'), findsOneWidget);
    });

    testWidgets('逐段读取源文件，整文件不进内存，结束后关闭句柄', (tester) async {
      tester.view.physicalSize = const Size(1440, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      // 超过一次摘要读取（1 MiB），因此哈希阶段必然分成多次读取。
      final bytes = Uint8List.fromList(
        List<int>.generate(1200000, (i) => i % 241),
      );
      final source = _Source(bytes);
      final core = _TransferCore()..records = [];
      final repo = await _repository(core);
      await _panel(
        tester,
        repo,
        openSource: (_) async => source,
        fileSize: (_) async => bytes.length,
      );
      await tester.pumpAndSettle();

      await fillForm(tester, source: '/virtual/large.bin', target: 'large.bin');
      await tester.tap(find.byKey(const ValueKey('upload-start')));
      await tester.pumpAndSettle();

      expect(core.uploadCompleteCalled, isTrue);
      expect(source.reads, greaterThan(3), reason: '哈希与上传两遍都要分次读取');
      expect(source.maxRead, lessThanOrEqualTo(1024 * 1024));
      expect(source.closed, isTrue);
      expect([for (final chunk in core.uploadChunks) ...chunk.bytes], bytes);
    });

    testWidgets('源文件读到的字节少于文件大小时拒绝上传', (tester) async {
      final bytes = Uint8List.fromList(List<int>.generate(1000, (i) => i % 7));
      final source = _Source(bytes);
      final core = _TransferCore()..records = [];
      final repo = await _repository(core);
      await _panel(
        tester,
        repo,
        openSource: (_) async => source,
        fileSize: (_) async => 2000,
      );
      await tester.pumpAndSettle();

      await fillForm(tester, source: '/virtual/shrunk.bin', target: 'x.bin');
      await tester.tap(find.byKey(const ValueKey('upload-start')));
      await tester.pumpAndSettle();

      expect(find.textContaining('源文件在上传前发生变化'), findsOneWidget);
      expect(core.commands.where((c) => c['type'] == 'begin_upload'), isEmpty);
      expect(source.closed, isTrue);
    });

    testWidgets('无权限凭据看不到上传面板', (tester) async {
      final core = _TransferCore()
        ..access = const CoreAccess('tenant', podId: _otherPod);
      await panel(tester, core);
      expect(_action('上传文件 · UPLOAD'), findsNothing);
    });
  });

  group('下载文件面板', () {
    Uint8List payload(int length, int seed) =>
        Uint8List.fromList(List<int>.generate(length, (i) => (i + seed) % 251));

    Future<void> fill(
      WidgetTester tester, {
      required String source,
      required String target,
    }) async {
      if (find.byKey(const ValueKey('download-expand')).evaluate().isNotEmpty) {
        await _tap(tester, find.byKey(const ValueKey('download-expand')));
      }
      await tester.enterText(
        find.byKey(const ValueKey('download-source')),
        source,
      );
      await tester.enterText(
        find.byKey(const ValueKey('download-target')),
        target,
      );
      await tester.pump();
    }

    Future<CoreRepository> panel(
      WidgetTester tester,
      _TransferCore core, {
      Future<DownloadSink> Function(String target, Map<String, Object?> meta)?
      openSink,
    }) async {
      final repo = await _repository(core);
      tester.view.physicalSize = const Size(1440, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await _panel(tester, repo, openSink: openSink);
      await tester.pumpAndSettle();
      return repo;
    }

    testWidgets('按协商窗口取回全部字节，校验后发布并清空输入', (tester) async {
      final bytes = payload(150000, 3);
      final core = _TransferCore()
        ..records = []
        ..remote['outputs/blob.bin'] = bytes;
      final sink = _Sink();
      await panel(tester, core, openSink: (_, _) async => sink);

      await fill(
        tester,
        source: 'outputs/blob.bin',
        target: '/virtual/out.bin',
      );
      await _tap(tester, find.byKey(const ValueKey('download-start')));

      expect(
        core.queries.where((q) => q['type'] != 'transfers').first['type'],
        'file_info',
        reason: '先取远端大小与哈希，再决定续传位置',
      );
      expect(core.readRequests, hasLength(1), reason: '3 块应在一次请求内取回');
      expect(core.readRequests.single, {
        'type': 'read_file_chunks',
        'pod_id': _podId,
        'path': 'outputs/blob.bin',
        'offset': 0,
        'limit': 65536,
        'count': 3,
      });
      expect(sink.bytes, bytes);
      expect(sink.published, isTrue);
      expect(sink.discarded, isFalse);
      expect(sink.closed, isTrue);
      expect(find.textContaining('下载完成'), findsOneWidget);
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('download-target')))
            .controller!
            .text,
        isEmpty,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('已有 .part 时只请求剩余字节并接着写', (tester) async {
      final bytes = payload(200000, 11);
      final core = _TransferCore()
        ..records = []
        ..remote['outputs/resume.bin'] = bytes;
      final sink = _Sink(prefix: bytes.sublist(0, 100000));
      await panel(tester, core, openSink: (_, _) async => sink);

      await fill(
        tester,
        source: 'outputs/resume.bin',
        target: '/virtual/resume.bin',
      );
      await _tap(tester, find.byKey(const ValueKey('download-start')));

      expect(sink.reads, greaterThan(0), reason: '续传前要读回已有前缀重算哈希');
      expect(core.readRequests.first['offset'], 100000);
      expect(
        core.readRequests.every((q) => (q['offset'] as int) >= 100000),
        isTrue,
      );
      expect(sink.bytes, bytes);
      expect(sink.published, isTrue);
    });

    testWidgets('校验不一致时丢弃 .part 且不发布', (tester) async {
      final bytes = payload(130000, 5);
      final core = _TransferCore()
        ..records = []
        ..remote['outputs/bad.bin'] = bytes
        ..corruptReads = true;
      final sink = _Sink();
      await panel(tester, core, openSink: (_, _) async => sink);

      await fill(tester, source: 'outputs/bad.bin', target: '/virtual/bad.bin');
      await _tap(tester, find.byKey(const ValueKey('download-start')));

      expect(find.textContaining('校验失败'), findsOneWidget);
      expect(sink.discarded, isTrue);
      expect(sink.published, isFalse);
      expect(sink.closed, isTrue);
    });

    testWidgets('目标路径被拒绝时不读取任何分块', (tester) async {
      final core = _TransferCore()
        ..records = []
        ..remote['outputs/dup.bin'] = payload(1000, 1);
      await panel(
        tester,
        core,
        openSink: (_, _) async =>
            throw const DownloadTargetException('目标文件已存在，下载不会覆盖。'),
      );

      await fill(tester, source: 'outputs/dup.bin', target: '/virtual/dup.bin');
      await _tap(tester, find.byKey(const ValueKey('download-start')));

      expect(find.text('目标文件已存在，下载不会覆盖。'), findsOneWidget);
      expect(core.readRequests, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('读取失败会停止并提示 .part 可续传', (tester) async {
      final core = _TransferCore()
        ..records = []
        ..remote['outputs/off.bin'] = payload(70000, 9)
        ..readFailure = const CmdResult(ok: false, errorCode: 'offline');
      final sink = _Sink();
      await panel(tester, core, openSink: (_, _) async => sink);

      await fill(tester, source: 'outputs/off.bin', target: '/virtual/off.bin');
      await _tap(tester, find.byKey(const ValueKey('download-start')));

      expect(find.textContaining('节点连接不可用'), findsOneWidget);
      expect(find.textContaining('.part'), findsWidgets);
      expect(sink.published, isFalse);
      expect(sink.closed, isTrue);
    });

    testWidgets('无权限凭据看不到下载面板', (tester) async {
      final core = _TransferCore()
        ..access = const CoreAccess('tenant', podId: _otherPod);
      await panel(tester, core);
      expect(_action('下载文件 · DOWNLOAD'), findsNothing);
    });
  });
}
