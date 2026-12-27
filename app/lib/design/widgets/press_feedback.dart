import 'package:flutter/material.dart';

import '../motion.dart';

/// What a tappable surface is doing right now. Builders read it to draw hover,
/// pressed and keyboard-focus states the same way everywhere.
@immutable
class PressState {
  const PressState({
    this.hovered = false,
    this.pressed = false,
    this.focused = false,
    this.enabled = true,
  });

  final bool hovered;
  final bool pressed;

  /// Keyboard focus, shown only when the user is navigating with the keyboard.
  final bool focused;
  final bool enabled;
}

/// One place for the interaction feedback of a custom tappable control: the
/// pointer cursor, hover, a brief press-in, a focus ring for keyboard users, and
/// Enter / Space to activate. Controls that already use an InkWell get the same
/// pressed and focus colours from the theme.
class PressFeedback extends StatefulWidget {
  const PressFeedback({
    super.key,
    required this.onTap,
    required this.builder,
    this.onDoubleTap,
    this.onSecondaryTapDown,
    this.onSecondaryTapUp,
    this.onHoverChanged,
    this.pressedScale = 0.97,
    this.hoveredLift = 0,
    this.excludeGestureSemantics = false,
  });

  /// Null disables the control: no cursor, no focus, no press.
  final VoidCallback? onTap;

  final VoidCallback? onDoubleTap;

  /// Right-click handlers for surfaces that also open a context menu.
  final GestureTapDownCallback? onSecondaryTapDown;
  final GestureTapUpCallback? onSecondaryTapUp;

  /// Called when the pointer enters or leaves, for surfaces that also react
  /// to hovering (for example a list that follows the pointer).
  final ValueChanged<bool>? onHoverChanged;
  final Widget Function(BuildContext context, PressState state) builder;

  /// How far the surface shrinks while the pointer is down.
  final double pressedScale;

  /// Upward travel as a fraction of the child's height. Zero disables the lift.
  final double hoveredLift;
  final bool excludeGestureSemantics;

  @override
  State<PressFeedback> createState() => _PressFeedbackState();
}

class _PressFeedbackState extends State<PressFeedback> {
  bool _hovered = false;
  bool _pressed = false;
  bool _focused = false;

  bool get _enabled => widget.onTap != null;

  void _setPressed(bool value) {
    if (_pressed != value) setState(() => _pressed = value);
  }

  @override
  Widget build(BuildContext context) {
    final state = PressState(
      hovered: _enabled && _hovered,
      pressed: _enabled && _pressed,
      focused: _enabled && _focused,
      enabled: _enabled,
    );
    return FocusableActionDetector(
      enabled: _enabled,
      mouseCursor: _enabled ? SystemMouseCursors.click : MouseCursor.defer,
      onShowHoverHighlight: (value) {
        if (_hovered == value) return;
        setState(() => _hovered = value);
        widget.onHoverChanged?.call(value);
      },
      onShowFocusHighlight: (value) => setState(() => _focused = value),
      actions: <Type, Action<Intent>>{
        ActivateIntent: CallbackAction<ActivateIntent>(
          onInvoke: (_) {
            widget.onTap?.call();
            return null;
          },
        ),
      },
      child: GestureDetector(
        excludeFromSemantics: widget.excludeGestureSemantics,
        behavior: HitTestBehavior.opaque,
        onTapDown: _enabled ? (_) => _setPressed(true) : null,
        onTapUp: _enabled ? (_) => _setPressed(false) : null,
        onTapCancel: _enabled ? () => _setPressed(false) : null,
        onTap: widget.onTap,
        onDoubleTap: _enabled ? widget.onDoubleTap : null,
        onSecondaryTapDown: widget.onSecondaryTapDown,
        onSecondaryTapUp: widget.onSecondaryTapUp,
        child: AnimatedSlide(
          offset: state.hovered && !CetMotion.reduced(context)
              ? Offset(0, -widget.hoveredLift)
              : Offset.zero,
          duration: CetMotion.of(context, CetMotion.fast),
          curve: CetMotion.standard,
          child: AnimatedScale(
            // 减少动态效果时只保留颜色变化，不做缩放。
            scale: state.pressed && !CetMotion.reduced(context)
                ? widget.pressedScale
                : 1,
            duration: CetMotion.of(context, CetMotion.fast),
            curve: CetMotion.standard,
            child: widget.builder(context, state),
          ),
        ),
      ),
    );
  }
}
