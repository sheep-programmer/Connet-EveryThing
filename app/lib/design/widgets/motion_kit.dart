import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../motion.dart';

/// 动效小件：入场、数字变化。全部只用 [CetMotion] 的时长与曲线；
/// 「减少动态效果」开启时直接到达终态，不做任何过渡。
///
/// 不用 Timer 做错峰：错峰靠同一个控制器上的 Interval 实现，
/// 所以测试结束时不会残留未完成的定时器。

/// 错峰入场：内容从下方轻微上浮并淡入，[index] 越大越晚出现。
///
/// 总时长上限约 340ms（最多错开 4 档），页面刚打开就基本稳定，
/// 不会让按钮在入场途中长时间处于移动状态。
class CetReveal extends StatefulWidget {
  const CetReveal({super.key, this.index = 0, required this.child});

  final int index;
  final Widget child;

  static const _stepMs = 30;
  static const _maxSteps = 4;
  static const _spanMs = 220;

  @override
  State<CetReveal> createState() => _CetRevealState();
}

class _CetRevealState extends State<CetReveal>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  late Animation<double> _t;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final existing = _controller;
    if (existing != null) {
      if (CetMotion.reduced(context)) existing.value = 1;
      return;
    }
    final steps = math.min(widget.index, CetReveal._maxSteps);
    final delayMs = steps * CetReveal._stepMs;
    final totalMs = delayMs + CetReveal._spanMs;
    final controller = AnimationController(
      vsync: this,
      duration: Duration(milliseconds: totalMs),
    );
    _controller = controller;
    _t = CurvedAnimation(
      parent: controller,
      curve: Interval(delayMs / totalMs, 1, curve: CetMotion.emphasized),
    );
    if (CetMotion.reduced(context)) {
      controller.value = 1;
    } else {
      controller.forward();
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: _t,
      child: SlideTransition(
        position: Tween<Offset>(
          begin: const Offset(0, 0.025),
          end: Offset.zero,
        ).animate(_t),
        child: widget.child,
      ),
    );
  }
}

/// 数字变化时滚到新值：首次出现从 0 数到当前值，之后数值变化时从旧值过渡。
/// 文字样式和普通 Text 一样；[key] 可以放在这里供测试定位。
class CetCountUp extends StatelessWidget {
  const CetCountUp(this.value, {super.key, this.style});

  final int value;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0, end: value.toDouble()),
      duration: CetMotion.of(context, CetMotion.slow),
      curve: CetMotion.standard,
      builder: (context, v, _) =>
          Text('${v.round()}', style: style, maxLines: 1),
    );
  }
}

/// 在线状态小圆点的呼吸光晕：外圈缓慢扩散淡出。减少动态效果时只画静态圆点。
class CetPulseDot extends StatefulWidget {
  const CetPulseDot({super.key, required this.color, this.size = 8});

  final Color color;
  final double size;

  @override
  State<CetPulseDot> createState() => _CetPulseDotState();
}

class _CetPulseDotState extends State<CetPulseDot>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final controller = _controller ??= AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1800),
    );
    if (CetMotion.reduced(context)) {
      controller.stop();
      controller.value = 0;
    } else if (!controller.isAnimating) {
      controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dot = Container(
      width: widget.size,
      height: widget.size,
      decoration: BoxDecoration(color: widget.color, shape: BoxShape.circle),
    );
    final controller = _controller;
    if (controller == null || !controller.isAnimating) {
      return SizedBox.square(
        dimension: widget.size * 2.2,
        child: Center(child: dot),
      );
    }
    return SizedBox.square(
      dimension: widget.size * 2.2,
      child: AnimatedBuilder(
        animation: controller,
        builder: (context, child) {
          final t = controller.value;
          return Stack(
            alignment: Alignment.center,
            children: [
              Container(
                width: widget.size + widget.size * 1.2 * t,
                height: widget.size + widget.size * 1.2 * t,
                decoration: BoxDecoration(
                  color: widget.color.withValues(alpha: 0.35 * (1 - t)),
                  shape: BoxShape.circle,
                ),
              ),
              child!,
            ],
          );
        },
        child: dot,
      ),
    );
  }
}
