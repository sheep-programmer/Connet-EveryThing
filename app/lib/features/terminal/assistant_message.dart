import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../design/theme.dart' show monoStyle;
import '../../design/tokens.dart';

const standalonePrompts = [
  (Icons.terminal_rounded, '了解命令', '请解释这个命令和它的参数：'),
  (Icons.rule_rounded, '整理排查步骤', '请提供一套非破坏性的排查步骤，问题是'),
  (Icons.edit_note_rounded, '编写脚本', '请写一个带运行说明和错误处理的脚本，要求是'),
];
const terminalPrompts = [
  (Icons.subject_rounded, '解释输出', '解释这段终端输出，指出关键行和它们的含义。'),
  (Icons.troubleshoot_rounded, '定位报错', '找出最早发生的错误，列出可能原因和只读的验证步骤。'),
  (Icons.terminal_rounded, '拟一条命令', '根据当前环境给出一条可检查的命令，说明参数和影响，先不要执行。我的目标是'),
];

/// Keep the same terminal motif on the connection picker and the empty chat.
class AssistantIntro extends StatelessWidget {
  const AssistantIntro({
    super.key,
    required this.connected,
    this.standalone = false,
  });
  final bool connected;
  final bool standalone;
  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Container(
      padding: const EdgeInsets.fromLTRB(15, 16, 15, 16),
      decoration: BoxDecoration(
        color: c.surfaceRaised,
        border: Border.all(color: c.borderSubtle),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                height: 36,
                width: 44,
                decoration: BoxDecoration(
                  color: c.brandSoft,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(Icons.terminal_rounded, size: 24, color: c.brand),
              ),
              CustomPaint(size: const Size(45, 24), painter: _Route(c)),
              Icon(Icons.auto_awesome_rounded, size: 22, color: c.good),
            ],
          ),
          const SizedBox(height: 14),
          Text(
            standalone
                ? (connected ? '有什么想了解的？' : '设置独立对话')
                : connected
                ? '一起看看这段终端'
                : '连接终端助手',
            style: context.text.headlineMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 5),
          Text(
            standalone
                ? '可用来了解命令和整理排查步骤。这里不会附带设备信息或终端输出。'
                : connected
                ? '选中文字后可以只发选区，或从下方选择一个问题开始。'
                : '选择模型服务或可用的本机工具。发出问题前，可以预览并调整附带的终端内容。',
            style: context.text.bodyMedium?.copyWith(
              color: c.textSecondary,
              height: 1.55,
            ),
          ),
        ],
      ),
    );
  }
}

class _Route extends CustomPainter {
  _Route(this.c);
  final CetPalette c;
  @override
  void paint(Canvas canvas, Size size) {
    final pen = Paint()
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round;
    for (int i = 0; i < 6; i++) {
      pen.color = Color.lerp(c.brand, c.good, i / 5)!;
      canvas.drawCircle(Offset(7 + i * 6, 12), i == 3 ? 2.1 : 1.15, pen);
    }
  }

  @override
  bool shouldRepaint(_Route old) => old.c != c;
}

/// Render plain text and fenced code without HTML, link activation or command
/// execution. A partial fence remains readable while the reply is streaming.
class AssistantMessage extends StatelessWidget {
  const AssistantMessage({
    super.key,
    required this.text,
    required this.streaming,
  });
  final String text;
  final bool streaming;
  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final sections = <Widget>[];
    String? language;
    final lines = <String>[];
    void flush({bool partial = false}) {
      final body = lines.join('\n').trimRight();
      lines.clear();
      if (body.isEmpty) return;
      if (language != null) {
        sections.add(
          _CodeSnippet(language: language, text: body, partial: partial),
        );
      } else {
        sections.add(
          SelectableText(
            body.trimLeft(),
            style: context.text.bodyMedium?.copyWith(
              color: c.textPrimary,
              height: 1.65,
              fontSize: 14,
            ),
          ),
        );
      }
    }

    for (final line in text.split('\n')) {
      final prefix = line.trimLeft();
      if (prefix.startsWith('```') &&
          (language == null || prefix.trimRight() == '```')) {
        flush();
        language = language == null ? prefix.substring(3).trim() : null;
      } else {
        lines.add(line);
      }
    }
    flush(partial: streaming && language != null);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(Icons.auto_awesome_rounded, size: 15, color: c.brand),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                streaming ? '正在回答' : '终端助手',
                style: context.text.labelMedium?.copyWith(
                  color: c.textSecondary,
                ),
              ),
            ),
            if (!streaming) _Copy(text: text, label: '复制回答'),
          ],
        ),
        for (final section in sections) ...[const SizedBox(height: 6), section],
      ],
    );
  }
}

class _CodeSnippet extends StatelessWidget {
  const _CodeSnippet({
    required this.text,
    required this.language,
    required this.partial,
  });
  final String text, language;
  final bool partial;
  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        color: c.surfaceRaised,
        border: Border.all(color: c.borderSubtle),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ColoredBox(
            color: c.surfaceSunken,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 2, 5, 2),
              child: Row(
                children: [
                  Icon(Icons.code_rounded, size: 16, color: c.textMuted),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      language.isEmpty ? '代码' : language,
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                      style: monoStyle(context, color: c.textSecondary),
                    ),
                  ),
                  if (!partial) _Copy(text: text, label: '复制代码'),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: SelectableText(
              text,
              style: monoStyle(
                context,
                size: 13,
                color: c.textPrimary,
              ).copyWith(height: 1.58),
            ),
          ),
        ],
      ),
    );
  }
}

class _Copy extends StatelessWidget {
  const _Copy({required this.text, required this.label});
  final String text, label;
  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: label,
    visualDensity: VisualDensity.compact,
    iconSize: 16,
    icon: const Icon(Icons.copy_rounded),
    onPressed: () async {
      final messages = ScaffoldMessenger.maybeOf(context);
      await Clipboard.setData(ClipboardData(text: text));
      if (!context.mounted) return;
      messages
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(content: Text('已复制'), duration: Duration(seconds: 1)),
        );
    },
  );
}
