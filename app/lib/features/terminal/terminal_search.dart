import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

/// RegExp 的位置使用 UTF-16，下标转换时保留 emoji 的代理对长度。
int terminalSearchCellOffset(BufferLine line, int textOffset) {
  var seen = 0;
  for (var cell = 0; cell < line.length; cell++) {
    final point = line.getCodePoint(cell);
    if (point == 0) continue;
    if (seen >= textOffset) return cell;
    seen += point > 0xffff ? 2 : 1;
  }
  return line.length;
}

/// 回滚缓冲里的一处命中：第 [line] 行、行内第 [column] 列起，长 [length] 个字符。
class TerminalSearchHit {
  const TerminalSearchHit({
    required this.line,
    required this.column,
    required this.length,
  });

  final int line;
  final int column;
  final int length;

  int get end => column + length;
}

/// 按字面内容在回滚缓冲里找 [query]，不区分大小写。
///
/// - 命中不重叠：`aa` 在 `aaaa` 里是两处，不是三处。
/// - 不跨行：一行末尾和下一行开头拼起来不算一处。
/// - [limit] 是上限，长时间运行攒下几万行时避免一次搜索把所有命中都攒进内存。
List<TerminalSearchHit> findTerminalMatches(
  List<String> lines,
  String query, {
  int limit = 500,
}) {
  final needle = query.trim();
  if (needle.isEmpty || limit <= 0) return const [];
  final pattern = RegExp(RegExp.escape(needle), caseSensitive: false);
  final hits = <TerminalSearchHit>[];
  for (var line = 0; line < lines.length; line++) {
    for (final match in pattern.allMatches(lines[line])) {
      hits.add(
        TerminalSearchHit(
          line: line,
          column: match.start,
          length: match.end - match.start,
        ),
      );
      if (hits.length >= limit) return hits;
    }
  }
  return hits;
}

/// 一次搜索的状态：查询、全部命中、当前停在第几处。
///
/// 界面只读它来决定搜索条的计数、上下切换和选中高亮。
class TerminalSearch {
  /// 用户输入框里的原文（含前后空格）。
  String query = '';

  List<TerminalSearchHit> hits = const [];

  /// [hits] 里的下标；没有命中时为 -1。
  int current = -1;

  bool get isActive => query.trim().isNotEmpty;

  TerminalSearchHit? get hit =>
      current >= 0 && current < hits.length ? hits[current] : null;

  /// 搜索条上显示的计数：`3/12`，没有命中时 `无匹配`，没在搜索时为空。
  String get summary {
    if (!isActive) return '';
    if (hits.isEmpty) return '无匹配';
    return '${current + 1}/${hits.length}';
  }

  /// 用 [text] 搜 [lines]。新搜索总是停在最靠底部的一处：
  /// 终端里刚发生的事最可能是要找的。
  void search(List<String> lines, String text) {
    query = text;
    hits = findTerminalMatches(lines, text);
    current = hits.isEmpty ? -1 : hits.length - 1;
  }

  void next() {
    if (hits.isEmpty) return;
    current = (current + 1) % hits.length;
  }

  void previous() {
    if (hits.isEmpty) return;
    current = (current - 1 + hits.length) % hits.length;
  }

  void clear() {
    query = '';
    hits = const [];
    current = -1;
  }
}

/// 让命中行出现在视口中间附近所需的滚动位置。
///
/// 终端内容按 `行数 × 行高` 排布，滚动范围是内容高度减视口高度；
/// 命中在顶部或底部时贴边，不越界。
double terminalSearchScrollOffset({
  required int line,
  required int totalLines,
  required double lineHeight,
  required double viewportHeight,
}) {
  final max = totalLines * lineHeight - viewportHeight;
  if (max <= 0) return 0;
  return (line * lineHeight - viewportHeight / 2).clamp(0, max).toDouble();
}

/// 打开搜索框的快捷键：macOS 是 ⌘F，其他平台是 Ctrl+Shift+F
/// （Ctrl+F 留给 shell 自己的前进一个字符）。
bool isTerminalSearchShortcut(
  LogicalKeyboardKey key, {
  required bool mac,
  required bool meta,
  required bool control,
  required bool shift,
  required bool alt,
}) {
  if (alt || key != LogicalKeyboardKey.keyF) return false;
  return mac ? meta && !control && !shift : control && shift && !meta;
}
