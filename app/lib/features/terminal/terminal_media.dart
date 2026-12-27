import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:xterm/xterm.dart';

const _limit = 3 * 1024 * 1024;
const _maxPixels = 2048 * 1024;

typedef TerminalPicture = ({Uint8List data, int width, int height});
void _dimensions(int w, int h) {
  if (w < 1 || h < 1 || w > 4096 || h > 4096 || w * h > _maxPixels) {
    throw const FormatException('图片过大');
  }
}

TerminalPicture _sixel(String payload) {
  final colors = List<int>.filled(256, 0xffffffff);
  colors[0] = 0xff000000;
  final pixels = Uint32List(_maxPixels);
  int x = 0, y = 0, color = 1, width = 0, height = 0, i = 0, work = 0;
  int readNumber() {
    var v = 0;
    while (i < payload.length) {
      final n = payload.codeUnitAt(i) - 48;
      if (n < 0 || n > 9) break;
      ++i;
      v = v * 10 + n;
      if (v > 65536) throw const FormatException();
    }
    return v;
  }

  List<int> parameters() {
    final args = [readNumber()];
    while (i < payload.length && payload[i] == ';') {
      i++;
      if (args.length == 6) throw const FormatException();
      args.add(readNumber());
    }
    return args;
  }

  while (i < payload.length) {
    var c = payload.codeUnitAt(i++);
    if (c == 35) {
      final values = parameters();
      color = values.first.clamp(0, 255);
      if (values.length == 5 && values[1] == 2) {
        int channel(int j) => (values[j].clamp(0, 100) * 255 / 100).round();
        colors[color] =
            0xff000000 | (channel(4) << 16) | (channel(3) << 8) | channel(2);
      }
      continue;
    }
    if (c == 34) {
      final size = parameters();
      if (size.length == 4) {
        width = math.max(width, size[2]);
        height = math.max(height, size[3]);
      }
      continue;
    }
    if (c == 36) {
      x = 0;
      continue;
    }
    if (c == 45) {
      x = 0;
      y += 6;
      continue;
    }
    var count = 1;
    if (c == 33) {
      count = readNumber();
      if (i >= payload.length) throw const FormatException();
      c = payload.codeUnitAt(i++);
    }
    if (c < 63 || c > 126) continue;
    work += count;
    if (work > 4000000 || x + count > 2048 || y + 6 > 1024) {
      throw const FormatException('SIXEL 尺寸超过限制');
    }
    for (int bit = 0; bit < 6; bit++) {
      if (((c - 63) & (1 << bit)) == 0) continue;
      final start = (y + bit) * 2048 + x;
      pixels.fillRange(start, start + count, colors[color]);
      height = math.max(height, y + bit + 1);
    }
    x += count;
    width = math.max(width, x);
  }
  _dimensions(width, height);
  if (width > 2048 || height > 1024) throw const FormatException();
  final output = Uint32List(width * height);
  for (int j = 0; j < height; j++) {
    output.setRange(j * width, (j + 1) * width, pixels, j * 2048);
  }
  return (data: output.buffer.asUint8List(), width: width, height: height);
}

/// Streaming filter. Only inline payloads are accepted. File paths, shared
/// memory references, clipboard writes and terminal-triggered downloads are not
/// passed to the operating system.
class MediaParser {
  String _kind = '';
  final _body = StringBuffer(), _kitty = StringBuffer();
  bool _esc = false, _discard = false;
  Map<String, String>? _first;
  String? cwd;
  static const _escape = '\x1b';
  void reset() {
    cwd = null;
    _kind = '';
    _body.clear();
    _kitty.clear();
    _first = null;
    _esc = false;
    _discard = false;
  }

  void feed(
    String input,
    void Function(String) emit,
    void Function(TerminalPicture) draw,
  ) {
    if (_kind.isEmpty && !_esc && !input.contains(_escape)) {
      emit(input);
      return;
    }
    final plain = StringBuffer();
    void flush() {
      if (plain.isNotEmpty) {
        emit(plain.toString());
        plain.clear();
      }
    }

    for (int i = 0; i < input.length; i++) {
      final c = input[i];
      if (_kind.isEmpty) {
        if (_esc) {
          _esc = false;
          if (c == ']' || c == 'P' || c == '_') {
            _kind = c;
            continue;
          }
          plain.write(_escape);
        }
        if (c == _escape) {
          _esc = true;
        } else {
          plain.write(c);
        }
        continue;
      }
      if ((_esc && c == '\\') || (_kind == ']' && c == '\x07')) {
        final kind = _kind;
        _kind = '';
        _esc = false;
        final data = _body.toString();
        _body.clear();
        if (_discard) {
          _discard = false;
          _first = null;
          _kitty.clear();
          plain.write('[图片超出上限]');
          continue;
        }
        flush();
        try {
          if (kind == ']' && data.startsWith('7;')) {
            final uri = Uri.tryParse(data.substring(2));
            cwd =
                uri != null && uri.scheme == 'file' && uri.path.startsWith('/')
                ? Uri.decodeComponent(uri.path)
                : null;
          } else if (kind == ']' && data.startsWith('1337;File=')) {
            final sep = data.indexOf(':');
            if (sep > 0 && data.substring(5, sep).contains('inline=1')) {
              draw((
                data: base64Decode(data.substring(sep + 1)),
                width: 0,
                height: 0,
              ));
            }
          } else if (kind == '_' && data.startsWith('G')) {
            final sep = data.indexOf(';');
            if (sep < 0) continue;
            final fields = <String, String>{};
            for (final pair in data.substring(1, sep).split(',')) {
              final k = pair.indexOf('=');
              if (k > 0) fields[pair.substring(0, k)] = pair.substring(k + 1);
            }
            final config = _first ??= fields;
            if ((config['t'] ?? 'd') != 'd' ||
                !['T', 't'].contains(config['a'] ?? 't')) {
              throw const FormatException();
            }
            _kitty.write(data.substring(sep + 1));
            if (_kitty.length > _limit) throw const FormatException();
            if (fields['m'] == '1') continue;
            final bytes = base64Decode(_kitty.toString());
            _kitty.clear();
            _first = null;
            if (config['o'] != null) throw const FormatException();
            final format = config['f'] ?? '32';
            if (format == '100') {
              draw((data: bytes, width: 0, height: 0));
            } else {
              final w = int.parse(config['s']!), h = int.parse(config['v']!);
              _dimensions(w, h);
              final channels = format == '32'
                  ? 4
                  : format == '24'
                  ? 3
                  : 0;
              if (channels == 0 || bytes.length != w * h * channels) {
                throw const FormatException();
              }
              final rgba = channels == 4 ? bytes : Uint8List(w * h * 4);
              if (channels == 3) {
                for (int j = 0; j < w * h; j++) {
                  rgba.setRange(j * 4, j * 4 + 3, bytes, j * 3);
                  rgba[j * 4 + 3] = 255;
                }
              }
              draw((data: rgba, width: w, height: h));
            }
          } else if (kind == 'P' && RegExp(r'^[0-9;]*q').hasMatch(data)) {
            draw(_sixel(data.substring(data.indexOf('q') + 1)));
          } else if (kind == ']' && !data.startsWith('52;')) {
            emit('\x1b]$data\x07');
          }
        } catch (_) {
          _kitty.clear();
          _first = null;
          emit('[图片格式不支持]');
        }
      } else {
        if (_esc && !_discard) _body.write(_escape);
        _esc = c == _escape;
        if (!_esc && !_discard) _body.write(c);
        if (_body.length > _limit) {
          _discard = true;
          _body.clear();
        }
      }
    }
    flush();
  }
}

class _Frame {
  _Frame(this.anchor, this.rows, this.buffer);
  final CellAnchor anchor;
  final int rows;
  final Buffer buffer;
  ui.Image? image;
  bool dead = false;
  void dispose() {
    dead = true;
    anchor.dispose();
    image?.dispose();
    image = null;
  }
}

class TerminalMedia extends ChangeNotifier {
  final parser = MediaParser();
  final _frames = <_Frame>[];
  int _pending = 0;
  void feed(Terminal terminal, String text) {
    parser.feed(text, terminal.write, (pic) {
      if (_pending >= 3) {
        terminal.write('[图片队列已满]');
        return;
      }
      final rows = math.max(1, math.min(9, terminal.viewHeight - 1));
      terminal.write('\r');
      final frame = _Frame(
        terminal.buffer.createAnchorFromCursor(),
        rows,
        terminal.buffer,
      );
      _frames.add(frame);
      while (_frames.length > 5) {
        _frames.removeAt(0).dispose();
      }
      terminal.write('\r\n' * rows);
      unawaited(_load(frame, pic));
    });
    if (_frames.isNotEmpty) notifyListeners();
  }

  Future<void> _load(_Frame frame, TerminalPicture pic) async {
    _pending++;
    ui.ImmutableBuffer? bytes;
    ui.ImageDescriptor? desc;
    ui.Codec? codec;
    try {
      bytes = await ui.ImmutableBuffer.fromUint8List(pic.data);
      desc = pic.width == 0
          ? await ui.ImageDescriptor.encoded(bytes)
          : ui.ImageDescriptor.raw(
              bytes,
              width: pic.width,
              height: pic.height,
              pixelFormat: ui.PixelFormat.rgba8888,
            );
      _dimensions(desc.width, desc.height);
      codec = await desc.instantiateCodec();
      final img = (await codec.getNextFrame()).image;
      if (frame.dead) {
        img.dispose();
        return;
      }
      frame.image = img;
      notifyListeners();
    } catch (_) {
      if (!frame.dead) {
        frame.dispose();
        notifyListeners();
      }
    } finally {
      codec?.dispose();
      desc?.dispose();
      bytes?.dispose();
      _pending--;
    }
  }

  void clear() {
    for (final f in _frames) {
      f.dispose();
    }
    _frames.clear();
    parser.reset();
  }

  @override
  void dispose() {
    clear();
    super.dispose();
  }
}

class MediaLayer extends StatelessWidget {
  const MediaLayer(this.media, this.terminal, this.scroll, {super.key});
  final TerminalMedia media;
  final Terminal terminal;
  final ScrollController scroll;
  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: ListenableBuilder(
      listenable: Listenable.merge([media, scroll]),
      builder: (context, _) {
        if (!scroll.hasClients ||
            !scroll.position.hasContentDimensions ||
            media._frames.isEmpty) {
          return const SizedBox.shrink();
        }
        final pos = scroll.position;
        final line =
            (pos.viewportDimension + pos.maxScrollExtent) /
            terminal.buffer.lines.length;
        return Stack(
          children: [
            for (final f in media._frames)
              if (f.image != null &&
                  f.anchor.attached &&
                  f.buffer == terminal.buffer &&
                  f.anchor.y + f.rows <= terminal.buffer.lines.length &&
                  List.generate(
                    f.rows,
                    (i) => terminal.buffer.lines[f.anchor.y + i],
                  ).every((l) => l.getText().trim().isEmpty))
                Positioned(
                  left: 10,
                  right: 6,
                  top: 6 + f.anchor.y * line - pos.pixels,
                  height: f.rows * line,
                  child: RawImage(
                    image: f.image,
                    fit: BoxFit.contain,
                    alignment: Alignment.centerLeft,
                  ),
                ),
          ],
        );
      },
    ),
  );
}

String visibleScreen(Terminal t, ScrollController scroll) {
  final lines = t.buffer.lines;
  final end = (lines.length - t.viewHeight).clamp(0, lines.length);
  int start = end;
  if (scroll.hasClients &&
      scroll.position.hasContentDimensions &&
      scroll.position.maxScrollExtent > 0) {
    final pos = scroll.position;
    start =
        (pos.pixels *
                lines.length /
                (pos.maxScrollExtent + pos.viewportDimension))
            .floor()
            .clamp(0, end);
  }
  return [
    for (int i = start; i < math.min(lines.length, start + t.viewHeight); i++)
      lines[i].getText().trimRight(),
  ].join('\n').trimRight();
}

String? archiveCommand(String text, int column, String? cwd) {
  if (column < 0 || column >= text.length) return null;
  final found = RegExp(
    r'''[^\s\x00-\x1f\x7f"'`<>|&;]+?\.(?:tar\.gz|tar\.bz2|tar\.xz|tar|tgz|tbz2|zip)(?=\s|$)''',
    caseSensitive: false,
  );
  for (final hit in found.allMatches(text)) {
    if (column < hit.start || column >= hit.end) continue;
    final raw = hit.group(0)!;
    if (!raw.startsWith('/') && cwd == null) return null;
    final full = raw.startsWith('/') ? raw : '$cwd/$raw';
    if (!full.startsWith('/') ||
        full.contains("'") ||
        full.contains(RegExp(r'[\x00-\x1f\x7f]'))) {
      return null;
    }
    final quoted = "'$full'";
    return full.toLowerCase().endsWith('.zip')
        ? 'unzip $quoted'
        : 'tar -xf $quoted';
  }
  return null;
}
