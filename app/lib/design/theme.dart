import 'package:flutter/cupertino.dart' show CupertinoPageTransitionsBuilder;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'tokens.dart';

/// 等宽字体只留给终端、ID、配对码、路径这类需要逐字符对齐的内容；
/// 随包分发的 JetBrains Mono NL（无连字版，SIL OFL）。
const monoFamily = 'JetBrains Mono';

/// 中文等字形回落到各平台自带的字体。
const _cjkFallback = <String>[
  'PingFang SC',
  'Microsoft YaHei UI',
  'Noto Sans CJK SC',
  'Noto Sans SC',
  'Source Han Sans SC',
];

/// 终端专用等宽字体：Nerd Font 补丁版，图标宽度与普通字符相同。
/// 用符号专用字体做回退时图标是 1em 宽，放进 0.6em 的单元格会被裁切。
const terminalMonoFamily = 'JetBrainsMono Nerd Font Mono';

/// 终端输出里的 emoji（✅ 🔥 等）来自系统彩色 emoji 字体。
const _emojiFallback = <String>[
  'Apple Color Emoji',
  'Segoe UI Emoji',
  'Noto Color Emoji',
];

const monoFamilyFallback = <String>[
  monoFamily,
  terminalMonoFamily,
  ..._cjkFallback,
  ..._emojiFallback,
  'SF Mono',
  'Menlo',
  'Cascadia Mono',
  'Consolas',
  'monospace',
];

/// 终端视图的字体回退：主字体已包含 Nerd Font 图标，其余按语言/emoji 补。
const terminalFontFallback = <String>[
  ..._cjkFallback,
  ..._emojiFallback,
  'SF Mono',
  'Menlo',
  'Cascadia Mono',
  'Consolas',
  'monospace',
];

/// 界面文字用各系统自己的字体：macOS 的系统字体、Windows 的 Segoe UI、
/// Android 的 Roboto、Linux 的 Noto Sans。看起来和这个系统里的其他软件一样。
String uiFontFamily(TargetPlatform platform) => switch (platform) {
  TargetPlatform.macOS || TargetPlatform.iOS => '.AppleSystemUIFont',
  TargetPlatform.windows => 'Segoe UI',
  TargetPlatform.android || TargetPlatform.fuchsia => 'Roboto',
  TargetPlatform.linux => 'Noto Sans',
};

List<String> _uiFallback(TargetPlatform platform) => [
  ..._cjkFallback,
  'Segoe UI',
  'Roboto',
  'Noto Sans',
  'Helvetica Neue',
  'Arial',
];

const _tabular = [FontFeature.tabularFigures()];

/// 字号阶梯：正文 13 到 14，页面标题 26，层级靠字号、字重和颜色一起拉开。
TextTheme buildTextTheme({
  required Color primary,
  required Color secondary,
  required Color muted,
  required bool mobile,
  TargetPlatform? platform,
}) {
  final p = platform ?? defaultTargetPlatform;
  final family = uiFontFamily(p);
  final fallback = _uiFallback(p);
  TextStyle s(
    double size,
    FontWeight w,
    double h, {
    Color? color,
    double? letterSpacing,
  }) => TextStyle(
    fontFamily: family,
    fontFamilyFallback: fallback,
    fontSize: size + (mobile ? 1 : 0),
    fontWeight: w,
    height: h,
    color: color ?? primary,
    letterSpacing: letterSpacing,
    // 数字等宽对齐，实时刷新不抖动。
    fontFeatures: _tabular,
  );

  return TextTheme(
    displayLarge: s(42, FontWeight.w700, 1.16, letterSpacing: -1.2),
    displayMedium: s(29, FontWeight.w600, 1.18, letterSpacing: -0.75),
    displaySmall: platform == TargetPlatform.linux
        ? s(26, FontWeight.w600, 1.28)
        : null,
    headlineLarge: s(
      mobile ? 21 : 26,
      FontWeight.w600,
      1.28,
      letterSpacing: -0.4,
    ),
    headlineMedium: s(18, FontWeight.w600, 1.3, letterSpacing: -0.2),
    // Material 对话框默认取 headlineSmall，Linux 需要显式指定中文回退字体。
    headlineSmall: platform == TargetPlatform.linux
        ? s(20, FontWeight.w600, 1.35)
        : null,
    titleLarge: s(15, FontWeight.w600, 1.35, letterSpacing: -0.1),
    titleMedium: s(14, FontWeight.w600, 1.4),
    titleSmall: s(13, FontWeight.w600, 1.4),
    bodyLarge: s(13.5, FontWeight.w400, 1.5),
    bodyMedium: s(13, FontWeight.w400, 1.48, color: secondary),
    bodySmall: s(12, FontWeight.w400, 1.5, color: secondary),
    labelLarge: s(13, FontWeight.w500, 1.3),
    labelMedium: s(12, FontWeight.w500, 1.3),
    labelSmall: s(11, FontWeight.w500, 1.35, color: muted, letterSpacing: 0.2),
  );
}

TextStyle monoStyle(
  BuildContext context, {
  double size = 12,
  Color? color,
  FontWeight? weight,
}) {
  final c = context.cet;
  return TextStyle(
    fontFamily: monoFamily,
    fontFamilyFallback: _cjkFallback,
    fontSize: size,
    height: 1.5,
    fontWeight: weight,
    color: color ?? c.textPrimary,
    fontFeatures: _tabular,
  );
}

ThemeData buildTheme(Brightness brightness, {TargetPlatform? platform}) {
  final p = platform ?? defaultTargetPlatform;
  final dark = brightness == Brightness.dark;
  final c = dark ? CetPalette.dark : CetPalette.light;
  final m = CetMetrics.forPlatform(p);
  final text = buildTextTheme(
    primary: c.textPrimary,
    secondary: c.textSecondary,
    muted: c.textMuted,
    mobile: !m.isDesktop,
    platform: p,
  );

  final scheme = ColorScheme(
    brightness: brightness,
    primary: c.brand,
    onPrimary: c.onBrand,
    primaryContainer: c.brandSoft,
    onPrimaryContainer: c.brand,
    secondary: c.brand,
    secondaryContainer: c.brandSoft,
    onSecondaryContainer: c.textPrimary,
    inverseSurface: c.textPrimary,
    onInverseSurface: c.surfaceRaised,
    onSecondary: c.onBrand,
    error: c.critical,
    onError: dark ? Colors.black : Colors.white,
    surface: c.surfaceBase,
    onSurface: c.textPrimary,
    onSurfaceVariant: c.textSecondary,
    outline: c.borderStrong,
    outlineVariant: c.borderSubtle,
    surfaceContainerLowest: c.surfaceRaised,
    surfaceContainerLow: c.surfaceRaised,
    surfaceContainer: c.surfaceSunken,
    surfaceContainerHigh: c.surfaceSunken,
    surfaceContainerHighest: c.surfaceSunken,
    shadow: Colors.black,
    scrim: Colors.black,
  );

  // Hairline border: dark mode uses a neutral line so surfaces stay quiet.
  BorderSide glowBorder([double alpha = 1.0]) => BorderSide(
    color: dark ? c.borderSubtle.withValues(alpha: alpha) : c.borderSubtle,
    width: 1,
  );

  RoundedRectangleBorder rect(double r, {BorderSide? side}) =>
      RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(r),
        side: side ?? glowBorder(),
      );

  OutlineInputBorder inputBorder(Color color, [double w = 1]) =>
      OutlineInputBorder(
        borderRadius: BorderRadius.circular(m.radiusSm),
        borderSide: BorderSide(color: color, width: w),
      );

  final buttonText = text.labelLarge?.copyWith(
    fontWeight: FontWeight.w600,
    letterSpacing: 0,
  );
  final menuShadow = Colors.black.withValues(alpha: dark ? 0.4 : 0.11);

  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    platform: p,
    colorScheme: scheme,
    scaffoldBackgroundColor: c.surfaceBase,
    canvasColor: c.surfaceBase,
    textTheme: text,
    hintColor: c.textMuted,
    disabledColor: c.disabledText,
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: c.brand,
      selectionColor: c.brand.withValues(alpha: dark ? .30 : .16),
      selectionHandleColor: c.brand,
    ),
    primaryTextTheme: text,
    visualDensity: m.isDesktop
        ? const VisualDensity(horizontal: -1, vertical: -1)
        : VisualDensity.standard,
    splashFactory: NoSplash.splashFactory,
    extensions: [c, m],
    dividerTheme: DividerThemeData(
      color: c.borderSubtle,
      thickness: 1,
      space: 1,
    ),
    cardTheme: CardThemeData(
      color: c.surfaceRaised,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: rect(m.radiusMd),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style:
          FilledButton.styleFrom(
            backgroundColor: c.brand,
            foregroundColor: c.onBrand,
            disabledBackgroundColor: c.surfaceSunken,
            disabledForegroundColor: c.textMuted,
            elevation: 0,
            minimumSize: Size(0, m.controlHeight),
            padding: const EdgeInsets.symmetric(horizontal: 16),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(m.radiusSm),
            ),
            textStyle: buttonText,
          ).copyWith(
            backgroundColor: WidgetStateProperty.resolveWith((s) {
              if (s.contains(WidgetState.disabled)) return c.surfaceSunken;
              if (s.contains(WidgetState.pressed)) return c.brandPressed;
              if (s.contains(WidgetState.hovered)) {
                return Color.alphaBlend(
                  Colors.white.withValues(alpha: dark ? 0.14 : 0.10),
                  c.brand,
                );
              }
              return c.brand;
            }),
            foregroundColor: WidgetStateProperty.resolveWith(
              (s) => s.contains(WidgetState.disabled) ? c.textMuted : c.onBrand,
            ),
          ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: c.textPrimary,
        disabledForegroundColor: c.textMuted,
        minimumSize: Size(0, m.controlHeight),
        padding: const EdgeInsets.symmetric(horizontal: 14),
        side: BorderSide(color: c.borderStrong),
        shape: rect(m.radiusSm, side: BorderSide.none),
        textStyle: buttonText,
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: c.brand,
        disabledForegroundColor: c.textMuted,
        minimumSize: Size(0, m.controlHeight),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        shape: rect(m.radiusSm, side: BorderSide.none),
        textStyle: buttonText,
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        foregroundColor: c.textSecondary,
        shape: rect(m.radiusSm, side: BorderSide.none),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      isDense: true,
      filled: true,
      fillColor: dark ? c.surfaceSunken : c.surfaceRaised,
      hintStyle: text.bodyMedium?.copyWith(
        color: c.textMuted,
        fontWeight: FontWeight.w500,
      ),
      labelStyle: text.bodyMedium?.copyWith(color: c.textSecondary),
      helperStyle: text.bodySmall?.copyWith(color: c.textMuted),
      counterStyle: text.bodySmall?.copyWith(color: c.textMuted),
      errorStyle: text.bodySmall?.copyWith(color: c.critical),
      contentPadding: EdgeInsets.symmetric(
        horizontal: 12,
        vertical: m.isDesktop ? 9 : 13,
      ),
      border: inputBorder(c.borderSubtle),
      enabledBorder: inputBorder(c.borderStrong),
      focusedBorder: inputBorder(c.brand, 1.5),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: c.surfaceRaised,
      selectedColor: c.brandSoft,
      side: BorderSide(color: c.borderSubtle),
      shape: rect(m.radiusSm),
      labelStyle: text.labelMedium,
      showCheckmark: false,
      padding: const EdgeInsets.symmetric(horizontal: 2),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.selected) ? c.onBrand : c.textMuted,
      ),
      trackColor: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.selected)
            ? c.brand.withValues(alpha: 0.85)
            : c.surfaceSunken,
      ),
      trackOutlineColor: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.selected)
            ? Colors.transparent
            : c.borderStrong,
      ),
    ),
    sliderTheme: SliderThemeData(
      trackHeight: 2,
      activeTrackColor: c.brand,
      inactiveTrackColor: c.borderSubtle,
      thumbColor: c.brand,
      activeTickMarkColor: Colors.transparent,
      inactiveTickMarkColor: Colors.transparent,
      overlayColor: c.brand.withValues(alpha: 0.12),
      trackShape: const RoundedRectSliderTrackShape(),
      thumbShape: const RoundSliderThumbShape(
        enabledThumbRadius: 6,
        elevation: 0,
        pressedElevation: 0,
      ),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: c.brand,
      linearTrackColor: c.borderSubtle,
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: c.surfaceRaised,
      surfaceTintColor: Colors.transparent,
      elevation: 14,
      shadowColor: menuShadow,
      shape: rect(m.radiusXl),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: c.surfaceRaised,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(m.radiusLg)),
        side: glowBorder(),
      ),
      showDragHandle: false,
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: c.surfaceRaised,
      surfaceTintColor: Colors.transparent,
      elevation: 10,
      shadowColor: menuShadow,
      shape: rect(m.radiusMd),
      textStyle: text.bodyLarge,
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: c.surfaceRaised,
      contentTextStyle: text.bodyLarge,
      behavior: SnackBarBehavior.floating,
      shape: rect(m.radiusMd),
      elevation: 8,
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: dark ? c.surfaceRaised : c.textPrimary,
        borderRadius: BorderRadius.circular(m.radiusSm),
        border: dark ? Border.all(color: c.borderStrong) : null,
      ),
      textStyle: text.bodySmall?.copyWith(
        color: dark ? c.textSecondary : c.surfaceBase,
      ),
      waitDuration: const Duration(milliseconds: 400),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: c.surfaceRaised,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      indicatorColor: c.brandSoft,
      indicatorShape: const StadiumBorder(),
      height: 62,
      labelTextStyle: WidgetStateProperty.resolveWith(
        (s) => text.labelSmall?.copyWith(
          color: s.contains(WidgetState.selected) ? c.brand : c.textSecondary,
        ),
      ),
      iconTheme: WidgetStateProperty.resolveWith(
        (s) => IconThemeData(
          color: s.contains(WidgetState.selected) ? c.brand : c.textSecondary,
          size: 20,
        ),
      ),
    ),
    scrollbarTheme: ScrollbarThemeData(
      thickness: const WidgetStatePropertyAll(6),
      radius: const Radius.circular(3),
      thumbColor: WidgetStatePropertyAll(c.textMuted.withValues(alpha: 0.36)),
    ),
    listTileTheme: ListTileThemeData(
      shape: rect(m.radiusSm, side: BorderSide.none),
      iconColor: c.textSecondary,
      textColor: c.textPrimary,
      titleTextStyle: text.bodyLarge,
      subtitleTextStyle: text.bodySmall,
    ),
    cardColor: c.surfaceRaised,
    focusColor: c.brand.withValues(alpha: 0.15),
    hoverColor: c.textPrimary.withValues(alpha: 0.04),
    highlightColor: c.brand.withValues(alpha: 0.10),
    splashColor: c.brand.withValues(alpha: 0.14),
    pageTransitionsTheme: const PageTransitionsTheme(
      builders: {
        TargetPlatform.android: PredictiveBackPageTransitionsBuilder(),
        TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
        TargetPlatform.macOS: FadeForwardsPageTransitionsBuilder(),
        TargetPlatform.windows: FadeForwardsPageTransitionsBuilder(),
        TargetPlatform.linux: FadeForwardsPageTransitionsBuilder(),
      },
    ),
  );
}
