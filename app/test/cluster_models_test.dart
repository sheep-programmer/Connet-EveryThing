import 'package:cet_app/data/cluster_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('cluster_devices_decode_missing_and_unknown_values', () {
    final devices = ClusterDevices.fromJson({
      'generation': 'g1',
      'devices': [
        {
          'id': 'd1',
          'host': 'h1',
          'kind': 'quantum',
          'budget_bytes': 10,
          'trust': 'stranger',
        },
      ],
      'links': [
        {'a': 'h1', 'b': 'h2', 'rtt_ms': 12.5, 'gbps': 0.8, 'relayed': true},
      ],
      'nodes': [
        {'id': 'n1', 'name': '节点一', 'online': true},
      ],
      'unavailable': [
        {'host': 'h9'},
      ],
    });
    expect(devices.generation, 'g1');
    final device = devices.devices.single;
    expect(device.kind, 'quantum', reason: '未知枚举值保留原文');
    expect(device.trust, 'stranger');
    expect(device.readGbps, isNull);
    expect(devices.links.single.relayed, isTrue);
    expect(devices.links.single.gbps, 0.8);
    expect(devices.nodes.single.rttMs, isNull);
    expect(devices.nodes.single.bandwidthMbps, isNull);
    expect(devices.unavailable.single.host, 'h9');
    expect(devices.unavailable.single.reason, '');

    final empty = ClusterDevices.fromJson({});
    expect(empty.generation, '');
    expect(empty.devices, isEmpty);
    expect(empty.links, isEmpty);
    expect(empty.nodes, isEmpty);
    expect(empty.unavailable, isEmpty);
  });

  test('cluster_preview_decodes_does_not_fit_with_gap', () {
    final preview = ClusterPreview.fromJson({
      'stages': [
        {
          'device': 'd1',
          'layer_lo': 0,
          'layer_hi': 3,
          'holds_embed': true,
          'holds_head': false,
          'required_bytes': 100,
          'budget_bytes': 90,
          'fits': false,
          'ms_per_token': 12.5,
        },
      ],
      'fits': false,
      'ttft_ms': 0,
      'decode_tok_s_single': 0,
      'decode_tok_s_aggregate': 0,
      'bottleneck': 'd1',
      'warnings': [
        {'kind': 'tight_memory', 'text': '内存紧张'},
      ],
      'missing_bytes': 4096,
      'baseline': {
        'mode': 'single',
        'replicas': [
          [
            {
              'device': 'd1',
              'layer_lo': 0,
              'layer_hi': 3,
              'holds_embed': true,
              'holds_head': true,
              'weight_bytes': 100,
              'kv_bytes': 4,
              'ms_per_token': 9.0,
            },
          ],
        ],
        'predicted': {
          'fits': true,
          'ttft_ms': 80.0,
          'decode_tok_s_single': 18.0,
          'decode_tok_s_aggregate': 18.0,
          'bottleneck': 'd1',
        },
        'warnings': <Object>[],
      },
      'confidence': 'low',
    });
    expect(preview.fits, isFalse);
    expect(preview.missingBytes, 4096);
    expect(preview.stages.single.layerLo, 0);
    expect(preview.stages.single.layerHi, 3);
    expect(preview.stages.single.holdsEmbed, isTrue);
    expect(preview.stages.single.requiredBytes, 100);
    expect(preview.stages.single.msPerToken, 12.5);
    expect(preview.warnings.single.text, '内存紧张');
    expect(preview.confidence, 'low');
    expect(preview.baseline, isNotNull);
    expect(preview.baseline!.stages.single.msPerToken, 9.0);
    expect(preview.baseline!.predicted.singleTokS, 18.0);

    final minimal = ClusterPreview.fromJson({'fits': true});
    expect(minimal.stages, isEmpty);
    expect(minimal.baseline, isNull);
    expect(minimal.ttftMs, 0);
    expect(minimal.confidence, '');
  });

  test('cluster_metrics_decode_queue_and_timings', () {
    final metrics = ClusterRunMetrics.fromJson({
      'run_id': 'r1',
      'state': 'serving',
      'queued': 3,
      'active': 2,
      'tokens_per_second': 12.5,
      'completed_tokens': 99,
      'stage_ms': [1, 2.5],
      'hop_ms': [3],
    });
    expect(metrics.runId, 'r1');
    expect(metrics.state, 'serving');
    expect(metrics.endpoint, isNull);
    expect(metrics.queued, 3);
    expect(metrics.active, 2);
    expect(metrics.tokensPerSecond, 12.5);
    expect(metrics.completedTokens, 99);
    expect(metrics.stageMs, [1.0, 2.5]);
    expect(metrics.hopMs, [3.0]);
    expect(metrics.predicted, isNull);

    final run = ClusterRun.fromJson({
      'run': 'r1',
      'generation': 2,
      'replans': 1,
      'state': 'draining',
      'plan': {
        'mode': 'split',
        'replicas': [
          [
            {
              'device': 'd1',
              'layer_lo': 0,
              'layer_hi': 1,
              'holds_embed': true,
              'holds_head': true,
              'weight_bytes': 1,
              'kv_bytes': 1,
              'ms_per_token': 1.0,
            },
          ],
        ],
        'predicted': {'fits': true, 'ttft_ms': 1.0},
        'warnings': <Object>[],
      },
      'failure': {'code': 'stage_failed', 'message': '设备失败', 'device': 'd1'},
    });
    expect(run.runId, 'r1');
    expect(run.state, 'draining');
    expect(run.generation, 2);
    expect(run.replans, 1);
    expect(run.plan!.stages.single.device, 'd1');
    expect(run.failureMessage, '设备失败');
    expect(run.failureDevice, 'd1');
  });

  test('malformed_cluster_payloads_throw', () {
    expect(
      () => ClusterDevices.fromJson({'devices': 'nope'}),
      throwsFormatException,
    );
    expect(
      () => ClusterDevices.fromJson({
        'links': [
          {'rtt_ms': 'twelve'},
        ],
      }),
      throwsFormatException,
    );
    expect(
      () => ClusterPreview.fromJson({
        'stages': ['nope'],
      }),
      throwsFormatException,
    );
    expect(
      () => ClusterRunMetrics.fromJson({'queued': 'many'}),
      throwsFormatException,
    );
  });
}
