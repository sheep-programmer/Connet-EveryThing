import 'package:flutter/material.dart';

import '../../data/models.dart';
import '../tokens.dart';

IconData deviceIcon(DeviceKind k) => switch (k) {
  DeviceKind.desktop => Icons.desktop_windows_rounded,
  DeviceKind.laptop => Icons.laptop_mac_rounded,
  DeviceKind.server => Icons.dns_rounded,
  DeviceKind.nas => Icons.storage_rounded,
  DeviceKind.phone => Icons.smartphone_rounded,
  DeviceKind.tablet => Icons.tablet_mac_rounded,
};

String osLetter(OsKind os) => switch (os) {
  OsKind.windows => 'W',
  OsKind.macos => 'M',
  OsKind.linux => 'L',
  OsKind.android => 'A',
  OsKind.ios => 'i',
  OsKind.ipados => 'i',
};

/// 根据操作系统与设备类型挑一组高辨识度渐变徽标色。
(Color, Color) deviceBadgeColors(MeshNode node) {
  if (node.isSelf) {
    return (const Color(0xFF0EA5E9), const Color(0xFF0284C7));
  }
  if (node.kind == DeviceKind.nas) {
    return (const Color(0xFFE11D48), const Color(0xFFBE123C));
  }
  return switch (node.os) {
    OsKind.linux => (const Color(0xFFF97316), const Color(0xFFEA580C)),
    OsKind.macos => (const Color(0xFF38BDF8), const Color(0xFF2563EB)),
    OsKind.windows => (const Color(0xFF3B82F6), const Color(0xFF1D4ED8)),
    OsKind.android => (const Color(0xFF10B981), const Color(0xFF059669)),
    OsKind.ios ||
    OsKind.ipados => (const Color(0xFF6366F1), const Color(0xFF4F46E5)),
  };
}

/// 设备图标：彩色圆角底块 + 白色设备图标 + 右下角在线状态圆点。
class DeviceGlyph extends StatelessWidget {
  const DeviceGlyph({
    super.key,
    required this.node,
    this.size = 38,
    this.showStatusDot = true,
  });

  final MeshNode node;
  final double size;
  final bool showStatusDot;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final online = node.online;
    final (start, end) = deviceBadgeColors(node);
    final dotColor = !online
        ? c.linkOff
        : node.path.kind.isRelayed
        ? c.linkRelay
        : c.good;

    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              gradient: online
                  ? LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [start, end],
                    )
                  : null,
              color: online ? null : c.textPrimary.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular((size * 0.27).clamp(7, 13)),
              boxShadow: online
                  ? [
                      BoxShadow(
                        color: end.withValues(alpha: 0.28),
                        blurRadius: 8,
                        offset: const Offset(0, 2),
                      ),
                    ]
                  : null,
            ),
            child: Icon(
              deviceIcon(node.kind),
              size: size * 0.52,
              color: online ? Colors.white : c.textMuted,
            ),
          ),
          if (showStatusDot)
            Positioned(
              right: -2,
              bottom: -2,
              child: Container(
                width: (size * 0.28).clamp(9, 12),
                height: (size * 0.28).clamp(9, 12),
                decoration: BoxDecoration(
                  color: dotColor,
                  shape: BoxShape.circle,
                  border: Border.all(color: c.surfaceRaised, width: 2),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 设备清单的大图。统一机身材质，按设备类型画屏幕、支架或磁盘仓。
class DevicePortrait extends StatelessWidget {
  const DevicePortrait({super.key, required this.node, required this.size});
  final MeshNode node;
  final double size;
  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: size,
    child: CustomPaint(
      painter: _Hardware(
        node.kind,
        node.online,
        Theme.of(context).brightness == Brightness.dark,
      ),
    ),
  );
}

class _Hardware extends CustomPainter {
  const _Hardware(this.kind, this.online, this.dark);
  final DeviceKind kind;
  final bool online;
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 64);
    final (glow, deep) = switch (kind) {
      DeviceKind.phone => (const Color(0xFF70FFE3), const Color(0xFF087981)),
      DeviceKind.tablet => (const Color(0xFFFFB6E4), const Color(0xFF6A38C8)),
      DeviceKind.desktop => (const Color(0xFFBDB2FF), const Color(0xFF4448CE)),
      _ => (const Color(0xFF74ECFF), const Color(0xFF1260D7)),
    };
    const bezel = Color(0xFF192337);
    const metal = Color(0xFF99AAC1);
    const edge = Color(0xFFE1ECFF);
    const shadow = Color(0xFF566781);
    RRect shape(Rect r, double radius) =>
        RRect.fromRectAndRadius(r, Radius.circular(radius));
    void block(Rect r, double radius, List<Color> colors) {
      canvas.drawRRect(
        shape(r, radius),
        Paint()
          ..shader = LinearGradient(
            colors: colors,
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ).createShader(r),
      );
    }

    final bottom = kind == DeviceKind.laptop ? 53.0 : 59.0;
    canvas.drawOval(
      Rect.fromCenter(center: Offset(32, bottom), width: 54, height: 7),
      Paint()
        ..color = Colors.black.withValues(alpha: dark ? .35 : .13)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3),
    );
    if (kind == DeviceKind.nas || kind == DeviceKind.server) {
      block(const Rect.fromLTWH(7, 9, 50, 46), 6, const [edge, metal, shadow]);
      block(const Rect.fromLTWH(8, 11, 48, 43), 5, const [metal, bezel]);
      for (var i = 0; i < 3; i++) {
        final x = 11 + i * 12.0;
        block(Rect.fromLTWH(x, 14, 10, 36), 2, const [bezel, shadow, bezel]);
        block(Rect.fromLTWH(x + 2, 16, 6, 31), 1.5, const [shadow, bezel]);
        canvas.drawCircle(
          Offset(x + 5, 43),
          1.3,
          Paint()..color = online ? const Color(0xFF72FFCD) : shadow,
        );
      }
      for (int i = 0; i < 4; i++) {
        canvas.drawCircle(
          Offset(51, 18 + 5.0 * i),
          1.1,
          Paint()..color = online ? glow : shadow,
        );
      }
      return;
    }
    final display = switch (kind) {
      DeviceKind.phone => const Rect.fromLTWH(17, 3, 30, 57),
      DeviceKind.tablet => const Rect.fromLTWH(10, 4, 44, 56),
      DeviceKind.desktop => const Rect.fromLTWH(2, 7, 60, 41),
      _ => const Rect.fromLTWH(6, 10, 52, 39),
    };
    if (kind == DeviceKind.desktop) {
      block(const Rect.fromLTWH(26, 44, 12, 13), 2, const [bezel, metal, edge]);
      block(const Rect.fromLTWH(19, 55, 26, 3), 1.5, const [
        metal,
        edge,
        metal,
      ]);
    }
    final r = kind == DeviceKind.phone ? 7.0 : 4.0;
    block(display, r, const [edge, metal, shadow, edge]);
    block(display.deflate(1), r - 1, const [bezel, Colors.black]);
    final screen = display.deflate(3);
    canvas.save();
    canvas.clipRRect(shape(screen, r - 2));
    block(screen, 0, online ? [glow, deep, bezel] : [shadow, bezel]);
    if (online) {
      canvas.translate(screen.left, screen.top);
      canvas.scale(screen.width, screen.height);
      for (int i = 0; i < 3; i++) {
        final dy = .17 * i;
        final wave = Path()
          ..moveTo(0, .48 + dy)
          ..cubicTo(.42, .84 + dy, .54, .02 + dy, 1, .13 + dy)
          ..lineTo(1, 1)
          ..lineTo(0, 1)
          ..close();
        canvas.drawPath(
          wave,
          Paint()
            ..shader = LinearGradient(
              begin: Alignment.topRight,
              end: Alignment.bottomLeft,
              colors: i == 1 ? [Colors.white, glow, deep] : [glow, deep, bezel],
            ).createShader(const Rect.fromLTWH(0, 0, 1, 1)),
        );
      }
    }
    canvas.restore();
    if (kind == DeviceKind.laptop) {
      block(const Rect.fromLTWH(1, 48, 62, 5), 2.5, const [
        metal,
        edge,
        shadow,
        edge,
        metal,
      ]);
      block(const Rect.fromLTWH(26, 48, 12, 2), 1, const [metal, shadow]);
    }
    if (kind == DeviceKind.phone) {
      block(const Rect.fromLTWH(27, 7, 10, 2.6), 1.3, const [
        bezel,
        Colors.black,
      ]);
    }
  }

  @override
  bool shouldRepaint(_Hardware old) =>
      old.kind != kind || old.online != online || old.dark != dark;
}

/// Pod 隔离级别角标：T0 空心、T1 菱形、T2 齿轮、T3 盾牌（docs/12 第 6 节）。
class TierBadge extends StatelessWidget {
  const TierBadge(this.tier, {super.key, this.showLabel = false});
  final IsolationTier tier;
  final bool showLabel;

  IconData get _icon => switch (tier) {
    IsolationTier.t0 => Icons.inventory_2_rounded,
    IsolationTier.t1 => Icons.diamond_rounded,
    IsolationTier.t2 => Icons.settings_rounded,
    IsolationTier.t3 => Icons.shield_rounded,
  };

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: c.textPrimary.withValues(alpha: 0.07),
        borderRadius: BorderRadius.circular(99),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(_icon, size: 12, color: c.textSecondary),
          const SizedBox(width: 4),
          Text(
            showLabel ? '${tier.code} ${tier.label}' : tier.code,
            style: context.text.labelMedium?.copyWith(
              fontSize: 11,
              height: 1.2,
              color: c.textSecondary,
            ),
          ),
        ],
      ),
    );
  }
}
