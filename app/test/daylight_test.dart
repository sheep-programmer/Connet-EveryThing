import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/design/tokens.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/design/widgets/status.dart';
import 'package:cet_app/features/terminal/terminal_shortcuts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'contrast_test.dart' show contrast;

void main() {
  test('Linux 对话框标题在深浅主题都带中文字体和可读前景色', () {
    for (final mode in Brightness.values) {
      final theme = buildTheme(mode, platform: TargetPlatform.linux);
      final text = theme.textTheme;
      for (final style in [text.headlineSmall!, text.displaySmall!]) {
        expect(style.fontFamilyFallback, contains('Noto Sans CJK SC'));
        expect(
          contrast(style.color!, theme.dialogTheme.backgroundColor!),
          greaterThanOrEqualTo(7),
        );
      }
    }
  });

  for (final width in [390.0, 1280.0]) {
    testWidgets('切换主题时卡片底色、按钮和文字同帧更新 · $width', (tester) async {
      tester.view.physicalSize = Size(width, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final settings = AppSettings()..setThemeMode(ThemeMode.dark);
      final repo = MockMeshRepository(autoTick: false);
      addTearDown(settings.dispose);
      addTearDown(repo.dispose);
      await tester.pumpWidget(
        CetApp(
          repo: repo,
          settings: settings,
          platformOverride: width < 600
              ? TargetPlatform.android
              : TargetPlatform.macOS,
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      final search = find.byKey(const ValueKey('vault-search'));
      await tester.enterText(search, 'desk');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      final card = find.byKey(const ValueKey('vault-node-desk'));
      expect(card, findsOneWidget);
      final original = tester.element(card);
      void verify(CetPalette palette) {
        final painted = find.descendant(
          of: card,
          matching: find.byType(DecoratedBox),
        );
        final decoration = tester
            .widgetList<DecoratedBox>(painted)
            .map((b) => b.decoration)
            .whereType<BoxDecoration>()
            .firstWhere(
              (b) =>
                  b.color != null && b.border != null && b.borderRadius != null,
            );
        final name = tester.widget<Text>(find.text('工作站 desk').first);
        final background = decoration.color!;
        expect(
          background.toARGB32(),
          palette.surfaceRaised.toARGB32(),
          reason: '检查实际绘制的卡片底色，不能只检查动画的目标值',
        );
        expect(
          contrast(name.style!.color!, background),
          greaterThanOrEqualTo(7),
        );
        final action = find.byKey(const ValueKey('vault-add-device'));
        final button = tester
            .widgetList<DecoratedBox>(
              find.descendant(of: action, matching: find.byType(DecoratedBox)),
            )
            .map((b) => b.decoration)
            .whereType<BoxDecoration>()
            .firstWhere((b) => b.color != null);
        final title = tester.widget<Text>(
          find.descendant(of: action, matching: find.text('添加设备')).first,
        );
        expect(button.color!.toARGB32(), palette.brand.toARGB32());
        expect(
          contrast(title.style!.color!, button.color!),
          greaterThanOrEqualTo(4.5),
        );
        expect(tester.element(card), same(original));
        expect(
          tester
              .widget<EditableText>(
                find
                    .descendant(of: search, matching: find.byType(EditableText))
                    .first,
              )
              .controller
              .text,
          'desk',
        );
      }

      verify(CetPalette.dark);
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      settings.setThemeMode(ThemeMode.system);
      await tester.pump();
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
      await tester.pump();
      verify(CetPalette.light);
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
      await tester.pump();
      verify(CetPalette.dark);
      for (final mode in [ThemeMode.light, ThemeMode.dark, ThemeMode.light]) {
        settings.setThemeMode(mode);
        for (final delta in [0, 16, 50, 85, 120, 320]) {
          await tester.pump(Duration(milliseconds: delta));
          verify(mode == ThemeMode.light ? CetPalette.light : CetPalette.dark);
        }
      }
    });
  }
  test('浅色文字、彩色小标签与禁用状态按实际叠色检验', () {
    const c = CetPalette.light;
    final theme = buildTheme(Brightness.light);
    for (final bg in [
      c.surfaceBase,
      c.surfaceRaised,
      c.surfaceSunken,
      c.brandSoft,
    ]) {
      for (final ink in [
        c.textPrimary,
        c.textSecondary,
        c.textMuted,
        c.disabledText,
        theme.inputDecorationTheme.hintStyle!.color!,
      ]) {
        expect(
          contrast(ink, bg),
          greaterThanOrEqualTo(6),
          reason: '文字 $ink / $bg',
        );
      }
      for (final ink in [
        c.brand,
        c.linkDirect,
        c.linkPeer,
        c.linkRelay,
        c.linkPending,
        c.linkOff,
        ...c.series,
        ...c.risk,
        ...StatusLevel.values.map(
          (level) => level.textColor(c, Brightness.light),
        ),
      ]) {
        for (final opacity in [0.0, .10, .13, .16]) {
          final fill = Color.alphaBlend(ink.withValues(alpha: opacity), bg);
          expect(
            contrast(ink, fill),
            greaterThanOrEqualTo(4.5),
            reason: '标签 $ink / $fill',
          );
        }
      }
    }
    final style = theme.filledButtonTheme.style!;
    for (final state in <Set<WidgetState>>[
      {},
      {WidgetState.pressed},
      {WidgetState.hovered},
      {WidgetState.disabled},
      {WidgetState.hovered, WidgetState.disabled},
    ]) {
      final fg = style.foregroundColor!.resolve(state)!;
      final bg = style.backgroundColor!.resolve(state)!;
      expect(
        contrast(fg, bg),
        greaterThanOrEqualTo(4.5),
        reason: state.toString(),
      );
    }
  });

  test('浅色终端的标准色、亮色和搜索命中均可读', () {
    final t = terminalThemeFor(CetPalette.light, dark: false);
    for (final fg in [
      t.foreground,
      t.black,
      t.red,
      t.green,
      t.yellow,
      t.blue,
      t.magenta,
      t.cyan,
      t.white,
      t.brightBlack,
      t.brightRed,
      t.brightGreen,
      t.brightYellow,
      t.brightBlue,
      t.brightMagenta,
      t.brightCyan,
      t.brightWhite,
    ]) {
      expect(
        contrast(fg, t.background),
        greaterThanOrEqualTo(4.5),
        reason: 'ANSI $fg',
      );
    }
    for (final bg in [t.searchHitBackground, t.searchHitBackgroundCurrent]) {
      expect(
        contrast(t.searchHitForeground, Color.alphaBlend(bg, t.background)),
        greaterThanOrEqualTo(4.5),
      );
    }
  });
}
