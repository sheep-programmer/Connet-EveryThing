import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/core/cluster_operations.dart';
import 'package:cet_app/data/cluster_models.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/shell/nav.dart';
import 'package:cet_app/features/cluster/run_view.dart';
import 'package:cet_app/features/cluster/start_sheet.dart';
import 'package:cet_app/features/cluster/test_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

ClusterPlan _plan() => const ClusterPlan(
  mode: 'split',
  stages: [
    ClusterPlanStage(
      device: 'a:cpu',
      layerLo: 0,
      layerHi: 14,
      holdsEmbed: true,
      holdsHead: false,
      weightBytes: 1000,
      kvBytes: 10,
      msPerToken: 5,
    ),
    ClusterPlanStage(
      device: 'desk:gpu',
      layerLo: 14,
      layerHi: 28,
      holdsEmbed: false,
      holdsHead: true,
      weightBytes: 1000,
      kvBytes: 10,
      msPerToken: 2,
    ),
  ],
  predicted: ClusterPrediction(
    fits: true,
    ttftMs: 120,
    singleTokS: 18,
    aggregateTokS: 30,
    bottleneck: 'a:cpu',
  ),
  warnings: [],
);

ClusterRun _run(
  String state, {
  String? failure,
  String? device,
  String runId = 'r1',
  bool withPlan = true,
}) => ClusterRun(
  runId: runId,
  modelId: 'm1',
  state: state,
  generation: 1,
  replans: 0,
  plan: withPlan ? _plan() : null,
  failureMessage: failure,
  failureDevice: device,
);

class _FakeCluster implements ClusterOperations {
  _FakeCluster({
    this.runStates = const ['serving'],
    this.startResult = const ClusterStartResult.started('r1'),
    this.restartRunId,
    this.planMissing = false,
    this.endpoint = 'http://127.0.0.1:4788/v1/chat/completions',
  });

  final List<String> runStates;

  /// How long one `run` call takes; longer than the poll interval in the overlap test.
  Duration runDelay = Duration.zero;
  int _runsInFlight = 0;
  int maxRunsInFlight = 0;

  /// 重新规划后新的 run；为空表示 start 不会换 run。
  final String? restartRunId;
  final bool planMissing;
  final String? endpoint;
  final ClusterStartResult startResult;
  int runCalls = 0;
  int stopCalls = 0;
  int _drainPolls = 0;
  bool _drained = false;
  String _runId = 'r1';
  String state = 'planned';
  bool approvalPending = false;

  @override
  Future<String?> plan({
    required String modelId,
    required String sensitivity,
    List<String> devices = const [],
    List<int>? cuts,
  }) async => 'p1';

  @override
  Future<ClusterStartResult> start(String planId) async {
    final next = restartRunId;
    if (next != null) {
      _runId = next;
      runCalls = 0;
      stopCalls = 0;
      _drained = false;
      _drainPolls = 0;
    }
    return startResult;
  }

  @override
  Future<ClusterRun?> run(String? runId) async {
    _runsInFlight++;
    if (_runsInFlight > maxRunsInFlight) maxRunsInFlight = _runsInFlight;
    try {
      if (runDelay > Duration.zero) await Future<void>.delayed(runDelay);
      return _runOnce(runId);
    } finally {
      _runsInFlight--;
    }
  }

  ClusterRun? _runOnce(String? runId) {
    if (stopCalls > 0 && !_drained) {
      // 停止请求返回后核心仍先排空，排空完成才变成 stopped。
      _drainPolls++;
      if (_drainPolls == 1) {
        state = 'draining';
        return _run(state, runId: _runId);
      }
      _drained = true;
      _drainPolls = 0;
      state = 'stopped';
      return _run(state, runId: _runId);
    }
    final states = _runId == 'r1' ? runStates : const ['serving'];
    final index = runCalls.clamp(0, states.length - 1);
    runCalls++;
    state = states[index];
    return _run(
      state,
      runId: _runId,
      withPlan: !planMissing,
      failure: state == 'failed' ? '显存不足' : null,
      device: state == 'failed' ? 'desk:gpu' : null,
    );
  }

  @override
  Future<ClusterRunMetrics?> metrics(String runId) async => ClusterRunMetrics(
    runId: 'r1',
    state: 'serving',
    queued: 3,
    active: 1,
    tokensPerSecond: 22.5,
    completedTokens: 128,
    stageMs: [4, 5],
    hopMs: [1],
    endpoint: endpoint,
    predicted: ClusterPrediction(
      fits: true,
      ttftMs: 120,
      singleTokS: 18,
      aggregateTokS: 30,
      bottleneck: 'a:cpu',
    ),
  );

  @override
  Future<String?> stop(String runId, {int drainSeconds = 10}) async {
    stopCalls++;
    return runId;
  }

  @override
  Future<ClusterStageStatus> stageStatus(String runId, int stage) async =>
      ClusterStageStatus(
        runId: runId,
        stage: stage,
        device: stage == 0 ? 'a:cpu' : 'desk:gpu',
        layerLo: stage == 0 ? 0 : 14,
        layerHi: stage == 0 ? 14 : 28,
        state: state,
        loadedBytes: 1000,
        kvBytes: 10,
        sequences: 1,
        lastHeartbeatMs: 10,
        forwards: 4,
        tokens: 32,
        lastForwardMs: 5,
      );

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
  Future<ClusterPreview> preview({
    required String modelId,
    required List<String> devices,
    List<int>? cuts,
    required String sensitivity,
  }) => throw UnimplementedError();
}

Widget _wrap(Widget child, {TargetPlatform platform = TargetPlatform.macOS}) =>
    MaterialApp(
      theme: buildTheme(Brightness.dark, platform: platform),
      home: NavScope(
        controller: NavController(initial: '/shares/cluster/run-1'),
        child: Scaffold(body: child),
      ),
    );

void main() {
  testWidgets('start_flow_shows_pending_approval_and_then_per_stage_progress', (
    tester,
  ) async {
    final fake = _FakeCluster(
      startResult: const ClusterStartResult.pending('a1'),
      runStates: const ['loading', 'serving'],
    );
    var approved = '';
    await tester.pumpWidget(
      _wrap(
        StartSheet(
          cluster: fake,
          modelId: 'm1',
          modelName: 'Qwen3 4B',
          devices: const ['a:cpu', 'desk:gpu'],
          cuts: const [0, 14, 28],
          sensitivity: 'private',
          approve: (id) async {
            approved = id;
            return null;
          },
        ),
      ),
    );

    await tester.tap(find.text('生成方案并启动'));
    await tester.pump();
    await tester.pump();

    expect(find.textContaining('等待本机 owner 批准'), findsOneWidget);
    expect(find.textContaining('a1'), findsWidgets);

    await tester.tap(find.text('本机批准'));
    await tester.pump();
    expect(approved, 'a1');

    await tester.pump(const Duration(milliseconds: 600));
    expect(find.textContaining('加载中'), findsWidgets);

    await tester.pump(const Duration(milliseconds: 600));
    expect(find.textContaining('服务中'), findsWidgets);
  });

  testWidgets('start_failure_shows_the_failed_device_and_reason', (
    tester,
  ) async {
    final fake = _FakeCluster(runStates: const ['failed']);
    await tester.pumpWidget(
      _wrap(
        StartSheet(
          cluster: fake,
          modelId: 'm1',
          modelName: 'Qwen3 4B',
          devices: const ['a:cpu', 'desk:gpu'],
          cuts: const [0, 14, 28],
          sensitivity: 'private',
          approve: (_) async => null,
        ),
      ),
    );

    await tester.tap(find.text('生成方案并启动'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));

    expect(find.textContaining('desk:gpu'), findsWidgets);
    expect(find.textContaining('显存不足'), findsOneWidget);
  });

  testWidgets('run_view_shows_queue_tokens_and_prediction_delta', (
    tester,
  ) async {
    final fake = _FakeCluster(runStates: const ['serving']);
    await tester.pumpWidget(
      _wrap(RunView(cluster: fake, runId: 'r1', approve: (_) async => null)),
    );
    await tester.pump(const Duration(milliseconds: 600));

    expect(find.textContaining('22.5'), findsWidgets);
    expect(find.textContaining('队列'), findsWidgets);
    expect(find.textContaining('3'), findsWidgets);
    expect(find.textContaining('预测'), findsWidgets);
    expect(find.textContaining('实测'), findsWidgets);
    expect(find.textContaining('127.0.0.1:4788'), findsOneWidget);
    expect(find.text('停止'), findsOneWidget);
  });

  testWidgets('stop_shows_draining_then_stopped', (tester) async {
    final fake = _FakeCluster(runStates: const ['draining', 'stopped']);
    await tester.pumpWidget(
      _wrap(RunView(cluster: fake, runId: 'r1', approve: (_) async => null)),
    );
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.textContaining('服务中'), findsNothing);

    await tester.tap(find.text('停止'));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.textContaining('排空中'), findsWidgets);

    await tester.pump(const Duration(milliseconds: 600));
    expect(find.textContaining('已停止'), findsWidgets);
    expect(fake.stopCalls, 1);
  });

  testWidgets('replan_confirmation_states_that_inflight_requests_drain_first', (
    tester,
  ) async {
    final fake = _FakeCluster(runStates: const ['serving']);
    await tester.pumpWidget(
      _wrap(RunView(cluster: fake, runId: 'r1', approve: (_) async => null)),
    );
    await tester.pump(const Duration(milliseconds: 600));

    await tester.tap(find.text('重新规划'));
    await tester.pumpAndSettle();

    expect(find.textContaining('当前请求会先排空'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });

  testWidgets('replan_from_a_failed_run_keeps_polling_the_replacement', (
    tester,
  ) async {
    final fake = _FakeCluster(
      runStates: const ['failed'],
      startResult: const ClusterStartResult.started('r2'),
      restartRunId: 'r2',
    );
    await tester.pumpWidget(
      _wrap(RunView(cluster: fake, runId: 'r1', approve: (_) async => null)),
    );
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.textContaining('失败'), findsWidgets);

    await tester.tap(find.text('重新规划'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('继续'));
    await tester.pump();
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 600));
    }

    expect(find.textContaining('运行 r2'), findsOneWidget);
    expect(find.textContaining('服务中'), findsWidgets);
  });

  testWidgets('test_dialog_requires_a_real_gateway_endpoint', (tester) async {
    final fake = _FakeCluster(runStates: const ['serving'], endpoint: null);
    final support = ClusterTestSupport(
      issue: () async => const ClusterTokenStep.token('t'),
      approve: (_) async => const ClusterTokenStep.token('t'),
      transport: _FakeTransport(),
      demo: false,
    );
    await tester.pumpWidget(
      _wrap(
        RunView(
          cluster: fake,
          runId: 'r1',
          approve: (_) async => null,
          testSupportFor: (_) => support,
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 600));

    await tester.tap(find.text('测试对话'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(TestDialog), findsNothing);
    expect(find.textContaining('尚未拿到网关端点'), findsOneWidget);
  });

  testWidgets('a_run_without_a_plan_does_not_crash_the_view', (tester) async {
    final fake = _FakeCluster(runStates: const ['serving'], planMissing: true);
    await tester.pumpWidget(
      _wrap(RunView(cluster: fake, runId: 'r1', approve: (_) async => null)),
    );
    await tester.pump(const Duration(milliseconds: 600));

    expect(tester.takeException(), isNull);
    expect(find.textContaining('没有返回这个运行的方案'), findsOneWidget);
  });

  testWidgets('a_phone_can_still_open_the_test_dialog', (tester) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final fake = _FakeCluster(runStates: const ['serving']);
    final support = ClusterTestSupport(
      issue: () async => const ClusterTokenStep.token('t'),
      approve: (_) async => const ClusterTokenStep.token('t'),
      transport: _FakeTransport(),
      demo: false,
    );
    await tester.pumpWidget(
      _wrap(
        RunView(
          cluster: fake,
          runId: 'r1',
          approve: (_) async => null,
          testSupportFor: (_) => support,
        ),
        platform: TargetPlatform.android,
      ),
    );
    await tester.pump(const Duration(milliseconds: 600));

    expect(find.text('测试对话'), findsOneWidget);
  });

  testWidgets('test_dialog_never_persists_the_token', (tester) async {
    final transport = _FakeTransport();
    final settings = AppSettings();
    var settingsWrites = 0;
    settings.addListener(() => settingsWrites++);
    await tester.pumpWidget(
      CetScope(
        repo: MockMeshRepository(autoTick: false),
        settings: settings,
        child: _wrap(
          TestDialog(
            modelId: 'm1',
            endpoint: Uri.parse('http://127.0.0.1:4788/v1/chat/completions'),
            issueToken: () async =>
                const ClusterTokenStep.token('secret-token-123'),
            approveToken: (_) async =>
                const ClusterTokenStep.token('secret-token-123'),
            transport: transport,
          ),
        ),
      ),
    );

    await tester.tap(find.text('申请测试令牌'));
    await tester.pumpAndSettle();
    expect(find.textContaining('仅保存在内存'), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey('cluster-test-prompt')),
      '你好',
    );
    await tester.tap(find.text('发送测试消息'));
    await tester.pumpAndSettle();

    expect(find.text('你好'), findsWidgets);
    expect(find.textContaining('secret-token-123'), findsNothing);
    expect(transport.request, isNotNull);
    expect(transport.request!.token, 'secret-token-123');
    expect(transport.request!.body.contains('secret-token-123'), isFalse);
    expect(settingsWrites, 0);
  });

  testWidgets(
    'polls never overlap when a status read is slower than the interval',
    (tester) async {
      final fake = _FakeCluster(runStates: const ['serving'])
        ..runDelay = const Duration(milliseconds: 900);
      await tester.pumpWidget(
        _wrap(
          RunView(
            cluster: fake,
            runId: 'r1',
            approve: (_) async => null,
            pollInterval: const Duration(milliseconds: 200),
          ),
        ),
      );
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(fake.maxRunsInFlight, 1);
      // Unmount and let the slow read finish so no timer outlives the test.
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
    },
  );
}

class _FakeTransport implements ClusterTestTransport {
  ClusterChatRequest? request;

  @override
  Stream<String> send(ClusterChatRequest request) {
    this.request = request;
    return Stream.fromIterable(const ['你', '好']);
  }
}
