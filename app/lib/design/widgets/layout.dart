import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// 宽屏左右分栏，窄屏上下堆叠。
class ResponsiveSplit extends StatelessWidget {
  const ResponsiveSplit({
    super.key,
    required this.primary,
    required this.secondary,
    this.breakpoint = 900,
    this.primaryFlex = 3,
    this.secondaryFlex = 2,
    this.spacing = 16,
  });

  final Widget primary;
  final Widget secondary;
  final double breakpoint;
  final int primaryFlex;
  final int secondaryFlex;
  final double spacing;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, box) {
        if (box.maxWidth < breakpoint) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              primary,
              SizedBox(height: spacing),
              secondary,
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(flex: primaryFlex, child: primary),
            SizedBox(width: spacing),
            Expanded(flex: secondaryFlex, child: secondary),
          ],
        );
      },
    );
  }
}

/// 左右两栏等高：两栏先各自按内容排高，较矮的一栏被拉到较高的那一栏的高度，
/// 所以右侧卡片的空占位能填满，并和左栏底边对齐。
/// 没有用 IntrinsicHeight：它在 LayoutBuilder 上会直接报错，而界面里到处都是 LayoutBuilder。
class EqualHeightColumns extends MultiChildRenderObjectWidget {
  EqualHeightColumns({
    super.key,
    required Widget primary,
    required Widget secondary,
    this.primaryFlex = 3,
    this.secondaryFlex = 2,
    this.spacing = 16,
  }) : super(children: [primary, secondary]);

  final int primaryFlex;
  final int secondaryFlex;
  final double spacing;

  @override
  RenderEqualHeightColumns createRenderObject(BuildContext context) =>
      RenderEqualHeightColumns(
        primaryFlex: primaryFlex,
        secondaryFlex: secondaryFlex,
        spacing: spacing,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    RenderEqualHeightColumns renderObject,
  ) {
    renderObject
      ..primaryFlex = primaryFlex
      ..secondaryFlex = secondaryFlex
      ..spacing = spacing
      ..markNeedsLayout();
  }
}

class _ColumnParentData extends ContainerBoxParentData<RenderBox> {}

class RenderEqualHeightColumns extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _ColumnParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _ColumnParentData> {
  RenderEqualHeightColumns({
    required this.primaryFlex,
    required this.secondaryFlex,
    required this.spacing,
  });

  int primaryFlex;
  int secondaryFlex;
  double spacing;

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _ColumnParentData) {
      child.parentData = _ColumnParentData();
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    defaultPaint(context, offset);
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    return defaultHitTestChildren(result, position: position);
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    final offset = (child.parentData! as _ColumnParentData).offset;
    transform.translateByDouble(offset.dx, offset.dy, 0, 1);
  }

  @override
  void performLayout() {
    final primary = firstChild!;
    final secondary = lastChild!;
    // 首帧可能拿到宽度为 0 的约束（Android 视口未就绪时），不能把负宽传给子级。
    final available = math.max(0.0, constraints.maxWidth - spacing);
    final primaryWidth =
        available * primaryFlex / (primaryFlex + secondaryFlex);
    final secondaryWidth = available - primaryWidth;

    primary.layout(
      BoxConstraints.tightFor(width: primaryWidth),
      parentUsesSize: true,
    );
    secondary.layout(
      BoxConstraints.tightFor(width: secondaryWidth),
      parentUsesSize: true,
    );
    final height = math.max(primary.size.height, secondary.size.height);
    if (primary.size.height < height) {
      primary.layout(
        BoxConstraints.tightFor(width: primaryWidth, height: height),
      );
    }
    if (secondary.size.height < height) {
      secondary.layout(
        BoxConstraints.tightFor(width: secondaryWidth, height: height),
      );
    }

    (primary.parentData! as _ColumnParentData).offset = Offset.zero;
    (secondary.parentData! as _ColumnParentData).offset = Offset(
      primaryWidth + spacing,
      0,
    );
    size = constraints.constrain(Size(constraints.maxWidth, height));
  }
}

class VGap extends StatelessWidget {
  const VGap(this.h, {super.key});
  final double h;
  @override
  Widget build(BuildContext context) => SizedBox(height: h);
}

/// 一条横向滚动的芯片/标签。滚出视口的那一侧淡出，而不是被硬切成半个字：
/// 手机上「安全」只露出一个「P」，看起来像渲染坏了。淡出只加在真的还有
/// 内容的那一侧——停在最左边时左边不淡，滚到头时右边不淡。
class ScrollFade extends StatefulWidget {
  const ScrollFade({super.key, required this.child, this.fade = 26});

  /// 横向排布的内容，通常是 `Row`。
  final Widget child;

  /// 淡出的宽度（逻辑像素）。
  final double fade;

  @override
  State<ScrollFade> createState() => _ScrollFadeState();
}

class _ScrollFadeState extends State<ScrollFade> {
  final _scroll = ScrollController();
  bool _left = false;
  bool _right = false;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_sync);
    // 首帧之后才知道内容有多宽，这时才判断要不要淡出。
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _sync() {
    if (!mounted || !_scroll.hasClients) return;
    final p = _scroll.position;
    final left = p.pixels > 0.5;
    final right = p.pixels < p.maxScrollExtent - 0.5;
    if (left == _left && right == _right) return;
    setState(() {
      _left = left;
      _right = right;
    });
  }

  @override
  Widget build(BuildContext context) {
    final scroll = SingleChildScrollView(
      controller: _scroll,
      scrollDirection: Axis.horizontal,
      child: widget.child,
    );
    // 内容宽度会变（筛选条上的数字跟着数据走），metrics 变了就重新判断。
    final watched = NotificationListener<ScrollMetricsNotification>(
      onNotification: (_) {
        // 这条通知在布局阶段发出，直接 setState 会撞上「build 期间改状态」。
        WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
        return false;
      },
      child: scroll,
    );
    if (!_left && !_right) return watched;
    return ShaderMask(
      blendMode: BlendMode.dstIn,
      shaderCallback: (rect) {
        final f = (widget.fade / rect.width).clamp(0.0, 0.4);
        // 只给真的被裁掉的那一侧加淡出；色标和颜色必须一一对应。
        final colors = <Color>[Colors.white];
        final stops = <double>[0];
        if (_left) {
          colors[0] = Colors.transparent;
          colors.add(Colors.white);
          stops.add(f);
        }
        if (_right) {
          colors.add(Colors.white);
          stops.add(1 - f);
          colors.add(Colors.transparent);
          stops.add(1);
        }
        return LinearGradient(colors: colors, stops: stops).createShader(rect);
      },
      child: watched,
    );
  }
}
