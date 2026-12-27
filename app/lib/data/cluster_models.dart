/// 集群规划与运行视图的协议模型（对应 `crates/cet-api` 的集群查询）。
///
/// 与 `protocol.dart` 相同：字段一律 snake_case，缺省字段给默认值，
/// 未知枚举值保留后端原文，结构非法时抛 [FormatException]。
library;

typedef Json = Map<String, dynamic>;

// ---------------------------------------------------------------- 取值小工具

Json _map(Object? value, String field) {
  if (value is Map) {
    try {
      return Map<String, dynamic>.from(value);
    } on TypeError {
      throw FormatException('$field 的键必须是字符串');
    }
  }
  throw FormatException('$field 必须是对象');
}

List<Json> _maps(Object? value, String field) {
  if (value == null) return const [];
  if (value is! List) throw FormatException('$field 必须是数组');
  return [for (final element in value) _map(element, field)];
}

double _d(Json j, String key, [double fallback = 0]) {
  final value = j[key];
  if (value == null) return fallback;
  if (value is num) return value.toDouble();
  throw FormatException('$key 必须是数字');
}

double? _dn(Json j, String key) {
  final value = j[key];
  if (value == null) return null;
  if (value is num) return value.toDouble();
  throw FormatException('$key 必须是数字');
}

int _i(Json j, String key, [int fallback = 0]) {
  final value = j[key];
  if (value == null) return fallback;
  if (value is num) return value.toInt();
  throw FormatException('$key 必须是整数');
}

String _s(Json j, String key, [String fallback = '']) {
  final value = j[key];
  if (value == null) return fallback;
  if (value is String) return value;
  throw FormatException('$key 必须是字符串');
}

String? _sn(Json j, String key) {
  final value = j[key];
  if (value == null) return null;
  if (value is String) return value;
  throw FormatException('$key 必须是字符串');
}

bool _b(Json j, String key, [bool fallback = false]) {
  final value = j[key];
  if (value == null) return fallback;
  if (value is bool) return value;
  throw FormatException('$key 必须是布尔值');
}

List<double> _numbers(Json j, String key) {
  final value = j[key];
  if (value == null) return const [];
  if (value is! List) throw FormatException('$key 必须是数组');
  return [
    for (final element in value)
      if (element is num)
        element.toDouble()
      else
        throw FormatException('$key 必须是数字数组'),
  ];
}

List<T> _list<T>(Iterable<T> values) => List.unmodifiable(values);

// ---------------------------------------------------------------- 拓扑

class ClusterDevice {
  const ClusterDevice({
    required this.id,
    required this.host,
    required this.kind,
    required this.budgetBytes,
    required this.trust,
    this.readGbps,
  });

  final String id;
  final String host;

  /// 后端原文（cpu / gpu / …）；未知值原样保留。
  final String kind;
  final int budgetBytes;

  /// 未校准或未测量时为 null，界面显示「未知」而不是 0。
  final double? readGbps;

  /// 后端原文（own / paired / …）；未知值原样保留。
  final String trust;

  factory ClusterDevice.fromJson(Json j) => ClusterDevice(
    id: _s(j, 'id'),
    host: _s(j, 'host'),
    kind: _s(j, 'kind'),
    budgetBytes: _i(j, 'budget_bytes'),
    readGbps: _dn(j, 'read_gbps'),
    trust: _s(j, 'trust'),
  );
}

class ClusterNode {
  const ClusterNode({
    required this.id,
    required this.name,
    required this.online,
    this.rttMs,
    this.bandwidthMbps,
  });

  final String id;
  final String name;
  final bool online;
  final double? rttMs;
  final double? bandwidthMbps;

  factory ClusterNode.fromJson(Json j) => ClusterNode(
    id: _s(j, 'id'),
    name: _s(j, 'name'),
    online: _b(j, 'online'),
    rttMs: _dn(j, 'rtt_ms'),
    bandwidthMbps: _dn(j, 'bandwidth_mbps'),
  );
}

class ClusterLink {
  const ClusterLink({
    required this.a,
    required this.b,
    required this.rttMs,
    required this.gbps,
    required this.relayed,
  });

  final String a;
  final String b;
  final double rttMs;
  final double gbps;
  final bool relayed;

  factory ClusterLink.fromJson(Json j) => ClusterLink(
    a: _s(j, 'a'),
    b: _s(j, 'b'),
    rttMs: _d(j, 'rtt_ms'),
    gbps: _d(j, 'gbps'),
    relayed: _b(j, 'relayed'),
  );
}

class ClusterUnavailable {
  const ClusterUnavailable({required this.host, required this.reason});

  final String host;
  final String reason;

  factory ClusterUnavailable.fromJson(Json j) =>
      ClusterUnavailable(host: _s(j, 'host'), reason: _s(j, 'reason'));
}

class ClusterDevices {
  const ClusterDevices({
    required this.generation,
    required this.devices,
    required this.links,
    required this.nodes,
    required this.unavailable,
  });

  final String generation;
  final List<ClusterDevice> devices;
  final List<ClusterLink> links;
  final List<ClusterNode> nodes;
  final List<ClusterUnavailable> unavailable;

  factory ClusterDevices.fromJson(Json j) => ClusterDevices(
    generation: _s(j, 'generation'),
    devices: _list(_maps(j['devices'], 'devices').map(ClusterDevice.fromJson)),
    links: _list(_maps(j['links'], 'links').map(ClusterLink.fromJson)),
    nodes: _list(_maps(j['nodes'], 'nodes').map(ClusterNode.fromJson)),
    unavailable: _list(
      _maps(j['unavailable'], 'unavailable').map(ClusterUnavailable.fromJson),
    ),
  );
}

// ---------------------------------------------------------------- 方案

class ClusterWarning {
  const ClusterWarning({required this.kind, required this.text, this.device});

  /// 后端原文（relayed_link / slow_link / tight_memory / …）。
  final String kind;
  final String text;
  final String? device;

  factory ClusterWarning.fromJson(Json j) => ClusterWarning(
    kind: _s(j, 'kind'),
    text: _s(j, 'text'),
    device: _sn(j, 'device'),
  );
}

class ClusterPrediction {
  const ClusterPrediction({
    required this.fits,
    required this.ttftMs,
    required this.singleTokS,
    required this.aggregateTokS,
    required this.bottleneck,
  });

  final bool fits;
  final double ttftMs;
  final double singleTokS;
  final double aggregateTokS;
  final String bottleneck;

  factory ClusterPrediction.fromJson(Json j) => ClusterPrediction(
    fits: _b(j, 'fits'),
    ttftMs: _d(j, 'ttft_ms'),
    singleTokS: _d(j, 'decode_tok_s_single'),
    aggregateTokS: _d(j, 'decode_tok_s_aggregate'),
    bottleneck: _s(j, 'bottleneck'),
  );

  static const none = ClusterPrediction(
    fits: false,
    ttftMs: 0,
    singleTokS: 0,
    aggregateTokS: 0,
    bottleneck: '',
  );
}

/// 计划里的一个阶段（`cet_plan::plan::Stage`）。
class ClusterPlanStage {
  const ClusterPlanStage({
    required this.device,
    required this.layerLo,
    required this.layerHi,
    required this.holdsEmbed,
    required this.holdsHead,
    required this.weightBytes,
    required this.kvBytes,
    required this.msPerToken,
  });

  final String device;
  final int layerLo;
  final int layerHi;
  final bool holdsEmbed;
  final bool holdsHead;
  final int weightBytes;
  final int kvBytes;
  final double msPerToken;

  factory ClusterPlanStage.fromJson(Json j) => ClusterPlanStage(
    device: _s(j, 'device'),
    layerLo: _i(j, 'layer_lo'),
    layerHi: _i(j, 'layer_hi'),
    holdsEmbed: _b(j, 'holds_embed'),
    holdsHead: _b(j, 'holds_head'),
    weightBytes: _i(j, 'weight_bytes'),
    kvBytes: _i(j, 'kv_bytes'),
    msPerToken: _d(j, 'ms_per_token'),
  );
}

/// `cet_plan::plan::Plan`；运行记录和预览的对照基准都用它。
class ClusterPlan {
  const ClusterPlan({
    required this.mode,
    required this.stages,
    required this.predicted,
    required this.warnings,
  });

  /// 后端原文（single / split / …）。
  final String mode;

  /// 第一个副本的阶段；当前规划器只生成单副本。
  final List<ClusterPlanStage> stages;
  final ClusterPrediction predicted;
  final List<ClusterWarning> warnings;

  factory ClusterPlan.fromJson(Json j) {
    final replicas = j['replicas'];
    final stages = <ClusterPlanStage>[];
    if (replicas != null) {
      if (replicas is! List) throw const FormatException('replicas 必须是数组');
      if (replicas.isNotEmpty) {
        final first = replicas.first;
        if (first is! List) {
          throw const FormatException('replicas 必须是二维数组');
        }
        stages.addAll(
          first.map(
            (stage) => ClusterPlanStage.fromJson(_map(stage, 'replicas')),
          ),
        );
      }
    }
    return ClusterPlan(
      mode: _s(j, 'mode'),
      stages: _list(stages),
      predicted: ClusterPrediction.fromJson(
        _map(j['predicted'] ?? const <String, dynamic>{}, 'predicted'),
      ),
      warnings: _list(
        _maps(j['warnings'], 'warnings').map(ClusterWarning.fromJson),
      ),
    );
  }
}

/// 预览里的一个候选阶段（`cet_plan::search::StageEvaluation`）。
class ClusterStage {
  const ClusterStage({
    required this.device,
    required this.layerLo,
    required this.layerHi,
    required this.holdsEmbed,
    required this.holdsHead,
    required this.weightBytes,
    required this.kvBytes,
    required this.requiredBytes,
    required this.budgetBytes,
    required this.fits,
    this.msPerToken,
  });

  final String device;
  final int layerLo;
  final int layerHi;
  final bool holdsEmbed;
  final bool holdsHead;
  final int weightBytes;
  final int kvBytes;
  final int requiredBytes;
  final int budgetBytes;
  final bool fits;

  /// 未校准的设备没有可靠的单 token 耗时。
  final double? msPerToken;

  factory ClusterStage.fromJson(Json j) => ClusterStage(
    device: _s(j, 'device'),
    layerLo: _i(j, 'layer_lo'),
    layerHi: _i(j, 'layer_hi'),
    holdsEmbed: _b(j, 'holds_embed'),
    holdsHead: _b(j, 'holds_head'),
    weightBytes: _i(j, 'weight_bytes'),
    kvBytes: _i(j, 'kv_bytes'),
    requiredBytes: _i(j, 'required_bytes'),
    budgetBytes: _i(j, 'budget_bytes'),
    fits: _b(j, 'fits'),
    msPerToken: _dn(j, 'ms_per_token'),
  );
}

class ClusterPreview {
  const ClusterPreview({
    required this.stages,
    required this.fits,
    required this.ttftMs,
    required this.singleTokS,
    required this.aggregateTokS,
    required this.bottleneck,
    required this.warnings,
    required this.missingBytes,
    required this.confidence,
    this.baseline,
  });

  final List<ClusterStage> stages;
  final bool fits;
  final double ttftMs;
  final double singleTokS;
  final double aggregateTokS;
  final String bottleneck;
  final List<ClusterWarning> warnings;
  final int missingBytes;

  /// 最佳单机对照；没有可信单机方案时为 null。
  final ClusterPlan? baseline;

  /// 后端原文（high / medium / low / …）。
  final String confidence;

  factory ClusterPreview.fromJson(Json j) => ClusterPreview(
    stages: _list(_maps(j['stages'], 'stages').map(ClusterStage.fromJson)),
    fits: _b(j, 'fits'),
    ttftMs: _d(j, 'ttft_ms'),
    singleTokS: _d(j, 'decode_tok_s_single'),
    aggregateTokS: _d(j, 'decode_tok_s_aggregate'),
    bottleneck: _s(j, 'bottleneck'),
    warnings: _list(
      _maps(j['warnings'], 'warnings').map(ClusterWarning.fromJson),
    ),
    missingBytes: _i(j, 'missing_bytes'),
    confidence: _s(j, 'confidence'),
    baseline: j['baseline'] == null
        ? null
        : ClusterPlan.fromJson(_map(j['baseline'], 'baseline')),
  );
}

// ---------------------------------------------------------------- 运行

class ClusterRun {
  const ClusterRun({
    required this.runId,
    required this.modelId,
    required this.state,
    required this.generation,
    required this.replans,
    this.plan,
    this.failureMessage,
    this.failureDevice,
  });

  final String runId;
  final String modelId;

  /// 后端原文（planned / approving / staging / loading / warm / serving /
  /// draining / stopped / failed）；未知值原样保留。
  final String state;
  final int generation;
  final int replans;
  final ClusterPlan? plan;
  final String? failureMessage;
  final String? failureDevice;

  factory ClusterRun.fromJson(Json j) {
    final failure = j['failure'] == null ? null : _map(j['failure'], 'failure');
    final run = j['run_id'] ?? j['run'];
    return ClusterRun(
      runId: run is String ? run : '',
      modelId: _s(j, 'model_id'),
      state: _s(j, 'state'),
      generation: _i(j, 'generation'),
      replans: _i(j, 'replans'),
      plan: j['plan'] == null
          ? null
          : ClusterPlan.fromJson(_map(j['plan'], 'plan')),
      failureMessage: failure == null ? null : _sn(failure, 'message'),
      failureDevice: failure == null ? null : _sn(failure, 'device'),
    );
  }
}

class ClusterRunMetrics {
  const ClusterRunMetrics({
    required this.runId,
    required this.state,
    required this.queued,
    required this.active,
    required this.tokensPerSecond,
    required this.completedTokens,
    required this.stageMs,
    required this.hopMs,
    this.endpoint,
    this.predicted,
  });

  final String runId;
  final String state;
  final String? endpoint;
  final int queued;
  final int active;
  final double tokensPerSecond;
  final int completedTokens;
  final List<double> stageMs;
  final List<double> hopMs;
  final ClusterPrediction? predicted;

  factory ClusterRunMetrics.fromJson(Json j) => ClusterRunMetrics(
    runId: _s(j, 'run_id'),
    state: _s(j, 'state'),
    endpoint: _sn(j, 'endpoint'),
    queued: _i(j, 'queued'),
    active: _i(j, 'active'),
    tokensPerSecond: _d(j, 'tokens_per_second'),
    completedTokens: _i(j, 'completed_tokens'),
    stageMs: _list(_numbers(j, 'stage_ms')),
    hopMs: _list(_numbers(j, 'hop_ms')),
    predicted: j['predicted'] == null
        ? null
        : ClusterPrediction.fromJson(_map(j['predicted'], 'predicted')),
  );
}

/// `Query::StageStatus`：协调方或 join 方的单阶段实时计数。
class ClusterStageStatus {
  const ClusterStageStatus({
    required this.runId,
    required this.stage,
    required this.device,
    required this.layerLo,
    required this.layerHi,
    required this.state,
    required this.loadedBytes,
    required this.kvBytes,
    required this.sequences,
    required this.lastHeartbeatMs,
    required this.forwards,
    required this.tokens,
    required this.lastForwardMs,
  });

  final String runId;
  final int stage;
  final String device;
  final int layerLo;
  final int layerHi;

  /// 后端原文（planned / staging / loading / warm / serving / …）。
  final String state;
  final int loadedBytes;
  final int kvBytes;
  final int sequences;
  final int lastHeartbeatMs;
  final int forwards;
  final int tokens;
  final double lastForwardMs;

  factory ClusterStageStatus.fromJson(Json j) => ClusterStageStatus(
    runId: _s(j, 'run_id'),
    stage: _i(j, 'stage'),
    device: _s(j, 'device'),
    layerLo: _i(j, 'layer_lo'),
    layerHi: _i(j, 'layer_hi'),
    state: _s(j, 'state'),
    loadedBytes: _i(j, 'loaded_bytes'),
    kvBytes: _i(j, 'kv_bytes'),
    sequences: _i(j, 'sequences'),
    lastHeartbeatMs: _i(j, 'last_heartbeat_ms'),
    forwards: _i(j, 'forwards'),
    tokens: _i(j, 'tokens'),
    lastForwardMs: _d(j, 'last_forward_ms'),
  );
}

// ---------------------------------------------------------------- 模型

class ClusterModelSummary {
  const ClusterModelSummary({
    required this.id,
    required this.name,
    required this.layers,
    required this.bytes,
    this.quant = '',
  });

  final String id;
  final String name;
  final int layers;

  /// 后端清单没有量化字段时为空串，界面不展示量化。
  final String quant;
  final int bytes;

  factory ClusterModelSummary.fromJson(Json j) => ClusterModelSummary(
    id: _s(j, 'id'),
    name: _s(j, 'name'),
    layers: _i(j, 'layers'),
    quant: _s(j, 'quant'),
    bytes: _i(j, 'bytes'),
  );
}

List<ClusterModelSummary> decodeClusterModels(Json j) =>
    _list(_maps(j['models'], 'models').map(ClusterModelSummary.fromJson));
