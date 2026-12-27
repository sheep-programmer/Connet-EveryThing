import 'package:flutter/material.dart';

import '../../design/tokens.dart';
import '../../design/widgets/tabs.dart';
import '../../shell/nav.dart';

/// 「共享算力」的页内分栏：Pod、任务、推理、集群、授权。
/// 集群页与运行视图也要显示它，否则切到集群后无法再切回其它分栏。
class SharesTabBar extends StatelessWidget {
  const SharesTabBar({super.key, this.counts, this.onChanged});

  /// 每个分栏右侧的淡色数字；没有统计的页面可以不传。
  final Map<SharesTab, int>? counts;
  final ValueChanged<SharesTab>? onChanged;

  static const _zh = {
    SharesTab.pods: '共享 Pod',
    SharesTab.jobs: '任务',
    SharesTab.inference: '推理端点',
    SharesTab.cluster: '集群',
    SharesTab.grants: '授权',
  };

  /// 手机上五个标签放不下 390 宽，横向拨动时「共享 Pod」的「共」会被推到
  /// 屏幕外，看起来像标签丢了字。页面标题已经写着「共享算力」，分栏里
  /// 不必再重复「共享」「端点」，缩成两个字就够指认了。
  static const _zhCompact = {
    SharesTab.pods: 'Pod',
    SharesTab.jobs: '任务',
    SharesTab.inference: '推理',
    SharesTab.cluster: '集群',
    SharesTab.grants: '授权',
  };

  static const _icons = {
    SharesTab.pods: Icons.view_in_ar_outlined,
    SharesTab.jobs: Icons.play_circle_outline_rounded,
    SharesTab.inference: Icons.route_outlined,
    SharesTab.cluster: Icons.hub_outlined,
    SharesTab.grants: Icons.key_rounded,
  };

  @override
  Widget build(BuildContext context) {
    final nav = context.nav;
    final labels = context.windowClass.isCompact ? _zhCompact : _zh;
    return CetTabs<SharesTab>(
      keyPrefix: 'shares-tab',
      selected: nav.sharesTab,
      onChanged: onChanged ?? nav.setSharesTab,
      items: [
        for (final t in SharesTab.values)
          CetTabItem(t, labels[t]!, count: counts?[t], icon: _icons[t]),
      ],
    );
  }
}
