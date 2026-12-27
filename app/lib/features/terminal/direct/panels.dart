import 'package:flutter/material.dart';

import '../../../design/tokens.dart';

Future<bool> approveAction(
  BuildContext context,
  String title,
  String detail, {
  String action = '确认',
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(child: SelectableText(detail)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(action),
          ),
        ],
      ),
    ) ??
    false;
Future<String?> inputValue(
  BuildContext context,
  String title, {
  String value = '',
  String? hint,
  bool secure = false,
  int lines = 1,
  String action = '确定',
}) async {
  String result = value;
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: SizedBox(
        width: 430,
        child: TextFormField(
          key: const ValueKey('direct-input'),
          initialValue: value,
          autofocus: true,
          obscureText: secure,
          enableSuggestions: false,
          autocorrect: false,
          maxLines: lines,
          decoration: InputDecoration(
            hintText: hint,
            helperText: secure ? '仅用于本次认证，不保存到主机资料' : null,
          ),
          onChanged: (v) => result = v,
          onFieldSubmitted: lines == 1 ? (v) => Navigator.pop(ctx, v) : null,
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, result),
          child: Text(action),
        ),
      ],
    ),
  );
}

class DeskDialog extends StatelessWidget {
  const DeskDialog({
    super.key,
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.child,
    this.width = 850,
    this.height = 620,
    this.actions = const [],
  });
  final String title, subtitle;
  final IconData icon;
  final double width, height;
  final Widget child;
  final List<Widget> actions;
  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Dialog(
      insetPadding: const EdgeInsets.all(12),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: width,
        height: height,
        child: Column(
          children: [
            Container(
              padding: const EdgeInsets.fromLTRB(16, 13, 8, 13),
              color: c.surfaceSunken,
              child: Row(
                children: [
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: c.brandSoft,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(10),
                      child: Icon(icon, color: c.brand, size: 21),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          style: context.text.titleLarge,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        Text(
                          subtitle,
                          style: context.text.bodySmall,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  ...actions,
                  IconButton(
                    tooltip: '关闭',
                    onPressed: () => Navigator.maybePop(context),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
            ),
            Expanded(child: child),
          ],
        ),
      ),
    );
  }
}

class DetailTile extends StatelessWidget {
  const DetailTile(
    this.title,
    this.detail,
    this.icon, {
    super.key,
    this.onTap,
    this.actions = const [],
    this.tone,
  });
  final String title, detail;
  final IconData icon;
  final List<Widget> actions;
  final VoidCallback? onTap;
  final Color? tone;
  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final hue = tone ?? c.brand;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: c.surfaceRaised,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          side: BorderSide(color: c.borderSubtle),
          borderRadius: BorderRadius.circular(14),
        ),
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 6, 12),
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(9),
                  decoration: BoxDecoration(
                    color: hue.withValues(alpha: .1),
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Icon(icon, size: 18, color: hue),
                ),
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: context.text.titleMedium,
                        overflow: TextOverflow.ellipsis,
                        maxLines: 1,
                      ),
                      if (detail.isNotEmpty)
                        Text(
                          detail,
                          style: context.text.bodySmall,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                    ],
                  ),
                ),
                ...actions,
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class InlineAlert extends StatelessWidget {
  const InlineAlert(this.text, {super.key});
  final String text;
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(12),
    margin: const EdgeInsets.only(bottom: 8),
    decoration: BoxDecoration(
      color: context.cet.warning.withValues(alpha: .09),
      borderRadius: BorderRadius.circular(12),
    ),
    child: Row(
      children: [
        Icon(Icons.info_outline, size: 17, color: context.cet.warning),
        const SizedBox(width: 9),
        Expanded(
          child: Text(
            text,
            style: context.text.bodySmall,
            maxLines: 4,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    ),
  );
}
