import 'dart:async';

import 'package:cet_app/core/cluster_operations.dart';
import 'package:cet_app/data/cluster_models.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/features/cluster/plan_preview.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _PreviewCall {
  _PreviewCall({
    required this.modelId,
    required this.devices,
    required this.cuts,
    required this.sensitivity,
  });

  final String modelId;
  final List<String> devices;
  final List<int>? cuts;
  final String sensitivity;
}

class _FakeCluster implements ClusterOperations {
  _FakeCluster({this.onPreview});

  Future<ClusterPreview> Function(_PreviewCall call)? onPreview;
  final calls = <_PreviewCall>[];

  @override
  Future<ClusterPreview> preview({
    required String modelId,
    required List<String> devices,
    List<int>? cuts,
    required String sensitivity,
  }) {
    final call = _PreviewCall(
      modelId: modelId,
      devices: List.of(devices),
      cuts: cuts == null ? null : List.of(cuts),
      sensitivity: sensitivity,
    );
    calls.add(call);
    final handler = onPreview;
    if (handler != null) return handler(call);
    return Future.value(_preview());
  }

  @override
  Future<ClusterDevices> devices() => throw UnimplementedError();

  @override
  Future<List<ClusterModelSummary>> models() => throw UnimplementedError();

  @override
  Future<ModelImportResult> importModel({
    required List<int> manifest,
    required String objectRoot,
  }) => throw UnimplementedError();

  @override
  Future<ModelRemoveResult> removeModel(String modelId) =>
      throw UnimplementedError();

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

ClusterPreview _preview({
  List<String> devices = const ['a:cpu', 'b:gpu'],
  List<int> cuts = const [0, 6, 28],
  bool fits = true,
  double single = 24.0,
  double aggregate = 38.0,
  int missing = 0,
  List<ClusterWarning> warnings = const [],
  ClusterPlan? baseline,
}) {
  final stages = <ClusterStage>[
    for (var i = 0; i < devices.length; i++)
      ClusterStage(
        device: devices[i],
        layerLo: cuts[i],
        layerHi: cuts[i + 1],
        holdsEmbed: i == 0,
        holdsHead: i == devices.length - 1,
        weightBytes: 1000,
        kvBytes: 0,
        requiredBytes: fits ? 1000 : 4000,
        budgetBytes: 2000,
        fits: fits,
        msPerToken: 5,
      ),
  ];
  return ClusterPreview(
    stages: stages,
    fits: fits,
    ttftMs: 120,
    singleTokS: single,
    aggregateTokS: aggregate,
    bottleneck: devices.last,
    warnings: warnings,
    missingBytes: missing,
    confidence: 'medium',
    baseline: baseline,
  );
}

Widget _harness(Widget child) => MaterialApp(
  theme: buildTheme(Brightness.dark, platform: TargetPlatform.macOS),
  home: Scaffold(
    body: Center(child: SizedBox(width: 560, child: child)),
  ),
);

void main() {
  testWidgets(
    'preview_renders_one_segment_per_device_with_proportional_width',
    (tester) async {
      final fake = _FakeCluster(onPreview: (_) async => _preview());
      final state = ClusterSelectionState(cluster: fake);
      addTearDown(state.dispose);
      state.selectModel('m1');

      await tester.pumpWidget(
        _harness(
          PlanPreview(
            state: state,
            kinds: const {'a:cpu': 'cpu', 'b:gpu': 'gpu'},
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('cluster-stage-0')), findsOneWidget);
      expect(find.byKey(const ValueKey('cluster-stage-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('cluster-stage-2')), findsNothing);

      final first = tester.getSize(
        find.byKey(const ValueKey('cluster-stage-0')),
      );
      final second = tester.getSize(
        find.byKey(const ValueKey('cluster-stage-1')),
      );
      expect(first.width / second.width, closeTo(6 / 22, 0.05));
    },
  );

  testWidgets('dragging_a_boundary_recomputes_with_the_new_cuts', (
    tester,
  ) async {
    final fake = _FakeCluster(
      onPreview: (call) async => _preview(
        devices: call.devices.isEmpty ? const ['a:cpu', 'b:gpu'] : call.devices,
        cuts: call.cuts ?? const [0, 6, 28],
      ),
    );
    final state = ClusterSelectionState(cluster: fake);
    addTearDown(state.dispose);
    state.selectModel('m1');

    await tester.pumpWidget(
      _harness(
        PlanPreview(
          state: state,
          kinds: const {'a:cpu': 'cpu', 'b:gpu': 'gpu'},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(fake.calls.length, 1);

    await tester.drag(
      find.byKey(const ValueKey('cluster-cut-1')),
      const Offset(80, 0),
    );
    await tester.pump(const Duration(milliseconds: 60));
    expect(fake.calls.length, 1, reason: '去抖期间不应立刻请求');
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();

    expect(fake.calls.length, 2);
    final cuts = fake.calls.last.cuts;
    expect(cuts, isNotNull);
    expect(cuts!.length, 3);
    expect(cuts.first, 0);
    expect(cuts.last, 28);
    expect(cuts[1], greaterThan(6));
    expect(fake.calls.last.devices, ['a:cpu', 'b:gpu']);
  });

  testWidgets('a_stale_preview_response_is_ignored', (tester) async {
    final pending = <Completer<ClusterPreview>>[];
    var calls = 0;
    final fake = _FakeCluster(
      onPreview: (_) {
        calls++;
        if (calls == 1) return Future.value(_preview(single: 10));
        final completer = Completer<ClusterPreview>();
        pending.add(completer);
        return completer.future;
      },
    );
    final state = ClusterSelectionState(cluster: fake);
    addTearDown(state.dispose);
    state.selectModel('m1');

    await tester.pumpWidget(_harness(PlanPreview(state: state)));
    await tester.pumpAndSettle();
    expect(state.preview!.singleTokS, 10);

    state.setCuts(const [0, 8, 28]);
    await tester.pump(const Duration(milliseconds: 200));
    state.setCuts(const [0, 12, 28]);
    await tester.pump(const Duration(milliseconds: 200));
    expect(pending.length, 2);

    pending[1].complete(_preview(cuts: const [0, 12, 28], single: 30));
    await tester.pump();
    expect(state.preview!.singleTokS, 30);

    pending[0].complete(_preview(cuts: const [0, 8, 28], single: 20));
    await tester.pump();
    expect(state.preview!.singleTokS, 30, reason: '旧响应不得覆盖新结果');
  });

  testWidgets('preview_failure_keeps_the_last_prediction_and_shows_the_error', (
    tester,
  ) async {
    var fail = false;
    final fake = _FakeCluster(
      onPreview: (_) async {
        if (fail) throw const ClusterError('链路数据不足，无法预测');
        return _preview(single: 12);
      },
    );
    final state = ClusterSelectionState(cluster: fake);
    addTearDown(state.dispose);
    state.selectModel('m1');

    await tester.pumpWidget(_harness(PlanPreview(state: state)));
    await tester.pumpAndSettle();
    expect(find.textContaining('12.0 token/s'), findsOneWidget);

    fail = true;
    state.setCuts(const [0, 10, 28]);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();

    expect(find.textContaining('链路数据不足'), findsOneWidget);
    expect(find.textContaining('12.0 token/s'), findsOneWidget);
  });

  testWidgets('does_not_fit_shows_the_gap_and_suggestions', (tester) async {
    final fake = _FakeCluster(
      onPreview: (_) async => _preview(
        fits: false,
        missing: 3000000000,
        warnings: const [
          ClusterWarning(kind: 'tight_memory', text: '显存不足，建议减少层数'),
        ],
      ),
    );
    final state = ClusterSelectionState(cluster: fake);
    addTearDown(state.dispose);
    state.selectModel('m1');

    await tester.pumpWidget(_harness(PlanPreview(state: state)));
    await tester.pumpAndSettle();

    expect(find.textContaining('放不下'), findsWidgets);
    expect(find.textContaining('还差 3.0 GB'), findsOneWidget);
    expect(find.textContaining('显存不足'), findsOneWidget);
    expect(find.textContaining('加入更多设备'), findsOneWidget);
  });
}
