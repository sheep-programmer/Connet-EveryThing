import 'package:cet_app/design/theme.dart';
import 'package:cet_app/design/widgets/cet_card.dart';
import 'package:cet_app/design/widgets/motion_kit.dart';
import 'package:cet_app/design/widgets/press_feedback.dart';
import 'package:cet_app/design/widgets/term.dart';
import 'package:cet_app/features/session/remote_session_page.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _host(Widget child) => MaterialApp(
  theme: buildTheme(Brightness.dark, platform: TargetPlatform.macOS),
  home: Scaffold(body: Center(child: child)),
);

void main() {
  testWidgets('pressing shows a pressed state and releasing clears it', (
    tester,
  ) async {
    final seen = <PressState>[];
    var taps = 0;
    await tester.pumpWidget(
      _host(
        PressFeedback(
          onTap: () => taps++,
          builder: (context, state) {
            seen.add(state);
            return const SizedBox(key: ValueKey('box'), width: 80, height: 32);
          },
        ),
      ),
    );
    final gesture = await tester.startGesture(
      tester.getCenter(find.byKey(const ValueKey('box'))),
    );
    await tester.pump();
    expect(seen.last.pressed, isTrue);
    await gesture.up();
    await tester.pump();
    expect(seen.last.pressed, isFalse);
    expect(taps, 1);
  });

  testWidgets(
    'with reduced motion a press keeps the colour change but does not shrink',
    (tester) async {
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: _host(
            PressFeedback(
              onTap: () {},
              builder: (context, state) =>
                  const SizedBox(key: ValueKey('box'), width: 80, height: 32),
            ),
          ),
        ),
      );
      final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(const ValueKey('box'))),
      );
      await tester.pump();
      final scale = tester.widget<AnimatedScale>(find.byType(AnimatedScale));
      expect(scale.scale, 1);
      await gesture.up();
    },
  );

  testWidgets('hovering a mouse over it shows a hovered state', (tester) async {
    // Hover feedback is for pointer devices; the test host defaults to touch.
    FocusManager.instance.highlightStrategy =
        FocusHighlightStrategy.alwaysTraditional;
    addTearDown(
      () => FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.automatic,
    );
    final seen = <PressState>[];
    await tester.pumpWidget(
      _host(
        PressFeedback(
          onTap: () {},
          builder: (context, state) {
            seen.add(state);
            return const SizedBox(key: ValueKey('box'), width: 80, height: 32);
          },
        ),
      ),
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(1, 1));
    await tester.pump();
    await mouse.moveTo(tester.getCenter(find.byKey(const ValueKey('box'))));
    await tester.pump();
    expect(seen.last.hovered, isTrue);
    await mouse.moveTo(const Offset(1, 1));
    await tester.pump();
    expect(seen.last.hovered, isFalse);
  });

  testWidgets(
    'hover lift rises and returns without moving under reduced motion',
    (tester) async {
      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.alwaysTraditional;
      addTearDown(
        () => FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.automatic,
      );
      var hovered = false;
      Widget host(bool reduced) => MediaQuery(
        data: MediaQueryData(disableAnimations: reduced),
        child: _host(
          PressFeedback(
            onTap: () {},
            hoveredLift: 0.1,
            builder: (context, state) {
              hovered = state.hovered;
              return const SizedBox(
                key: ValueKey('lift-box'),
                width: 80,
                height: 32,
              );
            },
          ),
        ),
      );
      final slide = find.descendant(
        of: find.byType(PressFeedback),
        matching: find.byType(AnimatedSlide),
      );
      double offsetY() => tester.widget<AnimatedSlide>(slide).offset.dy;

      await tester.pumpWidget(host(false));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(1, 1));
      await mouse.moveTo(
        tester.getCenter(find.byKey(const ValueKey('lift-box'))),
      );
      await tester.pump(const Duration(milliseconds: 200));
      expect(hovered, isTrue);
      expect(offsetY(), -0.1);
      await mouse.moveTo(const Offset(1, 1));
      await tester.pump(const Duration(milliseconds: 200));
      expect(offsetY(), 0);

      await mouse.moveTo(
        tester.getCenter(find.byKey(const ValueKey('lift-box'))),
      );
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpWidget(host(true));
      await tester.pump(const Duration(milliseconds: 200));
      expect(offsetY(), 0);
    },
  );

  testWidgets('keyboard focus shows a focus ring and Enter activates', (
    tester,
  ) async {
    final seen = <PressState>[];
    var taps = 0;
    await tester.pumpWidget(
      _host(
        PressFeedback(
          onTap: () => taps++,
          builder: (context, state) {
            seen.add(state);
            return const SizedBox(key: ValueKey('box'), width: 80, height: 32);
          },
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(seen.last.focused, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(taps, 1);
  });

  testWidgets('a disabled control shows no hover, press or focus', (
    tester,
  ) async {
    final seen = <PressState>[];
    await tester.pumpWidget(
      _host(
        PressFeedback(
          onTap: null,
          builder: (context, state) {
            seen.add(state);
            return const SizedBox(key: ValueKey('box'), width: 80, height: 32);
          },
        ),
      ),
    );
    final gesture = await tester.startGesture(
      tester.getCenter(find.byKey(const ValueKey('box'))),
    );
    await tester.pump();
    expect(seen.last.pressed, isFalse);
    expect(seen.last.enabled, isFalse);
    await gesture.up();
  });

  testWidgets('the theme gives pressed and splash feedback to every InkWell', (
    tester,
  ) async {
    final dark = buildTheme(Brightness.dark, platform: TargetPlatform.macOS);
    final light = buildTheme(Brightness.light, platform: TargetPlatform.macOS);
    expect(dark.highlightColor, isNot(Colors.transparent));
    expect(light.highlightColor, isNot(Colors.transparent));
    expect(dark.splashColor.a, greaterThan(0));
  });

  testWidgets('a primary button darkens while it is pressed', (tester) async {
    await tester.pumpWidget(
      _host(TermAction('保存', tone: ActionTone.primary, onTap: () {})),
    );
    Color background() {
      final box = tester.widget<AnimatedContainer>(
        find
            .descendant(
              of: find.byType(TermAction),
              matching: find.byType(AnimatedContainer),
            )
            .first,
      );
      return (box.decoration as BoxDecoration).color!;
    }

    final rest = background();
    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(TermAction)),
    );
    await tester.pumpAndSettle();
    expect(background(), isNot(rest));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(background(), rest);
  });

  testWidgets('a filter chip changes colour while it is pressed', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(TermChip('全部', selected: false, onTap: () {}, count: 6)),
    );
    Color fill() {
      final box = tester.widget<AnimatedContainer>(
        find
            .descendant(
              of: find.byType(TermChip),
              matching: find.byType(AnimatedContainer),
            )
            .first,
      );
      return (box.decoration as BoxDecoration).color!;
    }

    final rest = fill();
    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(TermChip)),
    );
    await tester.pumpAndSettle();
    expect(fill(), isNot(rest));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(fill(), rest);
  });

  testWidgets(
    'a busy action shows a spinner and ignores taps until it is done',
    (tester) async {
      var taps = 0;
      await tester.pumpWidget(
        _host(
          TermAction(
            '保存',
            tone: ActionTone.primary,
            busy: true,
            onTap: () => taps++,
          ),
        ),
      );
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      await tester.tap(find.byType(TermAction));
      await tester.pump();
      expect(taps, 0);
    },
  );

  testWidgets('a switch exposes only its own tappable semantics', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      _host(
        TermPanel(
          title: 'APPEARANCE',
          zh: '外观',
          child: Row(
            children: [
              const Expanded(child: Text('减少动态效果')),
              TermSwitch(
                value: false,
                onChanged: (_) {},
                semanticLabel: '减少动态效果',
              ),
            ],
          ),
        ),
      ),
    );

    final node = tester.getSemantics(find.byType(TermSwitch));
    expect(
      node,
      matchesSemantics(
        label: '减少动态效果',
        hasToggledState: true,
        isToggled: false,
        hasTapAction: true,
      ),
    );
    expect(node.rect.width, lessThanOrEqualTo(48));
    semantics.dispose();
  });

  testWidgets(
    'pressing a switch stretches its thumb, so the click reads as a press',
    (tester) async {
      await tester.pumpWidget(
        _host(TermSwitch(value: false, onChanged: (_) {})),
      );
      Size thumb() => tester.getSize(
        find
            .descendant(
              of: find.byType(TermSwitch),
              matching: find.byType(Container),
            )
            .last,
      );
      final rest = thumb();
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(TermSwitch)),
      );
      await tester.pump(const Duration(milliseconds: 200));
      expect(thumb().width, greaterThan(rest.width));
      await gesture.up();
      await tester.pumpAndSettle();
    },
  );

  testWidgets('a labelled tappable card exposes its tap action', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    var taps = 0;
    await tester.pumpWidget(
      _host(
        CetCard(
          semanticLabel: '终端，进入设备的 shell',
          onTap: () => taps++,
          child: const Text('终端'),
        ),
      ),
    );

    final node = tester.getSemantics(find.byType(CetCard));
    expect(
      node,
      matchesSemantics(
        label: '终端，进入设备的 shell',
        isButton: true,
        hasTapAction: true,
      ),
    );
    tester.semantics.tap(find.semantics.byLabel('终端，进入设备的 shell'));
    expect(taps, 1);
    semantics.dispose();
  });

  testWidgets('pulse dot follows reduced-motion changes while mounted', (
    tester,
  ) async {
    Widget host(bool reduced) => MediaQuery(
      data: MediaQueryData(disableAnimations: reduced),
      child: _host(const CetPulseDot(color: Colors.pink)),
    );

    await tester.pumpWidget(host(false));
    await tester.pump(const Duration(milliseconds: 100));
    final animated = find.descendant(
      of: find.byType(CetPulseDot),
      matching: find.byType(AnimatedBuilder),
    );
    expect(animated, findsOneWidget);

    await tester.pumpWidget(host(true));
    await tester.pump();
    expect(animated, findsNothing);

    await tester.pumpWidget(host(false));
    await tester.pump();
    expect(animated, findsOneWidget);
    final controller = tester.widget<AnimatedBuilder>(animated).animation;
    expect((controller as AnimationController).isAnimating, isTrue);
  });

  testWidgets('reveal finishes immediately when reduced motion is enabled', (
    tester,
  ) async {
    Widget host(bool reduced) => MediaQuery(
      data: MediaQueryData(disableAnimations: reduced),
      child: _host(const CetReveal(child: SizedBox(key: ValueKey('revealed')))),
    );

    await tester.pumpWidget(host(false));
    final fade = find.descendant(
      of: find.byType(CetReveal),
      matching: find.byType(FadeTransition),
    );
    expect(tester.widget<FadeTransition>(fade).opacity.value, lessThan(1));

    await tester.pumpWidget(host(true));
    await tester.pump();
    expect(tester.widget<FadeTransition>(fade).opacity.value, 1);
  });

  testWidgets('被控提示冻结光效但保留安全文字', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Widget host(bool reduced) => MediaQuery(
      data: MediaQueryData(disableAnimations: reduced),
      child: _host(const ControlledIndicatorPreview()),
    );

    await tester.pumpWidget(host(false));
    final pulse = find
        .descendant(
          of: find.byType(ControlledIndicatorPreview),
          matching: find.byType(AnimatedBuilder),
        )
        .first;
    AnimationController controller() =>
        tester.widget<AnimatedBuilder>(pulse).animation as AnimationController;
    expect(controller().isAnimating, isTrue);

    await tester.pumpWidget(host(true));
    await tester.pump();
    expect(controller().isAnimating, isFalse);
    expect(find.textContaining('正在远程控制此电脑'), findsOneWidget);
  });

  testWidgets('a press scales the surface and releasing restores it', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(
        PressFeedback(
          onTap: () {},
          pressedScale: 0.9,
          builder: (context, state) =>
              const SizedBox(key: ValueKey('box'), width: 80, height: 32),
        ),
      ),
    );
    double scale() =>
        tester.widget<AnimatedScale>(find.byType(AnimatedScale)).scale;
    expect(scale(), 1);
    final gesture = await tester.startGesture(
      tester.getCenter(find.byKey(const ValueKey('box'))),
    );
    await tester.pump();
    expect(scale(), 0.9);
    await gesture.up();
    await tester.pump();
    expect(scale(), 1);
  });

  testWidgets('a right click reaches its own callback and stays off the tap', (
    tester,
  ) async {
    final points = <Offset>[];
    var taps = 0;
    await tester.pumpWidget(
      _host(
        PressFeedback(
          onTap: () => taps++,
          onSecondaryTapDown: (d) => points.add(d.globalPosition),
          builder: (context, state) =>
              const SizedBox(key: ValueKey('box'), width: 80, height: 32),
        ),
      ),
    );
    final center = tester.getCenter(find.byKey(const ValueKey('box')));
    final gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pump();
    await gesture.up();
    await tester.pump();
    expect(points, hasLength(1));
    expect(points.single, center);
    expect(taps, 0);
  });

  testWidgets('the owner hears about hovering in and out', (tester) async {
    FocusManager.instance.highlightStrategy =
        FocusHighlightStrategy.alwaysTraditional;
    addTearDown(
      () => FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.automatic,
    );
    final changes = <bool>[];
    await tester.pumpWidget(
      _host(
        PressFeedback(
          onTap: () {},
          onHoverChanged: changes.add,
          builder: (context, state) =>
              const SizedBox(key: ValueKey('box'), width: 80, height: 32),
        ),
      ),
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(1, 1));
    await tester.pump();
    await mouse.moveTo(tester.getCenter(find.byKey(const ValueKey('box'))));
    await tester.pump();
    await mouse.moveTo(const Offset(1, 1));
    await tester.pump();
    expect(changes, [true, false]);
  });
}
