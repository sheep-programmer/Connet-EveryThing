import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';

void main() {
  testWidgets('应用能启动并显示控制台总览', (tester) async {
    tester.view.physicalSize = const Size(1440, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final repo = MockMeshRepository(autoTick: false);
    addTearDown(repo.dispose);
    await tester.pumpWidget(CetApp(repo: repo));
    await tester.pump(const Duration(milliseconds: 500));

    // 第一屏是大仓主视图：底部导航含所有核心模块，设置在最后。
    for (final label in ['大仓', '设备节点', '共享算力', '算力集群', '网络拓扑', '终端', '审批与审计', '设置']) {
      expect(find.text(label), findsWidgets, reason: label);
    }
    await tester.tap(find.byKey(const ValueKey('menu-overview')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('待处理'), findsWidgets);
    expect(find.textContaining('磁盘 91%'), findsOneWidget);
    expect(find.text('共享算力'), findsWidgets);
    // 不再有命令行提示符和英文面板标题。
    expect(find.text('cet status'), findsNothing);
    expect(find.textContaining('NODES', findRichText: true), findsNothing);
  });
}
