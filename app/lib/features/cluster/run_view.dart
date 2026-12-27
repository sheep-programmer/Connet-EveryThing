import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/cluster_operations.dart';
import '../../data/cluster_models.dart';
import '../../design/tokens.dart';
import '../../design/widgets/cet_card.dart';
import '../../design/widgets/layout.dart';
import '../../design/widgets/page_scaffold.dart';
import '../../design/widgets/section.dart';
import '../../design/widgets/term.dart';
import '../compute/shares_tabs.dart';
import 'model_picker.dart' show fmtModelBytes;
import 'start_sheet.dart' show clusterStateColor, clusterStateLabel;
import 'test_dialog.dart';

/// 集群运行视图：轮询运行状态、每阶段进度、队列与实测吞吐，
/// 支持停止（先排空）、重新规划和移除设备后重新规划。
/// 路由：`/shares/cluster/:run`。
class RunView extends StatefulWidget {
  const RunView({
    super.key,
    required this.cluster,
    required this.runId,
    required this.approve,
    this.sensitivity = 'private',
    this.testSupportFor,
    this.pollInterval = const Duration(milliseconds: 500),
    this.maxWait = const Duration(seconds: 120),
  });

  final ClusterOperations cluster;
  final String runId;
  final Future<String?> Function(String approvalId) approve;
  final String sensitivity;

  /// 由页面按当前模型接好；null 时不显示「测试对话」。
  final ClusterTestSupport Function(String modelId)? testSupportFor;
  final Duration pollInterval;
  final Duration maxWait;

  @override
  State<RunView> createState() => _RunViewState();
}

class _RunViewState extends State<RunView> {
  Timer? _poll;
  bool _polling = false;
  String? _currentRunId;
  ClusterRun? _run;
  ClusterRunMetrics? _metrics;
  List<ClusterStageStatus> _stages = const [];
  String? _error;
  String? _approvalId;
  String? _planId;
  bool _busy = false;
  bool _stopping = false;
  bool _finished = false;

  @override
  void initState() {
    super.initState();
    _currentRunId = widget.runId;
    _poll = Timer.periodic(widget.pollInterval, (_) => unawaited(_pollOnce()));
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  String get _state {
    final runState = _run?.state;
    if (_stopping && runState != 'stopped') return 'draining';
    return runState ?? '';
  }

  /// 被其它页面覆盖时暂停轮询；回到本页后下一次 tick 自然恢复。
  bool get _visible {
    if (!mounted) return false;
    return ModalRoute.of(context)?.isCurrent ?? true;
  }

  Future<void> _pollOnce() async {
    // A slow status read must not be overtaken by the next timer tick: the later
    // response could land first and the older one would then overwrite it.
    if (!mounted || !_visible || _finished || _polling) return;
    _polling = true;
    try {
      await _readRun();
    } finally {
      _polling = false;
    }
  }

  Future<void> _readRun() async {
    try {
      final run = await widget.cluster.run(_currentRunId);
      if (!mounted || _finished) return;
      if (run == null) {
        setState(() => _error = '核心没有返回这个运行的记录');
        return;
      }
      ClusterRunMetrics? metrics;
      try {
        metrics = await widget.cluster.metrics(run.runId);
      } on ClusterError {
        metrics = null;
      }
      final stages = <ClusterStageStatus>[];
      final plan = run.plan;
      if (plan != null) {
        for (var i = 0; i < plan.stages.length; i++) {
          try {
            stages.add(await widget.cluster.stageStatus(run.runId, i));
          } on ClusterError {
            // 阶段还没上报时保留计划信息，不整页报错。
          }
        }
      }
      if (!mounted || _finished) return;
      final terminal = run.state == 'stopped' || run.state == 'failed';
      if (terminal) {
        _poll?.cancel();
        _finished = true;
      }
      setState(() {
        _currentRunId = run.runId;
        _run = run;
        _metrics = metrics;
        _stages = stages;
        _error = null;
        if (run.state == 'stopped') _stopping = false;
      });
    } on ClusterError catch (error) {
      if (!mounted) return;
      setState(() => _error = error.message);
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = '读取运行状态失败：$error');
    }
  }

  Future<void> _stop() async {
    final runId = _currentRunId;
    if (runId == null || _busy) return;
    setState(() {
      _busy = true;
      _stopping = true;
      _error = null;
    });
    try {
      await widget.cluster.stop(runId, drainSeconds: 10);
      if (!mounted) return;
      setState(() => _busy = false);
      _resumePolling();
    } on ClusterError catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _stopping = false;
        _error = error.message;
      });
    }
  }

  void _resumePolling() {
    // 新运行或重新批准后必须恢复轮询：上一次运行进入 stopped/failed 时
    // 已经把 _finished 置位并按下了停止键，这里要显式清掉。
    _finished = false;
    if (_poll?.isActive ?? false) return;
    _poll = Timer.periodic(widget.pollInterval, (_) => unawaited(_pollOnce()));
  }

  Future<void> _askReplan({String? removeDevice}) async {
    final okay = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('重新规划'),
        content: Text(
          removeDevice == null
              ? '会先停止当前运行；当前请求会先排空，然后用同样的设备重新规划并启动。'
              : '会先停止当前运行；当前请求会先排空，然后移除 $removeDevice 并按剩余设备重新规划并启动。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('继续'),
          ),
        ],
      ),
    );
    if (okay == true) await _restart(removeDevice: removeDevice);
  }

  Future<void> _pickRemoveDevice() async {
    final run = _run;
    final plan = run?.plan;
    if (plan == null) return;
    final device = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('移除设备'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('移除后会停止当前运行，当前请求会先排空，再按剩余设备重新规划并启动。'),
            const SizedBox(height: 8),
            for (final stage in plan.stages)
              TextButton(
                onPressed: () => Navigator.pop(context, stage.device),
                child: Text(stage.device),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
        ],
      ),
    );
    if (device != null) await _askReplan(removeDevice: device);
  }

  Future<void> _restart({String? removeDevice}) async {
    final run = _run;
    final plan = run?.plan;
    final runId = _currentRunId;
    if (run == null || plan == null || runId == null) {
      setState(() => _error = '没有可用的原方案，无法重新规划');
      return;
    }
    setState(() {
      _busy = true;
      _stopping = true;
      _error = null;
    });
    try {
      await widget.cluster.stop(runId, drainSeconds: 10);
      if (!await _waitStopped(runId)) {
        throw const ClusterError('等待当前请求排空超时（120 秒），请稍后重试');
      }
      final devices = [for (final stage in plan.stages) stage.device];
      if (removeDevice != null) devices.remove(removeDevice);
      if (devices.isEmpty) {
        throw const ClusterError('至少需要保留一台设备');
      }
      final layers = plan.stages.last.layerHi;
      final cuts = _evenCuts(layers, devices.length);
      final planId = await widget.cluster.plan(
        modelId: run.modelId,
        sensitivity: widget.sensitivity,
        devices: devices,
        cuts: cuts,
      );
      if (planId == null || planId.isEmpty) {
        throw const ClusterError('核心未返回集群方案编号');
      }
      final started = await widget.cluster.start(planId);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _planId = planId;
        _approvalId = started.approvalId;
        if (started.pending) {
          _stopping = false;
          _currentRunId = null;
          _run = null;
          _metrics = null;
          _stages = const [];
        } else if (started.runId != null) {
          _stopping = false;
          _currentRunId = started.runId;
          _run = null;
          _metrics = null;
          _stages = const [];
        }
      });
      if (!started.pending) _resumePolling();
    } on ClusterError catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _stopping = false;
        _error = error.message;
      });
    }
  }

  Future<bool> _waitStopped(String runId) async {
    final deadline = DateTime.now().add(widget.maxWait);
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(widget.pollInterval);
      try {
        final run = await widget.cluster.run(runId);
        if (run == null || run.state == 'stopped' || run.state == 'failed') {
          return true;
        }
      } on ClusterError {
        // 状态暂时读不到时继续等排空。
      }
      if (!mounted) return false;
    }
    return false;
  }

  Future<void> _approveRestart() async {
    final approvalId = _approvalId;
    if (approvalId == null) return;
    setState(() => _busy = true);
    final error = await widget.approve(approvalId);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = error;
      _approvalId = null;
    });
    if (error == null) _resumePolling();
  }

  List<int> _evenCuts(int layers, int count) {
    final cuts = <int>[0];
    for (var i = 1; i < count; i++) {
      cuts.add((layers * i / count).round());
    }
    cuts.add(layers);
    return cuts;
  }

  void _openTestDialog() {
    final build = widget.testSupportFor;
    final run = _run;
    if (build == null || run == null) return;
    final endpoint = _metrics?.endpoint;
    if (endpoint == null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('尚未拿到网关端点，请稍后刷新再试')));
      return;
    }
    final support = build(run.modelId);
    showDialog<void>(
      context: context,
      builder: (context) => TestDialog(
        modelId: run.modelId,
        endpoint: Uri.parse(endpoint),
        issueToken: support.issue,
        approveToken: support.approve,
        transport: support.transport,
        demo: support.demo,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final run = _run;
    final metrics = _metrics;
    final state = _state;
    final stopped = run?.state == 'stopped';
    final failed = run?.state == 'failed';
    return PageScaffold(
      title: '集群运行',
      subtitle: '实测吞吐与预测并排看；重新规划会先排空当前请求',
      actions: [
        if (run != null) ...[
          // 手机端也保留测试对话；拖动/重新规划/移除设备仍只在桌面端。
          if (widget.testSupportFor != null && !stopped)
            TermAction('测试对话', onTap: _openTestDialog),
          if (context.metrics.isDesktop) ...[
            if (!stopped)
              TermAction('重新规划', onTap: _busy ? null : () => _askReplan()),
            if (!stopped)
              TermAction('移除设备', onTap: _busy ? null : _pickRemoveDevice),
          ],
          if (!stopped && !failed)
            TermAction(
              '停止',
              tone: ActionTone.danger,
              onTap: _busy ? null : _stop,
            ),
        ],
        TermAction('刷新', hint: 'r', onTap: _pollOnce),
      ],
      children: [
        const SharesTabBar(),
        const VGap(14),
        if (_error != null) ...[
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: c.critical.withValues(alpha: 0.10),
              border: Border.all(color: c.critical.withValues(alpha: 0.5)),
            ),
            child: Row(
              children: [
                Icon(Icons.error_outline, size: 18, color: c.critical),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _error!,
                    style: context.text.bodySmall?.copyWith(color: c.critical),
                  ),
                ),
              ],
            ),
          ),
          const VGap(14),
        ],
        if (run == null)
          CetCard(
            child: run == null && _currentRunId == null
                ? const Text('已提交重新规划，等待本机 owner 批准。')
                : const Text('正在读取运行状态…'),
          )
        else ...[
          CetCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Container(
                      width: 9,
                      height: 9,
                      decoration: BoxDecoration(
                        color: clusterStateColor(context, state),
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      clusterStateLabel(state),
                      style: context.text.headlineSmall?.copyWith(
                        color: clusterStateColor(context, state),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        '运行 ${run.runId} · 模型 ${run.modelId}',
                        style: context.text.bodySmall,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (_planId != null)
                      Text('方案 $_planId', style: context.text.bodySmall),
                  ],
                ),
                if (failed && run.failureMessage != null) ...[
                  const VGap(10),
                  Text(
                    '${run.failureDevice ?? '运行'} 失败：${run.failureMessage}',
                    style: context.text.bodySmall?.copyWith(color: c.critical),
                  ),
                ],
                if (_approvalId != null) ...[
                  const VGap(10),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: c.warning.withValues(alpha: 0.10),
                      border: Border.all(
                        color: c.warning.withValues(alpha: 0.5),
                      ),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            '等待本机 owner 批准重新规划（审批编号：$_approvalId）',
                            style: context.text.bodySmall,
                          ),
                        ),
                        TermAction(
                          '本机批准',
                          tone: ActionTone.primary,
                          onTap: _busy ? null : _approveRestart,
                        ),
                      ],
                    ),
                  ),
                ],
                const VGap(14),
                Wrap(
                  spacing: 22,
                  runSpacing: 12,
                  children: [
                    _Kpi(
                      label: '实测',
                      value:
                          '${metrics == null ? '—' : metrics.tokensPerSecond.toStringAsFixed(1)} token/s',
                    ),
                    _Kpi(label: '队列', value: '${metrics?.queued ?? '—'}'),
                    _Kpi(label: '活跃请求', value: '${metrics?.active ?? '—'}'),
                    _Kpi(
                      label: '已完成',
                      value: '${metrics?.completedTokens ?? '—'} token',
                    ),
                    if (metrics?.predicted != null)
                      _Kpi(
                        label: '预测',
                        value:
                            '${(metrics!.predicted!.singleTokS).toStringAsFixed(1)} token/s',
                      ),
                  ],
                ),
                if (metrics?.predicted != null && metrics != null) ...[
                  const VGap(10),
                  Text(
                    '预测 ${metrics.predicted!.singleTokS.toStringAsFixed(1)} token/s'
                    ' · 实测 ${metrics.tokensPerSecond.toStringAsFixed(1)} token/s'
                    ' · ${_deltaText(metrics)}',
                    style: context.text.bodySmall,
                  ),
                ],
                if (metrics?.endpoint != null) ...[
                  const VGap(10),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '端点 ${metrics!.endpoint}',
                          style: context.text.bodySmall,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      CopyText(metrics.endpoint!, display: '复制'),
                    ],
                  ),
                ],
              ],
            ),
          ),
          const VGap(16),
          const SectionHeader('阶段进度', subtitle: '每台设备加载的层、驻留序列与最近一次前向'),
          if (run.plan == null)
            CetCard(child: Text('核心没有返回这个运行的方案', style: context.text.bodySmall))
          else ...[
            CetCard(
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
              child: Column(
                children: [
                  for (var i = 0; i < run.plan!.stages.length; i++)
                    _StageProgressRow(
                      index: i,
                      stage: run.plan!.stages[i],
                      status: i < _stages.length ? _stages[i] : null,
                      fallbackState: state,
                    ),
                ],
              ),
            ),
            if (run.plan!.stages.isEmpty)
              Text('运行没有阶段信息', style: context.text.bodySmall),
          ],
        ],
      ],
    );
  }

  String _deltaText(ClusterRunMetrics metrics) {
    final predicted = metrics.predicted?.singleTokS ?? 0;
    final delta = metrics.tokensPerSecond - predicted;
    if (predicted <= 0) return '暂无可比预测';
    final sign = delta >= 0 ? '+' : '';
    return '比预测 $sign${delta.toStringAsFixed(1)}';
  }
}

class _Kpi extends StatelessWidget {
  const _Kpi({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [
      Text(label, style: context.text.labelMedium),
      const SizedBox(height: 2),
      Text(value, style: context.text.titleLarge),
    ],
  );
}

class _StageProgressRow extends StatelessWidget {
  const _StageProgressRow({
    required this.index,
    required this.stage,
    required this.status,
    required this.fallbackState,
  });

  final int index;
  final ClusterPlanStage stage;
  final ClusterStageStatus? status;
  final String fallbackState;

  @override
  Widget build(BuildContext context) {
    final live = status;
    final state = live?.state ?? fallbackState;
    final compact = context.windowClass.isCompact;
    final icon = Icon(
      state == 'failed'
          ? Icons.error_outline
          : state == 'serving'
          ? Icons.check_circle_outline
          : Icons.pending_rounded,
      size: 16,
      color: clusterStateColor(context, state),
    );
    final stateLabel = Text(
      clusterStateLabel(state),
      style: context.text.bodySmall?.copyWith(
        color: clusterStateColor(context, state),
        fontWeight: FontWeight.w600,
      ),
    );
    final details = <Widget>[
      Text(
        '${stage.layerLo}–${stage.layerHi} 层',
        style: context.text.bodySmall,
      ),
      if (live != null) ...[
        Text(
          '已加载 ${fmtModelBytes(live.loadedBytes)}',
          style: context.text.bodySmall,
        ),
        Text('序列 ${live.sequences}', style: context.text.bodySmall),
        Text('前向 ${live.forwards} 次', style: context.text.bodySmall),
      ],
    ];
    return Padding(
      key: ValueKey('cluster-run-stage-$index'),
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: compact
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    icon,
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        stage.device,
                        style: context.text.bodyMedium,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    stateLabel,
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.only(left: 24, top: 2),
                  child: Wrap(spacing: 12, runSpacing: 2, children: details),
                ),
              ],
            )
          : Row(
              children: [
                icon,
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    stage.device,
                    style: context.text.bodyMedium,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                for (final detail in details) ...[
                  detail,
                  const SizedBox(width: 12),
                ],
                stateLabel,
              ],
            ),
    );
  }
}
