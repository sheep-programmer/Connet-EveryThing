import 'package:flutter/material.dart';

import '../motion.dart';
import '../tokens.dart';

/// 通用卡片：浮起一档的底色、一条淡边、悬停加深边线、可选左缘「负载脊线」（docs/12 8.1）。
class CetCard extends StatefulWidget {
  const CetCard({
    super.key,
    required this.child,
    this.padding,
    this.onTap,
    this.onSecondaryTap,
    this.spine,
    this.spineIntensity = 1,
    this.selected = false,
    this.dim = false,
    this.color,
    this.borderColor,
    this.semanticLabel,
    this.clip = true,
  });

  final Widget child;
  final EdgeInsetsGeometry? padding;
  final VoidCallback? onTap;
  final VoidCallback? onSecondaryTap;

  /// 左缘脊线颜色，null 表示不画
  final Color? spine;

  /// 0..1，决定脊线明暗，用来表达当前负载
  final double spineIntensity;
  final bool selected;
  final bool dim;
  final Color? color;
  final Color? borderColor;
  final String? semanticLabel;
  final bool clip;

  @override
  State<CetCard> createState() => _CetCardState();
}

class _CetCardState extends State<CetCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final m = context.metrics;
    final radius = BorderRadius.circular(m.radiusLg);
    final border = widget.selected
        ? c.brand
        : (widget.borderColor ??
              (_hover && widget.onTap != null
                  ? c.brand.withValues(alpha: 0.75)
                  : c.borderSubtle));

    Widget content = Padding(
      padding: widget.padding ?? EdgeInsets.all(m.isDesktop ? 16 : 14),
      child: widget.child,
    );

    if (widget.spine != null) {
      content = Stack(
        children: [
          Positioned.fill(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 14),
              child: Align(
                alignment: Alignment.centerLeft,
                child: AnimatedContainer(
                  duration: CetMotion.of(
                    context,
                    const Duration(milliseconds: 600),
                  ),
                  width: 3,
                  decoration: BoxDecoration(
                    color: widget.spine!.withValues(
                      alpha: (0.25 + 0.75 * widget.spineIntensity.clamp(0, 1))
                          .toDouble(),
                    ),
                    borderRadius: const BorderRadius.horizontal(
                      right: Radius.circular(3),
                    ),
                  ),
                ),
              ),
            ),
          ),
          content,
        ],
      );
    }

    Widget card = AnimatedContainer(
      duration: CetMotion.of(context, CetMotion.base),
      curve: CetMotion.standard,
      decoration: BoxDecoration(
        color: widget.color ?? (widget.dim ? c.surfaceSunken : c.surfaceRaised),
        borderRadius: radius,
        border: Border.all(color: border, width: widget.selected ? 1.25 : 1),
      ),
      child: Material(
        type: MaterialType.transparency,
        borderRadius: radius,
        clipBehavior: widget.clip ? Clip.antiAlias : Clip.none,
        child: widget.onTap == null && widget.onSecondaryTap == null
            ? content
            : InkWell(
                onTap: widget.onTap,
                onSecondaryTap: widget.onSecondaryTap,
                borderRadius: radius,
                hoverColor: Colors.transparent,
                child: content,
              ),
      ),
    );

    card = MouseRegion(
      onEnter: widget.onTap == null
          ? null
          : (_) => setState(() => _hover = true),
      onExit: widget.onTap == null
          ? null
          : (_) => setState(() => _hover = false),
      cursor: widget.onTap != null
          ? SystemMouseCursors.click
          : MouseCursor.defer,
      child: card,
    );

    if (widget.semanticLabel != null) {
      card = Semantics(
        container: true,
        label: widget.semanticLabel,
        button: widget.onTap != null,
        onTap: widget.onTap,
        child: ExcludeSemantics(child: card),
      );
    }
    return card;
  }
}
