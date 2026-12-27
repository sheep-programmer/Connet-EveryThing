import 'package:cet_app/data/models.dart';
import 'package:cet_app/design/widgets/event_tile.dart';
import 'package:cet_app/design/widgets/term.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'grid_workspace_test.dart' show boot, key, tap;

void main() {
  testWidgets('筛选无匹配时一键返回全部事件，计数不随过滤改变', (tester) async {
    final repo = await boot(tester, path: '/audit', width: 1360);
    repo.events
      ..clear()
      ..add(
        ActivityEvent(
          time: DateTime.now(),
          kind: EventKind.job,
          title: 'test-job',
        ),
      );
    Finder filter(String label) =>
        find.byWidgetPredicate((w) => w is TermChip && w.label == label);
    await tap(tester, filter('安全'));
    expect(find.byType(EventLine), findsNothing);
    expect(tester.widget<TermChip>(filter('任务')).count, 1);
    expect(tester.widget<TermChip>(filter('安全')).count, 0);
    await tap(tester, find.text('查看全部事件'));
    expect(tester.widget<TermChip>(filter('全部')).selected, isTrue);
    expect(find.byType(EventLine), findsOneWidget);
  });
  testWidgets('手机设置跳转后菜单入口显示当前分区', (tester) async {
    await boot(tester, path: '/settings', width: 390);
    final switcher = key('settings-sections');
    await tap(tester, switcher);
    final menuItem = find.descendant(
      of: find.byType(PopupMenuItem<String>),
      matching: find.text('外观'),
    );
    await tap(tester, menuItem);
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: switcher, matching: find.text('外观')),
      findsOneWidget,
    );
    expect(find.text('减少动态效果').hitTestable(), findsOneWidget);
  });
}
