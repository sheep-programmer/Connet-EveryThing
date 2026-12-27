import 'package:cet_app/design/theme.dart';
import 'package:cet_app/design/widgets/skeleton.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('骨架列表渲染，减少动态时走静态块', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark, platform: TargetPlatform.macOS),
        home: const Scaffold(
          body: SizedBox(width: 400, child: CetSkeletonList(count: 3)),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(CetSkeleton), findsNWidgets(9));
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: MaterialApp(
          theme: buildTheme(Brightness.dark, platform: TargetPlatform.macOS),
          home: const Scaffold(
            body: SizedBox(width: 400, child: CetSkeletonList(count: 2)),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(CetSkeleton), findsNWidgets(6));
    expect(tester.takeException(), isNull);
  });
}
