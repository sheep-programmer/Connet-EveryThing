import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';
import 'package:cet_app/features/terminal/terminal_media.dart';

void main() {
  test('跨包图像和标题不会吃掉相邻终端文本', () {
    final parser = MediaParser();
    final output = StringBuffer();
    final pictures = <TerminalPicture>[];
    void send(String data) => parser.feed(data, output.write, pictures.add);
    send('start\x1b');
    send('[32mOK\x1b]7;file://host/home/user%20a\x07');
    send('\x1b_Ga=T,f=24,s=1,v=1,m=1;/w');
    send('\x1b\\\x1b_Gm=0;AA\x1b\\end');
    expect(parser.cwd, '/home/user a');
    expect(output.toString(), 'start\x1b[32mOKend');
    expect(pictures.single.data, [255, 0, 0, 255]);
    send('\x1b]1337;File=inline=1:${base64Encode([1, 2, 3])}\x07');
    expect(pictures.last.data, [1, 2, 3]);
    send('\x1bPq#1;2;0;100;0!3~\x1b\\');
    expect(pictures.last.width, 3);
    expect(pictures.last.height, 6);
    expect(pictures.last.data.take(4), [0, 255, 0, 255]);
    send('\x1bPq!60000~\x1b\\\x1b_Gt=f,f=100;L2V0Yw==\x1b\\');
    expect(pictures, hasLength(3));
    send('\x1b]52;c;ZGF0YQ==\x07');
    expect(output.toString(), isNot(contains('ZGF0YQ')));
  });
  test('归档快捷操作引用绝对路径且不自动回车', () {
    expect(archiveCommand('logs.tgz', 1, null), isNull);
    expect(
      archiveCommand('logs.tgz', 1, '/tmp/case a'),
      "tar -xf '/tmp/case a/logs.tgz'",
    );
    expect(archiveCommand('/opt/Data.zip', 2, null), "unzip '/opt/Data.zip'");
    expect(archiveCommand('x.zip', 1, '/tmp/\rnext'), isNull);
    expect(archiveCommand('x.zip', 1, "/tmp/'"), isNull);
  });
  testWidgets('SIXEL 在真实终端视口占位、解码和清理', (tester) async {
    final t = Terminal();
    final media = TerminalMedia();
    final scroll = ScrollController();
    addTearDown(media.dispose);
    addTearDown(scroll.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [
              Positioned.fill(child: TerminalView(t, scrollController: scroll)),
              Positioned.fill(child: MediaLayer(media, t, scroll)),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    media.feed(t, 'BEFORE\r\n\x1bPq#1;2;0;80;90!100~\x1b\\AFTER');
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 120)),
    );
    await tester.pump();
    await tester.pump();
    expect(find.byType(RawImage), findsOneWidget);
    expect(visibleScreen(t, scroll), contains('AFTER'));
    media.clear();
    await tester.pumpWidget(const SizedBox());
  });
}
