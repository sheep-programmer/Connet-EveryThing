import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:cet_app/app/app_state.dart';
import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/core/cluster_operations.dart';
import 'package:cet_app/data/mock_mesh_repository.dart';
import 'package:cet_app/shell/nav.dart';

/// 在多种窗口尺寸、平台、明暗主题下遍历全部页面，
/// 任何布局溢出或构建异常都会让测试失败。
void main() {
  const sizes = <String, Size>{
    'phone': Size(390, 844),
    'phone-small': Size(360, 640),
    'foldable': Size(720, 900),
    'tablet': Size(1000, 760),
    'desktop': Size(1440, 900),
    'mac-min': Size(680, 455),
    'ultrawide': Size(2000, 1000),
  };
  const platforms = [
    TargetPlatform.android,
    TargetPlatform.iOS,
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ];

  for (final entry in sizes.entries) {
    for (final platform in platforms) {
      if (entry.key == 'mac-min' && platform != TargetPlatform.macOS) continue;
      for (final mode in [ThemeMode.light, ThemeMode.dark]) {
        testWidgets('${entry.key} · ${platform.name} · ${mode.name}', (
          tester,
        ) async {
          tester.view.physicalSize = entry.value;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);

          final repo = MockMeshRepository(autoTick: false);
          addTearDown(repo.dispose);
          final settings = AppSettings()..setThemeMode(mode);
          await tester.pumpWidget(
            CetApp(repo: repo, settings: settings, platformOverride: platform),
          );
          await tester.pump(const Duration(milliseconds: 400));

          final nav = (tester.element(find.byType(NavScope)).widget as NavScope)
              .notifier!;

          for (final d in Dest.values) {
            nav.go(d);
            await tester.pump(const Duration(milliseconds: 400));
            repo.tick();
            await tester.pump(const Duration(milliseconds: 50));
          }

          // 设备详情（每台设备）
          for (final n in repo.nodes) {
            nav.go(Dest.devices, nodeId: n.id);
            await tester.pump(const Duration(milliseconds: 300));
          }

          // Pod 详情（每个 Pod）+ 四个共享算力标签 + 带过滤的路由
          for (final p in repo.allPods) {
            nav.push('/shares/pods/${p.id}');
            await tester.pump(const Duration(milliseconds: 300));
          }
          for (var i = 0; i < SharesTab.values.length; i++) {
            nav.go(Dest.compute, computeTab: i);
            await tester.pump(const Duration(milliseconds: 300));
          }
          nav.push('/shares/pods?node=desk');
          await tester.pump(const Duration(milliseconds: 300));
          nav.push('/shares/pods/nope/missing');
          await tester.pump(const Duration(milliseconds: 300));

          // 集群：预选设备 → 启动（演示审批）→ 运行视图
          nav.push('/shares/cluster?device=desk');
          await tester.pump(const Duration(milliseconds: 300));
          final cluster = repo.cluster;
          final models = await cluster.models();
          final planId = await cluster.plan(
            modelId: models.first.id,
            sensitivity: 'private',
          );
          final started = await cluster.start(planId!);
          await repo.approve(started.approvalId!);
          nav.push('/shares/cluster/${started.runId}');
          await tester.pump(const Duration(milliseconds: 600));
          await tester.pump(const Duration(milliseconds: 600));
          await cluster.stop(started.runId!);
          await tester.pump(const Duration(milliseconds: 300));

          // 收回算力后的横幅
          repo.recallAll();
          await tester.pump(const Duration(milliseconds: 300));
          repo.resumeSharing();
          await tester.pump(const Duration(milliseconds: 300));

          // 把渲染中的动画控制器卸载干净
          await tester.pumpWidget(const SizedBox());
        });
      }
    }
  }
}
