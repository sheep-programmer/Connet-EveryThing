import 'package:cet_app/data/models.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/design/widgets/topology_hero.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<List<MeshNode>> nodes(WidgetTester tester) async {
    final repo = MockMeshRepository(autoTick: false);
    addTearDown(repo.dispose);
    return repo.nodes;
  }

  Widget host(List<MeshNode> list, ValueChanged<MeshNode> onSelect) =>
      MaterialApp(
        theme: buildTheme(Brightness.dark, platform: TargetPlatform.macOS),
        home: Scaffold(
          body: SizedBox(
            width: 720,
            height: 440,
            child: MeshTopologyHero(nodes: list, onSelect: onSelect),
          ),
        ),
      );

  testWidgets('渲染每个设备的名称，点击节点回调对应设备', (tester) async {
    final list = await nodes(tester);
    MeshNode? picked;
    await tester.pumpWidget(host(list, (n) => picked = n));
    await tester.pump(const Duration(milliseconds: 400));

    for (final node in list) {
      expect(find.text(node.name), findsWidgets);
    }
    final first = list.first;
    await tester.tap(find.text(first.name).first);
    await tester.pump();
    expect(picked?.id, first.id);
    expect(tester.takeException(), isNull);
  });

  testWidgets('拓扑节点暴露可点击语义标签', (tester) async {
    final list = await nodes(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(host(list, (_) {}));
    await tester.pump(const Duration(milliseconds: 400));
    final first = list.first;
    final node = tester.getSemantics(
      find.byKey(ValueKey('topo-node-${first.id}')),
    );
    expect(node.label, contains(first.name));
    expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    semantics.dispose();
    expect(tester.takeException(), isNull);
  });

  testWidgets('390 宽下节点互不重叠且都在画布内', (tester) async {
    final list = await nodes(tester);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark, platform: TargetPlatform.android),
        home: Scaffold(
          body: SizedBox(
            width: 390,
            height: 400,
            child: MeshTopologyHero(nodes: list, height: 400, onSelect: (_) {}),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    final rects = [
      for (final n in list)
        tester.getRect(find.byKey(ValueKey('topo-node-${n.id}'))),
    ];
    for (final r in rects) {
      expect(r.left, greaterThanOrEqualTo(-0.5));
      expect(r.right, lessThanOrEqualTo(390.5));
      expect(r.top, greaterThanOrEqualTo(-0.5));
      expect(r.bottom, lessThanOrEqualTo(400.5));
    }
    for (var i = 0; i < rects.length; i++) {
      for (var j = i + 1; j < rects.length; j++) {
        expect(
          rects[i].deflate(0.5).overlaps(rects[j].deflate(0.5)),
          isFalse,
          reason: '节点 ${list[i].name} 与 ${list[j].name} 重叠',
        );
      }
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('只有本机一个节点时不报错', (tester) async {
    final list = await nodes(tester);
    final self = list.firstWhere((n) => n.isSelf);
    await tester.pumpWidget(host([self], (_) {}));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text(self.name), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('减少动态效果时不做入场动画', (tester) async {
    final list = await nodes(tester);
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: host(list, (_) {}),
      ),
    );
    await tester.pump();
    expect(tester.binding.transientCallbackCount, 0);
    expect(find.text(list.first.name), findsWidgets);
  });
}
