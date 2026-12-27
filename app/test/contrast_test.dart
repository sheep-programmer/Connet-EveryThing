import 'dart:math' as math;

import 'package:cet_app/design/tokens.dart';
import 'package:cet_app/design/widgets/status.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// WCAG 2.x contrast ratio between two opaque colours.
double contrast(Color a, Color b) {
  double channel(double v) =>
      v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
  double lum(Color c) =>
      0.2126 * channel(c.r) + 0.7152 * channel(c.g) + 0.0722 * channel(c.b);

  final la = lum(a), lb = lum(b);
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
}

void main() {
  const palettes = {'dark': CetPalette.dark, 'light': CetPalette.light};

  test('the contrast helper agrees with known values', () {
    expect(contrast(Colors.black, Colors.white), closeTo(21, 0.01));
    expect(contrast(Colors.white, Colors.white), closeTo(1, 0.001));
    // #767676 on white is the classic "just passes AA" grey.
    expect(
      contrast(const Color(0xFF767676), Colors.white),
      closeTo(4.54, 0.02),
    );
  });

  for (final entry in palettes.entries) {
    final name = entry.key;
    final c = entry.value;
    final brightness = name == 'dark' ? Brightness.dark : Brightness.light;
    final surfaces = {
      'window': c.surfaceBase,
      'card': c.surfaceRaised,
      'sidebar': c.surfaceSunken,
    };

    test(
      '$name: body, secondary, muted text and brand reach 4.5:1 everywhere',
      () {
        final texts = {
          'textPrimary': c.textPrimary,
          'textSecondary': c.textSecondary,
          'textMuted': c.textMuted,
          'brand': c.brand,
        };
        for (final text in texts.entries) {
          for (final surface in surfaces.entries) {
            expect(
              contrast(text.value, surface.value),
              greaterThanOrEqualTo(4.5),
              reason: '$name ${text.key} on ${surface.key}',
            );
          }
        }
      },
    );

    test('$name: text on the filled primary button and on the brand tint', () {
      expect(contrast(c.onBrand, c.brand), greaterThanOrEqualTo(4.5));
      expect(contrast(c.brand, c.brandSoft), greaterThanOrEqualTo(4.5));
      expect(contrast(c.textPrimary, c.brandSoft), greaterThanOrEqualTo(4.5));
    });

    test('$name: status colours used as text are readable on cards', () {
      for (final level in StatusLevel.values) {
        // neutral uses textMuted, which is tested above
        if (level == StatusLevel.neutral) {
          continue;
        }
        expect(
          contrast(level.textColor(c, brightness), c.surfaceRaised),
          greaterThanOrEqualTo(4.5),
          reason: '$name ${level.name} as text on a card',
        );
      }
    });
  }
}
