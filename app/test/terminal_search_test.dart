import 'package:cet_app/features/terminal/terminal_search.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

void main() {
  test('emoji 后的搜索结果使用正确单元格，中文宽字符也保持对齐', () {
    final terminal = Terminal()..write('A😀中B');
    final line = terminal.buffer.lines[0];
    final hits = findTerminalMatches([line.getText()], '中B');
    expect(hits.single.column, 3);
    final start = terminalSearchCellOffset(line, hits.single.column);
    final end = terminalSearchCellOffset(line, hits.single.end);
    expect(line.getText(start, end), '中B');
    final emoji = findTerminalMatches([line.getText()], '😀').single;
    expect(
      line.getText(
        terminalSearchCellOffset(line, emoji.column),
        terminalSearchCellOffset(line, emoji.end),
      ),
      '😀',
    );
  });

  group('findTerminalMatches', () {
    test('不区分大小写，并给出行号和行内列号', () {
      final hits = findTerminalMatches([
        'Building target',
        'ok',
        'BUILD finished',
        'rebuild later',
      ], 'build');
      expect(
        [for (final h in hits) (h.line, h.column, h.length)],
        [(0, 0, 5), (2, 0, 5), (3, 2, 5)],
      );
    });

    test('一行里有几处就算几处，且互不重叠', () {
      final hits = findTerminalMatches(['aaaa', 'aa'], 'aa');
      expect(
        [for (final h in hits) (h.line, h.column)],
        [(0, 0), (0, 2), (1, 0)],
      );
    });

    test('不会把两行拼起来当成一处', () {
      expect(findTerminalMatches(['ab', 'cd'], 'bc'), isEmpty);
    });

    test('空查询没有命中', () {
      expect(findTerminalMatches(['anything', 'at all'], ''), isEmpty);
      expect(findTerminalMatches(['anything'], '   '), isEmpty);
    });

    test('命中太多时按上限截断', () {
      final hits = findTerminalMatches(
        [for (var i = 0; i < 20; i++) 'hit'],
        'hit',
        limit: 5,
      );
      expect(hits, hasLength(5));
      expect(hits.last.line, 4, reason: '截断保留靠前的命中');
    });

    test('查询里的正则符号按字面匹配', () {
      final hits = findTerminalMatches(['a.b', 'axb', 'a+b'], 'a.b');
      expect([for (final h in hits) h.line], [0]);
    });
  });

  group('TerminalSearch', () {
    final lines = List.generate(12, (i) => 'line $i ${i.isEven ? 'err' : ''}');

    test('搜索后停在最靠近底部的一处', () {
      final s = TerminalSearch();
      s.search(lines, 'err');
      expect(s.hits, hasLength(6));
      expect(s.current, 5, reason: '从底部往上找，先看到最新的输出');
      expect(s.hit!.line, 10);
      expect(s.isActive, isTrue);
    });

    test('下一处/上一处循环切换', () {
      final s = TerminalSearch();
      s.search(lines, 'err');
      expect(s.hit!.line, 10);
      s.next();
      expect(s.hit!.line, 0, reason: '越过底部回到顶部');
      s.previous();
      expect(s.hit!.line, 10);
      s.previous();
      expect(s.hit!.line, 8);
    });

    test('用同样的查询再搜一次不重复扫描', () {
      final s = TerminalSearch();
      s.search(lines, 'err');
      s.previous();
      s.search(lines, 'err');
      expect(s.current, 5, reason: '重新搜索回到最近的一处');
      expect(s.hits, hasLength(6));
    });

    test('没有命中时状态说得清楚', () {
      final s = TerminalSearch();
      s.search(lines, 'not-there');
      expect(s.hits, isEmpty);
      expect(s.hit, isNull);
      expect(s.summary, '无匹配');
      expect(s.isActive, isTrue, reason: '搜索框还开着，只是没有结果');
    });

    test('命中时给出 第几处/共几处', () {
      final s = TerminalSearch();
      s.search(lines, 'err');
      expect(s.summary, '6/6');
      s.next();
      expect(s.summary, '1/6');
    });

    test('只输入空白时不扫描', () {
      final s = TerminalSearch();
      s.search(lines, '   ');
      expect(s.hits, isEmpty);
      expect(s.isActive, isFalse);
      expect(s.summary, '');
    });

    test('清空查询回到未搜索状态', () {
      final s = TerminalSearch();
      s.search(lines, 'err');
      s.clear();
      expect(s.query, '');
      expect(s.hits, isEmpty);
      expect(s.hit, isNull);
      expect(s.isActive, isFalse);
    });
  });

  group('terminalSearchScrollOffset', () {
    test('把命中行滚到视口中间附近', () {
      final offset = terminalSearchScrollOffset(
        line: 100,
        totalLines: 500,
        lineHeight: 20,
        viewportHeight: 400,
      );
      expect(offset, 100 * 20 - 200);
    });

    test('顶部和底部都不会滚出范围', () {
      expect(
        terminalSearchScrollOffset(
          line: 0,
          totalLines: 500,
          lineHeight: 20,
          viewportHeight: 400,
        ),
        0,
      );
      expect(
        terminalSearchScrollOffset(
          line: 499,
          totalLines: 500,
          lineHeight: 20,
          viewportHeight: 400,
        ),
        500 * 20 - 400,
      );
    });

    test('内容比视口短时不滚动', () {
      expect(
        terminalSearchScrollOffset(
          line: 3,
          totalLines: 10,
          lineHeight: 20,
          viewportHeight: 400,
        ),
        0,
      );
    });
  });

  group('isTerminalSearchShortcut', () {
    bool mac(LogicalKeyboardKey key, {bool shift = false}) =>
        isTerminalSearchShortcut(
          key,
          mac: true,
          meta: true,
          control: false,
          shift: shift,
          alt: false,
        );

    bool other(LogicalKeyboardKey key, {bool shift = true}) =>
        isTerminalSearchShortcut(
          key,
          mac: false,
          meta: false,
          control: true,
          shift: shift,
          alt: false,
        );

    test('macOS 用 ⌘F', () {
      expect(mac(LogicalKeyboardKey.keyF), isTrue);
      expect(mac(LogicalKeyboardKey.keyF, shift: true), isFalse);
    });

    test('其他平台用 Ctrl+Shift+F', () {
      expect(other(LogicalKeyboardKey.keyF), isTrue);
      expect(other(LogicalKeyboardKey.keyF, shift: false), isFalse);
    });

    test('别的键不算', () {
      expect(mac(LogicalKeyboardKey.keyG), isFalse);
      expect(other(LogicalKeyboardKey.keyG), isFalse);
    });
  });
}
