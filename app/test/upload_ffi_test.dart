import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cet_app/core/blake3.dart';
import 'package:cet_app/core/core_open_ffi.dart';
import 'package:cet_app/core/core_repository.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/features/compute/pod_transfers.dart';
import 'package:cet_app/features/compute/upload_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/native_io.dart';

/// 端到端契约：真实 Rust 核心 + 上传面板，验证 Dart BLAKE3、分块协议与
/// 后端校验/创建型发布逐字节一致。需要先构建动态库。

String? _findLibrary() {
  final name = Platform.isWindows
      ? 'cet_ffi.dll'
      : (Platform.isMacOS ? 'libcet_ffi.dylib' : 'libcet_ffi.so');
  final env = Platform.environment['CET_FFI_LIB'];
  if (env != null && File(env).existsSync()) return env;
  var dir = Directory.current;
  for (var i = 0; i < 5; i++) {
    for (final profile in const ['debug', 'release']) {
      final f = File('${dir.path}/target/$profile/$name');
      if (f.existsSync()) return f.path;
    }
    dir = dir.parent;
  }
  return null;
}

/// 内存源文件句柄：真实文件路径不存在时驱动上传面板。
class _BytesSource implements UploadSource {
  _BytesSource(this.bytes);

  final Uint8List bytes;
  int _offset = 0;

  @override
  Future<Uint8List> read(int length) async {
    final end = (_offset + length).clamp(0, bytes.length);
    final part = Uint8List.sublistView(bytes, _offset, end);
    _offset = end;
    return part;
  }

  @override
  Future<void> rewind() async => _offset = 0;

  @override
  Future<void> close() async {}
}

void main() {
  final lib = _findLibrary();
  final skip = lib == null ? '没有找到 Rust 动态库：先运行 cargo build -p cet-ffi' : null;

  testWidgets('真实 FFI 上传面板按块写入并逐字节一致', (tester) async {
    if (lib == null) {
      markTestSkipped(skip!);
      return;
    }
    final dir = Directory.systemTemp.createTempSync('cet-upload-e2e-');
    FfiCore? openedCore;
    CoreRepository? openedRepo;
    late FfiCore core;
    late CoreRepository repo;
    late String node, podId;
    try {
      await tester.runAsync(() async {
        core = await openRustCore(
          libraryPath: lib,
          mode: 'local',
          dataDir: dir.path,
          tickMs: 0,
        ) as FfiCore;
        openedCore = core;
        repo = await CoreRepository.open(core);
        openedRepo = repo;
        node = (await core.snapshot()).nodes.single.id;
        final pending = await core.dispatchJson({
          'type': 'create_pod',
          'node_id': node,
          'name': 'upload',
          'location': 'managed',
          'tier': 't0',
          'quota_gb': 1,
          'net': 'none',
        });
        expect(pending.ok, isTrue, reason: pending.errorMessage);
        final created = await core.dispatchJson({
          'type': 'approve',
          'id': (pending.data as Map)['approval_id'],
        });
        expect(created.ok, isTrue, reason: created.errorMessage);
        podId = (created.data as Map)['pod_id'] as String;
        // 上传发布要求目标父目录已存在，先建目录。
        final mkdir = await core.dispatchJson({
          'type': 'create_directory',
          'pod_id': podId,
          'path': 'data',
        });
        expect(mkdir.ok, isTrue, reason: mkdir.errorMessage);
      });

      // 跨多个 64 KiB 分块的二进制内容。
      final payload = Uint8List.fromList(
        List<int>.generate(200000, (i) => (i * 7 + 3) % 256),
      );

      tester.view.physicalSize = const Size(1440, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: SingleChildScrollView(
              child: PodTransfers(
                podId: podId,
                nodeId: node,
                operations: repo,
                uploadSource: (_) async => _BytesSource(payload),
                uploadSize: (_) async => payload.length,
              ),
            ),
          ),
        ),
      );
      await pumpNativeIoUntil(
        tester,
        () => find.byKey(const ValueKey('upload-expand')).evaluate().isNotEmpty,
        reason: 'the real Pod transfer listing and upload controls',
      );

      await tester.tap(find.byKey(const ValueKey('upload-expand')));
      await pumpNativeIoUntil(
        tester,
        () => find.byKey(const ValueKey('upload-source')).evaluate().isNotEmpty,
        reason: 'the upload editor',
      );
      await tester.enterText(
        find.byKey(const ValueKey('upload-source')),
        '/virtual/payload.bin',
      );
      await tester.enterText(
        find.byKey(const ValueKey('upload-target')),
        'data/payload.bin',
      );
      await tester.tap(find.byKey(const ValueKey('upload-start')));
      // onCompleted reloads the listing and can replace UploadPanel. Assert the
      // persistent completed record rather than its transient success message.
      await pumpNativeIoUntil(
        tester,
        () =>
            find.text('data/payload.bin').evaluate().isNotEmpty &&
            find.text('已完成').evaluate().isNotEmpty,
        reason: 'the completed real 200000-byte upload record',
      );
      expect(find.text('data/payload.bin'), findsOneWidget);
      expect(find.text('已完成'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await runNativeIo(tester, () async {
        final listing = await core.query({
          'type': 'transfers',
          'pod_id': podId,
        });
        expect(listing.ok, isTrue, reason: listing.errorMessage);
        final record =
            ((listing.data as Map)['transfers'] as List).single as Map;
        expect(record['path'], 'data/payload.bin');
        expect(record['status'], 'completed');
        expect(record['received_bytes'], payload.length);
        expect(record['size_bytes'], payload.length);

        // 核心侧读回并校验字节一致。
        final info = await core.query({
          'type': 'file_info',
          'pod_id': podId,
          'path': 'data/payload.bin',
        });
        expect(info.ok, isTrue, reason: info.errorMessage);
        expect((info.data as Map)['size_bytes'], payload.length);

        // 用 file_info 的 BLAKE3 对照 Dart 侧计算结果，证明整链逐字节一致。
        expect((info.data as Map)['blake3'], blake3Hex(payload));

        // 分块读回并逐字节比对。
        final rebuilt = <int>[];
        var offset = 0;
        while (offset < payload.length) {
          final limit = (payload.length - offset).clamp(1, 65536);
          final chunk = await core.query({
            'type': 'read_file_chunk',
            'pod_id': podId,
            'path': 'data/payload.bin',
            'offset': offset,
            'limit': limit,
          });
          expect(chunk.ok, isTrue, reason: chunk.errorMessage);
          final bytes = base64Decode(
            (chunk.data as Map)['data_base64'] as String,
          );
          rebuilt.addAll(bytes);
          offset += bytes.length;
          if (bytes.isEmpty) break;
        }
        expect(rebuilt, payload);
      }, reason: 'verifying the persisted upload and every file byte');
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await runNativeIo(tester, () async {
        openedRepo?.dispose();
        await openedCore?.dispose();
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }, reason: 'disposing the real upload fixture');
    }
  });
}
