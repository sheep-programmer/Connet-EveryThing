import 'dart:async';

import 'package:flutter/material.dart';
import 'package:xterm/xterm.dart';

import '../../app/app_state.dart';
import '../../app/settings_store.dart';
import '../../design/motion.dart';
import '../../design/tokens.dart';
import '../../design/theme.dart' show monoStyle;

/// The grid and the cursor have separate paint lifetimes. Blinking never
/// invalidates the terminal text, IME, selection handles or surrounding UI.
class TerminalSurface extends StatefulWidget {
  const TerminalSurface({
    super.key,
    required this.viewKey,
    required this.view,
    required this.active,
    required this.running,
  });
  final GlobalKey<TerminalViewState> viewKey;
  final TerminalView view;
  final bool active;
  final bool running;

  @override
  State<TerminalSurface> createState() => _TerminalSurfaceState();
}

class _TerminalSurfaceState extends State<TerminalSurface>
    with WidgetsBindingObserver {
  final _pulse = _CaretPulse();
  bool _foreground = true;
  bool _enabled = false;
  bool _blink = false;
  late AppSettings _settings;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _listen(widget.view, true);
  }

  void _listen(TerminalView v, bool subscribe) {
    if (subscribe) {
      v.terminal.addListener(_activity);
      v.focusNode!.addListener(_focus);
      v.controller!.addListener(_focus);
      v.scrollController!.addListener(_pulse.refresh);
    } else {
      v.terminal.removeListener(_activity);
      v.focusNode!.removeListener(_focus);
      v.controller!.removeListener(_focus);
      v.scrollController!.removeListener(_pulse.refresh);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _settings = context.settings;
    _enabled = TickerMode.valuesOf(context).enabled;
    _blink = !CetMotion.reduced(context);
    _focus();
  }

  @override
  void didUpdateWidget(TerminalSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget.view, next = widget.view;
    if (old.terminal != next.terminal ||
        old.controller != next.controller ||
        old.scrollController != next.scrollController ||
        old.focusNode != next.focusNode) {
      _listen(old, false);
      _listen(next, true);
    }
    _focus();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _focus();
  }

  void _activity() {
    _focus();
    _pulse.hold();
  }

  void _focus() {
    final view = widget.view;
    final focused =
        widget.running &&
        widget.active &&
        _enabled &&
        _foreground &&
        view.focusNode!.hasFocus;
    _pulse.update(
      focused,
      focused &&
          _blink &&
          _settings.cursorBlink &&
          view.terminal.cursorVisibleMode &&
          view.controller!.selection == null,
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _listen(widget.view, false);
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _settings,
      child: RepaintBoundary(child: widget.view),
      builder: (context, child) {
        _focus();
        final scale = MediaQuery.devicePixelRatioOf(context);
        Widget paint(bool line) => Positioned.fill(
          child: IgnorePointer(
            child: RepaintBoundary(
              child: CustomPaint(
                key: ValueKey(line ? 'terminal-line' : 'terminal-caret'),
                painter: _CaretPainter(
                  viewKey: widget.viewKey,
                  pulse: _pulse,
                  line: line,
                  shape: _settings.cursorShape,
                  stroke: _settings.cursorWidth,
                  color: context.cet.brand,
                  scale: scale,
                ),
              ),
            ),
          ),
        );
        return Stack(
          fit: StackFit.expand,
          children: [
            if (widget.running && _settings.cursorLine) paint(true),
            child!,
            if (widget.running) paint(false),
          ],
        );
      },
    );
  }
}

class _CaretPulse extends ChangeNotifier {
  Timer? _timer;
  bool focused = false;
  bool visible = true;
  bool _hold = false;
  final grid = ValueNotifier<int>(0);

  void update(bool focus, bool blink) {
    if (blink != (_timer != null) || focus != focused) {
      focused = focus;
      _timer?.cancel();
      _timer = null;
      _hold = false;
      visible = true;
      if (blink) {
        _timer = Timer.periodic(const Duration(milliseconds: 580), (_) {
          if (_hold) {
            _hold = false;
            return;
          }
          visible = !visible;
          notifyListeners();
        });
      }
    }
    refresh();
  }

  void hold() {
    _hold = true;
    visible = true;
  }

  void refresh() {
    grid.value++;
    notifyListeners();
  }

  @override
  void dispose() {
    _timer?.cancel();
    grid.dispose();
    super.dispose();
  }
}

class _CaretPainter extends CustomPainter {
  _CaretPainter({
    required this.viewKey,
    required this.pulse,
    required this.line,
    required this.shape,
    required this.stroke,
    required this.color,
    required this.scale,
  }) : super(repaint: line ? pulse.grid : pulse);
  final GlobalKey<TerminalViewState> viewKey;
  final _CaretPulse pulse;
  final bool line;
  final CursorShape shape;
  final int stroke;
  final Color color;
  final double scale;

  @override
  void paint(Canvas canvas, Size size) {
    final state = viewKey.currentState;
    if (state == null || !state.mounted || !state.renderTerminal.hasSize) {
      return;
    }
    final view = state.widget, terminal = view.terminal;
    if (!terminal.cursorVisibleMode || view.controller!.selection != null) {
      return;
    }
    final buffer = terminal.buffer;
    final y = buffer.absoluteCursorY, x = buffer.cursorX;
    if (y < 0 || y >= buffer.lines.length || x < 0) return;
    final row = buffer.lines[y];
    if (x >= row.length) return;
    final pad = view.padding ?? EdgeInsets.zero;
    final cell = state.cursorRect.shift(pad.topLeft);
    final bounds = pad.deflateRect(Offset.zero & size);
    if (!cell.overlaps(bounds)) return;
    double snap(double v) => (v * scale).round() / scale;
    final double top = snap(cell.top), bottom = snap(cell.bottom);
    final double left = snap(cell.left);
    final width = row.getWidth(x) == 2 ? 2 : 1;
    final rect = Rect.fromLTRB(
      left,
      top,
      snap(cell.left + width * cell.width),
      bottom,
    );
    final ink = Paint()..color = color;
    canvas.save();
    canvas.clipRect(
      line ? Rect.fromLTRB(0, bounds.top, bounds.right, bounds.bottom) : bounds,
    );
    if (line) {
      // Draw behind the glyphs. Opaque ANSI cell backgrounds stay intact.
      if (pulse.focused && !terminal.isUsingAltBuffer) {
        canvas.drawRect(
          Rect.fromLTRB(bounds.left, top, bounds.right, bottom),
          ink..color = color.withValues(alpha: .063),
        );
        canvas.drawRect(
          Rect.fromLTRB(1, top, 3, bottom),
          ink..color = color.withValues(alpha: .64),
        );
      }
    } else if (!pulse.focused) {
      canvas.drawRect(
        rect.deflate(.6),
        ink
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1
          ..color = color.withValues(alpha: .72),
      );
    } else if (pulse.visible) {
      final thickness = snap(stroke.toDouble());
      switch (shape) {
        case CursorShape.bar:
          canvas.drawRRect(
            RRect.fromRectAndRadius(
              Rect.fromLTRB(left, top, left + thickness, bottom),
              const Radius.circular(.7),
            ),
            ink,
          );
        case CursorShape.underline:
          canvas.drawRect(
            Rect.fromLTRB(left, bottom - thickness, rect.right, bottom),
            ink,
          );
        case CursorShape.block:
          final occupied =
              row.getCodePoint(x) > 32 || (x > 0 && row.getWidth(x - 1) == 2);
          if (occupied) {
            canvas.drawRect(rect, ink..color = color.withValues(alpha: .23));
            canvas.drawRect(
              rect.deflate(.65),
              ink
                ..style = PaintingStyle.stroke
                ..strokeWidth = 1.3
                ..color = color,
            );
          } else {
            canvas.drawRect(rect, ink);
          }
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CaretPainter old) =>
      old.viewKey != viewKey ||
      old.shape != shape ||
      old.stroke != stroke ||
      old.color != color ||
      old.scale != scale ||
      old.line != line ||
      old.pulse != pulse;
}

class CursorControls extends StatelessWidget {
  const CursorControls({super.key, required this.settings});
  final AppSettings settings;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: settings,
    builder: (context, _) {
      final c = context.cet;
      final reduced = CetMotion.reduced(context);
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            margin: const EdgeInsets.only(bottom: 12),
            padding: const EdgeInsets.symmetric(vertical: 15),
            decoration: BoxDecoration(
              color: c.surfaceSunken,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 4),
              color: settings.cursorLine
                  ? c.brand.withValues(alpha: .075)
                  : null,
              child: Row(
                children: [
                  Text(
                    '~/cet  ❯  ',
                    style: monoStyle(context, size: 14, color: c.good),
                  ),
                  Flexible(
                    child: Text(
                      'status',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: monoStyle(context, size: 14),
                    ),
                  ),
                  const SizedBox(width: 3),
                  SizedBox(
                    width: 10,
                    height: 19,
                    child: Align(
                      alignment: Alignment.bottomLeft,
                      child: Container(
                        color: c.brand,
                        width: settings.cursorShape == CursorShape.bar
                            ? settings.cursorWidth.toDouble()
                            : 9,
                        height: settings.cursorShape == CursorShape.underline
                            ? settings.cursorWidth.toDouble()
                            : 19,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final choice in const [
                (CursorShape.bar, '竖线'),
                (CursorShape.block, '方块'),
                (CursorShape.underline, '下划线'),
              ])
                ChoiceChip(
                  label: Text(choice.$2),
                  avatar: Center(
                    child: Container(
                      width: choice.$1 == CursorShape.bar ? 2 : 10,
                      height: choice.$1 == CursorShape.underline ? 2 : 14,
                      color: c.brand,
                    ),
                  ),
                  selected: settings.cursorShape == choice.$1,
                  onSelected: (_) => settings.setCursorShape(choice.$1),
                ),
            ],
          ),
          if (settings.cursorShape != CursorShape.block)
            Row(
              children: [
                Text('粗细', style: context.text.bodyMedium),
                Expanded(
                  child: Slider(
                    min: 1,
                    max: 4,
                    divisions: 3,
                    value: settings.cursorWidth.toDouble(),
                    onChanged: (v) => settings.setCursorWidth(v.round()),
                  ),
                ),
                Text('${settings.cursorWidth} px', style: monoStyle(context)),
              ],
            ),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: Text('光标闪烁', style: context.text.bodyMedium),
            subtitle: reduced
                ? Text('已随减少动态效果暂停', style: context.text.bodySmall)
                : null,
            value: settings.cursorBlink && !reduced,
            onChanged: reduced ? null : settings.setCursorBlink,
          ),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: Text('高亮当前行', style: context.text.bodyMedium),
            value: settings.cursorLine,
            onChanged: settings.setCursorLine,
          ),
        ],
      );
    },
  );
}

Future<void> showCursorOptions(BuildContext context) {
  final settings = context.settings;
  return showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text('终端光标', style: context.text.headlineMedium),
      content: SizedBox(
        width: 328,
        child: SingleChildScrollView(child: CursorControls(settings: settings)),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('完成'),
        ),
      ],
    ),
  );
}
