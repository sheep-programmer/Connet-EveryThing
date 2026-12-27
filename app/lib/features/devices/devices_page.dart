import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../design/tokens.dart';
import '../../design/widgets/page_scaffold.dart';
import '../../design/widgets/term.dart';
import '../../shell/nav.dart';
import 'device_detail.dart';
import 'vault_nodes_view.dart';

/// 设备页：`/nodes`（设备清单 / 拓扑视图）与 `/nodes/:id`（完整设备详情）。
class DevicesPage extends StatefulWidget {
  const DevicesPage({super.key});

  @override
  State<DevicesPage> createState() => _DevicesPageState();
}

class _DevicesPageState extends State<DevicesPage> {
  VaultLayoutMode _view =
      kIsWeb && Uri.base.queryParameters['view'] == 'topology'
      ? VaultLayoutMode.topology
      : VaultLayoutMode.list;
  VaultNodeFilter _filter = VaultNodeFilter.all;

  @override
  Widget build(BuildContext context) {
    final nav = context.nav;
    final routeId = nav.selectedNodeId;
    if (routeId == null) {
      return VaultNodesView(
        showTopologyToggle: true,
        initialMode: _view,
        onModeChanged: (mode) => _view = mode,
        filter: _filter,
        onFilterChanged: (f) => setState(() => _filter = f),
      );
    }
    return MeshBuilder(
      builder: (context, repo) {
        final node = repo.nodeById(routeId);
        return PageScaffold(
          command: 'cet nodes show $routeId',
          title: node == null ? routeId : '设备详情',
          subtitle: node == null ? '找不到这台设备' : null,
          actions: [
            if (!context.windowClass.isCompact)
              TermAction('‹ 设备列表', onTap: () => nav.selectNode(null)),
          ],
          children: [
            if (node != null)
              DeviceDetailView(node: node)
            else
              TermPanel(
                title: 'NODE UNAVAILABLE',
                zh: '设备不可用',
                accent: context.cet.warning,
                child: Row(
                  children: [
                    Icon(
                      Icons.device_unknown_rounded,
                      color: context.cet.warning,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text('它可能已经被移除。', style: context.text.bodyMedium),
                    ),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }
}
