import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:xterm/xterm.dart';

/// A data-only extension. A pack cannot register callbacks, spawn a process,
/// inspect credentials or send input.
class TerminalPack {
  const TerminalPack(
    this.name,
    this.dark,
    this.light,
    this.keywords,
    this.shortcuts,
  );
  final String name;
  final Color dark, light;
  final Map<String, Color> keywords;
  final Map<String, String> shortcuts;
  static const sample = '''{
  "version": 1,
  "name": "深海",
  "dark": "#081627",
  "light": "#F6FAFF",
  "highlight": {"ERROR": "#FB5265", "WARN": "#EDAA30", "READY": "#23B9A2"},
  "snippets": {"工作目录": "pwd", "磁盘用量": "df -h"}
}''';
  static String _text(Object? value, int length) {
    if (value is! String ||
        value.trim().isEmpty ||
        value.length > length ||
        RegExp(
          r'[\x00-\x1f\x7f-\x9f\u200b-\u200f\u202a-\u202e\u2060-\u2069\ufeff]',
        ).hasMatch(value)) {
      throw const FormatException('名称、关键词或片段为空、过长或包含控制字符');
    }
    return value;
  }

  static Color _color(Object? v) {
    if (v is! String || !RegExp(r'^#[0-9a-fA-F]{6}$').hasMatch(v)) {
      throw const FormatException('颜色请使用 #RRGGBB');
    }
    return Color(0xff000000 | int.parse(v.substring(1), radix: 16));
  }

  factory TerminalPack.parse(String source) {
    if (source.length > 65536) throw const FormatException('扩展不能超过 64 KiB');
    final m = jsonDecode(source);
    if (m is! Map ||
        m['version'] != 1 ||
        !const {
          'version',
          'name',
          'dark',
          'light',
          'highlight',
          'snippets',
        }.containsAll(m.keys)) {
      throw const FormatException('仅支持 CET 版本 1 的纯数据扩展');
    }
    final dark = _color(m['dark'] ?? '#131417'),
        light = _color(m['light'] ?? '#FFFFFF');
    if (dark.computeLuminance() > .014 || light.computeLuminance() < .91) {
      throw const FormatException('请加深深色背景或调亮浅色背景，以保持终端文本可读');
    }
    final rules = m['highlight'] ?? {}, snippets = m['snippets'] ?? {};
    if (rules is! Map ||
        snippets is! Map ||
        rules.length > 16 ||
        snippets.length > 32) {
      throw const FormatException('每份扩展最多 16 条高亮规则和 32 个片段');
    }
    return TerminalPack(
      _text(m['name'], 40),
      dark,
      light,
      Map.unmodifiable({
        for (final e in rules.entries) _text(e.key, 48): _color(e.value),
      }),
      Map.unmodifiable({
        for (final e in snippets.entries)
          _text(e.key, 48): _text(e.value, 1024),
      }),
    );
  }
}

final terminalPack = ValueNotifier<TerminalPack?>(null);

class KeywordLayer extends StatefulWidget {
  const KeywordLayer(this.terminal, this.scroll, this.pack, {super.key});
  final Terminal terminal;
  final ScrollController scroll;
  final TerminalPack pack;
  @override
  State<KeywordLayer> createState() => _KeywordState();
}

class _KeywordState extends State<KeywordLayer> {
  Timer? timer;
  void changed() {
    timer ??= Timer(const Duration(milliseconds: 80), () {
      timer = null;
      if (mounted) setState(() {});
    });
  }

  @override
  void initState() {
    super.initState();
    widget.terminal.addListener(changed);
    widget.scroll.addListener(changed);
  }

  @override
  void didUpdateWidget(KeywordLayer old) {
    super.didUpdateWidget(old);
    if (old.terminal != widget.terminal) {
      old.terminal.removeListener(changed);
      widget.terminal.addListener(changed);
    }
    if (old.scroll != widget.scroll) {
      old.scroll.removeListener(changed);
      widget.scroll.addListener(changed);
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    widget.terminal.removeListener(changed);
    widget.scroll.removeListener(changed);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.scroll;
    if (!controller.hasClients ||
        !controller.position.hasContentDimensions ||
        widget.pack.keywords.isEmpty) {
      return const SizedBox.shrink();
    }
    final pos = controller.position, t = widget.terminal;
    final lines = t.buffer.lines;
    if (lines.length==0 || pos.viewportDimension <= 0) {
      return const SizedBox.shrink();
    }
    final height = (pos.viewportDimension + pos.maxScrollExtent) / lines.length;
    final begin = (pos.pixels / height).floor().clamp(0, lines.length - 1);
    final hits = <(int, int, int, Color)>[];
    for (
      int y = begin;
      y < lines.length && y < begin + t.viewHeight + 2 && hits.length < 160;
      y++
    ) {
      final line = lines[y];
      final chars = StringBuffer();
      final cols = <int>[];
      for (int x = 0; x < line.length; x++) {
        final ch = line.getCodePoint(x);
        if (ch == 0 && x > 0 && line.getWidth(x - 1) == 2) continue;
        chars.writeCharCode(ch == 0 ? 32 : ch);
        cols.add(x);
        if (ch > 0xffff) cols.add(x);
      }
      cols.add(line.length);
      final value = chars.toString();
      for (final e in widget.pack.keywords.entries) {
        for (final match in e.key.allMatches(value)) {
          if (hits.length >= 160) break;
          hits.add((y, cols[match.start], cols[match.end], e.value));
        }
      }
    }
    return IgnorePointer(
      child: CustomPaint(
        painter: _Marks(hits, height, pos.pixels, t.viewWidth),
      ),
    );
  }
}

class _Marks extends CustomPainter {
  _Marks(this.hits, this.height, this.offset, this.columns);
  final List<(int, int, int, Color)> hits;
  final int columns;
  final double height, offset;
  @override
  void paint(Canvas canvas, Size size) {
    if (columns < 1 || size.width <= 16) return;
    final w = (size.width - 16) / columns;
    canvas.clipRect(Offset.zero & size);
    for (final h in hits) {
      final r = Rect.fromLTWH(
        10 + h.$2 * w,
        6 + h.$1 * height - offset,
        (h.$3 - h.$2) * w,
        height,
      );
      canvas.drawRect(r, Paint()..color = h.$4.withValues(alpha: .16));
      canvas.drawLine(
        r.bottomLeft,
        r.bottomRight,
        Paint()
          ..color = h.$4
          ..strokeWidth = 1.5,
      );
    }
  }

  @override
  bool shouldRepaint(_Marks old) => true;
}
