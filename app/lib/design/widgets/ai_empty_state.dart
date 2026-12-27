import 'package:flutter/material.dart';

import '../tokens.dart';
import '../motion.dart';
import 'press_feedback.dart';

/// AI 相关面板的空状态：一个带底色的图标块、一句标题、一段说明，
/// 有需要时给一个操作按钮，或几条可以直接点的起始问题。
class AiEmptyState extends StatelessWidget {
  const AiEmptyState({
    super.key,
    required this.icon,
    required this.title,
    required this.message,
    this.action,
    this.suggestions = const [],
    this.onSuggest,
    this.footnote,
  });

  final IconData icon;
  final String title;
  final String message;

  /// 说明下面的一个操作，例如「去设置」。
  final Widget? action;

  /// 可以直接点的起始问题；点了就交给 [onSuggest]。
  final List<String> suggestions;
  final ValueChanged<String>? onSuggest;

  /// 最底下的一行小字，说明边界。
  final String? footnote;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final m = context.metrics;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 28, 24, 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 300),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 52,
                height: 52,
                decoration: BoxDecoration(
                  color: dark
                      ? c.brand.withValues(alpha: 0.10)
                      : c.brand.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(m.radiusLg),
                  border: dark
                      ? Border.all(color: c.brand.withValues(alpha: 0.25))
                      : null,
                  boxShadow: dark
                      ? [
                          BoxShadow(
                            color: c.brand.withValues(alpha: 0.18),
                            blurRadius: 18,
                            spreadRadius: -4,
                          ),
                        ]
                      : null,
                ),
                child: Icon(icon, size: 24, color: c.brand),
              ),
              const SizedBox(height: 16),
              Text(
                title,
                textAlign: TextAlign.center,
                style: context.text.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: dark ? c.textPrimary : null,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                message,
                textAlign: TextAlign.center,
                style: context.text.bodyMedium?.copyWith(
                  color: c.textSecondary,
                  height: 1.5,
                ),
              ),
              if (action != null) ...[const SizedBox(height: 16), action!],
              if (suggestions.isNotEmpty) ...[
                const SizedBox(height: 20),
                for (final text in suggestions) ...[
                  _Suggestion(
                    text: text,
                    onTap: onSuggest == null ? null : () => onSuggest!(text),
                  ),
                  const SizedBox(height: 8),
                ],
              ],
              if (footnote != null) ...[
                const SizedBox(height: 10),
                Text(
                  footnote!,
                  textAlign: TextAlign.center,
                  style: context.text.labelSmall?.copyWith(color: c.textMuted),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _Suggestion extends StatelessWidget {
  const _Suggestion({required this.text, required this.onTap});

  final String text;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final m = context.metrics;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return PressFeedback(
      onTap: onTap,
      builder: (context, s) => AnimatedContainer(
        duration: CetMotion.of(context, CetMotion.fast),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: dark
              ? (s.hovered
                    ? c.brand.withValues(alpha: 0.10)
                    : c.surfaceSunken.withValues(alpha: 0.6))
              : (s.hovered ? c.brand.withValues(alpha: 0.07) : c.surfaceSunken),
          borderRadius: BorderRadius.circular(m.radiusMd),
          border: Border.all(
            color: s.focused
                ? c.brand
                : (s.hovered
                      ? c.brand.withValues(alpha: dark ? 0.6 : 0.5)
                      : (dark
                            ? c.brand.withValues(alpha: 0.18)
                            : c.borderSubtle)),
            width: s.focused ? 2 : 1,
          ),
          boxShadow: dark && s.hovered
              ? [
                  BoxShadow(
                    color: c.brand.withValues(alpha: 0.08),
                    blurRadius: 12,
                  ),
                ]
              : null,
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                text,
                style: context.text.bodyMedium?.copyWith(
                  color: s.hovered
                      ? (dark ? c.brand : c.textPrimary)
                      : c.textSecondary,
                ),
              ),
            ),
            Icon(
              Icons.arrow_outward_rounded,
              size: 14,
              color: s.hovered ? c.brand : c.textMuted,
            ),
          ],
        ),
      ),
    );
  }
}
