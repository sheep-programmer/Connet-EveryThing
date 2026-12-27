import 'package:flutter/material.dart';

/// 全应用共用的动效节奏：时长与曲线只从这里取，控件不各写各的数字。
/// 「减少动态效果」（系统设置或应用内设置，两者都并入 MediaQuery）开启时，
/// 所有时长变成 0，界面直接到达最终状态。
abstract final class CetMotion {
  static const fast = Duration(milliseconds: 110);
  static const base = Duration(milliseconds: 180);
  static const slow = Duration(milliseconds: 280);

  /// 状态变化：先快后慢，像是停稳了。
  static const standard = Curves.easeOutCubic;

  /// 页面切换与磁贴入场：比 standard 更柔和。
  static const emphasized = Cubic(0.2, 0, 0, 1);

  static bool reduced(BuildContext context) =>
      MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  /// 主题切换的首帧和减少动态效果时，控件直接绘制目标状态。
  static Duration of(BuildContext context, Duration duration) =>
      reduced(context) || _ThemeFrame.changing(context)
      ? Duration.zero
      : duration;
}

/// 主题已切换时，内层控件的背景也要立即换色。只跳过这一帧的过渡，
/// 保留子树、输入焦点和会话，下一帧恢复悬停与按压反馈。
class CetThemeTransition extends StatefulWidget {
  const CetThemeTransition({super.key, required this.child});
  final Widget child;

  @override
  State<CetThemeTransition> createState() => _CetThemeTransitionState();
}

class _CetThemeTransitionState extends State<CetThemeTransition> {
  Brightness? _previous;
  bool _changing = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final brightness = Theme.of(context).brightness;
    if (_previous != null && _previous != brightness && !_changing) {
      _changing = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _changing = false);
      });
    }
    _previous = brightness;
  }

  @override
  Widget build(BuildContext context) =>
      _ThemeFrame(snap: _changing, child: widget.child);
}

class _ThemeFrame extends InheritedWidget {
  const _ThemeFrame({required this.snap, required super.child});
  final bool snap;
  static bool changing(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_ThemeFrame>()?.snap ?? false;
  @override
  bool updateShouldNotify(_ThemeFrame oldWidget) => snap != oldWidget.snap;
}
