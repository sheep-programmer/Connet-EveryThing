import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/cluster_operations.dart';
import '../../data/cluster_models.dart';
import '../../design/tokens.dart';
import '../../design/widgets/cet_card.dart';
import '../../design/widgets/layout.dart';
import '../../design/widgets/term.dart';
import 'model_picker.dart' show fmtModelBytes;

/// 集群选择与预览状态：设备集合、手动/自动分段、最新预览与请求序号。
///
/// 只有序号最新的响应可以写入 [preview]；重算期间保留上一次结果，
/// 失败时保留旧预测并记录可读的中文错误。
class ClusterSelectionState extends ChangeNotifier {
  ClusterSelectionState({
    required this.cluster,
    this.debounce = const Duration(milliseconds: 120),
  });

  final ClusterOperations cluster;
  final Duration debounce;

  List<String> _devices = const [];
  bool _auto = true;
  String? _modelId;
  List<int>? _cuts;
  ClusterPreview? _preview;
  String? _error;
  bool _recomputing = false;
  String _sensitivity = 'private';
  int _seq = 0;
  Timer? _timer;
  bool _disposed = false;

  List<String> get devices => _devices;
  bool get auto => _auto;
  String? get modelId => _modelId;
  List<int>? get cuts => _cuts;
  ClusterPreview? get preview => _preview;
  String? get error => _error;
  bool get recomputing => _recomputing;
  String get sensitivity => _sensitivity;

  void selectModel(String id) {
    if (_modelId == id) return;
    _modelId = id;
    _cuts = null;
    _runNow();
  }

  /// 选中的模型被移除后清空选择，避免继续预览一个已不存在的模型。
  void clearModel() {
    if (_modelId == null && _preview == null && _error == null) return;
    _modelId = null;
    _preview = null;
    _error = null;
    _recomputing = false;
    _seq++;
    _timer?.cancel();
    notifyListeners();
  }

  void toggleDevice(String id) {
    final next = [..._devices];
    if (!next.remove(id)) next.add(id);
    _auto = false;
    _devices = List.unmodifiable(next);
    _cuts = null;
    notifyListeners();
    _runNow();
  }

  void autoRecommend() {
    _auto = true;
    _devices = const [];
    _cuts = null;
    notifyListeners();
    _runNow();
  }

  /// 从设备详情路由预选该主机的设备；没有模型时只更新选择。
  void preselect(Iterable<String> ids) {
    final next = ids.toSet().toList();
    if (next.isEmpty) return;
    _auto = false;
    _devices = List.unmodifiable(next);
    _cuts = null;
    notifyListeners();
    _runNow();
  }

  /// 拖动结束后的新分段；从自动模式拖动时先把预览里的设备固定下来，
  /// 保证 cuts 长度与设备数量一致，后续创建方案原样使用。
  void setCuts(List<int> next) {
    final preview = _preview;
    if (_devices.isEmpty && preview != null && preview.stages.isNotEmpty) {
      _devices = List.unmodifiable(preview.stages.map((stage) => stage.device));
    }
    _auto = false;
    _cuts = List.unmodifiable(next);
    notifyListeners();
    _schedule();
  }

  void setSensitivity(String value) {
    if (_sensitivity == value) return;
    _sensitivity = value;
    _runNow();
  }

  void retry() => _runNow();

  void _runNow() {
    _timer?.cancel();
    unawaited(refresh());
  }

  void _schedule() {
    _timer?.cancel();
    _timer = Timer(debounce, () => unawaited(refresh()));
  }

  Future<void> refresh() async {
    final modelId = _modelId;
    if (modelId == null) return;
    final seq = ++_seq;
    _recomputing = true;
    _error = null;
    notifyListeners();
    try {
      final result = await cluster.preview(
        modelId: modelId,
        devices: _devices,
        cuts: _cuts,
        sensitivity: _sensitivity,
      );
      if (_disposed || seq != _seq) return;
      _preview = result;
    } on ClusterError catch (error) {
      if (_disposed || seq != _seq) return;
      _error = error.message;
    } catch (error) {
      if (_disposed || seq != _seq) return;
      _error = '预览失败：$error';
    }
    if (_disposed || seq != _seq) return;
    _recomputing = false;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    super.dispose();
  }
}

/// 横向层分配条、预测与对照。
///
/// 桌面端可以拖动段边界，拖动结束把新 cuts 交给 [ClusterSelectionState]，
/// 由状态层做 120 ms 去抖后重新请求预览；手机端只展示、不提供把手。
class PlanPreview extends StatefulWidget {
  const PlanPreview({super.key, required this.state, this.kinds = const {}});

  final ClusterSelectionState state;

  /// 设备 id → 后端原文的 kind（cpu / gpu / …），用于分段配色。
  final Map<String, String> kinds;

  @override
  State<PlanPreview> createState() => _PlanPreviewState();
}

class _PlanPreviewState extends State<PlanPreview> {
  List<int>? _draft;
  List<int>? _dragStart;
  double _dragStartX = 0;

  List<int> _cutsFor(ClusterPreview preview) {
    final manual = _draft ?? widget.state.cuts;
    if (manual != null && manual.length == preview.stages.length + 1) {
      return manual;
    }
    return [0, for (final stage in preview.stages) stage.layerHi];
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.state,
      builder: (context, _) {
        final state = widget.state;
        final preview = state.preview;
        if (preview == null) {
          return CetCard(
            child: Text(
              state.error == null ? '等待设备与模型后生成预览。' : state.error!,
              style: context.text.bodyMedium,
            ),
          );
        }
        final cuts = _cutsFor(preview);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _bar(context, preview, cuts),
            const VGap(12),
            _prediction(context, preview),
          ],
        );
      },
    );
  }

  Widget _bar(BuildContext context, ClusterPreview preview, List<int> cuts) {
    final layers = cuts.last;
    if (layers <= 0 || preview.stages.isEmpty) {
      return const SizedBox.shrink();
    }
    final c = context.cet;
    final draggable =
        context.metrics.isDesktop &&
        cuts.length > 2 &&
        preview.stages.length == cuts.length - 1;
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        return SizedBox(
          height: 46,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Row(
                children: [
                  for (var i = 0; i < preview.stages.length; i++)
                    Expanded(
                      flex:
                          (preview.stages[i].layerHi -
                                  preview.stages[i].layerLo)
                              .clamp(1, 1 << 20),
                      child: Container(
                        key: ValueKey('cluster-stage-$i'),
                        height: 46,
                        margin: EdgeInsets.only(
                          right: i == preview.stages.length - 1 ? 0 : 2,
                        ),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        alignment: Alignment.centerLeft,
                        decoration: BoxDecoration(
                          color: _kindColor(
                            context,
                            preview.stages[i].device,
                          ).withValues(alpha: 0.18),
                          border: Border.all(
                            color: _kindColor(
                              context,
                              preview.stages[i].device,
                            ).withValues(alpha: 0.55),
                          ),
                        ),
                        child: Text(
                          '${preview.stages[i].device} · '
                          '${preview.stages[i].layerHi - preview.stages[i].layerLo} 层',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: context.text.labelSmall,
                        ),
                      ),
                    ),
                ],
              ),
              if (draggable)
                for (var i = 1; i < cuts.length - 1; i++)
                  Positioned(
                    left: width * cuts[i] / layers - 8,
                    top: 0,
                    bottom: 0,
                    child: GestureDetector(
                      key: ValueKey('cluster-cut-$i'),
                      behavior: HitTestBehavior.opaque,
                      onHorizontalDragStart: (details) {
                        setState(() {
                          _dragStart = cuts;
                          _draft = cuts;
                          _dragStartX = details.globalPosition.dx;
                        });
                      },
                      onHorizontalDragUpdate: (details) {
                        final start = _dragStart;
                        if (start == null) return;
                        final delta =
                            (details.globalPosition.dx - _dragStartX) /
                            width *
                            layers;
                        final next = [...start];
                        next[i] = (start[i] + delta.round()).clamp(
                          start[i - 1] + 1,
                          start[i + 1] - 1,
                        );
                        setState(() => _draft = next);
                      },
                      onHorizontalDragEnd: (_) {
                        final draft = _draft;
                        setState(() {
                          _draft = null;
                          _dragStart = null;
                        });
                        if (draft != null && !_sameCuts(draft, cuts)) {
                          widget.state.setCuts(draft);
                        }
                      },
                      child: SizedBox(
                        width: 16,
                        height: 46,
                        child: Center(
                          child: Container(
                            width: 2,
                            height: 30,
                            color: c.borderStrong,
                          ),
                        ),
                      ),
                    ),
                  ),
            ],
          ),
        );
      },
    );
  }

  Widget _prediction(BuildContext context, ClusterPreview preview) {
    final c = context.cet;
    final state = widget.state;
    final statusColor = preview.fits ? c.good : c.critical;
    final baseline = preview.baseline;
    final conclusion = _conclusion(preview, baseline);
    return CetCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: statusColor.withValues(alpha: 0.14),
                  border: Border.all(color: statusColor.withValues(alpha: 0.6)),
                ),
                child: Text(
                  preview.fits ? '可以放下' : '放不下',
                  style: context.text.labelMedium?.copyWith(
                    color: statusColor,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              if (state.recomputing)
                Row(
                  key: const ValueKey('cluster-preview-recomputing'),
                  children: [
                    SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: c.textMuted,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text('正在重新计算…', style: context.text.bodySmall),
                  ],
                )
              else
                Text(
                  '置信度 ${preview.confidence}',
                  style: context.text.bodySmall,
                ),
            ],
          ),
          const VGap(10),
          Wrap(
            spacing: 18,
            runSpacing: 6,
            children: [
              Text(
                '首 token ${preview.ttftMs.toStringAsFixed(0)} ms',
                style: context.text.bodyMedium,
              ),
              Text(
                '单请求 ${preview.singleTokS.toStringAsFixed(1)} token/s',
                style: context.text.bodyMedium,
              ),
              Text(
                '并发 ${preview.aggregateTokS.toStringAsFixed(1)} token/s',
                style: context.text.bodyMedium,
              ),
              Text('瓶颈 ${preview.bottleneck}', style: context.text.bodyMedium),
            ],
          ),
          if (baseline != null) ...[
            const VGap(6),
            Text(
              '最佳单机 ${baseline.predicted.singleTokS.toStringAsFixed(1)} token/s'
              ' · $conclusion',
              style: context.text.bodySmall,
            ),
          ],
          if (!preview.fits) ...[
            const VGap(8),
            Text(
              '还差 ${fmtModelBytes(preview.missingBytes)}。'
              '减少分配层数，或加入更多设备。',
              style: context.text.bodyMedium?.copyWith(color: c.critical),
            ),
          ],
          for (final warning in preview.warnings) ...[
            const VGap(6),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.warning_amber_rounded, size: 15, color: c.warning),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(warning.text, style: context.text.bodySmall),
                ),
              ],
            ),
          ],
          if (state.error != null) ...[
            const VGap(10),
            Container(
              key: const ValueKey('cluster-preview-error'),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: c.critical.withValues(alpha: 0.1),
                border: Border.all(color: c.critical.withValues(alpha: 0.5)),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.error_outline_rounded,
                    size: 16,
                    color: c.critical,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(state.error!, style: context.text.bodySmall),
                  ),
                  TermAction('重试', dense: true, onTap: state.retry),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Color _kindColor(BuildContext context, String device) {
    final kind =
        widget.kinds[device] ?? (device.endsWith(':gpu') ? 'gpu' : 'cpu');
    return kind == 'gpu' ? context.cet.brand : context.cet.info;
  }

  String _conclusion(ClusterPreview preview, ClusterPlan? baseline) {
    if (!preview.fits) return '当前选择放不下。';
    if (baseline == null) return '没有可信的单机对照。';
    final single = baseline.predicted.singleTokS;
    if (single <= 0) return '单机基线没有可信速度。';
    final ratio = preview.singleTokS / single;
    if (ratio >= 1.05) {
      return '比最佳单机快 ${((ratio - 1) * 100).round()}%。';
    }
    if (ratio <= 0.95) return '不如最佳单机，建议直接用单机。';
    return '与最佳单机相当。';
  }

  bool _sameCuts(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
