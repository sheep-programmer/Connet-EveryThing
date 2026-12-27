import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:xterm/xterm.dart';

import '../../../design/tokens.dart';
import '../terminal_session.dart';
import '../terminal_shortcuts.dart';
import 'panels.dart';
import 'profiles.dart';

class Cast {
  Cast(this.session, this.book);
  final TerminalSession session;
  final Book book;
  final clock = Stopwatch();
  late final File file;
  late final IOSink _sink;
  String? error;
  int _size = 0;
  Future<void>? saved;
  void start() {
    if (session.recording || !session.isRunning) throw StateError('需要正在运行的终端');
    file = File(
      p.join(
        book.dir.path,
        'casts',
        '${DateTime.now().millisecondsSinceEpoch}-${newId()}.cast',
      ),
    );
    Book.storePrivate(
      file,
      '${jsonEncode({'version': 2, 'width': session.cols, 'height': session.rows, 'timestamp': DateTime.now().millisecondsSinceEpoch ~/ 1000, 'title': session.nodeName})}\n',
    );
    _sink = file.openWrite(mode: FileMode.append);
    _sink.done.catchError((Object e) {
      error = '无法写入录制文件';
      session.stopRecording();
    });
    clock.start();
    session.startRecording(
      (text) {
        final line = jsonEncode([
          clock.elapsedMicroseconds / 1000000,
          'o',
          text,
        ]);
        _size += utf8.encode(line).length;
        if (_size > 16 * 1024 * 1024) {
          error = '已到单次录制 16 MB 上限';
          session.stopRecording();
          return;
        }
        _sink.writeln(line);
      },
      () {
        clock.stop();
        saved = _sink.close().then<void>((_) {}).catchError((Object e) {
          error = '保存录制失败';
        });
      },
    );
  }

  static List<File> list(Book book) {
    final dir = Directory(p.join(book.dir.path, 'casts'));
    if (!dir.existsSync()) return [];
    return dir
        .listSync(followLinks: false)
        .whereType<File>()
        .where((f) => f.path.endsWith('.cast'))
        .toList()
      ..sort((a, b) => b.path.compareTo(a.path));
  }

  static Future<List<(int, String)>> load(File file) async {
    if (await file.length() > 17 * 1024 * 1024) throw StateError('录制文件超出大小限制');
    final lines = await file.readAsLines();
    if (lines.isEmpty || jsonDecode(lines.first)['version'] != 2) {
      throw const FormatException('无法读取录制');
    }
    final events = <(int, String)>[];
    for (final line in lines.skip(1)) {
      final event = jsonDecode(line) as List;
      if (event[1] == 'o') {
        events.add((((event[0] as num) * 1000).round(), event[2] as String));
      }
    }
    return events;
  }
}

class Replay extends StatefulWidget {
  const Replay(this.events, {super.key});
  final List<(int, String)> events;
  @override
  State<Replay> createState() => _ReplayState();
}

class _ReplayState extends State<Replay> {
  late final Timer timer;
  Terminal screen = Terminal();
  final clock = Stopwatch();
  int cursor = 0;
  double time = 0, speed = 1;
  bool playing = true;
  double get end =>
      widget.events.isEmpty ? 1 : (widget.events.last.$1 + 300).toDouble();
  @override
  void initState() {
    super.initState();
    clock.start();
    timer = Timer.periodic(const Duration(milliseconds: 60), (_) {
      final delta = clock.elapsedMilliseconds;
      clock.reset();
      if (playing) seek(time + delta * speed);
    });
  }

  void seek(double target) {
    if (target < time) {
      final previous = screen;
      screen = Terminal()..resize(previous.viewWidth, previous.viewHeight);
      cursor = 0;
    }
    time = target.clamp(0, end);
    var batch = StringBuffer();
    while (cursor < widget.events.length && widget.events[cursor].$1 <= time) {
      batch.write(widget.events[cursor++].$2);
    }
    if (batch.isNotEmpty) screen.write(batch.toString());
    if (time == end) playing = false;
    setState(() {});
  }

  @override
  void dispose() {
    timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => DeskDialog(
    icon: Icons.movie_outlined,
    title: '终端回放',
    subtitle: '只读回放 · 本地录制',
    child: Column(
      children: [
        Expanded(
          child: TerminalView(
            screen,
            key: ObjectKey(screen),
            readOnly: true,
            theme: terminalThemeFor(
              context.cet,
              dark: Theme.of(context).brightness == Brightness.dark,
            ),
            textStyle: terminalStyle(),
            padding: const EdgeInsets.all(12),
          ),
        ),
        Row(
          children: [
            IconButton(
              tooltip: playing ? '暂停' : '播放',
              onPressed: () {
                if (time >= end) seek(0);
                setState(() => playing = !playing);
              },
              icon: Icon(playing ? Icons.pause : Icons.play_arrow),
            ),
            Expanded(
              child: Slider(max: end, value: time, onChanged: seek),
            ),
            Text('${time ~/ 1000} / ${end ~/ 1000} 秒'),
            TextButton(
              onPressed: () =>
                  setState(() => speed = speed == 4 ? 0.5 : speed * 2),
              child: Text('$speed×'),
            ),
          ],
        ),
      ],
    ),
  );
}
