import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/cluster_operations.dart';
import '../../data/cluster_models.dart';
import '../../design/tokens.dart';
import '../../design/widgets/cet_card.dart';
import '../../design/widgets/layout.dart';
import '../../design/widgets/section.dart';
import '../../design/widgets/term.dart';
import 'model_picker.dart' show fmtModelBytes;

/// 集群运行状态的中文标签；未知状态原样显示，方便对照核心日志。
String clusterStateLabel(String state) => switch (state) {
  'planned' => '已规划',
  'approving' => '等待审批',
  'staging' => '准备',
  'loading' => '加载中',
  'warm' => '预热中',
  'serving' => '服务中',
  'draining' => '排空中',
  'stopped' => '已停止',
  'failed' => '失败',
  _ => state,
};

Color clusterStateColor(BuildContext context, String state) {
  final c = context.cet;
  return switch (state) {
    'serving' => c.good,
    'failed' => c.critical,
    'draining' || 'approving' => c.warning,
    'loading' || 'warm' || 'staging' => c.info,
    _ => c.textMuted,
  };
}

/// 启动集群：确认设备与模型 → `cluster.plan` → 审批（L4）→ `cluster.start`
/// → 每 500 ms 轮询运行状态与每个阶段的进度，最长等 120 秒。
class StartSheet extends StatefulWidget {
  const StartSheet({
    super.key,
    required this.cluster,
    required this.modelId,
    required this.modelName,
    required this.devices,
    required this.cuts,
    required this.sensitivity,
    required this.approve,
    this.onOpenRun,
    this.pollInterval = const Duration(milliseconds: 500),
    this.maxWait = const Duration(seconds: 120),
  });

  final ClusterOperations cluster;
  final String modelId;
  final String modelName;

  /// 已选设备，顺序就是流水线顺序。
  final List<String> devices;

  /// 与 [devices] 对应的切分点，null 表示让规划器决定。
  final List<int>? cuts;
  final String sensitivity;

  /// 本机 owner 批准；返回中文错误，null 表示成功。
  final Future<String?> Function(String approvalId) approve;

  /// 打开该运行的完整视图；null 时不给入口。
  final ValueChanged<String>? onOpenRun;

  final Duration pollInterval;
  final Duration maxWait;

  @override
  State<StartSheet> createState() => _StartSheetState();
}

class _StartSheetState extends State<StartSheet> {
  Timer? _poll;

  /// 每次重新开始轮询就递增；旧的一拍返回后直接丢弃，不会覆盖新一轮状态。
  int _pollGeneration = 0;
  bool _polling = false;
  DateTime? _deadline;
  bool _busy = false;
  bool _finished = false;
  bool _waitingApproval = false;
  String? _planId;
  String? _runId;
  String? _approvalId;
  String? _error;
  ClusterRun? _run;
  List<ClusterStageStatus> _stages = const [];

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _generate() async {
    setState(() {
      _busy = true;
      _error = null;
      _run = null;
      _stages = const [];
      _finished = false;
    });
    try {
      final planId = await widget.cluster.plan(
        modelId: widget.modelId,
        sensitivity: widget.sensitivity,
        devices: widget.devices,
        cuts: widget.cuts,
      );
      if (planId == null || planId.isEmpty) {
        throw const ClusterError('核心未返回集群方案编号');
      }
      final started = await widget.cluster.start(planId);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _planId = planId;
        _runId = started.runId;
        _approvalId = started.approvalId;
        _waitingApproval = started.pending;
      });
      if (!started.pending) {
        _startPolling(immediate: true);
      }
    } on ClusterError catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = error.message;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '启动集群失败：$error';
      });
    }
  }

  Future<void> _approve() async {
    final approvalId = _approvalId;
    if (approvalId == null) return;
    setState(() => _busy = true);
    final error = await widget.approve(approvalId);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = error;
      _approvalId = null;
      _waitingApproval = false;
    });
    if (error != null) return;
    // 批准后核心才会真正创建运行；按最新运行查。
    _startPolling(immediate: false);
  }

  void _startPolling({required bool immediate}) {
    _poll?.cancel();
    final generation = ++_pollGeneration;
    _deadline = DateTime.now().add(widget.maxWait);
    _poll = Timer.periodic(
      widget.pollInterval,
      (_) => unawaited(_pollOnce(generation)),
    );
    if (immediate) unawaited(_pollOnce(generation));
  }

  bool _stalePoll(int generation) =>
      !mounted || _finished || generation != _pollGeneration;

  Future<void> _pollOnce(int generation) async {
    // 定时器和「立即查一次」可能重叠；同一时刻只允许一个请求在飞，
    // 旧一轮的迟到结果也不再写回界面。
    if (_stalePoll(generation) || _polling) return;
    _polling = true;
    try {
      final deadline = _deadline;
      if (deadline != null && DateTime.now().isAfter(deadline)) {
        _poll?.cancel();
        if (_stalePoll(generation)) return;
        setState(() => _error = '等待运行状态超时（120 秒）；请在授权页确认后重试');
        return;
      }
      final run = await widget.cluster.run(_runId);
      if (_stalePoll(generation) || run == null) return;
      final stages = <ClusterStageStatus>[];
      final plan = run.plan;
      if (plan != null) {
        for (var i = 0; i < plan.stages.length; i++) {
          try {
            stages.add(await widget.cluster.stageStatus(run.runId, i));
          } on ClusterError {
            // 单个阶段还没上报时继续显示其余阶段，不让整页报错。
          }
          if (_stalePoll(generation)) return;
        }
      }
      if (run.state == 'serving' ||
          run.state == 'failed' ||
          run.state == 'stopped') {
        if (_stalePoll(generation)) return;
        _poll?.cancel();
        _finished = true;
      }
      setState(() {
        _runId = run.runId;
        _run = run;
        _stages = stages;
        _error = null;
      });
    } on ClusterError catch (error) {
      if (_stalePoll(generation)) return;
      setState(() => _error = error.message);
    } catch (error) {
      if (_stalePoll(generation)) return;
      setState(() => _error = '读取运行状态失败：$error');
    } finally {
      _polling = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final run = _run;
    final started = run != null;
    final state = run?.state ?? '';
    return CetCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SectionHeader('启动', subtitle: '确认方案后启动；本机 owner 批准前不会占用设备'),
          Text('模型：${widget.modelName}', style: context.text.bodyMedium),
          const SizedBox(height: 2),
          Text(
            '设备：${widget.devices.join(' → ')}',
            style: context.text.bodySmall,
          ),
          const SizedBox(height: 4),
          Text(
            '分配：${widget.cuts == null ? '由规划器决定' : widget.cuts!.join(' / ')}',
            style: context.text.bodySmall,
          ),
          const VGap(14),
          if (!started && !_waitingApproval && _approvalId == null)
            Align(
              alignment: Alignment.centerLeft,
              child: TermAction(
                '生成方案并启动',
                tone: ActionTone.primary,
                busy: _busy,
                onTap: _generate,
              ),
            ),
          if (_busy && !started)
            Text('正在规划并启动…', style: context.text.bodySmall),
          if (_approvalId != null) ...[
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: c.warning.withValues(alpha: 0.10),
                border: Border.all(color: c.warning.withValues(alpha: 0.5)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('等待本机 owner 批准', style: context.text.titleSmall),
                  const SizedBox(height: 4),
                  Text('审批编号：$_approvalId', style: context.text.bodySmall),
                  const SizedBox(height: 2),
                  Text(
                    '启动属于 L4 操作，需要在本机确认；批准前设备不会被占用。',
                    style: context.text.bodySmall,
                  ),
                  const SizedBox(height: 8),
                  TermAction(
                    '本机批准',
                    tone: ActionTone.primary,
                    onTap: _busy ? null : _approve,
                  ),
                ],
              ),
            ),
          ],
          if (started) ...[
            Row(
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: clusterStateColor(context, state),
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  clusterStateLabel(state),
                  style: context.text.titleMedium?.copyWith(
                    color: clusterStateColor(context, state),
                  ),
                ),
                const SizedBox(width: 10),
                Text('运行 $_runId', style: context.text.bodySmall),
                if (_planId != null) ...[
                  const SizedBox(width: 10),
                  Text('方案 $_planId', style: context.text.bodySmall),
                ],
              ],
            ),
            const VGap(10),
            for (
              var i = 0;
              i < (run.plan?.stages.length ?? _stages.length);
              i++
            )
              _StageRow(
                index: i,
                planStage: run.plan != null && i < run.plan!.stages.length
                    ? run.plan!.stages[i]
                    : null,
                status: i < _stages.length ? _stages[i] : null,
                fallbackState: state,
              ),
            if (run.failureMessage != null) ...[
              const VGap(10),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: c.critical.withValues(alpha: 0.10),
                  border: Border.all(color: c.critical.withValues(alpha: 0.5)),
                ),
                child: Text(
                  '${run.failureDevice ?? '运行'} 失败：${run.failureMessage}',
                  style: context.text.bodySmall?.copyWith(color: c.critical),
                ),
              ),
            ],
            if (_runId != null &&
                widget.onOpenRun != null &&
                run.state != 'failed') ...[
              const VGap(12),
              Align(
                alignment: Alignment.centerLeft,
                child: TermAction(
                  '打开运行视图',
                  onTap: () => widget.onOpenRun!(_runId!),
                ),
              ),
            ],
          ],
          if (_error != null) ...[
            const VGap(10),
            Text(
              _error!,
              style: context.text.bodySmall?.copyWith(color: c.critical),
            ),
          ],
        ],
      ),
    );
  }
}

class _StageRow extends StatelessWidget {
  const _StageRow({
    required this.index,
    required this.planStage,
    required this.status,
    required this.fallbackState,
  });

  final int index;
  final ClusterPlanStage? planStage;
  final ClusterStageStatus? status;
  final String fallbackState;

  @override
  Widget build(BuildContext context) {
    final stage = planStage;
    final live = status;
    final state = live?.state ?? fallbackState;
    final device = stage?.device ?? live?.device ?? '';
    final layers = stage == null ? '' : '${stage.layerLo}–${stage.layerHi} 层';
    final loaded = live == null ? null : fmtModelBytes(live.loadedBytes);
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
    return Padding(
      key: ValueKey('cluster-start-stage-$index'),
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: context.windowClass.isCompact
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    icon,
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        device,
                        style: context.text.bodyMedium,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    stateLabel,
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.only(left: 24, top: 2),
                  child: Wrap(
                    spacing: 12,
                    runSpacing: 2,
                    children: [
                      if (layers.isNotEmpty)
                        Text(layers, style: context.text.bodySmall),
                      if (loaded != null)
                        Text('已加载 $loaded', style: context.text.bodySmall),
                    ],
                  ),
                ),
              ],
            )
          : Row(
              children: [
                icon,
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    device,
                    style: context.text.bodyMedium,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (layers.isNotEmpty)
                  Text(layers, style: context.text.bodySmall),
                if (loaded != null) ...[
                  const SizedBox(width: 12),
                  Text('已加载 $loaded', style: context.text.bodySmall),
                ],
                const SizedBox(width: 12),
                stateLabel,
              ],
            ),
    );
  }
}
