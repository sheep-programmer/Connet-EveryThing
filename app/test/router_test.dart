import 'package:flutter_test/flutter_test.dart';

import 'package:cet_app/shell/nav.dart';

void main() {
  group('路由', () {
    test('解析路径与一级目的地', () {
      final nav = NavController();
      expect(nav.dest, Dest.overview);

      nav.push('/nodes/desk');
      expect(nav.dest, Dest.devices);
      expect(nav.selectedNodeId, 'desk');

      nav.push('/shares/pods/desk/ml');
      expect(nav.dest, Dest.compute);
      expect(nav.sharesTab, SharesTab.pods);
      expect(nav.selectedPodId, 'desk/ml');

      nav.push('/shares/grants');
      expect(nav.sharesTab, SharesTab.grants);
      expect(nav.selectedPodId, isNull);

      nav.push('/audit');
      expect(nav.dest, Dest.activity);
      nav.push('/settings');
      expect(nav.dest, Dest.settings);
    });

    test('规范化：补斜杠、去多余斜杠、保留查询参数', () {
      final nav = NavController(initial: 'shares//jobs/');
      expect(nav.path, '/shares/jobs');
      nav.push('/shares/pods?node=desk');
      expect(nav.query['node'], 'desk');
      expect(nav.crumbs, ['home-mesh', 'shares', 'pods']);
    });

    test('历史栈：后退、前进，并在新跳转时丢弃前进记录', () {
      final nav = NavController();
      nav.push('/nodes');
      nav.push('/nodes/nas');
      expect(nav.canBack, isTrue);
      expect(nav.canForward, isFalse);

      nav.back();
      expect(nav.path, '/nodes');
      expect(nav.canForward, isTrue);

      nav.forward();
      expect(nav.path, '/nodes/nas');

      nav.back();
      nav.push('/audit');
      expect(nav.canForward, isFalse);
      nav.back();
      expect(nav.path, '/nodes');
    });

    test('重复跳转到同一路径不会产生历史', () {
      final nav = NavController();
      nav.push('/nodes');
      nav.push('/nodes');
      nav.back();
      expect(nav.path, '/');
      expect(nav.canBack, isFalse);
    });

    test('面包屑可以回到上一级', () {
      final nav = NavController(initial: '/shares/pods/desk/ml');
      nav.goCrumb(2); // home-mesh / shares / pods
      expect(nav.path, '/shares/pods');
      nav.goCrumb(0);
      expect(nav.path, '/');
    });

    test('兼容旧的 go 接口', () {
      final nav = NavController();
      nav.go(Dest.devices, nodeId: 'pad');
      expect(nav.path, '/nodes/pad');
      nav.go(Dest.compute, computeTab: 1);
      expect(nav.path, '/shares/jobs');
      nav.go(Dest.compute, podId: 'nas/backup');
      expect(nav.path, '/shares/pods/nas/backup');
      nav.go(Dest.compute, nodeId: 'desk');
      expect(nav.path, '/shares/pods?node=desk');
    });

    test('开发预览参数翻译成路径', () {
      expect(pathFromQuery({'path': '/shares/inference'}), '/shares/inference');
      expect(pathFromQuery({'page': 'devices', 'node': 'nas'}), '/nodes/nas');
      expect(
        pathFromQuery({'page': 'compute', 'pod': 'desk/ml'}),
        '/shares/pods/desk/ml',
      );
      expect(pathFromQuery({}), '/');
    });

    test('非法预览 URI 安全回退到总览', () {
      expect(pathFromQuery({'path': '/shares/%ZZ'}), '/');
      expect(NavController(initial: '%%%').path, '/');
    });
  });
}
