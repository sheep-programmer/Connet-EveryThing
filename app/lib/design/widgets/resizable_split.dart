import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../motion.dart';
import '../tokens.dart';

/// 分隔线接受沿轴拖动、方向键微调和双击等分。
class ResizableSplit extends StatefulWidget {
  const ResizableSplit({
    super.key,
    required this.axis,
    required this.ratio,
    required this.first,
    required this.second,
    required this.gripKey,
    required this.onRatio,
    this.minimumExtent = 0,
  });

  final Axis axis;
  final double ratio, minimumExtent;
  final Widget first, second;
  final Key gripKey;
  final ValueChanged<double> onRatio;

  @override
  State<ResizableSplit> createState() => _ResizableSplitState();
}

class _ResizableSplitState extends State<ResizableSplit> {
  bool _hovered = false;
  bool _dragging = false;

  void _setDragging(bool value) {
    if (_dragging != value) setState(() => _dragging = value);
  }

  @override
  Widget build(BuildContext context) {
    final horizontal = widget.axis == Axis.horizontal;
    return LayoutBuilder(
      builder: (context, box) {
        final extent = horizontal ? box.maxWidth : box.maxHeight;
        final grip = math.min(12.0, extent);
        final space = extent - grip;
        final lower = space == 0
            ? 0.5
            : (widget.minimumExtent / space).clamp(0.15, 0.5);
        final value = widget.ratio.clamp(lower, 1 - lower);
        void change(double next) =>
            widget.onRatio(next.clamp(lower, 1 - lower));
        void drag(DragUpdateDetails d) {
          if (space == 0) return;
          final box = context.findRenderObject() as RenderBox;
          final point = box.globalToLocal(d.globalPosition);
          change(((horizontal ? point.dx : point.dy) - grip / 2) / space);
        }

        return Flex(
          direction: widget.axis,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              width: horizontal ? space * value : null,
              height: horizontal ? null : space * value,
              child: widget.first,
            ),
            Semantics(
              label: horizontal ? '调整左右分栏' : '调整上下分栏',
              value: '${(value * 100).round()}%',
              onIncrease: value < 1 - lower ? () => change(value + 0.05) : null,
              increasedValue:
                  '${((value + 0.05).clamp(lower, 1 - lower) * 100).round()}%',
              onDecrease: value > lower ? () => change(value - 0.05) : null,
              decreasedValue:
                  '${((value - 0.05).clamp(lower, 1 - lower) * 100).round()}%',
              child: CallbackShortcuts(
                bindings: {
                  SingleActivator(
                    horizontal
                        ? LogicalKeyboardKey.arrowLeft
                        : LogicalKeyboardKey.arrowUp,
                  ): () =>
                      change(value - 0.05),
                  SingleActivator(
                    horizontal
                        ? LogicalKeyboardKey.arrowRight
                        : LogicalKeyboardKey.arrowDown,
                  ): () =>
                      change(value + 0.05),
                  const SingleActivator(LogicalKeyboardKey.enter): () =>
                      change(0.5),
                },
                child: Focus(
                  child: Builder(
                    builder: (context) {
                      final active =
                          _hovered || _dragging || Focus.of(context).hasFocus;
                      final palette = context.cet;
                      return MouseRegion(
                        cursor: horizontal
                            ? SystemMouseCursors.resizeColumn
                            : SystemMouseCursors.resizeRow,
                        onEnter: (_) => setState(() => _hovered = true),
                        onExit: (_) => setState(() => _hovered = false),
                        child: GestureDetector(
                          key: widget.gripKey,
                          behavior: HitTestBehavior.opaque,
                          onTapDown: (_) => Focus.of(context).requestFocus(),
                          onDoubleTap: () => change(0.5),
                          onHorizontalDragStart: horizontal
                              ? (_) => _setDragging(true)
                              : null,
                          onHorizontalDragEnd: horizontal
                              ? (_) => _setDragging(false)
                              : null,
                          onHorizontalDragCancel: horizontal
                              ? () => _setDragging(false)
                              : null,
                          onHorizontalDragUpdate: horizontal ? drag : null,
                          onVerticalDragStart: horizontal
                              ? null
                              : (_) => _setDragging(true),
                          onVerticalDragEnd: horizontal
                              ? null
                              : (_) => _setDragging(false),
                          onVerticalDragCancel: horizontal
                              ? null
                              : () => _setDragging(false),
                          onVerticalDragUpdate: horizontal ? null : drag,
                          child: SizedBox(
                            width: horizontal ? grip : null,
                            height: horizontal ? null : grip,
                            child: Center(
                              child: AnimatedContainer(
                                duration: CetMotion.of(context, CetMotion.fast),
                                curve: CetMotion.standard,
                                width: horizontal ? (active ? 2 : 1) : null,
                                height: horizontal ? null : (active ? 2 : 1),
                                decoration: BoxDecoration(
                                  color: active
                                      ? palette.brand
                                      : palette.borderStrong,
                                  boxShadow: active
                                      ? [
                                          BoxShadow(
                                            color: palette.brand.withValues(
                                              alpha: 0.32,
                                            ),
                                            blurRadius: 6,
                                          ),
                                        ]
                                      : null,
                                ),
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
            Expanded(child: widget.second),
          ],
        );
      },
    );
  }
}
