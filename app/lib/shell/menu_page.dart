import 'package:flutter/material.dart';

import '../features/devices/vault_nodes_view.dart';

/// 应用默认入口：网格全景和设备工作区。
class MenuPage extends StatelessWidget {
  const MenuPage({super.key});

  @override
  Widget build(BuildContext context) {
    return const VaultNodesView();
  }
}
