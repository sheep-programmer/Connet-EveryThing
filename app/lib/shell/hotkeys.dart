import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// 标记一块区域会自己吃键盘（终端）。焦点在它里面时，外壳的单键快捷键
/// （`1`–`6`、`/`、`?`、`[`、`]`）必须让路，否则在终端里敲一个 `1`
/// 就会跳走页面。输入框用 [EditableText] 判断，终端不是输入框，所以要显式标记。
class KeyCaptureScope extends StatelessWidget {
  const KeyCaptureScope({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => child;
}

/// 全局单键快捷键（`1`–`6` 跳转、`/` 搜索、`?` 帮助、`[` `]` 历史）。
///
/// 用硬件键盘监听器而不是 Shortcuts：在文本框里输入时直接放行，
/// 不会把用户正在敲的 `1` 或 `/` 吞掉。
class GlobalHotkeys extends StatefulWidget {
  const GlobalHotkeys({super.key, required this.onKey, required this.child});

  /// 返回 true 表示已处理
  final bool Function(String character) onKey;
  final Widget child;

  @override
  State<GlobalHotkeys> createState() => _GlobalHotkeysState();
}

class _GlobalHotkeysState extends State<GlobalHotkeys> {
  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_handle);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handle);
    super.dispose();
  }

  bool _typingInTextField() {
    final focus = FocusManager.instance.primaryFocus;
    final ctx = focus?.context;
    if (ctx == null) return false;
    if (ctx.widget is EditableText) return true;
    return ctx.findAncestorWidgetOfExactType<EditableText>() != null ||
        ctx.findAncestorWidgetOfExactType<KeyCaptureScope>() != null;
  }

  bool _handle(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    final hw = HardwareKeyboard.instance;
    if (hw.isControlPressed || hw.isMetaPressed || hw.isAltPressed) {
      return false;
    }
    if (_typingInTextField()) return false;
    final ch = event.character;
    if (ch == null || ch.isEmpty) return false;
    // 弹窗在最上层时不响应，避免在对话框里误跳转
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return false;
    return widget.onKey(ch);
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
