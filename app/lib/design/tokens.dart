import 'package:flutter/material.dart';

/// 设计 Token（对应 docs/12-UI设计系统.md 第 3 到 5 节）。
/// 业务代码只通过 `context.cet` / `context.metrics` 取色与尺寸，不直接写十六进制。
@immutable
class CetPalette extends ThemeExtension<CetPalette> {
  const CetPalette({
    required this.surfaceBase,
    required this.surfaceRaised,
    required this.surfaceSunken,
    required this.borderSubtle,
    required this.borderStrong,
    required this.textPrimary,
    required this.textSecondary,
    required this.textMuted,
    required this.brand,
    required this.brandPressed,
    required this.brandSoft,
    required this.onBrand,
    required this.good,
    required this.warning,
    required this.serious,
    required this.critical,
    required this.info,
    required this.linkDirect,
    required this.linkPeer,
    required this.linkRelay,
    required this.linkPending,
    required this.linkOff,
    required this.risk,
    required this.series,
  });

  final Color surfaceBase;
  final Color surfaceRaised;
  final Color surfaceSunken;
  final Color borderSubtle;
  final Color borderStrong;
  final Color textPrimary;
  final Color textSecondary;
  final Color textMuted;
  final Color brand;
  final Color brandPressed;
  final Color brandSoft;
  final Color onBrand;
  final Color good;
  final Color warning;
  final Color serious;
  final Color critical;
  final Color info;
  final Color linkDirect;
  final Color linkPeer;
  final Color linkRelay;
  final Color linkPending;
  final Color linkOff;

  /// 禁用状态用中性文字和底色区分，不再对整行叠加透明度。
  Color get disabledText => textMuted;

  /// L0 到 L4
  final List<Color> risk;

  /// 数据可视化分类色，固定顺序，不循环。
  final List<Color> series;

  /// 日间画布。功能色也用于网络图的链路和设备读数。
  static const light = CetPalette(
    surfaceBase: Color(0xFFF5F7FA),
    surfaceRaised: Color(0xFFFFFFFF),
    surfaceSunken: Color(0xFFEDF1F6),
    borderSubtle: Color(0xFFDBE2EB),
    borderStrong: Color(0xFFA7B7CC),
    textPrimary: Color(0xFF0E1B31),
    textSecondary: Color(0xFF303F59),
    textMuted: Color(0xFF40526C),
    brand: Color(0xFF174FBA),
    brandPressed: Color(0xFF0C367F),
    brandSoft: Color(0xFFE5EEFF),
    onBrand: Color(0xFFFFFFFF),
    good: Color(0xFF006854),
    warning: Color(0xFF873E06),
    serious: Color(0xFFA03608),
    critical: Color(0xFFA30F37),
    info: Color(0xFF005785),
    linkDirect: Color(0xFF00634D),
    linkPeer: Color(0xFF573EAA),
    linkRelay: Color(0xFF873E06),
    linkPending: Color(0xFF40526C),
    linkOff: Color(0xFF475974),
    risk: [
      Color(0xFF40526C),
      Color(0xFF005785),
      Color(0xFF804408),
      Color(0xFFA03608),
      Color(0xFFA30F37),
    ],
    series: [
      Color(0xFF164FB6),
      Color(0xFF6530B4),
      Color(0xFF005A90),
      Color(0xFF00634D),
      Color(0xFF883F04),
      Color(0xFF006258),
      Color(0xFFA30F37),
      Color(0xFF493BAF),
    ],
  );

  /// 夜间画布。深蓝底色上以冰蓝指示操作，薄荷绿标识在线。
  static const dark = CetPalette(
    surfaceBase: Color(0xFF0D131F),
    surfaceRaised: Color(0xFF151F2F),
    surfaceSunken: Color(0xFF101925),
    borderSubtle: Color(0xFF2A384E),
    borderStrong: Color(0xFF51637C),
    textPrimary: Color(0xFFF2F6FF),
    textSecondary: Color(0xFFC6D3E6),
    textMuted: Color(0xFFADBED5),
    brand: Color(0xFF96C6FF),
    brandPressed: Color(0xFFBCD9FF),
    brandSoft: Color(0xFF213B5E),
    onBrand: Color(0xFF071B3A),
    good: Color(0xFF60E3C7),
    warning: Color(0xFFFFCB80),
    serious: Color(0xFFFB923C),
    critical: Color(0xFFFF9BAB),
    info: Color(0xFF60A5FA),
    linkDirect: Color(0xFF5BE4CC),
    linkPeer: Color(0xFFB0A1FF),
    linkRelay: Color(0xFFFFCB80),
    linkPending: Color(0xFFADBED5),
    linkOff: Color(0xFF9AADC5),
    risk: [
      Color(0xFFADBED5),
      Color(0xFF60A5FA),
      Color(0xFFFFCB80),
      Color(0xFFFB923C),
      Color(0xFFFF9BAB),
    ],
    series: [
      Color(0xFF96C6FF),
      Color(0xFFB0A1FF),
      Color(0xFFFFCB80),
      Color(0xFFFB923C),
      Color(0xFFC4B5FD),
      Color(0xFF5BE4CC),
      Color(0xFFFF9BAB),
      Color(0xFF60A5FA),
    ],
  );

  @override
  CetPalette copyWith({Color? brand}) => CetPalette(
    surfaceBase: surfaceBase,
    surfaceRaised: surfaceRaised,
    surfaceSunken: surfaceSunken,
    borderSubtle: borderSubtle,
    borderStrong: borderStrong,
    textPrimary: textPrimary,
    textSecondary: textSecondary,
    textMuted: textMuted,
    brand: brand ?? this.brand,
    brandPressed: brandPressed,
    brandSoft: brandSoft,
    onBrand: onBrand,
    good: good,
    warning: warning,
    serious: serious,
    critical: critical,
    info: info,
    linkDirect: linkDirect,
    linkPeer: linkPeer,
    linkRelay: linkRelay,
    linkPending: linkPending,
    linkOff: linkOff,
    risk: risk,
    series: series,
  );

  @override
  CetPalette lerp(ThemeExtension<CetPalette>? other, double t) {
    if (other is! CetPalette) return this;
    Color l(Color a, Color b) => Color.lerp(a, b, t)!;
    List<Color> ll(List<Color> a, List<Color> b) => [
      for (var i = 0; i < a.length; i++) l(a[i], b[i]),
    ];
    return CetPalette(
      surfaceBase: l(surfaceBase, other.surfaceBase),
      surfaceRaised: l(surfaceRaised, other.surfaceRaised),
      surfaceSunken: l(surfaceSunken, other.surfaceSunken),
      borderSubtle: l(borderSubtle, other.borderSubtle),
      borderStrong: l(borderStrong, other.borderStrong),
      textPrimary: l(textPrimary, other.textPrimary),
      textSecondary: l(textSecondary, other.textSecondary),
      textMuted: l(textMuted, other.textMuted),
      brand: l(brand, other.brand),
      brandPressed: l(brandPressed, other.brandPressed),
      brandSoft: l(brandSoft, other.brandSoft),
      onBrand: l(onBrand, other.onBrand),
      good: l(good, other.good),
      warning: l(warning, other.warning),
      serious: l(serious, other.serious),
      critical: l(critical, other.critical),
      info: l(info, other.info),
      linkDirect: l(linkDirect, other.linkDirect),
      linkPeer: l(linkPeer, other.linkPeer),
      linkRelay: l(linkRelay, other.linkRelay),
      linkPending: l(linkPending, other.linkPending),
      linkOff: l(linkOff, other.linkOff),
      risk: ll(risk, other.risk),
      series: ll(series, other.series),
    );
  }
}

/// 形状、密度等随平台微调的度量（docs/12 第 5 节与 docs/13 各平台章节）。
@immutable
class CetMetrics extends ThemeExtension<CetMetrics> {
  const CetMetrics({
    required this.radiusXs,
    required this.radiusSm,
    required this.radiusMd,
    required this.radiusLg,
    required this.radiusXl,
    required this.controlHeight,
    required this.rowHeight,
    required this.pagePadding,
    required this.isDesktop,
  });

  final double radiusXs;
  final double radiusSm;
  final double radiusMd;
  final double radiusLg;
  final double radiusXl;
  final double controlHeight;
  final double rowHeight;
  final double pagePadding;
  final bool isDesktop;

  /// 桌面和手机共用同一套圆角；差异只在控件高度、行高和页边距。
  static CetMetrics forPlatform(TargetPlatform p) {
    switch (p) {
      case TargetPlatform.windows:
      case TargetPlatform.macOS:
      case TargetPlatform.linux:
      case TargetPlatform.fuchsia:
        return const CetMetrics(
          radiusXs: 6,
          radiusSm: 10,
          radiusMd: 14,
          radiusLg: 17,
          radiusXl: 20,
          controlHeight: 34,
          rowHeight: 42,
          pagePadding: 24,
          isDesktop: true,
        );
      case TargetPlatform.android:
      case TargetPlatform.iOS:
        return const CetMetrics(
          radiusXs: 5,
          radiusSm: 10,
          radiusMd: 14,
          radiusLg: 16,
          radiusXl: 18,
          controlHeight: 44,
          rowHeight: 52,
          pagePadding: 14,
          isDesktop: false,
        );
    }
  }

  @override
  CetMetrics copyWith({double? pagePadding}) => CetMetrics(
    radiusXs: radiusXs,
    radiusSm: radiusSm,
    radiusMd: radiusMd,
    radiusLg: radiusLg,
    radiusXl: radiusXl,
    controlHeight: controlHeight,
    rowHeight: rowHeight,
    pagePadding: pagePadding ?? this.pagePadding,
    isDesktop: isDesktop,
  );

  @override
  CetMetrics lerp(ThemeExtension<CetMetrics>? other, double t) => this;
}

/// 4pt 间距刻度。
abstract final class Gap4 {
  static const double s2 = 2;
  static const double s4 = 4;
  static const double s8 = 8;
  static const double s12 = 12;
  static const double s16 = 16;
  static const double s20 = 20;
  static const double s24 = 24;
  static const double s32 = 32;
  static const double s40 = 40;
  static const double s48 = 48;
  static const double s64 = 64;
}

/// 响应式断点（逻辑宽度），与 docs/12 5.4 一致。
enum WindowClass {
  compact,
  medium,
  expanded,
  large,
  xlarge;

  static WindowClass of(double width) {
    if (width < 600) return WindowClass.compact;
    if (width < 840) return WindowClass.medium;
    if (width < 1200) return WindowClass.expanded;
    if (width < 1600) return WindowClass.large;
    return WindowClass.xlarge;
  }

  bool get isCompact => this == WindowClass.compact;
  bool get atLeastExpanded => index >= WindowClass.expanded.index;
  bool get atLeastLarge => index >= WindowClass.large.index;
}

extension CetContext on BuildContext {
  CetPalette get cet => Theme.of(this).extension<CetPalette>()!;
  CetMetrics get metrics => Theme.of(this).extension<CetMetrics>()!;
  TextTheme get text => Theme.of(this).textTheme;

  /// 内容宽度在分屏时按窗格计算，宽屏中心保留完整阅读区。
  double get workspaceInset {
    final width = MediaQuery.sizeOf(this).width;
    if (width < 600) return 14;
    return (width * 0.042).clamp(22.0, 72.0);
  }

  WindowClass get windowClass => WindowClass.of(MediaQuery.sizeOf(this).width);

  /// 当前系统（测试里可以被 `platformOverride` 覆盖），快捷键文字与绑定都按它来。
  TargetPlatform get platform => Theme.of(this).platform;
}
