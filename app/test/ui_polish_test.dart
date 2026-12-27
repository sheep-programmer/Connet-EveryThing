import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/design/widgets/segmented.dart';
import 'package:cet_app/design/widgets/term.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _boot(
  WidgetTester tester,
  String path, {
  TargetPlatform platform = TargetPlatform.macOS,
}) async {
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final repo = MockMeshRepository(autoTick: false);
  addTearDown(repo.dispose);
  final settings = AppSettings();
  await tester.pumpWidget(
    CetApp(
      repo: repo,
      settings: settings,
      initialPath: path,
      platformOverride: platform,
    ),
  );
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  testWidgets('终端空白页不在正文里画快捷键提示（只留在悬停与命令面板）', (tester) async {
    await _boot(tester, '/terminal');
    // 先确认空白页已渲染，否则「不存在」会空洞地通过。
    expect(find.text('打开一个终端'), findsOneWidget);

    expect(find.textContaining('新建 · '), findsNothing);
    expect(find.textContaining('切换标签'), findsNothing);
  });

  testWidgets('设备页的列表/拓扑是分段控件，不是过滤药丸', (tester) async {
    await _boot(tester, '/nodes');

    expect(
      find.ancestor(
        of: find.text('拓扑'),
        matching: find.byWidgetPredicate((w) => w is CetSegmented),
      ),
      findsOneWidget,
    );
    expect(
      find.ancestor(of: find.text('拓扑'), matching: find.byType(TermChip)),
      findsNothing,
    );
  });

  testWidgets('分段选项向无障碍服务暴露点击动作', (tester) async {
    final semantics = tester.ensureSemantics();
    await _boot(tester, '/nodes');
    final option = find.byWidgetPredicate(
      (w) => w is Semantics && w.properties.label == '拓扑',
    );

    expect(
      tester.getSemantics(option),
      matchesSemantics(
        label: '拓扑',
        isButton: true,
        hasEnabledState: true,
        isEnabled: true,
        hasTapAction: true,
        hasSelectedState: true,
      ),
    );
    semantics.dispose();
  });
}
