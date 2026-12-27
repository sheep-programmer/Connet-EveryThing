import 'dart:async';

import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/cluster_operations.dart';
import 'package:cet_app/core/core_repository.dart';
import 'package:cet_app/core/protocol.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/data/models.dart';
import 'package:flutter_test/flutter_test.dart';

class _ClusterCore implements JsonCore {
  final queries = <Map<String, Object?>>[];
  final commands = <Map<String, Object?>>[];
  final replies = <String, CmdResult>{};
  final commandReplies = <String, CmdResult>{};
  final controller = StreamController<CoreEvent>.broadcast(sync: true);

  @override
  CoreInfo get info => CoreInfo.fromJson({
    'mode': 'local',
    'name': 'test',
    'backend': 'rust',
    'protocol_version': 1,
    'abi_version': 1,
  });
  @override
  CoreAccess accessFor(String nodeId) => const CoreAccess('owner');
  @override
  List<CoreConnection> get connections => [];
  @override
  Stream<CoreEvent> get events => controller.stream;
  @override
  Future<MeshSnapshot> snapshot() async => MeshSnapshot(
    sharingEnabled: true,
    nodes: [
      MeshNode(
        id: 'a',
        name: 'a',
        os: OsKind.linux,
        osVersion: 'x',
        kind: DeviceKind.server,
        online: true,
        isSelf: true,
        path: PathInfo(kind: PathKind.direct),
        hardware: 'hw',
      ),
    ],
    jobs: const [],
    approvals: const [],
    events: const [],
    endpoints: const [],
  );
  @override
  Future<CmdResult> query(Map<String, Object?> query) async {
    queries.add(query);
    return replies[query['type']] ??
        CmdResult.error('not_found', '未知查询 ${query['type']}');
  }

  @override
  Future<CmdResult> dispatchJson(Map<String, Object?> command) async {
    commands.add(command);
    return commandReplies[command['type']] ??
        CmdResult.error('not_found', '未知命令 ${command['type']}');
  }

  @override
  Future<CmdResult> dispatch(Command command) => dispatchJson(command.toJson());
  @override
  void pump() {}
  @override
  Future<void> dispose() async => controller.close();
}

Map<String, Object?> _devicesJson() => {
  'generation': 'g1',
  'devices': [
    {
      'id': 'a:cpu',
      'host': 'a',
      'kind': 'cpu',
      'budget_bytes': 1024,
      'read_gbps': 9.5,
      'trust': 'own',
    },
  ],
  'links': [
    {'a': 'a', 'b': 'b', 'rtt_ms': 12.0, 'gbps': 0.9, 'relayed': false},
  ],
  'nodes': [
    {'id': 'a', 'name': 'a', 'online': true, 'rtt_ms': 12.0},
  ],
  'unavailable': [
    {'host': 'mini', 'reason': '节点离线'},
  ],
};

Map<String, Object?> _previewJson() => {
  'stages': [
    {
      'device': 'a:cpu',
      'layer_lo': 0,
      'layer_hi': 4,
      'holds_embed': true,
      'holds_head': true,
      'required_bytes': 900,
      'budget_bytes': 1024,
      'fits': true,
      'ms_per_token': 8.0,
    },
  ],
  'fits': true,
  'ttft_ms': 120.0,
  'decode_tok_s_single': 25.0,
  'decode_tok_s_aggregate': 25.0,
  'bottleneck': 'a:cpu',
  'warnings': <Object>[],
  'missing_bytes': 0,
  'confidence': 'medium',
};

Map<String, Object?> _runJson({String state = 'serving'}) => {
  'run': 'r1',
  'generation': 1,
  'replans': 0,
  'state': state,
  'plan': {
    'mode': 'split',
    'replicas': [
      [
        {
          'device': 'a:cpu',
          'layer_lo': 0,
          'layer_hi': 4,
          'holds_embed': true,
          'holds_head': true,
          'weight_bytes': 900,
          'kv_bytes': 0,
          'ms_per_token': 8.0,
        },
      ],
    ],
    'predicted': {
      'fits': true,
      'ttft_ms': 120.0,
      'decode_tok_s_single': 25.0,
      'decode_tok_s_aggregate': 25.0,
      'bottleneck': 'a:cpu',
    },
    'warnings': <Object>[],
  },
};

CmdResult _ok(Object? data) => CmdResult(ok: true, data: data);

void main() {
  test('live_cluster_operations_send_typed_queries', () async {
    final core = _ClusterCore();
    core.replies['cluster_devices'] = _ok(_devicesJson());
    core.replies['model_list'] = _ok({
      'models': [
        {'id': 'm1', 'name': '模型一', 'layers': 28, 'bytes': 4096},
      ],
    });
    core.replies['cluster_preview'] = _ok(_previewJson());
    core.replies['cluster_status'] = _ok({
      'runs': [_runJson()],
    });
    core.replies['cluster_metrics'] = _ok({
      'run_id': 'r1',
      'state': 'serving',
      'queued': 1,
      'active': 2,
      'tokens_per_second': 19.5,
      'completed_tokens': 42,
      'stage_ms': [4, 5],
      'hop_ms': [1],
    });
    core.commandReplies['cluster_plan'] = _ok({'plan_id': 'plan-1'});
    core.commandReplies['cluster_start'] = _ok({'run_id': 'r1'});
    core.commandReplies['cluster_stop'] = _ok({'run_id': 'r1'});

    final repo = await CoreRepository.open(core);
    final cluster = repo.cluster;
    expect(repo.clusterIsDemo, isFalse);

    final devices = await cluster.devices();
    expect(devices.generation, 'g1');
    expect(devices.devices.single.readGbps, 9.5);
    expect(devices.unavailable.single.reason, '节点离线');
    expect(core.queries.last['type'], 'cluster_devices');

    final models = await cluster.models();
    expect(models.single.name, '模型一');
    expect(core.queries.last['type'], 'model_list');

    final preview = await cluster.preview(
      modelId: 'm1',
      devices: ['a:cpu'],
      cuts: [0, 4],
      sensitivity: 'private',
    );
    expect(preview.fits, isTrue);
    expect(core.queries.last, {
      'type': 'cluster_preview',
      'model_id': 'm1',
      'devices': ['a:cpu'],
      'cuts': [0, 4],
      'sensitivity': 'private',
    });

    final planId = await cluster.plan(
      modelId: 'm1',
      sensitivity: 'private',
      devices: ['a:cpu'],
      cuts: [0, 4],
    );
    expect(planId, 'plan-1');
    expect(core.commands.last, {
      'type': 'cluster_plan',
      'model_id': 'm1',
      'sensitivity': 'private',
      'devices': ['a:cpu'],
      'cuts': [0, 4],
    });

    final started = await cluster.start('plan-1');
    expect(started.runId, 'r1');
    expect(core.commands.last, {'type': 'cluster_start', 'plan_id': 'plan-1'});

    final run = await cluster.run(started.runId);
    expect(run!.runId, 'r1');
    expect(run.state, 'serving');
    expect(core.queries.last, {'type': 'cluster_status', 'run_id': 'r1'});

    final metrics = await cluster.metrics('r1');
    expect(metrics!.queued, 1);
    expect(metrics.stageMs, [4.0, 5.0]);
    expect(core.queries.last, {'type': 'cluster_metrics', 'run_id': 'r1'});

    await cluster.stop('r1');
    expect(core.commands.last, {
      'type': 'cluster_stop',
      'run_id': 'r1',
      'drain_seconds': 10,
    });
    await cluster.stop('r1', drainSeconds: 30);
    expect(core.commands.last['drain_seconds'], 30);

    repo.dispose();
  });

  test('live_query_failure_raises_a_chinese_error', () async {
    final core = _ClusterCore();
    core.replies['cluster_devices'] = CmdResult.error(
      'forbidden',
      '集群设备需要本机 owner 或托管凭据',
    );
    core.commandReplies['cluster_plan'] = CmdResult.error(
      'forbidden',
      '模型不在凭据范围内',
    );
    final repo = await CoreRepository.open(core);
    final cluster = repo.cluster;
    await expectLater(
      cluster.devices(),
      throwsA(
        isA<ClusterError>().having(
          (error) => error.message,
          'message',
          contains('owner'),
        ),
      ),
    );
    await expectLater(
      cluster.plan(modelId: 'm', sensitivity: 'private'),
      throwsA(
        isA<ClusterError>().having(
          (error) => error.message,
          'message',
          contains('凭据'),
        ),
      ),
    );
    repo.dispose();
  });

  test('a_pending_cluster_start_returns_the_approval_id', () async {
    final core = _ClusterCore();
    core.commandReplies['cluster_plan'] = _ok({'plan_id': 'plan-1'});
    core.commandReplies['cluster_start'] = _ok({
      'status': 'pending_approval',
      'approval_id': 'approval-1',
    });
    final repo = await CoreRepository.open(core);
    final cluster = repo.cluster;

    final planId = await cluster.plan(modelId: 'm1', sensitivity: 'private');
    final started = await cluster.start(planId!);
    expect(started.pending, isTrue);
    expect(started.approvalId, 'approval-1');
    expect(started.runId, isNull);
    repo.dispose();
  });

  test('demo_cluster_operations_complete_the_whole_flow', () async {
    final repo = MockMeshRepository(autoTick: false);
    final cluster = repo.cluster;

    final devices = await cluster.devices();
    expect(devices.devices, isNotEmpty);
    expect(devices.devices.map((device) => device.id), contains('desk:gpu'));
    expect(
      devices.unavailable.map((entry) => entry.host),
      contains('mini'),
      reason: '离线设备保留并标注原因',
    );

    final models = await cluster.models();
    expect(models, isNotEmpty);

    final selected = ['air:cpu', 'desk:gpu'];
    final preview = await cluster.preview(
      modelId: models.first.id,
      devices: selected,
      cuts: const [0, 14, 28],
      sensitivity: 'private',
    );
    expect(preview.fits, isTrue);
    expect(preview.stages.length, 2);
    expect(preview.stages.first.device, 'air:cpu');
    expect(preview.stages.last.device, 'desk:gpu');

    final planId = await cluster.plan(
      modelId: models.first.id,
      sensitivity: 'private',
      devices: selected,
      cuts: const [0, 14, 28],
    );
    expect(planId, isNotNull);

    final started = await cluster.start(planId!);
    expect(started.pending, isTrue, reason: 'L4 启动需要本机 owner 审批');
    expect(started.runId, isNotNull);
    expect((await cluster.run(started.runId))!.state, 'approving');

    expect(await repo.approve(started.approvalId!), isNull);
    final run = await cluster.run(started.runId);
    expect(run!.state, 'serving');
    expect(run.plan!.stages.length, 2);

    final metrics = await cluster.metrics(started.runId!);
    expect(metrics, isNotNull);
    expect(metrics!.runId, started.runId);

    await cluster.stop(started.runId!);
    final stopped = await cluster.run(started.runId);
    expect(stopped!.state, 'stopped');

    repo.dispose();
  });

  test('demo_run_is_marked_as_demo', () async {
    final repo = MockMeshRepository(autoTick: false);
    expect(repo.clusterIsDemo, isTrue);
    expect(repo.coreInfo.isRust, isFalse);
    repo.dispose();
  });
}
