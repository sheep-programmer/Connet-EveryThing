import 'dart:convert';
import 'dart:io';

import 'package:cet_app/core/cluster_operations.dart';
import 'package:cet_app/data/cluster_models.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/features/cluster/model_import_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeCluster implements ClusterOperations {
  _FakeCluster({this.error, this.pending = false});

  final ClusterError? error;
  final bool pending;
  final calls = <({List<int> manifest, String objectRoot})>[];

  @override
  Future<ModelImportResult> importModel({
    required List<int> manifest,
    required String objectRoot,
  }) async {
    calls.add((manifest: manifest, objectRoot: objectRoot));
    final failure = error;
    if (failure != null) throw failure;
    return pending
        ? const ModelImportResult.pending('a1')
        : const ModelImportResult.imported('model-1');
  }

  @override
  Future<ModelRemoveResult> removeModel(String modelId) =>
      throw UnimplementedError();
  @override
  Future<ClusterDevices> devices() => throw UnimplementedError();
  @override
  Future<List<ClusterModelSummary>> models() => throw UnimplementedError();
  @override
  Future<ClusterPreview> preview({
    required String modelId,
    required List<String> devices,
    List<int>? cuts,
    required String sensitivity,
  }) => throw UnimplementedError();
  @override
  Future<ClusterRun?> run(String? runId) => throw UnimplementedError();
  @override
  Future<ClusterRunMetrics?> metrics(String runId) =>
      throw UnimplementedError();
  @override
  Future<String?> plan({
    required String modelId,
    required String sensitivity,
    List<String> devices = const [],
    List<int>? cuts,
  }) => throw UnimplementedError();
  @override
  Future<ClusterStartResult> start(String planId) => throw UnimplementedError();
  @override
  Future<ClusterStageStatus> stageStatus(String runId, int stage) =>
      throw UnimplementedError();
  @override
  Future<String?> stop(String runId, {int drainSeconds = 10}) =>
      throw UnimplementedError();
}

Future<void> _open(
  WidgetTester tester,
  _FakeCluster cluster,
  void Function(ModelImportResult? result) onResult,
) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () async => onResult(
              await showModelImportDialog(context, cluster: cluster),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

/// 输入框获得焦点后光标会持续闪烁，不能等 pumpAndSettle；真实文件读取
/// 又需要一次真实事件循环，所以先 runAsync 再按固定时长推进路由动画。
Future<void> _submit(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('model-import-submit')));
  // 文件读取要经过 exists → length → readAsBytes 多次真实异步；
  // 每次 runAsync 只放行一段，因此交替推进，直到对话框关闭或报错。
  for (var i = 0; i < 12; i++) {
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 20));
    if (find.byKey(const ValueKey('model-import-submit')).evaluate().isEmpty ||
        find
            .byKey(const ValueKey('model-import-error'))
            .evaluate()
            .isNotEmpty) {
      break;
    }
  }
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  late Directory dir;
  late File manifest;
  const body = '{"manifest":{"name":"tiny"},"signature":[1,2,3]}';

  setUp(() {
    dir = Directory.systemTemp.createTempSync('cet-model-import-');
    manifest = File('${dir.path}/manifest.json')..writeAsStringSync(body);
  });

  tearDown(() => dir.deleteSync(recursive: true));

  testWidgets('a signed manifest file and object directory are imported', (
    tester,
  ) async {
    final cluster = _FakeCluster();
    ModelImportResult? imported;
    await _open(tester, cluster, (result) => imported = result);

    await tester.enterText(
      find.byKey(const ValueKey('model-import-manifest')),
      manifest.path,
    );
    await tester.enterText(
      find.byKey(const ValueKey('model-import-objects')),
      '/var/lib/cet/objects',
    );
    await _submit(tester);

    expect(cluster.calls, hasLength(1));
    expect(utf8.decode(cluster.calls.single.manifest), body);
    expect(cluster.calls.single.objectRoot, '/var/lib/cet/objects');
    expect(imported?.modelId, 'model-1');
    expect(find.byKey(const ValueKey('model-import-manifest')), findsNothing);
  });

  testWidgets('relative paths are refused before touching the core', (
    tester,
  ) async {
    final cluster = _FakeCluster();
    await _open(tester, cluster, (_) {});

    await tester.enterText(
      find.byKey(const ValueKey('model-import-manifest')),
      'models/manifest.json',
    );
    await tester.enterText(
      find.byKey(const ValueKey('model-import-objects')),
      'objects',
    );
    await _submit(tester);

    expect(find.textContaining('必须是绝对路径'), findsOneWidget);
    expect(cluster.calls, isEmpty);
  });

  testWidgets('a missing manifest is explained and the dialog stays open', (
    tester,
  ) async {
    final cluster = _FakeCluster();
    await _open(tester, cluster, (_) {});

    await tester.enterText(
      find.byKey(const ValueKey('model-import-manifest')),
      '${dir.path}/missing.json',
    );
    await tester.enterText(
      find.byKey(const ValueKey('model-import-objects')),
      dir.path,
    );
    await _submit(tester);

    expect(find.textContaining('找不到清单文件'), findsOneWidget);
    expect(cluster.calls, isEmpty);
  });

  testWidgets('a core rejection is shown instead of closing as success', (
    tester,
  ) async {
    final cluster = _FakeCluster(error: const ClusterError('清单签名无效'));
    await _open(tester, cluster, (_) {});

    await tester.enterText(
      find.byKey(const ValueKey('model-import-manifest')),
      manifest.path,
    );
    await tester.enterText(
      find.byKey(const ValueKey('model-import-objects')),
      dir.path,
    );
    await _submit(tester);

    expect(find.text('清单签名无效'), findsOneWidget);
    expect(find.byKey(const ValueKey('model-import-manifest')), findsOneWidget);
  });

  testWidgets('a pending approval is returned instead of reported as failure', (
    tester,
  ) async {
    final cluster = _FakeCluster(pending: true);
    ModelImportResult? imported;
    await _open(tester, cluster, (result) => imported = result);

    await tester.enterText(
      find.byKey(const ValueKey('model-import-manifest')),
      manifest.path,
    );
    await tester.enterText(
      find.byKey(const ValueKey('model-import-objects')),
      dir.path,
    );
    await _submit(tester);

    expect(cluster.calls, hasLength(1));
    expect(imported?.pending, isTrue);
    expect(imported?.approvalId, 'a1');
    expect(find.byKey(const ValueKey('model-import-error')), findsNothing);
  });
}
